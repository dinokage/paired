// The phone's app icons on its notifications. macOS always shows the sending app's own icon (Paired) on the left;
// only apps signed with a paid Apple developer identity may replace it ("communication notifications"). So each
// notification carries the real app's icon as its picture instead. Icons come from the phone once per app (see
// relay/PairedIcon.java) and are kept in Paired's cache folder.
import Foundation
import AppKit
import UserNotifications

enum AppIcons {
    private static let dir: URL = {
        let d = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("io.github.mr-robot6967.paired/AppIcons", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()
    private static var missing = Set<String>()     // apps without an icon (asked once per run)
    private static let lock = NSLock()

    private static func file(_ pkg: String) -> URL? {
        guard pkg.range(of: "^[A-Za-z0-9_.]+$", options: .regularExpression) != nil else { return nil }   // a package name, nothing else
        return dir.appendingPathComponent(pkg + ".png")
    }

    // The app's name as the phone shows it, once fetched.
    static func name(_ pkg: String) -> String? {
        guard let f = file(pkg)?.deletingPathExtension().appendingPathExtension("name"),
              let s = try? String(contentsOf: f, encoding: .utf8) else { return nil }
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : String(t.prefix(40))
    }
    private static func hasName(_ pkg: String) -> Bool {
        guard let f = file(pkg)?.deletingPathExtension().appendingPathExtension("name") else { return true }
        return FileManager.default.fileExists(atPath: f.path)
    }

    static func cached(_ pkg: String) -> URL? {
        guard let f = file(pkg), FileManager.default.fileExists(atPath: f.path) else { return nil }
        return f
    }

    // Fetch icons Paired doesn't have yet (one quick run on the phone for all of them).
    static func fetch(_ packages: [String], serial: String) {
        lock.lock()
        let need = Array(Set(packages.filter { (cached($0) == nil || !hasName($0)) && !missing.contains($0) && file($0) != nil })).sorted()
        lock.unlock()
        guard !need.isEmpty, Session.ensureHelpers(serial) else { return }
        let out = Session.adb(["-s", serial, "shell", "CLASSPATH=\(Session.helpersPath) app_process / PairedIcon 512 " + need.joined(separator: " ")], timeout: 20)
        for line in out.split(separator: "\n") {
            let parts = line.split(separator: " ")
            guard parts.count >= 2, let f = file(String(parts[0])) else { continue }
            // "pkg <png base64> <name base64>"; older helpers send no name. Every app gets a .name file (maybe empty)
            // so it is asked only once.
            let label = parts.count >= 3 ? Data(base64Encoded: String(parts[2]).trimmingCharacters(in: .whitespaces))
                .flatMap { String(data: $0, encoding: .utf8) } ?? "" : ""
            let clean = String(label.filter { !$0.isNewline && $0 != "\u{0}" }.prefix(40))
            try? clean.write(to: f.deletingPathExtension().appendingPathExtension("name"), atomically: true, encoding: .utf8)
            if parts[1] != "-", let png = Data(base64Encoded: String(parts[1]).trimmingCharacters(in: .whitespaces)), png.count > 100 {
                try? png.write(to: f, options: .atomic)
            } else {
                lock.lock(); missing.insert(String(parts[0])); lock.unlock()
            }
        }
    }

    // A copy for the notification (macOS moves attachment files into its own store).
    static func attachment(_ pkg: String) -> UNNotificationAttachment? {
        guard let icon = cached(pkg) else { return nil }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("paired-icon-\(UUID().uuidString).png")
        guard (try? FileManager.default.copyItem(at: icon, to: tmp)) != nil else { return nil }
        return try? UNNotificationAttachment(identifier: "icon", url: tmp, options: nil)
    }
}

// One small notifier app per phone app, named after it and using its icon, so its notifications show that app's
// logo and name instead of Paired's (macOS always uses the posting app's own icon). Built from the template in
// Paired.app/Contents/Resources/PairedNotifier, kept in Application Support.
enum Notifiers {
    static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: "appNotifiers") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "appNotifiers") }
    }
    private static let root: URL = {
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("io.github.mr-robot6967.paired/Notifiers", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()
    private static var template: String? { Bundle.main.path(forResource: "PairedNotifier", ofType: nil) }
    private static let lock = NSLock()

    // The notifier for this app, built (or rebuilt after a Paired update) if needed. nil: no icon yet, or it failed.
    static func bundle(_ pkg: String, name: String) -> URL? {
        guard enabled, let template, let icon = AppIcons.cached(pkg),
              pkg.range(of: "^[A-Za-z0-9_.]+$", options: .regularExpression) != nil else { return nil }
        lock.lock(); defer { lock.unlock() }
        let app = root.appendingPathComponent(pkg + ".app")
        let stamp = app.appendingPathComponent("Contents/Resources/template.md5")
        let sum = Session.md5(template) + "|" + name
        if (try? String(contentsOf: stamp, encoding: .utf8)) == sum { return app }

        let fm = FileManager.default
        try? fm.removeItem(at: app)
        let macos = app.appendingPathComponent("Contents/MacOS"), res = app.appendingPathComponent("Contents/Resources")
        do {
            try fm.createDirectory(at: macos, withIntermediateDirectories: true)
            try fm.createDirectory(at: res, withIntermediateDirectories: true)
            try fm.copyItem(atPath: template, toPath: macos.appendingPathComponent("PairedNotifier").path)
        } catch { return nil }
        let id = "io.github.mr-robot6967.paired.app." + pkg.replacingOccurrences(of: "_", with: "-")
        let plist: [String: Any] = [
            "CFBundleIdentifier": id, "CFBundleName": name, "CFBundleDisplayName": name,
            "CFBundleExecutable": "PairedNotifier", "CFBundlePackageType": "APPL", "CFBundleIconFile": "AppIcon",
            "CFBundleShortVersionString": "1.0", "CFBundleVersion": "1", "LSUIElement": true,
            "LSMinimumSystemVersion": "12.0", "PairedPackage": pkg, "NSHighResolutionCapable": true,
        ]
        (plist as NSDictionary).write(to: app.appendingPathComponent("Contents/Info.plist"), atomically: true)
        guard run("/usr/bin/sips", ["-s", "format", "icns", icon.path, "--out", res.appendingPathComponent("AppIcon.icns").path]) == 0 else { return nil }
        let identity = run("/usr/bin/security", ["find-certificate", "-c", "Paired Code Signing"]) == 0 ? "Paired Code Signing" : "-"
        guard run("/usr/bin/codesign", ["--force", "-s", identity, "--identifier", id, app.path]) == 0 else { return nil }
        _ = run("/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister", ["-f", app.path])
        try? sum.write(to: stamp, atomically: true, encoding: .utf8)
        return app
    }

    static func post(_ app: URL, id: String, title: String, body: String, sound: Bool) {
        launch(app, ["post", id, title, body, sound ? "1" : "0"])
    }

    static func remove(_ ids: [String], pkg: String) {
        let app = root.appendingPathComponent(pkg + ".app")
        guard !ids.isEmpty, FileManager.default.fileExists(atPath: app.path) else { return }
        launch(app, ["remove"] + ids)
    }

    private static func launch(_ app: URL, _ args: [String]) {
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.arguments = args
        cfg.activates = false
        cfg.createsNewApplicationInstance = true
        cfg.addsToRecentItems = false
        NSWorkspace.shared.openApplication(at: app, configuration: cfg) { _, err in
            if let err { clog("notifier for \(app.deletingPathExtension().lastPathComponent): \(err.localizedDescription)") }
        }
    }

    @discardableResult private static func run(_ tool: String, _ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return -1 }
        p.waitUntilExit()
        return p.terminationStatus
    }
}
