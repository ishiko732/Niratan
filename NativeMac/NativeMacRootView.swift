import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct NativeMacRootView: View {
    @Environment(UserConfig.self) private var userConfig
    @Environment(ReaderWindowCoordinator.self) private var readerWindowCoordinator
    @Environment(MangaWindowCoordinator.self) private var mangaWindowCoordinator
    @Environment(VideoWindowCoordinator.self) private var videoWindowCoordinator
    @Environment(ExternalOCRSession.self) private var externalOCRSession
    @State private var bookshelfViewModel = BookshelfViewModel()
    @State private var mangaLibraryViewModel = MangaLibraryViewModel()
    @State private var selection: NativeMacSection? = .bookshelf
    @State private var pendingImportURL: URL?
    @State private var pendingRemoteImportURL: URL?
    @State private var externalOCRPresented = false
    @State private var dictionaryRequest: NativeDictionaryOpenRequest?

    var body: some View {
        rootContent
    }

    private var rootContent: some View {
        NavigationSplitView {
            NativeMacSidebarView(selection: $selection)
        } detail: {
            Group {
                NativeMacDetailView(
                    section: selectedSection,
                    bookshelfViewModel: bookshelfViewModel,
                    mangaLibraryViewModel: mangaLibraryViewModel,
                    onOpenBook: openBook,
                    onOpenManga: openManga,
                    pendingImportURL: $pendingImportURL,
                    pendingRemoteImportURL: $pendingRemoteImportURL,
                    dictionaryRequest: dictionaryRequest,
                    onOpenVideo: openVideoWindow,
                    onOpenRemoteVideo: openRemoteVideoWindow
                )
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("External OCR", systemImage: "text.viewfinder") { externalOCRPresented.toggle() }
                    .labelStyle(.titleAndIcon)
                    .accessibilityLabel(Text("External OCR"))
                    .foregroundStyle(externalOCRPresented ? Color.accentColor : Color.primary)
                    .background {
                        ExternalOCRControlsPopover(isPresented: $externalOCRPresented) {
                            ExternalOCRView(onClose: { externalOCRPresented = false })
                                .environment(userConfig)
                                .environment(externalOCRSession)
                        }
                    }
            }
        }
        .toolbar(.visible, for: .windowToolbar)
        .toolbarBackgroundVisibility(windowToolbarBackgroundVisibility, for: .windowToolbar)
        .task {
            await bookshelfViewModel.prepareInitialPresentation()
        }
        .task {
            mangaLibraryViewModel.load()
        }
        .onChange(of: bookshelfViewModel.books.count, initial: true) {
            FushiProgressCoordinator.shared.syncAllOnLaunchIfNeeded(books: bookshelfViewModel.books)
        }
        // Lives on the main window rather than the bookshelf so a conflict found at
        // launch or after a book closes is asked about whichever section is open.
        .sheet(isPresented: fushiConflictPromptBinding) {
            FushiConflictSheet(includePostponed: false) {
                FushiProgressCoordinator.shared.bookshelfPromptRequested = false
            }
        }
        .onOpenURL(perform: handleOpenURL)
        .nativeUpdatePresentation()
    }

    private var fushiConflictPromptBinding: Binding<Bool> {
        Binding(
            get: {
                let coordinator = FushiProgressCoordinator.shared
                return coordinator.bookshelfPromptRequested && !coordinator.bookshelfConflicts.isEmpty
            },
            set: { isPresented in
                if !isPresented {
                    FushiProgressCoordinator.shared.bookshelfPromptRequested = false
                }
            }
        )
    }

    private var selectedSection: NativeMacSection {
        return selection ?? .bookshelf
    }

    private var windowToolbarBackgroundVisibility: Visibility {
        return .hidden
    }

    private func handleOpenURL(_ url: URL) {
        guard let route = AppOpenURLRoute(url: url) else {
            return
        }

        switch route {
        case .localFile(let url):
            if VideoMediaTypes.isMediaFile(url) {
                openVideoWindow(with: url)
                return
            }
            selection = .bookshelf
            pendingImportURL = url
        case .dictionarySearch(let query):
            selection = .dictionary
            dictionaryRequest = NativeDictionaryOpenRequest(query: query)
        case .remoteBook(let url):
            selection = .bookshelf
            pendingRemoteImportURL = url
        }
    }

    private func openVideoWindow(with url: URL, subtitleURL: URL? = nil) {
        openVideoWindow(
            source: .localFile(url),
            subtitleURL: subtitleURL,
            startsFromBeginning: false
        )
    }

    private func openVideoWindow(
        source: VideoPlaybackSource,
        subtitleURL: URL?,
        startsFromBeginning: Bool
    ) {
        VideoWindowPresenter.shared.open(
            source: source,
            subtitleURL: subtitleURL,
            startsFromBeginning: startsFromBeginning,
            coordinator: videoWindowCoordinator,
            userConfig: userConfig
        )
    }

    private func openRemoteVideoWindow(_ request: RemoteVideoWindowOpenRequest) {
        VideoWindowPresenter.shared.open(
            remoteRequest: request,
            coordinator: videoWindowCoordinator,
            userConfig: userConfig
        )
    }

    private func openBook(_ originalBook: BookMetadata) {
        let book = BookStorage.backfillBookLanguageIfNeeded(originalBook)
        if book != originalBook {
            openBook(book)
            return
        }

        ReaderWindowPresenter.shared.open(
            book: book,
            coordinator: readerWindowCoordinator,
            userConfig: userConfig
        )
    }

    private func openManga(
        _ item: MangaLibraryItem,
        _ source: MangaLibrarySource
    ) {
        MangaWindowPresenter.shared.open(
            item: item,
            source: source,
            coordinator: mangaWindowCoordinator,
            userConfig: userConfig
        )
    }

}

// Application-defined dismissal keeps the controls available while selecting external text.
private struct ExternalOCRControlsPopover<Content: View>: NSViewRepresentable {
    @Binding var isPresented: Bool
    @ViewBuilder var content: () -> Content

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ anchor: NSView, context: Context) {
        let coordinator = context.coordinator
        coordinator.isPresented = $isPresented
        if coordinator.popover.contentViewController == nil {
            let hosting = NSHostingController(rootView: content())
            hosting.sizingOptions = [.preferredContentSize]
            coordinator.popover.contentViewController = hosting
        }
        guard isPresented else {
            coordinator.popover.close()
            return
        }
        DispatchQueue.main.async {
            guard coordinator.isPresented?.wrappedValue == true,
                  anchor.window != nil, !coordinator.popover.isShown else { return }
            coordinator.observeAnchorWindow(anchor.window!)
            coordinator.popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
            coordinator.popover.contentViewController?.view.window?.hidesOnDeactivate = false
        }
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.close()
    }

    @MainActor final class Coordinator: NSObject, NSPopoverDelegate {
        let popover = NSPopover()
        var isPresented: Binding<Bool>?
        private var windowCloseObserver: NSObjectProtocol?

        override init() {
            super.init()
            popover.behavior = .applicationDefined
            popover.delegate = self
        }

        func observeAnchorWindow(_ window: NSWindow) {
            if let windowCloseObserver { NotificationCenter.default.removeObserver(windowCloseObserver) }
            windowCloseObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification, object: window, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.close() }
            }
        }

        func popoverDidClose(_ notification: Notification) {
            isPresented?.wrappedValue = false
        }

        func close() {
            isPresented?.wrappedValue = false
            popover.close()
            if let windowCloseObserver { NotificationCenter.default.removeObserver(windowCloseObserver) }
            windowCloseObserver = nil
        }
    }
}
