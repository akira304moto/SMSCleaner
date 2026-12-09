import Foundation

// MARK: - 数据模型与共享格式化/号段识别

enum SharedFormatters {
    static let displayDate: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()

    static let fileTimestamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.dateFormat = "yyyyMMdd-HHmmss-SSS"
        return f
    }()
}

struct SenderCategoryFlags: OptionSet {
    let rawValue: UInt8
    static let gw106     = SenderCategoryFlags(rawValue: 1 << 0)
    static let gw95      = SenderCategoryFlags(rawValue: 1 << 1)
    static let carrier   = SenderCategoryFlags(rawValue: 1 << 2)
    static let cn86      = SenderCategoryFlags(rawValue: 1 << 3)
    static let intl      = SenderCategoryFlags(rawValue: 1 << 4)
    static let email     = SenderCategoryFlags(rawValue: 1 << 5)
    static let nonNumber = SenderCategoryFlags(rawValue: 1 << 6)
}

struct PhoneInfo {
    var digits = ""
    var email = false
    var intl = false
    var cn = false
    var nonNumber = false
}

enum PhoneClassifier {
    private static let numberChars = Set("+-() 0123456789")
    private static let carrierPrefixes = ["10086", "10010", "10000", "10001", "10011"]
    // 常见通讯录注入的不可见格式符与特殊空格
    private static let stripScalars: Set<Unicode.Scalar> = [
        "\u{00A0}", "\u{2007}", "\u{202F}", "\u{200B}", "\u{200C}", "\u{200D}",
        "\u{202A}", "\u{202B}", "\u{202C}", "\u{202D}", "\u{202E}",
        "\u{2066}", "\u{2067}", "\u{2068}", "\u{2069}", "\u{FEFF}"
    ]

    static func classify(_ raw: String) -> PhoneInfo {
        var cleanedScalars = String.UnicodeScalarView()
        cleanedScalars.reserveCapacity(raw.unicodeScalars.count)
        for sc in raw.unicodeScalars where !stripScalars.contains(sc) {
            cleanedScalars.append(sc)
        }
        let s = String(cleanedScalars).trimmingCharacters(in: .whitespacesAndNewlines)
        var info = PhoneInfo()
        guard !s.isEmpty else { return info }
        if s.contains("@") { info.email = true; return info }
        if s.contains(where: { !numberChars.contains($0) }) {
            info.nonNumber = true
            return info
        }
        var digits = String(s.filter { $0.isASCII && $0.isNumber })
        if digits.isEmpty {
            info.nonNumber = true
            return info
        }
        if s.hasPrefix("+86") {
            digits = String(digits.dropFirst(2))
            info.cn = true
        } else if s.hasPrefix("0086") {
            digits = String(digits.dropFirst(4))
            info.cn = true
        } else if s.hasPrefix("+") || s.hasPrefix("00") {
            info.intl = true
        }
        info.digits = digits
        return info
    }

    static func flags(for info: PhoneInfo) -> SenderCategoryFlags {
        var f: SenderCategoryFlags = []
        if !info.intl && info.digits.hasPrefix("106") { f.insert(.gw106) }
        if !info.intl && info.digits.hasPrefix("95") && (5...8).contains(info.digits.count) { f.insert(.gw95) }
        if !info.intl && carrierPrefixes.contains(where: { info.digits.hasPrefix($0) }) { f.insert(.carrier) }
        if info.cn { f.insert(.cn86) }
        if info.intl { f.insert(.intl) }
        if info.email { f.insert(.email) }
        if info.nonNumber { f.insert(.nonNumber) }
        return f
    }
}

func phoneInfo(_ raw: String) -> PhoneInfo {
    PhoneClassifier.classify(raw)
}

let senderCategories: [(String, SenderCategoryFlags)] = [
    ("106", .gw106),
    ("95", .gw95),
    (L10n.t("运营商", "Carrier"), .carrier),
    ("+86", .cn86),
    (L10n.t("国际", "Intl"), .intl),
    (L10n.t("邮箱", "Email"), .email),
    (L10n.t("非号码", "Non-Num"), .nonNumber),
]

@inline(__always)
func foldForFuzzySearch(_ s: String) -> String {
    if s.utf8.allSatisfy({ $0 < 0x80 }) {
        return s.lowercased()
    }
    return (s.applyingTransform(StringTransform("Hant-Hans"), reverse: false) ?? s).lowercased()
}

final class FuzzyFoldCache {
    var text: String?
    var chat: String?
    var who: String?
    var displayWho: String?
}

struct Msg {
    let rowid: Int64
    let chatID: Int64
    let date: Date
    let fromMe: Bool
    let who: String
    let chat: String
    let text: String
    let guid: String
    var deleted: Bool
    var syncState: Int

    let key: String
    let displayWho: String
    let singleLineText: String
    let categoryFlags: SenderCategoryFlags
    private let foldCache = FuzzyFoldCache()

    var dateString: String { SharedFormatters.displayDate.string(from: date) }

    var foldedText: String {
        if let v = foldCache.text { return v }
        let v = foldForFuzzySearch(text)
        foldCache.text = v
        return v
    }
    var foldedChat: String {
        if let v = foldCache.chat { return v }
        let v = foldForFuzzySearch(chat)
        foldCache.chat = v
        return v
    }
    var foldedWho: String {
        if let v = foldCache.who { return v }
        let v = foldForFuzzySearch(who)
        foldCache.who = v
        return v
    }
    var foldedDisplayWho: String {
        if let v = foldCache.displayWho { return v }
        let v = foldForFuzzySearch(displayWho)
        foldCache.displayWho = v
        return v
    }

    init(
        rowid: Int64,
        chatID: Int64,
        date: Date,
        fromMe: Bool,
        who: String,
        chat: String,
        text: String,
        guid: String,
        deleted: Bool = false,
        syncState: Int = -1,
        isNamedGroup: Bool = false
    ) {
        self.rowid = rowid
        self.chatID = chatID
        self.date = date
        self.fromMe = fromMe
        self.who = who
        self.chat = chat
        self.text = text
        self.guid = guid
        self.deleted = deleted
        self.syncState = syncState

        self.key = guid.isEmpty ? "rowid:\(rowid)" : guid
        let shownWho = fromMe ? L10n.t("我", "Me") : who
        self.displayWho = shownWho
        self.singleLineText = text.replacingOccurrences(of: "\n", with: " ")

        let classifyTarget: String
        if !who.isEmpty {
            classifyTarget = who
        } else if fromMe && isNamedGroup {
            classifyTarget = ""
        } else {
            classifyTarget = chat
        }
        self.categoryFlags = PhoneClassifier.flags(for: PhoneClassifier.classify(classifyTarget))
    }
}

struct ToolError: Error {
    let msg: String
    var permission = false
}

struct Cancelled: Error {}

let prefs: UserDefaults = {
    if let customSuite = ProcessInfo.processInfo.environment["SMSCLEANER_PREFS_SUITE"],
       let suite = UserDefaults(suiteName: customSuite) {
        return suite
    }
    guard let shared = UserDefaults(suiteName: "local.smscleaner.shared") else { return .standard }
    let flag = "migratedFrom." + (Bundle.main.bundleIdentifier ?? ProcessInfo.processInfo.processName)
    if !shared.bool(forKey: flag) {
        let old = UserDefaults.standard
        let merged = Set(shared.stringArray(forKey: "excludedKeys") ?? [])
            .union(old.stringArray(forKey: "excludedKeys") ?? [])
        if !merged.isEmpty { shared.set(Array(merged), forKey: "excludedKeys") }
        shared.set(true, forKey: flag)
    }
    return shared
}()
