// Companion: the "iPhone and Mac together" features. Runs in the menu bar even when the
// mirror window is closed: phone notifications and calls on the Mac, battery, photos,
// sending files, Find My, open at login. Everything goes over adb (USB or Tailscale).
import AppKit
import LocalAuthentication
import SwiftUI
import UserNotifications
import IOBluetooth
import IOKit.ps

func clog(_ m: String) {
    let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Paired-app.log")
    let line = "\(Date()) \(m)\n"
    if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(Data(line.utf8)); try? h.close() }
    else { try? line.write(to: url, atomically: true, encoding: .utf8) }
}

final class Companion: NSObject, UNUserNotificationCenterDelegate, NSMenuDelegate {
    weak var app: App?
    private var statusItem: NSStatusItem!
    private let queue = DispatchQueue(label: "companion")
    private var timer: DispatchSourceTimer?
    private var callTimer: DispatchSourceTimer?
    private var btTimer: DispatchSourceTimer?
    private let btQueue = DispatchQueue(label: "bluetooth")
    private var onBattery = false
    private var btMisses = 0
    // Like Apple's Continuity: only work while the phone is in Bluetooth range of this Mac.
    private(set) var nearby = true
    private var retryNow = true          // look for the phone on the next tick (at start, and when Bluetooth sees it)
    private(set) var btStatus = ""
    var requireBluetooth: Bool {
        get { defaults.object(forKey: "requireBluetooth") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "requireBluetooth") }
    }
    private let callQueue = DispatchQueue(label: "calls")
    private var tickCount = 0
    private var seen = Set<String>()
    private var delivered: [String: [String]] = [:]
    private var notifierPkg: [String: String] = [:]   // Mac notification id -> phone app, for ones its notifier posted   // phone notification key -> Mac notification ids
    private var seeded = false
    private(set) var callState = 0   // 0 idle, 1 ringing, 2 in a call
    private var callConnected = true
    private var inputChecked: String?   // phone known to accept taps and keys from this Mac
    private var toldInputBlocked = false
    private var battery = ""
    private var batteryLevel: Int?
    private var charging = false
    private(set) var serial: String?
    var unlocking = false
    var unlockCancelled = false
    var unlockPrompt: LAContext?   // the Touch ID prompt of the unlock in progress, so locking can close it
    var link: Session?                 // background control link: clipboard + opening apps, no video
    private var linkStarting = false
    private let callAudioQueue = DispatchQueue(label: "callaudio", qos: .userInteractive)
    // Live events: the phone's event log announces every notification posted or removed (an incoming call posts
    // one too), so the Mac reacts at once instead of waiting for the next check.
    private var events: Process?
    private var eventsSerial: String?
    private var eventCheckQueued = false
    private var eventsLive: Bool { events?.isRunning == true }
    var silencePhone: Bool {
        get { UserDefaults.standard.object(forKey: "silencePhone") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "silencePhone") }
    }
    private var nowPlaying: (title: String, playing: Bool)?
    private var photoWatch: String?    // newest camera file when "Take Photo" started
    private var callAudio: Session?
    private var savedCallVolume: String?
    private var markupWatch = 0
    var callAudioOn: Bool {
        get { defaults.object(forKey: "callAudio") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "callAudio") }
    }
    // Phone sound mode: ringer 0 silent, 1 vibrate, 2 ring. zen: 0 off, 1 priority only, 2 total silence, 3 alarms only.
    private var ringer = 2
    private var zen = 0
    private var modeText: String {
        if zen != 0 { return "Do Not Disturb" }
        return ringer == 0 ? "Silent" : ringer == 1 ? "Vibrate" : "Ring"
    }
    private let defaults = UserDefaults.standard

    var notify: Bool {
        get { defaults.object(forKey: "notify") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "notify") }
    }
    var previews: Bool {
        get { defaults.object(forKey: "previews") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "previews") }
    }

    let updater = Updater()

    func start() {
        updater.onChange = { [weak self] in self?.updateStatusIcon() }
        updater.notify = { [weak self] title, body, id in
            self?.post(id: id, title: title, subtitle: "", body: body, category: "update", package: nil, sound: false)
        }
        updater.start()
        DistributedNotificationCenter.default().addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            self?.queue.async { self?.revealHiddenNotifications() }   // same queue as the notification bookkeeping
        }
        // A notification posted by an app's notifier was clicked: open that app on the phone.
        DistributedNotificationCenter.default().addObserver(forName: .init("io.github.mr-robot6967.paired.openApp"),
                                                            object: nil, queue: .main) { [weak self] n in
            if let pkg = n.object as? String { self?.app?.openMirror(app: pkg) }
        }
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.imagePosition = .imageLeading
        statusItem.button?.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        updateStatusIcon()
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let answer = UNNotificationAction(identifier: "answer", title: "Answer", options: [])
        let decline = UNNotificationAction(identifier: "decline", title: "Decline", options: [.destructive])
        center.setNotificationCategories([
            UNNotificationCategory(identifier: "call", actions: [answer, decline], intentIdentifiers: [], options: []),
            UNNotificationCategory(identifier: "app", actions: [], intentIdentifiers: [], options: []),
            UNNotificationCategory(identifier: "control", actions: [], intentIdentifiers: [], options: []),
            UNNotificationCategory(identifier: "update", actions: [UNNotificationAction(identifier: "install", title: "Update Now", options: [])],
                                   intentIdentifiers: [], options: []),
        ])
        center.requestAuthorization(options: [.alert, .sound]) { ok, err in clog("notification permission: \(ok) \(err?.localizedDescription ?? "")") }

        if !defaults.bool(forKey: "handlersSet"), let id = Bundle.main.bundleIdentifier {
            for scheme in ["tel", "sms", "telprompt"] { LSSetDefaultHandlerForURLScheme(scheme as CFString, id as CFString) }
            defaults.set(true, forKey: "handlersSet")
        }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 1, repeating: 3, leeway: .milliseconds(500))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t
        let c = DispatchSource.makeTimerSource(queue: callQueue)
        c.schedule(deadline: .now() + 2, repeating: 1, leeway: .milliseconds(200))
        var callTicks = 0
        c.setEventHandler { [weak self] in
            guard let self, let s = self.serial, self.nearby else { return }
            callTicks += 1
            if self.callState == 0 {
                // With live events a ringing call announces itself; this is only a backup then.
                if self.eventsLive && callTicks % 4 != 0 { return }
                if self.onBattery && callTicks % 2 == 1 { return }   // every 2 s on battery when idle
            }
            self.checkCall(s)
        }
        c.resume()
        callTimer = c
        if CommandLine.arguments.contains("--test-call") {   // preview the call banner without a real call
            // --demo: made-up caller and phone name (for screenshots), shown longer.
            let demo = CommandLine.arguments.contains("--demo")
            let who = demo ? "Asha Rao" : "Test Caller", span = demo ? 8.0 : 5.0
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                self.callPanel.ring(name: who, detail: "mobile · +91 98765 43210",
                                    device: demo ? "My Phone" : (self.app?.model.name ?? ""), sound: false)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1 + span) { self.callPanel.inCall(name: who) }
            DispatchQueue.main.asyncAfter(deadline: .now() + 1 + span * 2) { self.callPanel.dismiss() }
        }
        let b = DispatchSource.makeTimerSource(queue: btQueue)
        b.schedule(deadline: .now(), repeating: 20, leeway: .seconds(5))
        b.setEventHandler { [weak self] in self?.checkBluetooth() }
        b.resume()
        btTimer = b
        callPanel.onAnswer = { [weak self] in self?.answer() }
        callPanel.onDecline = { [weak self] in self?.callPanel.stopRing(); self?.decline() }
        callPanel.onOpen = { [weak self] in self?.app?.openMirror() }
    }

    // MARK: finding the phone

    private func adb(_ args: [String]) -> String { Session.adb(args) }

    private func findPhone() -> String? {
        let lines = adb(["devices"]).split(separator: "\n").dropFirst().map(String.init)
        let ready = lines.filter { $0.hasSuffix("device") }.map { String($0.split(separator: "\t").first ?? "") }
        if !UserDefaults.standard.bool(forKey: "ignoreUSB"), let usb = ready.first(where: { !$0.contains(":") }) { return usb }
        if let tcp = ready.first(where: { $0.contains(":") }) { return tcp }
        // Not connected: try the saved addresses every ~30 s.
        guard tickCount % 3 == 1 || retryNow else { return nil }   // ~every 9 s (odd ticks also run on battery)
        retryNow = false
        let known = DispatchQueue.main.sync { app?.addresses ?? [] }
        let lan = Session.lanPhones().filter { !known.contains($0) }
        let found = lan + Session.tailscalePhones().filter { !known.contains($0) && !lan.contains($0) }
        for ip in known + found {
            if let s = Session.connectVerified(ip, known: known) {
                if found.contains(ip) { DispatchQueue.main.async { self.app?.addresses = [ip] + (self.app?.addresses ?? []) } }
                return s
            }
        }
        return nil
    }

    private func tick() {
        tickCount += 1
        onBattery = Companion.macOnBattery()
        if onBattery && tickCount % 2 == 0 { return }   // every 6 s instead of 3 s on battery
        guard nearby else {
            // First run: learn the phone's name (over USB/Wi-Fi) so Bluetooth can recognise it.
            if (DispatchQueue.main.sync { app?.model.name ?? "Phone" }) == "Phone", let s = findPhone() {
                let n = adb(["-s", s, "shell", "settings", "get", "global", "device_name"])
                if !n.isEmpty && n != "null" {
                    DispatchQueue.main.async { self.app?.model.name = n; UserDefaults.standard.set(n, forKey: "name") }
                    btQueue.async { self.checkBluetooth() }
                }
            }
            if serial != nil { clog("paused: phone not in Bluetooth range") }
            serial = nil
            stopEvents()
            DispatchQueue.main.async { self.dropLink(); self.updateStatusIcon() }
            return
        }
        let before = serial
        serial = findPhone()
        if serial != before {
            clog("phone: \(serial ?? "not connected")")
            inputChecked = nil   // check again: the switch can be turned off, and this may be another phone
            DispatchQueue.main.async { self.app?.model.controlBlocked = false }
            if let s = serial {   // learn the phone's name (used for Bluetooth matching and the menu)
                let n = adb(["-s", s, "shell", "settings", "get", "global", "device_name"])
                if !n.isEmpty && n != "null" {
                    DispatchQueue.main.async { self.app?.model.name = n; UserDefaults.standard.set(n, forKey: "name") }
                }
            }
            DispatchQueue.main.async { self.updateStatusIcon() }
            if before == nil, let s = serial { maybeOpenOnConnect(s) }
        }
        guard let s = serial else {
            DispatchQueue.main.async { self.battery = ""; self.batteryLevel = nil; self.updateStatusIcon() }
            return
        }
        if s != inputChecked && (s != before || tickCount % 5 == 0) { checkControl(s) }
        let modes = adb(["-s", s, "shell", "settings get global mode_ringer; settings get global zen_mode"]).split(separator: "\n")
        if modes.count == 2 {
            let r = Int(modes[0].trimmingCharacters(in: .whitespaces)) ?? 2, z = Int(modes[1].trimmingCharacters(in: .whitespaces)) ?? 0
            if r != ringer || z != zen { clog("phone mode: ringer \(r), dnd \(z)") }
            ringer = r; zen = z
        }
        if notify && (!eventsLive || !seeded || tickCount % 5 == 0) { checkNotifications(s) }   // live events do the rest
        ensureEvents(s)
        if tickCount % (onBattery ? 4 : 2) == 0 { checkMedia(s) }
        let wireless = s.contains(":")
        DispatchQueue.main.async { self.ensureLink(s, wireless: wireless) }
        if tickCount % (onBattery ? 20 : 10) == 1 { checkBattery(s); checkPath(s) }
    }

    // MARK: battery

    private func checkBattery(_ s: String) {
        let out = adb(["-s", s, "shell", "dumpsys", "battery"])
        func field(_ k: String) -> String? {
            out.split(separator: "\n").first { $0.trimmingCharacters(in: .whitespaces).hasPrefix(k + ":") }
                .map { String($0.split(separator: ":", maxSplits: 1)[1]).trimmingCharacters(in: .whitespaces) }
        }
        guard let level = field("level") else { return }
        let charging = field("AC powered") == "true" || field("USB powered") == "true" || field("Wireless powered") == "true"
        let text = "\(level)%"
        let symbol = charging ? "battery.100.bolt" : (Int(level) ?? 100) <= 20 ? "battery.25" : "iphone"
        DispatchQueue.main.async {
            self.battery = charging ? "\(text), charging" : text
            self.batteryLevel = Int(level)
            self.charging = charging
            _ = symbol
            self.updateStatusIcon()
        }
    }

    // MARK: can this Mac control the phone?

    // Without this the mirror shows the phone but ignores every click and key, and answering or declining calls
    // from the Mac does nothing, so say what to switch on. Checked again until it works.
    private func checkControl(_ s: String) {
        guard let blocked = PhoneOutput.inputBlocked(adb(["-s", s, "shell", "input keyevent 0 2>&1; echo done"])) else { return }
        inputChecked = blocked ? nil : s
        DispatchQueue.main.async {
            guard let model = self.app?.model, model.controlBlocked != blocked else { return }
            model.controlBlocked = blocked
            clog(blocked ? "phone blocks input from this Mac" : "phone accepts input from this Mac")
            guard blocked, !self.toldInputBlocked else { return }
            self.toldInputBlocked = true
            self.post(id: "control", title: "Your phone is blocking control", subtitle: "",
                      body: "Clicks and typing won't work yet. Click to see what to switch on.", category: "control", package: nil, sound: false)
        }
    }

    @objc func showControlHelp() {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "Allow control from this Mac"
        a.informativeText = """
        Your phone shows its screen but refuses taps and keys from a computer. On the phone, open Developer options and switch on:

        • Xiaomi, Redmi, POCO: "USB debugging (Security settings)". It may ask you to sign in to a Mi account.
        • OPPO, realme, OnePlus: "Disable permission monitoring".

        Then close and reopen the phone window. If it still ignores clicks, restart the phone and plug it in once.
        """
        a.runModal()
    }

    // MARK: calls

    // Phone calls: ring the Mac with an iPhone-style banner. Checked every second on its own timer.
    let callPanel = CallPanel()
    private var callName = ""
    var lastDialed = ""

    private func ensureEvents(_ s: String) {
        if eventsLive && eventsSerial == s { return }
        stopEvents()
        // A feed left over from an earlier run (as its own command: in the same shell, pkill would match itself).
        _ = adb(["-s", s, "shell", "pkill -f 'logcat -b event[s] -T 1'"])
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: ADB)
        p.arguments = ["-s", s, "shell", "logcat -b events -T 1 | grep --line-buffered -E 'notification_(enqueue|canceled)'"]
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        out.fileHandleForReading.readabilityHandler = { [weak self] h in
            if h.availableData.isEmpty { h.readabilityHandler = nil; return }
            self?.eventArrived(s)
        }
        guard (try? p.run()) != nil else { return }
        events = p; eventsSerial = s
        clog("live events from phone: on")
    }

    // On quit: stop the phone side synchronously (an async cleanup wouldn't get to run).
    func shutdown() {
        guard let p = events, let s = eventsSerial else { return }
        events = nil
        p.terminate()
        _ = Session.adb(["-s", s, "shell", "pkill -f 'logcat -b event[s] -T 1'"], timeout: 3)
    }

    private func stopEvents() {
        guard let p = events else { return }
        events = nil
        if p.isRunning { p.terminate() }
        if let s = eventsSerial { DispatchQueue.global().async { _ = Session.adb(["-s", s, "shell", "pkill -f 'logcat -b event[s] -T 1'"], timeout: 5) } }
    }

    private func eventArrived(_ s: String) {
        callQueue.async { if self.serial == s { self.checkCall(s) } }
        queue.async {
            guard !self.eventCheckQueued else { return }     // a burst of events -> one check
            self.eventCheckQueued = true
            self.queue.asyncAfter(deadline: .now() + 0.15) {
                self.eventCheckQueued = false
                if self.notify, self.serial == s { self.checkNotifications(s) }
            }
        }
    }

    private func checkCall(_ s: String) {
        let out = adb(["-s", s, "shell", "dumpsys telephony.registry | grep -E 'mCallState=|mCallIncomingNumber=|mPreciseCallState='"])
        let (state, incoming) = PhoneOutput.call(out)
        let previous = callState
        callState = state
        // An outgoing call is "in a call" from the moment you dial; show "Calling…" until it's answered.
        let connected = state == 2 ? (PhoneOutput.callConnected(out) ?? true) : true
        let wasConnected = callConnected
        callConnected = connected
        if state == 2, previous == 2, connected != wasConnected {
            let name = callName
            DispatchQueue.main.async { if connected { self.callPanel.inCall(name: name) } }
            if connected { clog("call answered") }
            return
        }
        guard state != previous else { return }
        clog("call state \(previous) -> \(state)")
        let blocked = zen == 2 || zen == 3

        if state == 1 || state == 2 { DispatchQueue.main.async { self.startCallAudio(s) } }
        if state == 2 { checkCallAudioHeard(s) }

        if state == 1 {   // ringing
            let number = incoming
            let contact = contactInfo(s, number)
            let who = contact.name ?? (number.isEmpty ? "Unknown Caller" : Companion.formatNumber(number))
            callName = who
            callDetail = Companion.callDetail(number: number, kind: contact.kind, known: contact.name != nil)
            if blocked { return }
            // Like a Mac with an iPhone: the Mac rings out loud whatever the phone's Ring/Vibrate/Silent switch,
            // and the phone goes quiet so the call happens here.
            if silencePhone { pressKey(25) }   // VOLUME_DOWN while ringing silences the phone's ring and vibration
            let phone = DispatchQueue.main.sync { app?.model.name ?? "your phone" }
            let detail = callDetail
            DispatchQueue.main.async { self.callPanel.ring(name: who, detail: detail, device: phone, sound: true) }
            // The contact photo arrives a moment later (it's fetched from the phone) and fades in.
            if let uri = contact.photo, let img = photo(s, uri) { DispatchQueue.main.async { self.callPanel.update(photo: img) } }
        } else if state == 2 {   // in a call (answered, or dialled from the Mac/phone)
            if previous == 0 {
                var number = lastDialed
                if number.isEmpty {
                    let t = adb(["-s", s, "shell", "dumpsys telecom | grep -m1 -oE 'tel:[+0-9]{5,}'"])
                    number = t.replacingOccurrences(of: "tel:", with: "")
                }
                let contact = contactInfo(s, number)
                callName = contact.name ?? (number.isEmpty ? "Phone Call" : Companion.formatNumber(number))
                callDetail = Companion.callDetail(number: number, kind: contact.kind, known: contact.name != nil)
            }
            let name = callName, detail = callDetail
            let phone = DispatchQueue.main.sync { app?.model.name ?? "" }
            DispatchQueue.main.async {
                guard !blocked else { return }
                if connected { self.callPanel.inCall(name: name) }
                else { self.callPanel.calling(name: name, detail: detail, device: phone) }   // ringing at the other end
            }
        } else {   // call over
            let missed = previous == 1 && !declinedHere   // declining on the Mac isn't a missed call
            declinedHere = false
            let name = callName
            lastDialed = ""
            DispatchQueue.main.async {
                self.callPanel.dismiss()
                self.stopCallAudio()
            }
            if missed && !blocked {
                // From the phone's own Phone app (its icon and name), like the other notifications.
                let dialer = adb(["-s", s, "shell", "cmd role get-role-holders android.app.role.DIALER"])
                    .split(separator: "\n").first.map(String.init)?.trimmingCharacters(in: .whitespaces) ?? ""
                if !dialer.isEmpty, dialer.range(of: "^[A-Za-z0-9_.]+$", options: .regularExpression) != nil {
                    AppIcons.fetch([dialer], serial: s)
                    showNotification(id: UUID().uuidString, pkg: dialer, name: "Phone", title: name, body: "Missed call", sound: false)
                } else {
                    post(id: UUID().uuidString, title: "Missed call", subtitle: name, body: "", category: "app", package: nil, sound: false)
                }
            }
        }
    }

    private var callDetail = ""

    // The caller as saved in the phone's contacts: name, number type ("mobile", "work", a custom label) and photo.
    private func contactInfo(_ s: String, _ number: String) -> (name: String?, kind: String?, photo: String?) {
        let safe = number.filter { "+0123456789".contains($0) }
        guard !safe.isEmpty else { return (nil, nil, nil) }
        let r = adb(["-s", s, "shell", "content", "query", "--uri", "content://com.android.contacts/phone_lookup/\(safe)",
                     "--projection", "display_name:type:label:photo_thumb_uri"])
        guard let row = r.split(separator: "\n").first(where: { $0.hasPrefix("Row:") }).map(String.init) else { return (nil, nil, nil) }
        // "Row: 0 display_name=Asha Rao, type=2, label=NULL, photo_thumb_uri=content://..." (names may contain ", ")
        func field(_ key: String, before next: String?) -> String? {
            guard let a = row.range(of: key + "=") else { return nil }
            let rest = row[a.upperBound...]
            let end = next.flatMap { rest.range(of: ", " + $0 + "=")?.lowerBound } ?? rest.endIndex
            let v = String(rest[..<end]).trimmingCharacters(in: .whitespaces)
            return v.isEmpty || v == "NULL" ? nil : v
        }
        let name = field("display_name", before: "type")
        let type = Int(field("type", before: "label") ?? "")
        let label = field("label", before: "photo_thumb_uri")
        let photo = field("photo_thumb_uri", before: nil)
        let kinds = [1: "home", 2: "mobile", 3: "work", 4: "work fax", 5: "home fax", 6: "pager", 7: "other", 12: "main"]
        let kind = type == 0 ? label?.lowercased() : type.flatMap { kinds[$0] }
        return (name, kind, photo)
    }

    // Contact photo, straight from the phone (binary-safe exec-out).
    private func photo(_ s: String, _ uri: String) -> NSImage? {
        guard uri.hasPrefix("content://") else { return nil }
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: ADB)
        p.arguments = ["-s", s, "exec-out", "content", "read", "--uri", uri]
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return data.count > 100 ? NSImage(data: data) : nil
    }

    // Second line of the banner, like a Mac shows for iPhone calls: "mobile  +91 98765 43210".
    static func callDetail(number: String, kind: String?, known: Bool) -> String {
        guard !number.isEmpty else { return "Incoming Call" }
        if !known { return "Incoming Call" }
        let n = formatNumber(number)
        return [kind, n].compactMap { $0 }.joined(separator: " · ")
    }

    // Readable phone numbers: +91 98765 43210, +1 (555) 123-4567, 98765 43210; anything else grouped in threes.
    static func formatNumber(_ raw: String) -> String {
        let plus = raw.hasPrefix("+")
        let d = raw.filter(\.isNumber)
        if plus && d.hasPrefix("91") && d.count == 12 { let r = Array(d.dropFirst(2)); return "+91 \(String(r[0..<5])) \(String(r[5..<10]))" }
        if plus && d.hasPrefix("1") && d.count == 11 { let r = Array(d.dropFirst()); return "+1 (\(String(r[0..<3]))) \(String(r[3..<6]))-\(String(r[6..<10]))" }
        if !plus && d.count == 10 && !d.hasPrefix("0") { let r = Array(d); return "\(String(r[0..<5])) \(String(r[5..<10]))" }
        if !plus && d.count == 11 && d.hasPrefix("0") { let r = Array(d); return "0\(String(r[1..<6])) \(String(r[6..<11]))" }
        return raw
    }

    func answer() { pressKey(5) }    // KEYCODE_CALL
    private var declinedHere = false
    func decline() { if callState == 1 { declinedHere = true }; pressKey(6) }   // KEYCODE_ENDCALL

    // Send a key to the phone over the already-open link (instant); fall back to adb if the link isn't up.
    private func pressKey(_ code: Int32) {
        let send = { [weak self] in
            guard let self else { return }
            if let l = self.link { l.key(code) }
            else if let s = self.serial { self.queue.async { _ = self.adb(["-s", s, "shell", "input", "keyevent", "\(code)"]) } }
        }
        if Thread.isMainThread { send() } else { DispatchQueue.main.async(execute: send) }
    }

    // MARK: notifications

    private static let skip: Set<String> = ["android", "com.android.systemui", "com.tailscale.ipn", "me.kavishdevar.librepods",
                                             "com.google.android.dialer", "com.android.server.telecom", "com.oplus.battery",
                                             "com.samsung.android.dialer", "com.samsung.android.incallui", "com.android.incallui",
                                             "com.android.dialer", "com.oplus.incallui", "com.coloros.incallui", "com.miui.voip",
                                             "com.coloros.phonemanager", "com.xiaomi.mi_connect_service"]
    private static let names: [String: String] = [
        "com.whatsapp": "WhatsApp", "com.instagram.android": "Instagram", "com.snapchat.android": "Snapchat",
        "com.google.android.gm": "Gmail", "com.google.android.apps.messaging": "Messages", "com.discord": "Discord",
        "com.microsoft.teams": "Teams", "com.linkedin.android": "LinkedIn", "com.microsoft.office.outlook": "Outlook",
        "com.zoho.mail": "Zoho Mail", "in.swiggy.android": "Swiggy", "com.application.zomato.district": "District",
        "com.phonepe.app": "PhonePe", "com.google.android.apps.nbu.paisa.user": "Google Pay", "com.truecaller": "Truecaller",
        "com.spotify.music": "Spotify", "com.reddit.frontpage": "Reddit", "com.android.chrome": "Chrome",
        "com.google.android.youtube": "YouTube", "com.ubercab": "Uber", "com.rapido.passenger": "Rapido",
        "in.amazon.mShop.android.shopping": "Amazon", "com.github.android": "GitHub", "com.openai.chatgpt": "ChatGPT",
        "com.android.shell": "Android", "com.android.vending": "Play Store", "com.miui.securitycenter": "Security",
        "com.google.android.apps.photos": "Google Photos",
        "com.google.android.calendar": "Calendar", "com.google.android.apps.maps": "Maps",
        "com.google.android.apps.tachyon": "Google Meet", "com.google.android.apps.bard": "Gemini",
        "com.hdfcbank.payzapp": "PayZapp", "com.sbi.lotusintouch": "YONO SBI", "com.jio.myjio": "MyJio",
    ]

    static func appName(_ pkg: String) -> String {
        AppIcons.name(pkg) ?? names[pkg] ?? (pkg.split(separator: ".").last.map { $0.prefix(1).uppercased() + $0.dropFirst() } ?? pkg)
    }

    private func checkNotifications(_ s: String) {
        let out = adb(["-s", s, "shell", "dumpsys notification --noredact | grep -E 'NotificationRecord\\(|android\\.title=|android\\.text=|android\\.bigText=|when=|mIntercept='"])
        guard out.contains("NotificationRecord(") else { return }
        var fresh: [(key: String, phoneKey: String, pkg: String, title: String, text: String)] = []
        var live = Set<String>()
        for block in out.components(separatedBy: "NotificationRecord(").dropFirst() {
            let lines = block.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            let head = lines.first ?? ""
            func after(_ tag: String, in line: String) -> String? {
                guard let r = line.range(of: tag) else { return nil }
                return String(line[r.upperBound...].prefix { $0 != " " })
            }
            guard let pkg = after("pkg=", in: head), let key = after("key=", in: head) else { continue }
            if Companion.skip.contains(pkg) { continue }
            if PhoneOutput.isBackgroundNotification(head) { continue }
            let intercepted = lines.contains { $0.trimmingCharacters(in: .whitespaces) == "mIntercept=true" }
            func extra(_ name: String) -> String? {
                for l in lines.prefix(80) {
                    let t = l.trimmingCharacters(in: .whitespaces)
                    guard t.hasPrefix(name + "="), let open = t.firstIndex(of: "(") else { continue }
                    var v = String(t[t.index(after: open)...])
                    if v.hasSuffix(")") { v.removeLast() }
                    return v
                }
                return nil
            }
            let when = lines.prefix(40).first { $0.contains("when=") }.flatMap { after("when=", in: $0) } ?? ""
            let title = extra("android.title") ?? ""
            let text = extra("android.bigText") ?? extra("android.text") ?? ""
            if title.isEmpty && text.isEmpty { continue }
            live.insert(key)
            let id = "\(key)|\(when)|\(text.hashValue)"
            // Still remember it, so switching the mode back doesn't replay old ones.
            if seen.insert(id).inserted && !(zen != 0 && intercepted) { fresh.append((id, key, pkg, title, text)) }
        }
        // Cleared or read on the phone -> remove it from the Mac too, like an iPhone does.
        let gone = delivered.keys.filter { !live.contains($0) }
        if !gone.isEmpty {
            let ids = gone.flatMap { delivered[$0] ?? [] }
            gone.forEach { delivered[$0] = nil }
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids)
            var byApp: [String: [String]] = [:]
            for id in ids { if let pkg = notifierPkg.removeValue(forKey: id) { byApp[pkg, default: []].append(id) } }
            for (pkg, list) in byApp { Notifiers.remove(list, pkg: pkg) }
            clog("cleared \(ids.count) on the Mac (gone from the phone)")
        }
        if !seeded { seeded = true; clog("seeded with \(seen.count) existing notifications"); return }
        if !fresh.isEmpty { clog("new phone notifications: \(fresh.count) (mode \(modeText))") }
        if ringer == 0 || zen == 2 || zen == 3 { return }   // silent: calls only   // don't replay everything already on the phone
        AppIcons.fetch(fresh.prefix(5).map(\.pkg), serial: s)   // first time an app notifies: get its icon
        // Like an iPhone's "Show Previews: When Unlocked": while this Mac is locked, show just the app and
        // "Notification"; the sender and message fill in when you unlock it.
        let macLocked = Companion.macLocked()
        for n in fresh.prefix(5) {
            delivered[n.phoneKey, default: []].append(n.key)
            let name = Companion.appName(n.pkg), sound = ringer == 2 && zen == 0
            let full = (title: n.title, body: previews ? n.text : "New notification")
            let shown = macLocked ? (title: "", body: "Notification") : full
            if macLocked { hiddenUntilUnlock[n.key] = (n.pkg, name, full.title, full.body) }
            showNotification(id: n.key, pkg: n.pkg, name: name, title: shown.title, body: shown.body, sound: sound)
        }
        if seen.count > 2000 { seen.removeAll(); seeded = false }
    }

    // A phone notification on the Mac: through the app's own notifier (its logo and name), else as Paired.
    private func showNotification(id: String, pkg: String, name: String, title: String, body: String, sound: Bool) {
        if let app = Notifiers.bundle(pkg, name: name) {
            notifierPkg[id] = pkg   // on `queue`, like the rest of the notification bookkeeping
            Notifiers.post(app, id: id, title: title, body: body, sound: sound)
            clog("posted '\(name)' as the app")
        } else {
            post(id: id, title: name, subtitle: title, body: body, category: "app", package: pkg, sound: sound)
        }
    }

    // Notifications that arrived while the Mac was locked, with their real text (memory only, never written down).
    private var hiddenUntilUnlock: [String: (pkg: String, name: String, title: String, body: String)] = [:]

    static func macLocked() -> Bool {
        (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
    }

    // The Mac was unlocked: fill in the ones posted while it was locked (same id, so they're replaced in place, silently).
    private func revealHiddenNotifications() {
        let pending = hiddenUntilUnlock
        hiddenUntilUnlock = [:]
        let stillThere = Set(delivered.values.joined())
        for (id, n) in pending where stillThere.contains(id) {
            showNotification(id: id, pkg: n.pkg, name: n.name, title: n.title, body: n.body, sound: false)
        }
        if !pending.isEmpty { clog("Mac unlocked: showing \(pending.count) notification preview(s)") }
    }

    func post(id: String, title: String, subtitle: String, body: String, category: String, package: String?, sound: Bool = true) {
        let c = UNMutableNotificationContent()
        c.title = title
        c.subtitle = subtitle
        c.body = body
        c.sound = sound ? .default : nil
        c.categoryIdentifier = category
        if let package {
            c.userInfo = ["package": package]
            c.threadIdentifier = package          // stack by app, like an iPhone
            if let icon = AppIcons.attachment(package) { c.attachments = [icon] }   // the app's own icon as the picture
        }
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: c, trigger: nil)) { err in
            clog("posted '\(title)': \(err?.localizedDescription ?? "ok")")
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner, .sound, .list])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler done: @escaping () -> Void) {
        let pkg = response.notification.request.content.userInfo["package"] as? String
        DispatchQueue.main.async {
            switch response.actionIdentifier {
            case "answer": self.answer()
            case "decline": self.decline()
            case "install": self.updater.install()
            default:
                if response.notification.request.content.categoryIdentifier == "control" { self.showControlHelp() }
                else if response.notification.request.content.categoryIdentifier == "update" { self.updater.install() }
                else if response.notification.request.content.categoryIdentifier == "call" { self.app?.openMirror() }
                else { self.app?.openMirror(app: pkg) }
            }
        }
        done()
    }

    // MARK: power and Bluetooth presence

    static func macOnBattery() -> Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String? else { return false }
        return type == kIOPMBatteryPowerKey
    }

    private func phoneDevice() -> IOBluetoothDevice? {
        let name = DispatchQueue.main.sync { app?.model.name ?? "" }
        let paired = (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice]) ?? []
        if btStatus.isEmpty || btStatus.hasPrefix("Pair") {
            clog("bluetooth: \(paired.count) paired devices, \(paired.filter { $0.deviceClassMajor == 0x02 }.count) phones, looking for '\(name)'")
        }
        return paired.first { $0.name == name }
            ?? { let phones = paired.filter { $0.deviceClassMajor == 0x02 }; return phones.count == 1 ? phones[0] : nil }()
    }

    // Every 20 s (40 s on battery) briefly page the phone over Bluetooth to see if it's in range.
    private func checkBluetooth() {
        if onBattery, Int(Date().timeIntervalSince1970 / 20) % 2 == 1 { return }
        guard requireBluetooth else { setNearby(true, "Bluetooth check off"); return }
        guard let dev = phoneDevice() else {
            setNearby(false, "Pair your phone with this Mac over Bluetooth"); return
        }
        var here = dev.isConnected()
        if !here {
            here = dev.openConnection() == kIOReturnSuccess
            if here { dev.closeConnection() }
        }
        if here { btMisses = 0; setNearby(true, "In Bluetooth range") }
        else {
            btMisses += 1
            if btMisses >= 2 { setNearby(false, "Not in Bluetooth range") }   // two misses in a row, so a blip doesn't cut you off
        }
    }

    private func setNearby(_ value: Bool, _ status: String) {
        let changed = value != nearby || btStatus.isEmpty
        nearby = value
        btStatus = status
        if changed {
            clog("bluetooth: \(status)")
            if value { retryNow = true; queue.async { self.tick() } }
            DispatchQueue.main.async { self.updateStatusIcon() }
            DispatchQueue.main.async { if !value { self.callPanel.dismiss(); self.app?.phoneWentAway() } }
        }
    }

    private func dropLink() {
        link?.onEnd = nil
        link?.stop()
        link = nil
    }

    @objc func showSetup() { app?.showOnboarding() }

    // MARK: open when the phone connects (like iPhone Mirroring)
    var openOnConnect: Bool {
        get { UserDefaults.standard.object(forKey: "openOnConnect") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "openOnConnect") }
    }
    var unlockOnOpen: Bool {
        get { UserDefaults.standard.object(forKey: "unlockOnOpen") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "unlockOnOpen") }
    }
    @objc func toggleOpenOnConnect() { openOnConnect.toggle() }
    @objc func toggleUnlockOnOpen() { unlockOnOpen.toggle() }

    // The phone just connected: open its window, once per connection, only if you're at the Mac and not using
    // the phone itself (like iPhone Mirroring, which needs the iPhone locked).
    private func maybeOpenOnConnect(_ s: String) {
        guard openOnConnect, nearby else { return }
        let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
        guard idle < 120 else { clog("phone connected: not opening (you're away from the Mac)"); return }
        let screenLocked = (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
        guard !screenLocked else { return }
        let state = adb(["-s", s, "shell", "dumpsys window policy | grep -E '^ *showing='; dumpsys power | grep -m1 mWakefulness="])
        let phoneLocked = PhoneOutput.lockScreenShowing(state) ?? true
        let phoneAwake = state.contains("mWakefulness=Awake")
        guard phoneLocked || !phoneAwake else { clog("phone connected: not opening (you're using it)"); return }
        DispatchQueue.main.async {
            guard let app = self.app, app.mirror?.isVisible != true else { return }
            clog("phone connected: opening its window")
            app.openedOnConnect = true
            app.openMirror()
        }
    }
    @objc func toggleNotifiers() { Notifiers.enabled.toggle() }
    @objc func installUpdate() { updater.install() }
    @objc func checkUpdates() { updater.check(userInitiated: true) }
    @objc func toggleAutoUpdate() { updater.automatic.toggle() }

    @objc func toggleSilencePhone() { silencePhone.toggle(); updateStatusIcon() }

    @objc func toggleSoundBoost() {
        Audio.boostOn.toggle()
        app?.session?.audio?.setBoost(Audio.boostOn)
        app?.session?.lateSound?.audio?.setBoost(Audio.boostOn)
        callAudio?.audio?.setBoost(Audio.boostOn)
        updateStatusIcon()
    }

    @objc func toggleBluetooth() {
        requireBluetooth.toggle()
        btQueue.async { self.btMisses = 0; self.checkBluetooth() }
    }
    @objc func openBluetoothSettings() {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.BluetoothSettings")!)
    }

    // MARK: call audio on the Mac (hear the other person through the Mac; your voice still goes into the phone's mic)

    // Phones that can't share call audio (Android 10, some makers): say so once, then stop trying.
    private var callAudioUnsupported: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: "callAudioUnsupported") ?? []) }
        set { UserDefaults.standard.set(Array(newValue), forKey: "callAudioUnsupported") }
    }

    private func startCallAudio(_ s: String) {
        let phoneID = UserDefaults.standard.string(forKey: "phoneSerial") ?? s
        guard callAudioOn, callAudio == nil, !callAudioUnsupported.contains(phoneID) else { return }
        let a = Session(serial: s, wireless: s.contains(":"), audioSource: "voice-call-downlink")
        callAudio = a
        a.onEnd = { [weak self] in if self?.callAudio === a { self?.callAudio = nil } }
        // Its own high-priority queue: the call also triggers a notification check, which mustn't hold this up.
        callAudioQueue.async {
            do { try a.start(); clog("call audio on Mac: started") } catch {
                clog("call audio on Mac: \(error.localizedDescription)")
                a.stop()
                DispatchQueue.main.async { if self.callAudio === a { self.callAudio = nil } }
                let unsupported = (error as NSError).code == 5   // the phone refuses call-audio capture
                if unsupported { self.callAudioUnsupported.insert(phoneID) }
                self.post(id: "callaudio", title: "Call audio stays on the phone", subtitle: "",
                          body: unsupported ? "This phone doesn't share call audio, so listen on the phone or your earbuds. Paired won't ask again."
                                            : (error as NSError).localizedDescription, category: "app", package: nil, sound: false)
            }
        }
    }

    // Once the call is answered: if the Mac is getting the caller's voice, turn the phone's earpiece
    // down to its minimum so you hear the call from the Mac; otherwise say so.
    private func checkCallAudioHeard(_ s: String) {
        queue.asyncAfter(deadline: .now() + 4) {
            // Already said this phone can't share call audio: don't repeat it every call.
            let phoneID = UserDefaults.standard.string(forKey: "phoneSerial") ?? s
            guard self.callState == 2, !self.callAudioUnsupported.contains(phoneID), self.callAudio != nil else { return }
            let heard = DispatchQueue.main.sync { self.callAudio?.audio?.heard ?? false }
            clog("call audio on Mac: \(heard ? "caller audible" : "silent")")
            if heard {
                let v = self.adb(["-s", s, "shell", Companion.volumeCmd("--stream 0 --get")])
                if let r = v.range(of: "volume is ") { self.savedCallVolume = String(v[r.upperBound...].prefix { $0.isNumber }) }
                _ = self.adb(["-s", s, "shell", Companion.volumeCmd("--stream 0 --set 1")])
            } else if self.callAudioOn, !UserDefaults.standard.bool(forKey: "toldCallSilent-" + phoneID) {
                // Once per phone. Keep trying on later calls, since the caller may just have been quiet.
                UserDefaults.standard.set(true, forKey: "toldCallSilent-" + phoneID)
                self.post(id: "callaudio", title: "Call audio stays on the phone", subtitle: "",
                          body: "Your phone only gives Paired silence for calls, so listen on the phone or your earbuds.",
                          category: "app", package: nil, sound: false)
            }
        }
    }

    private func stopCallAudio() {
        if let v = savedCallVolume, let s = serial {
            savedCallVolume = nil
            queue.async { _ = self.adb(["-s", s, "shell", Companion.volumeCmd("--stream 0 --set \(v)")]) }
        }
        callAudio?.onEnd = nil
        callAudio?.stop()
        callAudio = nil
    }

    @objc func toggleCallAudio() { callAudioOn.toggle() }

    // MARK: Sketch and Markup stand-ins

    // Instant screenshot of the phone, straight onto the Mac clipboard.
    @objc func copyPhoneScreen() {
        guard let s = serial else { return }
        queue.async {
            let p = Process(), out = Pipe()
            p.executableURL = URL(fileURLWithPath: ADB)
            p.arguments = ["-s", s, "exec-out", "screencap", "-p"]
            p.standardOutput = out
            p.standardError = FileHandle.nullDevice
            guard (try? p.run()) != nil else { return }
            let data = out.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            DispatchQueue.main.async {
                guard let img = NSImage(data: data), img.size.width > 0 else { return }
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.writeObjects([img])
            }
            self.post(id: UUID().uuidString, title: "Phone screen copied", subtitle: "", body: "Paste it anywhere on your Mac.",
                      category: "app", package: nil, sound: false)
        }
    }

    // Send an image or PDF to the phone, edit it there (finger drawing, crop, text), and get the result back.
    @objc func markUpOnPhone() {
        guard let s = serial else { return }
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image, .pdf]
        panel.prompt = "Mark Up on Phone"
        guard panel.runModal() == .OK, let file = panel.url else { return }
        queue.async {
            let name = file.lastPathComponent
            let dest = "/sdcard/Pictures/Markup/" + name
            _ = self.adb(["-s", s, "shell", "mkdir -p /sdcard/Pictures/Markup; touch /data/local/tmp/pm-marker"])
            _ = self.adb(["-s", s, "push", file.path, dest])
            DispatchQueue.main.async { self.app?.session?.scanFile(dest); self.link?.scanFile(dest) }
            let type = file.pathExtension.lowercased() == "pdf" ? "application/pdf" : "image/*"
            // The phone indexes the new file a moment later; wait for it (up to ~6 s) so the editor gets a content URI.
            var id = ""
            for _ in 0 ..< 12 where id.isEmpty {
                usleep(500_000)
                let uri = self.adb(["-s", s, "shell", "content query --uri content://media/external/file --projection _id --where \"_data='\(dest)'\""])
                id = uri.contains("_id=") ? String(uri.components(separatedBy: "_id=").last?.prefix { $0.isNumber } ?? "") : ""
            }
            let target = id.isEmpty ? "file://" + dest : "content://media/external/file/\(id)"
            _ = self.adb(["-s", s, "shell", "am start -a android.intent.action.EDIT -t \(type) -d \(Companion.q(target)) --grant-read-uri-permission --grant-write-uri-permission"])
            DispatchQueue.main.async { self.app?.openMirror() }
            self.watchForEdits(s, original: name)
        }
    }

    // Open the phone's Notes so you can sketch with your finger; the next saved image comes back to the Mac.
    @objc func sketchOnPhone() {
        guard let s = serial else { return }
        queue.async {
            _ = self.adb(["-s", s, "shell", "touch /data/local/tmp/pm-marker"])
            let notes = ["com.coloros.note", "com.samsung.android.app.notes", "com.google.android.keep"]
                .first { !self.adb(["-s", s, "shell", "pm path \($0)"]).isEmpty } ?? "com.google.android.keep"
            DispatchQueue.main.async { self.app?.openMirror(app: notes) }
            self.watchForEdits(s, original: nil)
        }
    }

    private func watchForEdits(_ s: String, original: String?) {
        markupWatch += 1
        let mine = markupWatch
        for _ in 0 ..< 300 {   // up to 10 minutes
            sleep(2)
            guard markupWatch == mine else { return }
            let found = adb(["-s", s, "shell", "find /sdcard/Pictures /sdcard/DCIM /sdcard/Download /sdcard/Documents -type f -newer /data/local/tmp/pm-marker \\( -iname '*.jpg' -o -iname '*.jpeg' -o -iname '*.png' -o -iname '*.pdf' -o -iname '*.webp' \\) 2>/dev/null"])
                .split(separator: "\n").map(String.init).filter { !$0.hasSuffix("/" + (original ?? "\u{0}")) }
            guard let path = found.first else { continue }
            sleep(2)
            let folder = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0].appendingPathComponent("From Phone")
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let dest = folder.appendingPathComponent((path as NSString).lastPathComponent)
            _ = adb(["-s", s, "pull", "-a", path, dest.path])
            DispatchQueue.main.async {
                let pb = NSPasteboard.general
                pb.clearContents()
                if let img = NSImage(contentsOf: dest) { pb.writeObjects([img, dest as NSURL]) } else { pb.writeObjects([dest as NSURL]) }
            }
            post(id: UUID().uuidString, title: "Back from your phone", subtitle: dest.lastPathComponent,
                 body: "Copied to the clipboard, and saved in Downloads › From Phone.", category: "app", package: nil, sound: false)
            return
        }
    }

    // MARK: background link (Universal Clipboard while the window is closed)

    private func ensureLink(_ s: String, wireless: Bool) {
        guard link == nil, !linkStarting else { return }
        linkStarting = true
        let l = Session(serial: s, wireless: wireless, controlOnly: true)
        l.onClipboard = { [weak self] text in self?.app?.phoneClipboard(text) }
        l.onEnd = { [weak self] in
            guard let self else { return }
            if self.link === l { self.link = nil; clog("link ended") }
        }
        queue.async {
            // A link left behind by an earlier run of the app (we only ever keep one).
            _ = self.adb(["-s", s, "shell", "pkill -f 'scrcpy.Server .*video=false audio=false power_on=false'"])
            do {
                try l.start()
                DispatchQueue.main.async { self.link = l; self.linkStarting = false; clog("link up: \(s)") }
            } catch {
                l.stop()
                DispatchQueue.main.async { self.linkStarting = false }
            }
        }
    }

    // MARK: Now Playing (phone media in the menu bar)

    private func checkMedia(_ s: String) {
        let out = adb(["-s", s, "shell", "dumpsys", "media_session"])
        var found: (String, Bool)?
        for block in out.components(separatedBy: "package=").dropFirst() {
            let pkg = String(block.prefix { !$0.isWhitespace })
            if pkg.contains("telecom") { continue }
            guard let d = block.range(of: "description=") else { continue }
            let desc = String(block[d.upperBound...].prefix { $0 != "\n" }).trimmingCharacters(in: .whitespaces)
            if desc.isEmpty || desc == "null" || desc.hasPrefix("null, null") { continue }
            let state = block.range(of: "state=PlaybackState {state=").map { String(block[$0.upperBound...].prefix(12)) } ?? ""
            let playing = state.hasPrefix("3") || state.hasPrefix("PLAYING")
            let paused = state.hasPrefix("2") || state.hasPrefix("PAUSED")
            if playing || paused {
                let parts = desc.components(separatedBy: ", ").filter { $0 != "null" && !$0.isEmpty }
                found = (parts.prefix(2).joined(separator: " — "), playing)
                if playing { break }
            }
        }
        DispatchQueue.main.async { self.nowPlaying = found.map { (title: $0.0, playing: $0.1) } }
    }

    private func mediaKey(_ code: Int) {
        guard let s = serial else { return }
        queue.async {
            _ = self.adb(["-s", s, "shell", "input", "keyevent", "\(code)"])
            self.checkMedia(s)
        }
    }
    @objc func playPause() { mediaKey(85) }
    @objc func nextTrack() { mediaKey(87) }
    @objc func previousTrack() { mediaKey(88) }

    // MARK: calls and texts from the Mac

    private static func q(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    func call(_ raw: String) {
        let number = raw.filter { "+0123456789*#".contains($0) }
        guard !number.isEmpty else { return }
        guard let s = serial else { post(id: UUID().uuidString, title: "Phone not connected", subtitle: "", body: "Couldn't call \(number).", category: "app", package: nil); return }
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "Call \(number)?"
        a.informativeText = "The call is made from \(app?.model.name ?? "your phone"). Talk on the phone or your AirPods."
        a.addButton(withTitle: "Call")
        a.addButton(withTitle: "Cancel")
        guard a.runModal() == .alertFirstButtonReturn else { return }
        lastDialed = number
        let uri = "tel:" + number.replacingOccurrences(of: "#", with: "%23")
        queue.async { _ = self.adb(["-s", s, "shell", "am start -a android.intent.action.CALL -d \(Companion.q(uri))"]) }
        app?.openMirror()
    }

    func text(_ raw: String) {
        let number = raw.split(separator: "?").first.map { String($0).filter { "+0123456789,".contains($0) } } ?? ""
        guard let s = serial else { return }
        queue.async { _ = self.adb(["-s", s, "shell", "am start -a android.intent.action.SENDTO -d \(Companion.q("sms:" + number))"]) }
        app?.openMirror()
    }

    let dialer = DialerWindow()

    // The Phone window: contacts from the phone plus a keypad. Clicking a contact or the green button calls.
    @objc func openDialer() {
        dialer.show { [weak self] number in self?.placeCall(number) }
        guard let s = serial else { return }
        dialer.model.loading = true
        queue.async {
            let out = self.adb(["-s", s, "shell", "content query --uri content://com.android.contacts/data/phones --projection display_name:data1 2>&1"])
            let denied = PhoneOutput.accessDenied(out)
            var seen = Set<String>(), list: [Contact] = []
            for line in out.split(separator: "\n") {
                guard let n = line.range(of: "display_name="), let d = line.range(of: ", data1=") else { continue }
                let name = String(line[n.upperBound ..< d.lowerBound])
                let number = String(line[d.upperBound...]).trimmingCharacters(in: .whitespaces)
                let key = name + number.filter(\.isNumber)
                if !number.isEmpty, seen.insert(key).inserted { list.append(Contact(name: name, number: number)) }
            }
            list.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            DispatchQueue.main.async { self.dialer.model.contacts = list; self.dialer.model.denied = denied; self.dialer.model.loading = false }
        }
    }

    // Call without the confirmation dialog (used by the Phone window, where you already chose).
    func placeCall(_ raw: String) {
        let number = raw.filter { "+0123456789*#".contains($0) }
        guard !number.isEmpty, let s = serial else { return }
        lastDialed = number
        let uri = "tel:" + number.replacingOccurrences(of: "#", with: "%23")
        queue.async { _ = self.adb(["-s", s, "shell", "am start -a android.intent.action.CALL -d \(Companion.q(uri))"]) }
    }

    @objc func callPrompt() {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "Call from your phone"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        field.placeholderString = "Phone number"
        a.accessoryView = field
        a.addButton(withTitle: "Next")
        a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = field
        if a.runModal() == .alertFirstButtonReturn { call(field.stringValue) }
    }

    // MARK: Handoff (Mac browser -> phone)

    @objc func sendPageToPhone() {
        guard let s = serial else { return }
        let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? ""
        var url: String?
        let script: String? = {
            switch front {
            case "com.apple.Safari": return "tell application id \"com.apple.Safari\" to return URL of front document"
            case "com.google.Chrome", "com.brave.Browser", "com.microsoft.edgemac", "company.thebrowser.Browser", "com.vivaldi.Vivaldi":
                return "tell application id \"\(front)\" to return URL of active tab of front window"
            default: return nil
            }
        }()
        if let script, let r = NSAppleScript(source: script)?.executeAndReturnError(nil).stringValue { url = r }
        if url == nil, let c = NSPasteboard.general.string(forType: .string), c.hasPrefix("http") { url = c }
        guard let link = url, link.hasPrefix("http") else {
            post(id: UUID().uuidString, title: "Nothing to hand off", subtitle: "", body: "Open a page in your browser first.", category: "app", package: nil)
            return
        }
        queue.async { _ = self.adb(["-s", s, "shell", "am start -a android.intent.action.VIEW -d \(Companion.q(link))"]) }
        post(id: UUID().uuidString, title: "Opened on your phone", subtitle: "", body: link, category: "app", package: nil, sound: false)
    }

    // MARK: Continuity Camera (take a photo with the phone, get it on the Mac)

    @objc func takePhoto() {
        guard let s = serial else { return }
        queue.async {
            let newest = self.adb(["-s", s, "shell", "ls -t /sdcard/DCIM/Camera | head -1"])
            self.photoWatch = newest
            DispatchQueue.main.async { self.app?.openMirror() }
            _ = self.adb(["-s", s, "shell", "am start -a android.media.action.STILL_IMAGE_CAMERA"])
            for _ in 0 ..< 90 {
                sleep(2)
                guard self.photoWatch == newest else { return }
                let now = self.adb(["-s", s, "shell", "ls -t /sdcard/DCIM/Camera | head -1"])
                guard !now.isEmpty, now != newest else { continue }
                sleep(2)   // let the camera finish writing
                let folder = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0].appendingPathComponent("From Phone")
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let dest = folder.appendingPathComponent(now)
                _ = self.adb(["-s", s, "pull", "-a", "/sdcard/DCIM/Camera/" + now, dest.path])
                self.photoWatch = nil
                DispatchQueue.main.async {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    if let img = NSImage(contentsOf: dest) { pb.writeObjects([img, dest as NSURL]) } else { pb.writeObjects([dest as NSURL]) }
                }
                self.post(id: UUID().uuidString, title: "Photo from your phone", subtitle: now,
                          body: "Copied to the clipboard, and saved in Downloads › From Phone.", category: "app", package: nil, sound: false)
                return
            }
            self.photoWatch = nil
        }
    }

    // MARK: Instant Hotspot (opens the phone's Hotspot screen; Android doesn't allow switching it on remotely)

    @objc func openHotspot() {
        guard let s = serial else { return }
        app?.openMirror()
        queue.async { _ = self.adb(["-s", s, "shell", "am start -a android.settings.TETHER_SETTINGS"]) }
    }

    // MARK: files and photos (AirDrop-style)

    func send(_ urls: [URL]) {
        guard let s = serial else { post(id: UUID().uuidString, title: "Paired", subtitle: "Phone not connected", body: "Plug it in or check Tailscale.", category: "app", package: nil); return }
        queue.async {
            var sent = 0, apps = 0
            for u in urls {
                if u.pathExtension.lowercased() == "apk" {
                    if self.adb(["-s", s, "install", "-r", u.path]).contains("Success") { apps += 1 }
                } else {
                    let dest = "/sdcard/Download/" + u.lastPathComponent
                    if self.adb(["-s", s, "push", u.path, dest]).contains("pushed") {
                        sent += 1
                        DispatchQueue.main.async { self.app?.session?.scanFile(dest) }
                    }
                }
            }
            var parts: [String] = []
            if sent > 0 { parts.append("\(sent) file\(sent == 1 ? "" : "s") saved to Downloads") }
            if apps > 0 { parts.append("\(apps) app\(apps == 1 ? "" : "s") installed") }
            self.post(id: UUID().uuidString, title: "Sent to your phone", subtitle: "",
                      body: parts.isEmpty ? "Nothing could be sent." : parts.joined(separator: ", "), category: "app", package: nil)
        }
    }

    @objc func sendFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.prompt = "Send"
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK { send(panel.urls) }
    }

    @objc func importPhotos() {
        guard let s = serial else { return }
        let folder = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0].appendingPathComponent("From Phone")
        queue.async {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let list = self.adb(["-s", s, "shell", "ls -t /sdcard/DCIM/Camera/* /sdcard/Pictures/Screenshots/* 2>/dev/null | head -20"])
            var got = 0
            for path in list.split(separator: "\n").map({ String($0).trimmingCharacters(in: .whitespaces) }) where !path.isEmpty {
                let dest = folder.appendingPathComponent((path as NSString).lastPathComponent)
                if FileManager.default.fileExists(atPath: dest.path) { continue }
                if self.adb(["-s", s, "pull", "-a", path, dest.path]).contains("pulled") { got += 1 }
            }
            DispatchQueue.main.async { NSWorkspace.shared.open(folder) }
            self.post(id: UUID().uuidString, title: "Photos from your phone", subtitle: "",
                      body: got == 0 ? "You already have the latest ones." : "\(got) new in Downloads › From Phone", category: "app", package: nil)
        }
    }

    @objc func findPhone(_ sender: Any?) { NSWorkspace.shared.open(URL(string: "https://www.google.com/android/find")!) }
    @objc func openPhone() { app?.openMirror() }
    @objc func openMessages() { NSWorkspace.shared.open(URL(string: "https://messages.google.com/web")!) }
    @objc func openWhatsApp() { NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications/WhatsApp.app")) }
    @objc func toggleNotify() { notify.toggle() }
    @objc func togglePreviews() { previews.toggle() }

    // Open at login: a LaunchAgent that starts the app quietly in the menu bar.
    private var agentURL: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/\(Bundle.main.bundleIdentifier ?? "paired").plist")
    }
    var loginEnabled: Bool { FileManager.default.fileExists(atPath: agentURL.path) }
    func setLogin(_ on: Bool) { if on != loginEnabled { toggleLogin() } }
    @objc func toggleLogin() {
        if loginEnabled {
            try? FileManager.default.removeItem(at: agentURL)
        } else {
            let exe = Bundle.main.executablePath ?? ""
            let plist: [String: Any] = ["Label": Bundle.main.bundleIdentifier ?? "paired", "ProgramArguments": [exe, "--background"], "RunAtLoad": true]
            try? FileManager.default.createDirectory(at: agentURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            (plist as NSDictionary).write(to: agentURL, atomically: true)
        }
    }

    // MARK: menu bar

    // A phone glyph (dimmed when the phone isn't reachable) and the phone's battery, like the Mac's own battery item.
    func updateStatusIcon() {
        guard let b = statusItem?.button else { return }
        let connected = serial != nil && nearby
        let cfg = NSImage.SymbolConfiguration(pointSize: 13, weight: .medium)
        let name = connected ? (charging ? "iphone.radiowaves.left.and.right" : "iphone") : "iphone.slash"
        let img = NSImage(systemSymbolName: name, accessibilityDescription: "Paired")?.withSymbolConfiguration(cfg)
        img?.isTemplate = true
        if updater.available != nil, let symbol = img {
            // Update available: the icon with a small blue dot, drawn per-appearance so it suits light and dark menu bars.
            let size = NSSize(width: symbol.size.width + 4, height: symbol.size.height)
            b.image = NSImage(size: size, flipped: false) { rect in
                let tinted = symbol.copy() as! NSImage
                tinted.lockFocus(); NSColor.labelColor.set()
                NSRect(origin: .zero, size: tinted.size).fill(using: .sourceAtop); tinted.unlockFocus()
                tinted.draw(in: NSRect(x: 0, y: 0, width: symbol.size.width, height: symbol.size.height))
                NSColor.systemBlue.setFill()
                NSBezierPath(ovalIn: NSRect(x: rect.maxX - 6, y: rect.maxY - 6, width: 6, height: 6)).fill()
                return true
            }
        } else {
            b.image = img
        }
        b.appearsDisabled = !connected
        if connected, let l = batteryLevel {
            b.title = " \(l)%"
            b.toolTip = "\(app?.model.name ?? "Phone") · \(l)%\(charging ? ", charging" : "") · \(modeText)"
        } else {
            b.title = ""
            b.toolTip = connected ? "Paired" : "Paired: phone not connected"
        }
    }

    private var connectionText: String {
        guard let s = serial else { return requireBluetooth && !nearby ? btStatus : "Not connected" }
        if !s.contains(":") { return "USB" }
        switch path {
        case "same": return "Same Wi-Fi"
        case "mobile": return "Mobile data · may lag"
        case "other": return "Other Wi-Fi · may lag"
        default: return s.hasPrefix("100.") ? "Tailscale" : "Wi-Fi"
        }
    }

    // Where the phone is relative to this Mac. Like iPhone Mirroring, it's only lag-free when the phone is
    // close by: same Wi-Fi (or the cable). Over mobile data or another network every frame crosses the internet.
    private var path = ""
    private func checkPath(_ s: String) {
        let wireless = s.contains(":")
        // Every Wi-Fi / hotspot address the phone has (wlan, ap, swlan), e.g. "192.0.2.42/24".
        let ips = adb(["-s", s, "shell", "ip -4 -o addr show 2>/dev/null | grep -E ' (wlan|ap|swlan)[0-9]* ' | awk '{print $4}'"])
            .split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }
        let mac = Companion.macSubnet()
        var p = ips.isEmpty ? "mobile" : "other", lan: String?
        for entry in ips {
            guard let slash = entry.firstIndex(of: "/"), let bits = Int(entry[entry.index(after: slash)...]),
                  let a = Companion.ipv4(String(entry[..<slash])), let mac, bits > 0,
                  Companion.mask(bits) & a == mac.mask & mac.addr else { continue }
            p = "same"; lan = String(entry[..<slash])
            if let lan { Session.learnMAC(ip: lan) }
            // Remember this network: the local search only ever runs on networks the phone has been seen on.
            let key = Session.netKey(mac.addr, mac.mask)
            var nets = UserDefaults.standard.stringArray(forKey: "phoneNets") ?? []
            if !nets.contains(key) { nets = Array(([key] + nets).prefix(8)); UserDefaults.standard.set(nets, forKey: "phoneNets") }
        }
        guard wireless else { path = ""; return }   // over USB the menu just says USB
        if p != path { clog("phone network: \(p)") }
        let changed = p != path
        path = p
        DispatchQueue.main.async {
            if let lan, let app = self.app { app.addresses = [lan] + app.addresses }   // reconnect directly over the LAN
            if changed { self.updateStatusIcon() }
        }
    }

    // Phone volume: `cmd media_session` on Android 10+, the older `media` tool as a fallback for some brands.
    static func volumeCmd(_ args: String) -> String {
        // Use the newer tool's answer only if it clearly worked; otherwise (any error text: "Can't find service",
        // "Unknown command", Android 10's "No shell command implementation") fall back to `media`.
        "out=$(cmd media_session volume \(args) 2>&1); case \"$out\" in *\"volume is\"*|*\"will \"*) echo \"$out\" ;; *) media volume \(args) ;; esac"
    }

    static func ipv4(_ s: String) -> UInt32? {
        let parts = s.split(separator: ".").compactMap { UInt32($0) }
        guard parts.count == 4, parts.allSatisfy({ $0 < 256 }) else { return nil }
        return parts.reduce(0) { $0 << 8 | $1 }
    }
    static func mask(_ bits: Int) -> UInt32 { bits <= 0 ? 0 : bits >= 32 ? .max : ~UInt32(0) << UInt32(32 - bits) }

    // The Mac's own Wi-Fi/Ethernet address and netmask (first active non-VPN interface).
    static func macSubnet() -> (addr: UInt32, mask: UInt32)? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let name = String(cString: p.pointee.ifa_name)
            guard name.hasPrefix("en"), let a = p.pointee.ifa_addr, a.pointee.sa_family == UInt8(AF_INET),
                  let m = p.pointee.ifa_netmask else { continue }
            let addr = a.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            let mask = m.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            return (addr, mask)
        }
        return nil
    }

    private func item(_ title: String, _ symbol: String, _ sel: Selector, enabled: Bool = true, key: String = "") -> NSMenuItem {
        let i = NSMenuItem(title: title, action: enabled ? sel : nil, keyEquivalent: key)
        i.target = self
        i.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        return i
    }

    private func toggle(_ title: String, _ sel: Selector, _ on: Bool) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: sel, keyEquivalent: "")
        i.target = self
        i.state = on ? .on : .off
        return i
    }

    private func section(_ title: String) -> NSMenuItem {
        if #available(macOS 14.0, *) { return NSMenuItem.sectionHeader(title: title) }
        let i = NSMenuItem(title: title, action: nil, keyEquivalent: ""); i.isEnabled = false; return i
    }

    private func hosted<V: View>(_ view: V, height: CGFloat) -> NSMenuItem {
        let host = NSHostingView(rootView: view.frame(width: 320, height: height))
        host.frame = NSRect(x: 0, y: 0, width: 320, height: height)
        let i = NSMenuItem()
        i.view = host
        return i
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let ready = serial != nil && nearby
        let header = MenuHeader(name: app?.model.name ?? "Phone", connected: ready, connection: connectionText,
                                mode: ready ? modeText : "", battery: ready ? batteryLevel : nil, charging: charging)
        menu.addItem(hosted(header, height: 60))

        if let np = nowPlaying, ready {
            menu.addItem(.separator())
            menu.addItem(hosted(NowPlayingView(title: np.title, playing: np.playing,
                                               previous: { [weak self] in self?.previousTrack() },
                                               playPause: { [weak self] in self?.playPause() },
                                               next: { [weak self] in self?.nextTrack() }), height: 44))
        }

        menu.addItem(.separator())
        if ready && app?.model.controlBlocked == true {
            menu.addItem(item("Allow Control from This Mac…", "exclamationmark.triangle.fill", #selector(showControlHelp)))
        }
        menu.addItem(item("Open Phone", "iphone", #selector(openPhone), enabled: ready, key: "o"))
        let unlockItem = item("Unlock Phone", "lock.open.fill", #selector(unlockPhone), enabled: ready, key: "u")
        unlockItem.keyEquivalentModifierMask = [.command, .option]   // ⌥⌘U works from any app
        menu.addItem(unlockItem)
        let lockItem = item("Lock Phone", "lock.fill", #selector(lockPhone), enabled: ready, key: "l")
        lockItem.keyEquivalentModifierMask = [.command, .option]     // ⌥⌘L works from any app
        menu.addItem(lockItem)
        menu.addItem(.separator())
        menu.addItem(section("Phone"))
        menu.addItem(item("Phone…", "phone.fill", #selector(openDialer), enabled: ready))
        menu.addItem(item("Messages on the Web", "message.fill", #selector(openMessages)))
        menu.addItem(item("WhatsApp", "bubble.left.and.bubble.right.fill", #selector(openWhatsApp)))
        menu.addItem(item("Personal Hotspot", "personalhotspot", #selector(openHotspot), enabled: ready))

        menu.addItem(.separator())
        menu.addItem(section("Share"))
        menu.addItem(item("Send Files to Phone…", "square.and.arrow.up", #selector(sendFiles), enabled: ready))
        menu.addItem(item("Import Recent Photos", "photo.on.rectangle", #selector(importPhotos), enabled: ready))
        menu.addItem(item("Open This Page on Phone", "safari", #selector(sendPageToPhone), enabled: ready))
        menu.addItem(item("Take Photo with Phone", "camera.fill", #selector(takePhoto), enabled: ready))
        menu.addItem(item("Copy Phone Screen", "rectangle.on.rectangle", #selector(copyPhoneScreen), enabled: ready))
        menu.addItem(item("Mark Up on Phone…", "pencil.tip.crop.circle", #selector(markUpOnPhone), enabled: ready))
        menu.addItem(item("Sketch on Phone", "scribble", #selector(sketchOnPhone), enabled: ready))

        menu.addItem(.separator())
        menu.addItem(item("Find My Phone…", "location.magnifyingglass", #selector(findPhone(_:))))
        if requireBluetooth && !nearby {
            menu.addItem(item("Bluetooth Settings…", "antenna.radiowaves.left.and.right", #selector(openBluetoothSettings)))
        }

        let settings = NSMenu()
        settings.addItem(toggle("Show Phone Notifications", #selector(toggleNotify), notify))
        settings.addItem(toggle("Show Message Previews", #selector(togglePreviews), previews))
        settings.addItem(toggle("Play Call Audio on Mac", #selector(toggleCallAudio), callAudioOn))
        settings.addItem(toggle("Only When Connected by Bluetooth", #selector(toggleBluetooth), requireBluetooth))
        settings.addItem(toggle("Louder Phone Sound", #selector(toggleSoundBoost), Audio.boostOn))
        settings.addItem(toggle("Show Notifications as the Phone App", #selector(toggleNotifiers), Notifiers.enabled))
        settings.addItem(toggle("Silence Phone When Mac Rings", #selector(toggleSilencePhone), silencePhone))
        settings.addItem(.separator())
        settings.addItem(item("Set Up Touch ID Unlock…", "touchid", #selector(setUpUnlock), enabled: unlockID != nil))
        if unlockSaved { settings.addItem(item("Forget Saved Phone PIN", "trash", #selector(forgetUnlock))) }
        settings.addItem(.separator())
        settings.addItem(toggle("Open When Phone Connects", #selector(toggleOpenOnConnect), openOnConnect))
        settings.addItem(toggle("Unlock with Touch ID When It Opens", #selector(toggleUnlockOnOpen), unlockOnOpen))
        settings.addItem(toggle("Open at Login", #selector(toggleLogin), loginEnabled))
        settings.addItem(toggle("Check for Updates Automatically", #selector(toggleAutoUpdate), updater.automatic))
        let si = NSMenuItem(title: "Settings", action: nil, keyEquivalent: "")
        si.image = NSImage(systemSymbolName: "gearshape", accessibilityDescription: nil)
        si.submenu = settings
        menu.addItem(si)

        menu.addItem(item("Set Up Paired…", "sparkles", #selector(showSetup)))
        if let u = updater.available {
            menu.addItem(item(updater.installing ? "Installing Update…" : "Update to Paired \(u.version)…",
                              "arrow.down.circle.fill", #selector(installUpdate), enabled: !updater.installing))
        } else {
            menu.addItem(item("Check for Updates…", "arrow.triangle.2.circlepath", #selector(checkUpdates)))
        }
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit Paired", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
    }
}

// MARK: - Menu bar views

struct MenuHeader: View {
    let name: String
    let connected: Bool
    let connection: String
    let mode: String
    let battery: Int?
    let charging: Bool

    var body: some View {
        HStack(spacing: 11) {
            ZStack {
                Circle().fill(connected ? Color.accentColor : Color.secondary.opacity(0.35))
                Image(systemName: connected ? "iphone" : "iphone.slash")
                    .font(.system(size: 15, weight: .semibold)).foregroundStyle(.white)
            }
            .frame(width: 34, height: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(name).font(.system(size: 13, weight: .semibold)).lineLimit(1).truncationMode(.tail)
                Text([connection, mode].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.system(size: 11)).foregroundStyle(.secondary).lineLimit(1)
            }
            .layoutPriority(1)
            Spacer(minLength: 8)
            if let b = battery {
                HStack(spacing: 5) {
                    Text("\(b)%").font(.system(size: 12, weight: .medium)).monospacedDigit().foregroundStyle(.secondary)
                    ZStack(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 3).stroke(Color.secondary.opacity(0.6), lineWidth: 1).frame(width: 24, height: 12)
                        RoundedRectangle(cornerRadius: 1.5)
                            .fill(b <= 20 && !charging ? Color.red : charging ? Color.green : Color.primary.opacity(0.75))
                            .frame(width: max(2, 20 * CGFloat(b) / 100), height: 8).padding(.leading, 2)
                        if charging {
                            Image(systemName: "bolt.fill").font(.system(size: 8, weight: .bold)).foregroundStyle(.white)
                                .frame(width: 24, height: 12)
                        }
                    }
                }
                .fixedSize()
            }
        }
        .padding(.horizontal, 14)
    }
}

struct NowPlayingView: View {
    let title: String
    let playing: Bool
    let previous: () -> Void
    let playPause: () -> Void
    let next: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "music.note").font(.system(size: 12)).foregroundStyle(.secondary).frame(width: 20)
            Text(title).font(.system(size: 12)).lineLimit(1)
            Spacer(minLength: 6)
            Group {
                Button(action: previous) { Image(systemName: "backward.fill") }
                Button(action: playPause) { Image(systemName: playing ? "pause.fill" : "play.fill") }
                Button(action: next) { Image(systemName: "forward.fill") }
            }
            .buttonStyle(.plain)
            .font(.system(size: 12))
        }
        .padding(.horizontal, 14)
    }
}
