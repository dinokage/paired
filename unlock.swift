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
        guard !unlocking, let serial = app?.session?.serial ?? serial else { return }
        guard callState == 0 else { clog("unlock: not during a call"); return }   // a swipe on the call screen answers it
        unlocking = true
        unlockCancelled = false
        let mirror = app?.session   // if the mirror is open, it must stay the same one (you haven't picked the phone up)
        DispatchQueue.global(qos: .userInitiated).async { self.unlock(serial: serial, mirror: mirror) }
    }

    // Fast path: the keypad is brought up while you answer Touch ID, the PIN goes in as one command, and the
    // result is checked every 0.2 s. Every safety check stays: one attempt, typed only into the lock screen,
    // only after Touch ID, only with a matching pairing secret.
    private func unlock(serial: String, mirror: Session?) {
        let started = Date()
        defer { DispatchQueue.main.async { self.unlocking = false } }
        func shell(_ c: String) -> String { Session.adb(["-s", serial, "shell", c], timeout: 8) }
        // Checked on the phone right before every wake, swipe, tap or key: a swipe on a ringing call answers it,
        // taps land on the call screen. Any call, ringing or active, stops the unlock.
        let callGuard = "dumpsys telephony.registry 2>/dev/null | grep -qE \"mCallState=[12]\" && { echo PAIRED_CALL; exit; }; "
        func locked() -> Bool? { PhoneOutput.lockScreenShowing(shell("dumpsys window policy | grep -E '^ *showing='")) }
        func current() -> Bool { guard let mirror else { return true }; return DispatchQueue.main.sync { app?.session === mirror } }
        func showKeypad() {   // wake, open the PIN screen, and swipe it into view (ColorOS keeps it behind while mirroring)
            let size = PhoneOutput.screenSize(shell("wm size"))
            let x = Int((size?.w ?? 1080) / 2), h = size?.h ?? 2400
            _ = shell("\(callGuard)(cmd power wakeup 0 >/dev/null 2>&1 || input keyevent 224); wm dismiss-keyguard; input -d 0 swipe \(x) \(Int(h * 0.85)) \(x) \(Int(h * 0.35)) 120")
        }

        // One round trip for the checks: lock screen, unlocked since restart, pairing secret.
        let parts = shell("dumpsys window policy | grep -E '^ *showing='; echo @@; dumpsys user | grep 'State:'; echo @@; cat \(Session.tokenPath) 2>/dev/null")
            .components(separatedBy: "@@")
        guard parts.count == 3, PhoneOutput.lockScreenShowing(parts[0]) == true else { clog("unlock: phone isn't locked"); return }
        let ready = PhoneOutput.unlockedSinceRestart(parts[1])
        let token = parts[2].trimmingCharacters(in: .whitespacesAndNewlines)
        guard let phone = DispatchQueue.main.sync(execute: { unlockID }), let saved = UnlockStore.savedFingerprint(phone),
              ready, token.count >= 32, UnlockStore.fingerprint(token) == saved else {
            clog("unlock: no usable saved PIN (unlocked since restart: \(ready)); showing the keypad")
            showKeypad()
            return
        }

        // Ask for Touch ID, and meanwhile bring up the keypad (that reveals nothing).
        clog("unlock: asking for Touch ID")
        let done = DispatchSemaphore(value: 0)
        var allowed = false
        let context = LAContext()   // kept alive until answered: releasing it cancels the prompt
        DispatchQueue.main.sync { unlockPrompt = context }
        defer { DispatchQueue.main.async { if self.unlockPrompt === context { self.unlockPrompt = nil } } }
        var callHit = false
        // Always asks: your fingerprint (or Mac password) every time, never an earlier Touch ID reused.
        let policy: LAPolicy = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
            ? .deviceOwnerAuthenticationWithBiometrics : .deviceOwnerAuthentication
        context.localizedFallbackTitle = "Use Password"
        context.evaluatePolicy(policy, localizedReason: "unlock your phone") { ok, err in
            if !ok, policy == .deviceOwnerAuthenticationWithBiometrics, (err as? LAError)?.code == .userFallback {
                // "Use Password": ask with the Mac password instead.
                context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "unlock your phone") { ok2, _ in
                    allowed = ok2; done.signal()
                }
                return
            }
            allowed = ok; done.signal()
        }
        let screen = PhoneOutput.screenSize(shell("wm size"))
        let padKey = "keypad.\(phone).\(screen.map { "\(Int($0.w))x\(Int($0.h))" } ?? "?")"
        func dump() -> String { shell("uiautomator dump /sdcard/.paired-kg.xml >/dev/null 2>&1; cat /sdcard/.paired-kg.xml; rm -f /sdcard/.paired-kg.xml") }
        func learnPad() -> (known: Bool, pad: (x: Double, y: Double, w: Double, h: Double)?) {   // ~1-2 s, while Touch ID asks
            var xml = dump()
            // Face-scan mode (ColorOS, after the phone has slept): the number pad only appears once
            // "Enter password" is tapped. Tap it (only that button, read from the screen just now), then look again.
            if let b = PhoneOutput.passwordButtonCenter(xml) {
                if shell("\(callGuard)input -d 0 tap \(Int(b.x)) \(Int(b.y))").contains("PAIRED_CALL") { return (false, nil) }
                clog("unlock: PIN screen was in face-scan mode; opened the number pad")
                for _ in 0 ..< 6 {
                    usleep(250_000)
                    xml = dump()
                    if PhoneOutput.passcodeScreenUp(xml) { break }
                }
            }
            guard PhoneOutput.passcodeScreenUp(xml) else { return (false, nil) }
            let pad = PhoneOutput.customKeypad(xml)
            UserDefaults.standard.set(PhoneOutput.encodeKeypad(pad), forKey: padKey)
            UserDefaults.standard.set(PhoneOutput.pinLength(xml), forKey: padKey + ".len")   // 0: any length
            return (true, pad)
        }
        func prepare() -> (up: Bool, pad: (x: Double, y: Double, w: Double, h: Double)?) {
            guard let screen else { return (false, nil) }
            let x = Int(screen.w / 2)
            // Fast path, one round trip: wake, open the PIN screen, swipe up (ColorOS keeps it behind the lock screen
            // while mirroring), and wait on the phone for SystemUI to report it up.
            let out = shell("""
                \(callGuard)(cmd power wakeup 0 >/dev/null 2>&1 || input keyevent 224); wm dismiss-keyguard; input -d 0 swipe \(x) \(Int(screen.h * 0.85)) \(x) \(Int(screen.h * 0.35)) 120
                for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25; do
                  s=$(dumpsys activity service com.android.systemui/.SystemUIService LockIconViewController 2>/dev/null | grep -m1 mIsBouncerShowing)
                  f=$(dumpsys activity service com.android.systemui/.SystemUIService DeviceEntryFaceAuthRepositoryImpl 2>/dev/null | grep -m1 _isAuthRunning)
                  case "$s" in "") echo PAIRED_NOSIGNAL; break;; esac
                  case "$s$f" in *true*true*) ;; *true*) echo PAIRED_UP; break;; esac
                  sleep 0.15
                done
                """)
            if out.contains("PAIRED_CALL") { clog("unlock: a call is ringing or active, stopped"); callHit = true; return (false, nil) }
            if out.contains("PAIRED_UP") {
                // Always look: whether the number pad is actually on screen depends on the phone's mode (face scan or
                // not). Typing at remembered positions on a screen without the pad was why sleeping phones failed.
                let learned = learnPad()
                return (learned.known, learned.pad)
            }
            if out.contains("PAIRED_NOSIGNAL") {
                // Phones that don't report it: look at the screen instead (slower).
                for _ in 0 ..< 5 {
                    let learned = learnPad()
                    if learned.known { return (true, learned.pad) }
                    if shell("\(callGuard)input -d 0 swipe \(x) \(Int(screen.h * 0.85)) \(x) \(Int(screen.h * 0.35)) 150").contains("PAIRED_CALL") { return (false, nil) }
                    usleep(350_000)
                }
            }
            return (false, nil)
        }
        var keypad = prepare()
        if callHit { context.invalidate(); return }   // closes the Touch ID prompt too
        var preparedAt = Date()   // the PIN screen was reported up at (about) this moment
        clog(String(format: "unlock: keypad %@ after %.1f s", keypad.up ? "ready" : "not ready", preparedAt.timeIntervalSince(started)))
        if done.wait(timeout: .now() + 60) == .timedOut { context.invalidate(); clog("unlock: Touch ID timed out"); return }
        guard allowed else { clog("unlock: Touch ID cancelled"); return }
        let approved = Date()
        clog(String(format: "unlock: Touch ID approved after %.1f s", approved.timeIntervalSince(started)))
        guard current(), UnlockStore.phoneFingerprint(serial) == saved, let pin = UnlockStore.load(phone) else {
            clog("unlock: mirror changed or the saved PIN couldn't be read"); return
        }
        // The keypad may have closed while you took your time with Touch ID.
        if !keypad.up || Date().timeIntervalSince(preparedAt) > 8 {
            let t = Date()
            keypad = prepare(); preparedAt = Date()   // reset: the PIN screen just came up again
            clog(String(format: "unlock: keypad prepared again: %@ in %.1f s", keypad.up ? "ready" : "not ready", preparedAt.timeIntervalSince(t)))
        }
        // Never spend the one attempt unless a PIN or password entry is actually on screen.
        guard keypad.up else { clog("unlock: the PIN pad didn't appear, nothing typed (saved PIN kept)"); return }
        // Only type into the lock screen, never into an app that is showing (one round trip).
        func atLockScreen() -> Bool {
            let out = shell("dumpsys window policy | grep -E '^ *showing='; dumpsys window | grep -E 'mCurrentFocus=|mFocusedWindow='; dumpsys activity service com.android.systemui/.SystemUIService LockIconViewController 2>/dev/null | grep -m1 mIsBouncerShowing")
            return PhoneOutput.lockScreenShowing(out) == true && PhoneOutput.lockScreenHasFocus(out)
                && PhoneOutput.bouncerShowing(out) != false && current()   // nil: phone doesn't report it, rely on the rest
        }
        let wanted = UserDefaults.standard.integer(forKey: padKey + ".len")
        if wanted > 0, keypad.pad != nil, pin.count != wanted {
            clog("unlock: the saved PIN's length doesn't match this phone's \(wanted)-digit PIN pad, nothing typed")
            UnlockStore.delete(phone)
            DispatchQueue.main.async {
                self.unlockNotice("Saved PIN doesn't fit", "Your phone asks for a \(wanted)-digit PIN. Set up Touch ID Unlock again with that PIN.")
            }
            return
        }
        guard atLockScreen() else { clog("unlock: lock screen doesn't have focus, nothing typed"); return }
        guard !DispatchQueue.main.sync(execute: { unlockCancelled }) else { clog("unlock: cancelled (phone locked from the Mac)"); return }
        let failedBefore = PhoneOutput.failedAttempts(shell("dumpsys lock_settings | grep FailedAttempts"))
        // One attempt only: repeating a wrong PIN can lock the phone out or wipe it. From the first key on, the PIN
        // is kept only if the phone is seen to unlock, however this ends.
        defer {
            if locked() != false {
                // Only throw the PIN away if the phone actually counted a wrong attempt. If its count didn't move, the
                // PIN never reached the keypad (e.g. it closed meanwhile): keep it. Phones that don't report a count:
                // assume the worst, as before.
                let failedAfter = PhoneOutput.failedAttempts(shell("dumpsys lock_settings | grep FailedAttempts"))
                if let before = failedBefore, let after = failedAfter, after <= before {
                    clog("unlock from the Mac didn't go through; the phone counted no wrong attempt, so the PIN is kept")
                    DispatchQueue.main.async { self.unlockNotice("Phone didn't unlock", "Try again with ⌥⌘U.") }
                } else {
                    UnlockStore.delete(phone)
                    clog("unlock from the Mac failed: saved PIN removed")
                    DispatchQueue.main.async {
                        self.unlockNotice("Phone didn't unlock", "Paired removed the saved PIN so it won't try again. Set it up again from the menu bar.")
                    }
                }
            }
        }
        // On the phone's own screen (display 0), not through the mirror: on Android 15+ the mirror is a separate
        // display whose copy of the lock screen drops all input. One command; apps can't see it, only adb/root could.
        let keys = pin.map { c -> String in
            if let pad = keypad.pad, let d = Int(String(c)), let p = PhoneOutput.keypadCenter(d, in: pad) {
                return "input -d 0 tap \(Int(p.x)) \(Int(p.y))"            // custom keypad (ColorOS): tap the digit
            } else if let d = Int(String(c)) {
                return "input -d 0 keyevent \(7 + d)"                      // KEYCODE_0 ... KEYCODE_9
            }
            return "input -d 0 text \(PhoneOutput.shellQuote(String(c)))"
        }
        // Face unlock: waking the phone starts a face scan, and taps made while it runs (or as it fails) are lost.
        func waitForFaceScan() {
            for _ in 0 ..< 20 {
                let f = shell("dumpsys activity service com.android.systemui/.SystemUIService DeviceEntryFaceAuthRepositoryImpl 2>/dev/null | grep -m1 _isAuthRunning")
                guard f.contains("true") else { return }
                usleep(150_000)
            }
        }
        func typeAndWait() -> Bool {
            waitForFaceScan()
            // The PIN screen is reported up as soon as it starts sliding in; keys pressed before it settles are lost.
            let settle = 0.7 - Date().timeIntervalSince(preparedAt)
            if settle > 0 { usleep(useconds_t(settle * 1_000_000)) }
            let typedAt = Date()
            if shell(callGuard + keys.joined(separator: "; ")).contains("PAIRED_CALL") {
                clog("unlock: a call is ringing or active, nothing typed"); return false
            }
            clog(String(format: "unlock: PIN entered %.1f s after Touch ID (took %.1f s)", typedAt.timeIntervalSince(approved), Date().timeIntervalSince(typedAt)))
            // Some phones submit on the last digit; the others need Return (sent once, only to the lock screen).
            var sentReturn = false
            for i in 0 ..< 15 {
                usleep(200_000)
                if locked() == false {
                    clog(String(format: "phone unlocked from the Mac, %.1f s after Touch ID", Date().timeIntervalSince(approved)))
                    return true
                }
                if i == 4 && !sentReturn, atLockScreen() { _ = shell(callGuard + "input -d 0 keyevent 66"); sentReturn = true }
            }
            return false
        }
        if typeAndWait() { return }
        // Still locked. If the phone counted no wrong attempt, some taps didn't land and nothing was submitted:
        // nothing has been spent, so start over once on a fresh PIN pad (locking clears the half-typed digits).
        let failedNow = PhoneOutput.failedAttempts(shell("dumpsys lock_settings | grep FailedAttempts"))
        guard let before = failedBefore, let now = failedNow, now <= before,
              !DispatchQueue.main.sync(execute: { unlockCancelled }) else { return }
        clog("unlock: the phone didn't take the PIN (no attempt counted); trying once more on a fresh PIN pad")
        if shell(callGuard + "input keyevent 223").contains("PAIRED_CALL") { clog("unlock: a call came in, not retrying"); return }
        usleep(500_000)
        keypad = prepare(); preparedAt = Date()
        guard keypad.up, atLockScreen() else { return }
        _ = typeAndWait()
    }

    // ⌘L: like pressing the phone's power button, screen off and locked.
    @objc func lockPhone() {
        unlockCancelled = true   // an unlock in progress stops before entering anything
        unlockPrompt?.invalidate()   // and its Touch ID prompt closes
        guard let s = app?.session ?? link else { return }
        DispatchQueue.main.async { s.key(223) }   // KEYCODE_SLEEP
        clog("phone locked from the Mac")
    }

    private func unlockNotice(_ title: String, _ body: String) {
        post(id: "unlock", title: title, subtitle: "", body: body, category: "app", package: nil, sound: false)
    }
}
