import Cocoa

// MARK: - 主窗口控制器

final class AppDelegate: NSObject, NSApplicationDelegate, NSTableViewDataSource, NSTableViewDelegate,
                         NSSearchFieldDelegate, NSMenuItemValidation {
    private let database = ChatDatabase.shared
    private let dbWriteQueue = DispatchQueue(label: "local.smscleaner.dbwrite", qos: .userInitiated)

    let scopePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    let fuzzyBox = NSButton(checkboxWithTitle: L10n.t("繁简通配", "Simp/Trad"), target: nil, action: nil)
    var lastScope = 0
    var lastFuzzy = true
    let saveProgressBtn = NSButton(title: L10n.t("保存进度", "Save Progress"), target: nil, action: nil)
    let loadProgressBtn = NSButton(title: L10n.t("载入进度", "Load Progress"), target: nil, action: nil)
    let backupBtn = NSButton(title: L10n.t("备份 chat.db 到下载", "Backup chat.db"), target: nil, action: nil)
    var window: NSWindow!
    let searchField = NSSearchField()
    let table = ResultTable()
    var debounce: DispatchWorkItem?
    let restartBtn = NSButton(title: L10n.t("重启“信息”和 imagent", "Restart Messages"), target: nil, action: nil)

    // 全量内存缓存（仅在 chat.db / -wal 变更时重读 SQLite）
    private var loadedMessages: [Msg] = []
    private var loadedStamp = DBStamp()
    private var needsReloadFromDB = true

    var results: [Msg] = []
    var allResults: [Msg] = []
    var categoryButtons: [NSButton] = []
    var filterActive: Bool { categoryButtons.contains { $0.state == .on } }

    var kept: Set<String> = Set(prefs.stringArray(forKey: "excludedKeys") ?? [])
    let tabControl = NSSegmentedControl(
        labels: [L10n.t("待处理", "Pending"), L10n.t("已保留", "Kept"), L10n.t("最近删除", "Deleted")],
        trackingMode: .selectOne,
        target: nil,
        action: nil
    )
    let tabCountLabels: [NSTextField] = (0..<3).map { _ in
        let l = NSTextField(labelWithString: "")
        l.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        l.textColor = .secondaryLabelColor
        l.alignment = .center
        return l
    }
    let keepBtn = NSButton(title: L10n.t("保留选中（⌘E）", "Keep (⌘E)"), target: nil, action: nil)
    var delSelBtn: NSButton?
    var previewController: PreviewController?

    func saveKept() { prefs.set(Array(kept), forKey: "excludedKeys") }
    var currentKeyword = ""
    var keepMenuItem: NSMenuItem?
    var toastView: NSView?
    private var isMutatingDB = false
    private let mainContainer = NSView()
    private var permissionGuide: PermissionGuideView?
    private var permissionTimer: Timer?
    private var isShowingPermissionGuide = false

    private let tokenLock = NSLock()
    private var _searchToken = 0
    private func nextSearchToken() -> Int {
        tokenLock.lock()
        defer { tokenLock.unlock() }
        _searchToken &+= 1
        return _searchToken
    }
    private func isTokenCurrent(_ token: Int) -> Bool {
        tokenLock.lock()
        defer { tokenLock.unlock() }
        return token == _searchToken
    }

    func showToast(_ text: String, duration: TimeInterval = 3) {
        guard let content = window.contentView else { return }
        toastView?.removeFromSuperview()

        let label = NSTextField(wrappingLabelWithString: text)
        label.textColor = .white
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.alignment = .center
        label.isSelectable = false
        label.preferredMaxLayoutWidth = 520
        let size = label.fittingSize
        let w = min(size.width, 520) + 36, h = size.height + 22

        let box = NSView(frame: NSRect(x: (content.bounds.width - w) / 2, y: 120, width: w, height: h))
        box.wantsLayer = true
        box.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.80).cgColor
        box.layer?.cornerRadius = 10
        box.autoresizingMask = [.minXMargin, .maxXMargin, .maxYMargin]
        label.frame = NSRect(x: 18, y: 11, width: w - 36, height: size.height)
        box.addSubview(label)
        box.alphaValue = 0
        content.addSubview(box)
        toastView = box

        NSAnimationContext.runAnimationGroup { $0.duration = 0.2; box.animator().alphaValue = 1 }
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self, weak box] in
            guard let box = box else { return }
            NSAnimationContext.runAnimationGroup({ $0.duration = 0.4; box.animator().alphaValue = 0 }, completionHandler: {
                box.removeFromSuperview()
                if self?.toastView === box { self?.toastView = nil }
            })
        }
    }

    func focusSearchField() {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(searchField)
        if let ed = searchField.currentEditor() {
            ed.selectedRange = NSRange(location: (ed.string as NSString).length, length: 0)
        }
    }

    func applicationDidFinishLaunching(_ n: Notification) {
        setupMenu()
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 980, height: 600),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = L10n.t("信息搜索删除工具", "SMSCleaner")
        window.center()
        let rootContent = window.contentView!
        mainContainer.frame = rootContent.bounds
        mainContainer.autoresizingMask = [.width, .height]
        rootContent.addSubview(mainContainer)
        let content = mainContainer

        searchField.placeholderString = L10n.t("输入关键词即时搜索（留空显示全部）", "Search messages instantly (leave blank to show all)")
        searchField.frame = NSRect(x: 242, y: 558, width: 596, height: 28)
        searchField.autoresizingMask = [.width, .minYMargin]
        searchField.target = self
        searchField.action = #selector(doSearch)
        searchField.delegate = self
        content.addSubview(searchField)

        scopePopup.addItems(withTitles: [
            L10n.t("全部字段", "All Fields"),
            L10n.t("仅内容", "Content Only"),
            L10n.t("仅会话", "Chat Only"),
            L10n.t("仅发送者", "Sender Only"),
        ])
        scopePopup.target = self
        scopePopup.action = #selector(doSearch)
        scopePopup.frame = NSRect(x: 16, y: 558, width: 218, height: 28)
        scopePopup.autoresizingMask = [.maxXMargin, .minYMargin]
        content.addSubview(scopePopup)

        fuzzyBox.state = .on
        fuzzyBox.target = self
        fuzzyBox.action = #selector(doSearch)
        fuzzyBox.frame = NSRect(x: 850, y: 560, width: 114, height: 24)
        fuzzyBox.autoresizingMask = [.minXMargin, .minYMargin]
        content.addSubview(fuzzyBox)

        tabControl.target = self
        tabControl.action = #selector(filterChanged)
        tabControl.segmentStyle = .capsule
        tabControl.setWidth(66, forSegment: 0)
        tabControl.setWidth(66, forSegment: 1)
        tabControl.setWidth(86, forSegment: 2)
        tabControl.selectedSegment = 0
        tabControl.frame = NSRect(x: 16, y: 524, width: 218, height: 28)
        tabControl.autoresizingMask = [.maxXMargin, .minYMargin]
        content.addSubview(tabControl)

        var segX: CGFloat = 16
        for (i, w) in [CGFloat(66), 66, 86].enumerated() {
            let l = tabCountLabels[i]
            l.frame = NSRect(x: segX, y: 506, width: w, height: 16)
            l.autoresizingMask = [.maxXMargin, .minYMargin]
            content.addSubview(l)
            segX += w
        }

        for def in senderCategories {
            let b = NSButton(title: def.0, target: self, action: #selector(filterChanged))
            b.setButtonType(.pushOnPushOff)
            b.bezelStyle = .rounded
            b.controlSize = .small
            b.toolTip = L10n.t("按发送者号段过滤：\(def.0)", "Filter by sender category: \(def.0)")
            categoryButtons.append(b)
        }
        let filterBar = EqualWidthBar(frame: NSRect(x: 242, y: 526, width: 596, height: 24))
        filterBar.gap = 4
        filterBar.itemWidth = 74
        filterBar.setItems(categoryButtons)
        filterBar.autoresizingMask = [.width, .minYMargin]
        content.addSubview(filterBar)

        let cols: [(String, String, CGFloat)] = [
            ("date", L10n.t("时间", "Date"), 130),
            ("chat", L10n.t("会话", "Chat"), 180),
            ("who", L10n.t("发送者", "Sender"), 140),
            ("text", L10n.t("内容", "Message"), 480),
        ]
        for (id, title, w) in cols {
            let c = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            c.title = title
            c.width = w
            c.isEditable = false
            table.addTableColumn(c)
        }
        table.allowsMultipleSelection = true
        table.usesAlternatingRowBackgroundColors = true
        table.dataSource = self
        table.delegate = self

        let pc = PreviewController(window: window, table: table)
        previewController = pc

        table.onDelete = { [weak self] in self?.deleteSelected() }
        table.onSpace = { [weak self] in
            guard let self else { return }
            self.previewController?.toggle(results: self.results)
        }
        table.onEscape = { [weak self] in
            guard let self else { return false }
            if let pc = self.previewController, pc.isShown {
                pc.close()
                return true
            }
            guard !self.searchField.stringValue.isEmpty else { return false }
            self.searchField.stringValue = ""
            self.doSearch()
            return true
        }

        let header = SortHeaderView(frame: table.headerView?.frame ?? NSRect(x: 0, y: 0, width: 0, height: 28))
        header.onClick = { [weak self] i in
            guard let self, i < self.table.tableColumns.count else { return }
            self.tableView(self.table, didClick: self.table.tableColumns[i])
        }
        table.headerView = header

        let scroll = NSScrollView(frame: NSRect(x: 16, y: 48, width: 948, height: 452))
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autoresizingMask = [.width, .height]
        content.addSubview(scroll)

        // 底栏布局（基准 980 宽）：左侧 436..626 结束，右侧 654 开始，至少保留 28px 安全间距不重叠
        saveProgressBtn.target = self
        saveProgressBtn.action = #selector(saveProgress)
        saveProgressBtn.bezelStyle = .rounded
        saveProgressBtn.frame = NSRect(x: 16, y: 8, width: 108, height: 30)
        saveProgressBtn.autoresizingMask = [.maxXMargin, .maxYMargin]
        content.addSubview(saveProgressBtn)

        loadProgressBtn.target = self
        loadProgressBtn.action = #selector(loadProgress)
        loadProgressBtn.bezelStyle = .rounded
        loadProgressBtn.frame = NSRect(x: 132, y: 8, width: 108, height: 30)
        loadProgressBtn.autoresizingMask = [.maxXMargin, .maxYMargin]
        content.addSubview(loadProgressBtn)

        backupBtn.target = self
        backupBtn.action = #selector(backupNow)
        backupBtn.bezelStyle = .rounded
        backupBtn.frame = NSRect(x: 248, y: 8, width: 176, height: 30)
        backupBtn.autoresizingMask = [.maxXMargin, .maxYMargin]
        content.addSubview(backupBtn)

        restartBtn.target = self
        restartBtn.action = #selector(restartMessages)
        restartBtn.bezelStyle = .rounded
        restartBtn.frame = NSRect(x: 432, y: 8, width: 194, height: 30)
        restartBtn.autoresizingMask = [.maxXMargin, .maxYMargin]
        content.addSubview(restartBtn)

        keepBtn.target = self
        keepBtn.action = #selector(toggleKeep)
        keepBtn.bezelStyle = .rounded
        keepBtn.frame = NSRect(x: 654, y: 8, width: 150, height: 30)
        keepBtn.autoresizingMask = [.minXMargin, .maxYMargin]
        content.addSubview(keepBtn)

        let delSel = NSButton(title: L10n.t("删除选中（⌫）", "Delete (⌫)"), target: self, action: #selector(deleteSelected))
        delSel.bezelStyle = .rounded
        delSel.bezelColor = .systemRed
        delSel.frame = NSRect(x: 814, y: 8, width: 150, height: 30)
        delSel.autoresizingMask = [.minXMargin, .maxYMargin]
        content.addSubview(delSel)
        delSelBtn = delSel

        window.contentMinSize = NSSize(width: 980, height: 520)
        let autosaveName = "SMSCleanerMainWindow"
        if UserDefaults.standard.object(forKey: "NSWindow Frame " + autosaveName) == nil {
            window.setContentSize(NSSize(width: 1240, height: 780))
            window.center()
        }
        window.setFrameAutosaveName(autosaveName)

        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if database.hasFullDiskAccess() {
            showMainInterface(loadData: true)
        } else {
            showPermissionGuide()
        }
    }

    func showPermissionGuide() {
        guard let rootContent = window.contentView else { return }
        isShowingPermissionGuide = true
        previewController?.close()
        mainContainer.isHidden = true

        let guide: PermissionGuideView
        if let existing = permissionGuide {
            guide = existing
        } else {
            guide = PermissionGuideView(frame: rootContent.bounds)
            guide.autoresizingMask = [.width, .height]
            guide.onOpenSettings = { SystemActions.openFullDiskAccessSettings() }
            guide.onRevealApp = { SystemActions.revealCurrentAppInFinder() }
            guide.onRelaunch = { SystemActions.relaunchCurrentApp() }
            rootContent.addSubview(guide)
            permissionGuide = guide
        }
        guide.frame = rootContent.bounds
        guide.isHidden = false
        startPermissionMonitor()
    }

    private func showMainInterface(loadData: Bool) {
        isShowingPermissionGuide = false
        stopPermissionMonitor()
        permissionGuide?.isHidden = true
        mainContainer.isHidden = false
        if loadData {
            runSearch(keyword: currentKeyword, userInitiated: false, forceReload: true)
        }
    }

    private func startPermissionMonitor() {
        stopPermissionMonitor()
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            guard let self, self.isShowingPermissionGuide else { return }
            if self.database.hasFullDiskAccess() {
                self.showMainInterface(loadData: true)
                self.showToast(L10n.t("已获得完全磁盘访问权限", "Full Disk Access granted"), duration: 2.5)
            }
        }
    }

    private func stopPermissionMonitor() {
        permissionTimer?.invalidate()
        permissionTimer = nil
    }

    @objc func openPermissionSettingsAction() {
        SystemActions.openFullDiskAccessSettings()
    }

    func applicationWillTerminate(_ notification: Notification) {
        stopPermissionMonitor()
    }

    func setupMenu() {
        let main = NSMenu()

        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        let permItem = NSMenuItem(
            title: L10n.t("打开完全磁盘访问权限设置…", "Open Full Disk Access Settings…"),
            action: #selector(openPermissionSettingsAction),
            keyEquivalent: ""
        )
        permItem.target = self
        appMenu.addItem(permItem)
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: L10n.t("退出", "Quit SMSCleaner"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu

        let fileItem = NSMenuItem()
        main.addItem(fileItem)
        let file = NSMenu(title: L10n.t("文件", "File"))
        file.addItem(withTitle: L10n.t("关闭窗口", "Close Window"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileItem.submenu = file

        let editItem = NSMenuItem()
        main.addItem(editItem)
        let edit = NSMenu(title: L10n.t("编辑", "Edit"))
        let undoItem = NSMenuItem(title: L10n.t("撤销", "Undo"), action: #selector(undoAction), keyEquivalent: "z")
        undoItem.target = self
        edit.addItem(undoItem)
        let redoItem = NSMenuItem(title: L10n.t("重做", "Redo"), action: #selector(redoAction), keyEquivalent: "Z")
        redoItem.target = self
        edit.addItem(redoItem)
        edit.addItem(.separator())
        edit.addItem(withTitle: L10n.t("剪切", "Cut"), action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: L10n.t("拷贝", "Copy"), action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: L10n.t("粘贴", "Paste"), action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: L10n.t("全选", "Select All"), action: #selector(NSResponder.selectAll(_:)), keyEquivalent: "a")
        edit.addItem(.separator())
        let find = NSMenuItem(title: L10n.t("搜索", "Find"), action: #selector(focusSearchFieldAction), keyEquivalent: "f")
        find.target = self
        edit.addItem(find)
        edit.addItem(.separator())
        let selAll = NSMenuItem(title: L10n.t("全选结果", "Select All Results"), action: #selector(selectAllResults), keyEquivalent: "a")
        selAll.keyEquivalentModifierMask = [.command, .option]
        selAll.target = self
        edit.addItem(selAll)
        let del = NSMenuItem(title: L10n.t("删除选中", "Delete Selected"), action: #selector(deleteSelected), keyEquivalent: "\u{8}")
        del.target = self
        edit.addItem(del)
        let excl = NSMenuItem(title: L10n.t("保留选中", "Keep Selected"), action: #selector(toggleKeep), keyEquivalent: "e")
        excl.target = self
        edit.addItem(excl)
        keepMenuItem = excl
        editItem.submenu = edit

        let winItem = NSMenuItem()
        main.addItem(winItem)
        let win = NSMenu(title: L10n.t("窗口", "Window"))
        win.addItem(withTitle: L10n.t("最小化", "Minimize"), action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        winItem.submenu = win

        NSApp.mainMenu = main
    }

    @objc func saveProgress() {
        saveKept()
        let path = NSHomeDirectory() + "/Downloads/SMSCleaner-progress-" + SharedFormatters.fileTimestamp.string(from: Date()) + ".plist"
        let dict: [String: Any] = ["excludedKeys": Array(kept).sorted(), "savedAt": Date()]
        do {
            let data = try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
            try data.write(to: URL(fileURLWithPath: path))
            let filename = (path as NSString).lastPathComponent
            showToast(L10n.t(
                "已保存进度：已保留 \(kept.count) 条\n下载/\(filename)",
                "Progress saved: \(kept.count) kept\nDownloads/\(filename)"
            ), duration: 3.5)
        } catch {
            alert(L10n.t("保存失败", "Save Failed"), "\(error)")
        }
    }

    @objc func loadProgress() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.propertyList]
        panel.directoryURL = URL(fileURLWithPath: NSHomeDirectory() + "/Downloads")
        panel.message = L10n.t("选择之前“保存进度”生成的 plist", "Select a progress plist exported by Save Progress")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard let data = try? Data(contentsOf: url),
              let obj = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dict = obj as? [String: Any],
              let keys = dict["excludedKeys"] as? [String] else {
            alert(L10n.t("载入失败", "Load Failed"), L10n.t("这个文件里没有 excludedKeys，不是有效的进度文件。", "This file does not contain excludedKeys and is not a valid progress file."))
            return
        }
        let before = kept.count
        kept.formUnion(keys)
        if !loadedMessages.isEmpty {
            let present = Set(loadedMessages.filter { !$0.deleted }.map { $0.key })
            kept.formIntersection(present)
        }
        saveKept()
        applyFilter()
        showToast(L10n.t("已载入 \(keys.count) 条，已保留 \(before) → \(kept.count)", "Loaded \(keys.count) items; kept \(before) → \(kept.count)"), duration: 3.5)
    }

    @objc func backupNow() {
        backupBtn.isEnabled = false
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let r = Result<String, Error>(catching: { try self.database.backupDB() })
            DispatchQueue.main.async {
                self.backupBtn.isEnabled = true
                switch r {
                case .success(let dir):
                    let name = (dir as NSString).lastPathComponent
                    self.showToast(L10n.t("已备份到下载：\(name)", "Backed up to Downloads: \(name)"), duration: 4)
                case .failure(let e):
                    self.handleError(e, title: L10n.t("备份失败", "Backup Failed"))
                }
            }
        }
    }

    @objc func restartMessages() {
        restartBtn.isEnabled = false
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            SystemActions.quitMessagesSync()
            SystemActions.runTool("/usr/bin/killall", ["imagent"])
            Thread.sleep(forTimeInterval: 2)
            DispatchQueue.main.async {
                SystemActions.relaunchMessages()
                self?.restartBtn.isEnabled = true
                self?.showToast(L10n.t("已重启“信息”和 imagent", "Restarted Messages and imagent"))
            }
        }
    }

    @objc func focusSearchFieldAction() {
        window.makeFirstResponder(searchField)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { true }

    // MARK: 数据源
    func numberOfRows(in tableView: NSTableView) -> Int { results.count }

    func tableView(_ tv: NSTableView, objectValueFor col: NSTableColumn?, row: Int) -> Any? {
        guard row >= 0, row < results.count else { return nil }
        let m = results[row]
        switch col?.identifier.rawValue {
        case "date": return m.dateString
        case "chat": return m.chat
        case "who": return m.displayWho
        default: return m.singleLineText
        }
    }

    private func handleError(_ e: Error, title: String) {
        if let te = e as? ToolError {
            if te.permission || !database.hasFullDiskAccess() {
                showPermissionGuide()
            } else {
                alert(title, te.msg)
            }
        } else {
            alert(title, "\(e)")
        }
    }

    func alert(_ title: String, _ info: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = info
        a.runModal()
    }

    @objc func doSearch() {
        debounce?.cancel()
        let kw = searchField.stringValue.trimmingCharacters(in: .whitespaces)
        runSearch(
            keyword: kw,
            userInitiated: false,
            scope: scopePopup.indexOfSelectedItem,
            fuzzy: fuzzyBox.state == .on
        )
    }

    func controlTextDidChange(_ obj: Notification) {
        if let tv = searchField.currentEditor() as? NSTextView, tv.hasMarkedText() { return }
        debounce?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.doSearch() }
        debounce = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: w)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        if sel == #selector(NSResponder.insertNewline(_:)) {
            if textView.hasMarkedText() { return false }
            debounce?.cancel()
            let kw = searchField.stringValue.trimmingCharacters(in: .whitespaces)
            runSearch(
                keyword: kw,
                userInitiated: true,
                scope: scopePopup.indexOfSelectedItem,
                fuzzy: fuzzyBox.state == .on
            )
            return true
        }
        return false
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if isShowingPermissionGuide {
            let blocked: [Selector] = [
                #selector(deleteSelected),
                #selector(toggleKeep),
                #selector(selectAllResults),
                #selector(focusSearchFieldAction),
                #selector(undoAction),
                #selector(redoAction),
            ]
            if let action = item.action, blocked.contains(action) {
                return false
            }
            return true
        }
        if item.action == #selector(deleteSelected) {
            return !(window.firstResponder is NSText)
                && !isMutatingDB
                && table.numberOfSelectedRows > 0
                && !viewingDeleted
                && !viewingKept
        }
        if item.action == #selector(toggleKeep) {
            return !isMutatingDB && table.numberOfSelectedRows > 0
        }
        return true
    }

    @objc func selectAllResults() {
        window.makeFirstResponder(table)
        table.selectAll(nil)
    }

    var viewingKept: Bool { tabControl.selectedSegment == 1 }
    var viewingDeleted: Bool { tabControl.selectedSegment == 2 }

    private func selectedMessages() -> [Msg] {
        table.selectedRowIndexes.compactMap { $0 < results.count ? results[$0] : nil }
    }

    func applyFilter(sortOnly: Bool = false) {
        if !sortOnly {
            var pendingSource: [Msg] = []
            var keptSource: [Msg] = []
            var deletedSource: [Msg] = []
            for m in allResults {
                if m.deleted {
                    deletedSource.append(m)
                } else if kept.contains(m.key) {
                    keptSource.append(m)
                } else {
                    pendingSource.append(m)
                }
            }

            let source: [Msg]
            switch tabControl.selectedSegment {
            case 1: source = keptSource
            case 2: source = deletedSource
            default: source = pendingSource
            }

            var activeMask: SenderCategoryFlags = []
            for (idx, btn) in categoryButtons.enumerated() where btn.state == .on {
                activeMask.insert(senderCategories[idx].1)
            }

            if activeMask.isEmpty {
                results = source
            } else {
                results = source.filter { !$0.categoryFlags.intersection(activeMask).isEmpty }
            }

            for (i, n) in [pendingSource.count, keptSource.count, deletedSource.count].enumerated() {
                tabCountLabels[i].stringValue = "\(n)"
            }
        }

        sortResults()
        previewController?.hideNow()
        table.deselectAll(nil)
        table.reloadData()

        switch tabControl.selectedSegment {
        case 1:
            keepBtn.title = L10n.t("取消保留（⌘E）", "Unkeep (⌘E)")
            keepMenuItem?.title = L10n.t("取消保留选中", "Unkeep Selected")
        case 2:
            keepBtn.title = L10n.t("撤销删除（⌘E）", "Restore (⌘E)")
            keepMenuItem?.title = L10n.t("撤销删除选中", "Restore Selected")
        default:
            keepBtn.title = L10n.t("保留选中（⌘E）", "Keep (⌘E)")
            keepMenuItem?.title = L10n.t("保留选中", "Keep Selected")
        }
        delSelBtn?.isHidden = viewingDeleted || viewingKept
        updateButtons()
    }

    func updateButtons() {
        let hasSel = table.numberOfSelectedRows > 0
        keepBtn.isEnabled = !isMutatingDB && hasSel
        delSelBtn?.isEnabled = !isMutatingDB && hasSel && !viewingDeleted && !viewingKept
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        updateButtons()
        if let pc = previewController, pc.isShown {
            pc.show(results: results)
        }
    }

    // MARK: 表头排序
    var sortKey: String?
    var sortAsc = true

    func sortResults() {
        guard let key = sortKey else {
            results.sort { a, b in
                if a.date != b.date { return a.date > b.date }
                return a.rowid > b.rowid
            }
            return
        }
        func value(_ m: Msg) -> String {
            switch key {
            case "chat": return m.chat
            case "who": return m.displayWho
            default: return m.text
            }
        }
        let indexed = Array(results.enumerated())
        let sorted = indexed.sorted { a, b in
            let r: ComparisonResult
            if key == "date" {
                r = a.element.date < b.element.date ? .orderedAscending
                    : (a.element.date > b.element.date ? .orderedDescending : .orderedSame)
            } else {
                r = value(a.element).localizedStandardCompare(value(b.element))
            }
            if r == .orderedSame { return a.offset < b.offset }
            return sortAsc ? r == .orderedAscending : r == .orderedDescending
        }
        results = sorted.map { $0.element }
    }

    func tableView(_ tv: NSTableView, didClick col: NSTableColumn) {
        let id = col.identifier.rawValue
        if sortKey == id {
            if sortAsc && id != "date" { sortAsc = false } else { sortKey = nil; sortAsc = true }
        } else {
            sortKey = id; sortAsc = true
        }
        for c in table.tableColumns { table.setIndicatorImage(nil, in: c) }
        if sortKey != nil {
            let name = sortAsc ? "NSAscendingSortIndicator" : "NSDescendingSortIndicator"
            table.setIndicatorImage(NSImage(named: name), in: col)
        }
        let keep = Set(selectedMessages().map { $0.key })
        applyFilter(sortOnly: true)
        if !keep.isEmpty {
            let idx = IndexSet(results.enumerated().filter { keep.contains($0.element.key) }.map { $0.offset })
            table.selectRowIndexes(idx, byExtendingSelection: false)
        }
    }

    @objc func filterChanged() {
        applyFilter()
    }

    // MARK: 撤销 / 重做（⌘Z / ⇧⌘Z）
    struct UndoStep {
        let title: String
        let requiresDB: Bool
        let runUndo: () throws -> Void
        let runRedo: () throws -> Void
    }
    var undoStack: [UndoStep] = []
    var redoStack: [UndoStep] = []

    func pushUndo(_ step: UndoStep) {
        undoStack.append(step)
        if undoStack.count > 50 { undoStack.removeFirst() }
        redoStack.removeAll()
    }

    func editingText() -> UndoManager? {
        guard let ed = window.firstResponder as? NSTextView, ed.isFieldEditor else { return nil }
        return ed.undoManager
    }

    @objc func undoAction() {
        if let um = editingText(), um.canUndo { um.undo(); return }
        guard !isMutatingDB, let step = undoStack.popLast() else { NSSound.beep(); return }
        executeUndoStep(step, forward: false)
    }

    @objc func redoAction() {
        if let um = editingText(), um.canRedo { um.redo(); return }
        guard !isMutatingDB, let step = redoStack.popLast() else { NSSound.beep(); return }
        executeUndoStep(step, forward: true)
    }

    private func executeUndoStep(_ step: UndoStep, forward: Bool) {
        let action = forward ? step.runRedo : step.runUndo
        if !step.requiresDB {
            do {
                try action()
                if forward { undoStack.append(step) } else { redoStack.append(step) }
                saveKept()
                applyFilter()
                showToast((forward ? L10n.t("已重做：", "Redone: ") : L10n.t("已撤销：", "Undone: ")) + step.title, duration: 2)
            } catch {
                if forward { redoStack.append(step) } else { undoStack.append(step) }
                handleError(error, title: L10n.t("操作失败", "Action Failed"))
            }
            return
        }

        isMutatingDB = true
        updateButtons()
        dbWriteQueue.async { [weak self] in
            let r = Result<Void, Error>(catching: { try action() })
            DispatchQueue.main.async {
                guard let self else { return }
                self.isMutatingDB = false
                switch r {
                case .success:
                    if forward { self.undoStack.append(step) } else { self.redoStack.append(step) }
                    self.saveKept()
                    self.runSearch(keyword: self.currentKeyword, userInitiated: false, scope: self.lastScope, fuzzy: self.lastFuzzy, forceReload: true)
                    self.showToast((forward ? L10n.t("已重做：", "Redone: ") : L10n.t("已撤销：", "Undone: ")) + step.title, duration: 2)
                case .failure(let e):
                    if forward { self.redoStack.append(step) } else { self.undoStack.append(step) }
                    self.updateButtons()
                    self.handleError(e, title: L10n.t("操作失败", "Action Failed"))
                }
            }
        }
    }

    @objc func toggleKeep() {
        guard !isMutatingDB else { return }
        let rows = selectedMessages()
        guard !rows.isEmpty else {
            alert(L10n.t("未选择", "No Selection"), L10n.t("请先在列表中选中消息。", "Please select one or more messages first."))
            return
        }
        if viewingDeleted { confirmAndRestore(rows); return }
        let keys = Set(rows.map { $0.key })
        if viewingKept {
            let changed = keys.intersection(kept)
            guard !changed.isEmpty else { return }
            kept.subtract(changed)
            pushUndo(UndoStep(
                title: L10n.t("取消保留 \(changed.count) 条", "Unkeep \(changed.count)"),
                requiresDB: false,
                runUndo: { [weak self] in self?.kept.formUnion(changed) },
                runRedo: { [weak self] in self?.kept.subtract(changed) }
            ))
        } else {
            let changed = keys.subtracting(kept)
            guard !changed.isEmpty else { return }
            kept.formUnion(changed)
            pushUndo(UndoStep(
                title: L10n.t("保留 \(changed.count) 条", "Keep \(changed.count)"),
                requiresDB: false,
                runUndo: { [weak self] in self?.kept.subtract(changed) },
                runRedo: { [weak self] in self?.kept.formUnion(changed) }
            ))
        }
        saveKept()
        applyFilter()
    }

    func confirmAndRestore(_ msgs: [Msg]) {
        let synced = msgs.filter { $0.syncState != 0 }.count
        let a = NSAlert()
        a.messageText = L10n.t("撤销删除这 \(msgs.count) 条消息？", "Restore \(msgs.count) message(s) from Recently Deleted?")
        var info = L10n.t(
            "会把它们从“最近删除”放回原来的会话。需要先退出“信息”，撤销后点“重启“信息”和 imagent”让它重新加载。",
            "They will be moved back to their original conversations. Quit Messages first, then click \"Restart Messages\" afterward to reload."
        )
        if synced > 0 {
            info += L10n.t(
                "\n\n其中 \(synced) 条的删除记录已被系统处理过（可能已同步到 iCloud）。本工具只改本机数据库，云端的删除不一定能随之撤销；这些消息建议在“信息”>“显示最近删除”里用系统自带的“恢复”。",
                "\n\n\(synced) of these deletion records have already been processed by the system (possibly synced to iCloud). This tool only edits the local database, so cloud deletions may not be undone—for those, use Recover inside Messages > Recently Deleted."
            )
        }
        a.informativeText = info
        a.addButton(withTitle: L10n.t("撤销删除", "Restore"))
        a.addButton(withTitle: L10n.t("取消", "Cancel"))
        guard a.runModal() == .alertFirstButtonReturn else { return }

        isMutatingDB = true
        updateButtons()
        let db = self.database
        dbWriteQueue.async { [weak self] in
            let r = Result<Int, Error>(catching: { try db.restoreFromRecentlyDeleted(msgs) })
            DispatchQueue.main.async {
                guard let self else { return }
                self.isMutatingDB = false
                switch r {
                case .success:
                    self.pushUndo(UndoStep(
                        title: L10n.t("撤销删除 \(msgs.count) 条", "Restore \(msgs.count)"),
                        requiresDB: true,
                        runUndo: { try db.moveToRecentlyDeleted(msgs) },
                        runRedo: { _ = try db.restoreFromRecentlyDeleted(msgs) }
                    ))
                    self.runSearch(keyword: self.currentKeyword, userInitiated: false, scope: self.lastScope, fuzzy: self.lastFuzzy, forceReload: true)
                    self.focusSearchField()
                    self.showToast(L10n.t(
                        "已撤销删除 \(msgs.count) 条，已放回“待处理”\n需要时点“重启“信息”和 imagent”",
                        "Restored \(msgs.count) message(s) to Pending\nClick \"Restart Messages\" when ready"
                    ), duration: 3.5)
                case .failure(let e):
                    self.updateButtons()
                    self.handleError(e, title: L10n.t("操作失败", "Action Failed"))
                }
            }
        }
    }

    func applicationDidBecomeActive(_ n: Notification) {
        guard window != nil else { return }
        if isShowingPermissionGuide {
            if database.hasFullDiskAccess() {
                showMainInterface(loadData: true)
                showToast(L10n.t("已获得完全磁盘访问权限", "Full Disk Access granted"), duration: 2.5)
            }
            return
        }
        guard database.hasFullDiskAccess() else {
            showPermissionGuide()
            return
        }
        if database.currentStamp() != loadedStamp {
            runSearch(keyword: currentKeyword, userInitiated: false, forceReload: true)
        }
    }

    func pruneKept(present: Set<String>) {
        let stale = kept.subtracting(present)
        guard !stale.isEmpty else { return }
        kept.subtract(stale)
        saveKept()
    }

    func runSearch(
        keyword kw: String,
        userInitiated: Bool,
        scope: Int? = nil,
        fuzzy: Bool? = nil,
        forceReload: Bool = false
    ) {
        let token = nextSearchToken()
        let sc = scope ?? lastScope
        let fz = fuzzy ?? lastFuzzy
        lastScope = sc
        lastFuzzy = fz

        let curStamp = database.currentStamp()
        let shouldReload = forceReload || needsReloadFromDB || curStamp != loadedStamp
        if !shouldReload {
            let filtered = ChatDatabase.filterMessages(loadedMessages, keyword: kw, scope: sc, fuzzy: fz)
            self.allResults = filtered
            self.currentKeyword = kw
            self.applyFilter()
            if userInitiated, !filtered.isEmpty { self.window.makeFirstResponder(self.table) }
            return
        }

        let db = self.database
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let r = Result<(all: [Msg], filtered: [Msg], keys: Set<String>, stamp: DBStamp), Error>(catching: {
                let all = try db.loadAllMessages(isCancelled: { !self.isTokenCurrent(token) })
                let filtered = ChatDatabase.filterMessages(all, keyword: kw, scope: sc, fuzzy: fz)
                let keys = Set(all.filter { !$0.deleted }.map { $0.key })
                return (all, filtered, keys, curStamp)
            })
            DispatchQueue.main.async {
                guard self.isTokenCurrent(token) else { return }
                switch r {
                case .success(let res):
                    self.loadedMessages = res.all
                    self.loadedStamp = db.currentStamp()
                    self.needsReloadFromDB = false
                    self.allResults = res.filtered
                    self.currentKeyword = kw
                    self.pruneKept(present: res.keys)
                    self.applyFilter()
                    if userInitiated, !res.filtered.isEmpty {
                        self.window.makeFirstResponder(self.table)
                    }
                case .failure(let e):
                    if e is Cancelled { return }
                    self.handleError(e, title: L10n.t("加载失败", "Load Failed"))
                }
            }
        }
    }

    @objc func deleteSelected() {
        guard !isMutatingDB else { return }
        if viewingDeleted || viewingKept {
            if viewingKept { NSSound.beep() }
            return
        }
        let rows = selectedMessages()
        guard !rows.isEmpty else {
            alert(L10n.t("未选择", "No Selection"), L10n.t("请先在列表中选中要删除的消息。", "Please select messages to delete first."))
            return
        }
        confirmAndDelete(rows)
    }

    func confirmAndDelete(_ msgs: [Msg]) {
        let a = NSAlert()
        let throttleNote = msgs.count > 100
            ? L10n.t(
                "\n\n注意：一次写入较多条目，可能触发 iCloud 限流（同步暂停）。网友实测每批约 90 条以内更稳妥，建议分批删除。",
                "\n\nNote: Deleting many items at once may trigger iCloud sync throttling. Batches under ~90 messages are recommended."
            )
            : ""
        if currentKeyword.isEmpty && !filterActive && !viewingKept && msgs.count == results.count {
            a.alertStyle = .critical
            a.messageText = L10n.t(
                "当前没有搜索关键词，将把全部 \(msgs.count) 条消息移入“最近删除”！",
                "No search filter active—move all \(msgs.count) messages to Recently Deleted?"
            )
            a.informativeText = L10n.t(
                "这会清空几乎所有短信/iMessage。建议先点“备份 chat.db 到下载”。确定吗？",
                "This will move nearly all your SMS/iMessage history to Recently Deleted. Backing up chat.db first is strongly recommended."
            ) + throttleNote
            a.addButton(withTitle: L10n.t("取消", "Cancel"))
            a.addButton(withTitle: L10n.t("仍然全部删除", "Delete All Anyway"))
            guard a.runModal() == .alertSecondButtonReturn else { return }
        } else if msgs.count > 100 {
            a.alertStyle = .warning
            a.messageText = L10n.t("移入“最近删除”（\(msgs.count) 条）？", "Move \(msgs.count) message(s) to Recently Deleted?")
            a.informativeText = throttleNote.trimmingCharacters(in: .whitespacesAndNewlines)
            a.addButton(withTitle: L10n.t("删除", "Delete"))
            a.addButton(withTitle: L10n.t("取消", "Cancel"))
            guard a.runModal() == .alertFirstButtonReturn else { return }
        }

        isMutatingDB = true
        updateButtons()
        let db = self.database
        dbWriteQueue.async { [weak self] in
            let r = Result<Void, Error>(catching: { try db.moveToRecentlyDeleted(msgs) })
            DispatchQueue.main.async {
                guard let self else { return }
                self.isMutatingDB = false
                switch r {
                case .success:
                    let gone = Set(msgs.map { $0.key })
                    let wasKept = gone.intersection(self.kept)
                    self.kept.subtract(gone)
                    self.saveKept()
                    self.pushUndo(UndoStep(
                        title: L10n.t("删除 \(msgs.count) 条", "Delete \(msgs.count)"),
                        requiresDB: true,
                        runUndo: { [weak self] in
                            _ = try db.restoreFromRecentlyDeleted(msgs)
                            DispatchQueue.main.async { self?.kept.formUnion(wasKept) }
                        },
                        runRedo: { [weak self] in
                            try db.moveToRecentlyDeleted(msgs)
                            DispatchQueue.main.async { self?.kept.subtract(wasKept) }
                        }
                    ))
                    self.runSearch(keyword: self.currentKeyword, userInitiated: false, scope: self.lastScope, fuzzy: self.lastFuzzy, forceReload: true)
                    self.focusSearchField()
                    self.showToast(L10n.t(
                        "已将 \(msgs.count) 条消息移入“最近删除”\n需要同步时点“重启“信息”和 imagent”",
                        "Moved \(msgs.count) message(s) to Recently Deleted\nClick \"Restart Messages\" to sync"
                    ), duration: 3.5)
                case .failure(let e):
                    self.updateButtons()
                    self.handleError(e, title: L10n.t("操作失败", "Action Failed"))
                }
            }
        }
    }
}
