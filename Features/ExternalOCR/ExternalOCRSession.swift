import AppKit
import Observation
import OSLog

/// Memory-only snapshot session. It never writes a library or a persistent OCR cache.
@Observable @MainActor
final class ExternalOCRSession {
    var windows: [ExternalOCRWindow] = []
    var selectedWindowID: CGWindowID? {
        didSet { if oldValue != selectedWindowID { stop(); recognitionRegion = nil; regionWindowSize = nil; regionPreview = nil; refreshShortcut() } }
    }
    var autoFollowEnabled = UserDefaults.standard.bool(forKey: "externalOCRAutoFollow") {
        didSet {
            if oldValue != autoFollowEnabled {
                UserDefaults.standard.set(autoFollowEnabled, forKey: "externalOCRAutoFollow")
                stop()
            }
        }
    }
    private(set) var followActive = false
    var providerID: MangaOCRProviderID = .appleVision {
        didSet { if oldValue != providerID { stop() } }
    }
    var modelDirectory: URL? {
        didSet { if oldValue != modelDirectory { stop() } }
    }
    private(set) var recognitionRegion: CGRect?
    private(set) var regionPreview: ExternalOCRSnapshot?
    private var regionWindowSize: CGSize?
    private(set) var permissionGranted = ExternalOCRCapture.hasPermission
    private(set) var isBusy = false
    private(set) var overlayVisible = false
    private(set) var overlaySuspended = false
    private(set) var status = ""
    private(set) var error: String?
    private(set) var shortcutStatus: SystemHotKeyRegistrationStatus = .inactive
    private let captureService = ExternalOCRCapture()
    private let overlay = ExternalOCROverlayController()
    private let hotKey = SystemHotKeyRegistrar()
    private weak var userConfig: UserConfig?
    private var task: Task<Void, Never>?
    private var taskIdentity = UUID()
    private var recheckIdentity = UUID()
    private var monitor: Task<Void, Never>?
    private var recheckTask: Task<Void, Error>?
    private var recheckDeadline: Task<Void, Never>?
    private var generation = UUID()
    private var lookupGeneration = UUID()
    private var currentValidation: Validation?
    private var followStability = ExternalOCRFollowStability()
    @ObservationIgnored private lazy var followRunner = ExternalOCRFollowRunner { [weak self] running in
        guard let self else { return }
        self.isBusy = running || self.task != nil || self.recheckTask != nil
    }

    func configure(userConfig: UserConfig) {
        self.userConfig = userConfig
        refreshShortcut()
    }

    func refreshShortcut() {
        guard selectedWindowID != nil, let userConfig,
              let binding = userConfig.effectiveShortcutBinding(for: GlobalShortcutActions.captureExternalOCR) else {
            hotKey.unregister(); shortcutStatus = .inactive; return
        }
        shortcutStatus = hotKey.register(binding: binding) { [weak self] in self?.recognize() }
    }

    func requestPermission() async {
        _ = ExternalOCRCapture.requestPermission()
        await refreshWindows()
    }

    func refreshWindows() async {
        permissionGranted = ExternalOCRCapture.hasPermission
        do {
            let previousOwner = windows.first(where: { $0.id == selectedWindowID })?.ownerPID
            windows = try await captureService.windows()
            if let selectedWindowID, let previousOwner,
               windows.first(where: { $0.id == selectedWindowID })?.ownerPID != previousOwner {
                self.selectedWindowID = nil
            }
            if let selectedWindowID, !windows.contains(where: { $0.id == selectedWindowID }) {
                self.selectedWindowID = nil
            }
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    func stop() {
        generation = UUID()
        lookupGeneration = UUID()
        // Inference may keep running remotely after cancellation; let it drain before new work.
        followRunner.invalidate()
        followStability.reset()
        followActive = false
        currentValidation = nil
        recheckDeadline?.cancel()
        monitor?.cancel()
        monitor = nil
        overlay.close()
        overlayVisible = false
        overlaySuspended = false
        status = ""
        error = nil
    }

    func endSession() {
        stop()
        selectedWindowID = nil
    }

    func prepareRegion() {
        guard !isBusy, let target = windows.first(where: { $0.id == selectedWindowID }) else { return }
        stop()
        let token = generation
        taskIdentity = token
        isBusy = true
        error = nil
        task = Task {
            defer {
                if taskIdentity == token { task = nil; isBusy = followRunner.isRunning || recheckTask != nil }
            }
            do {
                guard generation == token else { return }
                let preview = try await captureService.capture(windowID: target.id, expectedOwnerPID: target.ownerPID)
                guard generation == token, !Task.isCancelled else { return }
                regionPreview = preview
            } catch is CancellationError { }
            catch { if generation == token { self.error = error.localizedDescription } }
        }
    }

    func selectRegion(_ region: CGRect?) {
        guard let preview = regionPreview, preview.window.id == selectedWindowID else { return }
        stop()
        recognitionRegion = region
        regionWindowSize = region == nil ? nil : preview.window.frame.size
        regionPreview = nil
    }

    func dismissRegionPicker() { regionPreview = nil }

    func resetRegion() {
        stop()
        recognitionRegion = nil
        regionWindowSize = nil
    }

    private func cropped(_ snapshot: ExternalOCRSnapshot, region: CGRect?, thumbnail: Bool = false) throws -> ExternalOCRSnapshot {
        guard let region else { return snapshot }
        let result = try ExternalOCRRegionGeometry.crop(image: snapshot.image, screenFrame: snapshot.screenFrame,
            normalizedRect: region, minimumPixels: thumbnail ? 1 : 8)
        return ExternalOCRSnapshot(id: snapshot.id, image: result.image, window: snapshot.window, screenFrame: result.screenFrame)
    }

    func recognize() {
        guard !isBusy, userConfig != nil,
              let target = windows.first(where: { $0.id == selectedWindowID }) else { return }
        stop()
        let token = UUID()
        generation = token
        taskIdentity = token
        let profile = ProfileRepository.shared.activeProfile
        let language: MangaOCRLanguage = profile.language == .english ? .english : .japanese
        let providerID = providerID
        let directory = modelDirectory
        let region = recognitionRegion
        let regionSize = regionWindowSize
        isBusy = true
        error = nil
        status = String(localized: "Capturing external window…")
        task = Task {
            let scoped = directory?.startAccessingSecurityScopedResource() ?? false
            defer {
                if scoped { directory?.stopAccessingSecurityScopedResource() }
                if taskIdentity == token {
                    task = nil
                    isBusy = followRunner.isRunning || recheckTask != nil
                }
            }
            do {
                guard generation == token else { return }
                guard language == .japanese || (providerID != .mangaOCR && providerID != .mangaCTC) else {
                    throw MangaOCRComparisonError.japaneseOnly
                }
                // Activating the owner is not enough when it has several windows; validate the actual front window below.
                do {
                    try await activateTarget(target, token: token)
                } catch ExternalOCRSessionError.notFrontmost where autoFollowEnabled {
                    followActive = true
                    status = String(localized: "Automatic following is ready. Bring the selected window to the front to begin.")
                    // A selected window cannot always be raised without Accessibility permission.
                    while true {
                        guard generation == token else { return }
                        guard ProfileRepository.shared.activeProfile.id == profile.id else { throw ExternalOCRSessionError.profileChanged }
                        guard ExternalOCRCapture.currentWindowFrame(id: target.id, expectedOwnerPID: target.ownerPID,
                            onScreenOnly: false) != nil else { throw ExternalOCRCaptureError.windowUnavailable }
                        if NSWorkspace.shared.frontmostApplication?.processIdentifier == target.ownerPID,
                           ExternalOCRCapture.isFrontmostWindow(id: target.id, ownerPID: target.ownerPID) { break }
                        try await Task.sleep(for: .milliseconds(300))
                    }
                }
                guard generation == token else { return }
                let before = try await captureService.capture(windowID: target.id, expectedOwnerPID: target.ownerPID, maximumDimension: 256)
                guard generation == token else { return }
                if let regionSize, regionSize != before.window.frame.size { throw ExternalOCRCaptureError.windowUnavailable }
                let baseline = try ExternalOCRFrameFingerprint(image: cropped(before, region: region, thumbnail: true).image)
                let provider = MangaOCRProviders.provider(providerID, modelDirectory: directory)
                if autoFollowEnabled {
                    let state = Validation(snapshot: before, baseline: baseline, profileID: profile.id,
                        region: region, token: token, provider: provider, reference: nil, language: language)
                    startFollowing(state)
                    return
                }
                guard NSWorkspace.shared.frontmostApplication?.processIdentifier == target.ownerPID,
                      ExternalOCRCapture.isFrontmostWindow(id: target.id, ownerPID: target.ownerPID)
                else { throw ExternalOCRSessionError.notFrontmost }
                let snapshot = try cropped(await captureService.capture(windowID: target.id, expectedOwnerPID: target.ownerPID), region: region)
                guard snapshot.window.frame == before.window.frame else { throw ExternalOCRCaptureError.windowUnavailable }
                guard generation == token else { return }
                status = String(localized: "Recognizing external window…")
                let validation = Validation(snapshot: snapshot, baseline: baseline, profileID: profile.id,
                    region: region, token: token, provider: provider, reference: nil, language: language)
                startProgressMonitoring(validation)
                let result = try await provider.recognize(snapshot.image, language: language,
                    rightToLeft: language == .japanese, onProgress: { [weak self] page, completed, total in
                        guard let self else { throw CancellationError() }
                        try await self.publishProgress(page, completed: completed, total: total, state: validation)
                    })
                try await confirmInput(validation)
                guard generation == token else { return }
                validation.reference = result
                currentValidation = validation
                try renderProgress(result.page, state: validation)
                guard !result.page.blocks.isEmpty else {
                    monitor?.cancel()
                    status = String(localized: "No text was detected in the selected window.")
                    if autoFollowEnabled { startMonitoring(validation) }
                    return
                }
                status = String(localized: "Text is ready. Select text in the target window to look it up.")
                startMonitoring(validation)
            } catch is CancellationError {
            } catch {
                if generation == token { stop(); self.error = error.localizedDescription }
            }
        }
    }

    private func activateTarget(_ target: ExternalOCRWindow, token: UUID) async throws {
        func isFrontmost() -> Bool {
            NSWorkspace.shared.frontmostApplication?.processIdentifier == target.ownerPID
                && ExternalOCRCapture.isFrontmostWindow(id: target.id, ownerPID: target.ownerPID)
        }
        if isFrontmost() { return }
        guard NSApp.isActive, let application = NSRunningApplication(processIdentifier: target.ownerPID) else {
            throw ExternalOCRSessionError.notFrontmost
        }
        NSApp.yieldActivation(to: application)
        guard application.activate(from: .current, options: []) else { throw ExternalOCRSessionError.notFrontmost }
        for _ in 0..<20 {
            try Task.checkCancellation()
            guard generation == token else { throw CancellationError() }
            if isFrontmost() { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        throw ExternalOCRSessionError.notFrontmost
    }

    @MainActor private final class Validation {
        let snapshot: ExternalOCRSnapshot
        var baseline: ExternalOCRFrameFingerprint
        let profileID: String
        let region: CGRect?
        let token: UUID
        let provider: any MangaOCRProvider
        var reference: MangaOCRProviderOutput?
        var verifiedInput = false
        var followKey: ExternalOCRFollowRunner.Key?
        let language: MangaOCRLanguage
        var pending: Task<Void, Error>?
        var revision = 0

        init(snapshot: ExternalOCRSnapshot, baseline: ExternalOCRFrameFingerprint, profileID: String,
             region: CGRect?, token: UUID, provider: any MangaOCRProvider,
             reference: MangaOCRProviderOutput?, language: MangaOCRLanguage) {
            self.snapshot = snapshot; self.baseline = baseline; self.profileID = profileID
            self.region = region; self.token = token; self.provider = provider
            self.reference = reference; self.language = language
        }
    }

    private func checkContext(_ state: Validation) throws {
        try Task.checkCancellation()
        guard generation == state.token else { throw CancellationError() }
        guard ProfileRepository.shared.activeProfile.id == state.profileID else { throw ExternalOCRSessionError.profileChanged }
        guard ExternalOCRCapture.currentWindowFrame(id: state.snapshot.window.id,
            expectedOwnerPID: state.snapshot.window.ownerPID, onScreenOnly: false) != nil
        else { throw ExternalOCRCaptureError.windowUnavailable }
        guard NSWorkspace.shared.frontmostApplication?.processIdentifier == state.snapshot.window.ownerPID,
              ExternalOCRCapture.isFrontmostWindow(id: state.snapshot.window.id, ownerPID: state.snapshot.window.ownerPID)
        else { throw ExternalOCRSessionError.notFrontmost }
        guard ExternalOCRCapture.currentWindowFrame(id: state.snapshot.window.id,
            expectedOwnerPID: state.snapshot.window.ownerPID) == state.snapshot.window.frame
        else { throw ExternalOCRCaptureError.windowUnavailable }
    }

    private func thumbnail(_ state: Validation) async throws -> ExternalOCRFrameFingerprint {
        try checkContext(state)
        let current = try await captureService.capture(windowID: state.snapshot.window.id,
            expectedOwnerPID: state.snapshot.window.ownerPID, maximumDimension: 256)
        try checkContext(state)
        guard current.window.frame == state.snapshot.window.frame else { throw ExternalOCRCaptureError.windowUnavailable }
        return try ExternalOCRFrameFingerprint(image: cropped(current, region: state.region, thumbnail: true).image)
    }

    private func checkProgressContext(_ state: Validation) throws {
        try checkContext(state)
        if let key = state.followKey, !followRunner.isCurrent(key) { throw CancellationError() }
    }

    private func confirmInput(_ state: Validation) async throws {
        try checkProgressContext(state)
        let current = try cropped(await captureService.capture(windowID: state.snapshot.window.id,
            expectedOwnerPID: state.snapshot.window.ownerPID), region: state.region)
        try checkProgressContext(state)
        guard current.screenFrame == state.snapshot.screenFrame,
              try ExternalOCRFrameFingerprint.matches(input: state.snapshot.image, current: current.image)
        else { throw ExternalOCRSessionError.contentChanged }
        state.verifiedInput = true
    }

    private func publishProgress(_ page: MangaOCRPageResult, completed: Int, total: Int, state: Validation) async throws {
        try checkProgressContext(state)
        let current = try await thumbnail(state)
        try checkProgressContext(state)
        guard !state.baseline.differs(from: current) else { throw ExternalOCRSessionError.contentChanged }
        if !page.blocks.isEmpty && !state.verifiedInput { try await confirmInput(state) }
        try checkProgressContext(state)
        // One frame owns one validation identity; adding a box must not invalidate existing selections.
        if !page.blocks.isEmpty || currentValidation === state {
            if currentValidation !== state { overlay.close() }
            currentValidation = state
            try renderProgress(page, state: state)
        }
        status = String(localized: "Recognized text regions: \(completed) / \(total)")
        error = nil
    }

    private func renderProgress(_ page: MangaOCRPageResult, state: Validation) throws {
        guard let userConfig else { throw CancellationError() }
        try overlay.update(page: page, screenFrame: state.snapshot.screenFrame,
            contentLanguage: ProfileRepository.shared.activeProfile.language, scanLength: userConfig.scanLength,
            onDismiss: { [weak self] in self?.stop() }) { [weak self] selection, anchor in
                self?.lookup(selection, anchor: anchor, validation: state)
            }
        if overlaySuspended { overlay.resume() }
        overlayVisible = !page.blocks.isEmpty
        overlaySuspended = false
    }

    private func startProgressMonitoring(_ state: Validation) {
        monitor?.cancel()
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .milliseconds(300))
                    guard let self else { return }
                    let current = try await self.thumbnail(state)
                    guard !state.baseline.differs(from: current) else { throw ExternalOCRSessionError.contentChanged }
                    if self.currentValidation === state, self.overlaySuspended {
                        self.overlay.resume()
                        self.overlaySuspended = false
                        self.overlayVisible = true
                    }
                } catch ExternalOCRSessionError.notFrontmost {
                    self?.suspendOverlay(state)
                } catch is CancellationError { return }
                catch {
                    guard let self, self.generation == state.token else { return }
                    self.stop()
                    self.error = error.localizedDescription
                    return
                }
            }
        }
    }

    private func stableThumbnail(_ state: Validation) async throws -> ExternalOCRFrameFingerprint {
        guard let sample = try await ExternalOCRStableSnapshot.capture(revision: { state.revision },
            sample: { try await self.thumbnail(state) }), sample.revision == state.revision else {
            throw ExternalOCRSessionError.contentChanged
        }
        return sample.fingerprint
    }

    private func validate(_ state: Validation, allowRecheck: Bool = true) async throws {
        try checkContext(state)
        if let pending = state.pending {
            try await pending.value
            try checkContext(state)
        }
        let current = try await stableThumbnail(state)
        guard state.baseline.differs(from: current) else { return }
        guard allowRecheck else { throw ExternalOCRSessionError.contentChanged }
        // Another caller may have started verification while this thumbnail was captured.
        if let pending = state.pending {
            try await pending.value
            let confirmed = try await stableThumbnail(state)
            guard !state.baseline.differs(from: confirmed) else { throw ExternalOCRSessionError.contentChanged }
            return
        }
        isBusy = true
        Logger(subsystem: "moe.shishamo.hoshi", category: "ExternalOCR").notice("content recheck started")
        overlay.setInteractionEnabled(false)
        status = String(localized: "Checking whether the window text changed…")
        let operation = Task {
            var succeeded = false
            defer {
                // Clear the shared flight before its value wakes waiting monitor/lookup callers.
                state.pending = nil
                if self.recheckIdentity == state.token {
                    self.recheckTask = nil
                    self.recheckDeadline?.cancel()
                    self.recheckDeadline = nil
                    self.isBusy = self.task != nil || self.followRunner.isRunning
                }
                if succeeded && self.generation == state.token && !self.overlaySuspended {
                    self.overlay.setInteractionEnabled(true)
                    self.status = String(localized: "Text is ready. Select text in the target window to look it up.")
                }
            }
            try self.checkContext(state)
            let fresh = try await self.captureService.capture(windowID: state.snapshot.window.id,
                expectedOwnerPID: state.snapshot.window.ownerPID)
            try self.checkContext(state)
            guard fresh.window.frame == state.snapshot.window.frame else { throw ExternalOCRCaptureError.windowUnavailable }
            let image = try self.cropped(fresh, region: state.region).image
            while self.followRunner.isRunning {
                try self.checkContext(state)
                try await Task.sleep(for: .milliseconds(50))
            }
            try self.checkContext(state)
            let candidate = try await state.provider.recognize(image, language: state.language,
                rightToLeft: state.language == .japanese, onProgress: { [weak self] _, _, _ in
                    guard let self else { throw CancellationError() }
                    try await self.checkContext(state)
                })
            try self.checkContext(state)
            guard let reference = state.reference else { throw ExternalOCRSessionError.contentChanged }
            guard ExternalOCRPageEquivalence.matches(reference: reference.page,
                signature: reference.metadata.signature, candidate: candidate.page,
                candidateSignature: candidate.metadata.signature) else { throw ExternalOCRSessionError.contentChanged }
            let confirmed = try await self.thumbnail(state)
            guard !current.differs(from: confirmed) else { throw ExternalOCRSessionError.contentChanged }
            state.baseline = confirmed
            state.revision += 1
            succeeded = true
            Logger(subsystem: "moe.shishamo.hoshi", category: "ExternalOCR").notice("content recheck accepted")
        }
        state.pending = operation
        recheckIdentity = state.token
        recheckTask = operation
        recheckDeadline = Task { [weak self] in
            for _ in 0..<40 {
                do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
                guard let self, self.generation == state.token else { return }
                do { try self.checkContext(state) }
                catch ExternalOCRSessionError.notFrontmost {
                    self.suspendOverlay(state)
                    continue
                }
                catch {
                    self.stop()
                    self.status = error.localizedDescription
                    return
                }
            }
            guard let self, self.generation == state.token else { return }
            self.stop()
            self.status = String(localized: "Window text verification timed out. The layer is hidden; capture again after inference finishes.")
        }
        try await operation.value
        try checkContext(state)
    }

    private func suspendOverlay(_ state: Validation) {
        guard generation == state.token else { return }
        lookupGeneration = UUID()
        if !overlaySuspended { overlay.suspend() }
        overlayVisible = false
        overlaySuspended = true
        status = String(localized: "Text layer paused. Return to the same window to restore it.")
    }

    private func startMonitoring(_ state: Validation) {
        monitor?.cancel()
        if autoFollowEnabled { startFollowing(state); return }
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(1))
                    guard let self, self.generation == state.token else { return }
                    try await self.validate(state)
                    if self.overlaySuspended && state.pending == nil && !self.isBusy {
                        try self.checkContext(state)
                        self.overlay.resume()
                        self.overlaySuspended = false
                        self.overlayVisible = true
                        self.status = String(localized: "Text is ready. Select text in the target window to look it up.")
                        Logger(subsystem: "moe.shishamo.hoshi", category: "ExternalOCR").notice("overlay restored from cached OCR")
                    }
                } catch ExternalOCRSessionError.notFrontmost {
                    guard let self, self.generation == state.token else { return }
                    self.suspendOverlay(state)
                    continue
                } catch is CancellationError { return }
                catch {
                    guard let self, self.generation == state.token else { return }
                    self.stop()
                    Logger(subsystem: "moe.shishamo.hoshi", category: "ExternalOCR").notice("invalidated: \(String(describing: error), privacy: .public)")
                    self.status = error.localizedDescription
                    return
                }
            }
        }
    }

    private func startFollowing(_ state: Validation) {
        followStability.reset()
        followActive = true
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .milliseconds(300))
                    guard let self, self.generation == state.token, self.autoFollowEnabled else { return }
                    try self.checkContext(state)
                    self.followActive = true
                    let fingerprint = try await self.thumbnail(state)
                    guard self.generation == state.token, self.autoFollowEnabled else { return }
                    if let cached = self.currentValidation,
                       fingerprint.looksLikeBottomOverlay(comparedTo: cached.baseline, region: state.region) {
                        self.followRunner.invalidate()
                        self.followStability.reset()
                        self.lookupGeneration = UUID()
                        self.overlay.suspend()
                        self.overlayVisible = false
                        self.overlaySuspended = true
                        self.status = String(localized: "Window controls changed. The text layer will return when the obstruction clears.")
                        continue
                    }
                    if self.followStability.observe(fingerprint, at: ProcessInfo.processInfo.systemUptime) {
                        self.followRunner.invalidate()
                        self.lookupGeneration = UUID()
                        if let cached = self.currentValidation, cached.baseline.differs(from: fingerprint) {
                            self.overlay.suspend()
                            self.overlayVisible = false
                            self.overlaySuspended = true
                        }
                    }
                    guard self.task == nil, self.recheckTask == nil,
                          let candidate = self.followStability.ready(at: ProcessInfo.processInfo.systemUptime) else { continue }
                    if let cached = self.currentValidation, cached.reference != nil,
                       !cached.baseline.differs(from: candidate.fingerprint) {
                        if self.overlaySuspended && cached.reference?.page.blocks.isEmpty == false {
                            self.overlay.resume()
                            self.overlayVisible = true
                            self.overlaySuspended = false
                            self.status = String(localized: "Text is ready. Select text in the target window to look it up.")
                            Logger(subsystem: "moe.shishamo.hoshi", category: "ExternalOCR").notice("follow restored cached page")
                        } else if cached.reference?.page.blocks.isEmpty == true {
                            self.overlaySuspended = false
                            self.status = String(localized: "No text was detected in the selected window.")
                        }
                        continue
                    }
                    let key = ExternalOCRFollowRunner.Key(session: state.token, frame: candidate.revision)
                    self.followRunner.offer(key) { [weak self] in
                        await self?.recognizeFollowFrame(state, candidate: candidate, key: key)
                    }
                } catch ExternalOCRSessionError.notFrontmost {
                    guard let self, self.generation == state.token else { return }
                    self.pauseFollowing(state)
                } catch is CancellationError { return }
                catch {
                    guard let self, self.generation == state.token else { return }
                    self.stop()
                    self.error = error.localizedDescription
                    return
                }
            }
        }
    }

    private func pauseFollowing(_ state: Validation) {
        guard generation == state.token else { return }
        followRunner.invalidate()
        followStability.reset()
        followActive = false
        suspendOverlay(state)
    }

    private func reconsiderFollowFrame(_ fingerprint: ExternalOCRFrameFingerprint, key: ExternalOCRFollowRunner.Key) {
        guard generation == key.session, followRunner.isCurrent(key), autoFollowEnabled else { return }
        followRunner.invalidate()
        followStability.reset()
        followStability.observe(fingerprint, at: ProcessInfo.processInfo.systemUptime)
    }

    private func recognizeFollowFrame(_ state: Validation, candidate: ExternalOCRFollowStability.Candidate,
                                      key: ExternalOCRFollowRunner.Key) async {
        guard followRunner.isCurrent(key), generation == key.session, autoFollowEnabled else { return }
        let directory = modelDirectory
        let scoped = directory?.startAccessingSecurityScopedResource() ?? false
        defer { if scoped { directory?.stopAccessingSecurityScopedResource() } }
        do {
            try checkContext(state)
            let baseline = try await thumbnail(state)
            guard followRunner.isCurrent(key) else { return }
            guard !candidate.fingerprint.differs(from: baseline) else { reconsiderFollowFrame(baseline, key: key); return }
            let snapshot = try cropped(await captureService.capture(windowID: state.snapshot.window.id,
                expectedOwnerPID: state.snapshot.window.ownerPID), region: state.region)
            guard followRunner.isCurrent(key), generation == key.session else { return }
            let captured = try await thumbnail(state)
            guard followRunner.isCurrent(key) else { return }
            guard !baseline.differs(from: captured) else { reconsiderFollowFrame(captured, key: key); return }
            status = String(localized: "Recognizing external window…")
            Logger(subsystem: "moe.shishamo.hoshi", category: "ExternalOCR").notice("follow recognition started: frame \(key.frame)")
            let validation = Validation(snapshot: snapshot, baseline: baseline, profileID: state.profileID,
                region: state.region, token: state.token, provider: state.provider, reference: nil, language: state.language)
            validation.followKey = key
            let result = try await state.provider.recognize(snapshot.image, language: state.language,
                rightToLeft: state.language == .japanese, onProgress: { [weak self] page, completed, total in
                    guard let self else { throw CancellationError() }
                    try await self.publishProgress(page, completed: completed, total: total, state: validation)
                })
            try await confirmInput(validation)
            try checkProgressContext(validation)
            validation.reference = result
            if currentValidation !== validation { overlay.close() }
            currentValidation = validation
            error = nil
            try renderProgress(result.page, state: validation)
            Logger(subsystem: "moe.shishamo.hoshi", category: "ExternalOCR").notice("follow accepted: frame \(key.frame), blocks \(result.page.blocks.count)")
            status = result.page.blocks.isEmpty
                ? String(localized: "No text was detected in the selected window.")
                : String(localized: "Text is ready. Select text in the target window to look it up.")
        } catch ExternalOCRSessionError.contentChanged {
            if followRunner.isCurrent(key), generation == key.session {
                followRunner.invalidate()
                followStability.reset()
                lookupGeneration = UUID()
                overlay.suspend()
                overlayVisible = false
                overlaySuspended = true
            }
        } catch ExternalOCRSessionError.notFrontmost {
            pauseFollowing(state)
        } catch is CancellationError { }
        catch {
            if followRunner.isCurrent(key), generation == key.session {
                self.error = error.localizedDescription
                status = ""
            }
        }
    }

    private func lookup(_ selection: ExternalOCRSelection, anchor: CGRect, validation: Validation) {
        let request = UUID()
        lookupGeneration = request
        Task { [weak self] in
            guard let self, self.generation == validation.token, let userConfig = self.userConfig else { return }
            do {
                if self.autoFollowEnabled || validation.reference == nil {
                    guard self.currentValidation === validation, self.overlayVisible else { return }
                    try self.checkContext(validation)
                    let current = try await self.thumbnail(validation)
                    guard self.currentValidation === validation, self.overlayVisible,
                          !validation.baseline.differs(from: current) else { return }
                } else {
                    try await self.validate(validation)
                }
                guard self.generation == validation.token, self.lookupGeneration == request else { return }
                QuickLookupPanelController.shared.present(text: selection.text, sentence: selection.sentence,
                    selectionUTF16Offset: selection.utf16Offset, profileID: validation.profileID, anchorRect: anchor, userConfig: userConfig)
            } catch ExternalOCRSessionError.notFrontmost {
                if self.autoFollowEnabled { self.pauseFollowing(validation) }
                else { self.suspendOverlay(validation) }
            } catch is CancellationError { }
            catch {
                guard self.generation == validation.token else { return }
                self.stop()
                Logger(subsystem: "moe.shishamo.hoshi", category: "ExternalOCR").notice("invalidated: \(String(describing: error), privacy: .public)")
                self.status = error.localizedDescription
            }
        }
    }
}

nonisolated enum ExternalOCRSessionError: LocalizedError {
    case notFrontmost, profileChanged, contentChanged
    var errorDescription: String? {
        switch self {
        case .notFrontmost: String(localized: "Bring the selected window to the front, then use the capture shortcut.")
        case .profileChanged: String(localized: "The active Profile changed. Capture the window again.")
        case .contentChanged: String(localized: "The window content changed during recognition. Wait for a stable page and capture again.")
        }
    }
}
