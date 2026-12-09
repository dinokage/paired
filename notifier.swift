// A tiny notifier app, one copy per phone app (built by Paired at run time, see appicons.swift). macOS shows a
// notification with the icon and name of the app that posts it, so posting from "WhatsApp" (with WhatsApp's icon)
// makes the notification look like it came from WhatsApp, not Paired.
//
// Launched by Paired with:   post <id> <title> <body> <sound 0|1>   |   remove <id> ...
// Clicking a notification tells Paired (distributed notification) to open that app on the phone.
import AppKit
import UserNotifications

final class Notifier: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    private let pkg = Bundle.main.object(forInfoDictionaryKey: "PairedPackage") as? String ?? ""
    private var quitTimer: DispatchWorkItem?

    func applicationDidFinishLaunching(_ n: Notification) {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let args = Array(CommandLine.arguments.dropFirst())
        quitAfter(30)   // the first time, macOS asks whether this app may notify: give you time to answer
        center.requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in
            DispatchQueue.main.async { self.handle(args) }
        }
    }

    private func handle(_ a: [String]) {
        let center = UNUserNotificationCenter.current()
        switch a.first {
        case "post" where a.count >= 5:
            let c = UNMutableNotificationContent()
            c.title = a[2]
            c.body = a[3]
            c.sound = a[4] == "1" ? .default : nil
            c.userInfo = ["package": pkg]
            center.add(UNNotificationRequest(identifier: a[1], content: c, trigger: nil)) { _ in
                DispatchQueue.main.async { self.quitAfter(8) }
            }
        case "remove":
            center.removeDeliveredNotifications(withIdentifiers: Array(a.dropFirst()))
            quitAfter(1)
        default:
            break   // launched by macOS for a click: see didReceive
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .sound, .list])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler done: @escaping () -> Void) {
        DistributedNotificationCenter.default().postNotificationName(.init("io.github.mr-robot6967.paired.openApp"),
                                                                     object: pkg, userInfo: nil, deliverImmediately: true)
        done()
        quitAfter(1)
    }

    private func quitAfter(_ seconds: Double) {
        quitTimer?.cancel()
        let w = DispatchWorkItem { NSApp.terminate(nil) }
        quitTimer = w
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: w)
    }
}

let app = NSApplication.shared
let delegate = Notifier()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
