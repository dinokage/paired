// Updates from GitHub Releases: checks at launch and every 6 hours (or on demand), shows a dot on the menu bar
// icon and a notification when a newer version is out, and installs it in one click.
//
// Only talks to api.github.com and GitHub's download servers, sends nothing but a "Paired/<version>" user agent,
// and installs only if the DMG matches the SHA-256 in the release notes and contains this same app (bundle id).
import Foundation
import AppKit
import CryptoKit
import UserNotifications

final class Updater {
    static let repo = "mr-robot6967/paired"

    struct Release { let version: String; let dmg: URL; let sha256: String?; let page: URL }
    private(set) var available: Release?
    private(set) var installing = false
    var onChange: (() -> Void)?
    var notify: ((_ title: String, _ body: String, _ id: String) -> Void)?

    var current: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0" }
    var automatic: Bool {
        get { UserDefaults.standard.object(forKey: "autoUpdateCheck") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "autoUpdateCheck"); if newValue { check() } }
    }
    private var timer: DispatchSourceTimer?

    func start() {
        let t = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
        t.schedule(deadline: .now() + 20, repeating: 6 * 3600, leeway: .seconds(600))   // after launch settles, then every 6 h
        t.setEventHandler { [weak self] in if self?.automatic == true { self?.check() } }
        // Test hook: check now and install whatever is newer, without waiting for a click.
        if CommandLine.arguments.contains("--update-test") {
            onChange = { [weak self] in if self?.available != nil && self?.installing == false { self?.install() } }
            check()
        }
        t.resume()
        timer = t
    }

    // userInitiated: say so even when there's nothing new (or the check failed).
    func check(userInitiated: Bool = false) {
        var req = URLRequest(url: URL(string: "https://api.github.com/repos/\(Updater.repo)/releases/latest")!)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("Paired/\(current)", forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 20
        URLSession.shared.dataTask(with: req) { [weak self] data, _, error in
            guard let self else { return }
            guard error == nil, let data, let release = Updater.parse(data) else {
                if userInitiated { DispatchQueue.main.async { self.alert("Couldn't check for updates", "Check your internet connection and try again.") } }
                return
            }
            let newer = Updater.isNewer(release.version, than: self.current)
            DispatchQueue.main.async {
                let was = self.available?.version
                self.available = newer ? release : nil
                if self.available?.version != was { self.onChange?() }
                if newer {
                    // One notification per version.
                    let key = "notifiedUpdate"
                    if UserDefaults.standard.string(forKey: key) != release.version || userInitiated {
                        UserDefaults.standard.set(release.version, forKey: key)
                        self.notify?("Paired \(release.version) is available", "Click Update Now to install it. You have \(self.current).", "update-\(release.version)")
                    }
                } else if userInitiated {
                    self.alert("Paired is up to date", "You have the latest version, \(self.current).")
                }
            }
        }.resume()
    }

    static func parse(_ data: Data) -> Release? {
        guard let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (j["draft"] as? Bool) != true, (j["prerelease"] as? Bool) != true,
              let tag = j["tag_name"] as? String,
              let page = (j["html_url"] as? String).flatMap(URL.init(string:)),
              let assets = j["assets"] as? [[String: Any]],
              let dmg = assets.compactMap({ ($0["browser_download_url"] as? String).flatMap(URL.init(string:)) })
                  .first(where: { $0.pathExtension == "dmg" && $0.host == "github.com" && $0.path.hasPrefix("/\(repo)/releases/download/") })
        else { return nil }
        let body = j["body"] as? String ?? ""
        // "SHA-256: `9579b26b…`" in the release notes.
        let sha = body.range(of: "[0-9a-f]{64}", options: .regularExpression).map { String(body[$0]) }
        let version = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
        return Release(version: version, dmg: dmg, sha256: sha, page: page)
    }

    static func isNewer(_ a: String, than b: String) -> Bool {
        let x = a.split(separator: ".").map { Int($0) ?? 0 }, y = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0 ..< max(x.count, y.count) {
            let p = i < x.count ? x[i] : 0, q = i < y.count ? y[i] : 0
            if p != q { return p > q }
        }
        return false
    }

    // Download, verify, swap the app in place, relaunch.
    func install() {
        guard let r = available, !installing else { return }
        guard let expected = r.sha256 else {
            alert("Can't verify this update", "The release has no checksum, so Paired won't install it automatically. You can download it from GitHub.")
            NSWorkspace.shared.open(r.page); return
        }
        installing = true; onChange?()
        var req = URLRequest(url: r.dmg)
        req.setValue("Paired/\(current)", forHTTPHeaderField: "User-Agent")
        URLSession.shared.downloadTask(with: req) { [weak self] file, _, error in
            guard let self else { return }
            do {
                guard let file, error == nil else { throw Fail("The download didn't finish.") }
                let data = try Data(contentsOf: file, options: .mappedIfSafe)
                let sum = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                guard sum == expected else { throw Fail("The download didn't match the release's checksum, so it wasn't installed.") }
                try self.swap(dmg: file)
            } catch {
                DispatchQueue.main.async {
                    self.installing = false; self.onChange?()
                    self.alert("Update not installed", (error as? Fail)?.message ?? error.localizedDescription)
                }
            }
        }.resume()
    }

    private struct Fail: Error { let message: String; init(_ m: String) { message = m } }

    private func swap(dmg: URL) throws {
        let fm = FileManager.default
        let mount = fm.temporaryDirectory.appendingPathComponent("paired-update-\(UUID().uuidString)")
        try fm.createDirectory(at: mount, withIntermediateDirectories: true)
        guard run("/usr/bin/hdiutil", ["attach", "-nobrowse", "-readonly", "-noautoopen", "-mountpoint", mount.path, dmg.path]) == 0 else {
            throw Fail("The update couldn't be opened.")
        }
        defer { _ = run("/usr/bin/hdiutil", ["detach", "-force", mount.path]) }
        let newApp = mount.appendingPathComponent("Paired.app")
        let id = Bundle(url: newApp)?.bundleIdentifier
        guard id != nil, id == Bundle.main.bundleIdentifier else { throw Fail("The update doesn't contain Paired.") }

        // Copy next to the running app, then swap after we quit and reopen.
        let here = URL(fileURLWithPath: Bundle.main.bundlePath)
        let staged = here.deletingLastPathComponent().appendingPathComponent(".Paired-update.app")
        try? fm.removeItem(at: staged)
        guard run("/usr/bin/ditto", [newApp.path, staged.path]) == 0 else {
            throw Fail("Paired couldn't write to \(here.deletingLastPathComponent().path).")
        }
        let pid = ProcessInfo.processInfo.processIdentifier
        let script = """
        while kill -0 \(pid) 2>/dev/null; do sleep 0.2; done
        rm -rf "\(here.path)" && mv "\(staged.path)" "\(here.path)" && open "\(here.path)"
        """
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", script]
        try p.run()
        DispatchQueue.main.async { NSApp.terminate(nil) }
    }

    @discardableResult private func run(_ tool: String, _ args: [String]) -> Int32 {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return -1 }
        p.waitUntilExit()
        return p.terminationStatus
    }

    private func alert(_ title: String, _ text: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = text
        NSApp.activate(ignoringOtherApps: true)
        a.runModal()
    }
}
