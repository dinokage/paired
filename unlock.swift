// Unlock the phone from the Mac. ⌘U brings up the phone's PIN or password screen. If you chose to save it, Paired
// asks for Touch ID (or your Mac password) and types it for you, through the same channel as your own typing.
import AppKit
import CryptoKit
import LocalAuthentication
import Security

// The saved PIN, in the Mac's login keychain, one per phone. It is tied to the pairing secret on the phone (see
// Session.tokenPath): a serial number can be faked, so it alone never gets the PIN.
enum UnlockStore {
    static func fingerprint(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    // The pairing secret the phone holds right now. nil: none, or it can't be read.
    static func phoneFingerprint(_ serial: String) -> String? {
        let t = Session.adb(["-s", serial, "shell", "cat \(Session.tokenPath) 2>/dev/null"], timeout: 8)
        return t.count < 32 ? nil : fingerprint(t)
    }
    static func savedFingerprint(_ phone: String) -> String? {
        var q = query(phone); q[kSecReturnAttributes] = true
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess else { return nil }
        return (out as? [String: Any])?[kSecAttrComment as String] as? String
    }
    private static func query(_ phone: String) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: "io.github.mr-robot6967.paired.unlock", kSecAttrAccount: phone]
    }
    static func has(_ phone: String) -> Bool {
        var q = query(phone); q[kSecReturnAttributes] = true
        return SecItemCopyMatching(q as CFDictionary, nil) == errSecSuccess
    }
    static func load(_ phone: String) -> String? {
        var q = query(phone); q[kSecReturnData] = true
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }
    static func save(_ pin: String, _ phone: String, fingerprint: String) -> Bool {
        delete(phone)
        var q = query(phone); q[kSecValueData] = Data(pin.utf8); q[kSecAttrLabel] = "Paired: phone unlock"; q[kSecAttrComment] = fingerprint
        return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
    }
    static func delete(_ phone: String) { SecItemDelete(query(phone) as CFDictionary) }
}

extension Companion {
    var unlockID: String? { UserDefaults.standard.string(forKey: "phoneSerial") }
    var unlockSaved: Bool { unlockID.map(UnlockStore.has) ?? false }

    @objc func setUpUnlock() {
        guard let phone = unlockID, let serial else {
            unlockNotice("Phone not connected", "Connect your phone (once with a cable), then set up unlock.")
            return
        }
        // Paired lives in the menu bar, and macOS keeps such apps' dialogs behind other windows: become a normal app
        // for the moment and float the dialog, so you actually see it.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        defer { if app?.mirror?.isVisible != true { NSApp.setActivationPolicy(.accessory) } }
        let a = NSAlert()
        a.window.level = .floating
        a.messageText = "Unlock your phone with Touch ID"
        a.informativeText = "Enter your phone's PIN or password. It is saved in this Mac's keychain, and anyone who can get into your Mac account may be able to read it. Patterns aren't supported."
        let first = NSSecureTextField(frame: NSRect(x: 0, y: 30, width: 240, height: 24))
        let again = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        first.placeholderString = "PIN or password"
        again.placeholderString = "Once more"
        first.nextKeyView = again
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 240, height: 54))
        box.addSubview(first); box.addSubview(again)
        a.accessoryView = box
        a.addButton(withTitle: "Save")
        a.addButton(withTitle: "Cancel")
        a.window.initialFirstResponder = first
        guard a.runModal() == .alertFirstButtonReturn else { return }
        // A typo would spend an unlock attempt on the phone, so insist both match.
        guard first.stringValue == again.stringValue, PhoneOutput.validPIN(first.stringValue) else {
            unlockNotice("Not saved", "The two entries must match: 4 to 32 characters, without accents or emoji.")
            return
        }
        guard let print = UnlockStore.phoneFingerprint(serial) else {
            unlockNotice("Not saved", "Plug your phone in with a cable once, then try again.")
            return
        }
        let ok = UnlockStore.save(first.stringValue, phone, fingerprint: print)
        unlockNotice(ok ? "Phone unlock is on" : "Not saved",
                     ok ? "Press ⌘U while your phone is locked." : "The keychain refused to store it.")
    }

    @objc func forgetUnlock() {
        if let phone = unlockID { UnlockStore.delete(phone) }
    }

    @objc func unlockPhone() {
        guard !unlocking else { return }
        unlocking = true
        app?.openMirror()
        waitForMirror(tries: 40)
    }

    // The mirror may still be connecting.
    private func waitForMirror(tries: Int) {
        if let s = app?.session, s.frames > 0 {
            DispatchQueue.global(qos: .userInitiated).async { self.unlock(s) }
        } else if tries > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.waitForMirror(tries: tries - 1) }
        } else {
            unlocking = false
            clog("unlock: the mirror didn't start, gave up")
        }
    }

    private func unlock(_ s: Session) {
        defer { DispatchQueue.main.async { self.unlocking = false } }
        func shell(_ c: String) -> String { Session.adb(["-s", s.serial, "shell", c], timeout: 8) }
        func locked() -> Bool? { PhoneOutput.lockScreenShowing(shell("dumpsys window policy | grep -E '^ *showing='")) }
        // The mirror is still the one we started with (you haven't picked the phone up or closed the window).
        func current() -> Bool { DispatchQueue.main.sync { app?.session === s } }
        func showKeypad() { _ = shell("input keyevent 224; wm dismiss-keyguard") }

        guard locked() == true else { clog("unlock: phone isn't locked"); return }
        // After a restart, Android wants the PIN typed by you: go on only if it clearly says you have.
        let ready = PhoneOutput.unlockedSinceRestart(shell("dumpsys user | grep 'State:'"))
        guard let phone = DispatchQueue.main.sync(execute: { unlockID }), let saved = UnlockStore.savedFingerprint(phone),
              ready, UnlockStore.phoneFingerprint(s.serial) == saved else {
            clog("unlock: no usable saved PIN (saved: \(DispatchQueue.main.sync { self.unlockSaved }), unlocked since restart: \(ready)); showing the keypad")
            showKeypad()
            return
        }
        clog("unlock: asking for Touch ID")

        let done = DispatchSemaphore(value: 0)
        var allowed = false
        let context = LAContext()   // kept alive until answered: releasing it cancels the prompt
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "unlock your phone") { ok, _ in
            allowed = ok; done.signal()
        }
        if done.wait(timeout: .now() + 60) == .timedOut { context.invalidate(); clog("unlock: Touch ID timed out"); return }
        guard allowed else { clog("unlock: Touch ID cancelled"); showKeypad(); return }
        guard current(), UnlockStore.phoneFingerprint(s.serial) == saved, let pin = UnlockStore.load(phone) else {
            clog("unlock: mirror changed or the saved PIN couldn't be read"); showKeypad(); return
        }

        showKeypad()
        usleep(600_000)
        // The PIN pad may not be up yet: face unlock can scan first. Look for it, swiping up (like a finger) if
        // it hasn't appeared. A key sent before the keypad is up gets swallowed.
        let screen = PhoneOutput.screenSize(shell("wm size"))
        var pad: (x: Double, y: Double, w: Double, h: Double)?
        var passcodeUp = false
        for attempt in 0 ..< 7 {
            let xml = shell("uiautomator dump /sdcard/.paired-kg.xml >/dev/null 2>&1; cat /sdcard/.paired-kg.xml; rm -f /sdcard/.paired-kg.xml")
            if PhoneOutput.passcodeScreenUp(xml) { pad = PhoneOutput.customKeypad(xml); passcodeUp = true; break }
            if let screen {   // swipe up right away: some phones (ColorOS while mirroring) keep the PIN pad behind it
                let x = Int(screen.w / 2)
                _ = shell("input -d 0 swipe \(x) \(Int(screen.h * 0.85)) \(x) \(Int(screen.h * 0.35)) 180")
            }
            usleep(700_000)
        }
        // Never spend the one attempt unless a PIN or password entry is actually on screen.
        guard passcodeUp else { clog("unlock: the PIN pad didn't appear, nothing typed (saved PIN kept)"); return }
        // Only type into the lock screen, never into an app that is showing.
        func atLockScreen() -> Bool {
            locked() == true && PhoneOutput.lockScreenHasFocus(shell("dumpsys window | grep -E 'mCurrentFocus=|mFocusedWindow='")) && current()
        }
        clog("unlock: PIN pad \(pad == nil ? "standard or not found" : "custom (tapping)")")
        guard atLockScreen() else { clog("unlock: lock screen doesn't have focus, nothing typed"); return }
        // One attempt only: repeating a wrong PIN can lock the phone out or wipe it. From the first key on, the PIN
        // is kept only if the phone is seen to unlock, however this ends.
        defer {
            if locked() != false {
                UnlockStore.delete(phone)
                clog("unlock from the Mac failed: saved PIN removed")
                DispatchQueue.main.async {
                    self.unlockNotice("Phone didn't unlock", "Paired removed the saved PIN so it won't try again. Set it up again from the menu bar.")
                }
            }
        }
        // Enter it on the phone's own screen (display 0). Not through the mirror: on Android 15+ the mirror is a
        // separate display whose copy of the lock screen drops all input (DROP_INPUT, SENSITIVE_FOR_PRIVACY).
        // One `input` command per character; apps can't see other processes, only adb/root could.
        for c in pin {
            guard current() else { return }
            if let pad, let d = Int(String(c)), let p = PhoneOutput.keypadCenter(d, in: pad) {
                _ = shell("input -d 0 tap \(Int(p.x)) \(Int(p.y))")   // custom keypad (ColorOS): tap the digit
            } else if let d = Int(String(c)) {
                _ = shell("input -d 0 keyevent \(7 + d)")              // KEYCODE_0 ... KEYCODE_9
            } else {
                _ = shell("input -d 0 text \(PhoneOutput.shellQuote(String(c)))")
            }
            usleep(120_000)
        }
        usleep(1_500_000)
        // Some phones submit on the last digit; the others need Return. Never send it to an app.
        if atLockScreen() { _ = shell("input -d 0 keyevent 66") }
        for _ in 0 ..< 6 {
            usleep(500_000)
            if locked() == false { clog("phone unlocked from the Mac"); return }
        }
    }

    // ⌘L: like pressing the phone's power button, screen off and locked.
    @objc func lockPhone() {
        guard let s = app?.session ?? link else { return }
        DispatchQueue.main.async { s.key(223) }   // KEYCODE_SLEEP
        clog("phone locked from the Mac")
    }

    private func unlockNotice(_ title: String, _ body: String) {
        post(id: "unlock", title: title, subtitle: "", body: body, category: "app", package: nil, sound: false)
    }
}
