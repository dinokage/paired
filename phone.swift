// Reading what the phone says back. Pure functions (no adb, no UI), so `./test.sh` can check them against
// output copied from real phones: makers and Android versions word these differently.
import Foundation

// When to light the phone's own screen on phones that must be unlocked with it on. Fed once a second.
struct LockedScreenPower {
    private var on = true          // lit when mirroring starts
    private var unlockedFor = 0

    // Returns the new screen state when it should change. nil lock state: can't tell, change nothing.
    mutating func update(locked: Bool?) -> Bool? {
        guard let locked else { return nil }
        unlockedFor = locked ? 0 : unlockedFor + 1
        let want = locked || (on && unlockedFor < 4)   // about 3 s after the unlock, to finish drawing
        guard want != on else { return nil }
        on = want
        return want
    }
}

enum PhoneOutput {
    // `dumpsys telephony.registry` has one block per SIM, so a dual-SIM phone reports two call states and the
    // call may be on either. Like Android itself: ringing wins over in a call, which wins over idle.
    static func call(_ registry: String) -> (state: Int, number: String) {
        var sims: [(state: Int, number: String)] = []
        for line in registry.split(separator: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("mCallState=") {
                sims.append((Int(t.dropFirst("mCallState=".count)) ?? 0, ""))
            } else if t.hasPrefix("mCallIncomingNumber="), !sims.isEmpty {
                sims[sims.count - 1].number = String(t.dropFirst("mCallIncomingNumber=".count))
            }
        }
        return sims.first { $0.state == 1 } ?? sims.first { $0.state == 2 } ?? (0, "")
    }

    // `mPreciseCallState` (one per SIM): has the call been answered? Foreground call state 1 = active,
    // 3 = dialling, 4 = ringing at the other end. nil: can't tell (older phones), treat as answered.
    static func callConnected(_ registry: String) -> Bool? {
        var dialling = false
        for line in registry.split(separator: "\n") where line.contains("mPreciseCallState=") {
            guard let r = line.range(of: "Foreground call state: ") else { continue }
            let v = Int(line[r.upperBound...].prefix { $0.isNumber || $0 == "-" }) ?? -1
            if v == 1 { return true }
            if v == 3 || v == 4 { dialling = true }
        }
        return dialling ? false : nil
    }

    // Ongoing, foreground-service and group-summary notifications (downloads, VPN status, "app is running") aren't
    // news. Android 11 and 12 print the flags as a number (flags=0x62), newer versions by name.
    static func isBackgroundNotification(_ record: String) -> Bool {
        guard let r = record.range(of: "flags=") else { return false }
        let flags = record[r.upperBound...].prefix { $0 != " " && $0 != ")" }
        if flags.hasPrefix("0x") {
            // FLAG_ONGOING_EVENT 0x2, FLAG_FOREGROUND_SERVICE 0x40, FLAG_GROUP_SUMMARY 0x200
            return (Int(flags.dropFirst(2), radix: 16) ?? 0) & 0x242 != 0
        }
        return ["ONGOING_EVENT", "FOREGROUND_SERVICE", "GROUP_SUMMARY"].contains { flags.contains($0) }
    }

    // Output of `input keyevent 0 2>&1; echo done` (key 0 does nothing). nil: the phone didn't answer.
    // Xiaomi, OPPO and others refuse taps and keys from a computer until an extra developer switch is on.
    static func inputBlocked(_ output: String) -> Bool? {
        guard output.hasSuffix("done") else { return nil }
        return output.contains("INJECT_EVENTS")
    }

    // `dumpsys window policy`: is the lock screen up? nil: can't tell.
    static func lockScreenShowing(_ policy: String) -> Bool? {
        for line in policy.split(separator: "\n") {
            let t = line.trimmingCharacters(in: .whitespaces)
            if t == "showing=true" { return true }
            if t == "showing=false" { return false }
        }
        return nil
    }

    // A PIN or password Paired can type: the characters a keyboard sends as key presses.
    static func validPIN(_ pin: String) -> Bool {
        (4 ... 32).contains(pin.count) && pin.unicodeScalars.allSatisfy { (32 ... 126).contains($0.value) }
    }

    // `dumpsys user`: the owner (listed first) has unlocked the phone since it restarted.
    static func unlockedSinceRestart(_ users: String) -> Bool {
        users.split(separator: "\n").first { $0.contains("State:") }?.contains("RUNNING_UNLOCKED") ?? false
    }

    // `mCurrentFocus=`: keys would go to the lock screen (named differently across Android versions), not to an app.
    // Phones with more than one display (e.g. while mirroring, which adds a virtual one) print a line per display,
    // so look at all of them: the lock screen must have focus on one, and no app may have it on any.
    static func lockScreenHasFocus(_ focus: String) -> Bool {
        let lines = focus.split(separator: "\n").filter { $0.contains("mCurrentFocus=") || $0.contains("mFocusedWindow=") }
        let lockScreen = lines.contains { l in ["NotificationShade", "StatusBar", "Keyguard", "Bouncer"].contains { l.contains(" \($0)}") } }
        let app = lines.contains { $0.contains("/") }   // app windows are named package/Activity
        return lockScreen && !app
    }

    // `uiautomator dump` of the lock screen: the PIN pad when it's one custom view that ignores typed keys
    // (realme / OPPO / OnePlus ColorOS: "pinColorNumericKeyboard"). Those must be tapped. nil: none showing.
    static func customKeypad(_ xml: String) -> (x: Double, y: Double, w: Double, h: Double)? {
        for node in xml.components(separatedBy: "<node ").dropFirst() {
            guard let r = node.range(of: "resource-id=\"") else { continue }
            let id = node[r.upperBound...].prefix { $0 != "\"" }.lowercased()
            guard id.contains("numerickeyboard") || id.contains("pinkeyboard") || id.hasSuffix("/keypad"),
                  let b = node.range(of: "bounds=\"[") else { continue }
            let n = node[b.upperBound...].prefix { $0 != "\"" }
                .replacingOccurrences(of: "][", with: ",").replacingOccurrences(of: "]", with: "")
                .split(separator: ",").compactMap { Double($0) }
            guard n.count == 4, n[2] > n[0], n[3] > n[1] else { continue }
            return (n[0], n[1], n[2] - n[0], n[3] - n[1])
        }
        return nil
    }

    // `uiautomator dump`: is a PIN or password entry ready to type into? ColorOS keeps its PIN view behind the lock
    // screen until you swipe up, so there it only counts once the keypad itself is in the tree.
    // ColorOS with face unlock: after the phone has slept, its PIN screen opens in face-scan mode with an
    // "Enter password" button and no number pad. Centre of that button, if it's showing and the pad isn't.
    static func passwordButtonCenter(_ xml: String) -> (x: Double, y: Double)? {
        guard customKeypad(xml) == nil else { return nil }
        for node in xml.components(separatedBy: "<node").dropFirst() where node.contains("/showPasswordButton\"") {
            guard let r = node.range(of: "bounds=\"[") else { continue }
            let nums = node[r.upperBound...].prefix { $0 != "\"" }
                .split(whereSeparator: { !$0.isNumber }).compactMap { Double($0) }
            guard nums.count == 4, nums[2] > nums[0], nums[3] > nums[1] else { continue }
            return ((nums[0] + nums[2]) / 2, (nums[1] + nums[3]) / 2)
        }
        return nil
    }

    static func passcodeScreenUp(_ xml: String) -> Bool {
        if customKeypad(xml) != nil { return true }
        if xml.contains("oplusos_kgd_security_pin") { return false }   // ColorOS PIN view, keypad still hidden
        return ["/pinEntry\"", "/passwordEntry\"", "/key1\""].contains { xml.contains($0) }
    }

    // SystemUI's `LockIconViewController` dump: "mIsBouncerShowing: true" while the PIN / password entry is up
    // (Android 12+). A fast, direct check; nil: this phone doesn't report it.
    static func bouncerShowing(_ dump: String) -> Bool? {
        guard let line = dump.split(separator: "\n").first(where: { $0.contains("mIsBouncerShowing") }) else { return nil }
        return line.contains("true")
    }

    // A remembered keypad: "x,y,w,h" for a custom one, "standard" for one that takes typed keys.
    static func encodeKeypad(_ pad: (x: Double, y: Double, w: Double, h: Double)?) -> String {
        guard let p = pad else { return "standard" }
        return [p.x, p.y, p.w, p.h].map { String(Int($0)) }.joined(separator: ",")
    }
    static func decodeKeypad(_ s: String) -> (known: Bool, pad: (x: Double, y: Double, w: Double, h: Double)?) {
        if s == "standard" { return (true, nil) }
        let n = s.split(separator: ",").compactMap { Double($0) }
        guard n.count == 4, n[2] > 0, n[3] > 0 else { return (false, nil) }
        return (true, (n[0], n[1], n[2], n[3]))
    }

    // `dumpsys lock_settings`: wrong PIN / password attempts for the owner (user 0) since the last unlock.
    // "FailedAttempts: {}" is none; "{0=2}" is two. nil: this phone doesn't report it.
    static func failedAttempts(_ dump: String) -> Int? {
        guard let line = dump.split(separator: "\n").first(where: { $0.contains("FailedAttempts:") }),
              let open = line.firstIndex(of: "{"), let close = line.lastIndex(of: "}"), open < close else { return nil }
        for entry in line[line.index(after: open) ..< close].split(separator: ",") {
            let kv = entry.split(separator: "=").map { $0.trimmingCharacters(in: .whitespaces) }
            if kv.count == 2, kv[0] == "0" { return Int(kv[1]) ?? 0 }
        }
        return 0
    }

    // How many digits the PIN pad on screen takes, when it says (ColorOS: "..._pin_six_view"); 0 = any length.
    static func pinLength(_ xml: String) -> Int {
        if xml.contains("pin_six_view") { return 6 }
        if xml.contains("pin_four_view") { return 4 }
        return 0
    }

    // Centre of a digit on a phone keypad: 1 2 3 / 4 5 6 / 7 8 9 / _ 0 _.
    static func keypadCenter(_ digit: Int, in pad: (x: Double, y: Double, w: Double, h: Double)) -> (x: Double, y: Double)? {
        guard (0 ... 9).contains(digit) else { return nil }
        let (row, col) = digit == 0 ? (3, 1) : ((digit - 1) / 3, (digit - 1) % 3)
        return (pad.x + pad.w / 3 * (Double(col) + 0.5), pad.y + pad.h / 4 * (Double(row) + 0.5))
    }

    // `wm size`: "Physical size: 1080x2400" (an "Override size" line, if any, comes after and wins).
    static func screenSize(_ wm: String) -> (w: Double, h: Double)? {
        guard let line = wm.split(separator: "\n").last(where: { $0.contains("size:") }),
              let v = line.split(separator: ":").last?.trimmingCharacters(in: .whitespaces).split(separator: "x").compactMap({ Double($0) }),
              v.count == 2 else { return nil }
        return (v[0], v[1])
    }

    // One argument for the phone's shell, quoted so nothing in it is interpreted.
    static func shellQuote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    // The phone refused a `content query` (MIUI does this for contacts).
    static func accessDenied(_ output: String) -> Bool {
        output.contains("SecurityException") || output.contains("Permission Denial")
    }
}
