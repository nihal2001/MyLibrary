import PencilKit
import UIKit

/// The PencilKit surface both readers draw on. It never scrolls or zooms by
/// itself: the page underneath decides what is shown.
final class InkCanvasView: PKCanvasView {
    /// The drawing changed, by hand or because `drawing` was set.
    var onChange: (() -> Void)?
    /// A sideways swipe with fingers that aren't drawing; `true` means forward.
    var onSwipe: ((Bool) -> Void)?

    /// A drag with fingers that aren't drawing, on pages that scroll.
    var onScroll: ((UIPanGestureRecognizer) -> Void)?
    /// Whether the page below scrolls, so finger drags move it instead of turning.
    var scrollsPage = false { didSet { updateGestures() } }

    /// Off while there is no page to write on. Touches still stop here rather than
    /// reach the page underneath, where they would turn it.
    var acceptsInk = true { didSet { drawingGestureRecognizer.isEnabled = acceptsInk } }

    /// Undo is kept to the ink, apart from any text field sharing the window.
    private let inkUndoManager: UndoManager
    override var undoManager: UndoManager? { inkUndoManager }

    /// A scroll view that is its own delegate recurses until it crashes.
    private let observer = InkObserver()
    private var swipes: [UISwipeGestureRecognizer] = []
    private let pan = UIPanGestureRecognizer()
    private let pencil = PencilWatcher()
    private var drawsWithFinger = false

    init(undoManager: UndoManager) {
        inkUndoManager = undoManager
        super.init(frame: .zero)
        observer.canvas = self
        delegate = observer
        backgroundColor = .clear
        isOpaque = false
        isScrollEnabled = false
        contentInsetAdjustmentBehavior = .never
        minimumZoomScale = 1
        maximumZoomScale = 1
        for direction: UISwipeGestureRecognizer.Direction in [.left, .right] {
            let swipe = UISwipeGestureRecognizer(target: self, action: #selector(swiped(_:)))
            swipe.direction = direction
            swipe.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
            addGestureRecognizer(swipe)
            swipes.append(swipe)
        }
        pan.addTarget(self, action: #selector(panned(_:)))
        pan.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        pan.delegate = observer
        addGestureRecognizer(pan)
        addGestureRecognizer(pencil)
        pencil.onChange = { [weak self] in self?.dropFingers() }
        updateGestures()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not used")
    }

    /// With finger drawing on, one finger writes and two swipe; with it off only
    /// the Pencil writes, so one finger is free to swipe.
    func setDrawsWithFinger(_ enabled: Bool) {
        drawsWithFinger = enabled
        drawingPolicy = enabled ? .anyInput : .pencilOnly
        updateGestures()
    }

    private func updateGestures() {
        let touches = drawsWithFinger ? 2 : 1
        swipes.forEach {
            $0.numberOfTouchesRequired = touches
            $0.isEnabled = !scrollsPage
        }
        pan.minimumNumberOfTouches = touches
        pan.maximumNumberOfTouches = 2
        pan.isEnabled = scrollsPage
    }

    /// Matches ink to the page under it. Blending keeps text readable through a
    /// highlighter, which would otherwise be painted over it.
    func setPageStyle(_ style: UIUserInterfaceStyle) {
        overrideUserInterfaceStyle = style
        layer.compositingFilter = Self.blendFilter(for: style)
    }

    static func blendFilter(for style: UIUserInterfaceStyle) -> String {
        style == .dark ? "screenBlendMode" : "multiplyBlendMode"
    }

    /// A hand resting on the page mustn't scroll it, or cut the stroke short.
    fileprivate var isPencilDown: Bool { pencil.isDown }

    /// Lets go of a hand already on the page as the Pencil lands or lifts, so it
    /// can't start scrolling later. Only fingers put down afterwards count.
    private func dropFingers() {
        for gesture in swipes + [pan] as [UIGestureRecognizer] where gesture.isEnabled {
            gesture.isEnabled = false
            gesture.isEnabled = true
        }
    }

    @objc private func swiped(_ gesture: UISwipeGestureRecognizer) {
        guard !isPencilDown else { return }
        onSwipe?(gesture.direction == .left)
    }

    @objc private func panned(_ gesture: UIPanGestureRecognizer) {
        if gesture.state == .began {
            // Drops the stroke the first finger may have started.
            drawingGestureRecognizer.isEnabled = false
            drawingGestureRecognizer.isEnabled = acceptsInk
        }
        onScroll?(gesture)
    }
}

private final class InkObserver: NSObject, PKCanvasViewDelegate, UIGestureRecognizerDelegate {
    weak var canvas: InkCanvasView?

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        canvas?.isPencilDown != true
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        other === canvas?.drawingGestureRecognizer
    }

    func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
        canvas?.onChange?()
    }
}

/// Knows whether the Pencil is touching the page, without ever taking a touch.
private final class PencilWatcher: UIGestureRecognizer {
    private(set) var isDown = false
    var onChange: (() -> Void)?

    init() {
        super.init(target: nil, action: nil)
        allowedTouchTypes = [NSNumber(value: UITouch.TouchType.pencil.rawValue)]
        cancelsTouchesInView = false
        delaysTouchesEnded = false
    }

    override func canPrevent(_ other: UIGestureRecognizer) -> Bool { false }
    override func canBePrevented(by other: UIGestureRecognizer) -> Bool { false }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        guard !isDown else { return }
        isDown = true
        onChange?()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { lift() }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { lift() }

    private func lift() {
        onChange?()
        state = .failed
    }

    override func reset() {
        super.reset()
        isDown = false
    }
}

/// The system tool palette (pens, highlighter, eraser, lasso, ruler, colors),
/// shared by both readers so the chosen tool carries over between books.
@MainActor
enum InkTools {
    private static let picker: PKToolPicker = {
        let picker = PKToolPicker()
        picker.stateAutosaveName = "reader.markup"
        // The markup bar has its own switch for drawing with a finger.
        picker.showsDrawingPolicyControls = false
        return picker
    }()

    /// `style` is that of the page, not the app: PencilKit swaps black and white
    /// ink between light and dark, and the palette has to show the same colors.
    static func show(for responder: UIResponder, style: UIUserInterfaceStyle) {
        picker.colorUserInterfaceStyle = style
        picker.setVisible(true, forFirstResponder: responder)
        responder.becomeFirstResponder()
    }

    static func hide(for responder: UIResponder) {
        picker.setVisible(false, forFirstResponder: responder)
        responder.resignFirstResponder()
    }

    /// Makes the palette appear for `canvas` too, and sets its tool.
    static func connect(_ canvas: PKCanvasView) {
        picker.addObserver(canvas)
        picker.setVisible(true, forFirstResponder: canvas)
        canvas.tool = picker.selectedTool
    }

    static func disconnect(_ canvas: PKCanvasView) {
        picker.setVisible(false, forFirstResponder: canvas)
        picker.removeObserver(canvas)
    }
}

enum Ink {
    /// Splits a page of ink into marks that can move independently when the text
    /// reflows. Strokes near each other stay together, so a written word or a
    /// circled phrase never comes apart.
    ///
    /// `saved` lists the strokes of marks already on the page. Those only change
    /// when a new stroke comes near, so writing in one place never disturbs, or
    /// joins together, what was written elsewhere.
    static func clusters(of strokes: [PKStroke], saved: [[Int]] = [], reach: CGFloat = 16) -> [Cluster] {
        var groups = saved.enumerated().map { number, indices in
            Cluster(bounds: indices.reduce(CGRect.null) { $0.union(strokes[$1].renderBounds) },
                    indices: indices, saved: [number], isChanged: false)
        }
        let known = Set(saved.joined())
        for (index, stroke) in strokes.enumerated() where !known.contains(index) {
            let bounds = stroke.renderBounds
            guard !bounds.isNull, !bounds.isInfinite else { continue }
            var merged = Cluster(bounds: bounds, indices: [index], saved: [], isChanged: true)
            // Growing a group can bring it within reach of others, so repeat.
            while let near = groups.firstIndex(where: {
                $0.bounds.insetBy(dx: -reach, dy: -reach).intersects(merged.bounds.insetBy(dx: -reach, dy: -reach))
            }) {
                let other = groups.remove(at: near)
                merged = Cluster(bounds: merged.bounds.union(other.bounds), indices: merged.indices + other.indices,
                                 saved: other.saved + merged.saved, isChanged: true)
            }
            groups.append(merged)
        }
        return groups
    }

    struct Cluster {
        var bounds: CGRect
        var indices: [Int]
        /// Which of the saved marks are part of it.
        var saved: [Int]
        var isChanged: Bool
    }

    /// Tells a stroke apart from others and from itself once erased, moved, or
    /// recolored. PencilKit gives strokes no identity of their own.
    static func signature(of stroke: PKStroke) -> String {
        let bounds = stroke.renderBounds, path = stroke.path
        let numbers = [path.creationDate.timeIntervalSinceReferenceDate * 1000,
                       bounds.minX * 4, bounds.minY * 4, bounds.width * 4, bounds.height * 4]
        return numbers.map { String(Int($0.rounded())) }.joined(separator: ",")
            + "|\(path.count)|\(stroke.ink.inkType.rawValue)|\(stroke.ink.color.description)|\(shape(of: stroke.mask))"
    }

    /// Rubbing a hole in a stroke changes nothing about it but its mask.
    private static func shape(of mask: UIBezierPath?) -> Int {
        guard let mask else { return 0 }
        var hasher = Hasher()
        mask.cgPath.applyWithBlock { element in
            let count: Int
            switch element.pointee.type {
            case .moveToPoint, .addLineToPoint: count = 1
            case .addQuadCurveToPoint: count = 2
            case .addCurveToPoint: count = 3
            default: count = 0
            }
            hasher.combine(element.pointee.type.rawValue)
            for index in 0..<count {
                let point = element.pointee.points[index]
                hasher.combine(Int((point.x * 4).rounded()))
                hasher.combine(Int((point.y * 4).rounded()))
            }
        }
        return hasher.finalize()
    }

    static func drawing(from data: Data?) -> PKDrawing? {
        data.flatMap { try? PKDrawing(data: $0) }
    }

    static func image(of drawing: PKDrawing, in rect: CGRect, scale: CGFloat, style: UIUserInterfaceStyle) -> UIImage {
        var image = UIImage()
        UITraitCollection(userInterfaceStyle: style).performAsCurrent {
            image = drawing.image(from: rect, scale: scale)
        }
        return image
    }
}

/// The pin that marks a typed note on the page.
enum NotePin {
    static let size: CGFloat = 32

    static let image: UIImage = {
        let bounds = CGRect(x: 0, y: 0, width: size, height: size)
        return UIGraphicsImageRenderer(bounds: bounds).image { context in
            context.cgContext.setShadow(offset: CGSize(width: 0, height: 1), blur: 2,
                                        color: UIColor.black.withAlphaComponent(0.35).cgColor)
            UIColor(red: 1, green: 0.84, blue: 0.33, alpha: 1).setFill()
            UIBezierPath(roundedRect: bounds.insetBy(dx: 4, dy: 4), cornerRadius: 6).fill()
            context.cgContext.setShadow(offset: .zero, blur: 0, color: nil)
            UIColor(red: 0.35, green: 0.26, blue: 0.05, alpha: 1).setFill()
            for (row, width) in [CGFloat(14), 14, 9].enumerated() {
                UIBezierPath(roundedRect: CGRect(x: 9, y: 10.5 + CGFloat(row) * 4.5, width: width, height: 1.8),
                             cornerRadius: 0.9).fill()
            }
        }
    }()
}
