import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct MangaOCRComparisonCommands: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandMenu("Tools") {
            Button("OCR Image Comparison") { openWindow(id: "ocr-comparison") }
            Button("External Window OCR") { openWindow(id: "external-ocr") }
        }
    }
}

/// A disposable comparison: no library import, OCR cache write, or automatic upload.
struct MangaOCRComparisonView: View {
    @State private var imageData: Data?
    @State private var image: NSImage?
    @State private var filename = ""
    @State private var preferences = MangaOCRPreferences.shared
    @State private var providers = Set(MangaOCRProviderID.allCases.filter { $0 != .oxr })
    @State private var language: MangaOCRLanguage = .japanese
    @State private var rightToLeft = true
    @State private var runs: [MangaOCRComparisonRun] = []
    @State private var partials: [MangaOCRComparisonProgress] = []
    @State private var report: MangaOCRComparisonReport?
    @State private var selectedRunID: UUID?
    @State private var error: String?
    @State private var task: Task<Void, Never>?
    @State private var generation = UUID()
    @State private var activeTaskID: UUID?
    private let runner = MangaOCRComparisonRunner()

    private var invalidPaddleAddress: Bool {
        (try? MangaPaddleOCRSettings.recognitionURL(for: preferences.paddleServiceURL)) == nil
    }
    private var invalidOXRAddress: Bool { (try? MangaOXRSettings.endpoint(for: preferences.oxrServiceURL)) == nil }

    private var selectedPage: MangaOCRPageResult? {
        runs.first(where: { $0.id == selectedRunID })?.output?.page
            ?? partials.first(where: { $0.id == selectedRunID })?.page
    }

    var body: some View {
        @Bindable var preferences = preferences
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Button("Choose Image…", systemImage: "photo") { chooseImage() }
                Text(filename).lineLimit(1).truncationMode(.middle)
                Spacer()
                Button("Export Comparison…", systemImage: "square.and.arrow.up") { exportReport() }
                    .disabled(report == nil)
            }
            HStack(spacing: 16) {
                ForEach(MangaOCRProviderID.allCases, id: \.self) { provider in
                    Toggle(provider.title, isOn: Binding(
                        get: { providers.contains(provider) },
                        set: { enabled in
                            if enabled { providers.insert(provider) } else { providers.remove(provider) }
                        }
                    ))
                }
            }
            .disabled(task != nil)
            HStack {
                Picker("Recognition Language", selection: $language) {
                    Text("Japanese").tag(MangaOCRLanguage.japanese)
                    Text("English").tag(MangaOCRLanguage.english)
                }
                .frame(width: 240)
                .disabled(task != nil)
                Toggle("Right-to-left Reading Order", isOn: $rightToLeft).disabled(task != nil)
                Spacer()
                if task != nil {
                    ProgressView().controlSize(.small)
                    Button("Stop Waiting") { cancel() }
                }
                Button("Compare Image") { start() }
                    .buttonStyle(.borderedProminent)
                    .disabled(imageData == nil || providers.isEmpty || task != nil || (providers.contains(.paddleVL) && invalidPaddleAddress) || (providers.contains(.oxr) && invalidOXRAddress))
            }
            if providers.contains(where: { $0.requiresLocalModels }) {
                HStack {
                    Button("Local Model Directory…", systemImage: "folder") { chooseModelDirectory() }
                        .disabled(task != nil)
                    Text(preferences.modelDirectory?.path ?? MangaOCRModelStore.shared.directory.path)
                        .font(.caption).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                    if preferences.modelDirectory != nil {
                        Button("Use Default Directory") {
                            do { try preferences.setModelDirectory(nil); clearResults() }
                            catch { self.error = error.localizedDescription }
                        }
                        .disabled(task != nil)
                    }
                }
            }
            Picker("OCR Processing Mode", selection: $preferences.processingMode) {
                Text("Progressive Results").tag(MangaOCRProcessingMode.perRegion)
                Text("Whole-page Results").tag(MangaOCRProcessingMode.wholePage)
            }
            .disabled(task != nil)
            Text("Progressive mode shows completed regions. PaddleOCR uses up to four overlapping image areas. Whole-page mode displays text after recognition; local engines may still process regions internally.")
                .font(.caption).foregroundStyle(.secondary)
            Text("MangaOCR and PP-OCRv6 CTC support Japanese here. Use Apple Vision or PaddleOCR-VL for English.")
                .font(.caption).foregroundStyle(.secondary)
            if providers.contains(.paddleVL) {
                TextField("PaddleOCR Server", text: $preferences.paddleServiceURL)
                    .textFieldStyle(.roundedBorder).disabled(task != nil)
                if invalidPaddleAddress {
                    Text("Enter a valid HTTP or HTTPS PaddleOCR server address without credentials, a path, query, or fragment.")
                        .font(.caption).foregroundStyle(.red)
                }
                if preferences.processingMode == .perRegion {
                    Text("PaddleOCR sends up to four overlapping image areas to your configured server one at a time. No local OCR models are required.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("Whole-page PaddleOCR sends the selected image to your configured server for recognition. No local OCR models are required.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            if providers.contains(.oxr) {
                OXRServerSettingsView(preferences: preferences, disabled: task != nil)
            }
            if preferences.processingMode == .perRegion {
                Text("Recognized blocks appear as they finish. Apple Vision may recognize the whole page if its optional detector is unavailable.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text("Stopping a comparison discards its results; inference already running may continue.")
                .font(.caption).foregroundStyle(.secondary)
            if let error { Text(error).foregroundStyle(.red).textSelection(.enabled) }
            Divider()
            HSplitView {
                preview.frame(minWidth: 300, maxWidth: .infinity, maxHeight: .infinity)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 20) {
                        if runs.isEmpty && partials.isEmpty {
                            Text("Choose an image and compare the selected OCR providers.")
                                .foregroundStyle(.secondary)
                        }
                        ForEach(MangaOCRProviderID.allCases, id: \.self) { provider in
                            if let run = runs.first(where: { $0.providerID == provider }) {
                                resultCard(run)
                            } else if let partial = partials.first(where: { $0.providerID == provider }) {
                                partialCard(partial)
                            }
                        }
                    }
                    .padding(12)
                }
                .frame(minWidth: 320, idealWidth: 400)
            }
            if let report {
                Text("SHA-256: \(report.imageSHA256)")
                    .font(.caption.monospaced()).textSelection(.enabled)
            }
        }
        .padding(20)
        .frame(minWidth: 850, minHeight: 600)
        .onChange(of: preferences.processingMode) { _, _ in cancel(); clearResults() }
        .onChange(of: preferences.selectionRevision) { _, _ in cancel(); clearResults() }
        .onChange(of: preferences.paddleServiceURL) { _, _ in if providers.contains(.paddleVL) { cancel(); clearResults() } }
        .onChange(of: preferences.oxrServiceURL) { _, _ in if providers.contains(.oxr) { cancel(); clearResults() } }
        .onChange(of: preferences.oxrCredentialRevision) { _, _ in if providers.contains(.oxr) { cancel(); clearResults() } }
        .onDisappear { cancel() }
    }

    private var preview: some View {
        GeometryReader { geometry in
            if let image {
                let scale = min(geometry.size.width / image.size.width, geometry.size.height / image.size.height)
                let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
                ZStack(alignment: .topLeading) {
                    Image(nsImage: image).resizable().frame(width: size.width, height: size.height)
                    if let page = selectedPage {
                        let sx = size.width / page.imageSize.width
                        let sy = size.height / page.imageSize.height
                        Path { path in
                            for block in page.blocks {
                                path.addRect(CGRect(x: block.box.minX * sx, y: block.box.minY * sy,
                                                    width: block.box.width * sx, height: block.box.height * sy))
                            }
                        }
                        .stroke(.red, lineWidth: 1)
                        .allowsHitTesting(false)
                    }
                }
                .frame(width: geometry.size.width, height: geometry.size.height)
            } else {
                ContentUnavailableView("No Comparison Image", systemImage: "photo")
                    .frame(width: geometry.size.width, height: geometry.size.height)
            }
        }
    }

    private func resultCard(_ run: MangaOCRComparisonRun) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button(run.providerID.title) { selectedRunID = run.id }
                    .font(.headline)
                Spacer()
                Text("\(run.elapsedSeconds, format: .number.precision(.fractionLength(2))) s")
            }
            if let output = run.output {
                Text(output.metadata.pipeline).font(.caption).textSelection(.enabled)
                Text(output.metadata.device).font(.caption).foregroundStyle(.secondary)
                Text(output.metadata.signature).font(.caption.monospaced()).textSelection(.enabled)
                if let fallback = output.metadata.fallback {
                    Text(fallback).font(.caption).foregroundStyle(.orange).textSelection(.enabled)
                }
                if let failures = output.regionFailures, !failures.isEmpty {
                    Text("Incomplete Recognition").font(.caption).foregroundStyle(.orange)
                    ForEach(Array(failures.enumerated()), id: \.offset) { _, failure in
                        Text("Region \(failure.index): \(failure.message)")
                            .font(.caption).foregroundStyle(.red).textSelection(.enabled)
                    }
                } else {
                    Text("Recognition Complete").font(.caption).foregroundStyle(.secondary)
                }
                Text("Detected Blocks: \(output.page.blocks.count)").font(.caption)
                ForEach(Array(output.page.blocks.enumerated()), id: \.offset) { index, block in
                    HStack(alignment: .top) {
                        Text("\(index + 1).").foregroundStyle(.secondary)
                        Text(block.text).textSelection(.enabled)
                    }
                }
            } else if let error = run.error {
                Text(error).foregroundStyle(.red).textSelection(.enabled)
                if let partial = partials.first(where: { $0.id == run.id }) {
                    Text("Incomplete Recognition").font(.caption).foregroundStyle(.orange)
                    partialText(partial)
                }
            }
        }
    }

    private func partialCard(_ partial: MangaOCRComparisonProgress) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button(partial.providerID.title) { selectedRunID = partial.id }.font(.headline)
                Spacer()
                Text("\(partial.elapsedSeconds, format: .number.precision(.fractionLength(2))) s")
            }
            Text("Recognition in Progress").font(.caption).foregroundStyle(.secondary)
            partialText(partial)
        }
    }

    private func partialText(_ partial: MangaOCRComparisonProgress) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Processed Regions: \(partial.completed) / \(partial.total)").font(.caption)
            ForEach(Array(partial.page.blocks.enumerated()), id: \.offset) { index, block in
                HStack(alignment: .top) {
                    Text("\(index + 1).").foregroundStyle(.secondary)
                    Text(block.text).textSelection(.enabled)
                }
            }
        }
    }

    private func chooseImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard values.isRegularFile == true, let size = values.fileSize, size > 0, size <= 20 * 1024 * 1024 else {
                throw CocoaError(.fileReadTooLarge)
            }
            let data = try Data(contentsOf: url)
            guard data.count <= 20 * 1024 * 1024 else { throw CocoaError(.fileReadTooLarge) }
            let cgImage = try MangaOCRProviderImage.decode(data)
            cancel()
            imageData = data
            image = NSImage(cgImage: cgImage, size: CGSize(width: cgImage.width, height: cgImage.height))
            filename = url.lastPathComponent
            runs = []
            partials = []
            report = nil
            selectedRunID = nil
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    private func chooseModelDirectory() {
        guard task == nil else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = preferences.modelDirectory ?? MangaOCRModelStore.shared.directory
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do { try preferences.setModelDirectory(url); clearResults() }
        catch { self.error = error.localizedDescription }
    }

    private func clearResults() {
        generation = UUID()
        runs = []
        partials = []
        report = nil
        selectedRunID = nil
        error = nil
    }

    private func start() {
        guard task == nil, let data = imageData else { return }
        let token = UUID()
        generation = token
        activeTaskID = token
        runs = []
        partials = []
        report = nil
        selectedRunID = nil
        error = nil
        let selectedProviders = MangaOCRProviderID.allCases.filter { providers.contains($0) }
        let selectedLanguage = language
        let selectedDirection = rightToLeft
        let mode = preferences.processingMode
        var directory: URL?
        var directoryError: String?
        if selectedProviders.contains(where: { $0.requiresLocalModels }) {
            do { directory = try preferences.resolveModelDirectory() }
            catch { directoryError = error.localizedDescription }
        }
        let selectedDirectory = directory
        let selectedDirectoryError = directoryError
        task = Task {
            let scoped = selectedDirectory?.startAccessingSecurityScopedResource() ?? false
            defer { if scoped { selectedDirectory?.stopAccessingSecurityScopedResource() } }
            do {
                let result = try await runner.run(
                    data: data, providers: selectedProviders, language: selectedLanguage,
                    rightToLeft: selectedDirection, modelDirectory: selectedDirectory, processingMode: mode, modelDirectoryError: selectedDirectoryError,
                    onProgress: { partial in
                        try Task.checkCancellation()
                        try await MainActor.run {
                            guard generation == token else { throw CancellationError() }
                            if let index = partials.firstIndex(where: { $0.id == partial.id }) {
                                partials[index] = partial
                            } else { partials.append(partial) }
                            if selectedRunID == nil { selectedRunID = partial.id }
                        }
                        try Task.checkCancellation()
                    }, onResult: { run in
                        await MainActor.run {
                            guard generation == token else { return }
                            runs.append(run)
                            if run.output != nil { partials.removeAll(where: { $0.id == run.id }) }
                            if selectedRunID == nil, run.output != nil { selectedRunID = run.id }
                        }
                    })
                if generation == token, !Task.isCancelled { report = result }
            } catch is CancellationError {
                // Stopping discards results without promising to terminate backend inference.
            } catch {
                if generation == token { self.error = error.localizedDescription }
            }
            if activeTaskID == token {
                task = nil
                activeTaskID = nil
            }
        }
    }

    private func cancel() {
        generation = UUID()
        task?.cancel()
        runs = []
        partials = []
        report = nil
        selectedRunID = nil
    }

    private func exportReport() {
        guard let report else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "ocr-comparison.json"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try encoder.encode(report).write(to: url, options: .atomic)
        } catch { self.error = error.localizedDescription }
    }
}
