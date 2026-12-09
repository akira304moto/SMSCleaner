import Foundation
import SQLite3

// MARK: - SQLite chat.db 读写引擎（支持注入测试路径）

struct DBStamp: Equatable {
    var dbMtime: TimeInterval = 0
    var dbSize: UInt64 = 0
    var walMtime: TimeInterval = 0
    var walSize: UInt64 = 0
    var isEmpty: Bool { dbMtime == 0 && dbSize == 0 && walMtime == 0 && walSize == 0 }
}

final class ChatDatabase {
    static var defaultPath: String {
        if let env = ProcessInfo.processInfo.environment["SMSCLEANER_DB_PATH"], !env.isEmpty {
            return env
        }
        return NSHomeDirectory() + "/Library/Messages/chat.db"
    }

    static let shared = ChatDatabase(path: defaultPath)

    let dbPath: String

    init(path: String) {
        self.dbPath = path
    }

    func hasFullDiskAccess() -> Bool {
        let fd = open(dbPath, O_RDONLY)
        if fd >= 0 { close(fd); return true }
        return errno != EPERM && errno != EACCES
    }

    func currentStamp() -> DBStamp {
        let fm = FileManager.default
        func stat(_ path: String) -> (TimeInterval, UInt64) {
            guard let attrs = try? fm.attributesOfItem(atPath: path) else { return (0, 0) }
            let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
            return (mtime, size)
        }
        let (dm, ds) = stat(dbPath)
        let (wm, ws) = stat(dbPath + "-wal")
        return DBStamp(dbMtime: dm, dbSize: ds, walMtime: wm, walSize: ws)
    }

    @inline(__always)
    private static func appleDate(_ v: Int64) -> Date {
        let secs = abs(v) > 1_000_000_000_000 ? Double(v) / 1e9 : Double(v)
        return Date(timeIntervalSinceReferenceDate: secs)
    }

    @inline(__always)
    private static func appleNow() -> Int64 {
        Int64(Date().timeIntervalSinceReferenceDate * 1e9)
    }

    @inline(__always)
    private static func colText(_ st: OpaquePointer?, _ idx: Int32) -> String {
        guard let p = sqlite3_column_text(st, idx) else { return "" }
        return String(cString: p)
    }

    func openDB(write: Bool) throws -> OpaquePointer {
        var db: OpaquePointer?
        let flags = write ? SQLITE_OPEN_READWRITE : SQLITE_OPEN_READONLY
        let rc = sqlite3_open_v2(dbPath, &db, flags, nil)
        guard rc == SQLITE_OK, let d = db else {
            let m = db.map { String(cString: sqlite3_errmsg($0)) } ?? L10n.t("未知错误", "Unknown error")
            if let d = db { sqlite3_close(d) }
            throw ToolError(
                msg: L10n.t("无法打开 chat.db：\(m)", "Unable to open chat.db: \(m)"),
                permission: !hasFullDiskAccess()
            )
        }
        sqlite3_busy_timeout(d, 5000)
        if write {
            for name in [
                "after_delete_message_plugin", "before_delete_attachment_path",
                "delete_attachment_path", "delete_chat_background_before_deleting_chat",
                "guid_for_chat", "verify_chat"
            ] {
                sqlite3_create_function_v2(d, name, -1, SQLITE_UTF8, nil, { ctx, _, _ in
                    sqlite3_result_null(ctx)
                }, nil, nil, nil)
            }
        }
        return d
    }

    private func hasRecoverableTable(_ db: OpaquePointer) -> Bool {
        var st: OpaquePointer?
        defer { sqlite3_finalize(st) }
        guard sqlite3_prepare_v2(
            db,
            "SELECT 1 FROM sqlite_master WHERE name='chat_recoverable_message_join'",
            -1, &st, nil
        ) == SQLITE_OK else { return false }
        return sqlite3_step(st) == SQLITE_ROW
    }

    func loadAllMessages(isCancelled: () -> Bool = { false }) throws -> [Msg] {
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
               IFNULL(h.id,''), IFNULL(NULLIF(c.display_name,''), IFNULL(c.chat_identifier,'')), IFNULL(m.guid,''),
               CASE WHEN r.message_id IS NULL THEN -1 ELSE IFNULL(r.ck_sync_state, 0) END,
               IFNULL(m.cache_has_attachments, 0),
               CASE WHEN IFNULL(c.display_name,'') != '' THEN 1 ELSE 0 END
        FROM message m
        JOIN chat_message_join cmj ON cmj.message_id = m.ROWID
        JOIN chat c ON c.ROWID = cmj.chat_id
        LEFT JOIN handle h ON h.ROWID = m.handle_id
        LEFT JOIN chat_recoverable_message_join r ON r.message_id = m.ROWID AND r.chat_id = cmj.chat_id
        UNION ALL
        SELECT m.ROWID, r.chat_id, m.date, m.is_from_me, m.text, m.attributedBody,
               IFNULL(h.id,''), IFNULL(NULLIF(c.display_name,''), IFNULL(c.chat_identifier,'')), IFNULL(m.guid,''),
               IFNULL(r.ck_sync_state, 0),
               IFNULL(m.cache_has_attachments, 0),
               CASE WHEN IFNULL(c.display_name,'') != '' THEN 1 ELSE 0 END
        FROM chat_recoverable_message_join r
        JOIN message m ON m.ROWID = r.message_id
        JOIN chat c ON c.ROWID = r.chat_id
        LEFT JOIN handle h ON h.ROWID = m.handle_id
        WHERE NOT EXISTS (SELECT 1 FROM chat_message_join j WHERE j.message_id = r.message_id AND j.chat_id = r.chat_id)
        ORDER BY 3 DESC, 1 DESC
        """
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else {
            let err = String(cString: sqlite3_errmsg(db))
            throw ToolError(msg: L10n.t("查询失败：\(err)", "Query failed: \(err)"))
        }
        defer { sqlite3_finalize(st) }

        var out: [Msg] = []
        out.reserveCapacity(4096)
        var rowCounter = 0

        while true {
            let rc = sqlite3_step(st)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else {
                let err = String(cString: sqlite3_errmsg(db))
                throw ToolError(msg: L10n.t("读取失败：\(err)", "Read failed: \(err)"))
            }
            rowCounter &+= 1
            if (rowCounter & 0xFF) == 0 && isCancelled() {
                throw Cancelled()
            }

            var text = Self.colText(st, 4)
            let onlyPlaceholder = (text == "\u{FFFC}")
            if (text.isEmpty || onlyPlaceholder), let p = sqlite3_column_blob(st, 5) {
                let n = Int(sqlite3_column_bytes(st, 5))
                if let decoded = TypedStreamParser.extractText(bytes: p, count: n), !decoded.isEmpty {
                    text = decoded
                }
            }
            let hasAttachments = sqlite3_column_int(st, 10) != 0
            text = text.replacingOccurrences(of: "\u{FFFC}", with: L10n.t("[附件]", "[Attachment]"))
            if text.isEmpty {
                guard hasAttachments else { continue }
                text = L10n.t("[附件]", "[Attachment]")
            }

            let who = Self.colText(st, 6)
            let chat = Self.colText(st, 7)
            let fromMe = sqlite3_column_int(st, 3) != 0
            let guid = Self.colText(st, 8)
            let sync = Int(sqlite3_column_int(st, 9))
            let isNamedGroup = sqlite3_column_int(st, 11) != 0

            out.append(Msg(
                rowid: sqlite3_column_int64(st, 0),
                chatID: sqlite3_column_int64(st, 1),
                date: Self.appleDate(sqlite3_column_int64(st, 2)),
                fromMe: fromMe,
                who: who,
                chat: chat,
                text: text,
                guid: guid,
                deleted: sync >= 0,
                syncState: sync,
                isNamedGroup: isNamedGroup
            ))
        }
        return out
    }

    static func filterMessages(_ all: [Msg], keyword: String, scope: Int, fuzzy: Bool) -> [Msg] {
        let kw = keyword.trimmingCharacters(in: .whitespaces)
        guard !kw.isEmpty else { return all }

        if fuzzy {
            let needle = foldForFuzzySearch(kw)
            return all.filter { m in
                switch scope {
                case 1: return m.foldedText.contains(needle)
                case 2: return m.foldedChat.contains(needle)
                case 3: return m.foldedDisplayWho.contains(needle) || m.foldedWho.contains(needle)
                default:
                    return m.foldedText.contains(needle)
                        || m.foldedChat.contains(needle)
                        || m.foldedDisplayWho.contains(needle)
                        || m.foldedWho.contains(needle)
                }
            }
        } else {
            return all.filter { m in
                switch scope {
                case 1: return m.text.localizedCaseInsensitiveContains(kw)
                case 2: return m.chat.localizedCaseInsensitiveContains(kw)
                case 3: return m.displayWho.localizedCaseInsensitiveContains(kw) || m.who.localizedCaseInsensitiveContains(kw)
                default:
                    return m.text.localizedCaseInsensitiveContains(kw)
                        || m.chat.localizedCaseInsensitiveContains(kw)
                        || m.displayWho.localizedCaseInsensitiveContains(kw)
                        || m.who.localizedCaseInsensitiveContains(kw)
                }
            }
        }
    }

    private func withWriteTransaction(_ body: (OpaquePointer) throws -> Void) throws {
        let db = try openDB(write: true)
        defer { sqlite3_close(db) }
        guard sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else {
            let err = String(cString: sqlite3_errmsg(db))
            throw ToolError(msg: L10n.t("无法锁定数据库（请先退出“信息”）：\(err)", "Unable to lock database (please quit Messages first): \(err)"))
        }
        do {
            try body(db)
            guard sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK else {
                let err = String(cString: sqlite3_errmsg(db))
                sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
                throw ToolError(msg: L10n.t("提交事务失败，已回滚：\(err)", "Commit failed and rolled back: \(err)"))
            }
            sqlite3_wal_checkpoint_v2(db, nil, SQLITE_CHECKPOINT_PASSIVE, nil, nil)
        } catch {
            sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            throw error
        }
    }

    private func prepare(_ db: OpaquePointer, _ sql: String) throws -> OpaquePointer {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK, let s = st else {
            let m = String(cString: sqlite3_errmsg(db))
            throw ToolError(msg: L10n.t("准备写入失败：\(m)", "Failed to prepare write: \(m)"))
        }
        return s
    }

    private func stepDone(_ db: OpaquePointer, _ st: OpaquePointer) throws {
        if sqlite3_step(st) != SQLITE_DONE {
            let e = String(cString: sqlite3_errmsg(db))
            throw ToolError(msg: L10n.t("写入失败，已回滚：\(e)", "Write failed and rolled back: \(e)"))
        }
    }

    @discardableResult
    func restoreFromRecentlyDeleted(_ msgs: [Msg]) throws -> Int {
        var restored = 0
        try withWriteTransaction { db in
            let relink = "INSERT OR IGNORE INTO chat_message_join (chat_id, message_id, message_date) SELECT ?, ROWID, IFNULL(date, 0) FROM message WHERE ROWID = ?"
            let stRelink = try prepare(db, relink)
            defer { sqlite3_finalize(stRelink) }

            let delRec = "DELETE FROM chat_recoverable_message_join WHERE chat_id = ? AND message_id = ?"
            let stDel = try prepare(db, delRec)
            defer { sqlite3_finalize(stDel) }

            for m in msgs {
                sqlite3_reset(stRelink)
                sqlite3_bind_int64(stRelink, 1, m.chatID)
                sqlite3_bind_int64(stRelink, 2, m.rowid)
                try stepDone(db, stRelink)

                sqlite3_reset(stDel)
                sqlite3_bind_int64(stDel, 1, m.chatID)
                sqlite3_bind_int64(stDel, 2, m.rowid)
                try stepDone(db, stDel)
                restored += Int(sqlite3_changes(db))
            }
        }
        return restored
    }

    func moveToRecentlyDeleted(_ msgs: [Msg]) throws {
        try withWriteTransaction { db in
            let insSQL = "INSERT OR IGNORE INTO chat_recoverable_message_join (chat_id, message_id, delete_date, ck_sync_state) VALUES (?,?,?,0)"
            let stIns = try prepare(db, insSQL)
            defer { sqlite3_finalize(stIns) }

            let unlinkSQL = "DELETE FROM chat_message_join WHERE chat_id = ? AND message_id = ?"
            let stUnlink = try prepare(db, unlinkSQL)
            defer { sqlite3_finalize(stUnlink) }

            let now = Self.appleNow()
            for m in msgs {
                sqlite3_reset(stIns)
                sqlite3_bind_int64(stIns, 1, m.chatID)
                sqlite3_bind_int64(stIns, 2, m.rowid)
                sqlite3_bind_int64(stIns, 3, now)
                try stepDone(db, stIns)

                sqlite3_reset(stUnlink)
                sqlite3_bind_int64(stUnlink, 1, m.chatID)
                sqlite3_bind_int64(stUnlink, 2, m.rowid)
                try stepDone(db, stUnlink)
            }
        }
    }

    /// 使用 SQLite 在线备份 API（sqlite3_backup_init）进行一致性热备份，避免直接拷贝 live WAL 文件导致损坏
    func backupDB(toBaseDirectory baseDir: String = NSHomeDirectory() + "/Downloads") throws -> String {
        let fm = FileManager.default
        let stamp = SharedFormatters.fileTimestamp.string(from: Date())
        var dir = (baseDir as NSString).appendingPathComponent("chat.db-backup-\(stamp)")
        var suffix = 2
        while fm.fileExists(atPath: dir) {
            dir = (baseDir as NSString).appendingPathComponent("chat.db-backup-\(stamp)-\(suffix)")
            suffix += 1
        }
        try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)

        let destPath = (dir as NSString).appendingPathComponent("chat.db")
        let src = try openDB(write: false)
        defer { sqlite3_close(src) }

        var dst: OpaquePointer?
        guard sqlite3_open_v2(destPath, &dst, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK,
              let dstDB = dst else {
            let err = dst.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            if let d = dst { sqlite3_close(d) }
            try? fm.removeItem(atPath: dir)
            throw ToolError(msg: L10n.t("创建备份失败：\(err)", "Failed to create backup: \(err)"))
        }
        defer { sqlite3_close(dstDB) }

        guard let backup = sqlite3_backup_init(dstDB, "main", src, "main") else {
            let err = String(cString: sqlite3_errmsg(dstDB))
            try? fm.removeItem(atPath: dir)
            throw ToolError(msg: L10n.t("初始化在线备份失败：\(err)", "Failed to initialize online backup: \(err)"))
        }

        var rc: Int32
        repeat {
            rc = sqlite3_backup_step(backup, 256)
            if rc == SQLITE_BUSY || rc == SQLITE_LOCKED {
                sqlite3_sleep(50)
            }
        } while rc == SQLITE_OK || rc == SQLITE_BUSY || rc == SQLITE_LOCKED

        sqlite3_backup_finish(backup)
        guard rc == SQLITE_DONE else {
            let err = String(cString: sqlite3_errmsg(dstDB))
            try? fm.removeItem(atPath: dir)
            throw ToolError(msg: L10n.t("在线备份未完成：\(err)", "Online backup incomplete: \(err)"))
        }
        // 将备份库转换为独立 DELETE 日志模式，确保只读工具可直接打开而无需 -wal/-shm
        sqlite3_exec(dstDB, "PRAGMA journal_mode = DELETE", nil, nil, nil)
        return dir
    }
}
