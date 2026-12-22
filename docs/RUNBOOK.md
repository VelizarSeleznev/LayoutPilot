# Runbook

## Build and run

```sh
./script/build_and_run.sh
```

This builds `Release`. The installed app runs all day holding an event tap, and a `-Onone`
build of it measurably costs battery, so `Debug` is opt-in:

```sh
LAYOUTPILOT_CONFIGURATION=Debug ./script/build_and_run.sh
```

To tell them apart in an installed bundle, look in `Contents/MacOS`: a `Debug` build carries
`LayoutPilot.debug.dylib` and `__preview.dylib` alongside the main binary.

User-facing install instructions live in [INSTALL.md](INSTALL.md).

## Project artifacts

- Project file: `LayoutPilot.xcodeproj`
- Build script: `script/build_and_run.sh`
- Codex Run action: `.codex/environments/environment.toml`

Persistent state is stored at:

`~/Library/Application Support/LayoutPilot/configuration.json`

## Git workflow

- Keep completed work committed. After implementing and verifying a coherent change, stage the relevant files and create a focused commit before ending the task.
- Do not commit generated local artifacts such as `.build/`, `LayoutPilot.xcodeproj/`, or generated `.dmg` files.
- If unrelated user changes are already present, leave them intact and commit only the files that belong to the current task.

## Releasing Updates

The production feed is served from GitHub Pages at
`https://velizarseleznev.github.io/LayoutPilot/appcast.xml`. The repository's
Pages source must remain set to the `/docs` directory on the `main` branch.

Installed builds check this feed every six hours. With automatic updates
enabled, Sparkle downloads a signed update in the background and LayoutPilot
restarts briefly to install it. Users can disable this or trigger a manual
check from Settings.

To publish a new update for LayoutPilot:

1. Run the release automation script:
   ```sh
   ./script/release.py
   ```
2. Confirm the version number, build number, and enter release notes. The script will:
   - Update `project.yml` with the new version.
   - Run tests to ensure stability.
   - Build a Release `LayoutPilot.dmg`.
   - Sign the DMG with Sparkle's Ed25519 key.
   - Prepend the new update item block in `docs/appcast.xml`.
   - Commit and push changes to git.
   - Create a GitHub Release and upload `LayoutPilot.dmg`.

For a DMG intended for other people, build with a `Developer ID Application`
certificate and notarize the app before broad distribution. A development-signed
DMG is useful for local testing, but other Macs may show Gatekeeper warnings.

---

## Current scope

- automatic input-source switching by frontmost bundle ID
- UI for app rules and input profiles
- placeholder LLM settings for future expansion

### External global dictation (2026-09-28)

LayoutPilot no longer auto-launches Vibe Read or forwards Fn/Option gestures to
its control socket. With Instant Globe switching enabled, short Fn taps still
switch the input source on release. Long Fn holds do not switch the source;
Fn events pass through so the user's global dictation app can observe them.
Double Option is also passed through. Another app may still bind that gesture.

The gesture regression tests pass. The full 152-test run had one failure in
`testBilingualConversionCorrectsDoubleInitialUppercaseAfterTranslation`
(nil versus `Что`), outside the changed gesture path. Microphone transcription
and insertion through ChatGPT require a live user check.

### Direct Control dictation (2026-09-28)

The delayed Fn-to-F18 experiment was reverted after the user reported that
holding Fn did nothing. ChatGPT hold-to-dictate is now configured as
`LeftControl` in `~/.codex/keybindings.json`. Restart ChatGPT to reload its
native shortcut. LayoutPilot retains short Fn layout switching and does not
launch Vibe Read or synthesize dictation keys. The live Control recording path
needs verification after ChatGPT restarts.

## Event tap health

Count the taps LayoutPilot holds (should be exactly 1, enabled):

```swift
// swiftc count_taps.swift && ./count_taps
import CoreGraphics
var n: UInt32 = 0; CGGetEventTapList(0, nil, &n)
var taps = [CGEventTapInformation](repeating: .init(), count: Int(n)); CGGetEventTapList(n, &taps, &n)
let pid = pid_t(CommandLine.arguments[1])!
print(taps.prefix(Int(n)).filter { $0.tappingProcess == pid }.map { ($0.eventTapID, $0.enabled, $0.avgUsecLatency) })
```

Force the recreate path (coalesced, at most once per 10 s) by posting the distributed
notification `com.velizard.LayoutPilot.reassertEventTap`. The key trace records
`event_tap_reassert`, `event_tap_torn_down`, `event_tap_started`, and any
`event_tap_count_anomaly` or `event_tap_callback_stuck_disabled` from the watchdog.

## Learned layouts

`LayoutMemory` counts letters per layout for each place the user types in and picks a layout when
that place gets focus. It is stored in `~/Library/Application Support/LayoutPilot/layout-memory.json`
(letter counts, site hosts and field names, never the typed text). Deleting the file while the app is
stopped forgets everything.

- Places, most specific first: `site:<host> field:<role|id|label>`, `site:<host>`, `app:<bundle>`,
  `pane:<terminal pane>`, `agent:<name>`, `agent` (shared by terminal agents, Claude and Codex).
- Sign-in, email and password fields and the lock screen are always Latin. An unknown single-line
  form field starts in Latin; an unknown text area or search field keeps the current layout.
- A Globe switch wins until letters are typed. Nothing switches once typing has started in a field.
- Explicit website and "profile" application rules take precedence. A terminal running an agent
  is the exception: the agent's learned layout applies, and its shell gets U.S.
- Each decision is in the key trace as `learned_layout_context`.

Triggers that start with a symbol (`@@`, `@work`) also work by their keys on a Russian layout
(`PhysicalSnippetMatcher`). `""` expands at once in an empty or email field, elsewhere after a space.

A freshly started Zen or Firefox exposes only its window. LayoutPilot sets `AXEnhancedUserInterface`
on it once per process, after which pages and fields are visible. When testing this, do not query the
browser with another accessibility tool at the same time: that can wake it too and hide a failure.

Letters typed in Spotlight (after ⌘Space, until Return, Escape, a click or another app) are not counted
for the app behind it.

An undone conversion stays off, except when its result is a word the user has typed at least 50 times and
20 times as often as the original ("nfr" → "так"); five undos turn that off too. Short words in a row
("b z yt") wait together for the word that confirms the layout.

When testing with Zen, do not launch `/Applications/Zen.app` with a throwaway profile while the everyday
Zen is running: the launch installs a pending update under it, which can break its helper processes. Use a
separate copy of the app with updates disabled.
