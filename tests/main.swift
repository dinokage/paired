import Foundation
// Run with ./test.sh. Samples are shaped like real phone output, with made-up numbers and apps.
var failed = 0, total = 0
func check(_ ok: Bool, _ what: String) {
    total += 1
    if !ok { failed += 1; print("FAIL: \(what)") }
}

// Dual SIM (Redmi Note 8 Pro, Android 11): the call is on the second SIM.
func registry(_ a: Int, _ b: Int, _ na: String = "", _ nb: String = "") -> String {
    """
      Phone Id=0
        mCallState=\(a)
        mCallIncomingNumber=\(na)
      Phone Id=1
        mCallState=\(b)
        mCallIncomingNumber=\(nb)
    """
}
check(PhoneOutput.call(registry(0, 0)).state == 0, "both SIMs idle")
check(PhoneOutput.call(registry(0, 1, "", "+15550100")) == (1, "+15550100"), "ringing on SIM 2")
check(PhoneOutput.call(registry(1, 0, "+15550101", "")) == (1, "+15550101"), "ringing on SIM 1")
check(PhoneOutput.call(registry(0, 2)).state == 2, "in a call on SIM 2")
check(PhoneOutput.call(registry(2, 1, "", "+15550102")) == (1, "+15550102"), "second call rings during a call")
check(PhoneOutput.call("    mCallState=1\n    mCallIncomingNumber=+15550103") == (1, "+15550103"), "single SIM")
check(PhoneOutput.call("") == (0, ""), "no answer from the phone")

// Notification flags, hex (Android 11) and by name (newer).
func record(_ flags: String) -> String { "0x1: pkg=com.example user=UserHandle{0}: Notification(channel=c flags=\(flags) color=0x00000000 vis=PRIVATE))" }
for f in ["0x62", "0x2", "0x40", "0x200", "ONGOING_EVENT|NO_CLEAR", "FOREGROUND_SERVICE", "GROUP_SUMMARY"] {
    check(PhoneOutput.isBackgroundNotification(record(f)), "background: \(f)")
}
for f in ["0x0", "0x10", "0x11", "AUTO_CANCEL"] {
    check(!PhoneOutput.isBackgroundNotification(record(f)), "a real notification: \(f)")
}
check(!PhoneOutput.isBackgroundNotification("no flags here"), "no flags")

// Input injection.
check(PhoneOutput.inputBlocked("java.lang.SecurityException: Injecting to another application requires INJECT_EVENTS permission\n\tat x\ndone") == true, "MIUI blocks input")
check(PhoneOutput.inputBlocked("done") == false, "input allowed")
check(PhoneOutput.inputBlocked("") == nil, "phone gone")

check(PhoneOutput.lockScreenShowing("  KeyguardServiceDelegate\n      showing=false\n      inputRestricted=false") == false, "unlocked")
check(PhoneOutput.lockScreenShowing("      showing=true") == true, "locked")
check(PhoneOutput.lockScreenShowing("") == nil, "unknown lock state")

check(PhoneOutput.accessDenied("Error while accessing provider:com.android.contacts\njava.lang.SecurityException: Permission Denial: opening provider"), "contacts refused")
check(!PhoneOutput.accessDenied("Row: 0 display_name=Asha Rao, data1=+15550100"), "contacts allowed")

// The phone's screen: lit while locked, dark once it has stayed unlocked.
func run(_ readings: [Bool?]) -> [Bool?] {
    var screen = LockedScreenPower()
    return readings.map { screen.update(locked: $0) }
}
check(run([true, true, true]) == [nil, nil, nil], "stays lit while locked")
check(run([true, false, false, false, false, false]) == [nil, nil, nil, nil, false, nil], "darkens a few seconds after unlock")
check(run([false, false, false, false]) == [nil, nil, nil, false], "mirroring starts unlocked")
check(run([false, false, false, false, true]).last! == true, "relocking lights it again")
check(run([false, false, true, false, false, false]) == [nil, nil, nil, nil, nil, nil], "a relock restarts the wait")
check(run([nil, nil, nil, nil, nil]) == [nil, nil, nil, nil, nil], "unknown lock state changes nothing")

// Unlocking from the Mac.
check(PhoneOutput.validPIN("1234") && PhoneOutput.validPIN("correct horse 9!"), "PIN and password")
for bad in ["", "123", "pässword", "12\n34", String(repeating: "1", count: 33)] {
    check(!PhoneOutput.validPIN(bad), "rejected: \(bad.debugDescription)")
}
check(!PhoneOutput.unlockedSinceRestart("    State: RUNNING_LOCKED"), "restarted, not yet unlocked")
check(PhoneOutput.unlockedSinceRestart("    State: RUNNING_UNLOCKED"), "unlocked since restart")
check(!PhoneOutput.unlockedSinceRestart(""), "unknown user state")
check(PhoneOutput.lockScreenHasFocus("  mCurrentFocus=Window{1a2 u0 NotificationShade}"), "lock screen (Android 11)")
check(PhoneOutput.lockScreenHasFocus("  mCurrentFocus=Window{1a2 u0 StatusBar}"), "lock screen (Android 10)")
check(!PhoneOutput.lockScreenHasFocus("  mCurrentFocus=Window{1a2 u0 com.example/com.example.StatusBarActivity}"), "an app")
check(!PhoneOutput.lockScreenHasFocus("  mCurrentFocus=null"), "nothing focused")

print("\(total - failed)/\(total) checks passed")
exit(failed == 0 ? 0 : 1)
