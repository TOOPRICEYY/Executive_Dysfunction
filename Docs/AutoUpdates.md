# Auto-updates (Mac: Sparkle 2, Windows: WinSparkle)

Holdfast exists to make its own user's locks hard to escape, so the updater is
treated as part of the attack surface, not as plumbing. This document covers
setup, the release flow on each platform, and the lock-safety analysis. The
analysis ends with the risks that remain, stated plainly.

## What is where

| Piece | Location |
|---|---|
| Sparkle package (exact `2.10.1`, SwiftPM) | `project.yml` → `packages`, `HoldfastMac` dependency |
| Sparkle Info.plist keys | `Config/Mac-Info.plist` (merged into the generated Info.plist) |
| Mac feed URL | `HOLDFAST_SPARKLE_FEED_URL` in `project.yml` (`HoldfastMac` settings) |
| Public EdDSA key (both platforms) | `Config/SparklePublicEDKey.txt` |
| Sandbox mach-lookup exceptions | `Config/Mac.entitlements`, `Config/MacDevelopment.entitlements` |
| Updater controller and menu item | `Sources/MacApp/MacSoftwareUpdater.swift`, `HoldfastMacApp.swift` |
| Mac build, sign, notarize | `Scripts/release-mac-developer-id.zsh` |
| Mac appcast and upload | `Scripts/publish-mac-update.zsh` |
| WinSparkle (exact `0.9.4`, SHA-256 pinned) | `Platform/Windows/ui/CMakeLists.txt` |
| Windows feed URL | `HOLDFAST_UPDATE_FEED_URL` in `Platform/Windows/ui/CMakeLists.txt` |
| WinSparkle wiring | `Platform/Windows/ui/HoldfastUI.cpp` |
| Elevated update applier | `Platform/Windows/scripts/Install-Update.ps1` |
| Elevated signature check (Monocypher `4.0.2` Ed25519, SHA-256 pinned) | `Platform/Windows/tools/HoldfastUpdateVerify.cpp` |
| Windows update zip | `Platform/Windows/scripts/New-UpdatePackage.ps1` |
| Windows appcast and upload (runs on the Mac) | `Scripts/publish-windows-update.zsh` |
| Update hosting repository (public) | `TOOPRICEYY/Executive_Dysfunction`; `HOLDFAST_UPDATE_REPO` in both publish scripts |

`Holdfast.xcodeproj` is committed and generated from `project.yml`. The
Sparkle changes were made in both places by hand, mirroring XcodeGen's output,
so `xcodegen generate` should reproduce them. If XcodeGen's output differs
(ordering or IDs), commit the regenerated project. After Xcode first resolves
the package, commit
`Holdfast.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved`
too. Its pinned revision for `2.10.1` should be
`git ls-remote https://github.com/sparkle-project/Sparkle refs/tags/2.10.1`.

## Hosting and feed URLs

Sparkle and WinSparkle send no credentials, so the feeds and packages must be
publicly readable. They are hosted on GitHub Releases of the public source
repository itself, `TOOPRICEYY/Executive_Dysfunction`. Release assets carry
only signed packages and feeds, never keys.

- **Feeds** live on one fixed release tagged `update-feed`:
  - Mac: `https://github.com/TOOPRICEYY/Executive_Dysfunction/releases/download/update-feed/appcast-mac.xml`
  - Windows: `https://github.com/TOOPRICEYY/Executive_Dysfunction/releases/download/update-feed/appcast-windows.xml`
- **Packages** live on one release per build: `mac-<version>-<build>` and
  `windows-<version>-<build>`.

A fixed tag is used instead of `releases/latest/download/...` because "latest"
would jump between the Mac and Windows releases. Both scripts create every
release with `--latest=false`, so the repository page never shows an update
package or the feed as its "latest release".

**CI.** `.github/workflows/ci.yml` runs only on pushes to `main`, on pull
requests and on manual dispatch. Creating a release, and the tag `gh release
create` makes for it (on the default branch's head), matches none of those, so
publishing never starts a workflow run. If a `release:` or tag trigger is ever
added to CI, make sure it cannot publish or modify releases.

Each platform has **one** compiled-in feed value. Change it there and nowhere
else:

- Mac: `HOLDFAST_SPARKLE_FEED_URL` in `project.yml` (and in the generated
  project). `publish-mac-update.zsh` reads it back from the built app.
- Windows: `HOLDFAST_UPDATE_FEED_URL` in `Platform/Windows/ui/CMakeLists.txt`
  (a CMake cache value).

Both publish scripts take the hosting repository from one variable,
`HOLDFAST_UPDATE_REPO` (default `TOOPRICEYY/Executive_Dysfunction`), and the feed
tag from `HOLDFAST_UPDATE_FEED_TAG` (default `update-feed`). They upload to
that repository and write download URLs pointing into it. Each script refuses
to publish unless the build it is given reads its feed from
`https://github.com/$HOLDFAST_UPDATE_REPO/releases/download/$HOLDFAST_UPDATE_FEED_TAG/`:
the Mac script compares the app's `SUFeedURL`, and the Windows script looks for
the URL inside `HoldfastUI.exe`. So moving the hosting means changing the two
compiled-in values, rebuilding, and setting `HOLDFAST_UPDATE_REPO`.

Both builds refuse a non-HTTPS feed.

Changing a feed URL only affects builds made after the change. Installed
copies keep polling the old URL, so keep the old one serving until everyone
has updated.

### Hosting rules

1. The repository must stay **public**. Sparkle and WinSparkle cannot
   authenticate.
2. Don't delete the `update-feed` release, its tag or its two assets.
   Installed apps poll them daily.
3. Don't reuse the tag names `update-feed`, `mac-<version>-<build>` or
   `windows-<version>-<build>` for anything else.

### What publishing needs on the release Mac

- **Sparkle's tools** (`generate_appcast`, `sign_update`). SwiftPM downloads
  them with the package. They are found under
  `build/mac-release/DerivedData/SourcePackages/artifacts/sparkle/Sparkle/bin`,
  which `release-mac-developer-id.zsh` fills. Point elsewhere with
  `HOLDFAST_SPARKLE_BIN`, or set `HOLDFAST_DERIVED_DATA`.
- **The EdDSA private key**, in the login Keychain (from `generate_keys`), or
  in a file named by `HOLDFAST_SPARKLE_ED_KEY_FILE` (outside the repository,
  mode `600`).
- **The real public key** in `Config/SparklePublicEDKey.txt`. Both scripts
  refuse the placeholder.
- **System tools that ship with macOS and Xcode**: `codesign`, `spctl`,
  `xcrun stapler`, `PlistBuddy`, `ditto`, `curl`, `unzip`, `xmllint`,
  `base64`, `awk`. Without `--upload`, that is all a dry run needs.
- **For `--upload` only: the GitHub CLI** (`brew install gh`), signed in with
  `gh auth login` (or `GH_TOKEN` set) as an account that can write to
  `TOOPRICEYY/Executive_Dysfunction`. A classic token needs the `public_repo` (or
  `repo`) scope. A fine-grained token needs **Contents: read and write** on that
  one repository. The git SSH key used for `origin` does not authenticate `gh`.
  The scripts call `gh release view`, `gh release create` and
  `gh release upload --clobber`.
- **Optional variables**: `HOLDFAST_UPDATE_REPO`, `HOLDFAST_UPDATE_FEED_TAG`,
  `HOLDFAST_MAC_FEED_DIR`, `HOLDFAST_WINDOWS_FEED_DIR` (local working copies of
  the feeds, by default under `build/update-feed/`).

The Mac release build itself (`release-mac-developer-id.zsh`) also needs the
Developer ID Application identity, the two Developer ID provisioning profiles,
and the App Store Connect API key variables (`ASC_KEY_PATH`, `ASC_KEY_ID`,
`ASC_ISSUER_ID`) listed in its header.

## One-time key setup (Gabriel, on the release Mac)

Both apps verify updates with **one ed25519 key pair**. WinSparkle accepts
Sparkle's signature format.

1. Build the Mac app once (any configuration) so SwiftPM downloads Sparkle. Its
   tools are then in
   `build/mac-release/DerivedData/SourcePackages/artifacts/sparkle/Sparkle/bin/`
   (or under Xcode's DerivedData: `SourcePackages/artifacts/sparkle/Sparkle/bin/`).
2. Run `generate_keys` from that folder. It stores the **private key in your
   login Keychain** (item "Private key for signing Sparkle updates", account
   `ed25519`) and prints the public key.
3. Paste the public key, a 44-character base64 string, into
   `Config/SparklePublicEDKey.txt` in place of
   `HOLDFAST_SPARKLE_PUBLIC_KEY_NOT_SET`. Commit that file. The public key is
   not secret.
4. **Back up the private key** right away:
   `generate_keys -x ~/Desktop/holdfast-sparkle-private-key`. Move that file
   into an encrypted store, such as a password manager or an encrypted disk
   image, and then delete it from the Desktop. Use `generate_keys -f <file>` to
   import it on another Mac.
5. **Never commit the private key** or put it anywhere inside this repository.
   `.gitignore` blocks the obvious names, but don't rely on that. To sign from a
   file instead of the Keychain, set `HOLDFAST_SPARKLE_ED_KEY_FILE` to a path
   *outside* the repository with mode `600`. Both publish scripts refuse other
   locations and permissions.

If the private key is lost, installed Macs can only move to a new key through
an update that is a **Developer ID-signed, notarized DMG** signed with the new
key. That is Sparkle's key rotation, and `SUVerifyUpdateBeforeExtraction`
limits it to DMGs. Because the feed must also be signed (`SURequireSignedFeed`),
Sparkle ignores new items until `SUSignedFeedFailureExpirationInterval` (20
days by default) has passed. Windows has no rotation path: a lost key means
reinstalling by hand with `Install.ps1`.

Until the key is set:

- The release script **fails** before building.
- `cmake -DHOLDFAST_REQUIRE_UPDATE_KEY=ON` (`Build.ps1 -ReleaseUpdates`)
  **fails**.
- Debug and development builds run with the updater **switched off**. The menu
  item is disabled, and no unsigned check is ever made.

## Cutting a Mac release

1. Bump `CURRENT_PROJECT_VERSION` (and `MARKETING_VERSION` if needed) in
   `project.yml`, then regenerate or edit the project. The build number must be
   higher than every build already in the feed. The app and the web filter share
   it, which is what makes macOS replace the system extension.
2. Run `Scripts/release-mac-developer-id.zsh`. On top of what it already did,
   it now:
   - refuses the placeholder key and passes the real key to `xcodebuild`
     (`HOLDFAST_SPARKLE_PUBLIC_ED_KEY=...`);
   - checks the built Info.plist for the key, an HTTPS `SUFeedURL`,
     `SUEnableInstallerLauncherService`, `SUVerifyUpdateBeforeExtraction` and
     `SURequireSignedFeed`, and that the app and filter builds match;
   - removes Sparkle's unused `Downloader.xpc`, then re-signs
     `Installer.xpc`, `Autoupdate`, `Updater.app` and `Sparkle.framework`
     inside out with the Developer ID identity, `--options runtime
     --timestamp`, without `--deep`. That follows Sparkle's sandboxing and
     code-signing guide. All of this happens before the filter and the app are
     signed;
   - checks that the signed app carries the `-spks`/`-spki` mach-lookup
     entitlements.

   Output: `build/mac-release/Holdfast-<version>-<build>.zip` (notarized and
   stapled).
3. Run `Scripts/publish-mac-update.zsh build/mac-release/Holdfast-<v>-<b>.zip
   [--notes notes.html] [--upload]`. It:
   - checks the app's signature, Gatekeeper acceptance, stapled ticket and key;
   - fetches the published `appcast-mac.xml`, and refuses to continue on any
     error other than "no feed yet";
   - refuses a build older than the feed's latest. The feed's latest build is
     accepted only as a **resume**: the feed item must already carry this exact
     zip (same version, file name, length and EdDSA signature; Ed25519 is
     deterministic). That case skips `generate_appcast` and goes straight to
     the checks and upload, so a dry run followed by `--upload`, or a retry
     after a failed upload, works. A different zip under an existing build
     number is refused;
   - runs Sparkle's `generate_appcast`. That EdDSA-signs the zip and signs the
     feed itself, because the app sets `SURequireSignedFeed`. Delta updates are
     off;
   - verifies the feed signature;
   - checks that the app's `SUFeedURL` is the feed on `HOLDFAST_UPDATE_REPO`;
   - with `--upload` (gh CLI), creates release `mac-<v>-<b>` in
     `TOOPRICEYY/Executive_Dysfunction` with the zip **first**, then replaces
     `appcast-mac.xml` on `update-feed`.
4. If the release changed `BlockPageServer`, also tell yourself in the release
   notes to run `sudo /bin/bash
   /Applications/Holdfast.app/Contents/Resources/update-block-page-helper.sh`
   (the same script ships in the app from build 129). Sparkle
   replaces the app bundle only. The root-owned LaunchDaemon copy of the helper
   is not touched, so it keeps running the old build until you update it.

## Cutting a Windows release

1. In the Windows build environment (UTM guest), run
   `scripts\Build.ps1 -Architecture ARM64 -SharedUI -BuildNumber <n> -ReleaseUpdates`
   (and `x64` if you ship it). `<n>` must be higher than the feed's latest
   Windows build. Windows numbers its builds independently of the Mac.
   `Build-SharedUI-UTM.zsh` now also copies `Config/SparklePublicEDKey.txt`
   into the guest, but it calls `Build.ps1` without these two options. Run them
   by hand in the guest for a release.
   - CMake downloads `WinSparkle-0.9.4.zip` and checks it against
     `SHA256=6037df37fc263bd1650a1c4949681a9d40ffe991d01f35892a406cb5d103c976`.
     That hash was taken from the GitHub release download on 2026-11-28.
     Cross-check it yourself once before the first release.
   - CMake also downloads `monocypher-4.0.2.tar.gz` from Monocypher's GitHub
     release and checks it against
     `SHA256=38d07179738c0c90677dba3ceb7a7b8496bcfea758ba1a53e803fed30ae0879c`.
     That hash was also taken from the GitHub download on 2026-11-28.
   - The package gains `WinSparkle.dll`, `HoldfastUpdateVerify.exe`,
     `version.json`, `scripts\Install-Update.ps1`,
     `licenses\WinSparkle-COPYING.txt` and `licenses\Monocypher-LICENCE.md`.
2. Run `scripts\New-UpdatePackage.ps1 -Architecture ARM64`. It produces
   `updates\Holdfast-Windows-ARM64-<version>-<build>.zip`.
3. Copy the zip(s) to the Mac and run
   `Scripts/publish-windows-update.zsh Holdfast-Windows-ARM64-...zip [...x64...zip] [--notes notes.html] [--upload]`.
   It:
   - checks the package's contents and that `version.json` matches the file
     name;
   - checks that `HoldfastUI.exe` and `HoldfastUpdateVerify.exe` embed the same
     public key, and that `HoldfastUI.exe` embeds the feed URL on
     `HOLDFAST_UPDATE_REPO`;
   - wraps each zip into `Holdfast-Windows-<arch>-<v>-<b>.hfupdate`: the zip,
     then the 64-byte Ed25519 signature `sign_update` makes over the zip, then
     the 16-byte marker `HFUPDATE-ED25519`. The elevated installer checks that
     inner signature;
   - signs each `.hfupdate` file again with `sign_update` for WinSparkle
     (Keychain or `HOLDFAST_SPARKLE_ED_KEY_FILE`), and verifies both
     signatures;
   - refuses a build older than the feed's latest. The latest build is accepted
     only as a resume, when the feed item already lists identical enclosures
     (same set of architectures, URLs, lengths and signatures). A different zip
     under an existing build number is refused. The prepared `.hfupdate` files
     are written to `build/update-feed/windows/windows-<v>-<b>/` only after
     these checks pass;
   - writes `appcast-windows.xml` with one enclosure per architecture
     (`sparkle:os="windows-arm64"`/`"windows-x64"`) and checks it with
     `xmllint`;
   - with `--upload`, puts the `.hfupdate` files on `windows-<v>-<b>` in
     `TOOPRICEYY/Executive_Dysfunction` first, then the feed on `update-feed`.
     Repeating the run is safe.

   WinSparkle also ships `winsparkle-tool.exe`, which can sign on Windows. It
   is not used here, so the private key never has to leave the Mac.
4. The **first** WinSparkle-capable build has to be installed by hand with
   `Install.ps1`. Older installs have no updater, no installed
   `Install-Update.ps1` and no installed `HoldfastUpdateVerify.exe`.

## How an update is applied

**Mac.**
1. Sparkle checks once a day (`SUEnableAutomaticChecks`, 86400 s), or when
   you choose **Holdfast Preferences → Check for Updates…**.
2. The feed must be signed, and the archive's EdDSA signature is checked
   *before* extraction.
3. Sparkle 2's installer also requires the new app's Developer ID team to
   match.
4. Installation runs through the Installer XPC service, because the app is
   sandboxed.
5. Sparkle quits the app, replaces `/Applications/Holdfast.app` and relaunches
   it.
6. The relaunched app runs its normal `reassert()`. It first asks macOS which
   web filter build is installed. Finding the older build running behind an
   enabled filter preference, it leaves that preference enabled and submits an
   `OSSystemExtensionRequest` activation. The delegate answers `.replace` for a
   newer or identical build, so macOS swaps in the new web filter build while
   the old one keeps enforcing. Once a fresh properties read shows the new
   build enabled, the existing exact-build path runs: preference disabled,
   activation, verification, DNS preparation, preference enabled, ready
   heartbeat.

**Windows.**
1. WinSparkle checks daily, or when you choose **Check for updates…** in the
   window's system menu (Alt+Space, or right-click the title bar).
2. It downloads the `.hfupdate` file and verifies its EdDSA signature. That
   check runs in the user's writable temp folder, so nothing below trusts it.
3. It calls Holdfast's installer callback, which starts the **installed**
   `%ProgramFiles%\Holdfast\scripts\Install-Update.ps1` through UAC
   (`runas`). The UI then closes.
4. `Install-Update.ps1` copies the file into a fresh
   SYSTEM/Administrators-only `%ProgramData%\Holdfast\update-staging`.
5. It runs the **installed** `%ProgramFiles%\Holdfast\HoldfastUpdateVerify.exe`
   (never one from the package) on that protected copy. The tool checks the
   inner Ed25519 signature against the public key compiled into it, using
   Monocypher. On success it writes exactly the verified bytes to `update.zip`
   in staging. Any failure (no key built in, bad marker, bad signature, read or
   write error) exits non-zero, and the update stops before anything is
   extracted or run.
6. It expands the verified zip and refuses reparse points.
7. It refuses a package whose own `version.json` build is not higher than the
   installed one.
8. It runs the package's `Install.ps1`, the same upgrade path as a manual
   install, which preserves `policy.bin` and saved intent.
9. It always restarts `HoldfastEnforcement` if it is not running at the end,
   then reopens the UI unelevated.

## Lock-safety analysis

### Mac

**Quitting for an update is no worse than Quit.** Today the app installs no
termination handler. Quitting during a lock simply exits. The content filter
is a system extension that keeps enforcing without the app. Sparkle's quit is
the same quit. "Install on quit" (when the user enables automatic installs in
Sparkle's prompt) is the same again. No new setting was added. The only
user-facing choices are Sparkle's standard "Skip / Remind me later /
Automatically install", and none of them touch enforcement.

**The one quit that *is* worse is now postponed.** In the existing design,
quitting during an in-flight filter activation leaves an "interrupted
activation" record. The next launch then keeps blocking disabled until a
restart or a proven reset (`hasPersistedActivationAttempt`,
`MacFilterActivationSafety`). So `MacSoftwareUpdater` implements
`updater(_:shouldPostponeRelaunchForUpdate:untilInvokingBlock:)`. While
`isProviderStartupTransitionInProgress`, `isResettingEnforcement` or
`isRemoving` is true, "Install and Relaunch" waits and re-checks every second.
It continues only once enforcement has settled. This is strictly an
improvement on a manual Cmd-Q at the same moment, which this change does not
alter.

**State and settings survive.** Sparkle replaces only the app bundle. Lock
state, rules, ledgers and keychain items live elsewhere, and none of it is
touched:

- the sandbox container's `UserDefaults`;
- the app group `group.com.GabrielPrice.ExecutiveDysfunction`;
- the keychain access groups;
- iCloud key-value storage;
- the root-owned block page helper.

The bundle ID, team and entitlements stay the same, so the new build opens the
same containers.

**System extension replacement.** The standard launch path is:

1. save the filter preference **disabled**;
2. submit activation;
3. prove the exact new build is `enabled` through a properties request;
4. prepare DNS guards;
5. re-enable the preference;
6. wait for a matching ready heartbeat.

Since build 123, every activation is preceded by a properties read
(`preflight-properties`). The decision is pure and unit-tested
(`MacFilterReplacementHandoff.plan` in
`Sources/DesktopShared/MacFilterActivationAuthorization.swift`). If an
**older** build is running (enabled, approved, not uninstalling) and the
loaded preference is enabled and names the filter, the app writes nothing to
the preference. It submits a `replacement` activation and lets the old filter
keep enforcing. The standard path above runs only after a fresh properties
read shows the new build enabled.

What that means for an update:

- *While the old app is quitting and the new one launches*, the old system
  extension and its enabled preference keep enforcing. Replacing the app on
  disk does not touch the copy under `/Library/SystemExtensions`.
- *After the replacement has taken* there is the same brief window of
  disabled web filtering that every app launch already has. It lasts from
  step 1 to step 5, usually seconds. An update causes one such window, exactly
  like quitting and reopening the app. Only the web filter is affected. The
  window opens only once the new build is proven enabled, never before the
  swap.
- **If the replacement fails or stays pending, the old extension keeps
  enforcing** (met since build 123). Every outcome is followed by a fresh
  properties read (`replacement-properties`, decided by
  `MacFilterReplacementHandoff.next`). This covers a failed request (including
  a `.cancel` from the delegate), `.willCompleteAfterReboot`, no answer within
  60 s, and even `.completed`, which is not evidence on its own.
  - **Old build still running:** the preference and its configuration stay
    enabled. The app shows "The web filter update didn't finish; the previous
    filter is still blocking." It retries with backoff (30 s, doubling, capped
    at 30 minutes), and again at every launch and every policy change. Nothing
    sets the activation-safety latch or disabled intent on this path. The
    notice is not a recovery warning or delivery error, so a broken update
    cannot unlock immediate removal while the old filter is healthy.
  - **New build running:** the standard path continues and delivers the
    current policy.
  - **No build running:** the old extension really is gone. An enabled
    preference would point at nothing and could take connectivity down, so
    the standard path runs: it saves the preference disabled first, tries the
    install again, and says plainly that web blocking is off if that fails.
    This is the only failure branch that turns the configuration off, and it
    runs only when macOS reports no running filter at all.
  - **Honest health:** the status shows `.active` and "still blocking" only
    while the filter's own heartbeat is fresh. Otherwise it says the previous
    filter isn't reporting and that Holdfast can't confirm anything is being
    blocked. Health itself is unchanged and heartbeat-based. New rules
    published while the old filter runs show as "behind", because they cannot
    reach a filter whose build the exact-build authorization does not accept.
    The diagnostics report carries the text as warning
    `enforcement.filter-update-unfinished` and in the Enforcement section's
    "problem" row.

  Remaining edges, all on the standard path:
  - If the pre-flight properties read fails four times (about a minute), the
    app falls back to the standard path, as before this change. An unanswered
    read says nothing about whether a provider sits behind an enabled
    preference, and connectivity comes first.
  - A failure after a replacement has already taken (DNS preparation, the
    enabled save) behaves as on any launch. The old filter is gone by then.

  The release tooling still makes replacement failure unlikely for a
  *well-formed* release. It checks that the app and filter builds match, the
  signature, the entitlements, notarization and stapling, and that the build
  increases.

**No downgrades or tampering.**
- The feed is HTTPS-only. Both scripts refuse anything else, and Sparkle
  rejects plain-HTTP feeds under ATS.
- The appcast must be EdDSA-signed (`SURequireSignedFeed`).
- Archives are verified before extraction (`SUVerifyUpdateBeforeExtraction`).
- The new bundle must be Developer ID-signed by the same team.
- Sparkle only offers a higher `CFBundleVersion`. No downgrade or alternate
  feed option is enabled, and no setting can enable one. `SUFeedURL` is
  compiled into the signed Info.plist. Sparkle would let a
  `defaults write … SUFeedURL` override it, so `MacSoftwareUpdater` clears that
  default and returns the Info.plist value from `feedURLString(for:)`. A
  redirected feed would fail the signature checks anyway. Sparkle reads the
  security keys (`SUPublicEDKey`, `SUVerifyUpdateBeforeExtraction`,
  `SURequireSignedFeed`) from the Info.plist only, never from user defaults.
  Channels are not used. `SUEnableJavaScript` and system profiling are off.

**Downgrades by hand (an older Holdfast copy).** Sparkle never offers one, but
an older signed copy can be installed manually. Since build 123:
- `actionForReplacingExtension` compares `CFBundleVersion` of the installed
  and proposed filter (`MacFilterReplacementPolicy`). Older → `.cancel`, same
  → `.replace` (needed for re-signed and development copies), newer →
  `.replace`. An unparseable build on either side → `.cancel`, which keeps
  what is installed.
- The app does not even ask. If the pre-flight finds a newer filter running
  behind an enabled preference, the older app leaves the filter and its
  configuration alone: no preference write, no activation. It shows "This copy
  of Holdfast is older than the installed web filter. The filter keeps its
  newer rules." It journals the downgrade once as a local-state edit, so it
  reaches the iCloud tamper mirror. A build that cannot be compared is treated
  the same way, with its own wording.
- **Policy.** The older app does not write the filter configuration in this
  state. Its exact-build authorization cannot accept the newer filter anyway.
  The newer filter keeps its last accepted policy, and with it its newer
  rules. If anything did deliver an older app's policy, the filter's
  `DesktopPublisherBuildFloor` refuses a policy from an app build older than
  one it has already accepted, on both the vendor-configuration and the
  shared-file paths. Older policy *formats* still decode: every field added
  since is optional. A downgrade therefore cannot weaken the active policy.
  Rule changes made in the older copy do not reach the filter. Health shows
  that as "behind" and the notice says so.
- **Known limit.** If the newer filter is installed but *not* running (blocking
  was paused, or it was switched off in System Settings), the older app cannot
  prove or enable it. It keeps the preference disabled, so it never points at
  a stopped provider. It says plainly that web blocking is off until the
  current Holdfast is installed, sets a delivery error (so the filter counts
  as unhealthy) and journals the event. In that one case a pause outlives its
  time box for as long as the older copy is the installed app. Before build
  123 the older copy would instead have replaced the filter with its own
  older build.

### Windows

- **The service is the enforcement, not the UI.** Closing `HoldfastUI` for an
  update changes nothing. The UI's can-shutdown callback always returns yes,
  just as closing the window already does.
- **Non-enforcement window.** `Install.ps1` stops `HoldfastEnforcement`. Its WFP
  filters are in a dynamic session, so they disappear with it. It then copies
  binaries, runs `--recover` and starts the service again. It waits up to 10 s
  for the service to acknowledge its policy, so the gap is normally a few
  seconds. That is unchanged from a manual upgrade, because restructuring the
  shared installer was out of scope. `Install-Update.ps1` does everything it
  can *before* that point: staging, signature and version checks, and waiting
  for the UI. Afterwards it always restarts the service if an install failed
  part way. The service is also `Automatic`, so a reboot restarts it.
- **Elevation.** The update runs only through UAC. A standard user cannot apply
  an update, or do anything else with `Install-Update.ps1`, without an
  administrator's credentials. The script never uninstalls and never calls
  `Uninstall.ps1`. `Install.ps1` already preserves `policy.bin` on upgrades.
  Installing now also copies the package's `scripts` folder into
  `%ProgramFiles%\Holdfast\scripts`. That folder is admin-owned and readable by
  users, and it includes `Uninstall.ps1`, which still requires administrator
  rights exactly as before.
- **Downgrades.** WinSparkle verifies the EdDSA signature and offers only a
  higher feed version. It does **not** verify signed feeds, so someone who can
  edit the feed could relabel an older, genuinely signed zip as a newer one.
  `Install-Update.ps1` closes that gap by comparing the build inside the signed
  package's `version.json` with the installed `version.json`. It refuses
  anything not strictly newer.
- **No verify-then-use gap.** A user-level process can still replace the
  download in temp after WinSparkle checks it. That no longer matters: the
  elevated script verifies its own admin-only copy with the installed verifier
  and the compiled-in key, and uses only the bytes it verified. A swapped file
  fails closed. The trust root is the admin-owned Program Files install, and
  the `.hfupdate` signature can only come from the private key. A replayed
  older but genuine update passes the signature check and is then stopped by
  the `version.json` comparison above.
- **What the user can change.** WinSparkle keeps its settings (automatic checks,
  skipped versions) in `HKCU\Software\Holdfast\Holdfast\WinSparkle`. The app
  forces automatic checks back on at every launch. None of these settings
  affect enforcement. The feed URL and public key are compiled in.

### Shared risks that remain

1. **Mac replacement failure.** Fixed in build 123: a failed or pending
   replacement keeps the old filter and its enabled configuration, and
   retries (see above). The decision logic is unit-tested
   (`MacFilterReplacementTests`), but the asynchronous controller path has not
   yet been exercised against a real failing `sysextd` replacement. The first
   release that carries it should be watched on one Mac: diagnostics trace
   events `replacement_requested` and `replacement_decided`. The relaunched
   *new* app drives the replacement, so every update to build 123 or later is
   covered, including the update to 123 itself.
2. **The key holder is the adversary.** The person bound by Holdfast holds the
   EdDSA key, the Developer ID identity and the source. The update channel makes
   shipping a weakened build to their own machines more convenient, but no
   cheaper in principle than path 7 in `MacAdministratorHardening.md` (rebuild
   from source). An update still has to pass notarization, and it shows up in
   the public release history of `Executive_Dysfunction`. To raise the cost, keep the exported private key
   with someone else and remove it from the release Mac's Keychain between
   releases.
3. **Every update relaunch costs one short web-filter gap** on the Mac, and one
   service-stop gap on Windows. The gaps are bounded and not under the user's
   control, but they are real.
4. **The block page helper is not updated by Sparkle.** It keeps running the old
   build until `update-block-page-helper.sh` is run. That never weakens
   enforcement, but versions can drift apart. From build 129 the helper writes
   `block-page-status.json`; when a helper is installed without one, the app
   says that it is outdated and shows the command.
5. **Hosting.** If `Executive_Dysfunction` is made private or deleted, or its
   `update-feed` release is deleted, updates silently stop. Locks are
   unaffected. Anyone with write access to that repository can replace the
   feeds, but not sign them: the Mac feed and every package must carry the
   EdDSA signature. The Windows feed itself is unsigned, which is why
   `Install-Update.ps1` re-checks the signed package's build number.

### Decisions worth revisiting

- **Automatic checks are on without asking** (`SUEnableAutomaticChecks`, daily).
  Automatic *installation* is left at Sparkle's default: off, with the user able
  to opt in from the update prompt.
- **`Downloader.xpc` is removed** at signing time, because the app already has
  `com.apple.security.network.client`.
- **Delta updates are off** (`--maximum-deltas 0`), to keep the release folder
  and its failure modes simple.
- **`SUSignedFeedFailureExpirationInterval` is left at its default** (20 days),
  so that key rotation remains possible. Setting it to `0` would make signed
  feeds absolute, at the cost of no recovery if the key is lost.
- **Windows "Check for updates…" lives in the system menu**, because the UI
  window is otherwise entirely `SharedUI`. Adding a SharedUI entry would mean a
  new host command.
- **Windows update packages are signed zips** (`.hfupdate`) applied by
  `Install-Update.ps1`, not an MSI or EXE installer, so they reuse the
  existing, reviewed `Install.ps1`. The inner signature is a trailer rather
  than a signed manifest, so it is checked before any zip parsing.

## Verifying the Mac build

From the repository root on the Mac:

```zsh
# Optional: confirm the hand-edited project matches XcodeGen's output.
xcodegen generate && git diff --stat Holdfast.xcodeproj

xcodebuild -resolvePackageDependencies -project Holdfast.xcodeproj -scheme HoldfastMac
(cd SharedUI && npm run build)

# Debug build (updater present but switched off: placeholder key).
xcodebuild -project Holdfast.xcodeproj -scheme HoldfastMac -configuration Debug \
  -destination 'generic/platform=macOS' build

# Release build exactly as the release script does it, with a throwaway key.
xcodebuild -project Holdfast.xcodeproj -scheme HoldfastMac -configuration Release \
  -destination 'generic/platform=macOS' -derivedDataPath build/mac-release/DerivedData \
  CODE_SIGNING_ALLOWED=NO HOLDFAST_SPARKLE_PUBLIC_ED_KEY=pfIShU4dEXqPd5ObYNfDBiQWcXozk7estwzTnF9BamQ= build
APP=build/mac-release/DerivedData/Build/Products/Release/Holdfast.app
/usr/libexec/PlistBuddy -c Print "$APP/Contents/Info.plist" | grep -E 'SU[A-Za-z]+'
ls "$APP/Contents/Frameworks/Sparkle.framework/Versions/B/XPCServices"

# Desktop unit tests (they do not build the app).
xcodebuild test -project Holdfast.xcodeproj -scheme DesktopEnforcementTests -destination 'platform=macOS'

# The release script must refuse while Config/SparklePublicEDKey.txt is the placeholder.
Scripts/release-mac-developer-id.zsh --skip-notarize
```

The throwaway key above is Sparkle's documentation example. Never ship a build
made with it. To test an update end to end:

1. Install build N.
2. Publish build N+1 to a test feed by overriding `HOLDFAST_SPARKLE_FEED_URL`
   for both builds.
3. While a lock is active, choose **Check for Updates…** and install.
4. Confirm in the diagnostics that the filter reports provider build N+1 and
   that blocking resumes without re-enabling anything.
5. Also try installing while the status is "activating", to see the relaunch
   postponement.
