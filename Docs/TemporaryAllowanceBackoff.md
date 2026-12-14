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
- A stale passage sheet cannot grant a backoff allowance after the required length has changed. Current policy and duration limits are checked again on confirmation.
- Explicit allowance/backoff settings now survive compilation for groups whose edit-lock policy is None or App default. A locked inherited policy that denies temporary access still vetoes it.

## Wait before access opens

A group's temporary access policy can also set a wait of 0–1,440 minutes (`waitMinutes`; 0 means none). After the passage is accepted the grant is pending: the group keeps blocking, its status is "waiting", and the snapshot carries `accessOpensAt`. Access opens when the wait ends and then lasts the chosen duration. A pending grant can be cancelled without a passage. Adding to a live grant keeps its opening time and extends its end, but is refused if this request's own wait would not have elapsed by that end. The wait is part of the lock: lengthening it is stricter, lowering it is a weakening that needs the group's unlock. Wait-enabled groups, like backoff groups, take temporary access only in the native app.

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
