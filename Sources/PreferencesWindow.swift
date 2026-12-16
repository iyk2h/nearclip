import AppKit

final class PreferencesWindow: NSWindow, NSToolbarDelegate {
    enum Pane: Int, CaseIterable {
        case general, shortcuts, privacy, connection
        var identifier: NSToolbarItem.Identifier { NSToolbarItem.Identifier("nearclip.settings.\(rawValue)") }
        var symbol: String {
            switch self {
            case .general: return "gearshape"
            case .shortcuts: return "keyboard"
            case .privacy: return "hand.raised"
            case .connection: return "network"
            }
        }
    }

    private let container = NSView()
    private let pageViews: [NSView]
    private let pageTitles: [String]
    private(set) var pane: Pane = .general

    init(pages: [(String, NSView)]) {
        self.pageTitles = pages.map(\.0)
        self.pageViews = pages.map { _, content in
            let scroll = NSScrollView()
            scroll.hasVerticalScroller = true
            scroll.autohidesScrollers = true
            scroll.drawsBackground = false
            let document = DeviceList(views: [content])
            document.orientation = .vertical
            document.edgeInsets = NSEdgeInsets(top: 16, left: 20, bottom: 18, right: 20)
            document.translatesAutoresizingMaskIntoConstraints = false
            scroll.documentView = document
            NSLayoutConstraint.activate([
                document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
                document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
                document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
                content.widthAnchor.constraint(equalTo: document.widthAnchor, constant: -40)
            ])
            return scroll
        }
        super.init(contentRect: NSRect(x: 0, y: 0, width: 560, height: 340),
                   styleMask: [.titled, .closable], backing: .buffered, defer: false)
        title = ui("NearClip Settings")
        isReleasedWhenClosed = false
        toolbarStyle = .preference
        let toolbar = NSToolbar(identifier: "NearClipSettingsToolbar")
        toolbar.delegate = self
        toolbar.allowsUserCustomization = false
        toolbar.autosavesConfiguration = false
        toolbar.displayMode = .iconAndLabel
        self.toolbar = toolbar

        let root = WindowBackground()
        contentView = root
        container.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(container)
        NSLayoutConstraint.activate([
            container.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            container.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            container.topAnchor.constraint(equalTo: root.topAnchor),
            container.bottomAnchor.constraint(equalTo: root.bottomAnchor)
        ])
        for view in pageViews {
            view.translatesAutoresizingMaskIntoConstraints = false
            view.isHidden = true
            container.addSubview(view)
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: container.leadingAnchor),
                view.trailingAnchor.constraint(equalTo: container.trailingAnchor),
                view.topAnchor.constraint(equalTo: container.topAnchor),
                view.bottomAnchor.constraint(equalTo: container.bottomAnchor)
            ])
        }
        select(.general, animate: false)
        center()
    }

    func select(_ pane: Pane, animate: Bool = true) {
        self.pane = pane
        for (index, view) in pageViews.enumerated() {
            view.isHidden = index != pane.rawValue
        }
        toolbar?.selectedItemIdentifier = pane.identifier
        resizeToFit(pane: pane, animate: animate)
    }

    func resizeToFit(pane: Pane? = nil, animate: Bool = true) {
        let active = pane ?? self.pane
        guard active.rawValue < pageViews.count,
              let scroll = pageViews[active.rawValue] as? NSScrollView,
              let document = scroll.documentView else { return }
        document.layoutSubtreeIfNeeded()
        let contentHeight = min(540, max(240, ceil(document.fittingSize.height)))
        let targetFrame = frameRect(forContentRect: NSRect(x: 0, y: 0, width: 560, height: contentHeight))
        var next = frame
        if abs(next.height - targetFrame.height) > 1 || abs(next.width - targetFrame.width) > 1 {
            next.origin.y += next.height - targetFrame.height
            next.size = targetFrame.size
            let shouldAnimate = animate && isVisible && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            setFrame(next, display: true, animate: shouldAnimate)
        }
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        Pane.allCases.map(\.identifier)
    }
    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        Pane.allCases.map(\.identifier)
    }
    func toolbarSelectableItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        Pane.allCases.map(\.identifier)
    }
    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard let pane = Pane.allCases.first(where: { $0.identifier == itemIdentifier }) else { return nil }
        let item = NSToolbarItem(itemIdentifier: itemIdentifier)
        item.label = pane.rawValue < pageTitles.count ? pageTitles[pane.rawValue] : ""
        item.image = NSImage(systemSymbolName: pane.symbol, accessibilityDescription: item.label)
        item.target = self
        item.action = #selector(selectToolbarItem(_:))
        item.tag = pane.rawValue
        return item
    }

    @objc private func selectToolbarItem(_ sender: NSToolbarItem) {
        guard let pane = Pane(rawValue: sender.tag) else { return }
        select(pane)
    }
}
