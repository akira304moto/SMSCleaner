import Cocoa

// MARK: - 空格快速预览面板控制器

final class PreviewController {
    private unowned let window: NSWindow
    private unowned let table: NSTableView

    private let previewText = NSTextView()
    private let previewSize = NSSize(width: 480, height: 280)
    private let previewMargin: CGFloat = 28

    private(set) var isShown = false
    private(set) var isClosing = false
    private var generation = 0
    private var clickMonitor: Any?
    private var escMonitor: Any?
    private var resignObserver: NSObjectProtocol?
    private var previewCard: NSView?

    private lazy var panel: NSPanel = {
        let m = previewMargin
        let full = NSSize(width: previewSize.width + m * 2, height: previewSize.height + m * 2)
        let p = PreviewPanel(
            contentRect: NSRect(origin: .zero, size: full),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.level = .floating
        p.hidesOnDeactivate = true

        let root = NSView(frame: NSRect(origin: .zero, size: full))
        let card = NSView(frame: NSRect(x: m, y: m, width: previewSize.width, height: previewSize.height))
        card.wantsLayer = true
        card.layer?.shadowColor = NSColor.black.cgColor
        card.layer?.shadowOpacity = 0.35
        card.layer?.shadowRadius = 14
        card.layer?.shadowOffset = CGSize(width: 0, height: -4)

        let effect = NSVisualEffectView(frame: card.bounds)
        effect.material = .popover
        effect.state = .active
        effect.wantsLayer = true
        effect.layer?.cornerRadius = 12
        effect.layer?.masksToBounds = true
        effect.autoresizingMask = [.width, .height]

        let scroll = NSScrollView(frame: effect.bounds)
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        scroll.autoresizingMask = [.width, .height]

        previewText.frame = NSRect(origin: .zero, size: previewSize)
        previewText.minSize = NSSize(width: 0, height: previewSize.height)
        previewText.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        previewText.isEditable = false
        previewText.isSelectable = true
        previewText.drawsBackground = false
        previewText.textContainerInset = NSSize(width: 10, height: 10)
        previewText.isVerticallyResizable = true
        previewText.isHorizontallyResizable = false
        previewText.autoresizingMask = [.width]
        previewText.textContainer?.widthTracksTextView = true
        scroll.documentView = previewText

        effect.addSubview(scroll)
        card.addSubview(effect)
        root.addSubview(card)
        p.contentView = root
        previewCard = card

        resignObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.hideNow()
        }
        return p
    }()

    init(window: NSWindow, table: NSTableView) {
        self.window = window
        self.table = table
    }

    deinit {
        removeMonitors()
        if let obs = resignObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    func toggle(results: [Msg]) {
        if isShown && !isClosing {
            close()
        } else {
            show(results: results)
        }
    }

    private func selectedRowScreenRect(_ row: Int) -> NSRect {
        let r = table.convert(table.rect(ofRow: row), to: nil)
        return window.convertToScreen(r)
    }

    private func previewFrame(for rowRect: NSRect) -> NSRect {
        let m = previewMargin
        let vis = (window.screen ?? NSScreen.main)?.visibleFrame ?? rowRect
        var x = rowRect.midX - previewSize.width / 2
        x = min(max(x, vis.minX + 8), vis.maxX - previewSize.width - 8)
        var y = rowRect.minY - 6 - previewSize.height
        if y < vis.minY + 8 { y = min(rowRect.maxY + 6, vis.maxY - previewSize.height - 8) }
        return NSRect(x: x - m, y: y - m, width: previewSize.width + m * 2, height: previewSize.height + m * 2)
    }

    private func animate(opening: Bool, from rowRect: NSRect, completion: (() -> Void)? = nil) {
        guard let card = previewCard, let layer = card.layer else {
            completion?()
            return
        }
        let cardCenter = NSPoint(
            x: panel.frame.minX + previewMargin + previewSize.width / 2,
            y: panel.frame.minY + previewMargin + previewSize.height / 2
        )
        let k: CGFloat = 0.12
        let b = layer.bounds
        let ap = layer.anchorPoint
        let tx = (1 - k) * (b.midX - ap.x * b.width) + (rowRect.midX - cardCenter.x)
        let ty = (1 - k) * (b.midY - ap.y * b.height) + (rowRect.midY - cardCenter.y)
        var small = CATransform3DMakeTranslation(tx, ty, 0)
        small = CATransform3DScale(small, k, k, 1)
        let from = opening ? small : CATransform3DIdentity
        let to = opening ? CATransform3DIdentity : small
        let curve = CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.2, 1.0)
        let duration: TimeInterval = 0.35

        let anim = CABasicAnimation(keyPath: "transform")
        anim.fromValue = NSValue(caTransform3D: from)
        anim.toValue = NSValue(caTransform3D: to)
        anim.duration = duration
        anim.timingFunction = curve
        layer.transform = to
        layer.add(anim, forKey: "previewScale")

        panel.alphaValue = opening ? 0 : 1
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = duration
            ctx.timingFunction = curve
            panel.animator().alphaValue = opening ? 1 : 0
        }, completionHandler: {
            completion?()
        })
    }

    func close() {
        guard isShown, !isClosing else { return }
        let row = table.selectedRow
        guard row >= 0 else { hideNow(); return }
        generation &+= 1
        let gen = generation
        isClosing = true
        animate(opening: false, from: selectedRowScreenRect(row)) { [weak self] in
            guard let self, self.generation == gen, self.isClosing else { return }
            self.hideNow()
        }
    }

    func hideNow() {
        guard isShown else { return }
        generation &+= 1
        isShown = false
        isClosing = false
        previewCard?.layer?.removeAllAnimations()
        previewCard?.layer?.transform = CATransform3DIdentity
        window.removeChildWindow(panel)
        panel.orderOut(nil)
        panel.alphaValue = 1
        removeMonitors()
    }

    func show(results: [Msg]) {
        let row = table.selectedRow
        guard row >= 0, row < results.count else { hideNow(); return }
        let m = results[row]
        let head = "\(m.dateString)    \(m.chat)    \(m.displayWho)\n\n"
        let s = NSMutableAttributedString(
            string: head,
            attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.secondaryLabelColor]
        )
        s.append(NSAttributedString(
            string: m.text,
            attributes: [.font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.labelColor]
        ))
        previewText.textStorage?.setAttributedString(s)
        previewText.scrollToBeginningOfDocument(nil)
        table.scrollRowToVisible(row)
        let rowRect = selectedRowScreenRect(row)
        panel.setFrame(previewFrame(for: rowRect), display: false)

        if isShown {
            if isClosing {
                generation &+= 1
                isClosing = false
                previewCard?.layer?.removeAllAnimations()
                previewCard?.layer?.transform = CATransform3DIdentity
                panel.alphaValue = 1
                animate(opening: true, from: rowRect)
            }
            return
        }

        generation &+= 1
        isShown = true
        isClosing = false
        window.addChildWindow(panel, ordered: .above)
        panel.orderFront(nil)
        animate(opening: true, from: rowRect)
        installMonitors()
    }

    private func installMonitors() {
        removeMonitors()
        clickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] e in
            if let self, e.window !== self.panel {
                self.hideNow()
            }
            return e
        }
        escMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown]) { [weak self] e in
            if let self, self.isShown, e.keyCode == 53 {
                self.close()
                return nil
            }
            return e
        }
    }

    private func removeMonitors() {
        if let m = clickMonitor { NSEvent.removeMonitor(m); clickMonitor = nil }
        if let m = escMonitor { NSEvent.removeMonitor(m); escMonitor = nil }
    }
}
