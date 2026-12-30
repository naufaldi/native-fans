<p align="center">
  <img src="https://raw.githubusercontent.com/naufaldi/native-fans/v0.2.0/Resources/AppIcon.png" width="108" height="108" alt="Native Fans app icon">
</p>
<h1 align="center">Native Fans</h1>
<p align="center">Fan speeds, live temperatures and saved profiles in your Mac’s menu bar.</p>

[Download for Apple silicon](https://github.com/naufaldi/native-fans/releases/download/v0.2.0/NativeFans-0.2.0-macOS-arm64.zip) · [Install](#install) · [Compatibility](#compatibility) · [Build from source](#build-from-source)

Native Fans is a SwiftUI app for Apple silicon Macs running macOS 14 or later. Monitoring starts without administrator access. You can save fixed speeds or temperature curves as profiles and switch between them from the menu bar. **Manual fan control is experimental.**

![Native Fans in light mode with macOS Auto active and a draft CPU temperature curve using simulated readings](https://raw.githubusercontent.com/naufaldi/native-fans/v0.2.0/docs/dashboard.png)

Use **Control** (⌘1) to edit a fan, **Sensors** (⌘2) to search temperatures, and **Profiles** (⌘3) to manage presets. The example above uses simulated readings.

macOS can stop the fan entirely when the Mac is cool. A reading of 0 RPM in Auto can be normal even when the minimum manual speed is higher.

## Install

**Updating?** Return any fans you control to Auto, confirm the change and quit Native Fans first. Replace the existing app in its current folder to avoid duplicate Spotlight results. Your saved profiles stay in place.

1. Save the [Native Fans 0.2.0 app ZIP](https://github.com/naufaldi/native-fans/releases/download/v0.2.0/NativeFans-0.2.0-macOS-arm64.zip) and its [SHA-256 checksum](https://github.com/naufaldi/native-fans/releases/download/v0.2.0/NativeFans-0.2.0-macOS-arm64.zip.sha256) in **Downloads**. GitHub’s **Source code** archives contain the files for building the app yourself.
2. Open Terminal and check the ZIP before you open it.

   ```sh
   cd ~/Downloads
   shasum -a 256 -c NativeFans-0.2.0-macOS-arm64.zip.sha256
   ```

   Continue only when you see `NativeFans-0.2.0-macOS-arm64.zip: OK`.

3. In Finder, double-click the ZIP and open the **Native Fans** folder. Select just **NativeFans.app** and press ⌘C.
4. For a new install, press ⇧⌘H and open **Applications** in your home folder (`~/Applications`). Create the folder if needed. For an update, open the folder with your existing app. [Press ⌥⌘V to move the app here](https://support.apple.com/en-us/102650) and choose **Replace** if prompted.
5. Open the installed app. You can find it again by searching for **NativeFans** in Spotlight. The app starts in monitoring mode without changing your fan settings.

The app is ad hoc signed and has no Developer ID signature or Apple notarization. [macOS may block it from opening](https://support.apple.com/en-us/102445). You can [build from the tagged source](#build-from-source) without changing your security settings.

## Compatibility

Use an Apple silicon Mac with macOS 14 or later. Native Fans reads the hardware at launch. A compatible chip by itself cannot guarantee manual control. Fan count, speed limits, available temperature sensors, and firmware permissions can vary between models and macOS releases.

| MacBook | What to expect |
| --- | --- |
| **13-inch MacBook Pro, M1** | Live RPM and temperatures verified on MacBookPro17,1 running macOS 15.1.1. One fan reported a 1,199–7,199 RPM range. |
| **Other M1 and M2 MacBook Pro models** | One or two fans can have different speed ranges. Check each fan after moving a profile. |
| **M3 and M4 MacBook Pro models** | Some firmware [reserves fan control for macOS](https://github.com/agoodkind/macos-smc-fan/blob/main/docs/research.md). Native Fans stays in monitoring mode in that state. |
| **M5 MacBook Pro models** | The app checks for both mode-key spellings and separates Performance and Super core readings on Pro and Max chips. Base M5 needs a live CPU average from IOHID. |
| **M6 and other unverified models** | Check the live readings on the target Mac. Missing CPU averages or unsupported fan controls prevent manual operation. |
| **[MacBook Air](https://www.apple.com/macbook-air/) and [MacBook Neo](https://www.apple.com/newsroom/2026/03/say-hello-to-macbook-neo/)** | Fanless. You can view available temperatures. These Macs have no fan speed to adjust. |

Physical checks so far cover the 13-inch M1 MacBook Pro. Compatibility checks for other models use [public temperature samples](https://github.com/dkorunic/iSMC/tree/28a7cf18a32911de041bd14f97f0734417fa22eb/internal/reports), hardware documentation, and simulated fan configurations. Those checks cannot confirm that a specific Mac will accept RPM changes.

Manual control is experimental. During an early M1 test the hardware reported Auto and then switched to Manual. Returning to Auto required a separate controller. A later test ended in a watchdog crash and the backup process restored Auto. The [first preview](https://github.com/naufaldi/native-fans/releases/tag/v0.1.0) includes fixes for those failures. The [0.2.0 preview](https://github.com/naufaldi/native-fans/releases/tag/v0.2.0) changes the interface and keeps the same fan controller. Sustained RPM control and recovery on this version have only been tested in simulation.

To check your Mac without changing fan settings, open **Control** and **Sensors**. You can also run the read-only probe. For a copy in your personal Applications folder, run

```sh
"$HOME/Applications/NativeFans.app/Contents/MacOS/nativefans-probe" --json
```

Native Fans uses undocumented AppleSMC and IOHID interfaces. It leaves firmware protections in place. Intel Macs are outside the scope of this build.

## Build from source

Use Xcode 16 or later with the Swift 6 toolchain. The package has no external dependencies. Run these commands from Terminal.

```sh
git clone --branch v0.2.0 https://github.com/naufaldi/native-fans.git
cd native-fans
scripts/build-app.sh
open -R build/NativeFans.app
```

Finder selects the built app. Move it to your Applications folder as described in [Install](#install) to keep one searchable copy.

The build script assembles the icon, app, read-only probe, and control helper. It signs the helper first, stores its SHA-256 digest inside the app, and then signs and verifies the whole bundle. Use the bundle for fan control so the helper and its digest are present.

## Set up a profile

Quit any other fan controller before applying settings. You can still edit and save profiles while Native Fans is read-only.

| Mode | What it does |
| --- | --- |
| **Auto** | Returns fans controlled by Native Fans to macOS. |
| **Fixed RPM** | Holds the target you choose within the fan's reported limits. |
| **Sensor Curve** | Uses the selected sensor to raise the target from minimum to maximum between two temperatures. |

For example, choose **CPU Performance Cores Average**, start the ramp at 45 °C, and set full speed to 85 °C. At 65 °C the preview shows the midpoint of that fan's RPM range. The controller filters small temperature changes to avoid constant adjustments.

Editing or saving a draft does not change fan speed. Use **Apply** to activate it. Once you have a few profiles, switch from the menu bar. Closing the window keeps the app running. Choose **Auto** or quit Native Fans to hand control back to macOS.

To move profiles between Macs, use **Profiles → Export** on one Mac and **Import** on the other. Merge to keep existing profiles or replace them with the imported set. Review each profile before applying it. A missing fan or sensor makes that rule unavailable on the new Mac. Available fans without a usable rule fall back to Auto. Your profiles are stored locally at `~/Library/Application Support/NativeFans/profiles.json`.

## How control works

- Only the bundled helper can write fan mode and target RPM. Starting a control session opens a macOS administrator prompt. Native Fans installs no permanent service.
- The app checks the helper digest before and after copying it to a temporary directory owned by root. A local socket checks the peer identity and a one-time session token. These checks bind the helper to the running app. They cannot verify the publisher of an ad hoc build.
- The helper tracks the fans it takes over. It requests Auto on exit, sleep, lost connection, or 15 seconds without a heartbeat. A separate process can attempt recovery after a helper crash. The app also requests Auto if thermal readings become unsafe or unavailable. A manual profile never resumes automatically after launch or wake.
- **Control & Test** offers a brief check from Auto. The test starts from the highest of the measured speed, current target, and minimum manual speed. It requests up to 800 RPM above that baseline, within the fan's limits. The helper requests Auto after eight seconds or earlier on an error. Check both the measured peak and the current fan mode. A successful speed change alone does not confirm recovery.
- An unverified restore means macOS control has not been confirmed. Pause demanding work and check the current mode with the read-only probe above. The helper can restore only fans it still owns. Once it disconnects, rechecking the hardware cannot force a fan out of Manual. If Manual persists, quit Native Fans and return the fan to Auto using a trusted controller before resuming work. Run just one controller at a time.

## Development

```sh
swift test
scripts/check-write-isolation.sh
build/NativeFans.app/Contents/MacOS/nativefans-probe --json
```

The development command above uses the app in `build`. After moving it to your Applications folder, use the [installed probe](#compatibility) instead.

The tests simulate fan hardware. The probe reports `0` for Auto, `1` for manual, `3` for system-reserved mode and `-1` for unknown. The `canControlAnyFan` field means a fan exposes recognized control keys. It cannot confirm write permission or identify which app set a manual speed. The app checks current ownership and CPU readings separately.

## License

Native Fans is available under the [MIT License](https://github.com/naufaldi/native-fans/blob/main/LICENSE). You can use, modify, and redistribute it. Include the copyright and license notice with copies or substantial portions of the software.
