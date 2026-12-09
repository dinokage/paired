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
// realme, Android 16, while mirroring (scrcpy adds a display): the first line is the extra display's.
check(PhoneOutput.lockScreenHasFocus("  mCurrentFocus=null\n  mCurrentFocus=Window{9fd121a u0 NotificationShade}\n    mFocusedWindow=Window{9fd121a u0 NotificationShade}"),
      "lock screen focused on the main display while mirroring")
check(!PhoneOutput.lockScreenHasFocus("  mCurrentFocus=Window{1a u0 com.example/com.example.Main}\n  mCurrentFocus=Window{2b u0 NotificationShade}"),
      "an app focused on another display: don't type")

// ColorOS (realme, Android 16): the PIN pad is one custom view; its bounds come from `uiautomator dump`.
let colorOS = """
<node index="0" text="" resource-id="com.android.systemui:id/oplusos_kgd_security_pin_six_view" class="android.widget.RelativeLayout" bounds="[0,0][1080,2400]" /><node index="3" text="" resource-id="com.android.systemui:id/pinColorNumericKeyboard" class="android.view.View" bounds="[168,1029][912,2007]" />
"""
if let pad = PhoneOutput.customKeypad(colorOS) {
    check(pad.x == 168 && pad.y == 1029 && pad.w == 744 && pad.h == 978, "ColorOS keypad bounds")
    let one = PhoneOutput.keypadCenter(1, in: pad)!, zero = PhoneOutput.keypadCenter(0, in: pad)!, nine = PhoneOutput.keypadCenter(9, in: pad)!
    check(one.x == 292 && abs(one.y - 1151.25) < 0.01, "digit 1: top left")
    check(nine.x == 788 && abs(nine.y - 1640.25) < 0.01, "digit 9: third row, right")
    check(zero.x == 540 && abs(zero.y - 1884.75) < 0.01, "digit 0: bottom middle")
} else { check(false, "ColorOS keypad found") }
check(PhoneOutput.customKeypad("<node resource-id=\"com.android.systemui:id/key1\" bounds=\"[0,0][100,100]\" />") == nil,
      "standard Android keypad (separate keys) isn't a custom one")
check(PhoneOutput.customKeypad("") == nil, "no lock screen dump")
check(PhoneOutput.passcodeScreenUp(colorOS), "ColorOS PIN screen up")
check(!PhoneOutput.passcodeScreenUp("<node resource-id=\"com.android.systemui:id/oplusos_kgd_security_pin_six_view\" />"),
      "ColorOS PIN view still behind the lock screen (no keypad yet): not ready")
check(PhoneOutput.passcodeScreenUp("<node resource-id=\"com.android.systemui:id/pinEntry\" />"), "standard PIN screen up")
check(!PhoneOutput.passcodeScreenUp("<node content-desc=\"Scanning face\" /><node content-desc=\"Device locked\" />"),
      "face unlock still scanning: no PIN pad yet")
check(PhoneOutput.keypadCenter(10, in: (0, 0, 300, 400)) == nil, "not a digit")
check(PhoneOutput.screenSize("Physical size: 1080x2400")! == (1080, 2400), "screen size")
check(PhoneOutput.screenSize("Physical size: 1440x3200\nOverride size: 1080x2400")! == (1080, 2400), "override size wins")
check(PhoneOutput.screenSize("") == nil, "no screen size")

check(PhoneOutput.shellQuote("a") == "'a'", "quote a letter")
check(PhoneOutput.shellQuote("$x") == "'$x'", "quote a dollar sign")
check(PhoneOutput.shellQuote("'") == "''\\'''", "quote a single quote")

check(PhoneOutput.bouncerShowing("     mIsBouncerShowing: true") == true, "PIN screen up (SystemUI)")
check(PhoneOutput.bouncerShowing("     mIsBouncerShowing: false") == false, "PIN screen not up (SystemUI)")
check(PhoneOutput.bouncerShowing("Lock Icon View Parameters:") == nil, "phone doesn't report it")
check(PhoneOutput.encodeKeypad((168, 1029, 744, 978)) == "168,1029,744,978", "remember a custom keypad")
check(PhoneOutput.decodeKeypad("168,1029,744,978").pad! == (168, 1029, 744, 978), "read back a custom keypad")
check(PhoneOutput.decodeKeypad("standard").known && PhoneOutput.decodeKeypad("standard").pad == nil, "standard keypad")
check(!PhoneOutput.decodeKeypad("junk").known, "nothing remembered")

func precise(_ fg: Int, _ fg2: Int = -1) -> String {
    "    mPreciseCallState=Ringing call state: 0, Foreground call state: \(fg), Background call state: 0, Disconnect cause: -1\n" +
    "    mPreciseCallState=Ringing call state: -1, Foreground call state: \(fg2), Background call state: -1, Disconnect cause: -1"
}
check(PhoneOutput.callConnected(precise(3)) == false, "outgoing call dialling: not answered yet")
check(PhoneOutput.callConnected(precise(4)) == false, "outgoing call ringing at the other end: not answered yet")
check(PhoneOutput.callConnected(precise(1)) == true, "call answered")
check(PhoneOutput.callConnected(precise(-1, 1)) == true, "answered on the second SIM")
check(PhoneOutput.callConnected(precise(0)) == nil, "no call")
check(PhoneOutput.callConnected("    mCallState=2") == nil, "phone without precise state")

check(PhoneOutput.failedAttempts("  FailedAttempts: {}") == 0, "no wrong attempts")
check(PhoneOutput.failedAttempts("  FailedAttempts: {0=2}") == 2, "two wrong attempts")
check(PhoneOutput.failedAttempts("  FailedAttempts: {10=1, 0=3}") == 3, "owner's count among other users")
check(PhoneOutput.failedAttempts("  FailedAttempts: {10=1}") == 0, "only another user's attempts")
check(PhoneOutput.failedAttempts("") == nil, "phone doesn't report attempts")

check(PhoneOutput.pinLength("resource-id=\"com.android.systemui:id/oplusos_kgd_security_pin_six_view\"") == 6, "ColorOS 6-digit PIN pad")
check(PhoneOutput.pinLength("resource-id=\"com.android.systemui:id/pinEntry\"") == 0, "PIN pad of any length")

let faceMode = """
<node resource-id="com.android.systemui:id/oplusos_kgd_security_pin_six_view" bounds="[0,0][1080,2400]"/><node text="Enter password" resource-id="com.android.systemui:id/showPasswordButton" class="android.widget.Button" bounds="[350,1662][730,1746]"/>
"""
let fc = PhoneOutput.passwordButtonCenter(faceMode)
check(fc != nil && fc!.x == 540 && fc!.y == 1704, "face-scan mode: Enter password button found")
check(PhoneOutput.passcodeScreenUp(faceMode) == false, "face-scan mode: pad not up yet")
check(PhoneOutput.passwordButtonCenter("<node resource-id=\"com.android.systemui:id/pinEntry\" bounds=\"[0,0][10,10]\"/>") == nil, "no Enter password button")

print("\(total - failed)/\(total) checks passed")
exit(failed == 0 ? 0 : 1)
