# Timed enforcement lockdowns (build 94)

## Semantics

A lockdown holds only the selected Blocking Groups continuously, including
outside their normal blocking windows, during allowance windows, while their
saved schedule is disabled, and during existing temporary pauses. It does not
rewrite the saved schedule. Multiple lockdowns are additive: ending one cannot
release another. Normal scheduling resumes after the final applicable session.

Targets are snapshotted at the start. Editing/deleting a group or ending its
retreat cannot erase that commitment; current targets are enforced additively.
Lockdowns always apply to all updated Apple devices on the same iCloud account.
The session, portable target snapshot, original deadline and early-exit policy
sync; opaque iOS app/category tokens remain device-local. Existing unexpired
local sessions are shared on first reconciliation after updating.
Normal platform authorization and emergency recovery remain available.

## One rule set (iPhone and Mac)

`LockdownSessionRules` (in `Sources/CloudShared/CloudLockdownExitPolicy.swift`)
is the single definition of what a new lockdown may be. Both hosts advertise
the `lockdownPolicy` capability and `lockdownOptions` from it, and both pass
every `startLockdown` request through `LockdownSessionRules.validate`, which
refuses (never clamps) a duration or lock outside the lists. The renderer
only displays the advertised options.

| | iPhone | Mac |
| --- | --- | --- |
| Durations | 1 h, 4 h, 12 h, 24 h, 3 days, 7 days, 30 days | the same |
| Exit lock | passage, passage + wait, or passage + daily checkpoints | the same |
| Passage | 20–300 words (80 without a chosen lock) | the same |
| Wait / checkpoints | 0–30 days | the same |

The two hosts advertise exactly the same list. On iOS a lockdown longer than
Screen Time's one-week schedule limit is enforced by chaining schedules; see
"Long lockdowns on iOS: chained monitor segments" below.

The iPhone saves the chosen policy as `sharedExitPolicy` and generates a
passage of the chosen length. Ending early on iOS goes through
`TimedLockdownSession.advancingExit`, the path that already enforced a
Mac-origin session's wait and checkpoints, so a lock chosen on the iPhone and
one received from a Mac are enforced identically. The synced payload is
unchanged: sessions written by older builds decode as before, and a local
iOS session without `sharedExitPolicy` keeps its 80-word passage exit.

## Cross-device synchronization

`CloudLockdown.swift` stores each immutable session under a separate iCloud KVS
key and writes authorized cancellation as a separate tombstone. This is not
part of the whole preferences document: concurrent starts are additive and old
clients cannot erase sessions by saving their preferences. A persisted local
replica doubles as an offline outbox. Missing cloud data never cancels a local
session, and a late session arrival cannot override its cancellation tombstone.
Expired sessions are pruned; cancellation tombstones last through the original
deadline plus one day. Quota failure leaves local intent intact and reports a
pending sync rather than claiming delivery. Ordinary sync never restarts an
unchanged Mac policy.

Both apps reconcile on launch/foreground and external KVS notifications. KVS
does not guarantee immediate delivery or wake a terminated app to enforce a new
session. Open Holdfast on each device after starting/ending a lockdown. Controls
and status explain delivery delay, missing local targets, missing authorization
and iOS monitoring failure. This is not a remote enforcement acknowledgement.
Every participating app must be updated; on Mac the provider must also be updated
to read the new signed cancellation authorization. Earlier versions remain local.

The Mac signs cancellation authority for specific session IDs through their
original deadline, so a sleeping provider can still receive it; this cannot
authorize weakening a rule or ending an unrelated session. iOS preserves and
checks a Mac-origin session's saved delay/checkpoints before publishing an early
exit. In-progress exit requests remain local; the completed cancellation syncs.

## macOS

The browser-pause path previously deleted rules before `activeRules` could
apply the lockdown override. Both pause validation and effective-rule filtering
now protect held groups. Native/browser pause controls and reported pause status
are suppressed for those groups. Session snapshots persist in the signed policy.
Unauthorised updates cannot remove selected IDs or postpone a running session.
Failed publication rolls back the UI's start/end mutation.

Expiry uses the exact date in the provider's runtime decisions. The dashboard's
schedule lanes and group rows show the override and deadline (**Locked down ·
until [time]**), and the group offers no temporary access while it lasts. Web
enforcement must still be enabled and healthy; creating a session does not
silently clear a safety latch or grant extension permission.

Early exit checks the saved passage and its configured wait/checkpoints on both platforms,
whichever platform started the session.
The former misleading "Rest of today" fixed-duration choice is now "12 hours".

## iOS / iPadOS

Timed enforcement is distinct from app-wide *change protection*. Open
Dashboard → Start lockdown, select groups and duration, then Start lockdown.
The app saves device-local target snapshots, registers one independent
Device Activity expiry monitor per session, and applies independent Managed
Settings stores. Normal allowance/window callbacks cannot clear these stores.
Overlapping sessions use different store names. Rebuilds preserve registered
session monitors and reserve their capacity before normal schedules.

Screen Time receives an outward-rounded 15-minute envelope. Exact intended
times remain in the model; opening/foregrounding Holdfast reconciles
the exact state. iOS callbacks may be delayed until device use. The setup and
dashboard explain this approximation, as accepted by the user. A registration
failure at the start does not apply new lockdown shields (the lockdown is not
started and the app says why). A missing monitor during recovery is reported
and re-registered; a lockdown already shielding this device keeps its shields
(fail closed) until trusted time passes its end. A synced session that was
never admitted on this device (refused for the store budget) applies nothing.
The diagnostics report includes exact/padded end, monitor registration, and
snapshot-shield counts. Sessions created on iOS keep the exit lock chosen at the
start (an 80-word passage if none was chosen; older local sessions keep their
80-word passage); imported sessions keep the originating device's exit policy.
Admission also budgets snapshot/current-target stores against Apple's
[50 named Managed Settings stores per process](https://developer.apple.com/videos/play/wwdc2022/110336/).

## Long lockdowns on iOS: chained monitor segments

Screen Time refuses a non-repeating schedule longer than about a week
(`DeviceActivityCenter.MonitoringError.intervalTooLong`). `LockdownMonitorChain`
(in `Sources/Shared/TimedLockdownSession.swift`) plans how a session is
monitored, as pure date arithmetic:

- **Up to 7 days:** one schedule covering the 15-minute envelope, exactly as
  before chaining. Sessions saved by older builds are unchanged.
- **Longer (30 days, or a longer session synced from another device):** a
  chain of segments of at most 6 days, a day clear of the limit, from the
  envelope's start to its end. A 30-day lockdown is 5 segments (6 when its
  start or end is not on a 15-minute boundary, the last being 15 minutes);
  8 days is 6 + 2, 13 days 6 + 6 + 1.

Every segment uses the session's one monitor name, so a lockdown holds one of
the roughly 20 monitor slots however long it runs; the capacity count and the
diagnostics budget are unchanged.

The shields are not tied to a segment. They are applied when the lockdown
starts. When a segment ends, the monitor extension (which runs with the app
closed) re-applies them and registers the next segment, from the wall clock,
for what trusted time says is left (at least 15 minutes, at most 6 days). Only
when trusted time has passed the exact end does the extension clear them
instead. If Screen Time refuses the next segment, nothing is cleared: the
lockdown stays shielded and the app registers the missing segment the next
time it is opened or foregrounded (`rebuildMonitoringReport`, which never
replaces or shortens a registered segment). A broken link can delay the
release until Holdfast is opened after the end; it can never bring it forward.

Ending early (or a cancellation tombstone arriving by sync) removes the saved
session and stops its monitor; a late callback for it finds no session and
registers nothing. Other lockdowns' chains are untouched.

The diagnostics report shows each session's chain ("N segments of up to 6
days, one monitor" or "single schedule") beside whether its monitor is
registered.

Not verified without a physical iPhone (the simulator has no Screen Time):

- that Screen Time accepts a 6-day segment and the 7-day-plus-15-minute
  envelope, and refuses longer ones as documented;
- that registering the next segment from inside `intervalDidEnd`, under the
  same activity name, is accepted and fires on time with the app closed;
- how late `intervalDidEnd` arrives after a segment ends on a locked or idle
  device, and that the shields hold across that gap (they should: Managed
  Settings stores persist independently of monitors);
- a 30-day lockdown started on the Mac and synced over, run to its end.

## Windows limitation

This repository has a partial executable-blocking service/driver, not a complete
Windows app/filter stack. Its signed-JSON-to-binary policy producer and domain
filtering WFP/DNS implementation are absent. It cannot yet enforce these timed
website/group lockdowns. Completing that requires the Windows implementation,
WDK/signing/install infrastructure and real-device verification; no claim of
Windows lockdown support is made by this change.

## Verification and manual checks

Automated tests cover paused/disabled/unscheduled rules, target preservation,
overlap/expiry, carry-forward protection, iOS snapshot encoding, monitor identity, coarse timing and UI entry.

Before release, on a physical iPhone/iPad with Screen Time authorization:

1. Select a group currently inside an allowance window; start a one-hour lockdown.
2. Verify its selected apps/sites shield immediately, unrelated sites still work,
   and existing temporary access does not release it.
3. Background, reopen, modify the saved schedule and repeat. Start an overlapping
   session; ending one must not release the other.
4. Check exact expiry by reopening Holdfast; separately check coarse background
   expiry on device use. Inspect diagnostics if callbacks are late.
5. Repeat with denied authorization and exhausted monitor capacity; the app
   must explain failure, not show a newly active lockdown.
6. Start a 30-day lockdown (and one synced from the Mac). Check diagnostics
   shows the chain and a registered monitor; after the first 6-day segment
   ends with the app closed, confirm the shields held and the monitor is
   registered again.

On Mac, verify the same selected-site/unrelated-site matrix, existing browser
connections and retry behavior, normal pause restoration after expiry, and
status and schedule-lane details. No live enforcement was toggled by automated tests.

For cross-device release verification (physical devices, still required):

1. Update Mac app/provider and iPhone app; use the same iCloud account and enable
   each device's normal enforcement authorization. Start on Mac, open iPhone,
   verify the same group IDs/deadline and selected-target blocking outside windows.
2. Repeat from iPhone to Mac, including app-only groups whose local targets have
   been configured independently. Missing targets must show a warning.
3. Start different sessions offline on each device, reconnect and reopen both;
   both sessions must remain. End one through its saved policy; only it ends.
4. Keep one device offline while cancelling, then reconnect with its stale
   session. It must consume the cancellation, never resurrect the session.
5. Test a Mac-origin delayed/repeated-confirmation policy from iOS. The initial
   passage must begin the wait, not bypass it. Check unchanged normal browsing.

Automated transport tests use isolated defaults and an in-memory cloud; they
exercise offline/concurrent delivery, tombstones, restart, quota recovery, legacy
preferences writes and idempotence without writing to the user's iCloud account.

Build 94 verification on 2026-09-29: 492 hostless Mac tests and 196 iOS simulator
unit tests passed, plus the lockdown setup UI test (all-device wording and no
start without Screen Time). Logs: `/tmp/holdfast-lockdown-sync-mac.log`,
`/tmp/holdfast-lockdown-sync-ios.log`, `/tmp/holdfast-lockdown-sync-ios-final.log`.
Not deployed by this change; physical cross-device delivery remains unverified.
