import AppKit
import Observation
import OSLog

/// Memory-only snapshot session. It never writes a library or a persistent OCR cache.
@Observable @MainActor
final class ExternalOCRSession {
    var windows: [ExternalOCRWindow] = []
    var selectedWindowID: CGWindowID? {
        didSet {
            guard oldValue != selectedWindowID else { return }
            if oldValue != nil { saveWindowPreferences() }
            resetTargetConfiguration()
        }
    }
    var autoFollowEnabled = UserDefaults.standard.bool(forKey: "externalOCRAutoFollow") {
        didSet {
            if oldValue != autoFollowEnabled {
                if !restoringWindowPreferences {
                    UserDefaults.standard.set(autoFollowEnabled, forKey: "externalOCRAutoFollow")
                    saveWindowPreferences()
                    stop()
                }
            }
        }
    }
    private(set) var followActive = false
    var providerID = MangaOCRProviderID(rawValue: ExternalOCRWindowPreferences().lastProvider) ?? .appleVision {
        didSet {
            guard oldValue != providerID, !restoringWindowPreferences else { return }
            windowPreferences.lastProvider = providerID.rawValue
            saveWindowPreferences()
            stop()
        }
    }
    @ObservationIgnored private let windowPreferences = ExternalOCRWindowPreferences()
    @ObservationIgnored private var windowPreferenceKey: String?
    @ObservationIgnored private var restoringWindowPreferences = false

    private func resetTargetConfiguration() {
        stop()
        recognitionRegion = nil
        regionWindowSize = nil
        restoreWindowPreferences()
        targetPreview = nil
        previewTask?.cancel()
        previewGeneration = UUID()
        refreshShortcut()
        previewTask = Task { [weak self] in
            guard let self else { return }
            await self.refreshTargetPreview()
        }
    }

    private func restoreWindowPreferences() {
        windowPreferenceKey = nil
        guard let target = windows.first(where: { $0.id == selectedWindowID }) else { return }
        let app = NSRunningApplication(processIdentifier: target.ownerPID)
        // Capture uses the app name for untitled windows; those must not share a saved region.
        if target.hasExplicitTitle {
            let identity = app?.bundleIdentifier.map { "bundle:" + $0 }
                ?? app?.bundleURL.map { "path:" + $0.standardizedFileURL.path }
            windowPreferenceKey = ExternalOCRWindowPreferences.key(application: identity, title: target.title)
        }
        restoringWindowPreferences = true
        defer { restoringWindowPreferences = false }
        if let saved = windowPreferences.settings(for: windowPreferenceKey),
           let engine = MangaOCRProviderID(rawValue: saved.provider) {
            providerID = engine
            autoFollowEnabled = saved.autoFollow
            MangaOCRPreferences.shared.processingMode = saved.mode
            recognitionRegion = saved.region
            regionWindowSize = saved.region == nil ? nil : target.frame.size
            // Observation callbacks are queued: restoration has already stopped the old session.
            if var configuration = observedConfiguration {
                configuration.mode = saved.mode
                observedConfiguration = configuration
            }
        } else {
            providerID = MangaOCRProviderID(rawValue: windowPreferences.lastProvider) ?? .appleVision
            autoFollowEnabled = UserDefaults.standard.bool(forKey: "externalOCRAutoFollow")
        }
    }

    private func saveWindowPreferences() {
        guard !restoringWindowPreferences else { return }
        windowPreferences.save(.init(provider: providerID.rawValue,
            mode: MangaOCRPreferences.shared.processingMode, autoFollow: autoFollowEnabled,
            region: recognitionRegion), for: windowPreferenceKey)
    }
    var modelDirectory: URL? { MangaOCRPreferences.shared.modelDirectory }
    private(set) var recognitionRegion: CGRect?
    private(set) var regionPreview: ExternalOCRSnapshot?
    private(set) var targetPreview: ExternalOCRSnapshot?
    private var regionWindowSize: CGSize?
    private(set) var permissionGranted = ExternalOCRCapture.hasPermission
    private(set) var isBusy = false
    private(set) var recognitionPaused = false
    private(set) var recognitionStartedAt: Date?
    private(set) var recognitionElapsedSeconds: TimeInterval?
    private(set) var overlayVisible = false
    private(set) var overlaySuspended = false
    private(set) var status = ""
    private(set) var error: String?
    private(set) var shortcutStatus: SystemHotKeyRegistrationStatus = .inactive
    private let captureService = ExternalOCRCapture()
    private let overlay = ExternalOCROverlayController()
    private let hotKey = SystemHotKeyRegistrar()
    private let regionPicker = ExternalOCRRegionPickerPresenter()
    private var recognitionOperation = UUID()
    @ObservationIgnored private var previewTask: Task<Void, Never>?
    @ObservationIgnored private var previewGeneration = UUID()
    @ObservationIgnored private var observesConfiguration = false
    @ObservationIgnored private var observedConfiguration: Configuration?
    private weak var userConfig: UserConfig?
    private var task: Task<Void, Never>?
    private var restartTask: Task<Void, Never>?
    private var taskIdentity = UUID()
    private var monitor: Task<Void, Never>?
    private var generation = UUID()
    private var lookupGeneration = UUID()
    private var currentValidation: Validation?
    private var recentPages: [Validation] = []
    private var followValidation: Validation?

    private var followStability = ExternalOCRFollowStability()
    @ObservationIgnored private lazy var followRunner = ExternalOCRFollowRunner { [weak self] running in
        guard let self else { return }
        self.isBusy = running || self.task != nil
    }

    func configure(userConfig: UserConfig) {
        self.userConfig = userConfig
        refreshShortcut()
        if !observesConfiguration {
            observesConfiguration = true
            observeConfiguration()
        }
    }

    private struct Configuration {
        var mode: MangaOCRProcessingMode
        let directoryRevision: Int
        let server: String
        let oxrServer: String
        let oxrCredentialRevision: Int
        let outline: String
        let shortcut: KeyboardShortcutBinding?
    }

    private func observeConfiguration() {
        let next = withObservationTracking {
            let settings = MangaOCRPreferences.shared
            return Configuration(mode: settings.processingMode, directoryRevision: settings.selectionRevision,
                server: settings.paddleServiceURL, oxrServer: settings.oxrServiceURL,
                oxrCredentialRevision: settings.oxrCredentialRevision, outline: settings.outlineColorHex,
                shortcut: userConfig?.effectiveShortcutBinding(for: GlobalShortcutActions.captureExternalOCR))
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.observeConfiguration() }
        }
        if let previous = observedConfiguration {
            if previous.mode != next.mode || previous.directoryRevision != next.directoryRevision
                || (providerID == .paddleVL && previous.server != next.server)
                || (providerID == .oxr && (previous.oxrServer != next.oxrServer || previous.oxrCredentialRevision != next.oxrCredentialRevision)) { stop() }
            if previous.shortcut != next.shortcut { refreshShortcut() }
        }
        if observedConfiguration?.mode != next.mode { saveWindowPreferences() }
        observedConfiguration = next
        if let color = ColorHexCodec.components(hexString: next.outline) {
            overlay.setOutlineColor(NSColor(srgbRed: color.red, green: color.green, blue: color.blue, alpha: 1))
        }
    }

    func refreshTargetPreview() async {
        guard permissionGranted, let target = windows.first(where: { $0.id == selectedWindowID }) else { return }
        let token = UUID()
        previewGeneration = token
        do {
            let preview = try await captureService.capture(windowID: target.id,
                expectedOwnerPID: target.ownerPID, maximumDimension: 480)
            guard previewGeneration == token, selectedWindowID == target.id, !Task.isCancelled else { return }
            targetPreview = preview
        } catch is CancellationError { }
        catch {
            guard previewGeneration == token, selectedWindowID == target.id else { return }
            targetPreview = nil
        }
    }

    func refreshShortcut() {
        guard selectedWindowID != nil, let userConfig,
              let binding = userConfig.effectiveShortcutBinding(for: GlobalShortcutActions.captureExternalOCR) else {
            hotKey.unregister(); shortcutStatus = .inactive; return
        }
        shortcutStatus = hotKey.register(binding: binding) { [weak self] in self?.recognizeAgain() }
    }

    func requestPermission() async {
        _ = ExternalOCRCapture.requestPermission()
        await refreshWindows()
    }

    func refreshWindows() async {
        permissionGranted = ExternalOCRCapture.hasPermission
        do {
            let previousTarget = windows.first(where: { $0.id == selectedWindowID })
            windows = try await captureService.windows()
            if let selectedWindowID {
                if let current = windows.first(where: { $0.id == selectedWindowID }) {
                    if let previousTarget {
                        if previousTarget.ownerPID != current.ownerPID {
                            self.selectedWindowID = nil
                        } else if previousTarget.title != current.title || previousTarget.hasExplicitTitle != current.hasExplicitTitle {
                            saveWindowPreferences()
                            resetTargetConfiguration()
                        }
                    }
                } else if let previousTarget,
                          ExternalOCRCapture.currentWindowFrame(id: selectedWindowID,
                            expectedOwnerPID: previousTarget.ownerPID, onScreenOnly: false) != nil {
                    // Opening controls must not discard a minimized or off-Space capture target.
                    windows.append(previousTarget)
                } else { self.selectedWindowID = nil }
            }
        } catch { self.error = error.localizedDescription }
    }

    func stop() {
        restartTask?.cancel()
        restartTask = nil
        generation = UUID()
        recognitionPaused = false
        recognitionStartedAt = nil
        recognitionOperation = UUID()
        lookupGeneration = UUID()
        regionPicker.close()
        regionPreview = nil
        // Inference may keep running remotely after cancellation; let it drain before new work.
        followRunner.invalidate()
        followStability.reset()
        followActive = false
        currentValidation = nil
        recentPages.removeAll()

        followValidation = nil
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
                if taskIdentity == token { task = nil; isBusy = followRunner.isRunning }
            }
            do {
                guard generation == token else { return }
                let preview = try await captureService.capture(windowID: target.id, expectedOwnerPID: target.ownerPID)
                guard generation == token, !Task.isCancelled else { return }
                regionPreview = preview
                regionPicker.present(image: preview.image, onSelect: { [weak self] rect in
                    guard let self, self.regionPreview?.id == preview.id else { return }
                    self.selectRegion(rect)
                }, onCancel: { [weak self] in
                    guard let self, self.regionPreview?.id == preview.id else { return }
                    self.dismissRegionPicker()
                })
            } catch is CancellationError { }
            catch { if generation == token { self.error = error.localizedDescription } }
        }
    }

    func selectRegion(_ region: CGRect?) {
        guard let preview = regionPreview, preview.window.id == selectedWindowID else { return }
        stop()
        recognitionRegion = region
        regionWindowSize = region == nil ? nil : preview.window.frame.size
        saveWindowPreferences()
        regionPreview = nil
    }

    func dismissRegionPicker() { regionPicker.close(); regionPreview = nil }

    func resetRegion() {
        stop()
        recognitionRegion = nil
        regionWindowSize = nil
        saveWindowPreferences()
    }

    private func cropped(_ snapshot: ExternalOCRSnapshot, region: CGRect?, thumbnail: Bool = false) throws -> ExternalOCRSnapshot {
        guard let region else { return snapshot }
        let result = try ExternalOCRRegionGeometry.crop(image: snapshot.image, screenFrame: snapshot.screenFrame,
            normalizedRect: region, minimumPixels: thumbnail ? 1 : 8)
        return ExternalOCRSnapshot(id: snapshot.id, image: result.image, window: snapshot.window, screenFrame: result.screenFrame)
    }

    func recognizeAgain() {
        guard permissionGranted, userConfig != nil,
              windows.contains(where: { $0.id == selectedWindowID }) else { return }
        if !isBusy { recognize(); return }
        stop()
        let token = generation
        status = String(localized: "Waiting for the current request before recognizing again…")
        restartTask = Task { [weak self] in
            do {
                while let self, self.isBusy {
                    guard self.generation == token else { return }
                    try await Task.sleep(for: .milliseconds(100))
                }
                try Task.checkCancellation()
                guard let self, self.generation == token else { return }
                self.restartTask = nil
                self.recognize()
            } catch is CancellationError { }
            catch { }
        }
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
        let directory: URL?
        do { directory = providerID.requiresLocalModels ? try MangaOCRPreferences.shared.resolveModelDirectory() : nil }
        catch { self.error = error.localizedDescription; return }
        let processingMode = MangaOCRPreferences.shared.processingMode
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
                    isBusy = followRunner.isRunning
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
                        try await Task.sleep(for: .milliseconds(500))
                    }
                }
                guard generation == token else { return }
                let before = try await captureService.capture(windowID: target.id, expectedOwnerPID: target.ownerPID)
                guard generation == token else { return }
                if let regionSize, regionSize != before.window.frame.size { throw ExternalOCRCaptureError.windowUnavailable }
                let baseline = try ExternalOCRFrameFingerprint(image: cropped(before, region: region).image)
                let provider = MangaOCRProviders.provider(providerID, modelDirectory: directory)
                if autoFollowEnabled {
                    let state = Validation(snapshot: before, baseline: baseline, profileID: profile.id,
                        region: region, token: token, provider: provider, reference: nil, language: language,
                        processingMode: processingMode, modelDirectory: directory)
                    startFollowing(state)
                    return
                }
                guard NSWorkspace.shared.frontmostApplication?.processIdentifier == target.ownerPID,
                      ExternalOCRCapture.isFrontmostWindow(id: target.id, ownerPID: target.ownerPID)
                else { throw ExternalOCRSessionError.notFrontmost }
                let snapshot = try cropped(before, region: region)
                guard snapshot.window.frame == before.window.frame else { throw ExternalOCRCaptureError.windowUnavailable }
                guard generation == token else { return }
                status = String(localized: "Recognizing external window…")
                let validation = Validation(snapshot: snapshot, baseline: baseline, profileID: profile.id,
                    region: region, token: token, provider: provider, reference: nil, language: language,
                    processingMode: processingMode, modelDirectory: directory)
                let accepted = try await recognizeStablePage(validation, monitorProgress: true)
                try await withActiveRecognition(accepted) {
                    try restoreVariant(accepted)
                }
                startMonitoring(accepted)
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
        let baseline: ExternalOCRFrameFingerprint
        let profileID: String
        let region: CGRect?
        let token: UUID
        let provider: any MangaOCRProvider
        var reference: MangaOCRProviderOutput?
        var verifiedInput = false
        var obstructedBounds: [CGRect] = []
        var renderedPage: MangaOCRPageResult?
        var textRegions: [CGRect] = []
        var screenshotPNG: Data?
        var screenshotTask: Task<Data?, Never>?
        var followKey: ExternalOCRFollowRunner.Key?
        var recognitionOffered = false
        let language: MangaOCRLanguage
        let processingMode: MangaOCRProcessingMode
        let modelDirectory: URL?
        var revision = 0
        var lastProgress: (page: MangaOCRPageResult, completed: Int, total: Int, revision: Int, capturedAt: TimeInterval)?

        func recordTextRegions(_ page: MangaOCRPageResult) {
            let size = snapshot.image
            textRegions = page.blocks.flatMap { block in
                let boxes = block.lineBoxes.flatMap { $0.isEmpty ? nil : $0 } ?? [block.box]
                return boxes.map {
                    CGRect(x: $0.minX / Double(size.width), y: $0.minY / Double(size.height),
                        width: $0.width / Double(size.width), height: $0.height / Double(size.height))
                }
            }
        }

        init(snapshot: ExternalOCRSnapshot, baseline: ExternalOCRFrameFingerprint, profileID: String,
             region: CGRect?, token: UUID, provider: any MangaOCRProvider,
             reference: MangaOCRProviderOutput?, language: MangaOCRLanguage,
             processingMode: MangaOCRProcessingMode, modelDirectory: URL?) {
            self.snapshot = snapshot; self.baseline = baseline; self.profileID = profileID
            self.region = region; self.token = token; self.provider = provider
            self.reference = reference; self.language = language
            self.processingMode = processingMode; self.modelDirectory = modelDirectory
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
            expectedOwnerPID: state.snapshot.window.ownerPID)
        try checkContext(state)
        guard current.window.frame == state.snapshot.window.frame else { throw ExternalOCRCaptureError.windowUnavailable }
        return try ExternalOCRFrameFingerprint(image: cropped(current, region: state.region).image)
    }

    private func checkProgressContext(_ state: Validation) throws {
        if let key = state.followKey, !followRunner.isCurrent(key) { throw CancellationError() }
        try checkContext(state)
    }

    // Keep the provider's completed regions in its live call; resume only after the same input is validated.
    private func withActiveRecognition(_ state: Validation, operation: () async throws -> Void) async throws {
        var paused = false
        defer { if generation == state.token { recognitionPaused = false } }
        while true {
            do {
                try checkProgressContext(state)
                if paused { try await confirmInput(state) }
                recognitionPaused = false
                try await operation()
                return
            } catch ExternalOCRSessionError.notFrontmost {
                paused = true
                recognitionPaused = true
                suspendOverlay(state)
                let pausedAt = Date()
                defer {
                    if generation == state.token, let started = recognitionStartedAt {
                        recognitionStartedAt = started.addingTimeInterval(Date().timeIntervalSince(pausedAt))
                    }
                }
                try await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    private func recognizePage(_ image: CGImage, state: Validation,
        onProgress: @escaping @Sendable (MangaOCRPageResult, Int, Int) async throws -> Void) async throws -> MangaOCRProviderOutput {
        let operation = UUID()
        recognitionOperation = operation
        let started = Date()
        recognitionStartedAt = started
        recognitionElapsedSeconds = nil
        defer {
            if generation == state.token, recognitionOperation == operation {
                recognitionElapsedSeconds = max(0, Date().timeIntervalSince(recognitionStartedAt ?? started))
                recognitionStartedAt = nil
            }
        }
        if state.processingMode == .perRegion {
            return try await state.provider.recognize(image, language: state.language,
                rightToLeft: state.language == .japanese, onProgress: onProgress)
        }
        try await onProgress(.init(imageSize: CGSize(width: image.width, height: image.height), blocks: []), 0, 1)
        let result = try await state.provider.recognize(image, language: state.language,
            rightToLeft: state.language == .japanese, checkpoint: { [weak self] in
                guard let self else { throw CancellationError() }
                try await self.withActiveRecognition(state) {
                    try await self.confirmInput(state)
                }
            })
        try await onProgress(result.page, 1, 1)
        return result
    }

    // Recognition always owns the fixed snapshot. Controls never trigger another full-page request.
    private func recognizeStablePage(_ state: Validation, monitorProgress: Bool) async throws -> Validation {
        if monitorProgress { startProgressMonitoring(state) }
        let result = try await recognizePage(state.snapshot.image, state: state, onProgress: { [weak self] page, completed, total in
            guard let self else { throw CancellationError() }
            try await self.publishProgress(page, completed: completed, total: total, state: state)
        })
        // Attempted regions can include failures; only a complete result can represent the page's text.
        if result.regionFailures?.isEmpty != false { state.recordTextRegions(result.page) }
        try await withActiveRecognition(state) {
            try await confirmInput(state)
            try checkProgressContext(state)
            state.reference = result
        }
        return state
    }

    private func restoreVariant(_ state: Validation) throws {
        guard let result = state.reference else { throw ExternalOCRSessionError.contentChanged }
        rememberPage(state)
        currentValidation = state
        try renderProgress(result.page, state: state)
        showResultStatus(result)
    }

    private func rememberPage(_ state: Validation) {
        guard let result = state.reference, result.regionFailures?.isEmpty != false else { return }
        recentPages.removeAll { $0 === state }
        recentPages.append(state)
        if recentPages.count > 5 { recentPages.removeFirst(recentPages.count - 5) }
    }

    private func cachedPage(for image: CGImage) -> Validation? {
        guard let fingerprint = try? ExternalOCRFrameFingerprint(image: image),
              let pixels = image.dataProvider?.data else { return nil }
        return recentPages.reversed().first { state in
            guard !state.baseline.differs(from: fingerprint) else { return false }
            let saved = state.snapshot.image
            guard saved.width == image.width, saved.height == image.height,
                  saved.bitsPerComponent == image.bitsPerComponent, saved.bitsPerPixel == image.bitsPerPixel,
                  saved.bytesPerRow == image.bytesPerRow, saved.bitmapInfo == image.bitmapInfo,
                  saved.colorSpace == image.colorSpace,
                  let savedPixels = saved.dataProvider?.data else { return false }
            return CFEqual(pixels, savedPixels)
        }
    }

    private func updateObstruction(_ current: ExternalOCRFrameFingerprint, state: Validation,
                                   reference: ExternalOCRFrameFingerprint? = nil) throws {
        guard let changes = current.localizedChanges(from: reference ?? state.baseline, textRegions: state.textRegions) else { return }
        let size = CGSize(width: state.snapshot.image.width, height: state.snapshot.image.height)
        let bounds = changes.map {
            CGRect(x: $0.minX * size.width, y: $0.minY * size.height,
                width: $0.width * size.width, height: $0.height * size.height)
        }
        guard bounds != state.obstructedBounds else { return }
        state.obstructedBounds = bounds
        if let page = state.renderedPage, currentValidation === state { try renderProgress(page, state: state) }
    }

    private func showResultStatus(_ result: MangaOCRProviderOutput) {
        let failures = result.regionFailures ?? []
        if !failures.isEmpty {
            status = String(localized: "All regions were attempted. Ready text blocks: \(result.page.blocks.count); failed regions: \(failures.count).")
            error = failures.map { String(localized: "Region \($0.index): \($0.message)") }.joined(separator: "\n")
        } else {
            error = nil
            status = result.page.blocks.isEmpty
                ? String(localized: "No text was detected in the selected window.")
                : String(localized: "Text is ready. Select text in the target window to look it up.")
        }
    }

    // Fixed-reference localized differences hide only intersecting blocks, without a new OCR request.
    private func validatedThumbnail(_ state: Validation, reference: ExternalOCRFrameFingerprint? = nil) async throws -> ExternalOCRFrameFingerprint {
        try checkContext(state)
        if state.reference == nil { try checkProgressContext(state) }
        let current = try await stableThumbnail(state)
        try updateObstruction(current, state: state, reference: reference)
        return current
    }

    private func confirmInput(_ state: Validation) async throws {
        try checkProgressContext(state)
        let current = try cropped(await captureService.capture(windowID: state.snapshot.window.id,
            expectedOwnerPID: state.snapshot.window.ownerPID), region: state.region)
        try checkProgressContext(state)
        guard current.screenFrame == state.snapshot.screenFrame,
              current.image.width == state.snapshot.image.width,
              current.image.height == state.snapshot.image.height else { throw ExternalOCRSessionError.contentChanged }
        let input = try ExternalOCRFrameFingerprint(image: state.snapshot.image)
        let captured = try ExternalOCRFrameFingerprint(image: current.image)
        guard captured.localizedChanges(from: input, textRegions: state.textRegions) != nil else { throw ExternalOCRSessionError.contentChanged }
        try updateObstruction(captured, state: state, reference: input)
        // Full input equivalence is retained only when the original pixels are visible again.
        state.verifiedInput = !input.differs(from: captured)
    }

    private func publishProgress(_ page: MangaOCRPageResult, completed: Int, total: Int, state: Validation) async throws {
        try await withActiveRecognition(state) {
            try checkProgressContext(state)
            if !overlaySuspended, (completed < total || (total == 0 && page.blocks.isEmpty)), let previous = state.lastProgress,
               previous.page == page, previous.completed == completed, previous.total == total,
               previous.revision == state.revision,
               ProcessInfo.processInfo.systemUptime - previous.capturedAt <= 0.25 {
                return
            }
            let capturedAt = ProcessInfo.processInfo.systemUptime
            let current = try await validatedThumbnail(state)
            try checkProgressContext(state)
            guard current.localizedChanges(from: state.baseline, textRegions: state.textRegions) != nil else { throw ExternalOCRSessionError.contentChanged }
            if !page.blocks.isEmpty && !state.verifiedInput { try await confirmInput(state) }
            try checkProgressContext(state)
            // One frame owns one validation identity; adding a box must not invalidate existing selections.
            if !page.blocks.isEmpty || currentValidation === state {
                let needsRender = currentValidation !== state || state.renderedPage != page || overlaySuspended
                if currentValidation !== state { overlay.close() }
                currentValidation = state
                if needsRender { try renderProgress(page, state: state) }
            }
            state.lastProgress = (page, completed, total, state.revision, capturedAt)
            status = String(localized: "Processed Regions: \(completed) / \(total)")
            error = nil
        }
    }

    private func renderProgress(_ page: MangaOCRPageResult, state: Validation) throws {
        guard let userConfig else { throw CancellationError() }
        state.renderedPage = page
        var visiblePage = page
        visiblePage.blocks.removeAll { block in
            let boxes = [block.box] + (block.lineBoxes ?? [])
            return boxes.contains { box in state.obstructedBounds.contains { box.intersects($0) } }
        }
        try overlay.update(page: visiblePage, screenFrame: state.snapshot.screenFrame,
            sourceWindow: state.snapshot.window,
            contentLanguage: ProfileRepository.shared.activeProfile.language, scanLength: userConfig.scanLength,
            onDismiss: { [weak self] in self?.stop() }) { [weak self] selection, anchor, block in
                self?.lookup(selection, anchor: anchor, block: block, validation: state)
            }
        if overlaySuspended { overlay.resume() }
        overlayVisible = !visiblePage.blocks.isEmpty
        overlaySuspended = false
    }

    private func startProgressMonitoring(_ state: Validation) {
        monitor?.cancel()
        monitor = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .milliseconds(500))
                    guard let self else { return }
                    let current = try await self.validatedThumbnail(state)
                    guard current.localizedChanges(from: state.baseline, textRegions: state.textRegions) != nil else { throw ExternalOCRSessionError.contentChanged }
                    if self.recognitionPaused {
                        self.recognitionPaused = false
                        if self.isBusy { self.status = String(localized: "Recognizing external window…") }
                    }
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

    private func validate(_ state: Validation) async throws {
        try checkContext(state)
        let active = currentValidation ?? state
        let current = try await validatedThumbnail(active)
        try checkContext(active)
        guard currentValidation == nil || currentValidation === active,
              current.localizedChanges(from: active.baseline, textRegions: active.textRegions) != nil else { throw ExternalOCRSessionError.contentChanged }
    }

    private func suspendOverlay(_ state: Validation) {
        guard generation == state.token else { return }
        state.lastProgress = nil
        currentValidation?.lastProgress = nil
        followValidation?.lastProgress = nil
        if isBusy { recognitionPaused = true }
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
                    let active = self.currentValidation ?? state
                    try await self.validate(active)
                    if self.overlaySuspended && !self.isBusy {
                        try self.checkContext(state)
                        self.overlay.resume()
                        self.overlaySuspended = false
                        self.overlayVisible = true
                        if let result = self.currentValidation?.reference { self.showResultStatus(result) }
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
                    try await Task.sleep(for: .milliseconds(500))
                    guard let self, self.generation == state.token, self.autoFollowEnabled else { return }
                    try self.checkContext(state)
                    self.followActive = true
                    let reference = self.followValidation ?? self.currentValidation ?? state
                    let fingerprint = try await self.thumbnail(state)
                    try self.updateObstruction(fingerprint, state: reference)
                    guard self.generation == state.token, self.autoFollowEnabled else { return }
                    if self.recognitionPaused {
                        self.recognitionPaused = false
                        if self.isBusy { self.status = String(localized: "Recognizing external window…") }
                        if fingerprint.localizedChanges(from: reference.baseline, textRegions: reference.textRegions) != nil,
                           self.currentValidation === reference, self.overlaySuspended {
                            self.overlay.resume()
                            self.overlaySuspended = false
                            self.overlayVisible = !(reference.renderedPage?.blocks.isEmpty ?? true)
                        }
                    }
                    // A paused provider still owns this page; do not replace its key or repeat completed boxes.
                    if self.followValidation != nil, fingerprint.localizedChanges(from: reference.baseline, textRegions: reference.textRegions) != nil {
                        continue
                    }
                    if state.recognitionOffered, let changes = fingerprint.localizedChanges(from: reference.baseline, textRegions: reference.textRegions), !changes.isEmpty {
                        if self.currentValidation === reference, reference.reference != nil, self.overlaySuspended {
                            try self.restoreVariant(reference)
                        }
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
                    guard self.task == nil,
                          let candidate = self.followStability.ready(at: ProcessInfo.processInfo.systemUptime) else { continue }
                    if let cached = self.currentValidation, cached.reference != nil,
                       !cached.baseline.differs(from: candidate.fingerprint) {
                        try self.restoreVariant(cached)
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
        if followValidation == nil {
            followRunner.invalidate()
            followStability.reset()
            if currentValidation?.reference == nil { state.recognitionOffered = false }
        }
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
        let directory = state.modelDirectory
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
            if let cached = cachedPage(for: snapshot.image) {
                try checkContext(state)
                cached.followKey = key
                cached.obstructedBounds = []
                recognitionElapsedSeconds = nil
                try restoreVariant(cached)
                Logger(subsystem: "moe.shishamo.hoshi", category: "ExternalOCR").notice("follow restored from recent page cache: frame \(key.frame)")
                return
            }
            status = String(localized: "Recognizing external window…")
            Logger(subsystem: "moe.shishamo.hoshi", category: "ExternalOCR").notice("follow recognition started: frame \(key.frame)")
            let inputBaseline = try ExternalOCRFrameFingerprint(image: snapshot.image)
            let validation = Validation(snapshot: snapshot, baseline: inputBaseline, profileID: state.profileID,
                region: state.region, token: state.token, provider: state.provider, reference: nil, language: state.language,
                processingMode: state.processingMode, modelDirectory: state.modelDirectory)
            validation.followKey = key
            followValidation = validation
            defer { if followValidation === validation { followValidation = nil } }
            state.recognitionOffered = true
            let accepted = try await recognizeStablePage(validation, monitorProgress: false)
            try await withActiveRecognition(accepted) {
                try restoreVariant(accepted)
            }
            Logger(subsystem: "moe.shishamo.hoshi", category: "ExternalOCR").notice("follow accepted: frame \(key.frame), blocks \(accepted.reference?.page.blocks.count ?? 0)")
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

    private func lookup(_ selection: ExternalOCRSelection, anchor: CGRect, block: MangaOCRBlock, validation: Validation) {
        let request = UUID()
        lookupGeneration = request
        Task { [weak self] in
            guard let self, self.generation == validation.token, let userConfig = self.userConfig else { return }
            do {
                if self.autoFollowEnabled || validation.reference == nil {
                    guard self.currentValidation === validation, self.overlayVisible else { return }
                    try self.checkContext(validation)
                    let current = try await self.validatedThumbnail(validation)
                    guard self.currentValidation === validation, self.overlayVisible,
                          current.localizedChanges(from: validation.baseline, textRegions: validation.textRegions) != nil else { return }
                } else {
                    try await self.validate(validation)
                }
                guard self.generation == validation.token, self.lookupGeneration == request,
                      self.currentValidation === validation, self.overlayVisible else { return }
                guard validation.renderedPage?.blocks.contains(block) == true else { return }
                let boxes = [block.box] + (block.lineBoxes ?? [])
                guard !boxes.contains(where: { box in validation.obstructedBounds.contains { box.intersects($0) } }) else { return }
                if validation.screenshotPNG == nil {
                    if validation.screenshotTask == nil {
                        let image = validation.snapshot.image
                        validation.screenshotTask = Task.detached(priority: .userInitiated) {
                            NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
                        }
                    }
                    let png = await validation.screenshotTask?.value
                    guard let png else { throw ExternalOCRSessionError.screenshotEncodingFailed }
                    validation.screenshotPNG = png
                    try self.checkContext(validation)
                    let current = try await self.validatedThumbnail(validation)
                    guard current.localizedChanges(from: validation.baseline, textRegions: validation.textRegions) != nil else { return }
                }
                guard self.generation == validation.token, self.lookupGeneration == request,
                      self.currentValidation === validation, self.overlayVisible else { return }
                try self.checkContext(validation)
                guard validation.renderedPage?.blocks.contains(block) == true,
                      !boxes.contains(where: { box in validation.obstructedBounds.contains { box.intersects($0) } }) else { return }
                guard let page = validation.renderedPage else { return }
                let context = selection.includingAdjacentLines(of: block, in: page)
                QuickLookupPanelController.shared.present(text: context.text, sentence: context.sentence,
                    selectionUTF16Offset: context.utf16Offset, screenshotPNG: validation.screenshotPNG,
                    miningContext: selection.pageContext(of: block, in: page),
                    profileID: validation.profileID, anchorRect: anchor, userConfig: userConfig)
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
    case notFrontmost, profileChanged, contentChanged, screenshotEncodingFailed
    var errorDescription: String? {
        switch self {
        case .notFrontmost: String(localized: "Bring the selected window to the front, then use the capture shortcut.")
        case .profileChanged: String(localized: "The active Profile changed. Capture the window again.")
        case .contentChanged: String(localized: "The window content changed during recognition. Wait for a stable page and capture again.")
        case .screenshotEncodingFailed: String(localized: "Unable to prepare the OCR screenshot for card creation.")
        }
    }
}
