---
name: ios-rebuild-dev
description: "Rebuild TermioMobile and install + relaunch it on the connected iPhone (or the booted simulator with 'sim'), pointed at this Mac's Termio server. Invoke when the user says 'rebuild ios', 'rebuild the iphone app', 'run on my phone', 'preview on iphone', 'ios rebuild', '重新编译 ios', or '装到手机上'."
---

# Rebuild iOS App (local development)

Build `TermioMobile`, install it on the user's iPhone, and relaunch it connected
to this Mac's Termio server — the iOS equivalent of `macos-rebuild-dev`.

Everything is already scripted in `ios/dev-run.sh`: it finds the first connected
iPhone via `xctrace`, builds Debug with `xcodebuild` (automatic provisioning,
derived data in `ios/build/`), installs with `devicectl`, and launches
`sh.termio.mobile` with `-device-invite <termio://device link>` so the app
attaches to this Mac's `termiod` without saving a pairing. The link comes from
`termio pair`. `--terminate-existing`
kills the previous instance, so rerunning the script IS the edit-preview loop.

## Instructions

When invoked, execute these steps sequentially:

1. **Decide the target.** Default is a physical iPhone. If the user said
   "sim"/"simulator" (or no iPhone is reachable and they agree to fall back),
   use the simulator path in step 4 instead.

2. **Run the dev script** from the repo root. Show the tail of the output; on
   build failure show the error and **stop — do NOT install/launch**:
   ```bash
   ./ios/dev-run.sh 2>&1 | tail -20
   ```
   Pass an invite through as `./ios/dev-run.sh 'termio://device?…'` only if the
   user asked for another device. `TERMIO_CLI=termio-dev ./ios/dev-run.sh` pairs
   with the dev channel's server instead of the released one.

3. **Triage the common failures** instead of retrying blindly:
   - *"No iPhone found"* — the phone must be plugged in (or Wi-Fi paired) and
     have trusted this Mac. Show the `xcrun xctrace list devices` output the
     script printed and ask the user to connect/trust, or offer the simulator.
   - *Provisioning/signing errors* — the first device build needs Xcode signed
     into the personal team; tell the user to open `ios/TermioMobile.xcodeproj`
     once in Xcode and fix Signing & Capabilities, don't try to edit the pbxproj.
   - *Install OK but launch fails / app crashes on open* — iOS 16+ needs
     **Developer Mode** on (Settings ▸ Privacy & Security ▸ Developer Mode), and
     the developer certificate must be trusted (Settings ▸ General ▸ VPN &
     Device Management).
   - *"No termio://device invite"* — `termio pair` prints one only when this
     Mac has an address a phone can reach: Allow Paired Devices on in Settings ▸
     Server, or `termio server tailscale on`.
   - *App launches but shows no sessions* — on the same Wi-Fi the Mac termio app
     must be running, because it holds the port the phone dials (8795 release,
     8796 dev). Offer to run the `macos-rebuild-dev` skill to (re)start it.

4. **Simulator fallback** (only when asked or when no device is available).
   Pick the booted simulator if one exists, otherwise the first available
   iPhone from `xcrun simctl list devices available`:
   ```bash
   cd ios
   SIM=$(xcrun simctl list devices available | grep -m1 'iPhone.*Booted' \
       | sed -E 's/.*\(([0-9A-F-]+)\).*/\1/')
   [[ -n "$SIM" ]] || SIM=$(xcrun simctl list devices available | grep -m1 'iPhone' \
       | sed -E 's/.*\(([0-9A-F-]+)\).*/\1/')
   xcodebuild -project TermioMobile.xcodeproj -scheme TermioMobile \
       -configuration Debug -destination "platform=iOS Simulator,id=${SIM}" \
       -derivedDataPath build build 2>&1 | tail -12
   xcrun simctl boot "$SIM" 2>/dev/null || true
   open -a Simulator
   xcrun simctl install "$SIM" build/Build/Products/Debug-iphonesimulator/TermioMobile.app
   # In the simulator the Mac is 127.0.0.1. `pair --url` mints an invite for
   # that address; the invite carries the pairing token, so do not print it.
   INVITE=$(termio pair --url http://127.0.0.1:8795 | grep -m1 '^termio://device')
   xcrun simctl launch --terminate-running-process "$SIM" sh.termio.mobile \
       -device-invite "$INVITE"
   ```
   Use `termio-dev` and port 8796 for the dev channel. Remember: simulator
   UserDefaults overrides only work via launch arguments, not `simctl defaults
   write` (see the `ios-sim-defaults` memory).

5. **Report** the result: device (name/UDID) or simulator, build outcome, and
   whether the app launched. If it built and launched, remind the user the app
   attached with a one-off invite and, on the same Wi-Fi, needs the Mac termio app
   running.

## Notes

- Device builds require the iPhone unlocked during install; `devicectl` errors
  out on a locked passcode-protected phone.
- The script builds **Debug** — fine for previewing; there is no separate
  release/bundle step like the Mac app's icon dance.
- Do NOT modify `ios/dev-run.sh` or the pbxproj as part of a rebuild.
- After a UI change lands on the simulator, screenshots can be taken with
  `xcrun simctl io booted screenshot /tmp/ios.png`; on a physical phone, ask the
  user for a screenshot instead.
