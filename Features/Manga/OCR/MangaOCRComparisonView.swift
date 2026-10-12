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
    @AppStorage(MangaPaddleOCRSettings.defaultsKey) private var paddleServiceURL = MangaPaddleOCRSettings.defaultServiceURL
    @State private var imageData: Data?
    @State private var image: NSImage?
    @State private var filename = ""
    @State private var modelDirectory: URL?
    @State private var providers = Set(MangaOCRProviderID.allCases)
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
        (try? MangaPaddleOCRSettings.recognitionURL(for: paddleServiceURL)) == nil
    }

    private var selectedPage: MangaOCRPageResult? {
        runs.first(where: { $0.id == selectedRunID })?.output?.page
            ?? partials.first(where: { $0.id == selectedRunID })?.page
    }

    var body: some View {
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
                    .disabled(imageData == nil || providers.isEmpty || task != nil || (providers.contains(.paddleVL) && invalidPaddleAddress))
            }
            if providers.contains(where: { $0 != .paddleVL }) {
                HStack {
                    Button("Local Model Directory…", systemImage: "folder") { chooseModelDirectory() }
                        .disabled(task != nil)
                    Text(modelDirectory?.path ?? MangaOCRModelStore.shared.directory.path)
                        .font(.caption).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                    if modelDirectory != nil {
                        Button("Use Default Directory") {
                            modelDirectory = nil
                            clearResults()
                        }
                        .disabled(task != nil)
                    }
                }
            }
            Text("MangaOCR and PP-OCRv6 CTC support Japanese here. Use Apple Vision or PaddleOCR-VL for English.")
                .font(.caption).foregroundStyle(.secondary)
            if providers.contains(.paddleVL) {
                TextField("PaddleOCR Server", text: $paddleServiceURL)
                    .textFieldStyle(.roundedBorder).disabled(task != nil)
                if invalidPaddleAddress {
                    Text("Enter a valid HTTP or HTTPS PaddleOCR server address without credentials, a path, query, or fragment.")
                        .font(.caption).foregroundStyle(.red)
                }
                Text("PaddleOCR uses macOS Vision to locate text without downloading local OCR models. Detected text regions are sent one at a time to your configured server; remote servers receive screenshots.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text("Recognized blocks appear as they finish. Apple Vision may recognize the whole page if its optional detector is unavailable.")
                .font(.caption).foregroundStyle(.secondary)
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
        .onChange(of: paddleServiceURL) { _, _ in if providers.contains(.paddleVL) { cancel(); clearResults() } }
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
            Text("Recognized Blocks: \(partial.completed) / \(partial.total)").font(.caption)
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
        panel.directoryURL = modelDirectory ?? MangaOCRModelStore.shared.directory
        guard panel.runModal() == .OK, let url = panel.url else { return }
        modelDirectory = url
        clearResults()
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
        let directory = modelDirectory
        task = Task {
            let scoped = directory?.startAccessingSecurityScopedResource() ?? false
            defer { if scoped { directory?.stopAccessingSecurityScopedResource() } }
            do {
                let result = try await runner.run(
                    data: data, providers: selectedProviders, language: selectedLanguage,
                    rightToLeft: selectedDirection, modelDirectory: directory,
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
