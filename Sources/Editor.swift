import AppKit
import Carbon.HIToolbox
import UniformTypeIdentifiers

@MainActor
final class EditorWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    private var saving = false
    private var finished = false
    var onFinish: (() -> Void)?

    init(screen: NSScreen, snapshot: CGImage, mode: CaptureMode) {
        super.init(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
        setFrame(screen.frame, display: false)
        isReleasedWhenClosed = false
        level = .screenSaver
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        isMovable = false
        hasShadow = false

        let canvas = EditorCanvas(snapshot: snapshot, size: screen.frame.size, mode: mode)
        contentView = canvas
        initialFirstResponder = canvas
        canvas.onCancel = { [weak self] in self?.finish() }
        canvas.onOutput = { [weak self] image, save in self?.output(image, save: save) }
        canvas.onError = { [weak self] error in self?.showError(error) }
    }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

    func present() {
        guard !saving, !finished else { return }
        makeKeyAndOrderFront(nil)
        makeFirstResponder(contentView)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        orderOut(nil)
        contentView = nil
        onFinish?()
    }

    private func output(_ image: CGImage, save: Bool) {
        do {
            if save {
                chooseDestination(for: try CaptureOutput.png(from: image))
            } else {
                try CaptureOutput.copy(image)
                finish()
            }
        } catch { showError(error) }
    }

    private func chooseDestination(for data: Data) {
        let panel = NSSavePanel()
        panel.title = "保存截图"
        panel.allowedContentTypes = [.png]
        panel.canCreateDirectories = true
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH-mm-ss"
        panel.nameFieldStringValue = "截图 \(formatter.string(from: Date())).png"
        saving = true
        orderOut(nil)
        panel.begin { [weak self] response in
            guard let self else { return }
            self.saving = false
            if response == .OK, let url = panel.url {
                do {
                    try CaptureOutput.save(data, to: url)
                    self.finish()
                    return
                } catch { self.showError(error) }
            }
            self.present()
        }
    }

    private func showError(_ error: Error) {
        let alert = NSAlert(error: error)
        if isVisible {
            level = .floating
            alert.runModal()
            level = .screenSaver
            present()
        } else {
            alert.runModal()
        }
    }
}

@MainActor
private final class EditorToolbarButton: NSButton {
    var restingColor = NSColor.clear {
        didSet { refreshBackground() }
    }
    override var isEnabled: Bool {
        didSet { refreshBackground() }
    }

    private var hoverArea: NSTrackingArea?
    private var hovered = false

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        hovered = true
        refreshBackground()
    }

    override func mouseExited(with event: NSEvent) {
        hovered = false
        refreshBackground()
    }

    override func draw(_ dirtyRect: NSRect) {
        guard imagePosition == .imageLeft, let image, let font else {
            super.draw(dirtyRect)
            return
        }
        let ink = contentTintColor ?? .white
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: ink]
        let size = title.size(withAttributes: attributes)
        let gap: CGFloat = 7
        let x = ((bounds.width - image.size.width - gap - size.width) / 2).rounded()
        let icon = image.withSymbolConfiguration(.init(paletteColors: [ink])) ?? image
        icon.draw(in: CGRect(x: x, y: ((bounds.height - image.size.height) / 2).rounded(),
                             width: image.size.width, height: image.size.height),
                  from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        title.draw(at: CGPoint(x: x + image.size.width + gap, y: ((bounds.height - size.height) / 2).rounded()),
                   withAttributes: attributes)
        if isHighlighted {
            NSColor.black.withAlphaComponent(0.12).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 10, yRadius: 10).fill()
        }
    }

    private func refreshBackground() {
        let color = hovered && isEnabled
            ? restingColor.blended(withFraction: 0.13, of: .white) ?? restingColor
            : restingColor
        layer?.backgroundColor = color.cgColor
    }
}

@MainActor
final class EditorCanvas: NSView, NSTextFieldDelegate {
    private enum Tool: Int, CaseIterable {
        case rectangle, ellipse, arrow, brush, mosaic, text, emoji

        var title: String {
            switch self {
            case .rectangle: return "矩形"
            case .ellipse: return "椭圆"
            case .arrow: return "箭头"
            case .brush: return "画笔"
            case .mosaic: return "马赛克"
            case .text: return "文字"
            case .emoji: return "表情"
            }
        }

        var symbol: String {
            switch self {
            case .rectangle: return "rectangle"
            case .ellipse: return "oval"
            case .arrow: return "arrow.up.right"
            case .brush: return "pencil.tip"
            case .mosaic: return "squareshape.split.3x3"
            case .text: return "textformat"
            case .emoji: return "face.smiling"
            }
        }

        var drawsStroke: Bool { self == .brush || self == .mosaic }
        var usesColor: Bool { self != .mosaic && self != .emoji }
    }

    private enum Edit {
        case annotation(index: Int, before: Annotation?, after: Annotation)
        case crop(before: CGRect, after: CGRect)
    }

    private struct BoxDrag {
        let original: CGRect
        let grip: CGPoint
        let annotationIndex: Int?
    }

    private static let palette: [(String, NSColor)] = [
        ("红色", NSColor(srgbRed: 1, green: 0.24, blue: 0.25, alpha: 1)),
        ("橙色", NSColor(srgbRed: 1, green: 0.53, blue: 0.10, alpha: 1)),
        ("黄色", NSColor(srgbRed: 1, green: 0.81, blue: 0.18, alpha: 1)),
        ("绿色", NSColor(srgbRed: 0.22, green: 0.78, blue: 0.39, alpha: 1)),
        ("蓝色", NSColor(srgbRed: 0.24, green: 0.56, blue: 1, alpha: 1)),
        ("白色", .white), ("黑色", .black)
    ]
    private static let emojis = ["👍", "✅", "❌", "⭐", "🙂", "❗"]
    private static let selectionTint = NSColor(srgbRed: 0.60, green: 0.80, blue: 1, alpha: 1)
    private static let toolbarPadding: CGFloat = 10
    private static let buttonSize: CGFloat = 44

    private let snapshot: CGImage
    private let preview: NSImage
    private let mode: CaptureMode
    private let toolbar = NSView()
    private let mainRow = NSStackView()
    private let drawingRow = NSStackView()
    private let shapes = NSStackView()
    private let otherTools = NSStackView()
    private let history = NSStackView()
    private let footer = NSStackView()
    private let optionsRow = NSStackView()
    private let outputRow = NSStackView()
    private let colorOptions = NSStackView()
    private let emojiOptions = NSStackView()
    private let sizeOptions = NSStackView()
    private var toolButtons: [EditorToolbarButton] = []
    private var undoButton: EditorToolbarButton?
    private var redoButton: EditorToolbarButton?
    private var colorIndex = 0
    private var emojiIndex = 0
    private var annotationSize: Annotation.Size = .medium
    private var annotationColor: NSColor { Self.palette[colorIndex].1 }
    private var tool: Tool = .rectangle
    private var selection: CGRect?
    private var dragOrigin: CGPoint?
    private var dragEnd: CGPoint?
    private var selectionDraft: CGRect?
    private var strokePoints: [CGPoint] = []
    private var constrainShape = false
    private var pixelation: CGImage?
    private var annotations: [Annotation] = []
    private var edits: [Edit] = []
    private var undone: [Edit] = []
    private var selectedRectangle: Int?
    private var boxDrag: BoxDrag?
    private var adjustedBox: CGRect?
    private var textField: NSTextField?
    private var textOrigin: CGPoint?
    private var editingTextIndex: Int?
    private var cursorTracking: NSTrackingArea?
    var onOutput: ((CGImage, Bool) -> Void)?
    var onCancel: (() -> Void)?
    var onError: ((Error) -> Void)?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override var isOpaque: Bool { true }

    init(snapshot: CGImage, size: CGSize, mode: CaptureMode) {
        self.snapshot = snapshot
        self.preview = NSImage(cgImage: snapshot, size: size)
        self.mode = mode
        self.selection = mode == .fullScreen ? CGRect(origin: .zero, size: size) : nil
        super.init(frame: CGRect(origin: .zero, size: size))
        setAccessibilityLabel("截图编辑")
        setUpToolbar()
        updateToolbar()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    override func draw(_ dirtyRect: NSRect) {
        preview.draw(in: bounds, from: .zero, operation: .copy, fraction: 1, respectFlipped: true, hints: nil)

        let visible = (boxDrag?.annotationIndex == nil ? adjustedBox : nil) ?? selection ?? selectionDraft
        if mode == .region {
            let shade = NSBezierPath(rect: bounds)
            if let visible { shade.appendRect(visible) }
            shade.windingRule = .evenOdd
            NSColor.black.withAlphaComponent(0.42).setFill()
            shade.fill()
        }

        guard let visible else { return }
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: visible).addClip()
        for (index, annotation) in annotations.enumerated() where index != editingTextIndex {
            let preview: Annotation
            if boxDrag?.annotationIndex == index, let adjustedBox {
                preview = Annotation(mark: .rectangle(adjustedBox), color: annotation.color, size: annotation.size)
            } else {
                preview = annotation
            }
            preview.draw(pixelation: pixelation, displaySize: bounds.size)
        }
        dragAnnotation()?.draw(pixelation: pixelation, displaySize: bounds.size)
        if let index = selectedRectangle, case .rectangle(let rect) = annotations[index].mark {
            drawHandles(adjustedBoxForAnnotation ?? rect, tint: annotations[index].color)
        }
        NSGraphicsContext.restoreGraphicsState()

        if mode == .region {
            NSColor.controlAccentColor.setStroke()
            let border = NSBezierPath(rect: visible)
            border.lineWidth = 1.5
            border.stroke()
            if selection != nil { drawHandles(visible, tint: .controlAccentColor) }
        }
    }

    private var adjustedBoxForAnnotation: CGRect? {
        boxDrag?.annotationIndex == nil ? nil : adjustedBox
    }

    private func drawHandles(_ rect: CGRect, tint: NSColor) {
        for x in [rect.minX, rect.midX, rect.maxX] {
            for y in [rect.minY, rect.midY, rect.maxY] where x != rect.midX || y != rect.midY {
                let handle = NSBezierPath(rect: CGRect(x: x - 3, y: y - 3, width: 6, height: 6))
                NSColor.white.setFill()
                handle.fill()
                tint.setStroke()
                handle.stroke()
            }
        }
    }

    override func layout() {
        super.layout()
        guard let selection else { return }
        let margin: CGFloat = 8
        let padding = Self.toolbarPadding
        let rowSpacing: CGFloat = 8
        let availableWidth = bounds.width - 2 * (margin + padding)
        fitToolbarRow(drawingRow, to: availableWidth, verticalAlignment: .leading)
        fitToolbarRow(mainRow, to: availableWidth, verticalAlignment: .leading)
        fitToolbarRow(optionsRow, to: availableWidth, verticalAlignment: .leading)
        fitToolbarRow(footer, to: availableWidth, verticalAlignment: .trailing)
        let mainSize = mainRow.fittingSize
        let footerSize = footer.fittingSize
        let width = max(mainSize.width, footerSize.width) + 2 * padding
        let height = mainSize.height + rowSpacing + footerSize.height + 2 * padding
        let x = max(margin, min(selection.maxX - width, bounds.maxX - width - margin))
        let below = selection.maxY + margin
        let above = selection.minY - height - margin
        let y: CGFloat
        if below + height <= bounds.maxY { y = below }
        else if above >= margin { y = above }
        else if mode == .region, selection.height >= height + 2 * margin { y = selection.maxY - height - margin }
        else { y = max(margin, bounds.maxY - height - margin) }
        toolbar.frame = CGRect(x: x, y: y, width: width, height: height)
        if let field = textField, toolbar.frame.intersects(field.frame) {
            if field.frame.minY >= height + 2 * margin {
                toolbar.frame.origin.y = field.frame.minY - height - margin
            } else if field.frame.maxY + height + 2 * margin <= bounds.maxY {
                toolbar.frame.origin.y = field.frame.maxY + margin
            }
        }
        mainRow.frame = CGRect(x: padding, y: padding + footerSize.height + rowSpacing,
                               width: mainSize.width, height: mainSize.height)
        footer.frame = CGRect(x: width - padding - footerSize.width, y: padding,
                              width: footerSize.width, height: footerSize.height)
        window?.invalidateCursorRects(for: self)
    }

    private func fitToolbarRow(_ row: NSStackView, to width: CGFloat, verticalAlignment: NSLayoutConstraint.Attribute) {
        let views = row.arrangedSubviews.filter { !$0.isHidden }
        let required = views.reduce(CGFloat.zero) { $0 + $1.fittingSize.width }
            + CGFloat(max(0, views.count - 1)) * row.spacing
        let orientation: NSUserInterfaceLayoutOrientation = required <= width ? .horizontal : .vertical
        if row.orientation != orientation {
            row.orientation = orientation
            row.alignment = orientation == .horizontal ? .centerY : verticalAlignment
        }
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if let selection {
            addCursorRect(selection, cursor: tool == .text ? .iBeam : .crosshair)
        } else {
            addCursorRect(bounds, cursor: .crosshair)
        }
        if !toolbar.isHidden { addCursorRect(toolbar.frame, cursor: .arrow) }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let cursorTracking { removeTrackingArea(cursorTracking) }
        let tracking = NSTrackingArea(rect: .zero, options: [.cursorUpdate, .activeInKeyWindow, .inVisibleRect],
                                     owner: self, userInfo: nil)
        addTrackingArea(tracking)
        cursorTracking = tracking
    }

    override func cursorUpdate(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if !toolbar.isHidden, toolbar.frame.contains(point) {
            NSCursor.arrow.set()
        } else if let selection, let adjustment = boxAdjustment(at: point, within: selection) {
            let grip = adjustment.grip
            if grip == .zero { NSCursor.openHand.set() }
            else if grip.x == 0 { NSCursor.resizeUpDown.set() }
            else if grip.y == 0 { NSCursor.resizeLeftRight.set() }
            else { NSCursor.crosshair.set() }
        } else {
            (tool == .text && selection?.contains(point) == true ? NSCursor.iBeam : NSCursor.crosshair).set()
        }
    }

    override func mouseDown(with event: NSEvent) {
        finishText()
        window?.makeFirstResponder(self)
        let point = convert(event.locationInWindow, from: nil)
        if let selection {
            if let adjustment = boxAdjustment(at: point, within: selection) {
                boxDrag = adjustment
                adjustedBox = adjustment.original
                dragOrigin = point
                selectedRectangle = adjustment.annotationIndex
                needsDisplay = true
                return
            }
            guard selection.contains(point) else { return }
            selectedRectangle = nil
            if tool == .text {
                let index = annotations.indices.reversed().first { index in
                    guard case .text(let value, let origin) = annotations[index].mark else { return false }
                    let size = value.size(withAttributes: [.font: annotations[index].size.textFont])
                    return CGRect(origin: origin, size: size).insetBy(dx: -3, dy: -3).contains(point)
                }
                startText(at: point, within: selection, editing: index)
                return
            }
            if tool == .emoji {
                append(makeAnnotation(.emoji(Self.emojis[emojiIndex], point)))
                return
            }
            if tool == .mosaic, pixelation == nil {
                do { pixelation = try CaptureOutput.makePixelation(from: snapshot, displaySize: bounds.size) }
                catch { onError?(error); return }
            }
            if tool.drawsStroke { strokePoints = [point] }
        }
        dragOrigin = clamped(point, to: selection ?? bounds)
        dragEnd = dragOrigin
        constrainShape = event.modifierFlags.contains(.shift)
        needsDisplay = true
    }

    override func mouseDragged(with event: NSEvent) { updateDrag(event) }

    override func mouseUp(with event: NSEvent) {
        guard dragOrigin != nil else { return }
        updateDrag(event)
        if let drag = boxDrag, let adjusted = adjustedBox {
            boxDrag = nil
            adjustedBox = nil
            dragOrigin = nil
            if adjusted != drag.original {
                if let index = drag.annotationIndex {
                    let original = annotations[index]
                    let annotation = Annotation(mark: .rectangle(adjusted), color: original.color, size: original.size)
                    record(.annotation(index: index, before: original, after: annotation))
                } else {
                    record(.crop(before: drag.original, after: adjusted))
                }
            }
            needsDisplay = true
            return
        }
        let annotation = dragAnnotation()
        dragOrigin = nil
        dragEnd = nil
        strokePoints.removeAll(keepingCapacity: true)
        if let candidate = selectionDraft, candidate.width >= 4, candidate.height >= 4 {
            selection = candidate
        }
        selectionDraft = nil
        if let annotation {
            if case .rectangle = annotation.mark { selectedRectangle = annotations.count }
            append(annotation)
        } else { updateToolbar() }
    }

    override func keyDown(with event: NSEvent) {
        switch Int(event.keyCode) {
        case kVK_Escape: onCancel?()
        case kVK_Return, kVK_ANSI_KeypadEnter: output(save: false)
        default: super.keyDown(with: event)
        }
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let key = event.charactersIgnoringModifiers?.lowercased()
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if modifiers == .command, let editor = textField?.currentEditor() as? NSTextView {
            switch key {
            case "v": editor.pasteAsPlainText(nil); return true
            case "c": editor.copy(nil); return true
            case "x": editor.cut(nil); return true
            case "a": editor.selectAll(nil); return true
            default: break
            }
        }
        if key == "s", modifiers == .command, selection != nil { save(); return true }
        if key == "z", textField == nil {
            if modifiers == .command, !edits.isEmpty { undo(); return true }
            if modifiers == [.command, .shift], !undone.isEmpty { redo(); return true }
        }
        return super.performKeyEquivalent(with: event)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(insertNewline(_:)):
            finishText()
            return true
        case #selector(cancelOperation(_:)):
            finishText(commit: false)
            return true
        default: return false
        }
    }

    private func updateDrag(_ event: NSEvent) {
        guard let origin = dragOrigin else { return }
        let point = convert(event.locationInWindow, from: nil)
        if let drag = boxDrag, let selection {
            let limit = drag.annotationIndex == nil ? bounds : selection.union(drag.original)
            let original = drag.original
            let dx = point.x - origin.x, dy = point.y - origin.y
            if drag.grip == .zero {
                let x = max(limit.minX, min(original.minX + dx, limit.maxX - original.width))
                let y = max(limit.minY, min(original.minY + dy, limit.maxY - original.height))
                adjustedBox = CGRect(origin: CGPoint(x: x, y: y), size: original.size)
            } else {
                let width = min(8, original.width), height = min(8, original.height)
                let left = drag.grip.x < 0 ? max(limit.minX, min(original.minX + dx, original.maxX - width)) : original.minX
                let right = drag.grip.x > 0 ? min(limit.maxX, max(original.maxX + dx, original.minX + width)) : original.maxX
                let top = drag.grip.y < 0 ? max(limit.minY, min(original.minY + dy, original.maxY - height)) : original.minY
                let bottom = drag.grip.y > 0 ? min(limit.maxY, max(original.maxY + dy, original.minY + height)) : original.maxY
                adjustedBox = CGRect(x: left, y: top, width: right - left, height: bottom - top)
            }
            needsDisplay = true
            return
        }
        let end = clamped(point, to: selection ?? bounds)
        dragEnd = end
        constrainShape = event.modifierFlags.contains(.shift)
        if selection == nil {
            selectionDraft = rect(from: origin, to: end)
        } else if tool.drawsStroke, strokePoints.last != end {
            strokePoints.append(end)
        }
        needsDisplay = true
    }

    private func boxAdjustment(at point: CGPoint, within selection: CGRect) -> BoxDrag? {
        if mode == .region, let edge = grip(at: point, of: selection, tolerance: 6) {
            return BoxDrag(original: selection, grip: edge, annotationIndex: nil)
        }
        guard tool == .rectangle, selection.contains(point) else { return nil }
        if let index = selectedRectangle, case .rectangle(let rect) = annotations[index].mark {
            if let edge = grip(at: point, of: rect, tolerance: 6) {
                return BoxDrag(original: rect, grip: edge, annotationIndex: index)
            }
            if rect.contains(point) { return BoxDrag(original: rect, grip: .zero, annotationIndex: index) }
        }
        for index in annotations.indices.reversed() {
            guard case .rectangle(let rect) = annotations[index].mark,
                  let edge = grip(at: point, of: rect, tolerance: 6) else { continue }
            return BoxDrag(original: rect, grip: edge, annotationIndex: index)
        }
        return nil
    }

    private func grip(at point: CGPoint, of rect: CGRect, tolerance: CGFloat) -> CGPoint? {
        guard rect.insetBy(dx: -tolerance, dy: -tolerance).contains(point) else { return nil }
        let dx = min(abs(point.x - rect.minX), abs(point.x - rect.maxX))
        let dy = min(abs(point.y - rect.minY), abs(point.y - rect.maxY))
        let x: CGFloat = dx <= tolerance ? (point.x < rect.midX ? -1 : 1) : 0
        let y: CGFloat = dy <= tolerance ? (point.y < rect.midY ? -1 : 1) : 0
        return x == 0 && y == 0 ? nil : CGPoint(x: x, y: y)
    }

    private func dragAnnotation() -> Annotation? {
        guard boxDrag == nil, selection != nil, let origin = dragOrigin, let end = dragEnd else { return nil }
        switch tool {
        case .rectangle, .ellipse:
            let rect = rect(from: origin, to: end, square: constrainShape)
            guard rect.width >= 3, rect.height >= 3 else { return nil }
            return makeAnnotation(tool == .ellipse ? .ellipse(rect) : .rectangle(rect))
        case .arrow:
            return hypot(end.x - origin.x, end.y - origin.y) >= 3 ? makeAnnotation(.arrow(origin, end)) : nil
        case .brush, .mosaic:
            return makeAnnotation(tool == .brush ? .brush(strokePoints) : .mosaic(strokePoints))
        case .text, .emoji:
            return nil
        }
    }

    private func rect(from start: CGPoint, to end: CGPoint, square: Bool = false) -> CGRect {
        let width = abs(end.x - start.x)
        let height = abs(end.y - start.y)
        let side = min(width, height)
        let w = square ? side : width
        let h = square ? side : height
        return CGRect(x: end.x < start.x ? start.x - w : start.x,
                      y: end.y < start.y ? start.y - h : start.y, width: w, height: h)
    }

    private func makeAnnotation(_ mark: Annotation.Mark) -> Annotation {
        Annotation(mark: mark, color: annotationColor, size: annotationSize)
    }

    private func append(_ annotation: Annotation) {
        record(.annotation(index: annotations.count, before: nil, after: annotation))
    }

    private func record(_ edit: Edit) {
        apply(edit, reversing: false)
        edits.append(edit)
        undone.removeAll()
        updateToolbar()
        needsDisplay = true
    }

    private func apply(_ edit: Edit, reversing: Bool) {
        switch edit {
        case let .annotation(index, before, after):
            if let annotation = reversing ? before : after {
                if index == annotations.count { annotations.append(annotation) }
                else { annotations[index] = annotation }
            } else {
                annotations.remove(at: index)
            }
        case let .crop(before, after):
            selection = reversing ? before : after
        }
    }

    private func clamped(_ point: CGPoint, to rect: CGRect) -> CGPoint {
        CGPoint(x: max(rect.minX, min(point.x, rect.maxX)), y: max(rect.minY, min(point.y, rect.maxY)))
    }

    private func setUpToolbar() {
        toolbar.appearance = NSAppearance(named: .darkAqua)
        toolbar.wantsLayer = true
        toolbar.layer?.backgroundColor = NSColor(srgbRed: 0.10, green: 0.13, blue: 0.17, alpha: 1).cgColor
        toolbar.layer?.cornerRadius = 14
        toolbar.layer?.borderWidth = 1
        toolbar.layer?.borderColor = NSColor.white.withAlphaComponent(0.24).cgColor
        toolbar.layer?.shadowColor = NSColor.black.cgColor
        toolbar.layer?.shadowOpacity = 0.38
        toolbar.layer?.shadowRadius = 12
        toolbar.layer?.shadowOffset = CGSize(width: 0, height: -4)
        for row in [mainRow, drawingRow, shapes, otherTools, history, footer, optionsRow,
                    outputRow, colorOptions, emojiOptions, sizeOptions] {
            row.alignment = .centerY
            row.spacing = 4
        }
        mainRow.spacing = 12
        footer.spacing = 12
        optionsRow.spacing = 10
        outputRow.spacing = 10

        for tool in Tool.allCases {
            let group = tool.rawValue <= Tool.arrow.rawValue ? shapes : otherTools
            let button = makeButton(tool.title, symbol: tool.symbol, width: tool == .text ? 80 : Self.buttonSize,
                                    symbolSize: tool == .text ? 15 : 20, showTitle: tool == .text,
                                    action: #selector(selectTool(_:)), in: group)
            button.setButtonType(.pushOnPushOff)
            button.tag = tool.rawValue
            toolButtons.append(button)
        }
        drawingRow.addArrangedSubview(shapes)
        drawingRow.addArrangedSubview(otherTools)
        mainRow.addArrangedSubview(drawingRow)
        undoButton = makeButton("撤销", symbol: "arrow.uturn.backward", action: #selector(undo), in: history)
        redoButton = makeButton("重做", symbol: "arrow.uturn.forward", action: #selector(redo), in: history)
        if mode == .region {
            _ = makeButton("重选", symbol: "crop", action: #selector(reselect), in: history)
        }
        _ = makeButton("取消", symbol: "xmark", action: #selector(cancel), in: history)
        mainRow.addArrangedSubview(history)
        let saveButton = makeButton("保存到本地…", symbol: "arrow.down.to.line", width: 128, symbolSize: 15,
                                    showTitle: true, action: #selector(save), in: outputRow)
        saveButton.restingColor = NSColor.white.withAlphaComponent(0.08)
        saveButton.layer?.borderColor = NSColor.white.withAlphaComponent(0.22).cgColor
        saveButton.layer?.borderWidth = 1
        saveButton.toolTip = "保存到本地（⌘S）"
        let copy = makeButton("复制到剪贴板", symbol: "doc.on.doc", width: 136, symbolSize: 15,
                              showTitle: true, action: #selector(copyImage), in: outputRow)
        copy.restingColor = NSColor(srgbRed: 0.50, green: 0.78, blue: 1, alpha: 1)
        copy.contentTintColor = NSColor(srgbRed: 0.04, green: 0.14, blue: 0.24, alpha: 1)
        copy.toolTip = "复制到剪贴板（Return）"
        undoButton?.toolTip = "撤销（⌘Z）"
        redoButton?.toolTip = "重做（⇧⌘Z）"

        for (index, swatch) in Self.palette.enumerated() {
            let button = makeButton(swatch.0, symbol: "circle.fill", width: 36, height: 36, symbolSize: 18,
                                    action: #selector(chooseColor(_:)), in: colorOptions)
            button.tag = index
            button.contentTintColor = swatch.1
            button.setButtonType(.pushOnPushOff)
        }
        for (index, emoji) in Self.emojis.enumerated() {
            let button = makeButton(emoji, width: 36, height: 36, action: #selector(chooseEmoji(_:)), in: emojiOptions)
            button.font = .systemFont(ofSize: 20)
            button.tag = index
            button.setButtonType(.pushOnPushOff)
        }
        for size in Annotation.Size.allCases {
            let button = makeButton(["小", "中", "大"][size.rawValue], symbol: "circle.fill", width: 36, height: 36,
                                    symbolSize: [7, 11, 16][size.rawValue], action: #selector(chooseSize(_:)), in: sizeOptions)
            button.tag = size.rawValue
            button.setButtonType(.pushOnPushOff)
        }
        optionsRow.addArrangedSubview(colorOptions)
        optionsRow.addArrangedSubview(emojiOptions)
        optionsRow.addArrangedSubview(sizeOptions)
        footer.addArrangedSubview(optionsRow)
        footer.addArrangedSubview(outputRow)
        toolbar.addSubview(mainRow)
        toolbar.addSubview(footer)
        addSubview(toolbar)
    }

    private func makeButton(_ title: String, symbol: String? = nil, width: CGFloat? = nil,
                            height: CGFloat? = nil, symbolSize: CGFloat = 20, showTitle: Bool = false, action: Selector,
                            in row: NSStackView) -> EditorToolbarButton {
        let button = EditorToolbarButton(title: title, target: self, action: action)
        if let symbol, let image = NSImage(systemSymbolName: symbol, accessibilityDescription: title) {
            button.image = image.withSymbolConfiguration(.init(pointSize: symbolSize, weight: .medium))
            button.imagePosition = showTitle ? .imageLeft : .imageOnly
        }
        button.font = .systemFont(ofSize: 14, weight: showTitle ? .semibold : .regular)
        button.contentTintColor = .white
        button.isBordered = false
        button.setAccessibilityLabel(title)
        button.toolTip = title
        button.wantsLayer = true
        button.layer?.cornerRadius = showTitle ? 10 : 8
        button.layer?.cornerCurve = .continuous
        row.addArrangedSubview(button)
        button.widthAnchor.constraint(equalToConstant: width ?? Self.buttonSize).isActive = true
        button.heightAnchor.constraint(equalToConstant: height ?? Self.buttonSize).isActive = true
        return button
    }

    private func updateToolbar() {
        toolbar.isHidden = selection == nil
        undoButton?.isEnabled = !edits.isEmpty
        redoButton?.isEnabled = !undone.isEmpty
        colorOptions.isHidden = !tool.usesColor
        emojiOptions.isHidden = tool != .emoji
        for button in toolButtons { highlight(button, selected: button.tag == tool.rawValue) }
        for case let button as EditorToolbarButton in colorOptions.arrangedSubviews {
            highlight(button, selected: button.tag == colorIndex, tint: Self.palette[button.tag].1)
        }
        for case let button as EditorToolbarButton in emojiOptions.arrangedSubviews {
            highlight(button, selected: button.tag == emojiIndex)
        }
        for case let button as EditorToolbarButton in sizeOptions.arrangedSubviews {
            highlight(button, selected: button.tag == annotationSize.rawValue)
        }
        needsLayout = true
        window?.invalidateCursorRects(for: self)
    }

    private func highlight(_ button: EditorToolbarButton, selected: Bool, tint: NSColor? = nil) {
        button.state = selected ? .on : .off
        button.contentTintColor = tint ?? (selected ? Self.selectionTint : .white)
        button.layer?.borderWidth = selected ? 1 : 0
        button.layer?.borderColor = Self.selectionTint.withAlphaComponent(0.62).cgColor
        let swatchBackground = tint == .black ? NSColor.white.withAlphaComponent(0.24) : .clear
        button.restingColor = selected ? Self.selectionTint.withAlphaComponent(0.28) : swatchBackground
    }

    @objc private func selectTool(_ button: NSButton) {
        finishText()
        let target = selectedRectangle.flatMap { index -> CGRect? in
            if case .rectangle(let rect) = annotations[index].mark { return rect }
            return nil
        }
        selectedRectangle = nil
        if let selected = Tool(rawValue: button.tag) { tool = selected }
        window?.makeFirstResponder(self)
        updateToolbar()
        if tool == .text, let selection {
            let area = target ?? selection
            let anchor = CGPoint(x: area.midX - min(110, area.width / 2 - 8),
                                 y: area.midY - annotationSize.textFont.pointSize / 2)
            startText(at: anchor, within: selection, editing: nil)
        }
        needsDisplay = true
    }

    @objc private func chooseColor(_ button: NSButton) {
        colorIndex = button.tag
        if let field = textField, editingTextIndex == nil {
            field.textColor = annotationColor
            (field.currentEditor() as? NSTextView)?.textColor = annotationColor
            window?.makeFirstResponder(field)
        } else {
            finishText()
            window?.makeFirstResponder(self)
        }
        updateToolbar()
    }

    @objc private func chooseEmoji(_ button: NSButton) {
        emojiIndex = button.tag
        window?.makeFirstResponder(self)
        updateToolbar()
    }

    @objc private func chooseSize(_ button: NSButton) {
        if let size = Annotation.Size(rawValue: button.tag) { annotationSize = size }
        if let field = textField, editingTextIndex == nil, let selection {
            field.font = annotationSize.textFont
            field.frame.size.height = annotationSize.textFont.pointSize + 10
            field.frame.origin.y = max(selection.minY, min(field.frame.minY, selection.maxY - field.frame.height))
            textOrigin = CGPoint(x: field.frame.minX + 2, y: field.frame.minY + 2)
            window?.makeFirstResponder(field)
        } else {
            finishText()
            window?.makeFirstResponder(self)
        }
        updateToolbar()
    }

    @objc private func undo() {
        guard dragOrigin == nil else { return }
        finishText()
        selectedRectangle = nil
        if let edit = edits.popLast() {
            apply(edit, reversing: true)
            undone.append(edit)
        }
        window?.makeFirstResponder(self)
        updateToolbar()
        needsDisplay = true
    }

    @objc private func redo() {
        guard dragOrigin == nil else { return }
        finishText()
        selectedRectangle = nil
        if let edit = undone.popLast() {
            apply(edit, reversing: false)
            edits.append(edit)
        }
        window?.makeFirstResponder(self)
        updateToolbar()
        needsDisplay = true
    }

    @objc private func reselect() {
        finishText(commit: false)
        dragOrigin = nil
        dragEnd = nil
        selectionDraft = nil
        boxDrag = nil
        adjustedBox = nil
        strokePoints.removeAll(keepingCapacity: true)
        selection = nil
        selectedRectangle = nil
        annotations.removeAll()
        edits.removeAll()
        undone.removeAll()
        window?.makeFirstResponder(self)
        updateToolbar()
        needsDisplay = true
    }

    @objc private func cancel() { onCancel?() }
    @objc private func save() { output(save: true) }
    @objc private func copyImage() { output(save: false) }

    private func startText(at point: CGPoint, within rect: CGRect, editing index: Int?) {
        let previous = index.map { annotations[$0] }
        var anchor = point
        var value = ""
        if let previous, case let .text(text, origin) = previous.mark {
            anchor = CGPoint(x: origin.x - 2, y: origin.y - 2)
            value = text
        }
        let font = (previous?.size ?? annotationSize).textFont
        let height = font.pointSize + 10
        let x = max(rect.minX, min(anchor.x, rect.maxX - min(72, rect.width)))
        let y = max(rect.minY, min(anchor.y, rect.maxY - height))
        let width = min(220, rect.maxX - x)
        let field = NSTextField(frame: CGRect(x: x, y: y, width: width, height: height))
        field.appearance = NSAppearance(named: .darkAqua)
        field.placeholderString = "输入文字"
        field.setAccessibilityLabel("输入标注文字")
        field.isEditable = true
        field.isSelectable = true
        field.focusRingType = .exterior
        field.font = font
        field.textColor = previous?.color ?? annotationColor
        field.stringValue = value
        field.backgroundColor = NSColor.black.withAlphaComponent(0.65)
        field.drawsBackground = true
        field.usesSingleLineMode = true
        field.delegate = self
        textField = field
        textOrigin = CGPoint(x: x + 2, y: y + 2)
        editingTextIndex = index
        addSubview(field, positioned: .above, relativeTo: toolbar)
        field.selectText(nil)
        needsLayout = true
        needsDisplay = true
    }

    private func finishText(commit: Bool = true) {
        guard let field = textField, let origin = textOrigin else { return }
        let value = ((field.currentEditor() as? NSTextView)?.string ?? field.stringValue)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let index = editingTextIndex
        textField = nil
        textOrigin = nil
        editingTextIndex = nil
        window?.makeFirstResponder(self)
        field.removeFromSuperview()
        needsLayout = true
        needsDisplay = true
        guard commit, !value.isEmpty else { return }
        if let index, case let .text(oldValue, anchor) = annotations[index].mark {
            guard oldValue != value else { return }
            let original = annotations[index]
            let updated = Annotation(mark: .text(value, anchor), color: original.color, size: original.size)
            record(.annotation(index: index, before: original, after: updated))
        } else {
            append(makeAnnotation(.text(value, origin)))
        }
    }

    private func output(save: Bool) {
        guard dragOrigin == nil, let selection else { return }
        finishText()
        do {
            let image = try CaptureOutput.render(snapshot: snapshot, displaySize: bounds.size, selection: selection,
                                                 annotations: annotations, pixelation: pixelation)
            onOutput?(image, save)
        } catch { onError?(error) }
    }
}
