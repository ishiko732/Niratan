import SwiftUI

struct OXRServerSettingsView: View {
    @Bindable var preferences: MangaOCRPreferences
    let disabled: Bool
    @State private var keyDraft = ""
    @State private var keyStored = false
    @State private var error: String?

    private var endpoint: URL? { try? MangaOXRSettings.endpoint(for: preferences.oxrServiceURL) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                TextField("OXR Base URL", text: $preferences.oxrServiceURL)
                    .nativeSettingsTextField()
                Menu("OXR Service") {
                    Button("Local OXR") { preferences.oxrServiceURL = "http://100.77.59.20:19087/v1" }
                    Button("Free OXR API") { preferences.oxrServiceURL = "https://free-oxr.somark.ai/api/v1" }
                    Button("Free OXR API (China)") { preferences.oxrServiceURL = "https://free-oxr.somark.cn/api/v1" }
                    Button("SoMark API") { preferences.oxrServiceURL = "https://somark.ai/api/v1" }
                }
            }
            if endpoint == nil {
                Text("Enter a valid HTTP or HTTPS OXR base URL without credentials, query, or fragment.")
                    .font(.caption).foregroundStyle(.red)
            }
            HStack {
                SecureField("OXR API Key", text: $keyDraft)
                    .nativeSettingsTextField()
                Button("Save") {
                    do {
                        guard let endpoint else { throw MangaOXRError.invalidURL }
                        try MangaOXRCredentials.save(keyDraft, endpoint: endpoint)
                        keyDraft = ""; keyStored = true; error = nil
                        preferences.oxrCredentialDidChange()
                    } catch { self.error = error.localizedDescription }
                }
                .disabled(keyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || endpoint == nil)
                Button("Remove") {
                    do {
                        guard let endpoint else { throw MangaOXRError.invalidURL }
                        try MangaOXRCredentials.remove(endpoint)
                        keyStored = false; error = nil
                        preferences.oxrCredentialDidChange()
                    } catch { self.error = error.localizedDescription }
                }
                .disabled(!keyStored || endpoint == nil)
            }
            Text(keyStored ? "OXR API key saved for this address." : "No OXR API key saved for this address.")
                .font(.caption).foregroundStyle(.secondary)
            Text("The selected image is sent to the OXR server. Free OXR and local servers do not require a key; SoMark requires an API key. After page recognition, up to 16 detected vertical columns are sent again for correction; progressive mode updates each region as it finishes.")
                .font(.caption).foregroundStyle(.secondary)
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
        }
        .disabled(disabled)
        .task(id: preferences.oxrServiceURL) {
            keyDraft = ""
            error = nil
            refreshKeyStatus()
        }
        .onChange(of: preferences.oxrCredentialRevision) { _, _ in refreshKeyStatus() }
    }

    private func refreshKeyStatus() {
        do { keyStored = try endpoint.map { try MangaOXRCredentials.read($0) != nil } ?? false }
        catch { keyStored = false; self.error = error.localizedDescription }
    }
}
