import AppKit

final class PreferencesWindow: NSWindow {
    enum Pane: Int, CaseIterable { case general, shortcuts, privacy, connection }

    private let tabs = NSTabView()
    var pane: Pane { Pane(rawValue: selector.selectedSegment) ?? .general }
    private let selector: NSSegmentedControl

    init(pages: [(String, NSView)]) {
        selector = NSSegmentedControl(labels: pages.map { $0.0 }, trackingMode: .selectOne, target: nil, action: nil)
        super.init(contentRect: NSRect(x: 0, y: 0, width: 520, height: 364),
                   styleMask: [.titled, .closable], backing: .buffered, defer: false)
        title = ui("NearClip Preferences")
        isReleasedWhenClosed = false
        let root = WindowBackground()
        contentView = root
        selector.segmentStyle = .rounded
        selector.setAccessibilityLabel(ui("Preferences"))
        selector.target = self
        selector.action = #selector(selectSegment)
        selector.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(selector)
        tabs.tabViewType = .noTabsNoBorder
        tabs.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(tabs)
        NSLayoutConstraint.activate([
            tabs.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            tabs.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            selector.centerXAnchor.constraint(equalTo: root.centerXAnchor),
            selector.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),
            tabs.topAnchor.constraint(equalTo: selector.bottomAnchor, constant: 8),
            tabs.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -14)
        ])
        for (title, content) in pages {
            let pane = NSTabViewItem()
            pane.label = title
            let scroll = NSScrollView()
            scroll.hasVerticalScroller = true
            scroll.autohidesScrollers = true
            scroll.drawsBackground = false
            let document = DeviceList(views: [content])
            document.orientation = .vertical
            document.edgeInsets = NSEdgeInsets(top: 16, left: 16, bottom: 16, right: 16)
            document.translatesAutoresizingMaskIntoConstraints = false
            scroll.documentView = document
            NSLayoutConstraint.activate([
                document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
                document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
                document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
                content.widthAnchor.constraint(equalTo: document.widthAnchor, constant: -32)
            ])
            pane.view = scroll
            tabs.addTabViewItem(pane)
        }
        select(.general)
        center()
    }

    func select(_ pane: Pane) {
        selector.selectedSegment = pane.rawValue
        tabs.selectTabViewItem(at: pane.rawValue)
    }

    @objc private func selectSegment() { select(pane) }
}
