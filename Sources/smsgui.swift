// smsgui.swift — 带 GUI 的“信息”搜索 + 批量移入“最近删除”工具（直接操作 chat.db）
//
// 编译:  swiftc -O L10n.swift smsgui.swift -o smsgui -framework Cocoa
// 运行:  ./smsgui
// 需要: 系统设置 > 隐私与安全性 > 完全磁盘访问权限 中授权你的终端 (Terminal / iTerm)
//
// 原理: macOS 14+ 的“最近删除”由 chat.db 中的 chat_recoverable_message_join 表记录。
//       本工具向该表写入记录（ck_sync_state=0，表示待同步），然后重启 imagent 让系统重新加载并尝试同步到 iCloud。
//       备份（chat.db / -wal / -shm 到下载）和重启“信息”/imagent 都是独立按钮，删除时不会自动执行。

import Cocoa
import SQLite3

// MARK: - 双语本地化

enum L10n {
    static let isChinese: Bool = {
        for lang in Locale.preferredLanguages {
            let lower = lang.lowercased()
            if lower.hasPrefix("zh") { return true }
            if lower.hasPrefix("en") { return false }
        }
        return false
    }()

    static func t(_ zh: String, _ en: String) -> String {
        isChinese ? zh : en
    }
}

// MARK: - 数据模型 & 工具

struct Msg {
    let rowid: Int64
    let chatID: Int64
    let date: Date
    let fromMe: Bool
    let who: String
    let chat: String
    let text: String
    let guid: String
    /// 是否已在“最近删除”里（chat_recoverable_message_join 中有记录）
    var deleted = false
    /// “最近删除”记录的 ck_sync_state：0 = 待同步（尚未上传 iCloud），其他 = 已处理过；未删除的消息为 -1
    var syncState = -1
    /// 保留列表用的稳定标识（优先用消息 guid，rowid 作兜底）
    var key: String { guid.isEmpty ? "rowid:\(rowid)" : guid }
}

struct ToolError: Error {
    let msg: String
    var permission = false      // true 表示缺少“完全磁盘访问权限”
}

let dbPath = NSHomeDirectory() + "/Library/Messages/chat.db"

/// 设置存储：固定使用同一个域，.app 版和命令行版共用（UserDefaults.standard 按“包标识/进程名”分域，两边互不相通）。
/// 首次在某种运行方式下启动时，会把它各自旧域里的“保留列表”并入共享域（只做一次）。
let prefs: UserDefaults = {
    guard let shared = UserDefaults(suiteName: "local.smscleaner.shared") else { return .standard }
    let flag = "migratedFrom." + (Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName)
    if !shared.bool(forKey: flag) {
        let old = UserDefaults.standard
        let merged = Set(shared.stringArray(forKey: "excludedKeys") ?? [])
            .union(old.stringArray(forKey: "excludedKeys") ?? [])
        if !merged.isEmpty { shared.set(Array(merged), forKey: "excludedKeys") }
        for k in ["backupBeforeDelete", "restartAfterDelete"] where shared.object(forKey: k) == nil {
            if let v = old.object(forKey: k) { shared.set(v, forKey: k) }
        }
        shared.set(true, forKey: flag)
    }
    return shared
}()

/// 是否有权读取 chat.db；只有明确被系统拒绝（EPERM/EACCES）才返回 false
func hasFullDiskAccess() -> Bool {
    let fd = open(dbPath, O_RDONLY)
    if fd >= 0 { close(fd); return true }
    return errno != EPERM && errno != EACCES
}
let messagesBundle = "com.apple.MobileSMS"

/// 从 attributedBody (typedstream) 中提取纯文本
func extractText(_ data: Data) -> String? {
    let b = [UInt8](data)
    let marker = Array("NSString".utf8)
    guard b.count > marker.count + 6 else { return nil }
    var idx = -1
    for i in 0...(b.count - marker.count) where Array(b[i..<i + marker.count]) == marker {
        idx = i
        break
    }
    guard idx >= 0 else { return nil }
    var j = idx + marker.count
    let limit = min(j + 10, b.count - 2)
    while j < limit && b[j] != 0x2B { j += 1 }       // '+' 之后是长度
    guard j < limit else { return nil }
    j += 1
    var len = Int(b[j])
    j += 1
    if len == 0x81, j + 2 <= b.count {
        len = Int(b[j]) | (Int(b[j + 1]) << 8); j += 2
    } else if len == 0x82, j + 4 <= b.count {
        len = Int(b[j]) | (Int(b[j + 1]) << 8) | (Int(b[j + 2]) << 16) | (Int(b[j + 3]) << 24); j += 4
    }
    guard len > 0, j + len <= b.count else { return nil }
    return String(data: Data(b[j..<j + len]), encoding: .utf8)
}

func appleDate(_ v: Int64) -> Date {
    let secs = v > 1_000_000_000_000 ? Double(v) / 1e9 : Double(v)
    return Date(timeIntervalSinceReferenceDate: secs)
}

func appleNow() -> Int64 { Int64(Date().timeIntervalSinceReferenceDate * 1e9) }

func openDB(write: Bool) throws -> OpaquePointer {
    var db: OpaquePointer?
    let flags = write ? SQLITE_OPEN_READWRITE : SQLITE_OPEN_READONLY
    let rc = sqlite3_open_v2(dbPath, &db, flags, nil)
    guard rc == SQLITE_OK, let d = db else {
        let m = db.map { String(cString: sqlite3_errmsg($0)) } ?? L10n.t("未知错误", "Unknown error")
        throw ToolError(msg: L10n.t("无法打开 chat.db：\(m)", "Unable to open chat.db: \(m)"), permission: !hasFullDiskAccess())
    }
    sqlite3_busy_timeout(d, 5000)
    if write {
        // chat.db 的触发器会调用“信息”自己注册的 SQL 函数；本工具的连接里没有，语句编译会报
        // “no such function”。这里注册空实现（只在触发器真的删除 message 时才会被调用，而本工具避免了这种情况）。
        for name in ["after_delete_message_plugin", "before_delete_attachment_path", "delete_attachment_path",
                     "delete_chat_background_before_deleting_chat", "guid_for_chat", "verify_chat"] {
            sqlite3_create_function_v2(d, name, -1, SQLITE_UTF8, nil, { ctx, _, _ in
                sqlite3_result_null(ctx)
            }, nil, nil, nil)
        }
    }
    return d
}

func hasRecoverableTable(_ db: OpaquePointer) -> Bool {
    var st: OpaquePointer?
    defer { sqlite3_finalize(st) }
    sqlite3_prepare_v2(db, "SELECT 1 FROM sqlite_master WHERE name='chat_recoverable_message_join'", -1, &st, nil)
    return sqlite3_step(st) == SQLITE_ROW
}

/// 关键词的繁简变体（用 ICU 的 Hans-Hant 转换，逐字映射，不处理“软件/軟體”这类用词差异）
func keywordVariants(_ kw: String, fuzzy: Bool) -> [String] {
    guard !kw.isEmpty else { return [] }
    var out = [kw]
    if fuzzy {
        let t = StringTransform("Hans-Hant")
        for rev in [false, true] {
            if let v = kw.applyingTransform(t, reverse: rev), !out.contains(v) { out.append(v) }
        }
    }
    return out
}

/// scope: 0 全部字段, 1 仅内容, 2 仅会话, 3 仅发送者
struct Cancelled: Error {}

func searchMessages(_ keyword: String, scope: Int = 0, fuzzy: Bool = true,
                    isCancelled: () -> Bool = { false }) throws -> [Msg] {
    let variants = keywordVariants(keyword, fuzzy: fuzzy)
    func hit(_ s: String) -> Bool { variants.contains { s.localizedCaseInsensitiveContains($0) } }
    let db = try openDB(write: false)
    defer { sqlite3_close(db) }
    guard hasRecoverableTable(db) else {
        throw ToolError(msg: L10n.t(
            "chat.db 中没有 chat_recoverable_message_join 表，需要 macOS 14 或更高版本。",
            "The chat_recoverable_message_join table is missing in chat.db. macOS 14 or later is required."
        ))
    }
    let sql = """
    SELECT m.ROWID, cmj.chat_id, m.date, m.is_from_me, m.text, m.attributedBody,
           IFNULL(h.id,''), IFNULL(NULLIF(c.display_name,''), c.chat_identifier), IFNULL(m.guid,''),
           CASE WHEN r.message_id IS NULL THEN -1 ELSE IFNULL(r.ck_sync_state, 0) END
    FROM message m
    JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
    JOIN chat c ON c.ROWID = cmj.chat_id
    LEFT JOIN handle h ON h.ROWID = m.handle_id
    LEFT JOIN chat_recoverable_message_join r ON r.message_id = m.ROWID AND r.chat_id = cmj.chat_id
    UNION ALL
    -- 系统处理过的“最近删除”会把消息从 chat_message_join 里摘掉，只剩 chat_recoverable_message_join 里的记录
    SELECT m.ROWID, r.chat_id, m.date, m.is_from_me, m.text, m.attributedBody,
           IFNULL(h.id,''), IFNULL(NULLIF(c.display_name,''), c.chat_identifier), IFNULL(m.guid,''),
           IFNULL(r.ck_sync_state, 0)
    FROM chat_recoverable_message_join r
    JOIN message m ON m.ROWID = r.message_id
    JOIN chat c ON c.ROWID = r.chat_id
    LEFT JOIN handle h ON h.ROWID = m.handle_id
    WHERE NOT EXISTS (SELECT 1 FROM chat_message_join j WHERE j.message_id = r.message_id AND j.chat_id = r.chat_id)
    ORDER BY 3 DESC
    """
    var st: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else {
        let err = String(cString: sqlite3_errmsg(db))
        throw ToolError(msg: L10n.t("查询失败：\(err)", "Query failed: \(err)"))
    }
    defer { sqlite3_finalize(st) }

    var out: [Msg] = []
    while sqlite3_step(st) == SQLITE_ROW {
        if isCancelled() { throw Cancelled() }      // 输入更新后，放弃过期的搜索
        var text = ""
        if let c = sqlite3_column_text(st, 4) { text = String(cString: c) }
        if text.isEmpty, let p = sqlite3_column_blob(st, 5) {
            let n = Int(sqlite3_column_bytes(st, 5))
            text = extractText(Data(bytes: p, count: n)) ?? ""
        }
        text = text.replacingOccurrences(of: "\u{FFFC}", with: L10n.t("[附件]", "[Attachment]"))
        guard !text.isEmpty else { continue }
        let who = String(cString: sqlite3_column_text(st, 6))
        let chat = String(cString: sqlite3_column_text(st, 7))
        let fromMe = sqlite3_column_int(st, 3) != 0
        if !variants.isEmpty {
            let shownWho = fromMe ? L10n.t("我", "Me") : who
            let ok: Bool
            switch scope {
            case 1: ok = hit(text)
            case 2: ok = hit(chat)
            case 3: ok = hit(shownWho) || hit(who)
            default: ok = hit(text) || hit(chat) || hit(shownWho) || hit(who)
            }
            guard ok else { continue }
        }
        let sync = Int(sqlite3_column_int(st, 9))
        out.append(Msg(rowid: sqlite3_column_int64(st, 0),
                       chatID: sqlite3_column_int64(st, 1),
                       date: appleDate(sqlite3_column_int64(st, 2)),
                       fromMe: fromMe,
                       who: who, chat: chat, text: text,
                       guid: String(cString: sqlite3_column_text(st, 8)),
                       deleted: sync >= 0, syncState: sync))
    }
    return out
}

/// 撤销删除：把消息从“最近删除”记录里移除（只改本机数据库；已同步到 iCloud 的删除不会因此在云端撤销）
func restoreFromRecentlyDeleted(_ msgs: [Msg]) throws {
    let db = try openDB(write: true)
    defer { sqlite3_close(db) }
    guard sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else {
        let err = String(cString: sqlite3_errmsg(db))
        throw ToolError(msg: L10n.t("无法锁定数据库（请先退出“信息”）：\(err)", "Unable to lock database (please quit Messages first): \(err)"))
    }
    var st: OpaquePointer?
    // 先把可能被系统摘掉的 chat_message_join 补回，否则消息删掉恢复记录后会变成没有会话的孤儿
    let relink = "INSERT OR IGNORE INTO chat_message_join (chat_id, message_id, message_date) SELECT ?, ROWID, date FROM message WHERE ROWID = ?"
    var st2: OpaquePointer?
    guard sqlite3_prepare_v2(db, relink, -1, &st2, nil) == SQLITE_OK else {
        let m = String(cString: sqlite3_errmsg(db))
        sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
        throw ToolError(msg: L10n.t("准备写入失败：\(m)", "Failed to prepare write: \(m)"))
    }
    defer { sqlite3_finalize(st2) }
    for m in msgs {
        sqlite3_reset(st2)
        sqlite3_bind_int64(st2, 1, m.chatID)
        sqlite3_bind_int64(st2, 2, m.rowid)
        if sqlite3_step(st2) != SQLITE_DONE {
            let e = String(cString: sqlite3_errmsg(db))
            sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            throw ToolError(msg: L10n.t("写入失败，已回滚：\(e)", "Write failed and rolled back: \(e)"))
        }
    }
    let sql = "DELETE FROM chat_recoverable_message_join WHERE chat_id = ? AND message_id = ?"
    guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else {
        let m = String(cString: sqlite3_errmsg(db))
        sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
        throw ToolError(msg: L10n.t("准备写入失败：\(m)", "Failed to prepare write: \(m)"))
    }
    defer { sqlite3_finalize(st) }
    for m in msgs {
        sqlite3_reset(st)
        sqlite3_bind_int64(st, 1, m.chatID)
        sqlite3_bind_int64(st, 2, m.rowid)
        if sqlite3_step(st) != SQLITE_DONE {
            let e = String(cString: sqlite3_errmsg(db))
            sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            throw ToolError(msg: L10n.t("写入失败，已回滚：\(e)", "Write failed and rolled back: \(e)"))
        }
    }
    sqlite3_exec(db, "COMMIT", nil, nil, nil)
    sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_FULL, nil, nil)
}

func backupDB() throws -> String {
    let fm = FileManager.default
    let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"
    let dir = NSHomeDirectory() + "/Downloads/chat.db-backup-" + f.string(from: Date())
    try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
    for suffix in ["", "-wal", "-shm"] where fm.fileExists(atPath: dbPath + suffix) {
        try fm.copyItem(atPath: dbPath + suffix, toPath: dir + "/chat.db" + suffix)
    }
    return dir
}

func moveToRecentlyDeleted(_ msgs: [Msg]) throws {
    let db = try openDB(write: true)
    defer { sqlite3_close(db) }
    guard sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else {
        let err = String(cString: sqlite3_errmsg(db))
        throw ToolError(msg: L10n.t("无法锁定数据库（请先退出“信息”）：\(err)", "Unable to lock database (please quit Messages first): \(err)"))
    }
    var st: OpaquePointer?
    let sql = "INSERT OR IGNORE INTO chat_recoverable_message_join (chat_id, message_id, delete_date, ck_sync_state) VALUES (?,?,?,0)"
    guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else {
        let m = String(cString: sqlite3_errmsg(db))
        sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
        throw ToolError(msg: L10n.t("准备写入失败：\(m)", "Failed to prepare write: \(m)"))
    }
    defer { sqlite3_finalize(st) }
    // 与信息 App 自己删除时一致（实测）：写入最近删除记录的同时，立刻把消息从 chat_message_join 摘掉，
    // 否则信息 App 仍把它当作正常消息显示。必须先写恢复记录再摘关联，触发器才不会把 message 本身删掉。
    var unlink: OpaquePointer?
    guard sqlite3_prepare_v2(db, "DELETE FROM chat_message_join WHERE chat_id = ? AND message_id = ?", -1, &unlink, nil) == SQLITE_OK else {
        let m = String(cString: sqlite3_errmsg(db))
        sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
        throw ToolError(msg: L10n.t("准备写入失败：\(m)", "Failed to prepare write: \(m)"))
    }
    defer { sqlite3_finalize(unlink) }
    let now = appleNow()
    for m in msgs {
        sqlite3_reset(st)
        sqlite3_bind_int64(st, 1, m.chatID)
        sqlite3_bind_int64(st, 2, m.rowid)
        sqlite3_bind_int64(st, 3, now)
        if sqlite3_step(st) != SQLITE_DONE {
            let e = String(cString: sqlite3_errmsg(db))
            sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            throw ToolError(msg: L10n.t("写入失败，已回滚：\(e)", "Write failed and rolled back: \(e)"))
        }
        sqlite3_reset(unlink)
        sqlite3_bind_int64(unlink, 1, m.chatID)
        sqlite3_bind_int64(unlink, 2, m.rowid)
        if sqlite3_step(unlink) != SQLITE_DONE {
            let e = String(cString: sqlite3_errmsg(db))
            sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            throw ToolError(msg: L10n.t("写入失败，已回滚：\(e)", "Write failed and rolled back: \(e)"))
        }
    }
    sqlite3_exec(db, "COMMIT", nil, nil, nil)
    sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_FULL, nil, nil)
}

func runTool(_ path: String, _ args: [String]) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    try? p.run()
    p.waitUntilExit()
}

func quitMessages() {
    let apps = NSRunningApplication.runningApplications(withBundleIdentifier: messagesBundle)
    apps.forEach { $0.terminate() }
    for _ in 0..<50 where apps.contains(where: { !$0.isTerminated }) {
        Thread.sleep(forTimeInterval: 0.1)
    }
}

func relaunchMessages() {
    if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: messagesBundle) {
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.activates = false          // 不抢前台，处理完毕后焦点留在本工具
        NSWorkspace.shared.openApplication(at: url, configuration: cfg)
    }
}

// MARK: - GUI

// MARK: - 号段过滤

/// 发送者号码归一化：去掉 +86 / 0086，返回纯数字，以及是否邮箱、是否国际号码
struct PhoneInfo {
    var digits = ""          // 去掉 +86 / 0086 后的纯数字
    var email = false        // 邮箱
    var intl = false         // 非 +86 的国际号码
    var cn = false           // 带 +86 / 0086 前缀
    var nonNumber = false    // 既不是纯数字也不是邮箱（如 “京东”、“Apple”、“JD-1234”）
}

func phoneInfo(_ raw: String) -> PhoneInfo {
    let s = raw.trimmingCharacters(in: .whitespaces)
    var info = PhoneInfo()
    if s.contains("@") { info.email = true; return info }
    let numberChars = Set("+-() 0123456789")
    if !s.isEmpty && s.contains(where: { !numberChars.contains($0) }) {
        info.nonNumber = true
        return info
    }
    var digits = String(s.filter { $0.isASCII && $0.isNumber })
    if s.hasPrefix("+86") {
        digits = String(digits.dropFirst(2)); info.cn = true
    } else if s.hasPrefix("0086") {
        digits = String(digits.dropFirst(4)); info.cn = true
    } else if s.hasPrefix("+") {
        info.intl = true
    }
    info.digits = digits
    return info
}

/// 常见号段分类（名称, 判断函数）。可按需增删。
let senderCategories: [(String, (_ i: PhoneInfo) -> Bool)] = [
    ("106", { $0.digits.hasPrefix("106") }),                                      // 行业/验证码/营销短信网关
    ("95", { $0.digits.hasPrefix("95") && $0.digits.count <= 8 }),                // 95xxx 银行、保险、客服
    (L10n.t("运营商", "Carrier"), { i in ["10086", "10010", "10000", "10001", "10011"].contains { i.digits.hasPrefix($0) } }),
    ("+86", { $0.cn }),                                                           // 带 +86 / 0086 前缀的号码
    (L10n.t("国际", "Intl"), { $0.intl }),                                        // 其他国家/地区（+ 开头但不是 +86）
    (L10n.t("邮箱", "Email"), { $0.email }),
    (L10n.t("非号码", "Non-Num"), { $0.nonNumber }),                              // 既不是纯数字也不是邮箱
]

/// 结果列表：按 ⌫ / 向前删除键触发删除
final class ResultTable: NSTableView {
    var onDelete: (() -> Void)?
    var onSpace: (() -> Void)?
    var onEscape: (() -> Bool)?          // 返回 true 表示已处理（例如关闭了预览）
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 51 || event.keyCode == 117 {      // delete / forward delete
            onDelete?()
        } else if event.keyCode == 49 && event.modifierFlags.intersection([.command, .option, .control]).isEmpty {
            onSpace?()                                          // 空格：预览 / 关闭预览
        } else if event.keyCode == 53, onEscape?() == true {    // Esc：关闭预览
            return
        } else {
            super.keyDown(with: event)
        }
    }
}

/// 预览框：弹出后键盘焦点可能在它里面，空格 / Esc 直接关闭预览
/// 预览面板：不成为键窗口，键盘焦点留在列表
final class PreviewPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

final class PreviewTextView: NSTextView {
    var onClose: (() -> Void)?
    override func keyDown(with event: NSEvent) {
        let plain = event.modifierFlags.intersection([.command, .option, .control]).isEmpty
        if (event.keyCode == 49 && plain) || event.keyCode == 53 {
            onClose?()
        } else {
            super.keyDown(with: event)
        }
    }
}

/// 表头：快速连点时，系统会把第二下当作“双击”，默认不再触发列点击，导致隔一次才生效。
/// 这里把双击也当作一次普通点击（点在列边缘附近时仍交给系统，保留双击自动调整列宽）。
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

/// 等宽平铺的按钮条：手动布局（不用 StackView / 约束，避免与 autoresizingMask 混用时错位或消失）。
/// 容器宽度变化时，所有按钮重新按等宽铺满整个宽度。
final class EqualWidthBar: NSView {
    var gap: CGFloat = 4
    var itemWidth: CGFloat?          // 非 nil：固定按钮宽度并居中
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
        // 指定 itemWidth 时：按钮保持固定大小，整组在容器内水平居中；否则等宽铺满
        let w = itemWidth ?? max(0, (bounds.width - gap * (n - 1)) / n)
        let total = w * n + gap * (n - 1)
        let startX = itemWidth != nil ? max(0, ((bounds.width - total) / 2).rounded()) : 0
        for (i, v) in items.enumerated() {
            v.frame = NSRect(x: startX + (CGFloat(i) * (w + gap)).rounded(), y: 0,
                             width: w.rounded(), height: bounds.height)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSTableViewDataSource, NSTableViewDelegate,
                         NSSearchFieldDelegate, NSMenuItemValidation {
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
    let status = NSTextField(labelWithString: L10n.t("输入关键词即时搜索", "Type keywords to search"))
    let restartBtn = NSButton(title: L10n.t("重启“信息”和 imagent", "Restart Messages"), target: nil, action: nil)
    var results: [Msg] = []          // 当前显示（已过滤）
    var allResults: [Msg] = []       // 关键词搜索的全部结果（未做号段过滤）
    var categoryButtons: [NSButton] = []
    var filterActive: Bool { categoryButtons.contains { $0.state == .on } }

    // 保留列表：被保留的消息不再出现在“待处理”里，也不会被任何删除操作触及（持久保存；
    // 存储键沿用旧名 excludedKeys，之前排除过的消息自动成为“保留”）
    var kept: Set<String> = Set(prefs.stringArray(forKey: "excludedKeys") ?? [])
    // 选项卡：0 = 待处理，1 = 保留，2 = 最近删除（已写入“最近删除”的消息，可撤销）
    let tabControl = NSSegmentedControl(labels: [L10n.t("待处理", "Pending"), L10n.t("已保留", "Kept"), L10n.t("最近删除", "Deleted")], trackingMode: .selectOne,
                                        target: nil, action: nil)
    let tabCountLabels: [NSTextField] = (0..<3).map { _ in
        let l = NSTextField(labelWithString: "")
        l.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        l.textColor = .secondaryLabelColor
        l.alignment = .center
        return l
    }
    let keepBtn = NSButton(title: L10n.t("保留选中（⌘E）", "Keep (⌘E)"), target: nil, action: nil)
    var delSelBtn: NSButton?
    func saveKept() { prefs.set(Array(kept), forKey: "excludedKeys") }
    var currentKeyword = ""
    var keepMenuItem: NSMenuItem?
    var toastView: NSView?

    /// 浮动提示：不打断操作，几秒后自动淡出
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
            NSAnimationContext.runAnimationGroup({ $0.duration = 0.4; box.animator().alphaValue = 0 },
                                                 completionHandler: {
                box.removeFromSuperview()
                if self?.toastView === box { self?.toastView = nil }
            })
        }
    }

    /// 把焦点放回搜索框（光标在文字末尾）
    func focusSearchField() {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(searchField)
        if let ed = searchField.currentEditor() {
            ed.selectedRange = NSRange(location: (ed.string as NSString).length, length: 0)
        }
    }

    let df: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm"; return f
    }()

    func applicationDidFinishLaunching(_ n: Notification) {
        setupMenu()
        window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 600),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable],
                          backing: .buffered, defer: false)
        window.title = L10n.t("信息搜索删除工具", "SMSCleaner")
        window.center()
        let content = window.contentView!

        searchField.placeholderString = L10n.t("输入关键词即时搜索（留空显示全部）", "Search messages instantly (leave blank to show all)")
        // 布局（基准 960 宽）：左列 x16 宽148（下拉菜单 / 选项卡对齐），中间 x172～818（搜索框 / 号段筛选对齐，随窗口拉伸），右列 x830 宽114（两个开关）
        searchField.frame = NSRect(x: 242, y: 558, width: 576, height: 28)
        searchField.autoresizingMask = [.width, .minYMargin]
        // 即时搜索：每次输入都在 controlTextDidChange 中防抖触发；输入法组字过程中不搜索。
        // 这里的 action 只负责点击清除按钮（×）时刷新；搜索本身不会抢走输入框焦点。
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
        fuzzyBox.frame = NSRect(x: 830, y: 560, width: 114, height: 24)       // 搜索框右侧
        fuzzyBox.autoresizingMask = [.minXMargin, .minYMargin]
        content.addSubview(fuzzyBox)

        // 筛选栏：选项卡（Liquid Glass 胶囊分段控件）→ 号段按钮 → 开关
        tabControl.target = self
        tabControl.action = #selector(filterChanged)
        tabControl.segmentStyle = .capsule        // macOS 26 起由系统渲染为 Liquid Glass；旧系统为普通胶囊样式
        tabControl.setWidth(66, forSegment: 0)
        tabControl.setWidth(66, forSegment: 1)
        tabControl.setWidth(86, forSegment: 2)
        tabControl.selectedSegment = 0
        tabControl.frame = NSRect(x: 16, y: 524, width: 218, height: 28)
        tabControl.autoresizingMask = [.maxXMargin, .minYMargin]
        content.addSubview(tabControl)
        // 选项卡第二行：各类别的计数，按分段宽度对齐在选项卡正下方
        var segX: CGFloat = 16
        for (i, w) in [CGFloat(66), 66, 86].enumerated() {
            let l = tabCountLabels[i]
            l.frame = NSRect(x: segX, y: 506, width: w, height: 16)
            l.autoresizingMask = [.maxXMargin, .minYMargin]
            content.addSubview(l)
            segX += w
        }

        // 号段过滤栏：可多选；不选 = 不过滤，选中的号段只显示这些号段的消息
        // 按钮放进横向 StackView 等宽平铺，宽度与搜索框一致，窗口拉伸时一起变宽
        for def in senderCategories {
            let b = NSButton(title: def.0, target: self, action: #selector(filterChanged))
            b.setButtonType(.pushOnPushOff)
            b.bezelStyle = .rounded
            b.controlSize = .small
            b.toolTip = L10n.t("按发送者号段过滤：\(def.0)", "Filter by sender category: \(def.0)")
            categoryButtons.append(b)
        }
        let filterBar = EqualWidthBar(frame: NSRect(x: 242, y: 526, width: 576, height: 24))
        filterBar.gap = 4
        filterBar.itemWidth = 74          // 初始尺寸（960 宽时恰好铺满），放大窗口后保持不变、在搜索框范围内居中
        filterBar.setItems(categoryButtons)
        filterBar.autoresizingMask = [.width, .minYMargin]
        content.addSubview(filterBar)

        let cols: [(String, String, CGFloat)] = [
            ("date", L10n.t("时间", "Date"), 130),
            ("chat", L10n.t("会话", "Chat"), 180),
            ("who", L10n.t("发送者", "Sender"), 140),
            ("text", L10n.t("内容", "Message"), 460),
        ]
        for (id, title, w) in cols {
            let c = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(id))
            c.title = title; c.width = w
            table.addTableColumn(c)
        }
        table.allowsMultipleSelection = true
        table.usesAlternatingRowBackgroundColors = true
        table.dataSource = self
        table.delegate = self
        table.onDelete = { [weak self] in self?.deleteSelected() }     // ⌫ 删除选中
        table.onSpace = { [weak self] in self?.togglePreview() }       // 空格预览
        table.onEscape = { [weak self] in
            guard let self = self else { return false }
            if self.previewShown { self.closePreview(); return true }
            // 没有预览时，Esc 清空搜索框并重新搜索
            guard !self.searchField.stringValue.isEmpty else { return false }
            self.searchField.stringValue = ""
            self.doSearch()
            return true
        }
        let header = SortHeaderView(frame: table.headerView?.frame ?? NSRect(x: 0, y: 0, width: 0, height: 28))
        header.onClick = { [weak self] i in
            guard let self = self, i < self.table.tableColumns.count else { return }
            self.tableView(self.table, didClick: self.table.tableColumns[i])
        }
        table.headerView = header
        let scroll = NSScrollView(frame: NSRect(x: 16, y: 48, width: 928, height: 452))
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.autoresizingMask = [.width, .height]
        content.addSubview(scroll)

        // 备份、重启都是独立的操作按钮：删除时不再自动备份或重启
        backupBtn.target = self
        backupBtn.action = #selector(backupNow)
        backupBtn.bezelStyle = .rounded
        saveProgressBtn.target = self
        saveProgressBtn.action = #selector(saveProgress)
        saveProgressBtn.bezelStyle = .rounded
        saveProgressBtn.frame = NSRect(x: 16, y: 8, width: 110, height: 30)
        saveProgressBtn.autoresizingMask = [.maxXMargin, .maxYMargin]
        content.addSubview(saveProgressBtn)

        loadProgressBtn.target = self
        loadProgressBtn.action = #selector(loadProgress)
        loadProgressBtn.bezelStyle = .rounded
        loadProgressBtn.frame = NSRect(x: 136, y: 8, width: 110, height: 30)
        loadProgressBtn.autoresizingMask = [.maxXMargin, .maxYMargin]
        content.addSubview(loadProgressBtn)

        backupBtn.frame = NSRect(x: 256, y: 8, width: 180, height: 30)
        backupBtn.autoresizingMask = [.maxXMargin, .maxYMargin]
        content.addSubview(backupBtn)

        restartBtn.target = self
        restartBtn.action = #selector(restartMessages)
        restartBtn.bezelStyle = .rounded
        restartBtn.frame = NSRect(x: 446, y: 8, width: 190, height: 30)
        restartBtn.autoresizingMask = [.maxXMargin, .maxYMargin]
        content.addSubview(restartBtn)

        // 底栏状态文字已取消显示（status 仍保留，仅作内部状态，不加入界面）

        keepBtn.target = self
        keepBtn.action = #selector(toggleKeep)
        // 右下角两个按钮：等宽、靠右对齐（右边缘与列表对齐，距窗口右侧 16）
        keepBtn.bezelStyle = .rounded
        keepBtn.frame = NSRect(x: 634, y: 8, width: 150, height: 30)
        keepBtn.autoresizingMask = [.minXMargin, .maxYMargin]
        content.addSubview(keepBtn)

        let delSel = NSButton(title: L10n.t("删除选中（⌫）", "Delete (⌫)"), target: self, action: #selector(deleteSelected))
        delSel.bezelStyle = .rounded
        delSel.bezelColor = .systemRed
        delSel.frame = NSRect(x: 794, y: 8, width: 150, height: 30)
        delSel.autoresizingMask = [.minXMargin, .maxYMargin]
        content.addSubview(delSel)
        delSelBtn = delSel

        // 子视图都是按 960×600 摆放的，等它们建好后再放大窗口，由 autoresizingMask 自动撑开。
        // 首次运行用较大的默认尺寸；之后记住用户调整过的位置和大小。
        window.contentMinSize = NSSize(width: 960, height: 520)     // 界面最小尺寸，再小控件会挤在一起
        let autosaveName = "SMSCleanerMainWindow"
        if UserDefaults.standard.object(forKey: "NSWindow Frame " + autosaveName) == nil {
            window.setContentSize(NSSize(width: 1240, height: 780))
            window.center()
        }
        window.setFrameAutosaveName(autosaveName)

        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if hasFullDiskAccess() {
            runSearch(keyword: "", userInitiated: false)   // 默认展示待处理
        } else {
            status.stringValue = L10n.t("缺少“完全磁盘访问权限”，无法读取信息数据库", "Full Disk Access is required to read the Messages database")
            showPermissionAlert()
        }
    }

    /// 完全磁盘访问权限无法由程序直接弹窗申请，只能引导用户到系统设置里打开
    func showPermissionAlert() {
        let a = NSAlert()
        a.alertStyle = .warning
        a.messageText = L10n.t("需要“完全磁盘访问权限”", "Full Disk Access Required")
        a.informativeText = L10n.t(
            """
            读取和修改“信息”的数据库（~/Library/Messages/chat.db）需要此权限。

            1. 点“打开系统设置”，进入 隐私与安全性 > 完全磁盘访问权限
            2. 点 “+” 添加本应用（可点“在 Finder 中显示本应用”后拖进去），并打开开关
            3. 完全退出并重新打开本应用（权限只对新启动的进程生效）
            """,
            """
            Full Disk Access is required to read and modify the Messages database (~/Library/Messages/chat.db).

            1. Click "Open System Settings" and go to Privacy & Security > Full Disk Access
            2. Click "+" to add this app (or click "Reveal in Finder" and drag it in), then enable it
            3. Quit and relaunch this app for the permission to take effect
            """
        )
        a.addButton(withTitle: L10n.t("打开系统设置", "Open System Settings"))
        a.addButton(withTitle: L10n.t("在 Finder 中显示本应用", "Reveal in Finder"))
        a.addButton(withTitle: L10n.t("稍后", "Later"))
        switch a.runModal() {
        case .alertFirstButtonReturn:
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
                NSWorkspace.shared.open(url)
            }
        case .alertSecondButtonReturn:
            NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
        default:
            break
        }
    }

    /// 没有主菜单时 ⌘A / ⌘C / ⌘V / ⌘Q 都不会生效，所以手动建一个
    func setupMenu() {
        let main = NSMenu()

        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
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
        let find = NSMenuItem(title: L10n.t("搜索", "Find"), action: #selector(focusSearch), keyEquivalent: "f")
        find.target = self
        edit.addItem(find)
        edit.addItem(.separator())
        let selAll = NSMenuItem(title: L10n.t("全选结果", "Select All Results"), action: #selector(selectAllResults), keyEquivalent: "a")
        selAll.keyEquivalentModifierMask = [.command, .option]
        selAll.target = self
        edit.addItem(selAll)
        let del = NSMenuItem(title: L10n.t("删除选中", "Delete Selected"), action: #selector(deleteSelected), keyEquivalent: "\u{8}")  // ⌘⌫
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

    /// 立即备份 chat.db（含 -wal / -shm）到下载
    /// 把当前进度（保留列表）写成 plist 放到下载，同时刷新偏好设置文件
    @objc func saveProgress() {
        saveKept()
        prefs.synchronize()
        let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss"
        let path = NSHomeDirectory() + "/Downloads/SMSCleaner-progress-" + f.string(from: Date()) + ".plist"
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

    /// 从“保存进度”生成的 plist 载入保留列表（与当前列表合并，只保留库里仍存在的消息）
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
        saveKept()
        applyFilter()
        showToast(L10n.t("已载入 \(keys.count) 条，已保留 \(before) → \(kept.count)", "Loaded \(keys.count) items; kept \(before) → \(kept.count)"), duration: 3.5)
    }

    @objc func backupNow() {
        backupBtn.isEnabled = false
        status.stringValue = L10n.t("备份中…", "Backing up…")
        DispatchQueue.global(qos: .userInitiated).async {
            let r = Result<String, Error>(catching: { try backupDB() })
            DispatchQueue.main.async {
                self.backupBtn.isEnabled = true
                switch r {
                case .success(let dir):
                    self.applyFilter()
                    let name = (dir as NSString).lastPathComponent
                    self.showToast(L10n.t("已备份到下载：\(name)", "Backed up to Downloads: \(name)"), duration: 4)
                case .failure(let e):
                    self.applyFilter()
                    if !hasFullDiskAccess() { self.showPermissionAlert() }
                    else { self.alert(L10n.t("备份失败", "Backup Failed"), (e as? ToolError)?.msg ?? "\(e)") }
                }
            }
        }
    }

    /// 退出“信息”，重启 imagent，再重新打开“信息”（让写入的“最近删除”记录被重新加载并同步）
    @objc func restartMessages() {
        restartBtn.isEnabled = false
        status.stringValue = L10n.t("正在退出信息…", "Quitting Messages…")
        quitMessages()
        status.stringValue = L10n.t("重启 imagent…", "Restarting imagent…")
        DispatchQueue.global(qos: .userInitiated).async {
            runTool("/usr/bin/killall", ["imagent"])
            Thread.sleep(forTimeInterval: 2)
            DispatchQueue.main.async {
                relaunchMessages()
                self.restartBtn.isEnabled = true
                self.applyFilter()
                self.showToast(L10n.t("已重启 imagent 并重新打开“信息”", "Restarted imagent and relaunched Messages"))
            }
        }
    }

    @objc func focusSearch() {
        window.makeFirstResponder(searchField)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { true }

    // 数据源
    func numberOfRows(in tableView: NSTableView) -> Int { results.count }

    func tableView(_ tv: NSTableView, objectValueFor col: NSTableColumn?, row: Int) -> Any? {
        let m = results[row]
        switch col?.identifier.rawValue {
        case "date": return df.string(from: m.date)
        case "chat": return m.chat
        case "who": return m.fromMe ? L10n.t("我", "Me") : m.who
        default: return m.text.replacingOccurrences(of: "\n", with: " ")
        }
    }

    // 动作
    func alert(_ title: String, _ info: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = info
        a.runModal()
    }

    @objc func doSearch() {
        let kw = searchField.stringValue.trimmingCharacters(in: .whitespaces)
        runSearch(keyword: kw, userInitiated: false,
                  scope: scopePopup.indexOfSelectedItem, fuzzy: fuzzyBox.state == .on)
    }

    /// 即时搜索：输入变化后防抖 0.25 秒再搜；输入法组字（拼音未上屏）时不搜
    func controlTextDidChange(_ obj: Notification) {
        if let tv = searchField.currentEditor() as? NSTextView, tv.hasMarkedText() { return }
        debounce?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.doSearch() }
        debounce = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: w)
    }

    /// 回车：立即搜索，并把焦点交给结果列表（方便 ⌘A / ⌫）
    func control(_ control: NSControl, textView: NSTextView, doCommandBy sel: Selector) -> Bool {
        if sel == #selector(NSResponder.insertNewline(_:)) {
            if textView.hasMarkedText() { return false }       // 回车只是确认候选词
            debounce?.cancel()
            doSearch()
            if !results.isEmpty { window.makeFirstResponder(table) }
            return true
        }
        return false
    }

    /// 在输入框里编辑文字时，禁用“删除选中”菜单快捷键，避免 ⌘⌫ 被它抢走
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(deleteSelected) {
            return !(window.firstResponder is NSText) && table.numberOfSelectedRows > 0 && !viewingDeleted
        }
        if item.action == #selector(toggleKeep) { return table.numberOfSelectedRows > 0 }
        return true
    }

    @objc func selectAllResults() {
        window.makeFirstResponder(table)
        table.selectAll(nil)
    }

    var viewingKept: Bool { tabControl.selectedSegment == 1 }
    var viewingDeleted: Bool { tabControl.selectedSegment == 2 }
    /// “保留”视图的数据：当前搜索结果（关键词 / 范围 / 繁简）中属于保留列表的消息
    var keptMessages: [Msg] { allResults.filter { !$0.deleted && kept.contains($0.key) } }
    /// “最近删除”视图的数据：当前搜索结果中已经写入“最近删除”的消息
    var deletedMessages: [Msg] { allResults.filter { $0.deleted } }

    /// 在内存里过滤（不重新查库，切换很快）：
    /// 待处理 = 关键词结果 去掉 保留 / 最近删除；保留 / 最近删除 = 关键词结果 中属于该类的；再叠加号段过滤
    func applyFilter() {
        let source: [Msg]
        switch tabControl.selectedSegment {
        case 1: source = keptMessages
        case 2: source = deletedMessages
        default: source = allResults.filter { !$0.deleted && !kept.contains($0.key) }
        }
        let selected = categoryButtons.enumerated().filter { $0.element.state == .on }.map { $0.offset }
        if selected.isEmpty {
            results = source
        } else {
            results = source.filter { m in
                let info = phoneInfo(m.who.isEmpty ? m.chat : m.who)
                return selected.contains { senderCategories[$0].1(info) }
            }
        }
        sortResults()
        hidePreviewNow()
        table.deselectAll(nil)      // 列表变化后不保留按位置顺延的选中，避免误操作
        table.reloadData()

        var text: String
        if viewingKept || viewingDeleted {
            let name = viewingKept ? L10n.t("保留", "Kept") : L10n.t("最近删除", "Recently Deleted")
            text = currentKeyword.isEmpty
                ? L10n.t("\(name) \(source.count) 条消息", "\(name): \(source.count) messages")
                : L10n.t("\(name)中找到 \(source.count) 条匹配“\(currentKeyword)”的消息", "\(source.count) matches for \"\(currentKeyword)\" in \(name)")
        } else {
            let keptHidden = keptMessages.count
            text = currentKeyword.isEmpty
                ? L10n.t("共 \(source.count) 条消息", "\(source.count) messages")
                : L10n.t("找到 \(source.count) 条匹配“\(currentKeyword)”的消息", "Found \(source.count) matches for \"\(currentKeyword)\"")
            if keptHidden > 0 { text += L10n.t("，另有 \(keptHidden) 条已保留", ", \(keptHidden) kept") }
        }
        if !selected.isEmpty { text += L10n.t("，号段过滤后 \(results.count) 条", ", \(results.count) after filter") }
        status.stringValue = text

        let delCount = deletedMessages.count
        let pendingCount = allResults.filter { !$0.deleted && !kept.contains($0.key) }.count
        for (i, n) in [pendingCount, keptMessages.count, delCount].enumerated() {
            tabCountLabels[i].stringValue = "\(n)"
        }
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
        delSelBtn?.isHidden = viewingDeleted        // 已经在“最近删除”里的消息不需要再删
        updateButtons()
    }

    /// 按钮可用状态：没选中时“保留 / 取消保留 / 撤销删除”和“删除选中”不可用
    func updateButtons() {
        let hasSel = table.numberOfSelectedRows > 0
        keepBtn.isEnabled = hasSel
        delSelBtn?.isEnabled = hasSel
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        updateButtons()
        if previewShown { showPreview() }       // 预览打开时，用方向键切换条目会跟着更新
    }

    // MARK: 空格预览
    let previewText = PreviewTextView()
    let previewSize = NSSize(width: 480, height: 280)
    let previewMargin: CGFloat = 28            // 面板四周留给阴影的空白
    var previewShown = false
    var previewClosing = false
    var previewMonitor: Any?
    var previewCard: NSView?

    /// 预览面板：无边框、不抢键盘焦点（空格 / Esc / 方向键仍由列表处理）
    lazy var previewPanel: NSPanel = {
        let m = previewMargin
        let full = NSSize(width: previewSize.width + m * 2, height: previewSize.height + m * 2)
        let p = PreviewPanel(contentRect: NSRect(origin: .zero, size: full),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        p.level = .floating
        p.hidesOnDeactivate = true
        let root = NSView(frame: NSRect(origin: .zero, size: full))
        // card 承载阴影；effect 负责圆角裁切和毛玻璃背景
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
        previewText.onClose = { [weak self] in self?.closePreview() }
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
        NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification,
                                               object: nil, queue: .main) { [weak self] _ in self?.hidePreviewNow() }
        return p
    }()

    func togglePreview() {
        if previewShown && !previewClosing { closePreview() } else { showPreview() }
    }

    /// 选中行在屏幕上的矩形
    func selectedRowScreenRect(_ row: Int) -> NSRect {
        let r = table.convert(table.rect(ofRow: row), to: nil)
        return window.convertToScreen(r)
    }

    /// 预览卡片的最终位置：在条目下方，放不下就放上方，并限制在屏幕内
    func previewFrame(for rowRect: NSRect) -> NSRect {
        let m = previewMargin
        let vis = (window.screen ?? NSScreen.main)?.visibleFrame ?? rowRect
        var x = rowRect.midX - previewSize.width / 2
        x = min(max(x, vis.minX + 8), vis.maxX - previewSize.width - 8)
        var y = rowRect.minY - 6 - previewSize.height
        if y < vis.minY + 8 { y = min(rowRect.maxY + 6, vis.maxY - previewSize.height - 8) }
        return NSRect(x: x - m, y: y - m, width: previewSize.width + m * 2, height: previewSize.height + m * 2)
    }

    /// 缩放 + 淡入淡出：弹出时从选中条目放大出来，关闭时是其逆过程（同时长、镜像曲线），收回到条目
    func animatePreview(opening: Bool, from rowRect: NSRect, completion: (() -> Void)? = nil) {
        guard let card = previewCard, let layer = card.layer else { completion?(); return }
        // 卡片中心 → 条目中心 的位移（面板固定不动，只变换图层）
        let cardCenter = NSPoint(x: previewPanel.frame.minX + previewMargin + previewSize.width / 2,
                                 y: previewPanel.frame.minY + previewMargin + previewSize.height / 2)
        let k: CGFloat = 0.12
        // 图层变换是绕锚点进行的；这里把锚点位置折算进平移量，不改动 AppKit 管理的锚点 / 位置，
        // 保证首次弹出和之后都从卡片中心缩放到条目中心
        let b = layer.bounds
        let ap = layer.anchorPoint
        let tx = (1 - k) * (b.midX - ap.x * b.width) + (rowRect.midX - cardCenter.x)
        let ty = (1 - k) * (b.midY - ap.y * b.height) + (rowRect.midY - cardCenter.y)
        var small = CATransform3DMakeTranslation(tx, ty, 0)
        small = CATransform3DScale(small, k, k, 1)
        let from = opening ? small : CATransform3DIdentity
        let to = opening ? CATransform3DIdentity : small
        let curve = opening ? CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.2, 1.0)
                            : CAMediaTimingFunction(controlPoints: 0.2, 0.8, 0.2, 1.0)    // 与弹出同一条先快后慢的曲线，方向相反
        let duration: TimeInterval = 0.5

        let anim = CABasicAnimation(keyPath: "transform")
        anim.fromValue = NSValue(caTransform3D: from)
        anim.toValue = NSValue(caTransform3D: to)
        anim.duration = duration
        anim.timingFunction = curve
        layer.transform = to
        layer.add(anim, forKey: "previewScale")

        previewPanel.alphaValue = opening ? 0 : 1
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = duration
            ctx.timingFunction = curve
            previewPanel.animator().alphaValue = opening ? 1 : 0
        }, completionHandler: { completion?() })
    }

    func closePreview() {
        guard previewShown, !previewClosing else { return }
        let row = table.selectedRow
        guard row >= 0 else { hidePreviewNow(); return }
        previewClosing = true
        animatePreview(opening: false, from: selectedRowScreenRect(row)) { [weak self] in
            self?.hidePreviewNow()
        }
    }

    /// 立即关闭（不播放动画）
    func hidePreviewNow() {
        guard previewShown else { return }
        previewShown = false
        previewClosing = false
        previewCard?.layer?.removeAllAnimations()
        previewCard?.layer?.transform = CATransform3DIdentity
        window.removeChildWindow(previewPanel)
        previewPanel.orderOut(nil)
        previewPanel.alphaValue = 1
        if let m = previewMonitor { NSEvent.removeMonitor(m); previewMonitor = nil }
    }

    /// 显示（或更新）当前行的完整内容预览
    func showPreview() {
        let row = table.selectedRow
        guard row >= 0, row < results.count else { hidePreviewNow(); return }
        let m = results[row]
        let head = "\(df.string(from: m.date))    \(m.chat)    \(m.fromMe ? L10n.t("我", "Me") : m.who)\n\n"
        let s = NSMutableAttributedString(string: head, attributes: [
            .font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor.secondaryLabelColor])
        s.append(NSAttributedString(string: m.text, attributes: [
            .font: NSFont.systemFont(ofSize: 14), .foregroundColor: NSColor.labelColor]))
        previewText.textStorage?.setAttributedString(s)
        previewText.scrollToBeginningOfDocument(nil)
        table.scrollRowToVisible(row)
        let rowRect = selectedRowScreenRect(row)
        previewPanel.setFrame(previewFrame(for: rowRect), display: false)
        if previewShown {
            if previewClosing { previewClosing = false; hidePreviewNow() } else { return }   // 仅更新内容与位置
        }
        previewShown = true
        window.addChildWindow(previewPanel, ordered: .above)
        previewPanel.orderFront(nil)
        animatePreview(opening: true, from: rowRect)
        // 点击预览以外的地方时关闭（点击本身照常传递）
        previewMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] e in
            if let self = self, e.window !== self.previewPanel { self.hidePreviewNow() }
            return e
        }
    }

    // MARK: 表头排序：第 1 次升序，第 2 次降序，第 3 次恢复默认（时间从新到旧）
    var sortKey: String?
    var sortAsc = true

    func sortResults() {
        guard let key = sortKey else { return }       // 默认顺序：查询结果本身（时间倒序）
        func value(_ m: Msg) -> String {
            switch key {
            case "chat": return m.chat
            case "who": return m.fromMe ? L10n.t("我", "Me") : m.who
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
            if r == .orderedSame { return a.offset < b.offset }   // 相同时保持原有顺序
            return sortAsc ? r == .orderedAscending : r == .orderedDescending
        }
        results = sorted.map { $0.element }
    }

    func tableView(_ tv: NSTableView, didClick col: NSTableColumn) {
        let id = col.identifier.rawValue
        if sortKey == id {
            // 默认顺序本身就是时间倒序，所以“时间”列的降序与默认无异：升序之后直接回到默认
            if sortAsc && id != "date" { sortAsc = false } else { sortKey = nil; sortAsc = true }
        } else {
            sortKey = id; sortAsc = true
        }
        for c in table.tableColumns { table.setIndicatorImage(nil, in: c) }
        if sortKey != nil {
            let name = sortAsc ? "NSAscendingSortIndicator" : "NSDescendingSortIndicator"
            table.setIndicatorImage(NSImage(named: name), in: col)
        }
        // 排序前后保持选中的是同一批消息
        let keep = Set(table.selectedRowIndexes.map { results[$0].key })
        applyFilter()
        if !keep.isEmpty {
            let idx = IndexSet(results.enumerated().filter { keep.contains($0.element.key) }.map { $0.offset })
            table.selectRowIndexes(idx, byExtendingSelection: false)
        }
    }

    @objc func filterChanged() {
        applyFilter()
    }

    /// 保留选中（待处理）/ 取消保留（保留）/ 撤销删除（最近删除）；快捷键 ⌘E
    // MARK: 撤销 / 重做（⌘Z / ⇧⌘Z）：保留、取消保留、删除、撤销删除都可撤销
    struct UndoStep {
        let title: String
        let undo: () throws -> Void
        let redo: () throws -> Void
    }
    var undoStack: [UndoStep] = []
    var redoStack: [UndoStep] = []

    func pushUndo(_ step: UndoStep) {
        undoStack.append(step)
        if undoStack.count > 50 { undoStack.removeFirst() }
        redoStack.removeAll()
    }

    /// 正在编辑搜索框时，⌘Z / ⇧⌘Z 仍交给输入框自己的撤销
    func editingText() -> UndoManager? {
        guard let ed = window.firstResponder as? NSTextView, ed.isFieldEditor else { return nil }
        return ed.undoManager
    }

    @objc func undoAction() {
        if let um = editingText(), um.canUndo { um.undo(); return }
        guard let step = undoStack.popLast() else { NSSound.beep(); return }
        run(step, forward: false)
    }

    @objc func redoAction() {
        if let um = editingText(), um.canRedo { um.redo(); return }
        guard let step = redoStack.popLast() else { NSSound.beep(); return }
        run(step, forward: true)
    }

    func run(_ step: UndoStep, forward: Bool) {
        do {
            try (forward ? step.redo : step.undo)()
            if forward { undoStack.append(step) } else { redoStack.append(step) }
            saveKept()
            runSearch(keyword: currentKeyword, userInitiated: false, scope: lastScope, fuzzy: lastFuzzy)
            showToast((forward ? L10n.t("已重做：", "Redone: ") : L10n.t("已撤销：", "Undone: ")) + step.title, duration: 2)
        } catch let e as ToolError {
            if e.permission { showPermissionAlert() } else { alert(L10n.t("操作失败", "Action Failed"), e.msg) }
        } catch {
            alert(L10n.t("操作失败", "Action Failed"), "\(error)")
        }
    }

    @objc func toggleKeep() {
        let rows = table.selectedRowIndexes.map { results[$0] }
        guard !rows.isEmpty else {
            alert(L10n.t("未选择", "No Selection"), L10n.t("请先在列表中选中消息。", "Please select one or more messages first."))
            return
        }
        if viewingDeleted { confirmAndRestore(rows); return }
        let keys = Set(rows.map { $0.key })
        if viewingKept {
            let changed = keys.intersection(kept)
            kept.subtract(keys)
            pushUndo(UndoStep(title: L10n.t("取消保留 \(changed.count) 条", "Unkeep \(changed.count)"),
                              undo: { [unowned self] in self.kept.formUnion(changed) },
                              redo: { [unowned self] in self.kept.subtract(changed) }))
        } else {
            let changed = keys.subtracting(kept)
            kept.formUnion(keys)
            pushUndo(UndoStep(title: L10n.t("保留 \(changed.count) 条", "Keep \(changed.count)"),
                              undo: { [unowned self] in self.kept.subtract(changed) },
                              redo: { [unowned self] in self.kept.formUnion(changed) }))
        }
        saveKept()
        applyFilter()
    }

    /// 撤销删除：把选中的消息从“最近删除”里放回去
    func confirmAndRestore(_ msgs: [Msg]) {
        let synced = msgs.filter { $0.syncState != 0 }.count
        let a = NSAlert()
        a.messageText = L10n.t("撤销删除这 \(msgs.count) 条消息？", "Restore \(msgs.count) message(s) from Recently Deleted?")
        var info = L10n.t(
            "会把它们从“最近删除”放回原来的会话。需要先退出“信息”，撤销后点“重启信息”让它重新加载。",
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
        do {
            status.stringValue = L10n.t("写入数据库…", "Writing database…")
            try restoreFromRecentlyDeleted(msgs)
            pushUndo(UndoStep(title: L10n.t("撤销删除 \(msgs.count) 条", "Restore \(msgs.count)"),
                              undo: { try moveToRecentlyDeleted(msgs) },
                              redo: { try restoreFromRecentlyDeleted(msgs) }))
            runSearch(keyword: currentKeyword, userInitiated: false, scope: lastScope, fuzzy: lastFuzzy)
            focusSearchField()
            showToast(L10n.t(
                "已撤销删除 \(msgs.count) 条，已放回“待处理”\n需要时点“重启信息”",
                "Restored \(msgs.count) message(s) to Pending\nClick \"Restart Messages\" when ready"
            ), duration: 3.5)
        } catch let e as ToolError {
            status.stringValue = L10n.t("出错", "Error")
            if e.permission { showPermissionAlert() } else { alert(L10n.t("操作失败", "Action Failed"), e.msg) }
        } catch {
            alert(L10n.t("操作失败", "Action Failed"), "\(error)")
        }
    }

    @objc func clearKeeps() {
        guard !kept.isEmpty else { return }
        let a = NSAlert()
        a.messageText = L10n.t("清空保留列表（\(kept.count) 条）？", "Clear Kept List (\(kept.count) items)?")
        a.informativeText = L10n.t("清空后这些消息会重新参与搜索和删除。", "These messages will reappear in Pending and can be deleted again.")
        a.addButton(withTitle: L10n.t("清空", "Clear"))
        a.addButton(withTitle: L10n.t("取消", "Cancel"))
        guard a.runModal() == .alertFirstButtonReturn else { return }
        kept.removeAll()
        saveKept()
        applyFilter()
    }

    var searchToken = 0

    /// 在后台线程读库（消息很多时不卡界面），关键词为空则返回全部
    /// chat.db（含 -wal）的最近修改时间，用来判断“信息”app 是否改动过数据库
    func dbStamp() -> Date {
        let fm = FileManager.default
        return ["", "-wal"].compactMap {
            (try? fm.attributesOfItem(atPath: dbPath + $0))?[.modificationDate] as? Date
        }.max() ?? .distantPast
    }
    var loadedStamp = Date.distantPast

    /// 回到本工具时，如果数据库在别处（如“信息”app 里删除了消息）被改动过，自动刷新
    func applicationDidBecomeActive(_ n: Notification) {
        guard window != nil, hasFullDiskAccess(), dbStamp() > loadedStamp else { return }
        runSearch(keyword: currentKeyword, userInitiated: false, pruneAll: true)
    }

    /// 已不存在（被删除 / 已进入“最近删除”）的消息，不应再留在保留列表里
    func pruneKept(present: Set<String>) {
        let stale = kept.subtracting(present)
        guard !stale.isEmpty else { return }
        kept.subtract(stale)
        saveKept()
    }

    /// pruneAll: 关键词非空时，额外读一次全部消息，用来清理保留列表中已失效的条目
    func runSearch(keyword kw: String, userInitiated: Bool, scope: Int? = nil, fuzzy: Bool? = nil,
                   pruneAll: Bool = false) {
        searchToken += 1
        let token = searchToken
        let sc = scope ?? lastScope
        let fz = fuzzy ?? lastFuzzy
        lastScope = sc
        lastFuzzy = fz
        loadedStamp = dbStamp()
        status.stringValue = L10n.t("加载中…", "Loading…")
        DispatchQueue.global(qos: .userInitiated).async {
            let r = Result<([Msg], Set<String>?), Error>(catching: {
                let list = try searchMessages(kw, scope: sc, fuzzy: fz, isCancelled: { token != self.searchToken })
                var keys: Set<String>?
                if kw.isEmpty {
                    keys = Set(list.filter { !$0.deleted }.map { $0.key })
                } else if pruneAll {
                    keys = Set(try searchMessages("", scope: 0, fuzzy: false,
                                                  isCancelled: { token != self.searchToken })
                                .filter { !$0.deleted }.map { $0.key })
                }
                return (list, keys)
            })
            DispatchQueue.main.async {
                guard token == self.searchToken else { return }
                switch r {
                case .success(let (list, allKeys)):
                    self.allResults = list
                    self.currentKeyword = kw
                    if let keys = allKeys { self.pruneKept(present: keys) }
                    self.applyFilter()
                    // 搜索后把焦点交给列表，方便直接 ⌘A 全选；⌘F 回到搜索框
                    if userInitiated, !list.isEmpty { self.window.makeFirstResponder(self.table) }
                case .failure(let e):
                    self.status.stringValue = L10n.t("出错", "Error")
                    if let te = e as? ToolError, te.permission {
                        self.showPermissionAlert()
                    } else {
                        self.alert(L10n.t("加载失败", "Load Failed"), (e as? ToolError)?.msg ?? "\(e)")
                    }
                }
            }
        }
    }

    @objc func deleteSelected() {
        let rows = table.selectedRowIndexes.map { results[$0] }
        guard !rows.isEmpty else {
            alert(L10n.t("未选择", "No Selection"), L10n.t("请先在列表中选中要删除的消息。", "Please select messages to delete first."))
            return
        }
        if viewingDeleted { return }          // 已经在“最近删除”里了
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
            // 没有关键词 + 待处理：默认按钮设为“取消”，防止误删所有消息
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
        } else {
            // 选中删除不再提示，直接执行
        }

        do {
            status.stringValue = L10n.t("写入数据库…", "Writing database…")
            try moveToRecentlyDeleted(msgs)
            // 已进入“最近删除”的消息，同时移出保留列表
            let gone = Set(msgs.map { $0.key })
            let wasKept = gone.intersection(kept)
            kept.subtract(gone)
            saveKept()
            pushUndo(UndoStep(title: L10n.t("删除 \(msgs.count) 条", "Delete \(msgs.count)"),
                              undo: { [unowned self] in
                                  try restoreFromRecentlyDeleted(msgs)
                                  self.kept.formUnion(wasKept)
                              },
                              redo: { [unowned self] in
                                  try moveToRecentlyDeleted(msgs)
                                  self.kept.subtract(wasKept)
                              }))
            runSearch(keyword: currentKeyword, userInitiated: false, scope: lastScope, fuzzy: lastFuzzy)
            let tip = L10n.t(
                "已将 \(msgs.count) 条消息移入“最近删除”\n需要同步时点“重启信息”",
                "Moved \(msgs.count) message(s) to Recently Deleted\nClick \"Restart Messages\" to sync"
            )
            focusSearchField()
            showToast(tip, duration: 3.5)
        } catch let e as ToolError {
            status.stringValue = L10n.t("出错", "Error")
            if e.permission { showPermissionAlert() } else { alert(L10n.t("操作失败", "Action Failed"), e.msg) }
        } catch {
            alert(L10n.t("操作失败", "Action Failed"), "\(error)")
        }
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
