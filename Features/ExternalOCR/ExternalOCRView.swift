import AppKit
import SwiftUI

struct ExternalOCRView: View {
    @Environment(UserConfig.self) private var userConfig
    @Environment(ExternalOCRSession.self) private var session

    var body: some View {
        @Bindable var session = session
        VStack(alignment: .leading, spacing: 18) {
            Text("External Window OCR").font(.title2.bold())
            Text("Choose a window, capture its text, then select a word directly over that window. Nothing is added to your library.")
                .foregroundStyle(.secondary)
            if !session.permissionGranted {
                Button("Allow Screen Recording") { Task { await session.requestPermission() } }
                Text("Screen recording permission is required for the selected window. Accessibility permission is not needed for OCR selection.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Picker("Target Window", selection: $session.selectedWindowID) {
                    Text("Choose a Window").tag(Optional<CGWindowID>.none)
                    ForEach(session.windows) { window in
                        Text(verbatim: "\(window.ownerName) — \(window.title)").tag(Optional(window.id))
                    }
                }
                .disabled(session.isBusy)
                Button("Refresh Windows", systemImage: "arrow.clockwise") { Task { await session.refreshWindows() } }
                    .disabled(session.isBusy)
            }
            HStack {
                Button("Select Recognition Area…") { session.prepareRegion() }
                    .disabled(!session.permissionGranted || session.selectedWindowID == nil || session.isBusy)
                Text(LocalizedStringKey(session.recognitionRegion == nil ? "Entire Window" : "Selected Text Area"))
                    .font(.caption).foregroundStyle(.secondary)
                if session.recognitionRegion != nil {
                    Button("Use Entire Window") { session.resetRegion() }.disabled(session.isBusy)
                }
            }
            Picker("OCR Provider", selection: $session.providerID) {
                ForEach(MangaOCRProviderID.allCases, id: \.self) { provider in
                    Text(verbatim: provider.title).tag(provider)
                }
            }
            .disabled(session.isBusy)
            HStack {
                Button("Local Model Folder…") { chooseModels() }
                    .disabled(session.isBusy)
                Text(verbatim: session.modelDirectory?.path ?? MangaOCRModelStore.shared.directory.path)
                    .font(.caption).lineLimit(2).textSelection(.enabled)
            }
            Text("Uses the active Profile’s language and dictionaries. PaddleOCR uses the local service at 127.0.0.1:19086.")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("Capture Window Text", systemImage: "text.viewfinder") { session.recognize() }
                    .buttonStyle(.borderedProminent)
                    .disabled(!session.permissionGranted || session.selectedWindowID == nil || session.isBusy)
                Button(LocalizedStringKey(session.isBusy ? "Stop Waiting" : "Hide Text Layer")) { session.stop() }
                    .disabled(!session.isBusy && !session.overlayVisible && !session.overlaySuspended)
                if session.isBusy { ProgressView().controlSize(.small) }
            }
            if session.selectedWindowID != nil {
                Text("Capture shortcut: \(userConfig.effectiveShortcutBinding(for: GlobalShortcutActions.captureExternalOCR)?.label ?? "—")")
                    .font(.callout)
                if session.shortcutStatus != .registered {
                    Text("The capture shortcut could not be registered. Change it in Keyboard Shortcuts settings.")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
            if !session.status.isEmpty { Text(session.status).textSelection(.enabled) }
            if let error = session.error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            Spacer(minLength: 0)
            Text("Switching away pauses the text layer. Returning to an unchanged window restores it without OCR. A changed page needs a new capture.")
                .font(.caption).foregroundStyle(.secondary)
            Text("While the text layer is active, only the selected window is checked for changes. Screenshots stay in memory.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(24)
        .frame(minWidth: 620, minHeight: 500)
        .task { session.configure(userConfig: userConfig); await session.refreshWindows() }
        .onChange(of: userConfig.effectiveShortcutBinding(for: GlobalShortcutActions.captureExternalOCR)) { _, _ in session.refreshShortcut() }
        .onChange(of: session.providerID) { _, _ in session.stop() }
        .onDisappear { session.endSession() }
        .sheet(item: Binding(get: { session.regionPreview }, set: { _ in session.dismissRegionPicker() })) { preview in
            ExternalOCRRegionPicker(image: preview.image,
                onSelect: { session.selectRegion($0) }, onCancel: { session.dismissRegionPicker() })
        }
    }

    private func chooseModels() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        session.stop()
        session.modelDirectory = url
    }
}
