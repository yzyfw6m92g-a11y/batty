# Batron

Every battery you own, at a glance: your computer, the Bluetooth things connected to it, and
your Android phone and tablet with their earbuds and watches. Batron sits in the Mac menu bar or
the Windows system tray, and puts the same list on your Android home screen.

<p>
  <img src="docs/mac-panel.png" width="300" alt="Batron on a Mac: the Mac's battery, Stay Awake, Bluetooth devices, a phone and a tablet">
  &nbsp;&nbsp;
  <img src="docs/windows-panel.png" width="300" alt="Batron on Windows: the same panel above the system tray">
</p>

- **One list for everything.** The computer's battery with how fast it's charging, Bluetooth
  accessories (headphones, mice, keyboards, trackpads), and every phone and tablet running Batron,
  plus whatever is connected to those.
- **Charging speed.** Each device shows the watts going into its battery while it charges
  ("Charging · 18 W"), visible from all the others. The charger supplies a little more (the device
  uses some itself), and a computer's USB port gives a phone only about 15 W: a fast charger or
  power bank shows a much higher number.
- **What's using the power.** On battery, each device shows what it's using ("using 14 W"). On
  a Mac, a "Power by app" list shows which apps use the most, in watts, and a red **Heavy drain**
  card appears at the top whenever one app is hogging the battery, with no clicking. Phones and
  tablets show the same card for the Mac, and the Mac shows one for an app hogging a phone or
  tablet (see Android below). Pick how far back the list looks: **Now** (the last few seconds),
  **1m**, **5m** or **15m**, to tell a short burst from what is really draining the battery.
  Apple silicon only: each app's figure is the processor energy macOS measures for it (including
  the short-lived programs it runs, like a build's compilers) plus its share of the graphics
  chip's energy; the screen and the rest are listed separately.
- **Keyboard light (Mac).** A keyboard light button next to the fan button cycles the built-in
  keyboard's backlight: off, the lowest step, full. No password needed. macOS's own settings still
  apply on top (the light still goes out after the idle time set in System Settings).
- **Fans (Mac).** A fan button next to Edit shows fan speeds and temperatures, and can hold the
  fans at a constant speed, make them follow a sensor (the case, processor, graphics or
  battery temperature, or the watts the Mac is turning into heat) between two values you choose, or run them at full blast. Following a
  sensor is kept quiet on purpose: the temperature is averaged, and the fans move between a few
  fixed speeds and stay on one for a while, instead of changing pitch all the time. Changing fan speeds
  needs an administrator's password once. Batron gives the fans back to macOS when it quits, and
  if the processor passes 100 °C.
- **Yours to arrange.** Rename batteries, drag them into your order, hide the ones you don't care
  about, and fold the Bluetooth section away.
- **Stay Awake.** Keep the computer from sleeping for 15 minutes, an hour, a few hours, or until the
  battery runs low. On a Mac it keeps running with the lid closed.
- **Android widget.** The list on your home screen, in any size, with the same names and order.
- **Private.** Devices talk directly to your computer over your home Wi‑Fi, or over
  [Tailscale](https://tailscale.com) when you're out. No account, no cloud, no analytics.

## Download

Get the files from the [latest release](https://github.com/yzyfw6m92g-a11y/batty/releases/latest).

| | File | Needs |
|---|---|---|
| **Mac** | `Batron.dmg` | macOS 14 or later, Apple silicon or Intel |
| **Windows** | `Batron-windows-x64.exe` (most PCs) or `Batron-windows-arm64.exe` (Snapdragon / ARM PCs) | Windows 10 (1809) or Windows 11 |
| **Android** | `Batron-android.apk` | Android 12 or later |

Batron isn't signed by Apple or Microsoft, so each one asks once before it opens.

### Mac

1. Open `Batron.dmg` and drag **Batron** into **Applications**.
2. Open Batron. macOS says it can't check it: open **System Settings → Privacy & Security**,
   scroll down, and click **Open Anyway** next to Batron.
3. Batron appears in the menu bar and opens at login from then on. To add the desktop widget,
   right-click the desktop → **Edit Widgets** → Batron.

Low Power Mode and Stay Awake ask for your password once, the first time you use them.

### Windows

1. Run the `.exe`. If Windows shows **"Windows protected your PC"**, click **More info → Run anyway**.
2. Batron installs itself for your account (no admin rights needed), adds itself to the Start menu,
   starts with Windows, and opens above the tray.
3. When Windows Firewall asks, allow Batron on **private networks**. That's how your phone reaches it.

Click the battery in the tray for the panel, right-click it for the menu. To remove Batron, use
**Settings → Apps → Installed apps → Batron → Uninstall**. Running a newer `.exe` updates it in place.
Batron uses the WebView2 runtime that comes with Windows 11 (and almost every Windows 10 PC).

### Android

1. Open `Batron-android.apk` on your phone or tablet and allow your browser or Files app to install it.
2. Open Batron, allow nearby devices (for Bluetooth batteries) and background running (so it can
   keep your computer up to date while the screen is off).
3. On the same Wi‑Fi as your computer it finds it by itself. Long-press your home screen →
   **Widgets** → Batron to add the widget.

**Which apps use the battery (optional).** Android keeps that from ordinary apps. To switch it on,
connect the device and run these once, on a computer with
[adb](https://developer.android.com/tools/adb) (replace nothing: the package name is Batron's):

    adb shell pm grant io.github.yzyfw6m92g_a11y.batty android.permission.DUMP
    adb shell pm grant io.github.yzyfw6m92g_a11y.batty android.permission.PACKAGE_USAGE_STATS

Batron then runs one command, `dumpsys batterystats --usage`, and nothing else with them: Android's
own per-app figures, the same as Settings → Battery. Undo it with `pm revoke` and the same lines.
The app shows these lines (with a Copy button) under "Set up" until they're done.

**Away from home:** install [Tailscale](https://tailscale.com) on the computer and the phone.
Batron learns the computer's Tailscale address while you're home and uses it when you're out.

## How it works

The Mac and Windows apps run a small server on port 47821 and announce it on the local network
(`_batterybar._tcp`). Phones and tablets send their battery levels to it every 15 minutes, and
whenever something changes or you open a panel, and get every other device's levels back.
It only answers home-network and Tailscale addresses, never the open internet.

| Folder | What | Built with |
|---|---|---|
| [`mac/`](mac) | Menu bar app and desktop widget | Swift, SwiftUI, WidgetKit |
| [`windows/`](windows) | System tray app | Go, WebView2 |
| [`android/`](android) | App and home-screen widget | Java |

## Building from source

**Mac** (Xcode command line tools): `cd mac && ./build.sh --install` builds and installs
`Batron.app`; `./build.sh --dmg` makes the universal disk image.

**Windows** (Go 1.27, from any OS): `cd windows && VERSION=1.4.0 ./build.sh` writes both `.exe`s to
`windows/dist`. `go test ./...` runs the shared tests, and `go run . -preview` serves the panel with
sample data at http://127.0.0.1:47830 to work on it without Windows.

**Android** (JDK 21, Android SDK): `cd android && ./gradlew assembleDebug`.

Pushing a version tag (`v1.4.0`) builds the Mac disk image and the Windows programs on GitHub,
tests the Windows build end to end, and publishes them on a release.

## License

[MIT](LICENSE)
