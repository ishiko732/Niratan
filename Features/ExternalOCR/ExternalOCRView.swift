import AppKit
import SwiftUI

struct ExternalOCRView: View {
    var onClose: (() -> Void)? = nil
    @State private var preferences = MangaOCRPreferences.shared
    @State private var preferencesError: String?
    @State private var advancedExpanded = false
    @State private var errorsExpanded = false
    @Environment(UserConfig.self) private var userConfig
    @Environment(ExternalOCRSession.self) private var session

    private var invalidPaddleAddress: Bool {
        (try? MangaPaddleOCRSettings.recognitionURL(for: preferences.paddleServiceURL)) == nil
    }
    private var invalidOXRAddress: Bool { (try? MangaOXRSettings.endpoint(for: preferences.oxrServiceURL)) == nil }
    private var canStart: Bool {
        session.permissionGranted && session.selectedWindowID != nil && !session.isBusy
            && !(session.providerID == .paddleVL && invalidPaddleAddress)
            && !(session.providerID == .oxr && invalidOXRAddress)
    }
    private var canStop: Bool {
        session.isBusy || session.overlayVisible || session.overlaySuspended || session.followActive
    }
    private var isPaused: Bool {
        session.recognitionPaused || (!session.isBusy && session.overlaySuspended)
    }
    private var stateLabel: LocalizedStringKey {
        if isPaused { return "OCR Paused" }
        if session.isBusy { return "Recognizing…" }
        if session.overlayVisible { return "Ready for Selection" }
        return session.followActive ? "Following" : "Ready to Start"
    }
    private var outlineColor: Binding<Color> {
        Binding(get: {
            let components = ColorHexCodec.components(hexString: preferences.outlineColorHex)!
            return Color(.sRGB, red: Double(components.red), green: Double(components.green), blue: Double(components.blue), opacity: 1)
        }, set: { color in
            guard let rgb = NSColor(color).usingColorSpace(.sRGB) else { return }
            preferences.outlineColorHex = String(ColorHexCodec.hexString(
                red: rgb.redComponent, green: rgb.greenComponent, blue: rgb.blueComponent, alpha: 1).dropFirst())
        })
    }

    var body: some View {
        @Bindable var session = session
        @Bindable var preferences = preferences
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("External OCR").font(.title3.bold())
                Spacer()
                Circle().fill(isPaused ? Color.secondary : session.isBusy ? Color.orange : session.overlayVisible || session.followActive ? Color.green : Color.secondary)
                    .frame(width: 7, height: 7)
                Text(stateLabel)
                    .font(.caption).foregroundStyle(.secondary)
                ExternalOCRRecognitionTiming()
                if let onClose {
                    Button("Close", systemImage: "xmark", action: onClose)
                        .labelStyle(.iconOnly)
                        .buttonStyle(.plain)
                        .help(Text("Close"))
                }
            }
            .padding(.horizontal, 20).padding(.top, 20).padding(.bottom, 12)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if !session.permissionGranted {
                        Button("Allow Screen Recording", systemImage: "record.circle") {
                            Task { await session.requestPermission() }
                        }
                    }
                    HStack(spacing: 10) {
                        Text("Target Window").font(.callout).frame(width: 80, alignment: .leading)
                        targetPicker.disabled(session.isBusy)
                        Button("Refresh Windows", systemImage: "arrow.clockwise") {
                            Task { await session.refreshWindows(); await session.refreshTargetPreview() }
                        }
                        .labelStyle(.iconOnly).disabled(session.isBusy)
                    }
                    preview
                    HStack {
                        Text("OCR Provider").font(.callout).frame(width: 80, alignment: .leading)
                        Picker("OCR Provider", selection: $session.providerID) {
                            ForEach(MangaOCRProviderID.allCases, id: \.self) { provider in
                                Text(verbatim: provider.title).tag(provider)
                            }
                        }
                        .labelsHidden().frame(maxWidth: .infinity, alignment: .leading).disabled(session.isBusy)
                    }
                    HStack {
                        Text("OCR Processing Mode").font(.callout).frame(width: 80, alignment: .leading)
                        Picker("OCR Processing Mode", selection: $preferences.processingMode) {
                            Text(LocalizedStringKey(session.providerID == .paddleVL ? "Per Area" : "Per Region"))
                                .tag(MangaOCRProcessingMode.perRegion)
                            Text("Whole Page").tag(MangaOCRProcessingMode.wholePage)
                        }
                        .pickerStyle(.segmented).labelsHidden().frame(maxWidth: .infinity, alignment: .leading).disabled(session.isBusy)
                    }
                    if session.providerID == .oxr {
                        HStack { Text("OXR sends images to:"); Text(verbatim: preferences.oxrServiceURL).textSelection(.enabled) }
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    HStack {
                        Text("Automatically Recognize Page Turns").font(.callout)
                        Spacer()
                        Toggle("Automatically Recognize Page Turns", isOn: $session.autoFollowEnabled)
                            .labelsHidden().toggleStyle(.switch).disabled(session.isBusy)
                    }
                    Divider()
                    Button {
                        advancedExpanded.toggle()
                    } label: {
                        HStack {
                            Image(systemName: advancedExpanded ? "chevron.down" : "chevron.right")
                                .font(.caption)
                            Text("Advanced Settings")
                            Spacer()
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityValue(Text(advancedExpanded ? "Expanded" : "Collapsed"))
                    if advancedExpanded {
                        advancedSettings
                    }
                    if !session.status.isEmpty {
                        Text(session.status).font(.caption).foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    if let error = session.error ?? preferencesError {
                        DisclosureGroup("Error Details", isExpanded: $errorsExpanded) {
                            Text(error).font(.caption).foregroundStyle(.red).textSelection(.enabled).padding(.top, 8)
                        }
                        .foregroundStyle(.red)
                    }
                }
                .padding(.horizontal, 20).padding(.bottom, 16)
            }
            Divider()
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    if canStop {
                        Button { session.stop() } label: {
                            Label("Stop OCR", systemImage: "stop.fill")
                                .frame(maxWidth: .infinity).frame(height: 32)
                        }
                        .buttonStyle(.bordered)
                        Button { session.recognizeAgain() } label: {
                            Label("Recognize Again", systemImage: "arrow.clockwise")
                                .frame(maxWidth: .infinity).frame(height: 32)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!session.permissionGranted || session.selectedWindowID == nil
                            || (session.providerID == .paddleVL && invalidPaddleAddress)
                            || (session.providerID == .oxr && invalidOXRAddress))
                    } else {
                        Button { session.recognize() } label: {
                            Label("Start Recognition", systemImage: "text.viewfinder")
                                .frame(maxWidth: .infinity).frame(height: 32)
                        }
                        .buttonStyle(.borderedProminent).disabled(!canStart)
                    }
                }
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Text(LocalizedStringKey(preferences.processingMode == .perRegion
                        ? (session.providerID == .paddleVL ? "Select text as soon as its area finishes." : "Select text as soon as its region finishes.")
                        : "Text appears when the selected page finishes."))
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if let shortcut = userConfig.effectiveShortcutBinding(for: GlobalShortcutActions.captureExternalOCR)?.label {
                        Text(verbatim: shortcut).monospaced()
                            .help(Text("Start or Repeat External OCR"))
                    }
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            .padding(20)
        }
        .frame(width: 420)
        // Keep disclosure animation inside the scroll view, without resizing the native popover.
        .frame(height: min(560,
                           max(420, (NSScreen.main?.visibleFrame.height ?? 800) - 140)))
        .task {
            session.configure(userConfig: userConfig)
            await session.refreshWindows()
            if session.selectedWindowID != nil { await session.refreshTargetPreview() }
        }
        .onChange(of: session.error) { _, error in if error != nil { errorsExpanded = true } }
        .onChange(of: preferencesError) { _, error in if error != nil { errorsExpanded = true } }
    }

    private var targetPicker: some View {
        let selected = session.windows.first(where: { $0.id == session.selectedWindowID })
        return Menu {
            Button("Choose a Window") { session.selectedWindowID = nil }
            ForEach(session.windows) { window in
                Button { session.selectedWindowID = window.id } label: {
                    Label {
                        Text(verbatim: "\(window.ownerName) — \(window.title)")
                    } icon: {
                        Image(systemName: window.id == session.selectedWindowID ? "checkmark" : "macwindow")
                    }
                }
            }
        } label: {
            HStack(spacing: 6) {
                if let selected, let icon = NSRunningApplication(processIdentifier: selected.ownerPID)?.icon {
                    Image(nsImage: icon).resizable().frame(width: 18, height: 18)
                }
                if let selected { Text(verbatim: selected.ownerName).lineLimit(1) }
                else { Text("Choose a Window") }
                Spacer(minLength: 0)
            }
        }
        .menuStyle(.borderedButton)
        .accessibilityLabel(Text("Target Window"))
        .help(selected?.title ?? String(localized: "Choose a Window"))
    }

    private var preview: some View {
        ZStack(alignment: .bottomTrailing) {
            RoundedRectangle(cornerRadius: 12).fill(Color.primary.opacity(0.035))
            if let snapshot = session.targetPreview {
                GeometryReader { geometry in
                    let size = CGSize(width: snapshot.image.width, height: snapshot.image.height)
                    let scale = min(geometry.size.width / size.width, geometry.size.height / size.height)
                    let fitted = CGSize(width: size.width * scale, height: size.height * scale)
                    ZStack(alignment: .topLeading) {
                        Image(decorative: snapshot.image, scale: 1).resizable()
                            .frame(width: fitted.width, height: fitted.height)
                        if let region = session.recognitionRegion {
                            Path { path in
                                path.addRect(CGRect(x: region.minX * fitted.width, y: region.minY * fitted.height,
                                    width: region.width * fitted.width, height: region.height * fitted.height))
                            }
                            .stroke(outlineColor.wrappedValue, lineWidth: 2)
                        }
                    }
                    .frame(width: fitted.width, height: fitted.height)
                    .frame(width: geometry.size.width, height: geometry.size.height)
                }
                .padding(6)
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "macwindow").font(.title2).foregroundStyle(.secondary)
                    Text("Choose a window to preview").font(.caption).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Button("Select Region", systemImage: "viewfinder") { session.prepareRegion() }
                .controlSize(.small).padding(10)
                .disabled(!session.permissionGranted || session.selectedWindowID == nil || session.isBusy)
        }
        .frame(height: 154).clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private var advancedSettings: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("Outline Color").font(.caption)
                ForEach(["FF3B30", "007AFF", "34C759", "FF9500", "AF52DE"], id: \.self) { hex in
                    Button {
                        preferences.outlineColorHex = hex
                    } label: {
                        let components = ColorHexCodec.components(hexString: hex)!
                        Circle().fill(Color(.sRGB, red: Double(components.red), green: Double(components.green), blue: Double(components.blue), opacity: 1))
                            .frame(width: 19, height: 19)
                            .padding(3)
                            .overlay(Circle().stroke(preferences.outlineColorHex == hex ? Color.accentColor : .clear, lineWidth: 2))
                    }
                    .buttonStyle(.plain).accessibilityLabel(Text("Outline color: \(hex)"))
                }
                ColorPicker("Custom Outline Color", selection: outlineColor, supportsOpacity: false)
                    .labelsHidden().frame(width: 24)
                Spacer(minLength: 0)
                Button("Reset") { preferences.outlineColorHex = MangaOCRPreferences.defaultOutlineColorHex }
                    .font(.caption).buttonStyle(.link)
            }
            if session.providerID == .paddleVL {
                TextField("PaddleOCR Server", text: $preferences.paddleServiceURL)
                    .nativeSettingsTextField().disabled(session.isBusy || session.followActive)
                if invalidPaddleAddress {
                    Text("Enter a valid HTTP or HTTPS server address.").font(.caption).foregroundStyle(.red)
                }
                Text(LocalizedStringKey(preferences.processingMode == .perRegion
                    ? "Up to four overlapping image areas are sent to this server one at a time."
                    : "The selected image is sent to this server for recognition."))
                    .font(.caption).foregroundStyle(.secondary)
            } else if session.providerID == .oxr {
                OXRServerSettingsView(preferences: preferences, disabled: session.isBusy || session.followActive)
            } else {
                Button("Local Model Folder…", systemImage: "folder") { chooseModels() }.disabled(session.isBusy)
                Text(verbatim: preferences.modelDirectory?.path ?? MangaOCRModelStore.shared.directory.path)
                    .font(.caption).lineLimit(2).textSelection(.enabled)
            }
            if session.recognitionRegion != nil {
                Button("Use Entire Window") { session.resetRegion() }.disabled(session.isBusy)
            }
            Text("New pages are recognized after they become stable. Local engines may still process regions internally.")
                .font(.caption).foregroundStyle(.secondary)
            if session.selectedWindowID != nil && session.shortcutStatus != .registered {
                Text("The capture shortcut could not be registered. Change it in Keyboard Shortcuts settings.")
                    .font(.caption).foregroundStyle(.orange)
            }
        }
    }

    private func chooseModels() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try preferences.setModelDirectory(url); preferencesError = nil }
        catch { preferencesError = error.localizedDescription }
    }
}

// Only this label refreshes each second; preview and controls do not participate in the timer.
private struct ExternalOCRRecognitionTiming: View {
    @Environment(ExternalOCRSession.self) private var session

    var body: some View {
        Group {
            if let startedAt = session.recognitionStartedAt {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    label(max(0, context.date.timeIntervalSince(startedAt)))
                }
            } else if let elapsed = session.recognitionElapsedSeconds {
                label(elapsed)
            }
        }
        .font(.caption.monospacedDigit())
        .foregroundStyle(.secondary)
    }

    private func label(_ elapsed: TimeInterval) -> some View {
        Text(verbatim: String(format: String(localized: "OCR elapsed: %.1f s"), elapsed))
    }
}
