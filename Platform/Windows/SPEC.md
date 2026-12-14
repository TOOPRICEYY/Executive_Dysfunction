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
`setEnforcement`, `requestTemporaryAccess`, `cancelTemporaryAccess`,
`requestGroupUnlock`, `submitChallenge`, `useHallPass`, `endHallPass`,
`setHallPassesPerWeek`, `cancelHallPassChange`, `usePeek`, `setPeekSettings`,
`cancelPeekChange`. Loosening a lock, turning enforcement
off, temporary access and unlock steps return a typed-passage challenge first;
only `submitChallenge` with the exact passage, before it expires and before any
other saved change, applies them.

## 3. State on disk

`%ProgramData%\Holdfast` (SYSTEM/Administrators full control, Users read):
`workspace.json` (atomic replace), `workspace.json.bak` (the last good copy,
used if `workspace.json` cannot be loaded), `policy.bin`, `status.json`,
`enforcement.log` (rotated at 1 MiB). The workspace file is capped at 4 MiB;
bypass history is trimmed oldest-first to about 1 MiB.

## 4. Rules the host enforces

- A save that loosens a group (fewer targets, shorter windows, weaker lock,
  more or easier temporary access, shorter wait) needs the group unlocked.
- Temporary access: 10, 30, 60, 120, 240 or 480 minutes within the group's
  session maximum (10–480) and its remaining session budget. The passage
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
  becomes one running peek per group it named, each counted as used. Lowering the weekly count, shorter peeks and
  longer gaps apply at once; anything looser applies 7 days later and can be
  cancelled. Turning `hallPassAllowed` back on is a loosening. Neither touches
  temporary-access pauses, budget or backoff, and all of it stays in the local
  `workspace.json`.
- Turning enforcement off needs a passage of at least 80 words, and at least
  the longest change passage among enabled groups, and is recorded in bypass
  history.
- A group is reported as blocking only while the service has confirmed its
  filters are installed; otherwise it is reported as not confirmed
  (`unsupported`).
