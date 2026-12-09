// The phone's app icons on its notifications. macOS always shows the sending app's own icon (Paired) on the left;
// only apps signed with a paid Apple developer identity may replace it ("communication notifications"). So each
// notification carries the real app's icon as its picture instead. Icons come from the phone once per app (see
// relay/PairedIcon.java) and are kept in Paired's cache folder.
import Foundation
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

    static func cached(_ pkg: String) -> URL? {
        guard let f = file(pkg), FileManager.default.fileExists(atPath: f.path) else { return nil }
        return f
    }

    // Fetch icons Paired doesn't have yet (one quick run on the phone for all of them).
    static func fetch(_ packages: [String], serial: String) {
        lock.lock()
        let need = Array(Set(packages.filter { cached($0) == nil && !missing.contains($0) && file($0) != nil })).sorted()
        lock.unlock()
        guard !need.isEmpty, Session.ensureHelpers(serial) else { return }
        let out = Session.adb(["-s", serial, "shell", "CLASSPATH=\(Session.helpersPath) app_process / PairedIcon 128 " + need.joined(separator: " ")], timeout: 20)
        for line in out.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 1)
            guard parts.count == 2, let f = file(String(parts[0])) else { continue }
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
