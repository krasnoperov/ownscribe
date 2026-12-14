import AppKit

@MainActor
extension Timer {
    /// A repeating timer that also runs while a menu is open (event-tracking mode), unlike scheduledTimer.
    @discardableResult
    static func every(_ interval: TimeInterval, _ block: @escaping @MainActor @Sendable (Timer) -> Void) -> Timer {
        // On the main run loop, so on the main actor.
        let t = Timer(timeInterval: interval, repeats: true) { t in MainActor.assumeIsolated { block(t) } }
        RunLoop.main.add(t, forMode: .common)
        return t
    }
}

/// Rows for the menu bar menu that hold real controls, laid out on the menu's own text inset,
/// in the style of the system's Wi-Fi and Sound menus.
@MainActor
enum MenuRows {
    static let width: CGFloat = 280
    /// Where an item's title starts when the menu has a checkmark column, and where its shortcuts end.
    static let leading: CGFloat = 30
    static let trailing: CGFloat = 15

    static func item(_ view: NSView, height: CGFloat) -> NSMenuItem {
        view.frame = NSRect(x: 0, y: 0, width: width, height: height)
        view.autoresizingMask = [.width]   // stretch with the menu, so controls end where shortcuts do
        let it = NSMenuItem()
        it.view = view
        return it
    }

    /// The app icon, its name and a status line with a coloured dot, like other menu bar apps do.
    /// `twoLines` reserves room for a wrapped status from the start, for one that keeps changing.
    static func header(status: String, dot: NSColor, twoLines: Bool = false) -> NSMenuItem {
        let view = HeaderView(twoLines: twoLines)
        view.update(status: status, dot: dot)
        return item(view, height: view.height)
    }

    /// The header's contents. While the menu is open its status changes in place: replacing an item's
    /// view makes the open menu lay itself out again, and the highlight jumps on every change.
    final class HeaderView: NSView {
        private let line = NSTextField(labelWithString: "")
        private let light = NSView()
        private let twoLines: Bool
        private(set) var height: CGFloat = 0

        init(twoLines: Bool) {
            self.twoLines = twoLines
            super.init(frame: .zero)
            let icon = NSImageView(image: NSApp.applicationIconImage)
            icon.imageScaling = .scaleProportionallyUpOrDown
            icon.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([icon.widthAnchor.constraint(equalToConstant: 38), icon.heightAnchor.constraint(equalToConstant: 38)])

            let title = NSTextField(labelWithString: "Ownscribe")
            title.font = .systemFont(ofSize: 14, weight: .semibold)

            light.wantsLayer = true
            light.layer?.cornerRadius = 4
            light.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([light.widthAnchor.constraint(equalToConstant: 8), light.heightAnchor.constraint(equalToConstant: 8)])
            line.font = .systemFont(ofSize: 12)
            line.textColor = .secondaryLabelColor
            // A long status (an error, say) takes a second line rather than being cut off.
            line.maximumNumberOfLines = 2
            line.cell?.wraps = true
            line.cell?.truncatesLastVisibleLine = true
            line.preferredMaxLayoutWidth = width - (leading - 4) - trailing - 38 - 9 - 8 - 5
            line.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let statusRow = NSStackView(views: [light, line])
            statusRow.spacing = 5
            statusRow.alignment = .centerY

            let text = NSStackView(views: [title, statusRow])
            text.orientation = .vertical
            text.alignment = .leading
            text.spacing = 1
            let row = NSStackView(views: [icon, text])
            row.spacing = 9
            row.alignment = .centerY
            // The artwork, not the image's transparent margin, lines up with the titles and controls below.
            row.translatesAutoresizingMaskIntoConstraints = false
            addSubview(row)
            NSLayoutConstraint.activate([
                row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: leading - 4),
                row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -trailing),
                row.topAnchor.constraint(equalTo: topAnchor, constant: 6),
                row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
            ])
        }
        required init?(coder: NSCoder) { fatalError() }

        /// Sets the status. In an open menu the height stays as it is, and a status too long for it
        /// is cut off (the tooltip has all of it): a row that changes height there leaves the highlight behind.
        func update(status: String, dot: NSColor) {
            light.layer?.backgroundColor = dot.cgColor
            guard line.stringValue != status || height == 0 else { return }
            line.toolTip = status
            if height == 0 {
                line.stringValue = twoLines ? "X\nX" : status
                height = 52 + max(0, line.fittingSize.height - 16)
            }
            line.stringValue = status
        }
    }

    /// A label on the left and a switch on the right.
    static func toggle(_ title: String, on: Bool, target: AnyObject, action: Selector) -> NSMenuItem {
        let label = NSTextField(labelWithString: title)
        label.font = .menuFont(ofSize: 0)
        let sw = NSSwitch()
        sw.controlSize = .mini
        sw.state = on ? .on : .off
        sw.target = target
        sw.action = action
        let row = NSStackView(views: [label, NSView(), sw])
        row.orientation = .horizontal
        return item(pinned(row, top: 3, bottom: 3), height: 26)
    }

    /// A segmented control across the menu's width.
    static func segments(_ labels: [String], selected: Int, target: AnyObject, action: Selector) -> NSMenuItem {
        let seg = NSSegmentedControl(labels: labels, trackingMode: .selectOne, target: target, action: action)
        seg.controlSize = .small
        seg.segmentDistribution = .fillEqually
        seg.selectedSegment = selected
        return item(pinned(seg, top: 2, bottom: 6), height: 30)
    }

    private static func pinned(_ content: NSView, top: CGFloat, bottom: CGFloat, leading: CGFloat? = nil) -> NSView {
        let leading = leading ?? Self.leading
        let box = NSView()
        content.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: leading),
            content.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -trailing),
            content.topAnchor.constraint(equalTo: box.topAnchor, constant: top),
            content.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -bottom),
        ])
        return box
    }

    /// A symbol that says what kind of microphone it is.
    static func micSymbol(_ name: String) -> NSImage? {
        let n = name.lowercased()
        let symbol = n.contains("airpods") ? "airpods"
            : n.contains("iphone") ? "iphone"
            : n.contains("display") || n.contains("pantalla") ? "display"   // names come localized
            : n.contains("headphone") || n.contains("headset") || n.contains("bluetooth") ? "headphones"
            : "mic"
        return NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
    }
}
