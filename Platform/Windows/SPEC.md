# Holdfast for Windows — development specification

Status: experimental, implemented in this directory. Not a production
installer and not a complete Windows edition. See `README.md` for build,
install, test and recovery steps and for **Known limitations**.

## 1. What exists

- `core/` — portable C++20 (no Win32): the binary policy format and validator
  (`Policy`), and the workspace rules (`Workspace`): Blocking Groups, schedules,
  change locks (passage, delay, daily checkpoints), temporary access with its
  wait, backoff and session maximum, bypass history, and the snapshot the
  shared UI renders. Built and tested on any host by CMake/ctest.
- `service/` — `HoldfastService.exe`, a SYSTEM service. It blocks the network
  traffic of selected executables with per-application Windows Filtering
  Platform filters in a dynamic session (released when the process exits), and
  serves the workspace over a named pipe.
- `ui/` — `HoldfastUI.exe`, a WebView2 host for the shared React bundle in
  `/SharedUI`. It has no rules of its own: every change is a pipe request the
  service authorizes.
- `tools/HoldfastCtl.exe` — administrator tool for the older binary policy
  file (`policy.bin`) and `status.json`.
- `driver/` — an unbuilt kernel-driver prototype, not packaged or installed.

Not implemented: website or category filtering, usage budgets, retreats,
all-device lockdowns, and any settings sync with Apple devices. A CloudKit
development sign-in and record round trip exist as standalone test harnesses
only; they never read or write groups.

## 2. Workspace pipe

`\\.\pipe\Holdfast.Workspace.v1`, message mode, local clients only, one
instance (the service refuses a name another process already holds and keeps
retrying). DACL: SYSTEM and Administrators full, Interactive Users read/write.
Any interactive user can send requests, so the service treats every request as
untrusted; the UI also checks that the pipe server is the running service.

Request: `{"version":1,"id":"<36 characters>","command":{"type":…}}`, at most
512 KiB and at most 16 levels of nesting. Reply: `{"version":1,"id":…,"ok":bool,
"result"|"error":…}`. Commands: `snapshot`, `saveGroup`, `deleteGroup`,
`setEnforcement`, `requestTemporaryAccess`, `addToTemporaryAccess`,
`cancelTemporaryAccess`,
`requestGroupUnlock`, `submitChallenge`, `useHallPass`, `endHallPass`,
`setHallPassesPerWeek`, `cancelHallPassChange`, `usePeek`, `useBonusPeek`,
`setPeekSettings`, `cancelPeekChange`. Loosening a lock, turning enforcement
off, temporary access and unlock steps return a typed-passage challenge first;
only `submitChallenge` with the exact passage, before it expires and before any
other saved change, applies them.

## 3. State on disk

`%ProgramData%\Holdfast` (SYSTEM and Administrators full control):
`workspace.json` (atomic replace), `workspace.json.bak` (the last good copy,
used if `workspace.json` cannot be loaded), `policy.bin`, `status.json`,
`enforcement.log` (rotated at 1 MiB). The workspace file is capped at 4 MiB;
bypass history is trimmed oldest-first to about 1 MiB.

## 4. Rules the host enforces

- A save that loosens a group (fewer targets, shorter windows, weaker lock,
  more or easier temporary access, shorter wait) needs the group unlocked.
- Temporary access: 10, 30, 60, 120, 240 or 480 minutes within the group's
  session maximum (1–480) and its remaining session budget. The passage
  doubles with each grant in a live session, and with `resetDays` grows with
  each grant in that period. A request longer than an hour (120, 240 or
  480 minutes) needs twice that one-hour passage, capped at 38,400 words; each request still
  counts as one grant. The host issues and checks this length itself;
  `temporaryPassageWords` in the snapshot is the one-hour count. With `waitMinutes`
  (0–1440) access opens only after the wait; blocking continues until then
  and a pending grant can be cancelled without a passage. The snapshot lists
  the durations accepted right now in `temporaryPolicy.durations`.
- Hall passes: 2 per rolling week by default (`hallPassesPerWeek`, 0–7); a
  use returns 7 days after it. `useHallPass` needs no passage: distinct,
  eligible groups (enabled, `hallPassAllowed` not false), 30/60/120/240/480
  minutes and an explanation of 20–1000 code points after trimming. One runs
  at a time, never longer than 8 hours from its start; `endHallPass` ends it
  without a refund. Peeks: one per blocking group per `peekIntervalHours`
  (default 8, 1–24) on this device; a group's peek is available again the
  interval in force now after that group's last peek started, and peeking one
  group never uses another's. `usePeek` names one `groupID` (an older
  `groupIDs` list is accepted only with exactly one group). Each peek is
  `peekMinutes` long (default 8, 1–30, never more than 30 from its start),
  only for a group that is blocking now and not under the hall pass; several
  groups may be peeked at once, each with its own end; no passage, no
  explanation, no early end, no extension. Stored as `peekUses` (group ID to
  last start) and `peekActives`; an older shared `peekLastStartedAt` still
  counts against every group until it ages out, and an older `peekActive`
  becomes one running peek per group it named, each counted as used.
  One-off correction (build 128): a `peekIntervalHours` over 8 (in force or
  waiting) saved without `peekIntervalCorrected` becomes 8 on load; the mark is
  then saved, so a longer interval chosen later stays.
- Bonus peeks (capability `bonusPeek`): once a group's regular peek is used
  (it is waiting for its interval) and under every other peek condition,
  `useBonusPeek` (`groupID`) opens that group for the effective length L and
  records a cost of ceil(L/5) minutes (8→2, 6→2, 5→1, 4→1, 3→1, 2→1, 30→6);
  refused when L − cost < 1. It is a `peekActives` entry with `"bonus": true`,
  bounded at L, and does not touch `peekUses`, so the regular peek comes back
  on its own schedule. Costs are `peekPenalties` (`[{id, startedAt, minutes,
  expiresAt}]`, at most 256); each lasts `peekBonusPenaltyDays` (default 4,
  1–14) days from when it was taken, and keeps that expiry if the setting
  later changes. The effective length of every peek, regular or bonus, is
  max(1, `peekMinutes` − unexpired costs). Saved costs are clamped wherever
  they are read, never refused or dropped early, so editing one cannot loosen
  peeks: minutes to 1–30, a start at most 5 minutes ahead of the clock, an
  expiry at most 14 days after the start; the clamped values are written back
  on the next commit and a cost is removed only once expired. Apple devices
  share costs through iCloud; Windows has no iCloud, so here costs are
  device-local, kept only in this device's `workspace.json`. History entries
  use reason `bonusPeek` with `bonusCostMinutes`. The snapshot's `peek` adds
  `effectiveMinutes`, `penalties` (`{minutes, expiresAt}`, soonest first,
  omitted when empty), `bonusPenaltyDays` and `pendingBonusPenaltyDays`
  (`{value, effectiveAt}`); `pending` is sent only when the waiting length or
  interval differs from what is in force. Each group adds `bonusPeek`
  (`{ok, reason?, minutes, cost}`).
- Settings: lowering the weekly count, shorter peeks, longer gaps and a
  longer-lasting bonus peek cost apply at once; a raise of the weekly count
  applies 7 days later, and any looser peek setting (including a
  shorter-lasting cost, `peekPending.bonusPenaltyDays`) 4 days later; both can
  be cancelled, and a change already waiting keeps its recorded `effectiveAt`.
  A mixed request applies its tightening parts at once.
  `setPeekSettings` takes an optional `bonusPenaltyDays`; absent keeps the
  value currently requested (the waiting one, else the one in force). Turning `hallPassAllowed` back on is a loosening. Neither touches
  temporary-access pauses, budget or backoff, and all of it stays in the local
  `workspace.json`.
- Peek downtime (capability `peekDowntime`): `peekDowntime` is a list of at
  most 16 windows `{days, start, end}` (`days` 1-7, Sunday = 1, the days a
  window starts on; `start`/`end` minutes after local midnight, 0-1439; an end
  at or before the start crosses midnight, equal is 24 hours). It is local to
  this PC and not synced. While the local time is inside a window no regular
  peek can start on any group (`peekEligible` and `usePeek` answer
  `Peek downtime until <time>.`); one already running runs to its end. A bonus
  peek is then offered even where the regular peek is unused, with
  `bonusPeek.passageWords: 20`: `useBonusPeek` returns a 20-word challenge, and
  the peek starts and its cost is recorded only when `submitChallenge` accepts
  it, after every condition is checked again. `setPeekSettings` takes an
  optional `downtime` (absent keeps what was last asked for); malformed
  windows are refused. Minutes of the week a change adds apply at once;
  minutes it removes stay for 4 days (`peekPending.downtime`, same
  `effectiveAt` and `cancelPeekChange` as the other peek settings), and a
  change that does both keeps the union in force meanwhile (refused if that
  cannot be written in 16 windows). Saved windows that do not read cleanly
  are read the stricter way (unreadable days: every day; unreadable times: 24
  hours; not a list or over 16: the whole week). Clock and zone changes:
  while any downtime is set, the service records each UTC offset its local
  time implies (`peekZoneOffsets`, `[{offset, seenAt}]`, 15-minute steps,
  refreshed hourly without a new revision, at most 8); every offset seen in
  the last 4 days is also read, and downtime is in force if any reading is
  inside a window. The snapshot's `peek` adds `downtime` (always),
  `pendingDowntime` (`{windows, effectiveAt}`, only while a waiting change
  would uncover time) and `inDowntimeUntil`.
- Batch temporary access (capability `batchAccess`, passage/wait policies
  only). `requestTemporaryAccess` may add `groupIDs` (2-16 distinct existing
  groups, `groupID` among them). Each group must pass exactly what its own
  request would; the one challenge is the longest passage any of them needs
  for those minutes and all open after the longest of their waits
  (`challenge.batch`: `groupIDs`, `minutes`, `words`, `waitMinutes`,
  `wordsSetBy`, `waitSetBy` when a wait applies). `submitChallenge` checks
  every group again and grants all or none; each group records its own pause,
  backoff and history entry as on its own. Every accepted temporary-access
  challenge records an anchor in `batches`
  (`{anchorID: {words, wait, policy, added: [{id, until}]}}`): the group that
  itself needed the most words (then the longest wait, then the first named),
  with that group's own words and wait. While an anchor is open (not waiting)
  and its `temporaryPolicy` is unchanged, `addToTemporaryAccess`
  (`anchorGroupID`, `groupIDs` 1-16) opens other groups with no challenge
  when each is strictly weaker: the passage it would need now for the
  minutes left is no longer than the anchor's, its wait is no longer, and one
  of the two is strictly less; it must allow temporary access and have no
  access open or scheduled. An added group ends with the anchor, or sooner
  at its own session maximum, and gets its own pause (marked `added`), backoff
  grant and history entry (reason `unspecified`). The whole command is
  refused, naming the group, if any group fails. Added groups never become
  anchors (no chaining), even if later extended by their own challenge.
  `cancelTemporaryAccess` on an anchor also ends the groups added to it;
  deleting the anchor does too. Each group in a snapshot carries
  `batchAddable` (`{ok, reason?, anchorGroupID, untilAt}`) while an anchor is
  open (not the anchor itself), and the snapshot lists open anchors
  in `accessBatches` (`[{anchorGroupID, untilAt, groupIDs}]`).
- Turning enforcement off needs a passage of at least 80 words, and at least
  the longest change passage among enabled groups, and is recorded in bypass
  history.
- A group is reported as blocking only while the service has confirmed its
  filters are installed; otherwise it is reported as not confirmed
  (`unsupported`).
