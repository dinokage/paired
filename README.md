# Paired

Use your Android phone from your Mac, the way an iPhone works with a Mac.

Paired mirrors your phone in a rounded, borderless window you control with your trackpad and keyboard, and brings Continuity-style features to Android: notifications, calls, clipboard, file sharing and more. It runs quietly in the menu bar.

Not affiliated with Apple or Google.

<p align="center">
  <img src="docs/call-incoming.png" width="430" alt="Incoming call banner on the Mac: caller name, number type and number, with Decline and Accept buttons">
  <img src="docs/call-active.png" width="430" alt="In-call banner with a timer and an End button">
</p>
<p align="center"><sub>Calls ring on your Mac with a Liquid Glass banner (demo caller shown).</sub></p>
<p align="center"><img src="docs/welcome.png" width="420" alt="Welcome to Paired: the first-launch setup window"></p>
<p align="center"><sub>A short setup on first launch connects your phone and switches everything on.</sub></p>

## Features

| | |
|---|---|
| **Phone mirroring** | Your phone in a window: click, type, two-finger scroll with momentum, pinch to zoom. Home ⌘1, Recents ⌘2, All apps ⌘3, Notifications ⌘4, Quick Settings ⌘5. Phone audio plays on the Mac, levelled up to a normal volume (Settings → Louder Phone Sound). Works over USB or wirelessly; over Wi-Fi the video goes straight to the Mac instead of through adb, for much less lag. Like iPhone Mirroring, it takes turns with the phone: pick up the phone and the Mac pauses; lock it and the Mac continues. |
| **Unlock and lock** | Unlock the phone with your Mac's Touch ID (or Mac password) in about 2 seconds, once you've saved its PIN (Settings → Set Up Touch ID Unlock…): **swipe up** on the locked phone in its window (drag, or two fingers on the trackpad), or press **⌥⌘U** from any app. Touch ID asks every time. **⌥⌘L** locks the phone, **⌥⌘P** shows its window; inside the window, ⌘U and ⌘L work too. Without a saved PIN, unlocking just brings up the phone's PIN screen. Works with standard Android keypads and with ColorOS (realme, OPPO, OnePlus), including its face-scan PIN screen. Never runs while a call is ringing or active. |
| **Opens when your phone connects** | When the phone connects, its window opens by itself and unlocks with Touch ID, like iPhone Mirroring. Not while you're using the phone, while your Mac is locked or you're away, or twice for the same connection. Switch off in Settings. |
| **Notifications** | Phone notifications appear on the Mac within about a second, **with the phone app's own name and icon** (WhatsApp's look like WhatsApp's): macOS asks once per app whether it may notify. Like an iPhone's "Show Previews: When Unlocked", the message text is hidden while your Mac is locked and fills in when you unlock it. Click one to open that app in the window. Clearing them on the phone clears them on the Mac. Follows the phone's Ring / Vibrate / Silent and Do Not Disturb. |
| **Calls** | Your Mac rings with the iPhone ringtone and a Liquid Glass call banner (name, number type and number, contact photo, Decline / Accept). The phone goes quiet while the Mac rings. Drag the banner anywhere; it remembers where. Hear the caller on the Mac (see Limits). Call from the Mac with **Call a Number…** or by clicking any phone number. Calls you make show "Calling…" until they're answered, then a timer. Missed calls come from the phone's own Phone app. Works with dual-SIM phones. |
| **Universal Clipboard** | Copy on one, paste on the other, in both directions. |
| **Sharing** | Drag files onto the window to send them to the phone (APKs install). **Import Recent Photos**. **Take Photo with Phone** puts the photo on the Mac clipboard. |
| **Handoff** | **Open This Page on Phone** sends the page from Safari, Chrome, Brave, Edge, Arc or Vivaldi. |
| **Markup and Sketch** | Send an image or PDF to the phone, edit it with your finger, get it back. **Copy Phone Screen** to the clipboard. |
| **Now Playing** | Phone media in the menu bar, with play / pause / skip. |
| **Battery** | Phone battery in the menu bar. |
| **Connection** | The menu bar shows how the phone is reached: USB, Same Wi-Fi, or Mobile data / Other Wi-Fi (may lag). Over slow links Paired switches to a lighter stream automatically. |
| **Proximity** | Optional: only works while the phone is in Bluetooth range of the Mac, like Continuity. |
| **Find My** | Opens Google Find Hub. |

## Requirements

- Apple silicon Mac, macOS 12 Monterey or later
- Android 10 or later (phone sound on the Mac needs Android 11 or later) with **USB debugging** on (Settings → About → tap Build number 7 times → Developer options)
- **Xiaomi, Redmi, POCO (MIUI / HyperOS):** also switch on **USB debugging (Security settings)** in Developer options. Without it the phone mirrors but ignores clicks and keys. OPPO, realme and OnePlus call the equivalent **Disable permission monitoring**. Paired tells you if this is needed.
- [Homebrew](https://brew.sh) with:
  ```
  brew install scrcpy android-platform-tools
  ```
  Paired uses the scrcpy server that Homebrew installs. Nothing is downloaded at run time.
- Wireless without extra software: plug the phone in once, then it works on the same Wi-Fi as the Mac, or with the Mac on the phone's hotspot. Paired finds the phone on the local network even when its address changes, and checks the phone's serial number before connecting.
- Optional: [Tailscale](https://tailscale.com) on both devices, to use the phone away from the cable and your Wi-Fi (for example on mobile data). Paired finds your phone on your own Tailscale account even if its address changes, and checks the phone's serial number before connecting.

## Install

1. Download `Paired-<version>.dmg` from [Releases](../../releases) and drag **Paired** to Applications.
2. Paired isn't notarized (no paid Apple developer account), so macOS blocks the first launch. Either right-click the app → **Open**, or run:
   ```
   xattr -dr com.apple.quarantine /Applications/Paired.app
   ```
3. Open Paired. A short setup walks you through plugging in your phone (tap **Allow** on its USB debugging prompt) and switches everything on.
4. For Bluetooth proximity, pair the phone with the Mac in System Settings → Bluetooth.

Check the download against the SHA-256 in the release notes: `shasum -a 256 Paired-*.dmg`.

## Updates

Paired checks GitHub for new versions at launch and every few hours. When one is out, a small blue dot appears on the menu bar icon and you get a notification; choose **Update Now** (or **Update to Paired …** in the menu) and Paired downloads it, checks it against the SHA-256 in the release notes, replaces itself and reopens. You can also choose **Check for Updates…**, or turn automatic checks off in Settings.

Versions before 1.1.0 can't update themselves: download the latest DMG once from [Releases](../../releases).

## Build from source

```
./build.sh            # builds build/Paired.app
./build.sh --install  # and copies it to /Applications
./dmg.sh              # makes build/Paired-<version>.dmg
./test.sh             # checks how phone output is read (no phone needed)
```

Needs the Xcode Command Line Tools. No dependencies beyond Apple frameworks.

`relay/` holds the small phone-side relay that carries video, sound and touches directly over Wi-Fi (instead of through adb). Its compiled `paired-relay.dex` is committed, so building Paired doesn't need Java; to rebuild it from `PairedRelay.java`, run `relay/build.sh` (needs a JDK and Android's `d8`).

## Security and privacy

- **Notifications as the phone app.** For each phone app that notifies, Paired creates a small notifier app (that app's name and icon, read from the phone) in `~/Library/Application Support/io.github.mr-robot6967.paired/Notifiers`. They only post notifications Paired hands them. Turn this off in Settings → Show Notifications as the Phone App.
- **Touch ID unlock is off unless you set it up.** It stores your phone's PIN or password in the Mac's login keychain. Paired checks Touch ID (or your Mac password) before typing it, but that check is made by the app, not enforced by the keychain, so treat anyone with access to your Mac account as able to unlock your phone. Paired tries once; if the phone counts a wrong attempt, Paired removes the PIN (if the PIN never reached the keypad, it is kept and tried once more on a fresh PIN screen), and never types it after a phone restart until you've unlocked by hand. Patterns aren't supported. The PIN is entered on the phone with Android's `input` command, one character at a time: apps on the phone can't see that, but anything with adb access to the phone could. Releases are signed with the same certificate every time, so after you choose Always Allow once, macOS doesn't ask again after updates.
- Everything stays between your Mac and your phone. Paired has no server and no analytics. Apart from your own phone, it only contacts GitHub to check for and download updates (sending nothing but its version number); Find My opens Google's page in your browser.
- **Updates are verified.** Paired installs an update only if the download matches the SHA-256 published in the release notes and contains Paired itself.
- **Pairing secret.** While the phone is plugged in, Paired stores a random secret in a file only the phone's debugging shell can read. Every wireless connection must match it, so another device can't pose as your phone.
- **Finding the phone on Wi-Fi** (without Tailscale): Paired checks the local network for the phone only on networks where it has seen your phone before, and never retries a device that isn't yours.
- **Direct Wi-Fi channel.** For mirroring and call audio, a small relay on the phone accepts connections only with a one-time secret made for that session, stops listening after 30 seconds, and exits when the session ends.
- Like iPhone Mirroring, locking your Mac (or its screen sleeping) ends mirroring, so the phone can lock itself.
- Paired talks to the phone through `adb`. When the phone is plugged in, Paired turns on **wireless debugging on port 5555** so it can reach the phone without the cable. Only computers you've approved on the phone (RSA key prompt) can connect, but the port is open on every network the phone joins. Restarting the phone turns it off; plugging it into the Mac turns it back on. If you don't want this, don't use Paired on untrusted networks, or turn off USB debugging when you're done.
- Notification text is read from the phone over `adb` and shown only as local Mac notifications. Turn off **Show Message Previews** in the menu bar to hide message text.
- Logs in `~/Library/Logs/Paired*.log` contain connection events and counts, not notification content.
- Paired becomes the Mac's handler for `tel:` and `sms:` links. To change back, set **Default for calls** in FaceTime settings.

## Limits

These come from Android or macOS, not Paired:

- **Phone sound on Android 11** can only start while the phone is unlocked. If mirroring starts on the lock screen, sound joins once you unlock from the Mac.
- **Lag-free needs the phone nearby.** Use the cable or have the phone on the same Wi-Fi as the Mac (iPhone Mirroring has the same rule). Over mobile data or a different network every frame crosses the internet, so expect some delay.
- **Talking on cellular calls through the Mac's microphone** isn't possible without rooting the phone. You hear the caller on the Mac (if the phone allows call-audio capture) and speak into the phone or your earbuds. WhatsApp calls work fully in WhatsApp for Mac.
- **Webcam**: Android's built-in USB webcam mode depends on the phone maker. Otherwise use an app like Camo.
- **Instant Hotspot** opens the phone's hotspot screen; Android doesn't allow switching it on remotely.
- macOS shows Paired's icon on notifications, not the phone app's icon.
- Banking and DRM apps may show black in the mirror window.

## Credits

Thanks to [Dinesh Yerra (@dinokage)](https://github.com/dinokage) for the Xiaomi / MIUI and Android 11 fixes and the first version of unlocking from the Mac.


Built on [scrcpy](https://github.com/Genymobile/scrcpy) by Genymobile (Apache 2.0), which runs on the phone. Paired is a separate Mac client.

## License

MIT
