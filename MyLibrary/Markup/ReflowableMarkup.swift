import Observation
import PencilKit
import SwiftData
import UIKit
import WebKit

/// Handwriting and notes for EPUB and text books.
///
/// While reading, marks are images inside the web page, which keeps them in step
/// with page turns, scrolling, and the page curl's snapshots. While drawing, the
/// current page's ink is lifted onto a PencilKit canvas over the web view. After
/// every stroke the canvas is cut into marks, each tied to the nearest text, and
/// saved.
@MainActor
@Observable
final class ReflowableMarkup {
    private(set) var isDrawing = false
    /// Waiting for a tap that says where a new note goes.
    private(set) var isPlacingNote = false
    private(set) var canUndo = false
    private(set) var canRedo = false
    /// The note open in the editor.
    var editingNote: PageMark?

    @ObservationIgnored private weak var model: ReflowableReaderModel?
    @ObservationIgnored private var book: Book?
    @ObservationIgnored private let undo = UndoManager()
    @ObservationIgnored private lazy var canvas = InkCanvasView(undoManager: undo)

    /// The marks on the canvas, with the signatures of the strokes each one holds.
    @ObservationIgnored private var loaded: [(mark: PageMark, strokes: [String])] = []
    /// The page position the canvas matches; nil while there is none, when
    /// nothing may be saved.
    @ObservationIgnored private var frameKey: String?
    @ObservationIgnored private var isDirty = false
    /// Where the ink being written belongs.
    @ObservationIgnored private var context = Context()
    /// Strokes still unsaved when their chapter was replaced.
    @ObservationIgnored private var leftover: Snapshot?
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    /// Counts loads of the canvas, so one overtaken by a later one gives up.
    @ObservationIgnored private var generation = 0
    /// Counts the times the canvas was emptied, after which a save still under
    /// way no longer describes what is on it.
    @ObservationIgnored private var contents = 0
    /// Counts drawing sessions, so one that is ending can't close the next.
    @ObservationIgnored private var session = 0
    @ObservationIgnored private var isScrolling = false
    @ObservationIgnored private var scrolls = 0
    /// Where the page was when fingers began to scroll it.
    @ObservationIgnored private var scrollStart: CGFloat?
    /// Whether the page shows its own ink, or leaves that to the canvas.
    @ObservationIgnored private var pageShowsInk = true
    /// Counts changes to saved ink, and which of them the page has images of.
    @ObservationIgnored private var inkVersion = 0
    @ObservationIgnored private var pageInkVersion = -1
    /// Counts the times marks were sent; only the latest says what the page has.
    @ObservationIgnored private var pushes = 0
    /// From choosing where a note goes until its editor closes, when the canvas
    /// must not take the keyboard.
    @ObservationIgnored private var isAddingNote = false
    /// A page of ink images is rendered once per version and appearance.
    @ObservationIgnored private var images: [String: String] = [:]

    init(model: ReflowableReaderModel) {
        self.model = model
    }

    func attach(to book: Book) {
        self.book = book
        MarkStore.removeBlankNotes(in: book)
    }

    private var style: UIUserInterfaceStyle { ReaderSettings.shared.theme.isDark ? .dark : .light }

    // MARK: - Drawing

    func beginDrawing() async {
        guard let model, !isDrawing, !model.isLoading, model.loadError == nil else { return }
        isDrawing = true
        stopScrolling()
        session += 1
        let current = session
        await model.suspendCurl()
        guard isDrawing, current == session else { return }
        // A page still coasting from a flick would slide away under the ink.
        let scrollView = model.webView.scrollView
        scrollView.setContentOffset(scrollView.contentOffset, animated: false)
        await flush()
        guard isDrawing, current == session else { return }
        // The last session may have been cut short by this one. What it left must
        // not be compared with an empty canvas, or it would pass for erased.
        clearCanvas()
        installCanvas(with: PKDrawing())
        await reloadCanvas()
    }

    func endDrawing() async {
        guard isDrawing else { return }
        // Nothing written from here on would be kept.
        canvas.acceptsInk = false
        await flush()
        guard isDrawing else { return }
        // A load that finished meanwhile will have turned it back on.
        canvas.acceptsInk = false
        // The images go up before the canvas comes down, so ink doesn't blink.
        isDrawing = false
        stopScrolling()
        generation += 1
        let current = session
        pageShowsInk = true
        await push()
        // Drawing may have been started again in the meantime.
        guard current == session else { return }
        _ = try? await model?.webView.evaluateJavaScript("window.__ml && window.__ml.setDrawing(false); true")
        guard current == session else { return }
        InkTools.hide(for: canvas)
        InkTools.disconnect(canvas)
        canvas.removeFromSuperview()
        clearCanvas()
        model?.resumeCurl()
    }

    func applyDrawingPolicy() {
        canvas.setDrawsWithFinger(ReaderSettings.shared.drawsWithFinger)
    }

    func undoStroke() { undo.undo(); updateUndoState() }
    func redoStroke() { undo.redo(); updateUndoState() }

    func turnPage(forward: Bool) {
        guard isDrawing else { return }
        Task {
            await flush()
            model?.turnWholePage(forward: forward)
        }
    }

    // MARK: - Reader hooks

    /// A chapter is about to be replaced: nothing on the canvas belongs to it.
    func documentWillLoad() {
        if isDirty, var rest = snapshot() {
            rest.key = nil
            leftover = rest
        }
        generation += 1
        scrollStart = nil
        pageShowsInk = true
        pageInkVersion = -1
        // Marks still on their way are going to the old page.
        pushes += 1
        clearCanvas()
    }

    /// The engine started on a new document and has none of its marks yet.
    func documentDidLoad() async {
        if isDrawing {
            await reloadCanvas()
        } else {
            await push()
        }
    }

    /// The reader moved or its layout changed.
    func positionDidChange() {
        guard isDrawing, !isScrolling else { return }
        Task {
            let key = await inkOnPage()?.key
            // While a chapter loads, the last one still answers.
            guard isDrawing, !isScrolling, model?.isLoading == false, key != frameKey else { return }
            await reloadCanvas()
        }
    }

    /// Scrolls the page under the canvas, which the web view can't see through.
    private func scroll(_ gesture: UIPanGestureRecognizer) {
        guard isDrawing, let scrollView = model?.webView.scrollView else { return }
        switch gesture.state {
        case .began:
            isScrolling = true
            scrolls += 1
            let current = scrolls
            // Keeps a load under way from replacing the canvas mid-gesture.
            generation += 1
            // The page is about to leave the canvas behind.
            canvas.acceptsInk = false
            // The scroll itself doesn't say that it was the reader's doing.
            model?.webView.evaluateJavaScript("window.__ml && window.__ml.willScroll(); true")
            Task {
                await flush()
                guard isDrawing, isScrolling, current == scrolls else { return }
                // The page's own ink takes over, so it moves with the text and
                // more of it comes into view.
                pageShowsInk = true
                if pageInkVersion != inkVersion { await push() }
                guard isDrawing, isScrolling, current == scrolls else { return }
                await setPageInk(visible: true)
                guard isDrawing, isScrolling, current == scrolls else { return }
                clearCanvas()
                gesture.setTranslation(.zero, in: canvas.superview)
                scrollStart = scrollView.contentOffset.y
            }
        case .changed:
            guard let scrollStart else { return }
            let limit = max(0, scrollView.contentSize.height - scrollView.bounds.height)
            let offset = min(max(0, scrollStart - gesture.translation(in: canvas.superview).y), limit)
            scrollView.contentOffset.y = offset
        case .ended, .cancelled, .failed:
            guard isScrolling else { return }
            stopScrolling()
            let offset = scrollView.contentOffset.y, current = scrolls
            Task {
                await flush()
                guard current == scrolls else { return }
                // The page hears of a scroll late. Told now, it needn't have the
                // canvas filled a second time, under a stroke already begun.
                _ = try? await model?.webView.evaluateJavaScript("window.__ml && window.__ml.scrolledTo(\(offset)); true")
                guard current == scrolls else { return }
                await reloadCanvas()
            }
        default:
            break
        }
    }

    private func stopScrolling() {
        isScrolling = false
        scrollStart = nil
    }

    private func setPageInk(visible: Bool) async {
        pageShowsInk = visible
        _ = try? await model?.webView.evaluateJavaScript("window.__ml && window.__ml.setDrawing(\(!visible)); true")
    }

    /// Marks were changed elsewhere, such as deleted from the list.
    func marksDidChange() {
        inkVersion += 1
        Task { await push() }
    }

    // MARK: - Canvas

    /// Puts up a new canvas in place of the last. PencilKit leaves parts of the
    /// ink undrawn when a canvas in use is given another page's.
    private func installCanvas(with drawing: PKDrawing) {
        guard let surface = model?.canvas else { return }
        let old = canvas
        canvas = InkCanvasView(undoManager: undo)
        canvas.setPageStyle(style)
        canvas.setDrawsWithFinger(ReaderSettings.shared.drawsWithFinger)
        canvas.scrollsPage = ReaderSettings.shared.layout == .scrolling
        canvas.acceptsInk = false
        canvas.frame = surface.bounds
        canvas.drawing = drawing
        surface.addSubview(canvas)
        InkTools.connect(canvas)
        if !isAddingNote { InkTools.show(for: canvas, style: style) }
        // Connected last, so that filling the canvas isn't taken for writing.
        canvas.onChange = { [weak self] in self?.inkChanged() }
        canvas.onSwipe = { [weak self] forward in self?.turnPage(forward: forward) }
        canvas.onScroll = { [weak self] gesture in self?.scroll(gesture) }
        old.onChange = nil
        old.onSwipe = nil
        old.onScroll = nil
        InkTools.disconnect(old)
        old.removeFromSuperview()
    }

    private func clearCanvas() {
        contents += 1
        frameKey = nil
        loaded = []
        isDirty = false
        canvas.acceptsInk = false
        canvas.drawing = PKDrawing()
        resetUndo()
    }

    /// Puts the ink of the page now showing onto the canvas.
    private func reloadCanvas() async {
        // The end of a scroll loads the canvas anyway.
        guard isDrawing, !isScrolling, model?.isLoading == false else { return }
        generation += 1
        let current = generation
        // A stroke just finished may still be on its way to being saved.
        await flush()
        guard isDrawing, current == generation else { return }
        clearCanvas()
        // Ink on show would blink if it were replaced for no reason.
        if !pageShowsInk || pageInkVersion != inkVersion { await push() }
        guard isDrawing, current == generation, let page = await inkOnPage(),
              isDrawing, current == generation else { return }

        let marks = Dictionary(chapterMarks().map { ($0.id.uuidString, $0) }, uniquingKeysWith: { first, _ in first })
        var strokes: [PKStroke] = [], counts: [(PageMark, Int)] = []
        for place in page.places {
            guard let mark = marks[place.id], let drawing = Ink.drawing(from: mark.inkData) else { continue }
            let transform = CGAffineTransform(translationX: place.x, y: place.y).scaledBy(x: place.scale, y: place.scale)
            let placed = drawing.transformed(using: transform).strokes
            counts.append((mark, placed.count))
            strokes += placed
        }
        installCanvas(with: PKDrawing(strokes: strokes))
        // Read back, so later comparisons are with what the canvas holds.
        var signatures = canvas.drawing.strokes.map(Ink.signature)[...]
        loaded = counts.map { mark, count in
            defer { signatures = signatures.dropFirst(count) }
            // Ink saved without an anchor counts as changed, so it gets one now.
            return (mark, mark.anchor.isEmpty ? [] : Array(signatures.prefix(count)))
        }
        frameKey = page.key
        resetUndo()
        canvas.acceptsInk = !isAddingNote
        if loaded.contains(where: \.strokes.isEmpty) { inkChanged() }
        if pageShowsInk {
            // The new canvas takes a moment to paint.
            try? await Task.sleep(for: .milliseconds(80))
            guard isDrawing, current == generation else { return }
            await setPageInk(visible: false)
        }
    }

    private func inkChanged() {
        updateUndoState()
        // Setting the drawing from code lands here too.
        guard isDrawing, let model, frameKey != nil else { return }
        isDirty = true
        context = Context(chapter: model.documentIndex, fraction: model.fraction, title: model.markChapterTitle)
        guard saveTask == nil else { return }
        saveTask = Task {
            while isDirty {
                isDirty = false
                await saveCanvas()
            }
            if let rest = leftover {
                leftover = nil
                _ = await store(rest)
            }
            saveTask = nil
        }
    }

    private func flush() async {
        while let saveTask { await saveTask.value }
    }

    private struct Context {
        var chapter = 0
        var fraction = 0.0
        var title = ""
    }

    private struct Snapshot {
        var strokes: [PKStroke]
        /// What was saved of them before.
        var loaded: [(mark: PageMark, strokes: [String])]
        var context: Context
        /// Nil once the page they were written on is gone.
        var key: String?
    }

    private func snapshot() -> Snapshot? {
        frameKey.map { Snapshot(strokes: canvas.drawing.strokes, loaded: loaded, context: context, key: $0) }
    }

    /// Writes what changed on the canvas since the last save.
    private func saveCanvas() async {
        guard let snapshot = snapshot() else { return }
        let current = contents
        let result = await store(snapshot)
        if current == contents {
            loaded = result
        } else {
            // Its chapter is gone; anything written since builds on this save.
            leftover?.loaded = result
        }
    }

    /// Saves the difference between strokes and marks, and returns the new marks.
    private func store(_ snapshot: Snapshot) async -> [(mark: PageMark, strokes: [String])] {
        guard let book else { return snapshot.loaded }
        let entries = snapshot.loaded, strokes = snapshot.strokes, context = snapshot.context
        let signatures = strokes.map(Ink.signature)

        // A mark is untouched only while every one of its strokes is still there.
        var positions: [String: [Int]] = [:]
        for (index, signature) in signatures.enumerated() { positions[signature, default: []].append(index) }
        var intact: [(mark: PageMark, indices: [Int])] = []
        var altered: [PageMark] = []
        for entry in entries {
            var left = positions, found: [Int] = []
            for signature in entry.strokes {
                guard let index = left[signature]?.first else { break }
                left[signature]?.removeFirst()
                found.append(index)
            }
            if !found.isEmpty, found.count == entry.strokes.count {
                positions = left
                intact.append((entry.mark, found))
            } else {
                altered.append(entry.mark)
            }
        }
        let clusters = Ink.clusters(of: strokes, saved: intact.map(\.indices))
        let changed = clusters.filter(\.isChanged)
        guard !changed.isEmpty || !altered.isEmpty else { return entries }

        // Without an anchor, because the page moved in the meantime, ink still
        // keeps its place on roughly this page rather than being lost.
        var places: [Place] = []
        if let key = snapshot.key { places = await anchors(for: changed.map(\.bounds), key: key) ?? [] }
        if places.count != changed.count {
            places = changed.map { _ in
                Place(anchor: "", alignment: "left", dx: 0, dy: 0, font: 0, fraction: context.fraction, key: "", snippet: "")
            }
        }

        var result = clusters.filter { !$0.isChanged }.map { cluster in
            (mark: intact[cluster.saved[0]].mark, strokes: cluster.indices.map { signatures[$0] })
        }
        for (cluster, place) in zip(changed, places) {
            var owners = cluster.saved.map { intact[$0].mark }
            let mark = !owners.isEmpty ? owners.removeFirst()
                : !altered.isEmpty ? altered.removeFirst() : MarkStore.insert(.ink, into: book)
            owners.forEach { MarkStore.delete($0) }
            // Drawing order decides which stroke is on top.
            let indices = cluster.indices.sorted(), rect = cluster.bounds
            mark.inkData = PKDrawing(strokes: indices.map { strokes[$0] })
                .transformed(using: CGAffineTransform(translationX: -rect.minX, y: -rect.minY))
                .dataRepresentation()
            fill(mark, chapter: context.chapter, title: context.title, rect: rect, place: place)
            result.append((mark, indices.map { signatures[$0] }))
        }
        altered.forEach { MarkStore.delete($0) }
        MarkStore.save(book)
        inkVersion += 1
        return result
    }

    private func fill(_ mark: PageMark, chapter: Int, title: String, rect: CGRect, place: Place) {
        mark.spineIndex = chapter
        mark.spineFraction = place.fraction
        mark.anchor = place.anchor
        mark.alignmentRaw = place.alignment
        mark.offsetX = place.dx
        mark.offsetY = place.dy
        mark.fontSize = place.font
        mark.layoutKey = place.key
        mark.x = rect.minX
        mark.y = rect.minY
        mark.width = rect.width
        mark.height = rect.height
        mark.chapterTitle = title
        mark.snippet = place.snippet
        mark.updatedAt = .now
    }

    private func resetUndo() {
        undo.removeAllActions()
        updateUndoState()
    }

    private func updateUndoState() {
        canUndo = undo.canUndo
        canRedo = undo.canRedo
    }

    // MARK: - Notes

    func beginPlacingNote() async {
        guard let model, !model.isLoading, model.loadError == nil else { return }
        isPlacingNote = true
        isAddingNote = true
        if isDrawing {
            await flush()
            canvas.acceptsInk = false
            InkTools.hide(for: canvas)
        } else {
            await model.suspendCurl()
        }
    }

    func cancelPlacingNote() {
        isPlacingNote = false
        resumeAfterNote()
    }

    /// Creates a note centered on a point in the page and opens it.
    func placeNote(at point: CGPoint) async {
        guard isPlacingNote, let model, let book else { return }
        isPlacingNote = false
        let bounds = model.canvas.bounds
        let size = NotePin.size
        let rect = CGRect(x: min(max(0, point.x - size / 2), bounds.width - size),
                          y: min(max(0, point.y - size / 2), bounds.height - size),
                          width: size, height: size)
        guard let place = await anchors(for: [rect], key: nil)?.first else {
            resumeAfterNote()
            return
        }
        let note = MarkStore.insert(.note, into: book)
        fill(note, chapter: model.documentIndex, title: model.markChapterTitle, rect: rect, place: place)
        await push()
        editingNote = note
    }

    func openNote(id: String) {
        guard !isDrawing, !isPlacingNote else { return }
        editingNote = chapterMarks().first { $0.id.uuidString == id }
    }

    func noteEditorClosed() {
        if let book { MarkStore.removeBlankNotes(in: book) }
        resumeAfterNote()
    }

    private func resumeAfterNote() {
        isAddingNote = false
        Task {
            await push()
            guard !isAddingNote else { return }
            if isDrawing {
                canvas.acceptsInk = frameKey != nil && !isScrolling
                InkTools.show(for: canvas, style: style)
            } else {
                model?.resumeCurl()
            }
        }
    }

    // MARK: - Web page

    private func chapterMarks() -> [PageMark] {
        guard let book, let model else { return [] }
        return book.marks.filter { $0.spineIndex == model.documentIndex && !$0.isDeleted }
    }

    /// Hands the current chapter's marks to the page. Ink goes without its image
    /// while the canvas shows it, when only its position is needed.
    private func push() async {
        guard let model else { return }
        pushes += 1
        let current = pushes, isLoading = model.isLoading
        let style = self.style, version = inkVersion, withInk = pageShowsInk
        let scale = max(2, model.webView.traitCollection.displayScale)
        let items: [[String: Any]] = chapterMarks().compactMap { mark in
            guard mark.width > 0, mark.height > 0 else { return nil }
            var item: [String: Any] = [
                "id": mark.id.uuidString, "kind": mark.kindRaw, "anchor": mark.anchor, "align": mark.alignmentRaw,
                "dx": mark.offsetX, "dy": mark.offsetY, "x": mark.x, "y": mark.y,
                "width": mark.width, "height": mark.height,
                "font": mark.fontSize, "key": mark.layoutKey, "fraction": mark.spineFraction,
            ]
            if mark.kind == .note {
                item["src"] = Self.pinSource
            } else if withInk {
                item["src"] = imageSource(for: mark, scale: scale, style: style)
            }
            return item
        }
        let arrived = try? await model.webView.callAsyncJavaScript(
            "return window.__ml ? await window.__ml.setMarks(items) : false;",
            arguments: ["items": items], contentWorld: .page)
        if current == pushes {
            pageInkVersion = withInk && !isLoading && arrived as? Bool == true ? version : -1
        }
        model.marksDidRender()
    }

    private static let pinSource = dataURL(NotePin.image)

    private static func dataURL(_ image: UIImage) -> String {
        "data:image/png;base64," + (image.pngData()?.base64EncodedString() ?? "")
    }

    private func imageSource(for mark: PageMark, scale: CGFloat, style: UIUserInterfaceStyle) -> String {
        let key = "\(mark.id)|\(mark.updatedAt.timeIntervalSinceReferenceDate)|\(style.rawValue)"
        if let source = images[key] { return source }
        guard let drawing = Ink.drawing(from: mark.inkData) else { return "" }
        let rect = CGRect(x: 0, y: 0, width: mark.width, height: mark.height)
        let source = Self.dataURL(Ink.image(of: drawing, in: rect, scale: scale, style: style))
        if images.count > 200 { images.removeAll() }
        images[key] = source
        return source
    }

    private struct Place {
        var anchor: String
        var alignment: String
        var dx, dy, font, fraction: Double
        var key: String
        var snippet: String
    }

    private func anchors(for rects: [CGRect], key: String?) async -> [Place]? {
        let payload = rects.map { ["x": $0.minX, "y": $0.minY, "width": $0.width, "height": $0.height] }
        let result = try? await model?.webView.callAsyncJavaScript(
            "return window.__ml ? window.__ml.anchorRects(rects, key || null) : null;",
            arguments: ["rects": payload, "key": key ?? ""], contentWorld: .page)
        return (result as? [[String: Any]])?.map { entry in
            func number(_ name: String) -> Double { (entry[name] as? NSNumber)?.doubleValue ?? 0 }
            func string(_ name: String) -> String { entry[name] as? String ?? "" }
            return Place(anchor: string("anchor"), alignment: string("align"),
                         dx: number("dx"), dy: number("dy"), font: number("font"), fraction: number("fraction"),
                         key: string("key"), snippet: string("snippet"))
        }
    }

    private func inkOnPage() async -> (key: String, places: [(id: String, x: Double, y: Double, scale: Double)])? {
        let result = try? await model?.webView.callAsyncJavaScript(
            "return window.__ml ? window.__ml.inkOnPage() : null;", contentWorld: .page)
        guard let page = result as? [String: Any], let key = page["key"] as? String else { return nil }
        let places = (page["places"] as? [[String: Any]] ?? []).compactMap { entry -> (String, Double, Double, Double)? in
            guard let id = entry["id"] as? String, let x = entry["x"] as? NSNumber, let y = entry["y"] as? NSNumber,
                  let scale = entry["scale"] as? NSNumber else { return nil }
            return (id, x.doubleValue, y.doubleValue, scale.doubleValue)
        }
        return (key, places.map { (id: $0.0, x: $0.1, y: $0.2, scale: $0.3) })
    }
}
