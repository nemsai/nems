---
name: nems-simulator
description: Test iOS and iPadOS apps in the iOS Simulator pane of your Nems tab - put a simulator next to your terminal with `nems sim open`, get its UDID with `nems sim device`, then tap, type, swipe and read the screen's UI hierarchy with Xcode's MCP tools (xcrun mcpbridge, DeviceInteraction...). Use it to check that iOS work actually runs and behaves, instead of asking the user to look. Only works inside Nems (NEMS_PANE_ID is set).
---

# Nems iOS Simulator

When you run inside Nems (the `NEMS_PANE_ID` environment variable is set), your tab can
have a simulator pane: a live iPhone or iPad screen the user sees next to your terminal.
Nems shows it; you drive it with Xcode's own MCP tools (server `xcrun mcpbridge`; the
user connects them in Nems › Settings › Agents › Xcode tools). Everything you do shows
live in the pane, and the user can click and type in it too.

## The loop

1. `nems sim open` - shows a simulator beside you (the newest iPhone; or name one:
   `nems sim open "iPad Air 11-inch (M4)"`), boots it, and prints its UDID.
2. Start a session on that device with Xcode's tools:
   - Any app: `DeviceInteractionStartSession` with `deviceIdentifier` = the UDID.
   - The project open in Xcode: `DeviceInteractionStartWorkspaceSession`, then
     `DeviceInteractionInstallAndRun` (Xcode builds, installs and launches it). Make the
     simulator the run destination first (`XcodeListRunDestinations`,
     `XcodeSwitchRunDestination`).
3. `DeviceInteractionSynthesize` with an `interactionCommand` (taps like `t 100 200`,
   typing, swipes, buttons). Each call returns a screenshot, the UI hierarchy and the
   app's logs: read the hierarchy and tap by its positions, never by guessing.
4. `DeviceInteractionEndSession` when you're done: a live session is expensive and
   changes what the user sees.

If a tool answers that this agent isn't approved to use Xcode's tools yet, call
`XcodeOpenWorkspace` with the project you're working on: Xcode opens it and asks the
user to approve you. Tell the user to look at Xcode, then try again.

## Commands

| Command | What it does |
| --- | --- |
| `nems sim open [<device>]` | Show a simulator in your tab (a UDID or a name), booting it if needed. Switches the pane if it shows another one. |
| `nems sim device` | The UDID and name of the simulator in your tab. |
| `nems sim list` | Every installed simulator, with UDIDs and states. |

Add `--json` for machine-readable output. Over MCP (`nems mcp`): `sim_open`,
`sim_device`, `sim_list`.

## Without Xcode's project

Build and run with the UDID from `nems sim device`:

    xcodebuild -scheme MyApp -destination id=<udid> -derivedDataPath build build
    xcrun simctl install <udid> build/Build/Products/Debug-iphonesimulator/MyApp.app
    xcrun simctl launch <udid> com.example.MyApp

## Good habits

- Use the simulator in your tab (`nems sim device`), not a device you pick yourself: it's
  the one the user is watching.
- Read the latest hierarchy before each tap; positions change when the screen changes.
- Check both appearances when it matters: `xcrun simctl ui <udid> appearance dark|light`.
- Check landscape when it matters: `xcrun devicectl device orientation set --device <udid> landscapeLeft`
  (or `portrait`, `landscapeRight`, `portraitUpsideDown`). The pane turns with the device.
- Closing the pane leaves the simulator running; shutting it down is the user's call.
