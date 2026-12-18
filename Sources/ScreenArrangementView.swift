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
        toolTip = ui("Drag a screen to rearrange it, or use the left and right arrow keys.")
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func update(peerID: String?, localName: String, peerName: String, side: ScreenSide, editable: Bool, localFrames: [CGRect] = [], peerFrames: [CGRect] = [], layout: ScreenLayout? = nil, alignedEdges: Bool = false, switchHint: String = "") {
        let valueChanged = self.peerID != peerID || peerSide != side
        if valueChanged || self.layout != layout || self.alignedEdges != alignedEdges || !editable || self.localFrames != localFrames || self.peerFrames != peerFrames { cancelDrag() }
        self.alignedEdges = alignedEdges
        self.localFrames = localFrames; self.peerFrames = peerFrames; self.layout = layout
        self.peerID = peerID; self.localName = localName; self.peerName = peerName
        peerSide = side; self.editable = editable; self.switchHint = switchHint
        let value = peerID == nil ? ui("Waiting for the other Mac") : (side == .right ? ui("1: this Mac on the left, 2: %1$@ on the right", "\(peerName)") : ui("1: %1$@ on the left, 2: this Mac on the right", "\(peerName)"))
        setAccessibilityValue(value)
        if valueChanged { NSAccessibility.post(element: self, notification: .valueChanged) }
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
    override func becomeFirstResponder() -> Bool { needsDisplay = true; return true }
    override func resignFirstResponder() -> Bool { cancelDrag(); return true }
    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        guard editable, peerID != nil else { return nil }
        return [NSAccessibilityCustomAction(name: ui("Swap Screens")) { [weak self] in
            guard let self, self.editable, self.peerID != nil else { return false }
            self.onCommit?(self.peerSide.opposite)
            return true
        }]
    }
    private func cancelDrag() {
        previewOffset = nil; verticalDrag = false
        draggingLocal = nil; moved = false; proposedSide = peerSide
        window?.invalidateCursorRects(for: self); needsDisplay = true
    }
    override func draw(_ dirtyRect: NSRect) {
        let highContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        let background = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 10, yRadius: 10)
        NSColor.windowBackgroundColor.withAlphaComponent(highContrast ? 0.85 : 0.55).setFill(); background.fill()
        let side = draggingLocal == nil ? peerSide : proposedSide
        if let local = draggingLocal, moved, !verticalDrag {
            let target = NSBezierPath(roundedRect: frame(local: local, side: side).insetBy(dx: -4, dy: -4), xRadius: 10, yRadius: 10)
            NSColor.controlAccentColor.withAlphaComponent(0.08).setFill(); target.fill()
            NSColor.controlAccentColor.withAlphaComponent(0.55).setStroke(); target.setLineDash([4, 4], count: 2, phase: 0); target.stroke()
            drawCard(local: !local, rect: frame(local: !local, side: side), lifted: false)
            drawCard(local: local, rect: dragFrame(), lifted: true)
        } else {
            drawCard(local: true, rect: frame(local: true, side: side), lifted: false)
            drawCard(local: false, rect: frame(local: false, side: side), lifted: false)
            if peerID != nil, let arrows = NSImage(systemSymbolName: "arrow.left.arrow.right", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))?
                .withSymbolConfiguration(.init(paletteColors: [editable ? .secondaryLabelColor : .tertiaryLabelColor])) {
                let size = arrows.size
                let markerCenterY = diagram?.markerY ?? 67
                arrows.draw(in: NSRect(x: bounds.midX - size.width / 2, y: markerCenterY - size.height / 2, width: size.width, height: size.height))
            }
        }
        let sides = switchHint.isEmpty ? ui("Left screen  ·  Right screen") : switchHint
        let caption = peerID == nil ? ui("Connect a Mac to arrange screens") : draggingLocal == nil ? sides : ui("Release to apply on both Macs")
        drawText(caption, rect: NSRect(x: 12, y: 141, width: bounds.width - 24, height: 17), size: 11, color: .secondaryLabelColor)
        if window?.firstResponder === self, editable {
            let focusPath = NSBezierPath(roundedRect: bounds.insetBy(dx: 1.5, dy: 1.5), xRadius: 9, yRadius: 9)
            NSColor.keyboardFocusIndicatorColor.setStroke(); focusPath.lineWidth = 2; focusPath.stroke()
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
        let highContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        let dimmed: CGFloat = (!editable && peerID != nil && !lifted) ? 0.72 : 1.0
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
                tint.withAlphaComponent((lifted ? 0.3 : (highContrast ? 0.18 : 0.14)) * dimmed).setFill(); body.fill()
                tint.withAlphaComponent((highContrast ? 0.85 : 0.6) * dimmed).setStroke()
                body.lineWidth = lifted ? 2 : (highContrast ? 1.5 : 1); body.stroke()
                if display.origin == .zero && box.width > 14 && box.height > 10 {
                    NSColor.labelColor.withAlphaComponent(0.6 * dimmed).setFill()
                    NSBezierPath(roundedRect: CGRect(x: box.minX + 4, y: box.minY + 4, width: box.width - 8, height: 2), xRadius: 1, yRadius: 1).fill()
                }
                if active, let band = crossing?.band {
                    let scale = box.height / display.height
                    tint.withAlphaComponent(dimmed).setFill()
                    NSBezierPath(roundedRect: CGRect(x: (slot == .left ? box.maxX : box.minX) - 2,
                        y: box.minY + (band.minY - display.minY) * scale, width: 4, height: band.height * scale),
                        xRadius: 2, yRadius: 2).fill()
                }
                if box.width >= 66 && box.height >= 32 {
                    drawText("\(Int(display.width)) × \(Int(display.height))", rect: CGRect(x: box.minX, y: box.midY - 6, width: box.width, height: 14), size: box.width < 76 ? 9 : 10, color: NSColor.labelColor.withAlphaComponent(dimmed))
                }
            }
            let center = tiles.reduce(CGRect.null) { $0.union($1.box) }.midX
            let label = "\(slot.slot) · \(local ? localName : peerName)"
            let width = min(rect.width, max(2 * min(center - rect.minX, rect.maxX - center),
                ceil((label as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 12, weight: .medium)]).width) + 4))
            let x = min(rect.maxX - width, max(rect.minX, center - width / 2))
            drawText(label, rect: CGRect(x: x, y: rect.maxY - 18, width: width, height: 18), size: 12, weight: .medium, color: NSColor.labelColor.withAlphaComponent(dimmed))
            return
        }
        let screen = NSRect(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height - 22)
        let connected = local || peerID != nil
        let body = NSBezierPath(roundedRect: screen, xRadius: 7, yRadius: 7)
        NSGraphicsContext.saveGraphicsState()
        if lifted { let shadow = NSShadow(); shadow.shadowBlurRadius = 8; shadow.shadowOffset = NSSize(width: 0, height: -3); shadow.shadowColor = NSColor.black.withAlphaComponent(0.22); shadow.set() }
        let accent: NSColor = .controlAccentColor
        let fill: NSColor = connected
            ? (local ? .controlBackgroundColor : accent.withAlphaComponent((highContrast ? 0.16 : 0.10) * dimmed))
            : NSColor.quaternaryLabelColor.withAlphaComponent(0.12)
        fill.setFill(); body.fill()
        NSGraphicsContext.restoreGraphicsState()
        let border = (connected && !local ? accent.withAlphaComponent((lifted ? 0.95 : (highContrast ? 0.85 : 0.60)) * dimmed) : NSColor.separatorColor)
        border.setStroke()
        body.lineWidth = lifted ? 2 : (highContrast ? 1.5 : 1); body.stroke()
        if local {
            NSColor.labelColor.withAlphaComponent(0.55 * dimmed).setFill()
            NSBezierPath(roundedRect: NSRect(x: screen.minX + 8, y: screen.minY + 7, width: screen.width - 16, height: 4), xRadius: 2, yRadius: 2).fill()
        }
        let side = draggingLocal == nil ? peerSide : proposedSide
        let number = (local ? side.opposite : side).slot
        let name = local ? ui("this Mac") : peerName
        let titleColor = (connected ? NSColor.labelColor : NSColor.secondaryLabelColor).withAlphaComponent(dimmed)
        drawText(peerID == nil ? name : "\(number) · \(name)", rect: NSRect(x: screen.minX + 10, y: screen.minY + 30, width: screen.width - 20, height: 20), size: 13, weight: .semibold, color: titleColor)
        drawText(local ? localName : (peerID == nil ? ui("Waiting for connection") : ui("Connected Mac")), rect: NSRect(x: screen.minX + 10, y: screen.minY + 53, width: screen.width - 20, height: 17), size: 11, color: NSColor.secondaryLabelColor.withAlphaComponent(dimmed))
        NSColor.tertiaryLabelColor.withAlphaComponent(dimmed).setFill()
        NSBezierPath(roundedRect: NSRect(x: rect.midX - 2, y: screen.maxY + 1, width: 4, height: 8), xRadius: 1, yRadius: 1).fill()
        NSBezierPath(roundedRect: NSRect(x: rect.midX - 19, y: screen.maxY + 8, width: 38, height: 3), xRadius: 1.5, yRadius: 1.5).fill()
    }
    private func drawText(_ text: String, rect: NSRect, size: CGFloat, weight: NSFont.Weight = .regular, color: NSColor) {
        let style = NSMutableParagraphStyle(); style.alignment = .center; style.lineBreakMode = .byTruncatingTail
        (text as NSString).draw(in: rect, withAttributes: [.font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color, .paragraphStyle: style])
    }
}

// Keep the detailed pair editor below the overview. An unknown monitor count
// stays a single outline until the remote computer reports its geometry.
final class DeviceOverview: NSView {
    private var nodes = [DeviceTopology.Node]()
    private var selected = ""
    private var targets = [(CGRect,String)]()
    var choose: ((String) -> Void)?
    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { .init(width: NSView.noIntrinsicMetric, height: 84) }
    func show(_ topology: DeviceTopology, local: DeviceTopology.Node, selected: String) {
        let live = topology.neighbors.filter { $0.connected }
        isHidden = live.count < 2 && !live.contains { $0.platform == .android }
        guard !isHidden else { return }
        nodes = (topology.ordered(.left) + [local] + topology.ordered(.right) + topology.ordered(.top)).filter { $0.connected }
        self.selected = selected
        setAccessibilityElement(true)
        setAccessibilityLabel(nodes.map(\.name).joined(separator: " · "))
        needsDisplay = true
    }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if let id = targets.first(where: { $0.0.contains(point) })?.1, !id.isEmpty, id != selected { choose?(id) }
    }
    override func draw(_ dirtyRect: NSRect) {
        targets.removeAll()
        guard !nodes.isEmpty else { return }
        let w = bounds.width / CGFloat(nodes.count)
        for (index, node) in nodes.enumerated() {
            let slot = CGRect(x: CGFloat(index)*w,y: 0,width:w,height:84)
            if node.connected { targets.append((slot,node.id)) }
            let frames = node.platform == .android ? [CGRect(x:0,y:0,width:9,height:18)] : node.displays.isEmpty ? [CGRect(x:0,y:0,width:16,height:10)] : node.displays
            let all = frames.reduce(CGRect.null) { $0.union($1) }
            let scale = min(48/all.height,max(1,w-18)/all.width)
            let color: NSColor = !node.connected ? .tertiaryLabelColor : node.id == selected ? .controlAccentColor : .secondaryLabelColor
            for r in frames {
                let rect = CGRect(x:slot.midX+(r.minX-all.midX)*scale,y:30+(r.minY-all.midY)*scale,width:r.width*scale,height:r.height*scale)
                let path = NSBezierPath(roundedRect:rect,xRadius:3,yRadius:3)
                color.withAlphaComponent(0.12).setFill(); path.fill()
                color.setStroke(); path.stroke()
            }
            let style = NSMutableParagraphStyle(); style.alignment = .center; style.lineBreakMode = .byTruncatingTail
            (node.name as NSString).draw(in: CGRect(x:slot.minX+3,y:60,width:max(1,w-6),height:20),
                withAttributes:[.font:NSFont.systemFont(ofSize:11,weight:.medium),.foregroundColor:color,.paragraphStyle:style])
        }
    }
}
