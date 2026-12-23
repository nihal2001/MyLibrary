import Observation
import PDFKit
import PencilKit
import SwiftData
import UIKit

/// Handwriting and notes for PDFs. PDFKit places an overlay on each visible page
/// and scales it with the page, so marks are stored in page coordinates.
@MainActor
@Observable
final class PDFMarkup: NSObject, @preconcurrency PDFPageOverlayViewProvider {
    private(set) var isDrawing = false
    private(set) var isPlacingNote = false
    private(set) var canUndo = false
    private(set) var canRedo = false
    var editingNote: PageMark?

    @ObservationIgnored private weak var pdfView: ReaderPDFView?
    @ObservationIgnored private var book: Book?
    @ObservationIgnored private let undo = UndoManager()
    /// Pages on screen, plus every page touched while drawing: undo can reach
    /// back to a page that has scrolled away.
    @ObservationIgnored private var overlays: [Int: PDFMarkOverlay] = [:]
    @ObservationIgnored private var visible: Set<Int> = []
    @ObservationIgnored var onSwipe: ((Bool) -> Void)?
    /// Called once nothing is being written, if the page was asked to move before then.
    @ObservationIgnored private var whenIdle: (() -> Void)?

    /// Runs `move` now, or after drawing and notes are done: the page never moves
    /// out from under a pen.
    func afterMarkup(_ move: @escaping () -> Void) {
        whenIdle = move
        runIfIdle()
    }

    private func runIfIdle() {
        guard !isDrawing, !isPlacingNote, editingNote == nil else { return }
        let move = whenIdle
        whenIdle = nil
        move?()
    }

    func attach(to pdfView: ReaderPDFView, book: Book) {
        self.pdfView = pdfView
        self.book = book
        MarkStore.removeBlankNotes(in: book)
        pdfView.pageOverlayViewProvider = self
    }

    // MARK: - Drawing

    func beginDrawing() {
        guard let pdfView, !isDrawing else { return }
        isDrawing = true
        pdfView.markupUndoManager = undo
        pdfView.setMarkupMode(true, drawsWithFinger: ReaderSettings.shared.drawsWithFinger)
        overlays.values.forEach { $0.setDrawing(true) }
        InkTools.show(for: pdfView, style: .light)
    }

    func endDrawing() {
        guard let pdfView, isDrawing else { return }
        isDrawing = false
        InkTools.hide(for: pdfView)
        pdfView.markupUndoManager = nil
        undo.removeAllActions()
        overlays.values.forEach { $0.setDrawing(false) }
        overlays = overlays.filter { visible.contains($0.key) }
        updateUndoState()
        pdfView.setMarkupMode(false, drawsWithFinger: false)
        if let book { MarkStore.save(book) }
        runIfIdle()
    }

    func applyDrawingPolicy() {
        guard isDrawing else { return }
        let enabled = ReaderSettings.shared.drawsWithFinger
        pdfView?.setMarkupMode(true, drawsWithFinger: enabled)
        overlays.values.forEach { $0.setDrawsWithFinger(enabled) }
    }

    func undoStroke() { undo.undo(); updateUndoState() }
    func redoStroke() { undo.redo(); updateUndoState() }

    private func updateUndoState() {
        canUndo = undo.canUndo
        canRedo = undo.canRedo
    }

    private func inkChanged(on page: Int, drawing: PKDrawing, pageSize: CGSize) {
        updateUndoState()
        guard let book else { return }
        let existing = ink(on: page)
        if drawing.strokes.isEmpty {
            guard let existing else { return }
            MarkStore.delete(existing)
        } else {
            let mark = existing ?? MarkStore.insert(.ink, into: book)
            mark.pageIndex = page
            mark.inkData = drawing.dataRepresentation()
            mark.width = pageSize.width
            mark.height = pageSize.height
            describe(mark)
        }
        MarkStore.save(book)
    }

    private func describe(_ mark: PageMark) {
        mark.updatedAt = .now
        mark.chapterTitle = "Page \(mark.pageIndex + 1)"
    }

    private func ink(on page: Int) -> PageMark? {
        book?.marks.first { $0.kind == .ink && $0.pageIndex == page && !$0.isDeleted }
    }

    private func notes(on page: Int) -> [PageMark] {
        book?.marks.filter { $0.kind == .note && $0.pageIndex == page && !$0.isDeleted } ?? []
    }

    // MARK: - Notes

    func beginPlacingNote() {
        isPlacingNote = true
        if isDrawing, let pdfView { InkTools.hide(for: pdfView) }
    }

    func cancelPlacingNote() {
        isPlacingNote = false
        resumeAfterNote()
    }

    /// `point` is in the PDF view's coordinates.
    func placeNote(at point: CGPoint) {
        guard isPlacingNote, let pdfView, let book else { return }
        isPlacingNote = false
        guard let page = pdfView.page(for: point, nearest: true),
              let index = pdfView.document?.index(for: page), let overlay = overlays[index] else {
            resumeAfterNote()
            return
        }
        let size = NotePin.size, spot = overlay.convert(point, from: pdfView)
        let note = MarkStore.insert(.note, into: book)
        note.pageIndex = index
        note.x = min(max(0, spot.x - size / 2), overlay.bounds.width - size)
        note.y = min(max(0, spot.y - size / 2), overlay.bounds.height - size)
        note.width = size
        note.height = size
        describe(note)
        overlay.showNotes(notes(on: index))
        editingNote = note
    }

    /// Opens the note whose pin is under a tap, if there is one.
    func openNote(at point: CGPoint) -> Bool {
        guard let pdfView else { return false }
        for index in visible {
            guard let overlay = overlays[index] else { continue }
            let spot = overlay.convert(point, from: pdfView)
            if let note = notes(on: index).last(where: {
                CGRect(x: $0.x, y: $0.y, width: $0.width, height: $0.height).insetBy(dx: -6, dy: -6).contains(spot)
            }) {
                editingNote = note
                return true
            }
        }
        return false
    }

    func noteEditorClosed() {
        if let book { MarkStore.removeBlankNotes(in: book) }
        marksDidChange()
        resumeAfterNote()
    }

    private func resumeAfterNote() {
        if isDrawing, let pdfView { InkTools.show(for: pdfView, style: .light) }
        runIfIdle()
    }

    /// Marks were changed elsewhere, such as deleted from the list.
    func marksDidChange() {
        for (index, overlay) in overlays {
            overlay.showNotes(notes(on: index))
            if !isDrawing { overlay.showInk(ink(on: index)) }
        }
    }

    // MARK: - PDFPageOverlayViewProvider

    func pdfView(_ view: PDFView, overlayViewFor page: PDFPage) -> UIView? {
        guard let index = view.document?.index(for: page) else { return nil }
        visible.insert(index)
        if let overlay = overlays[index] { return overlay }

        let overlay = PDFMarkOverlay(undoManager: undo, pageRotation: page.rotation)
        overlay.onInkChange = { [weak self] drawing, size in
            self?.inkChanged(on: index, drawing: drawing, pageSize: size)
        }
        overlay.onSwipe = { [weak self] forward in self?.onSwipe?(forward) }
        overlay.showInk(ink(on: index))
        overlay.showNotes(notes(on: index))
        overlay.setDrawing(isDrawing)
        overlays[index] = overlay
        return overlay
    }

    func pdfView(_ pdfView: PDFView, willEndDisplayingOverlayView overlayView: UIView, for page: PDFPage) {
        guard let index = pdfView.document?.index(for: page), overlays[index] === overlayView else { return }
        visible.remove(index)
        if !isDrawing { overlays[index] = nil }
    }
}

/// One page's ink and note pins. Ink is an image while reading and a PencilKit
/// canvas only while drawing.
final class PDFMarkOverlay: UIView {
    var onInkChange: ((PKDrawing, CGSize) -> Void)?
    var onSwipe: ((Bool) -> Void)?

    private let inkUndoManager: UndoManager
    /// Degrees PDFKit turns the page, and this view with it.
    private let pageRotation: Int
    /// The page's ink, and the page size it was drawn at.
    private var ink: (drawing: PKDrawing, size: CGSize)?
    private var inkView: UIImageView?
    private var canvas: InkCanvasView?
    private var pins: [UIImageView] = []
    private var isDrawing = false

    init(undoManager: UndoManager, pageRotation: Int) {
        inkUndoManager = undoManager
        self.pageRotation = pageRotation
        super.init(frame: .zero)
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    func showInk(_ mark: PageMark?) {
        ink = mark.flatMap { mark in
            Ink.drawing(from: mark.inkData).map { ($0, CGSize(width: mark.width, height: mark.height)) }
        }
        inkView?.removeFromSuperview()
        inkView = nil
        setNeedsLayout()
    }

    func showNotes(_ notes: [PageMark]) {
        pins.forEach { $0.removeFromSuperview() }
        pins = notes.map { note in
            let pin = UIImageView(image: NotePin.image)
            pin.frame = CGRect(x: note.x, y: note.y, width: note.width, height: note.height)
            pin.transform = CGAffineTransform(rotationAngle: -CGFloat(pageRotation) * .pi / 180)
            addSubview(pin)
            return pin
        }
    }

    func setDrawing(_ drawing: Bool) {
        guard drawing != isDrawing else { return }
        isDrawing = drawing
        isUserInteractionEnabled = drawing
        if !drawing, let canvas {
            ink = (canvas.drawing, bounds.size)
            canvas.onChange = nil
            InkTools.disconnect(canvas)
            canvas.removeFromSuperview()
            self.canvas = nil
        }
        setNeedsLayout()
        layoutIfNeeded()
    }

    func setDrawsWithFinger(_ enabled: Bool) {
        canvas?.setDrawsWithFinger(enabled)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        canvas?.frame = bounds
        // PDFKit adds overlays before giving them a size, which ink is scaled to.
        guard bounds.width > 0, bounds.height > 0 else { return }
        if isDrawing {
            if canvas == nil { makeCanvas() }
        } else if inkView == nil {
            makeInkView()
        }
    }

    private var pageInk: PKDrawing? {
        guard let ink, !ink.drawing.strokes.isEmpty else { return nil }
        guard ink.size.width > 0, abs(ink.size.width - bounds.width) > 0.5 else { return ink.drawing }
        let scale = bounds.width / ink.size.width
        return ink.drawing.transformed(using: CGAffineTransform(scaleX: scale, y: scale))
    }

    private func makeInkView() {
        guard let drawing = pageInk else { return }
        let rect = drawing.bounds.intersection(bounds)
        guard !rect.isEmpty else { return }
        // Finer than the screen, so ink stays sharp when the page is enlarged.
        let scale = max(2, traitCollection.displayScale) * 1.5
        let view = UIImageView(image: Ink.image(of: drawing, in: rect, scale: scale, style: .light))
        view.frame = rect
        view.layer.compositingFilter = InkCanvasView.blendFilter(for: .light)
        insertSubview(view, at: 0)
        inkView = view
    }

    private func makeCanvas() {
        inkView?.removeFromSuperview()
        inkView = nil
        let canvas = InkCanvasView(undoManager: inkUndoManager)
        canvas.frame = bounds
        // The page is white paper whatever the reader's theme.
        canvas.setPageStyle(.light)
        canvas.setDrawsWithFinger(ReaderSettings.shared.drawsWithFinger)
        insertSubview(canvas, at: 0)
        if let pageInk { canvas.drawing = pageInk }
        canvas.onChange = { [weak self] in
            guard let self, let canvas = self.canvas else { return }
            self.onInkChange?(canvas.drawing, self.bounds.size)
        }
        canvas.onSwipe = { [weak self] forward in self?.onSwipe?(forward) }
        InkTools.connect(canvas)
        self.canvas = canvas
    }
}
