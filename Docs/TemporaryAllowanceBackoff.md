# Temporary allowance passage backoff

Build 88 added an optional per-Blocking-Group **passage backoff** setting. In the shared group editor it sits in the **Temporary access** section, under **Allow temporary access**, as **Make the passage longer with each use**, with **Back to the base length after (days)** as its reset interval. The same editor is used on iOS, macOS, and Windows.

Build 90 separated the temporary access policy (the editor's **Temporary access**
section) from change protection (its **Lock** section), with independent passage
lengths. Existing lengths are preserved when opening the
editor. Equivalent and strictly stronger changes, including enabling backoff,
do not need an unlock; weaker or mixed changes still do. A non-blocking warning
appears when permanent changes are equally easy or easier than temporary access,
including when backoff could eventually overtake the edit passage.

## Session rules without backoff

A grant lasts 1, 5, 10, 30 or 60 minutes, or 2, 4 or 8 hours. Only durations within the group's session maximum (1 to 480 minutes) and what is left of the current session, counting other devices' spend, are offered. Grants in one contiguous session add up to at most that maximum. The first grant in a session uses the group's access passage (20–300 words); each further grant in the same session doubles it, capped at 128× the base (`TimeAllowancePolicy.passageWordCount` in `Sources/Shared/Lockdown.swift`). The session and its counter end when the allowance expires.

A grant longer than an hour needs twice the passage a one-hour grant would need at that moment, session doubling and backoff included, capped at 38,400 words (`TimeAllowancePolicy.passageWordCount(oneHour:for:)`, `longAccessPassageMultiplier`). It still counts as one grant for the doubling and the backoff. The host computes and checks this length itself on every platform; the access dialog states it before the passage is shown. On the Mac block page an hour or less shares one passage and 2, 4 or 8 hours share a second, twice as long; the helper offers the longer ones only when the filter reports that it accepts them, and an older filter refuses a block-page pause over an hour.

## Backoff

- When enabled, accepted allowance requests add cross-session friction of base × 1, × 2, × 3, × 4, and so on. The session doubling is a minimum: enabling backoff never shortens a passage. Opening or failing/cancelling a passage does not count.
- Reset interval: 1–365 days, initially 7. The fixed interval begins with the first successful grant, not the most recent grant. A day means 24 elapsed hours. The first grant after expiry begins a new interval.
- Counts persist locally across app restarts, allowance expiry, and early cancellation. Each device records its own grants per group, and grants the person's other devices report for that group are added, so a grant taken elsewhere still lengthens the next passage here.
- Disabling the option retains the session-only doubling. Existing saved policies decode with this option off. Removing backoff and shortening its reset interval need the saved change policy; enabling it or increasing the interval is stricter.
- Passage generation is bounded at 38,400 words, the existing worst-case session-policy bound, to prevent overflow or unbounded allocation.
- A stale passage sheet cannot grant a backoff allowance after the required length has grown; if it has become shorter meanwhile (the session ended), the longer passage typed is accepted. Current policy and duration limits are checked again on confirmation.
- Explicit allowance/backoff settings now survive compilation for groups whose edit-lock policy is None or App default. A locked inherited policy that denies temporary access still vetoes it.

## Wait before access opens

A group's temporary access policy can also set a wait of 0–1,440 minutes (`waitMinutes`; 0 means none). After the passage is accepted the grant is pending: the group keeps blocking, its status is "waiting", and the snapshot carries `accessOpensAt`. Access opens when the wait ends and then lasts the chosen duration. A pending grant can be cancelled without a passage. Adding to a live grant keeps its opening time and extends its end, but is refused if this request's own wait would not have elapsed by that end. The wait is part of the lock: lengthening it is stricter, lowering it is a weakening that needs the group's unlock. Wait-enabled groups, like backoff groups, take temporary access only in the native app.

## Batch access

Build 130. Temporary access only: peeks and hall passes are not part of it.

**Strength.** A group's requirement for a request is two numbers: the passage it would need right now for that length of time (base, session doubling, backoff and the over-an-hour doubling included) and its wait. W is *weaker or equal* to S when both of W's numbers are no larger. W is *strictly weaker* when, in addition, at least one is smaller. Groups that are equal, or where one number is smaller and the other larger, are not weaker. A requirement the device cannot read is never weaker. The other conditions (the group's maximum covers the time, its session has room, no other gate forbids it) are checked as the group's own gates, below.

**Start several at once.** The temporary-access dialog can name up to 16 groups. Every one must pass its own gates and accept the chosen duration by itself. One passage is issued: the longest any of them needs. All of them open after the longest wait among them (a wait is only ever lengthened), for the chosen duration. When the passage is submitted everything is checked again, and a changed requirement asks for a new passage. Each group is then granted exactly as a request of its own would be: its own passage length recorded, its own session spend, one grant, its own backoff, its own history entry and its own entry in the shared ledger. If a grant fails at that point (for example Screen Time refuses a monitor) the others stand and the message names the one that failed.

**Add to access that is open.** A group whose passage was typed in the app on this device is an *anchor* while that access is open (not while it is still waiting). Strictly weaker groups can be added to it with no new challenge. Where there were two readings, the stricter was taken:

- The added group's passage is the one it would need for all the time left on the anchor, even if its own session leaves it less.
- The anchor is judged by its own requirement, not by the combined challenge of a batch it was started in.
- If the anchor's session was extended, it counts as the weakest challenge performed for it.
- The added group ends when the anchor ends, or when its own session maximum runs out if that is sooner. It is charged the minutes it gets, rounded up, as one grant.
- A group that already has access, open or scheduled, cannot be added (nothing is extended this way).
- A group joins an anchor once per passage typed for it. When its added access ends first (a shorter session maximum, or ended early), opening it again takes its own passage. Extending the anchor, which costs another passage, lets it join once more. (iPhone and Mac; the Windows app does not have this limit yet.)
- Added groups are never anchors, so nothing can be added "to" one: no chaining. Only the strongest group of a batch started together becomes an anchor.
- An anchor stops taking adds when its policy changes, when its access is extended or replaced from elsewhere, or when it is no longer exactly the access the challenge bought.
- Ending the anchor early ends the groups added to it that still hold that access. This is done by the app when it next handles a command; the Mac filter and the iPhone monitors hold each added group to its own end, which is never later than the anchor's original end.

**Never part of a batch:** a group held by a lockdown or a running Retreat, a Retreat's copy, a group that is off, not on this device, or has temporary access off.

**Per platform.** iPhone: each newly opened group needs a Screen Time monitor to close it again; a batch or an add that does not fit in the 20 is refused, with a message, before any passage is issued. Mac: every group has its own pause in the signed policy (`pausedUntil`, or the pending fields while waiting), so the filter needs no change. Windows: the core applies the same rules in its own document. The batch relationship is device-local; other devices see each group's own entry in the shared ledger. The iPhone block screen and the browser block page keep the one-group flow.

## Browser access and compatibility

Build 90 also routes allowances with a custom access passage different from the
edit passage through the native app, so an older browser helper cannot grant
them using the wrong length. Both native apps preserve the old shared length
when opening an existing group, then save access and edit lengths independently.

Backoff-enabled and wait-enabled groups must request allowances in the native app. The browser helper does not share the app's device-local counter and cannot issue a cheaper, independent passage. Newly published Mac policies turn off the legacy browser opt-in bit as well as marking native-only access, so even older helpers/providers cannot use that path after accepting the updated policy. Native temporary allowances remain available.

The updated helper explains this on the block page. Existing helper installations need `Scripts/update-block-page-helper.sh` to pick up the new wording; an updated provider is needed for browser-origin allowance status reporting. The app bundle contains both updates, but replacing the application alone does not restart these running components. Live provider/helper activation is a separate manual verification step.

## Suspension status

While a grant is open, the group's dashboard row reads **Paused · blocks again at [time]** (or **Paused · still blocked now by [group]** when another group covers the same sites). The status returns to the schedule at expiry. While a grant is still inside its wait, the group reads **Access opens [time] · blocking until then** and its dashboard row stays a blocking row with an **Access requested · opens [time]** line and a **Cancel request** button. The schedule preview remains the saved schedule, not a claim that it is currently enforcing. iOS dashboard counts exclude temporarily allowed rules and also surface retreat-only allowances. Mac status merges local allowances with fresh provider-reported browser allowances; a stale provider heartbeat is not used as current UI evidence.

## Verification and boundaries

Automated coverage includes linear growth, exact reset boundaries, restart persistence, rule isolation, clock rollback, caps, legacy decoding, cloud/native bridging, restrictive inheritance, change-policy weakening, expiration/cancellation retention, rejected grant accounting, browser challenge rejection, legacy browser-opt-in compatibility, and native status rendering. macOS tests are hostless; simulator tests do not establish real Screen Time enforcement.

No live blocking preferences were changed during testing. Physical iPhone allowance grants, active Mac extension/helper upgrades, and the whole real-browser/native allowance cycle remain manual checks.

UI regression notes (build 88, from the native SwiftUI editor that the shared interface has since replaced): the new toggle was initially at the edge of the visible scroll area, so the test now scrolls it fully into view and waits for its accessibility value. A simulator Busy launch failure was resolved by restarting only the simulator. The final backoff-toggle and dashboard-tab rerun passed, with screenshots inspected. The existing 11 UI tests also passed in the broader run.

Final verification: **431 macOS tests and 165 iOS unit tests passed**. Build 88 installed at `/Applications/Holdfast.app`; deep/strict code signature and version verified. No app relaunch, live filter toggle, root helper restart, commit, or external deployment was performed. The build 88 screenshots showed the retired native editor and are no longer kept in the repository; they remain in git history (`Docs/AllowanceBackoff-2026-09-20/`, last present at commit `98c5ec6`).
