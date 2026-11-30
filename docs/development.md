# Developer guide — 0.9.4

All app/helper/driver bundles are 0.9.4/build 26. Native arm64, macOS 14+,
system frameworks only. The fourth executable is a small XPC broker.

## Components

- driver/SoundVolumeControl.c: HAL topology, native controls, WriteMix publication.
- common/SharedAudio.h: atomic ring ABI v2.
- common/SecureAudioMemory.c: anonymous allocation and READ-only capabilities.
- common/SecureAudioWriter.c: driver connection, rotation, atomic mapping leases.
- common/SecureAudioReader.c: authenticated connection and reader lifetime.
- broker/main.c: writer/reader trust checks, console gating, revocation.
- forwarder/: physical output IO, sample reader, gain, cleanup.
- app/main.m: menu, readiness, routing, restoration, and status indicator.
- app/UpdateChecker.m and app/UpdateRelease.m: update scheduling, preferences,
  version comparison, and GitHub release lookup.
- tools/signing-policy.c: exact signed-binary hash policy generation.

tests/legacy/SharedAudioTransport.c remains solely for historical POSIX regression tests.
It is not linked into production. Old shm names remain only for migration cleanup.

## Build and test

```sh
make check
make dmg
sh packaging/audit-dmg.sh dist/SoundVolumeControl-0.9.4.dmg
```

Targets: driver-test, processor-test, shared-reader-test, volume-curve-test,
app-test, ipc-test (historical POSIX), and secure-test (anonymous memory/XPC).

The secure test registers a random temporary per-user launchd service, starts
independently signed fixtures, tests access control, then unregisters and removes
its files. It requires permission outside restrictive agent sandboxes. It does
not install a driver, change audio settings, or play a tone.

The writer fixture invokes real driver initialization and WriteMix; only service
discovery is redirected. Tests cover correct PCM, signature and role rejection,
unsafe policy modes, read-only capability enforcement, new allocations on
reconnect, frozen old mappings, and console revocation. The session event is
simulated by a test-only command compiled out of production. This is not an
installed HAL sandbox or real fast-user-switch acceptance test.

Mocked app tests isolate preferences and check readiness, delayed-service
startup and crash retries, output-switch event ordering, automatic routing,
cancellation, failure cleanup, stale output rejection, and safe Quit without
touching audio devices. The helper returns EX_TEMPFAIL only for
initial buffer ETIMEDOUT/ECONNREFUSED; exhausted resets remain fatal. App retries
use fresh helpers, a generation guard, and delays capped at 15 seconds.

`make app-test` also runs the update checker and GitHub release parser
fixtures. They cover update schedules, manual requests during an automatic
check, cancellation, retries, cached results, version comparison, and installer
selection. The app lifecycle fixture covers the red-over-yellow status priority.

## Signing order

1. Build and hardened-runtime sign the broker.
2. Generate its hash requirement into driver/helper Info.plists.
3. Sign the driver and hardened-runtime helper; embed the helper and sign the app.
4. Generate the root-owned reader policy from the signed helper.
5. Package all matching parts together.

There is no circular binary-hash dependency. Never re-sign after generating
pins. The current build is ad-hoc signed. A notarized release needs Developer ID
signing and regeneration/retesting of every pin after final signing.
All release executables target arm64 explicitly. The package audit also checks
the architecture of the installed binaries and both copies of the verifier.

For a distribution build, export `DEVELOPER_ID_APPLICATION` and
`DEVELOPER_ID_INSTALLER` with the respective certificate names in your
keychain, then run `make developer-id-dmg`. This runs the tests and rebuilds
the products in `.build/developer-id`, signing before computing each pin.
The signed installer and disk image are audited under `dist/developer-id`.

To submit the signed DMG to Apple, export `NOTARY_PROFILE` with the name
of your notarytool keychain profile and run `make notarize-dmg`. This
submits the outer DMG, waits, staples and validates the ticket, and repeats
the package audit. Generate the distribution checksum after stapling.
[Apple’s Mac software packaging guide](https://developer.apple.com/documentation/xcode/packaging-mac-software-for-distribution)

For 1.0, use the final Developer ID-signed, notarized package for clean
installation, upgrade, uninstall, and hardware acceptance before publishing.

## Package lifecycle

The DMG installs:

- /Applications/SoundVolumeControl.app (includes forwarder)
- /Library/Audio/Plug-Ins/HAL/SoundVolumeControl.driver
- /Library/PrivilegedHelperTools/org.soundvolumecontrol.broker
- /Library/LaunchDaemons/org.soundvolumecontrol.broker.plist
- /Library/Application Support/SoundVolumeControl/reader.requirement

Preinstall quits the old app, refuses replacement while the virtual output
remains a default, and unloads the broker. Postinstall verifies signatures,
normalizes broker/policy ownership and modes, loads the broker, restarts Core
Audio, clears old public buffers, and opens the app as the console user.
The installer preserves existing registration. The app requests login
registration on its first launch with the new defaults.

The DMG uninstaller verifies restoration, unloads the broker, moves app/broker
files to Trash, removes the driver, and restarts Core Audio. Use the complete
DMG workflow to avoid mismatched identities and orphaned services.

To make an update discoverable in the app, publish a stable GitHub Release
tagged `vMAJOR.MINOR.PATCH` with the audited `SoundVolumeControl-MAJOR.MINOR.PATCH.dmg`
attached. Use a unique version for each published update and keep the tag,
bundle versions, and DMG filename in sync. Attach the DMG before publishing.
The checker in 0.9.4 compares all published stable version
tags and offers the highest version newer than the installed one that has
the matching DMG. Mark new releases as Latest for the 0.8.9 through
0.9.1 builds, which use that GitHub designation. Share prerelease download
links directly with testers. The update menu opens the selected release page
for manual installation.

## Installed validation

After manual installation, `make audio-route-verify` is read-only. Test music, native
keys/Control Center, 60%, mute, Quit, reopen, helper/broker failure,
user switching, display reconnect, sleep/wake, and sustained playback.

Optional audible diagnostic (only intentionally): quit the app, then run the
matching signed helper with --diagnose --always-active --test-tone --run-seconds 3.
It generates a one-second 440 Hz tone. Normal operation never generates a tone.
Only one reader is allowed, and mismatched helper builds are rejected.

See [architecture](architecture.md) and [validation coverage](validation.md).
Record installed results against the [manual acceptance checklist](manual-acceptance.md).
The fixed virtual format is 48 kHz stereo and the helper rejects a mismatched
physical nominal rate. Bounded clock-drift correction is not a general
sample-rate converter. Current CPU/RAM/energy and long-run performance remain
unmeasured; historical process-tap measurements do not describe this transport.

## App icon

The original transparent PNG and macOS ICNS live in `app/Assets`. Regenerate
the ICNS with `sh scripts/build-icon.sh`, then run `make menu-app` to embed it
and refresh the outer app signature. The menu-bar status symbol uses SF Symbols.
