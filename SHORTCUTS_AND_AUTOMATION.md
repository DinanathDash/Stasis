# Stasis automation with Shortcuts and Siri

## Create a shortcut

Start with **Get Battery Status**. It shows a notification without changing your charging settings.

1. In Stasis, open **Settings → Shortcuts & Help**.
2. Find **Get Battery Status** and choose **Copy & Create Shortcut**. Stasis copies `stasis://status` and asks Shortcuts to open a blank shortcut.
3. Add a **URL** action and paste the copied address. Add **Open URLs** immediately below it so it receives the URL.
4. Name the shortcut, for example **Show my Stasis battery**, and click Run. Allow Stasis notifications if prompted.
5. Say “Siri, Show my Stasis battery.”

If the editor doesn't open, create a new shortcut in Shortcuts and continue from step 3. To repair an existing workflow, replace the failing Stasis action with **URL → Open URLs**. The status URL displays a notification only. If another action needs the battery reading as input, use the native **Get Battery Status** action on a build that supports it.

## Why a built-in Stasis action can stall

GitHub release builds are signed ad hoc and have no Apple Team ID. Shortcuts can list their native App Intents even when macOS cannot connect to Stasis to run them. A spinner followed by `LinkDaemon.ProcessRegistry.Errors error 0` can indicate this problem. **Open URLs** uses the app's registered URL scheme instead.

A separate limitation applies to **Start Battery Calibration**. Stasis needs both adapter control and charging control to run the full cycle. Calibration is unavailable on Macs using native charge limits. Changing the signing identity or opening a URL does not enable that capability. On a supported Mac, wait for a fresh battery reading and let any active override or calibration finish before starting a new cycle.

## URL reference

You can also open a Stasis URL from Terminal, Raycast, Alfred or a script. For a test with no notification requirement, run `open "stasis://menu"`. A successful `open` command means macOS accepted the URL for delivery. Check Stasis to confirm the result.

| Action | URL |
| --- | --- |
| Open menu | `stasis://menu` |
| Open Settings | `stasis://settings` |
| Open Dashboard | `stasis://dashboard` |
| Show battery status | `stasis://status` |

The commands below can change charging settings or start a battery cycle. Some enable managed charging. Only use a command if your Mac supports the action and you want to apply the change. For switches, an explicit `enable=true` or `enable=false` avoids toggling the setting each time the shortcut runs.

| Action | Example URL |
| --- | --- |
| Set charge limit | `stasis://charge-limit?value=80` |
| Top up to 100% | `stasis://topup?enable=true` |
| Enable sailing mode | `stasis://sailing?enable=true` |
| Set sailing range | `stasis://sailing-limit?value=5` |
| Force discharge | `stasis://force-discharge?enable=true` |
| Start calibration | `stasis://calibrate?action=start` |
| Cancel calibration | `stasis://calibrate?action=cancel` |
| Enable heat protection | `stasis://heat-protection?enable=true` |
| Set heat protection threshold | `stasis://heat-protection-limit?value=35` |
| Enable MagSafe LED control | `stasis://magsafe-led?enable=true` |
| Prevent sleep while discharging | `stasis://sleep-while-discharging?enable=true` |

If an older shortcut uses `stasis://calibrate`, specify exactly one action, either `?action=start` or `?action=cancel`. Stasis rejects missing, repeated and unrecognized actions on this URL to avoid starting a cycle by mistake.

## Check a development build

The native actions in [Stasis/Intents](Stasis/Intents) use Apple's App Intents framework. To inspect the installed app without changing it, run these commands.

```sh
codesign --verify --deep --strict /Applications/Stasis.app
codesign -dv /Applications/Stasis.app 2>&1 | grep '^TeamIdentifier='
```

`TeamIdentifier=not set` means the app has no signing team. A valid ad hoc signature can still pass the first check.

To build locally with your own team, configure an Apple Development signing identity in Xcode. Select the same team for the app, XPC reader, charging helper and SMC framework. Alternatively, replace `YOURTEAMID` below with your ten-character Team ID. **This developer script quits and replaces the installed Stasis app.**

```sh
STASIS_DEVELOPMENT_TEAM=YOURTEAMID ./build_and_install.sh
```

With this option the script checks the build's signature, signing teams and metadata for **Get Battery Status** and **Start Battery Calibration** before replacing the app. Without it, Xcode uses the project's signing settings. To test native dispatch, run the built-in **Get Battery Status** action in Shortcuts and check its result. Signature and metadata checks alone cannot confirm that macOS will run the action.
