import Cocoa

// MARK: - 自定义 AppKit 视图

final class ResultTable: NSTableView {
    var onDelete: (() -> Void)?
    var onSpace: (() -> Void)?
    var onEscape: (() -> Bool)?

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 51 || event.keyCode == 117 {
            onDelete?()
        } else if event.keyCode == 49 && event.modifierFlags.intersection([.command, .option, .control]).isEmpty {
            onSpace?()
        } else if event.keyCode == 53, onEscape?() == true {
            return
        } else {
            super.keyDown(with: event)
        }
    }
}

final class PreviewPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class SortHeaderView: NSTableHeaderView {
    var onClick: ((Int) -> Void)?

    override func mouseDown(with event: NSEvent) {
        if event.clickCount >= 2 {
            let p = convert(event.locationInWindow, from: nil)
            let col = column(at: p)
            if col >= 0 {
                let r = headerRect(ofColumn: col)
                if p.x > r.minX + 5 && p.x < r.maxX - 5 {
                    onClick?(col)
                    return
                }
            }
        }
        super.mouseDown(with: event)
    }
}

final class EqualWidthBar: NSView {
    var gap: CGFloat = 4
    var itemWidth: CGFloat?
    private var items: [NSView] = []

    func setItems(_ views: [NSView]) {
        items.forEach { $0.removeFromSuperview() }
        items = views
        views.forEach { v in
            v.translatesAutoresizingMaskIntoConstraints = true
            v.autoresizingMask = []
            addSubview(v)
        }
        relayout()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        relayout()
    }

    override func resizeSubviews(withOldSize oldSize: NSSize) {
        relayout()
    }

    private func relayout() {
        guard !items.isEmpty else { return }
        let n = CGFloat(items.count)
        let w = itemWidth ?? max(0, (bounds.width - gap * (n - 1)) / n)
        let total = w * n + gap * (n - 1)
        let startX = itemWidth != nil ? max(0, ((bounds.width - total) / 2).rounded()) : 0
        for (i, v) in items.enumerated() {
            v.frame = NSRect(
                x: startX + (CGFloat(i) * (w + gap)).rounded(),
                y: 0,
                width: w.rounded(),
                height: bounds.height
            )
        }
    }
}
