import Cocoa

// MARK: - 系统进程与消息应用控制

enum SystemActions {
    static let messagesBundle = "com.apple.MobileSMS"

    static func runTool(_ path: String, _ args: [String]) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        if (try? p.run()) != nil {
            p.waitUntilExit()
        }
    }

    static func quitMessagesSync() {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: messagesBundle)
        apps.forEach { $0.terminate() }
        for _ in 0..<50 where apps.contains(where: { !$0.isTerminated }) {
            Thread.sleep(forTimeInterval: 0.1)
        }
    }

    static func relaunchMessages() {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: messagesBundle) {
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = false
            NSWorkspace.shared.openApplication(at: url, configuration: cfg)
        }
    }
}
