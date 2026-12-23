import PDFKit
import SwiftData
import SwiftUI

/// PDFKit-backed reader for fixed-layout books. Position is a page index.
struct PDFReaderView: View {
    @Bindable var book: Book
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var context

    @State private var controller = PDFReaderController()
    @State private var settings = ReaderSettings.shared
    @State private var showsChrome = true
    @State private var showsBookmarks = false
    @State private var showsOutline = false
    @State private var showsMarks = false
    @State private var showsGoals = false
    @State private var scrubValue: Double = 0
    @State private var isScrubbing = false

    private var isBookmarked: Bool {
        book.bookmarks.contains { $0.pageIndex == controller.pageIndex }
    }

    var body: some View {
        ZStack {
            (settings.theme.isDark ? Color.black : Color(.systemGray6)).ignoresSafeArea()

            PDFViewContainer(controller: controller)
                .ignoresSafeArea(edges: .bottom)

            if controller.markup.isPlacingNote {
                NotePlacementLayer { controller.markup.placeNote(at: $0) }
                    .ignoresSafeArea(edges: .bottom)
            }

            if !controller.isLoaded {
                if let message = controller.loadError {
                    ReaderErrorView(message: message) { dismiss() }
                } else {
                    ProgressView().controlSize(.large)
                }
            }

            VStack(spacing: 0) {
                if controller.markup.isPlacingNote {
                    NotePlacementBar { controller.markup.cancelPlacingNote() }
                } else if controller.markup.isDrawing {
                    markupBar
                } else if showsChrome {
                    topBar.transition(.move(edge: .top).combined(with: .opacity))
                }
                Spacer(minLength: 0)
                if showsChrome && !controller.markup.isPlacingNote && !controller.markup.isDrawing { bottomBar.transition(.move(edge: .bottom).combined(with: .opacity)) }
            }
        }
        .task {
            controller.onCenterTap = {
                withAnimation(.easeInOut(duration: 0.2)) { showsChrome.toggle() }
            }
            controller.twoPagesInLandscape = settings.twoPagesInLandscape
            controller.swipesToTurn = settings.pdfSwipeToTurn
            controller.markup.attach(to: controller.pdfView, book: book)
            controller.load(url: book.fileURL, startingAt: book.pageIndex)
        }
        .onChange(of: settings.twoPagesInLandscape) { _, value in
            controller.twoPagesInLandscape = value
        }
        .onChange(of: settings.pdfSwipeToTurn) { _, value in
            controller.swipesToTurn = value
        }
        .onChange(of: settings.drawsWithFinger) { controller.markup.applyDrawingPolicy() }
        .onChange(of: controller.pageIndex) { _, page in
            // Landing on the saved page, at open or when another device moved
            // it, isn't a change worth syncing back.
            let moved = page != book.pageIndex
            book.pageIndex = page
            if controller.pageCount > 0 {
                book.progress = min(1, Double(page + 1) / Double(controller.pageCount))
                if book.progress >= 0.995 { book.isFinished = true }
            }
            book.lastOpenedAt = .now
            if moved { PositionSync.shared.recordLocalChange(book) }
            if !isScrubbing { scrubValue = Double(page) }
        }
        .task(id: ReadingMoment(page: controller.pageIndex, shown: controller.shownPages,
                                isReading: controller.isLoaded && !showsGoals)) {
            guard controller.isLoaded, !showsGoals else { return }
            // Pages that only flash past while scrolling haven't been read.
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled, let read = controller.settle() else { return }
            GoalStore.didRead(pages: (read.pages.lowerBound + 1)...(read.pages.upperBound + 1), in: book, again: read.again)
            GoalStore.didRead(chapters: read.chapters, in: book, again: read.again)
        }
        .onReceive(NotificationCenter.default.publisher(for: PositionSync.didApplyRemotePosition)) { note in
            guard note.object as? UUID == book.id else { return }
            let page = book.pageIndex
            controller.markup.afterMarkup {
                // Pages turned while writing are newer than the synced one.
                if book.pageIndex == page { controller.go(toPage: page) }
            }
        }
        .sheet(isPresented: $showsBookmarks) {
            BookmarkListView(book: book) { bookmark in
                controller.go(toPage: bookmark.pageIndex)
            }
        }
        .sheet(isPresented: $showsOutline) {
            PDFOutlineView(entries: controller.outline) { page in
                controller.go(toPage: page)
            }
        }
        .sheet(isPresented: $showsMarks) {
            MarkListView(book: book,
                         onSelect: { controller.go(toPage: $0.pageIndex) },
                         onChange: { controller.markup.marksDidChange() })
        }
        .sheet(isPresented: $showsGoals) {
            GoalListView(book: book,
                         currentChapterID: controller.currentChapterID,
                         currentPage: controller.pageIndex + 1) { place in
                switch place {
                case .chapter(let id): controller.go(toChapter: id)
                case .page(let page): controller.go(toPage: page - 1)
                }
            }
        }
        .sheet(item: Bindable(controller.markup).editingNote,
               onDismiss: { controller.markup.noteEditorClosed() }) { note in
            NoteEditorView(note: note)
        }
        .preferredColorScheme(settings.theme.isDark ? .dark : nil)
    }

    private var markupBar: some View {
        MarkupBar(canUndo: controller.markup.canUndo,
                  canRedo: controller.markup.canRedo,
                  onUndo: { controller.markup.undoStroke() },
                  onRedo: { controller.markup.redoStroke() },
                  onTurn: { controller.step(forward: $0) },
                  onAddNote: { controller.markup.beginPlacingNote() },
                  onDone: { controller.markup.endDrawing() })
    }

    private var topBar: some View {
        HStack(spacing: 16) {
            Button { dismiss() } label: { Image(systemName: "chevron.left") }
            VStack(spacing: 2) {
                Text(book.title).font(.footnote.weight(.semibold)).lineLimit(1)
                Text("\(controller.pageIndex + 1) of \(max(controller.pageCount, 1))")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)

            Button { controller.markup.beginDrawing() } label: {
                Label("Write on Page", systemImage: "pencil.tip.crop.circle").labelStyle(.iconOnly)
            }
            .disabled(!controller.isLoaded)
            Button(action: toggleBookmark) {
                Image(systemName: isBookmarked ? "bookmark.fill" : "bookmark")
            }
            Menu {
                if !controller.outline.isEmpty {
                    Button { showsOutline = true } label: { Label("Contents", systemImage: "list.bullet") }
                }
                Button { showsBookmarks = true } label: { Label("Bookmarks", systemImage: "bookmark") }
                Button { showsMarks = true } label: { Label("Notes", systemImage: "note.text") }
                Button { showsGoals = true } label: { Label("Goals", systemImage: "checklist") }
                Button { controller.markup.beginPlacingNote() } label: {
                    Label("Add Note", systemImage: "note.text.badge.plus")
                }
                .disabled(!controller.isLoaded)
                Divider()
                Picker("Page Turning", selection: $settings.pdfSwipeToTurn) {
                    Label("Scroll", systemImage: "arrow.up.and.down").tag(false)
                    Label("Swipe", systemImage: "arrow.left.and.right").tag(true)
                }
                if UIDevice.current.userInterfaceIdiom == .pad {
                    Toggle("Two Pages in Landscape", isOn: $settings.twoPagesInLandscape)
                }
                if PrintPresenter.canPrint(book.fileURL) {
                    Divider()
                    Button {
                        PrintPresenter.printFile(at: book.fileURL, jobName: book.title)
                    } label: {
                        Label("Print…", systemImage: "printer")
                    }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.bar)
    }

    private var bottomBar: some View {
        VStack(spacing: 6) {
            if controller.pageCount > 1 {
                Slider(value: $scrubValue,
                       in: 0...Double(controller.pageCount - 1),
                       step: 1) { editing in
                    isScrubbing = editing
                    if !editing { controller.go(toPage: Int(scrubValue)) }
                }
            }
            Text(book.progressDescription)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 20)
        .padding(.top, 8)
        .padding(.bottom, 10)
        .background(.bar)
    }

    private func toggleBookmark() {
        if let existing = book.bookmarks.first(where: { $0.pageIndex == controller.pageIndex }) {
            context.delete(existing)
            return
        }
        let bookmark = Bookmark(chapterTitle: controller.outlineTitle(forPage: controller.pageIndex)
                                    ?? "Page \(controller.pageIndex + 1)",
                                snippet: controller.snippet(forPage: controller.pageIndex),
                                pageIndex: controller.pageIndex)
        bookmark.book = book
        context.insert(bookmark)
    }
}

/// The page being read; also changes when goals close, as the page may now count toward one.
private struct ReadingMoment: Equatable {
    var page: Int
    var shown: ClosedRange<Int>?
    var isReading: Bool
}

struct PDFOutlineEntry: Identifiable, Hashable {
    let id = UUID()
    var title: String
    var page: Int
    var level: Int
    /// Whether it starts at the top of its page rather than partway down.
    var startsPage = true

    static func entries(in document: PDFDocument) -> [PDFOutlineEntry] {
        guard let root = document.outlineRoot else { return [] }
        var entries: [PDFOutlineEntry] = []

        func walk(_ node: PDFOutline, level: Int) {
            for index in 0..<node.numberOfChildren {
                guard let child = node.child(at: index) else { continue }
                if let destination = child.destination,
                   let page = destination.page,
                   let title = child.label?.nilIfBlank {
                    // An unspecified point is a huge number, which reads as the top.
                    let bounds = page.bounds(for: .cropBox)
                    entries.append(PDFOutlineEntry(title: title,
                                                   page: document.index(for: page),
                                                   level: level,
                                                   startsPage: destination.point.y >= bounds.minY + bounds.height * 0.75))
                }
                walk(child, level: level + 1)
            }
        }
        walk(root, level: 0)
        return entries
    }
}

/// Owns the `PDFView` and mirrors its state into SwiftUI.
@MainActor
@Observable
final class PDFReaderController {
    private(set) var pageIndex = 0
    private(set) var pageCount = 0
    private(set) var isLoaded = false
    private(set) var loadError: String?
    private(set) var outline: [PDFOutlineEntry] = []
    /// The same contents, as reading goals refer to them.
    @ObservationIgnored private(set) var chapters = ChapterOutline([ChapterOutline.Entry]())
    @ObservationIgnored private var chapterTracker: ChapterTracker?
    @ObservationIgnored private var pageTracker = PageTracker()
    /// The page showing was gone to directly, not turned to.
    @ObservationIgnored private var hasJumped = false
    /// What was last read, and the pages that were showing then.
    @ObservationIgnored private var settled: (shown: ClosedRange<Int>, pages: ClosedRange<Int>, chapters: [String])?
    /// The pages mostly in view. Short ones at the end of a scroll never get to be
    /// the current page. Lags a moment behind while scrolling.
    private(set) var shownPages: ClosedRange<Int>?
    @ObservationIgnored private var scrollObservation: NSKeyValueObservation?
    @ObservationIgnored private weak var observedScrollView: UIScrollView?
    @ObservationIgnored private var isCheckingPages = false

    /// One page (or spread) at a time, turned sideways, instead of a scroll.
    var swipesToTurn = false { didSet { applyDisplayMode() } }
    var twoPagesInLandscape = true { didSet { applyDisplayMode() } }

    @ObservationIgnored let pdfView = ReaderPDFView()
    /// Handwriting and notes on the pages.
    @ObservationIgnored let markup = PDFMarkup()
    @ObservationIgnored private var observer: NSObjectProtocol?
    /// The page to open at. PDFView ignores `go(to:)` until it has a size, and
    /// meanwhile reports page 0, which would overwrite the saved position.
    @ObservationIgnored private var pendingPage: Int?
    @ObservationIgnored private var isLandscape = false
    /// Taps that don't turn a page, used to show or hide the reader's bars.
    @ObservationIgnored var onCenterTap: (() -> Void)?

    init() {
        pdfView.autoScales = true
        pdfView.displayMode = .singlePageContinuous
        pdfView.displayDirection = .vertical
        pdfView.usePageViewController(false)
        pdfView.backgroundColor = .systemGray6
        // PDFKit reuses tiles aggressively; this keeps memory flat on big files.
        pdfView.pageShadowsEnabled = false
        pdfView.onLayout = { [weak self] in self?.viewDidLayout() }
        pdfView.onSwipe = { [weak self] forward in self?.turnPage(forward: forward) }
        pdfView.onTap = { [weak self] point in self?.handleTap(at: point) }
        markup.onSwipe = { [weak self] forward in
            if self?.swipesToTurn == true { self?.step(forward: forward) }
        }

        observer = NotificationCenter.default.addObserver(
            forName: .PDFViewPageChanged, object: pdfView, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.syncPageIndex() }
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    func load(url: URL, startingAt page: Int) {
        guard !isLoaded, loadError == nil else { return }
        guard let document = PDFDocument(url: url) else {
            loadError = "This PDF couldn't be opened. The file may be damaged."
            return
        }
        pdfView.document = document
        pageCount = document.pageCount
        outline = PDFOutlineEntry.entries(in: document)
        chapters = ChapterOutline(outline)
        chapterTracker = ChapterTracker(outline: chapters)
        isLoaded = true
        pendingPage = page
        applyPendingPage()
    }

    private func viewDidLayout() {
        let landscape = pdfView.bounds.width > pdfView.bounds.height
        if landscape != isLandscape {
            isLandscape = landscape
            applyDisplayMode()
        }
        applyPendingPage()
        followScrolling()
    }

    /// PDFKit can replace its scroll view when the display mode changes.
    private func followScrolling() {
        checkShownPages()
        guard let scrollView = pdfView.scrollView, scrollView !== observedScrollView else { return }
        observedScrollView = scrollView
        scrollObservation = scrollView.observe(\.contentOffset) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.checkShownPages() }
        }
    }

    private func checkShownPages() {
        guard isLoaded, !isCheckingPages else { return }
        isCheckingPages = true
        Task {
            try? await Task.sleep(for: .milliseconds(250))
            isCheckingPages = false
            let pages = pagesOnScreen
            if pages != shownPages { shownPages = pages }
        }
    }

    private func applyPendingPage() {
        guard let page = pendingPage, pdfView.bounds.width > 0, pdfView.bounds.height > 0 else { return }
        pendingPage = nil
        go(toPage: page)
    }

    func go(toPage index: Int) {
        guard let document = pdfView.document,
              let page = document.page(at: min(max(0, index), max(0, document.pageCount - 1))) else { return }
        if document.index(for: page) != pageIndex { hasJumped = true }
        pdfView.go(to: page)
        syncPageIndex()
    }

    /// In swipe mode the outer thirds turn pages, as in the EPUB reader; the
    /// middle, and any tap while scrolling, shows or hides the bars.
    private func handleTap(at point: CGPoint) {
        if markup.openNote(at: point) { return }
        let width = pdfView.bounds.width
        if swipesToTurn, width > 0 {
            if point.x < width / 3 { turnPage(forward: false); return }
            if point.x > width * 2 / 3 { turnPage(forward: true); return }
        }
        onCenterTap?()
    }

    /// Swipe mode: moves one page, or one spread, with a sideways slide.
    func turnPage(forward: Bool) {
        guard swipesToTurn else { return }
        // While zoomed in, a swipe pans the page rather than turning it.
        guard pdfView.scaleFactor <= pdfView.scaleFactorForSizeToFit * 1.01 else { return }
        guard forward ? pdfView.canGoToNextPage : pdfView.canGoToPreviousPage else { return }

        let transition = CATransition()
        transition.type = .push
        transition.subtype = forward ? .fromRight : .fromLeft
        transition.duration = 0.25
        transition.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        pdfView.layer.add(transition, forKey: "pageTurn")

        if forward { pdfView.goToNextPage(nil) } else { pdfView.goToPreviousPage(nil) }
    }

    /// Moves a page or spread at any zoom and in either mode; used by the markup bar.
    func step(forward: Bool) {
        if forward { pdfView.goToNextPage(nil) } else { pdfView.goToPreviousPage(nil) }
    }

    func snippet(forPage index: Int) -> String {
        guard let page = pdfView.document?.page(at: index), let text = page.string else { return "" }
        let clean = text.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return clean.count > 180 ? String(clean.prefix(180)) + "…" : clean
    }

    func outlineTitle(forPage index: Int) -> String? {
        outline.last { $0.page <= index }?.title
    }

    /// Called once a page has stayed on screen long enough to be read. Returns the
    /// pages, counted from 0, and the chapters that finishes, and whether they were
    /// returned before: closing goals settles the same page again.
    func settle() -> (pages: ClosedRange<Int>, chapters: [String], again: Bool)? {
        guard isLoaded, pendingPage == nil, let shown = pagesOnScreen else { return nil }
        if let settled, settled.shown == shown {
            hasJumped = false
            return (settled.pages, settled.chapters, true)
        }
        let step = pageTracker.settle(on: shown, jumped: hasJumped)
        hasJumped = false
        let cursor = chapters.cursor(onPage: shown.lowerBound)
        let start = chapters.firstEntry(startingOnPage: shown.lowerBound)
        if step.jumped { chapterTracker?.land(on: cursor, starting: start) }
        let end = shown.upperBound >= pageCount - 1 ? chapters.entries.count : chapters.cursor(afterPage: shown.upperBound)
        // Arriving at a chapter's last page from elsewhere isn't reading it.
        let finished = step.jumped ? [] : chapterTracker?.advance(from: cursor, starting: start, to: end) ?? []
        settled = (shown, step.pages, finished)
        return (step.pages, finished, false)
    }

    /// The contents entry the reader is in, as reading goals refer to it.
    var currentChapterID: String? {
        let cursor = chapters.cursor(onPage: pageIndex)
        return chapters.entries.indices.contains(cursor) ? chapters.entries[cursor].id : nil
    }

    func go(toChapter id: String) {
        if let index = chapters.index(of: id), let page = chapters.entries[index].page { go(toPage: page) }
    }

    /// The pages mostly in view: one, or both halves of a spread.
    private var pagesOnScreen: ClosedRange<Int>? {
        guard let document = pdfView.document else { return nil }
        let view = pdfView.bounds
        let indexes = pdfView.visiblePages.filter { page in
            let frame = pdfView.convert(page.bounds(for: pdfView.displayBox), from: page)
            let shown = frame.intersection(view)
            guard !shown.isNull else { return false }
            return shown.height >= min(frame.height, view.height) * 0.75 && shown.width >= min(frame.width, view.width / 2) * 0.75
        }.map { document.index(for: $0) }
        guard let first = indexes.min(), let last = indexes.max() else { return pageIndex...pageIndex }
        return first...last
    }

    private func syncPageIndex() {
        guard pendingPage == nil, let document = pdfView.document, let current = pdfView.currentPage else { return }
        let index = document.index(for: current)
        if index != pageIndex { pageIndex = index }
    }

    private func applyDisplayMode() {
        // Facing pages only on iPad, and only while the reader is landscape.
        let twoUp = twoPagesInLandscape && isLandscape && UIDevice.current.userInterfaceIdiom == .pad
        let current = pdfView.currentPage
        switch (swipesToTurn, twoUp) {
        case (false, false): pdfView.displayMode = .singlePageContinuous
        case (false, true): pdfView.displayMode = .twoUpContinuous
        case (true, false): pdfView.displayMode = .singlePage
        case (true, true): pdfView.displayMode = .twoUp
        }
        // Swipe mode turns pages itself, so PDFKit never scrolls between them.
        pdfView.displayDirection = .vertical
        // Book-style spreads: the cover stands alone, then left/right pairs.
        pdfView.displaysAsBook = twoUp
        // Refit to the new layout: a whole page or spread, or the column width.
        // Re-setting autoScales while it is already on doesn't rescale, and a
        // mode change during layout isn't measured until the next pass.
        refitScale()
        DispatchQueue.main.async { [weak self] in self?.refitScale() }
        if let current, pendingPage == nil { pdfView.go(to: current) }
    }

    private func refitScale() {
        pdfView.autoScales = false
        pdfView.autoScales = true
    }
}

/// Reports layout passes, so the saved page can be restored once there is a real
/// size, plus taps and sideways swipes. PDFKit's own recognizers consume touches
/// before SwiftUI gestures on the hosting view would see them, so these live here.
final class ReaderPDFView: PDFView {
    var onLayout: (() -> Void)?
    /// Called with `true` for a swipe toward the next page.
    var onSwipe: ((Bool) -> Void)?
    /// Called with the tap location in this view's coordinates.
    var onTap: ((CGPoint) -> Void)?
    private let gestureDelegate = SimultaneousGestures()
    private let tap = UITapGestureRecognizer()
    private var waitsForDoubleTaps = false
    private var readerGestures: [UIGestureRecognizer] = []

    /// The markup tool palette is shown for this view.
    override var canBecomeFirstResponder: Bool { true }
    /// The ink's undo history, for the palette's own undo buttons.
    var markupUndoManager: UndoManager?
    override var undoManager: UndoManager? { markupUndoManager ?? super.undoManager }

    override init(frame: CGRect) {
        super.init(frame: frame)
        for direction: UISwipeGestureRecognizer.Direction in [.left, .right] {
            let swipe = UISwipeGestureRecognizer(target: self, action: #selector(swiped(_:)))
            swipe.direction = direction
            // Work alongside PDFKit's own gestures (selection, links, zoom).
            swipe.delegate = gestureDelegate
            addGestureRecognizer(swipe)
            readerGestures.append(swipe)
        }
        tap.addTarget(self, action: #selector(tapped(_:)))
        tap.delegate = gestureDelegate
        addGestureRecognizer(tap)
        readerGestures.append(tap)
    }

    /// Hands touches to the page overlays for drawing. A finger that draws can't
    /// also scroll, so scrolling then takes two.
    func setMarkupMode(_ enabled: Bool, drawsWithFinger: Bool) {
        isInMarkupMode = enabled
        readerGestures.forEach { $0.isEnabled = !enabled }
        Self.scrollView(in: self)?.panGestureRecognizer.minimumNumberOfTouches = enabled && drawsWithFinger ? 2 : 1
    }

    var scrollView: UIScrollView? { Self.scrollView(in: self) }

    private static func scrollView(in view: UIView) -> UIScrollView? {
        for subview in view.subviews {
            if let found = subview as? UIScrollView ?? scrollView(in: subview) { return found }
        }
        return nil
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // PDFKit builds its scroll view lazily; once it exists, make a single
        // tap wait for double-tap zoom so a double tap doesn't also turn a page.
        if !waitsForDoubleTaps {
            let doubleTaps = Self.recognizers(in: self).compactMap { $0 as? UITapGestureRecognizer }
                .filter { $0 !== tap && $0.numberOfTapsRequired == 2 }
            if !doubleTaps.isEmpty {
                doubleTaps.forEach { tap.require(toFail: $0) }
                waitsForDoubleTaps = true
            }
        }
        onLayout?()
    }

    @objc private func swiped(_ gesture: UISwipeGestureRecognizer) {
        onSwipe?(gesture.direction == .left)
    }

    @objc private func tapped(_ gesture: UITapGestureRecognizer) {
        onTap?(gesture.location(in: self))
    }

    private static func recognizers(in view: UIView) -> [UIGestureRecognizer] {
        (view.gestureRecognizers ?? []) + view.subviews.flatMap { recognizers(in: $0) }
    }
}

private final class SimultaneousGestures: NSObject, UIGestureRecognizerDelegate {
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        true
    }
}

struct PDFViewContainer: UIViewRepresentable {
    let controller: PDFReaderController

    func makeUIView(context: Context) -> PDFView { controller.pdfView }
    func updateUIView(_ uiView: PDFView, context: Context) {}
}

struct PDFOutlineView: View {
    let entries: [PDFOutlineEntry]
    let onSelect: (Int) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List(entries) { entry in
                Button {
                    onSelect(entry.page)
                    dismiss()
                } label: {
                    HStack {
                        Text(entry.title).lineLimit(2)
                        Spacer()
                        Text("\(entry.page + 1)").foregroundStyle(.secondary).monospacedDigit()
                    }
                    .padding(.leading, CGFloat(entry.level) * 14)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .listStyle(.plain)
            .navigationTitle("Contents")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}
