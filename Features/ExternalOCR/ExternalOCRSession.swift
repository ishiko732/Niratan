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
    var providerID: MangaOCRProviderID = .appleVision
    var modelDirectory: URL?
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
    private var monitor: Task<Void, Never>?
    private var recheckTask: Task<Void, Error>?
    private var recheckDeadline: Task<Void, Never>?
    private var generation = UUID()
    private var lookupGeneration = UUID()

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
        task?.cancel()
        recheckTask?.cancel()
        recheckDeadline?.cancel()
        monitor?.cancel()
        monitor = nil
        overlay.close()
        overlayVisible = false
        overlaySuspended = false
        status = ""
    }

    func endSession() {
        stop()
        selectedWindowID = nil
    }

    func prepareRegion() {
        guard !isBusy, let target = windows.first(where: { $0.id == selectedWindowID }) else { return }
        stop()
        let token = generation
        isBusy = true
        error = nil
        task = Task {
            defer { isBusy = false; task = nil }
            do {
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
        guard !isBusy, let userConfig,
              let target = windows.first(where: { $0.id == selectedWindowID }) else { return }
        stop()
        let token = UUID()
        generation = token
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
                isBusy = false
                task = nil
            }
            do {
                guard language == .japanese || (providerID != .mangaOCR && providerID != .mangaCTC) else {
                    throw MangaOCRComparisonError.japaneseOnly
                }
                // Activating the owner is not enough when it has several windows; validate the actual front window below.
                try await activateTarget(target, token: token)
                let before = try await captureService.capture(windowID: target.id, expectedOwnerPID: target.ownerPID, maximumDimension: 256)
                if let regionSize, regionSize != before.window.frame.size { throw ExternalOCRCaptureError.windowUnavailable }
                let baseline = try ExternalOCRFrameFingerprint(image: cropped(before, region: region, thumbnail: true).image)
                let snapshot = try cropped(await captureService.capture(windowID: target.id, expectedOwnerPID: target.ownerPID), region: region)
                guard snapshot.window.frame == before.window.frame else { throw ExternalOCRCaptureError.windowUnavailable }
                status = String(localized: "Recognizing external window…")
                let provider = MangaOCRProviders.provider(providerID, modelDirectory: directory)
                let result = try await provider.recognize(snapshot.image, language: language, rightToLeft: language == .japanese)
                try Task.checkCancellation()
                guard generation == token else { return }
                let validation = Validation(snapshot: snapshot, baseline: baseline, profileID: profile.id,
                    region: region, token: token, provider: provider, reference: result, language: language)
                try await validate(validation, allowRecheck: false)
                guard generation == token else { return }
                guard !result.page.blocks.isEmpty else {
                    status = String(localized: "No text was detected in the selected window.")
                    return
                }
                try overlay.show(page: result.page, screenFrame: snapshot.screenFrame,
                    contentLanguage: profile.language, scanLength: userConfig.scanLength, onDismiss: { [weak self] in self?.stop() }) { [weak self] selection, anchor in
                        self?.lookup(selection, anchor: anchor, validation: validation)
                    }
                overlayVisible = true
                status = String(localized: "Text is ready. Select text in the target window to look it up.")
                startMonitoring(validation)
            } catch is CancellationError {
            } catch {
                if generation == token { self.error = error.localizedDescription; status = "" }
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

    private final class Validation {
        let snapshot: ExternalOCRSnapshot
        var baseline: ExternalOCRFrameFingerprint
        let profileID: String
        let region: CGRect?
        let token: UUID
        let provider: any MangaOCRProvider
        let reference: MangaOCRProviderOutput
        let language: MangaOCRLanguage
        var pending: Task<Void, Error>?
        var revision = 0

        init(snapshot: ExternalOCRSnapshot, baseline: ExternalOCRFrameFingerprint, profileID: String,
             region: CGRect?, token: UUID, provider: any MangaOCRProvider,
             reference: MangaOCRProviderOutput, language: MangaOCRLanguage) {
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
                self.recheckTask = nil
                self.recheckDeadline?.cancel()
                self.recheckDeadline = nil
                self.isBusy = false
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
            let candidate = try await state.provider.recognize(image, language: state.language,
                rightToLeft: state.language == .japanese)
            try self.checkContext(state)
            guard ExternalOCRPageEquivalence.matches(reference: state.reference.page,
                signature: state.reference.metadata.signature, candidate: candidate.page,
                candidateSignature: candidate.metadata.signature) else { throw ExternalOCRSessionError.contentChanged }
            let confirmed = try await self.thumbnail(state)
            guard !current.differs(from: confirmed) else { throw ExternalOCRSessionError.contentChanged }
            state.baseline = confirmed
            state.revision += 1
            succeeded = true
            Logger(subsystem: "moe.shishamo.hoshi", category: "ExternalOCR").notice("content recheck accepted")
        }
        state.pending = operation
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

    private func lookup(_ selection: ExternalOCRSelection, anchor: CGRect, validation: Validation) {
        let request = UUID()
        lookupGeneration = request
        Task { [weak self] in
            guard let self, self.generation == validation.token, let userConfig = self.userConfig else { return }
            do {
                try await self.validate(validation)
                guard self.generation == validation.token, self.lookupGeneration == request else { return }
                QuickLookupPanelController.shared.present(text: selection.text, sentence: selection.sentence,
                    selectionUTF16Offset: selection.utf16Offset, profileID: validation.profileID, anchorRect: anchor, userConfig: userConfig)
            } catch ExternalOCRSessionError.notFrontmost {
                self.suspendOverlay(validation)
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
