// First-run welcome and setup. Its own look (not the Notch app's island): a centred glass window telling the
// story of two devices pairing, then a short checklist that connects the phone and switches everything on, so
// nothing is left half-set-up for later.
import SwiftUI
import AppKit
import IOBluetooth
import CoreBluetooth
import UserNotifications

final class OnboardingModel: ObservableObject {
    enum Phone: Equatable { case looking, unauthorized, connected(String) }
    @Published var page = 0
    @Published var forward = true
    @Published var toolsOK = FileManager.default.isExecutableFile(atPath: ADB) && FileManager.default.fileExists(atPath: SERVER_JAR)
    @Published var phone: Phone = .looking
    @Published var notifications: Bool?
    @Published var bluetooth: Bool?
    @Published var phonePairedBT = false
    @Published var settingsApplied = false
    @Published var showHelp = false
    @Published var copied = false
    @Published var controlBlocked: Bool?
    let pages = 5

    private var timer: DispatchSourceTimer?
    private var central: CBCentralManager?
    private var preparing = false
    private var ticks = 0
    weak var app: App?

    func next() { forward = true; if page < pages - 1 { withAnimation(.spring(response: 0.5, dampingFraction: 0.86)) { page += 1 } } }
    func back() { forward = false; if page > 0 { withAnimation(.spring(response: 0.5, dampingFraction: 0.86)) { page -= 1 } } }

    // Live checks while the window is open: tools, phone over USB, Mac permissions, Bluetooth pairing.
    func start() {
        stop()
        let t = DispatchSource.makeTimerSource(queue: .global())
        t.schedule(deadline: .now() + 0.2, repeating: 1.5)
        t.setEventHandler { [weak self] in self?.check() }
        t.resume()
        timer = t
    }
    func stop() { timer?.cancel(); timer = nil }

    private func check() {
        let tools = FileManager.default.isExecutableFile(atPath: ADB) && FileManager.default.fileExists(atPath: SERVER_JAR)
        var state: Phone = .looking
        var chosen: String?
        ticks += 1
        if tools {
            let lines = Session.adb(["devices", "-l"], timeout: 5).split(separator: "\n").map(String.init).dropFirst()
            if let usb = lines.first(where: { $0.contains("usb:") && $0.split(separator: " ").dropFirst().first == "device" }),
               let serial = usb.split(separator: " ").first.map(String.init) {
                var name = Session.adb(["-s", serial, "shell", "settings", "get", "global", "device_name"], timeout: 5)
                if name.isEmpty || name == "null" { name = "your phone" }
                state = .connected(name)
                chosen = serial
                prepare(serial)
            } else if lines.contains(where: { $0.contains("unauthorized") }) {
                state = .unauthorized
            } else if let tcp = lines.first(where: { !$0.contains("usb:") && $0.split(separator: " ").dropFirst().first == "device" }),
                      let serial = tcp.split(separator: " ").first.map(String.init), Session.verifyIdentity(serial) {
                var name = Session.adb(["-s", serial, "shell", "settings", "get", "global", "device_name"], timeout: 5)
                if name.isEmpty || name == "null" { name = "your phone" }
                state = .connected(name)
                chosen = serial
            }
        }
        // Ask (about every 6 s) until the phone accepts input, so the row below clears once the switch is on.
        var blocked = controlBlocked
        if let serial = chosen, blocked != false, ticks % 4 == 1 {
            blocked = PhoneOutput.inputBlocked(Session.adb(["-s", serial, "shell", "input keyevent 0 2>&1; echo done"], timeout: 5)) ?? blocked
        }
        let paired = (IOBluetoothDevice.pairedDevices() as? [IOBluetoothDevice] ?? []).contains { $0.deviceClassMajor == 0x02 }
        UNUserNotificationCenter.current().getNotificationSettings { s in
            let n: Bool? = s.authorizationStatus == .notDetermined ? nil : s.authorizationStatus == .authorized || s.authorizationStatus == .provisional
            let b: Bool? = CBManager.authorization == .notDetermined ? nil : CBManager.authorization == .allowedAlways
            DispatchQueue.main.async {
                self.toolsOK = tools
                self.controlBlocked = blocked
                if self.phone != state { withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) { self.phone = state } }
                self.notifications = n
                self.bluetooth = b
                self.phonePairedBT = paired
            }
        }
    }

    // Plugged in: the same trusted setup Paired does on connect: wireless access, addresses, pairing secret.
    private func prepare(_ serial: String) {
        guard !preparing else { return }
        preparing = true
        DispatchQueue.global().async {
            let id = Session.adb(["-s", serial, "shell", "getprop", "ro.serialno"])
            if !id.isEmpty { UserDefaults.standard.set(id, forKey: "phoneSerial") }
            Session.establishToken(serial)
            let ips = Session.adb(["-s", serial, "shell", "ip -4 -o addr show | grep -E 'wlan|tun' | awk '{print $4}' | cut -d/ -f1"])
                .split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            DispatchQueue.main.async { if let app = self.app { app.addresses = ips + app.addresses } }
            if Session.adb(["-s", serial, "shell", "getprop", "service.adb.tcp.port"]) != "5555" {
                _ = Session.adb(["-s", serial, "tcpip", "5555"])
            }
        }
    }

    func askNotifications() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { _, _ in }
        if notifications == false, let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }
    func askBluetooth() {
        if bluetooth == false, let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Bluetooth") {
            NSWorkspace.shared.open(url); return
        }
        central = CBCentralManager(delegate: nil, queue: nil)   // shows macOS's Bluetooth permission prompt
        _ = IOBluetoothDevice.pairedDevices()
    }
    func openBluetoothSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.BluetoothSettings") { NSWorkspace.shared.open(url) }
    }

    // Everything on from the start (the Bluetooth-only rule only if the phone is actually paired, so it can't lock
    // you out).
    func applyDefaults(_ c: Companion) {
        c.notify = true
        c.previews = true
        c.callAudioOn = true
        c.silencePhone = true
        Audio.boostOn = true
        c.requireBluetooth = phonePairedBT
        c.setLogin(true)
        settingsApplied = true
    }
}

struct OnboardingView: View {
    @ObservedObject var model: OnboardingModel
    var companion: Companion
    var finish: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            ZStack {
                page(model.page)
                    .id(model.page)
                    .transition(.asymmetric(
                        insertion: .opacity.combined(with: .offset(x: model.forward ? 24 : -24)),
                        removal: .opacity.combined(with: .offset(x: model.forward ? -24 : 24))))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
            footer
        }
        .frame(width: 540, height: 660)
    }

    @ViewBuilder private func page(_ i: Int) -> some View {
        switch i {
        case 0: WelcomePage()
        case 1: ConnectPage(model: model)
        case 2: PermissionsPage(model: model)
        case 3: SettingsPage(model: model, companion: companion)
        default: DonePage()
        }
    }

    // Apple's welcome-sheet footer: one wide button, and a quiet Back link under it.
    private var footer: some View {
        VStack(spacing: 10) {
            Button {
                if model.page == model.pages - 1 { finish() }
                else {
                    if model.page == 3 && !model.settingsApplied { model.applyDefaults(companion) }
                    model.next()
                }
            } label: { Text(primaryTitle).frame(maxWidth: .infinity) }
                .keyboardShortcut(.defaultAction)
                .modifier(GlassButton(prominent: true))
                .controlSize(.large)
                .frame(width: 300)
            Button("Back") { model.back() }
                .keyboardShortcut("[", modifiers: .command)
                .buttonStyle(.link)
                .font(.system(size: 12))
                .opacity(model.page == 0 ? 0 : 1)
                .disabled(model.page == 0)
        }
        .padding(.bottom, 20).padding(.top, 8)
    }

    private var primaryTitle: String {
        switch model.page {
        case 0: return "Get Started"
        case 1:
            if case .connected = model.phone { return "Continue" }
            return "Set Up Later"
        case model.pages - 1: return "Open My Phone"
        default: return "Continue"
        }
    }
}

private struct GlassButton: ViewModifier {
    var prominent: Bool
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            if prominent { content.buttonStyle(.glassProminent) } else { content.buttonStyle(.glass) }
        } else {
            if prominent { content.buttonStyle(.borderedProminent) } else { content.buttonStyle(.bordered) }
        }
    }
}

// System Settings look: grouped, inset rounded section (falls back to a plain rounded box before macOS 13).
private struct Grouped<Content: View>: View {
    @ViewBuilder var content: () -> Content
    var body: some View {
        if #available(macOS 13.0, *) {
            Form { Section { content() } }
                .formStyle(.grouped)
                .scrollDisabled(true)
                .scrollContentBackground(.hidden)
        } else {
            VStack(spacing: 0) { content() }
                .padding(.vertical, 4)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .padding(.horizontal, 20)
        }
    }
}

// Coloured rounded-square symbol, as in System Settings.
private struct SettingsIcon: View {
    var symbol: String, color: Color
    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 26, height: 26)
            .background(LinearGradient(colors: [color.opacity(0.85), color], startPoint: .top, endPoint: .bottom), in: RoundedRectangle(cornerRadius: 6.5, style: .continuous))
    }
}

private struct PageHeader: View {
    var symbol: String, color: Color, title: String, subtitle: String
    var compact = false
    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: compact ? 34 : 42, weight: .regular))
                .foregroundStyle(Color.accentColor)
                .frame(height: compact ? 40 : 50)
                .padding(.bottom, 4)
            Text(title).font(.system(size: 24, weight: .bold))
            Text(subtitle).font(.system(size: 13)).foregroundStyle(.secondary)
                .multilineTextAlignment(.center).frame(maxWidth: 400)
        }
        .padding(.top, compact ? 26 : 40).padding(.bottom, 6)
    }
}

// MARK: pages

// Welcome, as in Apple's own apps on first launch: app icon, title, what you get.
private struct WelcomePage: View {
    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 30)
            Image(nsImage: NSApp.applicationIconImage)
                .resizable().interpolation(.high)
                .frame(width: 96, height: 96)
            Text("Welcome to Paired")
                .font(.system(size: 28, weight: .bold))
                .padding(.top, 14)
            VStack(alignment: .leading, spacing: 22) {
                Feature(symbol: "rectangle.on.rectangle", title: "Your Phone in a Window",
                        text: "Use your Android phone's apps with your Mac's trackpad and keyboard.")
                Feature(symbol: "phone", title: "Calls on Your Mac",
                        text: "Your Mac rings when your phone does. Answer and hear the caller right here.")
                Feature(symbol: "bell.badge", title: "Notifications",
                        text: "Notifications from your phone appear on your Mac, and clear together.")
                Feature(symbol: "doc.on.clipboard", title: "Clipboard and Files",
                        text: "Copy on one and paste on the other. Drop files on your phone to send them.")
            }
            .padding(.top, 34)
            Spacer(minLength: 16)
        }
        .padding(.horizontal, 56)
    }
}

// A feature row as in Apple's welcome sheets: tinted symbol, bold title, grey description.
private struct Feature: View {
    var symbol: String, title: String, text: String
    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            Image(systemName: symbol)
                .font(.system(size: 26, weight: .regular))
                .foregroundStyle(Color.accentColor)
                .frame(width: 40)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(text).font(.system(size: 13)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

// One row of a checklist: icon, title and detail, then a status or action.
private struct CheckRow<Trailing: View>: View {
    var symbol: String, color: Color
    var title: String, detail: String
    @ViewBuilder var trailing: () -> Trailing
    var body: some View {
        HStack(spacing: 12) {
            SettingsIcon(symbol: symbol, color: color)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13))
                Text(detail).font(.system(size: 11)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            trailing()
        }
        .padding(.vertical, 3)
    }
}

private struct StatusMark: View {
    var done: Bool?
    var body: some View {
        if done == true {
            Image(systemName: "checkmark.circle.fill").font(.system(size: 17)).foregroundStyle(.green)
        } else if done == false {
            Image(systemName: "exclamationmark.circle.fill").font(.system(size: 17)).foregroundStyle(.orange)
        } else {
            ProgressView().controlSize(.small)
        }
    }
}

private struct ConnectPage: View {
    @ObservedObject var model: OnboardingModel
    private let install = "brew install scrcpy android-platform-tools"
    var body: some View {
        VStack(spacing: 0) {
            PageHeader(symbol: "cable.connector", color: .blue, title: "Connect Your Phone",
                       subtitle: "Plug it in once with a USB cable. After that it works wirelessly.")
            Grouped {
                CheckRow(symbol: "wrench.and.screwdriver.fill", color: .gray, title: "Phone tools",
                         detail: model.toolsOK ? "Installed" : "Install them with Homebrew, then come back.") {
                    if model.toolsOK { StatusMark(done: true) } else {
                        Button(model.copied ? "Copied" : "Copy Command") {
                            NSPasteboard.general.clearContents(); NSPasteboard.general.setString(install, forType: .string)
                            model.copied = true
                        }
                    }
                }
                CheckRow(symbol: "smartphone", color: .green, title: phoneTitle, detail: phoneDetail) {
                    StatusMark(done: phoneDone)
                }
                if phoneDone == true && model.controlBlocked == true {
                    CheckRow(symbol: "hand.raised.fill", color: .orange, title: "Allow control from this Mac",
                             detail: "In Developer options, switch on USB debugging (Security settings) on Xiaomi, or Disable permission monitoring on OPPO.") {
                        StatusMark(done: false)
                    }
                }
                if phoneDone != true {
                    VStack(alignment: .leading, spacing: 6) {
                        step(1, "On the phone, open Settings, then About phone.")
                        step(2, "Tap Build number 7 times to turn on Developer options.")
                        step(3, "In Developer options, turn on USB debugging.")
                        step(4, "Plug the phone into this Mac and tap Allow.")
                    }
                    .padding(.vertical, 4)
                }
            }
            .frame(width: 480)
            Spacer()
        }
    }
    private var phoneDone: Bool? {
        switch model.phone { case .connected: return true; case .unauthorized: return false; case .looking: return nil }
    }
    private var phoneTitle: String {
        if case .connected(let n) = model.phone { return "Connected to \(n)" }
        return model.phone == .unauthorized ? "Tap Allow on your phone" : "Waiting for your phone"
    }
    private var phoneDetail: String {
        switch model.phone {
        case .connected: return "Wireless access is set up, so you can unplug it any time."
        case .unauthorized: return "Your phone is asking whether to allow USB debugging from this Mac."
        case .looking: return "Plug it in with USB debugging turned on."
        }
    }
    private func step(_ n: Int, _ t: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text("\(n)").font(.system(size: 11, weight: .semibold)).foregroundStyle(.secondary)
                .frame(width: 18, height: 18).background(Color.primary.opacity(0.08), in: Circle())
            Text(t).font(.system(size: 12))
        }
    }
}

private struct PermissionsPage: View {
    @ObservedObject var model: OnboardingModel
    var body: some View {
        VStack(spacing: 0) {
            PageHeader(symbol: "lock.shield.fill", color: .indigo, title: "Allow on Your Mac",
                       subtitle: "So your phone's notifications and calls can reach you here.")
            Grouped {
                CheckRow(symbol: "bell.badge.fill", color: .red, title: "Notifications",
                         detail: model.notifications == false ? "Off. Turn on Paired in Notifications settings." : "Phone notifications and calls appear on your Mac.") {
                    if model.notifications == true { StatusMark(done: true) }
                    else { Button(model.notifications == false ? "Open Settings" : "Allow") { model.askNotifications() } }
                }
                CheckRow(symbol: "dot.radiowaves.left.and.right", color: .blue, title: "Bluetooth",
                         detail: model.bluetooth == false ? "Off. Allow Paired in Privacy & Security." : "Knows when your phone is nearby, like Continuity.") {
                    if model.bluetooth == true { StatusMark(done: true) }
                    else { Button(model.bluetooth == false ? "Open Settings" : "Allow") { model.askBluetooth() } }
                }
                CheckRow(symbol: "link", color: .teal, title: "Phone paired with this Mac",
                         detail: model.phonePairedBT ? "Paired over Bluetooth." : "Optional. Pair it in Bluetooth settings so Paired works only when it's near you.") {
                    if model.phonePairedBT { StatusMark(done: true) }
                    else { Button("Bluetooth Settings…") { model.openBluetoothSettings() } }
                }
            }
            .frame(width: 480)
            Spacer()
        }
    }
}

// Real switches, all on from the start; change them later from the menu bar.
private struct SettingsPage: View {
    @ObservedObject var model: OnboardingModel
    var companion: Companion
    var body: some View {
        VStack(spacing: 0) {
            PageHeader(symbol: "switch.2", color: .gray, title: "Everything's On",
                       subtitle: "Paired works best with all of these. You can change them any time from the menu bar.",
                       compact: true)
            Grouped {
                toggle("power", .gray, "Open at Login", "Starts quietly in the menu bar.",
                       get: { companion.loginEnabled }, set: { companion.setLogin($0) })
                toggle("bell.fill", .red, "Phone Notifications", "Shown on your Mac.",
                       get: { companion.notify }, set: { companion.notify = $0 })
                toggle("text.bubble.fill", .blue, "Message Previews", "Show what notifications say.",
                       get: { companion.previews }, set: { companion.previews = $0 })
                toggle("phone.arrow.down.left.fill", .green, "Silence Phone When Mac Rings", "Calls happen on your Mac.",
                       get: { companion.silencePhone }, set: { companion.silencePhone = $0 })
                toggle("speaker.wave.2.fill", .pink, "Call Audio on Mac", "Hear callers on your Mac.",
                       get: { companion.callAudioOn }, set: { companion.callAudioOn = $0 })
                toggle("speaker.plus.fill", .orange, "Louder Phone Sound", "Brings phone audio up to Mac level.",
                       get: { Audio.boostOn }, set: { Audio.boostOn = $0 })
                toggle("dot.radiowaves.left.and.right", .blue, "Only When Nearby",
                       model.phonePairedBT ? "Works while your phone is in Bluetooth range." : "Needs your phone paired over Bluetooth.",
                       get: { companion.requireBluetooth }, set: { companion.requireBluetooth = $0 })
                    .disabled(!model.phonePairedBT)
            }
            .frame(width: 480)
            Spacer()
        }
        .onAppear { if !model.settingsApplied { model.applyDefaults(companion) } }
    }
    private func toggle(_ s: String, _ c: Color, _ t: String, _ d: String,
                        get: @escaping () -> Bool, set: @escaping (Bool) -> Void) -> some View {
        Toggle(isOn: Binding(get: get, set: { set($0); model.objectWillChange.send() })) {
            HStack(spacing: 12) {
                SettingsIcon(symbol: s, color: c)
                VStack(alignment: .leading, spacing: 1) {
                    Text(t).font(.system(size: 13))
                    Text(d).font(.system(size: 11)).foregroundStyle(.secondary)
                }
            }
        }
        .toggleStyle(.switch)
    }
}

private struct DonePage: View {
    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 30)
            Image(systemName: "checkmark.circle")
                .font(.system(size: 56, weight: .regular))
                .foregroundStyle(Color.accentColor)
            Text("You're All Set").font(.system(size: 28, weight: .bold)).padding(.top, 14)
            VStack(alignment: .leading, spacing: 22) {
                Feature(symbol: "menubar.rectangle", title: "Everything in the Menu Bar",
                        text: "Click the phone icon in the menu bar for calls, sharing and settings.")
                Feature(symbol: "phone.arrow.up.right", title: "Make a Call",
                        text: "Press ⌘K in Paired, or click any phone number on your Mac.")
                Feature(symbol: "hand.raised", title: "Pick Up Your Phone",
                        text: "It takes over. Lock it again and your Mac carries on.")
            }
            .padding(.top, 34)
            Spacer(minLength: 16)
        }
        .padding(.horizontal, 56)
    }
}

// MARK: window

final class OnboardingWindow: NSObject, NSWindowDelegate {
    let model = OnboardingModel()
    private var window: NSWindow?
    var onFinish: (() -> Void)?

    static var needed: Bool { !UserDefaults.standard.bool(forKey: "onboarded") }

    func show(app: App, companion: Companion) {
        model.app = app
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 540, height: 660),
                             styleMask: [.titled, .closable, .fullSizeContentView], backing: .buffered, defer: false)
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
            w.isMovableByWindowBackground = true
            w.isReleasedWhenClosed = false
            w.delegate = self
            w.contentView = NSHostingView(rootView: OnboardingView(model: model, companion: companion, finish: { [weak self] in self?.finish() }))
            w.setContentSize(NSSize(width: 540, height: 660))
            w.center()
            window = w
        }
        model.page = 0
        model.start()
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    private func finish() {
        UserDefaults.standard.set(true, forKey: "onboarded")
        window?.close()
        onFinish?()
    }

    func windowWillClose(_ notification: Notification) {
        model.stop()
        UserDefaults.standard.set(true, forKey: "onboarded")   // closing it counts as done; Set Up Paired… reopens it
    }
}
