# Paired

Use your Android phone from your Mac, the way an iPhone works with a Mac.

Paired mirrors your phone in a rounded, borderless window you control with your trackpad and keyboard, and brings Continuity-style features to Android: notifications, calls, clipboard, file sharing and more. It runs quietly in the menu bar.

Not affiliated with Apple or Google.

## Features

| | |
|---|---|
| **Phone mirroring** | Your phone in a window: click, type, two-finger scroll with momentum, pinch to zoom. Home ⌘1, Recents ⌘2, All apps ⌘3, Notifications ⌘4, Quick Settings ⌘5. Phone audio plays on the Mac. Works over USB or wirelessly. Like iPhone Mirroring, it takes turns with the phone: pick up the phone and the Mac pauses; lock it and the Mac continues. |
| **Notifications** | Phone notifications appear on the Mac, grouped by app. Click one to open that app in the window. Clearing them on the phone clears them on the Mac. Follows the phone's Ring / Vibrate / Silent and Do Not Disturb. |
| **Calls** | The Mac rings with an incoming-call banner (Answer / Decline), then shows an in-call panel. Call from the Mac with **Call a Number…** or by clicking any phone number. The caller's voice can play on the Mac (see Limits). Missed calls become notifications. |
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

- Apple silicon Mac, macOS 14 or later
- Android 11 or later with **USB debugging** on (Settings → About → tap Build number 7 times → Developer options)
- [Homebrew](https://brew.sh) with:
  ```
  brew install scrcpy android-platform-tools
  ```
  Paired uses the scrcpy server that Homebrew installs. Nothing is downloaded at run time.
- Optional: [Tailscale](https://tailscale.com) on both devices, to use the phone away from the cable and your Wi-Fi. Paired finds your phone on your own Tailscale account even if its address changes, and checks the phone's serial number before connecting.

## Install

1. Download `Paired-<version>.dmg` from [Releases](../../releases) and drag **Paired** to Applications.
2. Paired isn't notarized (no paid Apple developer account), so macOS blocks the first launch. Either right-click the app → **Open**, or run:
   ```
   xattr -dr com.apple.quarantine /Applications/Paired.app
   ```
3. Plug your phone in, open Paired, and tap **Allow** on the phone's USB debugging prompt.
4. For Bluetooth proximity, pair the phone with the Mac in System Settings → Bluetooth.

Check the download against the SHA-256 in the release notes: `shasum -a 256 Paired-*.dmg`.

## Build from source

```
./build.sh            # builds build/Paired.app
./build.sh --install  # and copies it to /Applications
./dmg.sh              # makes build/Paired-<version>.dmg
```

Needs the Xcode Command Line Tools. No dependencies beyond Apple frameworks.

## Security and privacy

- Everything stays between your Mac and your phone. Paired has no server, no analytics and makes no network requests of its own (Find My opens Google's page in your browser).
- Paired talks to the phone through `adb`. When the phone is plugged in, Paired turns on **wireless debugging on port 5555** so it can reach the phone without the cable. Only computers you've approved on the phone (RSA key prompt) can connect, but the port is open on every network the phone joins. Restarting the phone turns it off; plugging it into the Mac turns it back on. If you don't want this, don't use Paired on untrusted networks, or turn off USB debugging when you're done.
- Notification text is read from the phone over `adb` and shown only as local Mac notifications. Turn off **Show Message Previews** in the menu bar to hide message text.
- Logs in `~/Library/Logs/Paired*.log` contain connection events and counts, not notification content.
- Paired becomes the Mac's handler for `tel:` and `sms:` links. To change back, set **Default for calls** in FaceTime settings.

## Limits

These come from Android or macOS, not Paired:

- **Lag-free needs the phone nearby.** Use the cable or have the phone on the same Wi-Fi as the Mac (iPhone Mirroring has the same rule). Over mobile data or a different network every frame crosses the internet, so expect some delay.
- **Talking on cellular calls through the Mac's microphone** isn't possible without rooting the phone. You hear the caller on the Mac (if the phone allows call-audio capture) and speak into the phone or your earbuds. WhatsApp calls work fully in WhatsApp for Mac.
- **Webcam**: Android's built-in USB webcam mode depends on the phone maker. Otherwise use an app like Camo.
- **Instant Hotspot** opens the phone's hotspot screen; Android doesn't allow switching it on remotely.
- macOS shows Paired's icon on notifications, not the phone app's icon.
- Banking and DRM apps may show black in the mirror window.

## Credits

Built on [scrcpy](https://github.com/Genymobile/scrcpy) by Genymobile (Apache 2.0), which runs on the phone. Paired is a separate Mac client.

## License

MIT
