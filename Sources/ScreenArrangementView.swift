import AppKit

// Each Mac retains its Quartz display positions when the groups swap.
final class ScreenArrangementView: NSView {
    private(set) var peerSide: ScreenSide = .right
    private var peerID: String?
    private var localName = ui("this Mac")
    private var peerName = ui("other Mac")
    private var switchHint = ""
    private var editable = false
    private var draggingLocal: Bool?
    private var dragStart = CGPoint.zero
    private var dragOffset: CGFloat = 0
    private var dragCenter: CGFloat = 0
    private var proposedSide: ScreenSide = .right
    private var moved = false
    var onAlign: ((CGFloat) -> Void)?
    private var alignedEdges = false
    private var verticalDrag = false
    private var initialOffset: CGFloat = 0
    private var initialScale: CGFloat = 1
    private var previewOffset: CGFloat?
    var onSelect: ((CGRect, ScreenSide) -> Void)?
    private var localFrames = [CGRect]()
    private var peerFrames = [CGRect]()
    private var layout: ScreenLayout?
    var onCommit: ((ScreenSide) -> Void)?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { editable }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: 164) }
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setAccessibilityElement(true); setAccessibilityRole(.group)
        setAccessibilityLabel(ui("Screen layout"))
        setAccessibilityHelp(ui("Use Swap Screens to switch the left and right Macs."))
        toolTip = ui("Drag a screen to rearrange it, or select it and use the arrow keys.")
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(peerID: String?, localName: String, peerName: String, side: ScreenSide, editable: Bool, localFrames: [CGRect] = [], peerFrames: [CGRect] = [], layout: ScreenLayout? = nil, alignedEdges: Bool = false, switchHint: String = "") {
        if self.layout != layout || self.alignedEdges != alignedEdges || self.peerID != peerID || peerSide != side || !editable || self.localFrames != localFrames || self.peerFrames != peerFrames { cancelDrag() }
        self.alignedEdges = alignedEdges
        self.localFrames = localFrames; self.peerFrames = peerFrames; self.layout = layout
        self.peerID = peerID; self.localName = localName; self.peerName = peerName
        peerSide = side; self.editable = editable; self.switchHint = switchHint
        setAccessibilityValue(peerID == nil ? ui("Waiting for the other Mac") : (side == .right ? ui("1: this Mac on the left, 2: %1$@ on the right", "\(peerName)") : ui("1: %1$@ on the left, 2: this Mac on the right", "\(peerName)")))
        window?.invalidateCursorRects(for: self); needsDisplay = true
    }
    private var cardSize: NSSize { NSSize(width: min(188, max(100, (bounds.width - 64) / 2)), height: 112) }
    private func slot(_ side: ScreenSide) -> NSRect {
        let size = cardSize
        return NSRect(x: bounds.midX + (side == .left ? -size.width - 12 : 12), y: 22, width: size.width, height: size.height)
    }
    private func frame(local: Bool, side: ScreenSide) -> NSRect { slot(local ? side.opposite : side) }
    private func dragFrame() -> NSRect { NSRect(x: dragCenter - cardSize.width / 2, y: 18, width: cardSize.width, height: cardSize.height) }
    override func resetCursorRects() {
        guard editable else { return }
        addCursorRect(slot(.left), cursor: .openHand); addCursorRect(slot(.right), cursor: .openHand)
    }
    override func mouseDown(with event: NSEvent) {
        guard editable, peerID != nil else { return }
        let point = convert(event.locationInWindow, from: nil)
        let local = frame(local: true, side: peerSide).contains(point)
        guard local || frame(local: false, side: peerSide).contains(point) else { return }
        window?.makeFirstResponder(self)
        draggingLocal = local; dragStart = point; moved = false; proposedSide = peerSide
        dragCenter = frame(local: local, side: peerSide).midX; dragOffset = point.x - dragCenter
        if let map = diagram {
            initialOffset = map.alignment.offset
            initialScale = map.scale
        }
        NSCursor.closedHand.set(); needsDisplay = true
    }
    override func mouseDragged(with event: NSEvent) {
        guard let local = draggingLocal, editable else { return }
        let point = convert(event.locationInWindow, from: nil)
        let dx = point.x - dragStart.x, dy = point.y - dragStart.y
        if !moved {
            guard max(abs(dx), abs(dy)) >= 4 else { return }
            verticalDrag = abs(dy) > abs(dx) && diagram != nil
            moved = true
        }
        if verticalDrag {
            let slot = local ? peerSide.opposite : peerSide
            let offset = initialOffset + (slot == .right ? dy : -dy) / initialScale
            previewOffset = abs(offset * initialScale) < 3 ? 0 : offset.rounded()
            needsDisplay = true
            return
        }
        dragCenter = min(bounds.maxX - cardSize.width / 2 - 8, max(cardSize.width / 2 + 8, point.x - dragOffset))
        // A dead band prevents rapid slot changes near the midpoint.
        if dragCenter < bounds.midX - 8 { proposedSide = local ? .right : .left }
        else if dragCenter > bounds.midX + 8 { proposedSide = local ? .left : .right }
        needsDisplay = true
    }
    override func mouseUp(with event: NSEvent) {
        guard let local = draggingLocal else { return }
        let point = convert(event.locationInWindow, from: nil)
        let commit = editable && moved && bounds.contains(point) && proposedSide != peerSide
        let slot = local ? peerSide.opposite : peerSide
        let hit = editable && !moved && hypot(point.x - dragStart.x, point.y - dragStart.y) < 4
            ? tiles(local, in: frame(local: local, side: peerSide)).first { $0.box.contains(point) } : nil
        let offset = verticalDrag && editable && bounds.contains(point) ? diagram?.alignment.offset : nil
        let result = proposedSide; cancelDrag()
        if let offset { onAlign?(offset) }
        if let hit { onSelect?(hit.display, slot) }
        if commit { onCommit?(result) }
    }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { cancelDrag(); return }
        if editable, event.keyCode == 123 || event.keyCode == 124 {
            cancelDrag()
            let side: ScreenSide = event.keyCode == 123 ? .left : .right
            if side != peerSide { onCommit?(side) }
            return
        }
        super.keyDown(with: event)
    }
    override func resignFirstResponder() -> Bool { cancelDrag(); return true }
    private func cancelDrag() {
        previewOffset = nil; verticalDrag = false
        draggingLocal = nil; moved = false; proposedSide = peerSide
        window?.invalidateCursorRects(for: self); needsDisplay = true
    }
    override func draw(_ dirtyRect: NSRect) {
        let background = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 10, yRadius: 10)
        NSColor.windowBackgroundColor.withAlphaComponent(0.55).setFill(); background.fill()
        let side = draggingLocal == nil ? peerSide : proposedSide
        if let local = draggingLocal, moved, !verticalDrag {
            let target = NSBezierPath(roundedRect: frame(local: local, side: side).insetBy(dx: -4, dy: -4), xRadius: 10, yRadius: 10)
            NSColor.controlAccentColor.withAlphaComponent(0.08).setFill(); target.fill()
            NSColor.controlAccentColor.withAlphaComponent(0.45).setStroke(); target.setLineDash([4, 4], count: 2, phase: 0); target.stroke()
            drawCard(local: !local, rect: frame(local: !local, side: side), lifted: false)
            drawCard(local: local, rect: dragFrame(), lifted: true)
        } else {
            drawCard(local: true, rect: frame(local: true, side: side), lifted: false)
            drawCard(local: false, rect: frame(local: false, side: side), lifted: false)
            if peerID != nil { drawText("↔", rect: NSRect(x: bounds.midX - 12, y: (diagram?.markerY ?? 73) - 12, width: 24, height: 24), size: 16, color: .secondaryLabelColor) }
        }
        let sides = switchHint.isEmpty ? ui("Left screen  ·  Right screen") : switchHint
        let caption = peerID == nil ? ui("Connect a Mac to arrange screens") : draggingLocal == nil ? sides : ui("Release to apply on both Macs")
        drawText(caption, rect: NSRect(x: 12, y: 142, width: bounds.width - 24, height: 16), size: 10, color: .secondaryLabelColor)
        if window?.firstResponder === self, editable {
            NSColor.keyboardFocusIndicatorColor.setStroke(); background.lineWidth = 2; background.stroke()
        }
    }
    // Project both Macs into one coordinate space. The same overlap drives
    // hit testing, the teal marks and the input session.
    private struct Diagram {
        let alignment: ScreenGeometry.Alignment
        let scale: CGFloat
        let centerY: CGFloat
        var markerY: CGFloat { 66 + (alignment.left.band.midY - centerY) * scale }
    }
    private var diagram: Diagram? {
        guard alignedEdges else { return nil }
        let side = draggingLocal == nil ? peerSide : proposedSide
        let left = side == .right ? localFrames : peerFrames
        let right = side == .right ? peerFrames : localFrames
        let saved = side == peerSide ? layout : nil
        guard let map = ScreenGeometry.Alignment(left: left, right: right, layout: saved,
                                                 offset: previewOffset ?? saved?.verticalOffset ?? 0) else { return nil }
        let a = left.reduce(CGRect.null) { $0.union($1) }
        let b = right.reduce(CGRect.null) { $0.union($1) }.offsetBy(dx: 0, dy: map.rightOriginY)
        let height = a.union(b).height
        let scale = min((cardSize.width - 8) / max(a.width, b.width), (cardSize.height - 26) / height)
        return Diagram(alignment: map, scale: scale, centerY: a.union(b).midY)
    }
    private func tiles(_ local: Bool, in rect: CGRect) -> [(display: CGRect, box: CGRect)] {
        let frames = local ? localFrames : peerFrames
        guard !frames.isEmpty else { return [] }
        let union = frames.reduce(CGRect.null) { $0.union($1) }
        if let map = diagram {
            let side = draggingLocal == nil ? peerSide : proposedSide
            let left = (local ? side.opposite : side) == .left
            let x = left ? rect.maxX - 4 - union.maxX * map.scale : rect.minX + 4 - union.minX * map.scale
            let y = rect.midY - 12 + ((left ? 0 : map.alignment.rightOriginY) - map.centerY) * map.scale
            return frames.map { r in
                (r, CGRect(x: x + r.minX * map.scale, y: y + r.minY * map.scale,
                           width: r.width * map.scale, height: r.height * map.scale))
            }
        }
        let scale = min((rect.width - 8) / union.width, (rect.height - 26) / union.height)
        return frames.map { r in
            (r, CGRect(x: rect.midX + (r.minX - union.midX) * scale,
                       y: rect.midY - 12 + (r.minY - union.midY) * scale,
                       width: r.width * scale, height: r.height * scale))
        }
    }
    private func drawCard(local: Bool, rect: NSRect, lifted: Bool) {
        let tiles = tiles(local, in: rect)
        if !tiles.isEmpty {
            let side = draggingLocal == nil ? peerSide : proposedSide
            let slot = local ? side.opposite : side
            let selected = side == peerSide ? layout?.selected(slot) : nil
            let crossing = diagram.map { slot == .left ? $0.alignment.left : $0.alignment.right } ?? ScreenGeometry.crossing(local ? localFrames : peerFrames, toward: slot.opposite, preferred: selected)
            for (display, box) in tiles {
                let active = display == crossing?.screen
                let tint: NSColor = active ? .systemTeal : .secondaryLabelColor
                let body = NSBezierPath(roundedRect: box, xRadius: 4, yRadius: 4)
                tint.withAlphaComponent(lifted ? 0.3 : 0.14).setFill(); body.fill()
                tint.withAlphaComponent(0.6).setStroke(); body.stroke()
                if display.origin == .zero && box.width > 14 && box.height > 10 {
                    NSColor.labelColor.withAlphaComponent(0.6).setFill()
                    NSBezierPath(roundedRect: CGRect(x: box.minX + 4, y: box.minY + 4, width: box.width - 8, height: 2), xRadius: 1, yRadius: 1).fill()
                }
                if active, let band = crossing?.band {
                    let scale = box.height / display.height
                    tint.setFill()
                    NSBezierPath(roundedRect: CGRect(x: (slot == .left ? box.maxX : box.minX) - 2,
                        y: box.minY + (band.minY - display.minY) * scale, width: 4, height: band.height * scale),
                        xRadius: 2, yRadius: 2).fill()
                }
                if box.width >= 66 && box.height >= 32 {
                    drawText("\(Int(display.width)) × \(Int(display.height))", rect: CGRect(x: box.minX, y: box.midY - 6, width: box.width, height: 14), size: box.width < 76 ? 9 : 10, color: .labelColor)
                }
            }
            let center = tiles.reduce(CGRect.null) { $0.union($1.box) }.midX
            let label = "\(slot.slot) · \(local ? localName : peerName)"
            let width = min(rect.width, max(2 * min(center - rect.minX, rect.maxX - center),
                ceil((label as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12, weight: .medium)]).width) + 4))
            let x = min(rect.maxX - width, max(rect.minX, center - width / 2))
            drawText(label, rect: CGRect(x: x, y: rect.maxY - 18, width: width, height: 18), size: 12, weight: .medium, color: .labelColor)
            return
        }
        let screen = NSRect(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height - 22)
        let connected = local || peerID != nil
        let body = NSBezierPath(roundedRect: screen, xRadius: 7, yRadius: 7)
        NSGraphicsContext.saveGraphicsState()
        if lifted { let shadow = NSShadow(); shadow.shadowBlurRadius = 8; shadow.shadowOffset = NSSize(width: 0, height: -3); shadow.shadowColor = NSColor.black.withAlphaComponent(0.22); shadow.set() }
        (connected ? (local ? NSColor.controlBackgroundColor : NSColor.systemTeal.withAlphaComponent(0.10)) : NSColor.quaternaryLabelColor.withAlphaComponent(0.12)).setFill(); body.fill()
        NSGraphicsContext.restoreGraphicsState()
        (connected && !local ? NSColor.systemTeal.withAlphaComponent(lifted ? 0.9 : 0.55) : NSColor.separatorColor).setStroke()
        body.lineWidth = lifted ? 2 : 1; body.stroke()
        if local {
            NSColor.labelColor.withAlphaComponent(0.55).setFill()
            NSBezierPath(roundedRect: NSRect(x: screen.minX + 8, y: screen.minY + 7, width: screen.width - 16, height: 4), xRadius: 2, yRadius: 2).fill()
        }
        let side = draggingLocal == nil ? peerSide : proposedSide
        let number = (local ? side.opposite : side).slot
        let name = local ? ui("this Mac") : peerName
        drawText(peerID == nil ? name : "\(number) · \(name)", rect: NSRect(x: screen.minX + 10, y: screen.minY + 31, width: screen.width - 20, height: 20), size: 13, weight: .semibold, color: connected ? .labelColor : .secondaryLabelColor)
        drawText(local ? localName : (peerID == nil ? ui("Waiting for connection") : ui("Connected Mac")), rect: NSRect(x: screen.minX + 10, y: screen.minY + 54, width: screen.width - 20, height: 16), size: 10, color: .secondaryLabelColor)
        NSColor.tertiaryLabelColor.setFill()
        NSBezierPath(roundedRect: NSRect(x: rect.midX - 2, y: screen.maxY + 1, width: 4, height: 8), xRadius: 1, yRadius: 1).fill()
        NSBezierPath(roundedRect: NSRect(x: rect.midX - 19, y: screen.maxY + 8, width: 38, height: 3), xRadius: 1.5, yRadius: 1.5).fill()
    }
    private func drawText(_ text: String, rect: NSRect, size: CGFloat, weight: NSFont.Weight = .regular, color: NSColor) {
        let style = NSMutableParagraphStyle(); style.alignment = .center; style.lineBreakMode = .byTruncatingTail
        (text as NSString).draw(in: rect, withAttributes: [.font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color, .paragraphStyle: style])
    }
}
