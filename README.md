# ConvergentSettings Demo

**Three devices go offline. Each changes a different setting. They reconnect. With the simplest approach, the whole settings document under one iCloud key, two of the three edits are gone. With [ConvergentSettings](https://github.com/rajatslakhina/convergent-settings-kit), all three survive and every device ends up identical.**

This iOS app runs the same scenarios in either mode, switchable with a picker, against the same simulated iCloud key-value store. It shows you the store's keys and the sync events as it goes.

| Offline edits: ConvergentSettings | Offline edits: one shared key | One shared key: store and log |
|---|---|---|
| ![3 of 3 offline edits survived; all devices identical](Demo/Screenshots/sharded.png) | ![1 of 3 offline edits survived; the last upload replaced the others](Demo/Screenshots/one-shared-key.png) | ![One settings.document key; the iPhone and iPad replaced their settings with the Mac's last upload](Demo/Screenshots/one-shared-key-log.png) |

| Same-setting conflict: ConvergentSettings | Its store and event log |
|---|---|
| ![Every device shows light; the iPhone's engine reported the override](Demo/Screenshots/conflict.png) | ![Three keys, one per install, and the iPhone's override event](Demo/Screenshots/conflict-log.png) |

## Why this matters

iCloud key-value storage keeps the last write per key. That is fine for one device. For a user with an iPhone, an iPad and a Mac it means settings sync silently drops edits whenever two devices change things between syncs, and nobody files a bug about a toggle that "didn't stick". The library's README covers the design and its limits. This app lets you watch the failure and the fix happen.

## What you're looking at

- **Mode picker.** *ConvergentSettings* gives each device a `SettingsSyncEngine` that writes only its own key (`cs.shard.<install>`) and joins every shard on read. *One shared key* writes the whole document to `settings.document` on every edit, and replaces local settings with that key on sync.
  - A more careful one-key design merges on read and writes the result back. That converges only if every device that lost a write race survives to merge and write again. The library README explains why shards don't need that.
- **Offline edits.** All three devices go offline. The iPhone turns on dark mode, the iPad adds the *mentions* alert, and the Mac records a launch. Then all three reconnect and sync. The banner counts how many of the three edits every device still shows, and whether the devices agree.
- **Same-setting conflict.** The iPhone and the iPad go offline. The iPhone sets appearance to *dark*, and then the iPad sets it to *light*. When they reconnect, *light* wins on every device. In ConvergentSettings mode it wins because it is the newer edit, and the iPhone's engine reports an `overridden` event, so the lost edit shows up in telemetry. In one-shared-key mode it wins only because the iPad's upload happened to arrive last, and no sync event says which edit lost. The demo's log line about it is the demo's own instrumentation.
- **Device cards.** Each card has an online/offline switch and buttons for your own experiments.
- **iCloud key-value store (simulated).** The keys currently on the server, with their sizes. In the conflict store-and-log screenshot, each shard's value is 203–206 bytes. The library's quota also counts the key name.
- **Event log.** Edits, connectivity changes and the engine's sync events, such as `overridden`. Retirement needs 30 days of clock time, so it does not happen in the demo. The library's tests cover it.

The store is `SimulatedKeyValueCloud` from the library. It models per-key last-writer-wins with offline write queues, so the demo runs on any simulator without an iCloud account. The library also ships `UbiquitousShardStore` for the real `NSUbiquitousKeyValueStore`. This app does not use it.

## How to run it

1. `git clone https://github.com/rajatslakhina/convergent-settings-demo-app.git`
2. Open `Demo.xcodeproj` in Xcode 26 or later. The app uses an iOS 26 SDK API, and it was built and run with Xcode 27.2. Xcode resolves `convergent-settings-kit` from GitHub, up to the next major version from 3.0.11. The demo is pinned to 3.0.11, the version it was run against.
3. Select the **Demo** scheme and an iPhone simulator running iOS 17 or later.
4. Build and run, then tap **Offline edits** or **Same-setting conflict**. Switch the mode picker and run it again.

Launch arguments, used for the screenshots: `-mode sharded|naive`, `-scenario offline|conflict`, and `-scrollTo store|log`.

## Verification

- **Ran on the iOS Simulator.** A dedicated iPhone 17 Pro simulator (iOS 27.2, Xcode 27.2 on macOS 27.2.1) ran this project's code at commit `df394db`. Later commits change only this README and the screenshots. The build resolved `convergent-settings-kit` 3.0.11 from GitHub. The app was launched five times with the launch arguments above, and on each launch `ps` on the Mac showed the app's process still running 5 seconds later. The five screenshots on this page were captured from those runs.
- **CI** ([Actions](../../actions)) resolves the package from GitHub with `xcodebuild -resolvePackageDependencies`, then builds the `Demo` scheme for `generic/platform=iOS Simulator`, with Swift warnings treated as errors for the app target. The [first run](https://github.com/rajatslakhina/convergent-settings-demo-app/actions/runs/48798972159), on GitHub's `macos-26` runner with Xcode 26.6, resolved `convergent-settings-kit` 3.0.11 and the build succeeded.
- **Not verified:** real iCloud sync. The demo uses the library's in-process `SimulatedKeyValueCloud`.

## License

MIT
