# Holdfast

Holdfast blocks the apps and websites you choose, at the times you choose, on
iPhone, Mac and Windows, and makes those blocks deliberately hard for *you* to
undo in a weak moment. It is published on the App Store as **Digital Holdfast**.

The whole design rests on one asymmetry:

> **Making a block stricter is always instant. Making it looser always costs something:** typing, waiting, or spending a limited allowance.

| ![Dashboard on a desktop](Docs/images/dashboard-desktop.png) | ![Dashboard on a phone](Docs/images/dashboard-phone.png) |
| :--: | :--: |
| Mac and Windows | iPhone |

<sub>Screenshots come from the shared interface's built-in preview (`?preview=1`), which uses sample data and enforces nothing.</sub>

## Contents

- [Status by platform](#status-by-platform)
- [The model in one picture](#the-model-in-one-picture)
- [Vocabulary](#vocabulary)
- [Is this blocked right now?](#is-this-blocked-right-now)
- [Ways through a block](#ways-through-a-block)
- [Changing a group: the Lock](#changing-a-group-the-lock)
- [Committing ahead: lockdowns and Retreats](#committing-ahead-lockdowns-and-retreats)
- [What syncs and what stays on the device](#what-syncs-and-what-stays-on-the-device)
- [How it is built](#how-it-is-built)
- [What Holdfast cannot do](#what-holdfast-cannot-do)
- [Build and run](#build-and-run)
- [Releases and updates](#releases-and-updates)
- [Further reading](#further-reading)

## Status by platform

| | iPhone | Mac | Windows |
| --- | :--: | :--: | :--: |
| **Maturity** | TestFlight | Developer ID release, auto-updating | Experimental, unsigned developer package |
| **How it blocks** | Apple Screen Time shields | Network Extension content filter | Per-application network filters (Windows Filtering Platform) |
| Block websites | ✅ | ✅ | ❌ |
| Block apps | ✅ the app itself | ✅ the app's network connections | ✅ the app's network connections |
| Block categories | ✅ Apple's app categories | ✅ website categories | ❌ |
| Weekly schedule | ✅ | ✅ | ✅ |
| Daily usage limit | ✅ | ❌ | ❌ |
| "Everything except…" mode | ✅ apps and websites | ✅ websites | ❌ |
| Lock on changes | ✅ | ✅ | ✅ |
| Temporary access | ✅ | ✅ | ✅ |
| Hall passes and peeks | ✅ | ✅ | ✅ |
| Lockdowns and Retreats | ✅ | ✅ | ❌ |
| Choose which groups a device enforces | ✅ | ✅ | ❌ |
| Settings sync | ✅ iCloud | ✅ iCloud | ❌ stands alone |
| Bypass history | ✅ | ✅ | ✅ |
| Blocks deleting the app | ✅ (blocks deleting *any* app) | ❌ | ❌ |

Windows details are in [Platform/Windows/README.md](Platform/Windows/README.md). Do not rely on the Windows build as a real blocker yet.

## The model in one picture

Everything you configure is a **Blocking Group**. A group answers four questions.

```mermaid
flowchart LR
    G(["Blocking Group"])
    G --> W["<b>What</b><br/>websites, apps, categories<br/>or everything except them"]
    G --> T["<b>When</b><br/>weekly blocked times<br/>and an optional daily limit"]
    G --> L["<b>Lock</b><br/>what it costs to loosen,<br/>switch off or delete the group"]
    G --> O["<b>Ways through</b><br/>whether temporary access,<br/>hall passes and peeks apply"]
```

The same four sections make up the group editor:

| When | Lock | Ways through |
| :--: | :--: | :--: |
| ![Schedule painter](Docs/images/editor-when.png) | ![Lock section](Docs/images/editor-lock.png) | ![Temporary access section](Docs/images/editor-temporary-access.png) |

Groups are independent. A website or app is blocked if **any** group in force names it, so pausing one group does not open something a second group also covers.

## Vocabulary

| Term | Meaning |
| --- | --- |
| **Blocking Group** | One set of targets with its own schedule, Lock and ways through. The unit of everything. |
| **Passage** | A block of generated text you must retype exactly (ignoring capitals and extra spaces). It is friction, not a password: there is nothing to remember, only effort to spend. |
| **Lock** | What it takes to *change* a group for the worse. It never pauses blocking. |
| **Temporary access** | A timed pause of one group, bought by typing a passage. |
| **Hall pass** | A timed pause of chosen groups on one device, bought from a small weekly allowance. |
| **Peek** | A few minutes' pause of one group on one device, free but rationed by time. |
| **Bonus peek** | An extra peek when a group's own is used up, paid for by making every peek shorter for a few days. |
| **Lockdown** | A commitment that chosen groups block continuously for a fixed period, whatever their schedules say. |
| **Retreat** | A planned period with its own set of groups, for example a week of deep work. |
| **Bypass history** | The log of every time a way through was used. |
| **Trusted time** | A clock the person cannot move by changing the date in system settings. Waits and expiries are judged against it. |

The code and older documents use other names for the same things. They are listed here so the rest of the repository can be read.

| You may also see | It means |
| --- | --- |
| rule, `Rule` | Blocking Group |
| Fortress, allow-list mode, `allowOnly` | A group set to block "everything except the apps and websites below" |
| allowance, pause, suspension | Temporary access |
| change policy, modification security, "lockdown severity" | Lock |
| settings lockdown, app lock | App-wide change protection (see [below](#app-wide-change-protection)) |
| Baseline | The ordinary groups, as opposed to a Retreat's |
| Activity Group | Retired. Groups now own their targets ([Docs/BlockingGroupOwnership.md](Docs/BlockingGroupOwnership.md)) |
| e-dulgance, conscious intervention | The two reasons offered when asking for temporary access: "I'm giving in" and "I planned this" |

## Is this blocked right now?

For one group on one device, the answer comes from the first question below that applies.

```mermaid
flowchart TD
    A{"Held by a lockdown?"} -->|yes| LOCK["<b>Blocked</b><br/>until the lockdown ends"]
    A -->|no| B{"Group left off<br/>this device?"}
    B -->|yes| NO1["Not enforced here"]
    B -->|no| C{"Group switched on?"}
    C -->|no| NO2["Off"]
    C -->|yes| D{"Hall pass, peek or<br/>temporary access open?"}
    D -->|yes| P["<b>Paused</b><br/>blocks again on its own"]
    D -->|no| E{"Inside a blocked time,<br/>or daily limit used up?"}
    E -->|yes| BL["<b>Blocking</b>"]
    E -->|no| ID["Idle until the next blocked time"]
```

Three things this chart leaves out:

- **Another group may still block the same site.** The dashboard says so ("Paused · still blocked now by …").
- **A running Retreat adds its own groups** on top of the ordinary ones. Each is judged by the same chart.
- **The app only reports "blocking" when the enforcing component confirms it.** A schedule on its own is never shown as proof.

## Ways through a block

There are three ways to pause a group that is blocking, and one emergency exit. They differ in what they cost and how far they reach.

| | Temporary access | Hall pass | Peek |
| --- | --- | --- | --- |
| **Costs** | Typing a passage that gets longer with use | One pass from a weekly allowance, plus a written explanation (20+ characters) | Nothing, but each group gets only one per interval |
| **Lasts** | 1 minute to 8 hours, within the group's session maximum | 30 minutes to 8 hours | 1 to 30 minutes (8 by default) |
| **Pauses** | One group | Any groups you tick | One group that is blocking now. Several groups can be peeked at once, each from its own allowance. |
| **Reaches** | Your other Apple devices too, once they sync | This device only | This device only |
| **Rationed by** | Session maximum, growing passage, optional wait | 0 to 7 per rolling week (2 by default); each returns 7 days after use | One per group every 1 to 24 hours (8 by default). After that, [bonus peeks](#bonus-peeks). |
| **Can end early** | Yes | Yes, but the pass is not refunded | No, and it cannot be extended |
| **How many at once** | One per group | One per device | One per group |
| **Set per group** | On or off, plus all its limits | One shared switch: "Hall passes and peeks can pause this group" | Same switch |
| **Stopped by** | A lockdown | A lockdown or a running Retreat | A lockdown or a running Retreat |
| **Logged** | Yes, with reason and reflection | Yes, with the explanation | Yes |

![Hall pass dialog](Docs/images/hall-pass.png)

### Temporary access, step by step

```mermaid
stateDiagram-v2
    direction LR
    [*] --> Blocking
    Blocking --> Asking: ask for access
    Asking --> Blocking: give up, or passage wrong
    Asking --> Waiting: passage accepted,<br/>group has a wait
    Asking --> Paused: passage accepted,<br/>no wait
    Waiting --> Paused: wait ends
    Waiting --> Blocking: cancel (free)
    Paused --> Blocking: time runs out, or end early
```

Asking means three things: pick a duration, say why ("I planned this" or "I'm giving in") with a short written answer of at least four words, then type the passage.

**How long is the passage?**

```text
words = base × the larger of (session factor, backoff factor) × (2 if longer than an hour)
```

| Part | Value |
| --- | --- |
| base | The group's access passage, 20 to 300 words. Separate from the Lock's passage. |
| session factor | 1, 2, 4, 8 … doubling with each grant in the same session, up to 128. Resets when the access expires. |
| backoff factor (optional) | 1, 2, 3, 4 … one more for each grant since the reset period began (1 to 365 days, 7 by default). Counts grants from your other devices too. |
| ceiling | 38,400 words |

For a group with a 40-word base and backoff on:

| Request | Words to type |
| --- | --: |
| First 10 minutes this week | 40 (1 × 40) |
| 10 more minutes while that access is still open | 80 (session factor 2) |
| 10 more again | 160 (session factor 4) |
| Next day, a new 10 minutes: a fresh session, but the fourth grant this week | 160 (backoff factor 4) |
| Next day, 4 hours instead of 10 minutes | 320 (doubled for being over an hour) |

Grants in one session can never add up to more than the group's session maximum (1 to 480 minutes). Only durations that still fit are offered. Details: [Docs/TemporaryAllowanceBackoff.md](Docs/TemporaryAllowanceBackoff.md).

### Opening several groups: batch access

Temporary access is asked for one group at a time, with two exceptions. Both rest on one ordering of groups:

```text
W is strictly weaker than S  when  W's passage ≤ S's  and  W's wait ≤ S's,
                                   and at least one of the two is smaller
```

The passage is the one each group would need right now for that length of time, so session doubling, backoff and the over-an-hour doubling all count. Equal groups are not weaker, and a group with a shorter passage but a longer wait is not weaker either.

| | Start several at once | Add to access that is already open |
| --- | --- | --- |
| **Where** | "Also open" in the temporary-access dialog | "Add groups" on the open-access banner |
| **Which groups** | Any that could each take that duration on their own | Only groups strictly weaker than the group whose passage you typed on this device (the anchor) |
| **Challenge** | One: the longest passage and the longest wait among them | None |
| **How long** | The duration you chose, for all of them, after the one wait | Until the anchor ends, or the added group's own session maximum if that is sooner. Never longer. |
| **Accounting** | Each group spends its own session, counts its own grant and backoff, and gets its own history entry, exactly as if opened alone | Same |

Added groups are always judged against the anchor's own challenge, never against each other, so adding cannot be chained. A group can join once per passage typed for the anchor. Ending the anchor early ends what was added to it. A group held by a lockdown or a running Retreat, a Retreat's copy, or a group with temporary access off is never part of either. On iPhone each opened group needs a Screen Time monitor; if too few are free the request is refused before anything opens. The block screen and the browser block page keep the one-group flow. Details: [Docs/TemporaryAllowanceBackoff.md](Docs/TemporaryAllowanceBackoff.md#batch-access).

### Bonus peeks

When a group's own peek is used up, the group offers a bonus peek instead. It behaves like a peek, but it is paid for: every peek, regular or bonus, gets shorter for a while.

```text
cost    = peek length now ÷ 5, rounded up     (minutes)
lasts   = 4 days by default (1 to 14)
```

Starting from the default 8-minute peek, taking bonus peeks back to back:

| Bonus peek | It lasts | It costs | Peeks are then |
| :--: | --: | --: | --: |
| 1st | 8 min | 2 min | 6 min |
| 2nd | 6 min | 2 min | 4 min |
| 3rd | 4 min | 1 min | 3 min |
| 4th | 3 min | 1 min | 2 min |
| 5th | 2 min | 1 min | 1 min |
| 6th | refused | | Peeks never go below 1 minute |

Each cost expires on its own, and the screen states the price before you confirm ("Lasts 8 min. Costs 2 min: your peeks become 6 min until Fri 9:40 AM."). Unlike peek *use*, which each device counts for itself, costs are shared between Apple devices through iCloud and are built so that deleting a record on one device cannot erase them. On Windows they stay on that PC. Exact rules: [Docs/HallPassesAndPeeks.md](Docs/HallPassesAndPeeks.md).

### Peek downtime

Settings can hold **peek downtime**: windows of days and hours (they may cross midnight) in which no regular peek can be started on any group. There are none by default.

| During downtime | |
| --- | --- |
| Regular peek | Refused on every group: "Peek downtime until 7:00 AM." One already running runs to its end. |
| Bonus peek | Offered even if the group's regular peek is unused. Same length, same cost, same rules, but you type a 20-word passage first. Nothing opens and nothing is charged until the passage is accepted. |

Downtime is judged by the wall clock and by trusted time, and in every time zone the device has used in the last 4 days. If any of those readings is inside a window, downtime is on. Moving the clock or changing the time zone therefore cannot open regular peeks. After real travel, both the old and the new local time count for 4 days.

### Changing the allowances themselves

Hall-pass and peek settings follow the same asymmetry as everything else.

| Change | Takes effect |
| --- | --- |
| Fewer hall passes | At once |
| More hall passes | 7 days later, and can be cancelled until then |
| Shorter peeks, longer gap between peeks, bonus-peek costs that last longer | At once, after you confirm (undoing it takes 4 days) |
| Longer peeks, shorter gap between peeks, bonus-peek costs that expire sooner | 4 days later, and can be cancelled until then |
| Adding or widening peek downtime | At once, after the same confirmation |
| Removing or shrinking peek downtime | 4 days later, and can be cancelled until then. A change that does both adds its new hours now and drops the old ones 4 days later. |

The settings sync between Apple devices. Each device counts its own use.

<details>
<summary>How each platform enforces a hall pass or peek</summary>

- **iPhone.** A running pass lifts its groups' schedule and usage shields. One Device Activity monitor per running pass or peek restores them at its end, even with the app closed. iOS allows about 20 monitors; if none is free, the pass or peek is refused with a message saying so. A pass ending never re-blocks a group that another running pass still pauses.
- **Mac.** The app publishes the pass in the signed policy the filter reads, as a start and an end per group. The filter honours it only between those two instants, caps a hall pass at 8 hours and a peek at 30 minutes from the start (per group, so peeks on different groups each end on their own), never applies it against a lockdown or a Retreat's group, and judges by both the wall clock and trusted time. An older filter that does not know these fields keeps blocking. The block page does not offer passes.
- **Windows.** The service applies the same rules to application blocking.

Use is counted in protected storage on each device (the data-protection Keychain on Mac, the app group on iPhone, the service's own file on Windows). It never syncs and never touches the temporary-access budget or backoff.

</details>

### The emergency exit

Turning enforcement off entirely is always possible, because a blocker that can strand its owner is worse than one that can be escaped. It is passage-gated and recorded in bypass history.

| Platform | Exit | Gate |
| --- | --- | --- |
| Mac | **Disable Blocking**, under Filter controls | Typed passage |
| Windows | Turn enforcement off | Passage of at least 80 words, longer if a group's own passage is longer |
| iPhone | **Clear all restrictions**, in Settings | Typed passage while any lock, Retreat or lockdown holds; a lock with a wait must be unlocked first |

## Changing a group: the Lock

The Lock decides what it takes to loosen a group. Every group picks one of these.

| Lock | To unlock you must | Shown on the dashboard as |
| --- | --- | --- |
| **Not locked** | Nothing | No lock |
| **Type a passage** | Type a passage of 20 to 300 words | Passage |
| **Type a passage, then wait** | Type the passage, then wait 0 to 365 days | *N*-day lock |
| **Repeated confirmations** | Type a new passage every 24 hours through the wait. Miss one checkpoint window and the request is cancelled. | Daily confirm |

Unlocking one group never unlocks another. An unlock opens an editing window (1 to 72 hours) and then the group locks itself again.

```mermaid
stateDiagram-v2
    direction LR
    [*] --> Locked
    Locked --> Waiting: passage typed
    Locked --> Unlocked: passage typed,<br/>no wait
    Waiting --> ConfirmationDue: daily checkpoint<br/>(repeated confirmations only)
    ConfirmationDue --> Waiting: new passage typed
    ConfirmationDue --> Locked: checkpoint missed
    Waiting --> Unlocked: wait over
    Waiting --> Locked: cancelled
    Unlocked --> Locked: editing window closes
```

### What needs an unlock

You can always open a locked group and edit a draft. The check happens at **Save**, by comparing the draft with what is saved.

| The draft is… | Example | Result |
| --- | --- | --- |
| Stricter in at least one way, looser in none | More sites, longer blocked times, a lower usage limit, a stronger Lock, a longer wait | Saves at once |
| Looser in any way | Fewer sites, shorter blocked times, switching the group off, deleting it, allowing hall passes | Needs the unlock |
| Mixed or not comparable | One site added and another removed | Needs the unlock |

Typing a passage shows a word-by-word check on demand: matching words in green, wrong or extra words in red, missed words struck through.

### App-wide change protection

Separate from each group's Lock, the iPhone has one lock for settings that belong to no group. It works like a group's Lock (passage, wait, repeated confirmations, editing window).

| It guards | Notes |
| --- | --- |
| Turning off "prevent app deletion" | |
| Taking a group off this device | The group's own unlock also works |
| Groups whose Lock is set to follow the app default | An older option; new groups choose their own Lock |

While any lock is on, the iPhone requires automatic date and time, so a wait cannot be skipped by moving the clock.

## Committing ahead: lockdowns and Retreats

Schedules repeat every week. These two are for one-off commitments. Both apply on every Apple device signed in to the same iCloud account, including devices a group was left off.

| | Lockdown | Retreat |
| --- | --- | --- |
| **In one line** | "Keep these groups blocked for the next 24 hours, no matter what." | "From Monday to Friday, run this stricter set-up." |
| **What it holds** | Existing groups you tick. Their targets are captured at the start. | Its own copies of groups, with their own schedules and limits |
| **Schedule** | Ignored. Blocks continuously, even if the group is switched off. | Each copy follows its own schedule, inside the Retreat's dates |
| **Length** | 1 hour to 7 days from iPhone, up to 30 days from Mac | Any planned start and end |
| **Starts** | Now | Now or at a planned time |
| **Ending early** | From iPhone: an 80-word passage. From Mac: an exit lock chosen at the start (passage, passage and wait, or repeated confirmations). | Its own Lock |
| **Temporary access** | Not offered | Offered if the copy allows it |
| **Hall passes and peeks** | Never | Never |
| **Kept afterwards** | No | Yes, as history. A finished Retreat can be recreated. |

```mermaid
stateDiagram-v2
    direction LR
    [*] --> Draft
    Draft --> Scheduled: start is in the future
    Draft --> Active: start now
    Scheduled --> Active: start time arrives
    Active --> Completed: end time arrives
    Active --> EndedEarly: ended through its Lock
    Completed --> Draft: recreate
    EndedEarly --> Draft: recreate
```

Lockdowns add up: several can run at once, and ending one releases nothing another still holds.

Changing a running Retreat follows the stricter-or-looser rule too, and a protected change creates a new version of the Retreat. Details: [Docs/TimedLockdownEnforcement.md](Docs/TimedLockdownEnforcement.md), [Docs/object_model.md](Docs/object_model.md).

## What syncs and what stays on the device

iPhone and Mac share settings through iCloud key-value storage. Windows shares nothing.

```mermaid
flowchart LR
    subgraph iPhone
        IP["Holdfast"]
        IL[("On this iPhone only")]
    end
    subgraph Mac
        MA["Holdfast"]
        ML[("On this Mac only")]
    end
    subgraph Windows
        WI["Holdfast"]
        WL[("Everything, locally")]
    end
    IC(("iCloud<br/>key-value storage"))
    IP <--> IC
    MA <--> IC
    IP --- IL
    MA --- ML
    WI --- WL
```

| Synced through iCloud | Kept on each device |
| --- | --- |
| Groups: names, schedules, websites, website categories, Mac apps, Locks, temporary-access rules | The apps and categories picked on iPhone. Apple hands the app opaque tokens that mean nothing on another device. |
| Retreats | Which groups this device enforces |
| Lockdowns and their early endings | Hall-pass and peek use |
| Temporary access that is open, and how much of a session is spent | Bypass history |
| Hall-pass and peek settings, and bonus-peek costs | Progress of an unlock |
| The Mac's tamper journal (as a copy) | |

Two consequences worth knowing:

- **Sync is not instant and cannot wake a closed app.** After starting or ending a lockdown, open Holdfast on each device.
- **A loosening that arrives from another device is not trusted on sight.** The Mac keeps a locked group in its stricter form for that group's own unlock wait, then applies the looser version. The iPhone holds incoming changes back until the group is unlocked on the iPhone itself, and shows that sync is pending.

A new device asks once which groups belong on it. Adding a group to a device is free; removing one is a loosening.

## How it is built

One interface, three thin hosts, three enforcement engines. The interface never decides anything: it shows what the host reports and sends requests the host may refuse.

```mermaid
flowchart TB
    UI["<b>SharedUI</b><br/>one React + TypeScript bundle<br/>all screens, no authority"]
    UI --- IOS
    UI --- MAC
    UI --- WIN

    subgraph Apple["Apple"]
        IOS["iPhone app<br/>WebKit host"]
        MAC["Mac app<br/>WebKit host"]
        IOS --> ST["Screen Time<br/>shields"]
        IOS --> EXT["3 extensions<br/>monitor, shield look,<br/>shield buttons"]
        MAC -->|signed policy| NE["Web filter<br/>system extension"]
        MAC -.->|optional| BP["Block page helper"]
    end

    subgraph Microsoft["Windows"]
        WIN["HoldfastUI<br/>WebView2 host"]
        WIN -->|named pipe| SVC["SYSTEM service"]
        SVC --> WFP["Windows Filtering<br/>Platform"]
    end
```

| Layer | Where | Owns |
| --- | --- | --- |
| Screens | [`SharedUI/`](SharedUI/README.md) | Layout, labels, forms. The contract with hosts is `SharedUI/src/contract.ts`. |
| Shared Apple logic | `Sources/Shared`, `Sources/CloudShared` | Groups, schedules, locks, passages, sync, hall passes |
| iPhone | `Sources/App` and the three extension folders | Screen Time authorisation, shields, usage monitoring |
| Mac | `Sources/MacApp`, `Sources/MacWebFilterExtension`, `Sources/DesktopShared` | Publishing policy, the network filter, safety and recovery |
| Mac block page | `Sources/BlockPageServer`, `Sources/BlockPageShared` | The optional page a blocked site shows |
| Windows | `Platform/Windows` | Service, WebView2 host, policy core in portable C++ |
| Tests | `Tests`, `SharedUI/tests`, `Platform/Windows/tests` | |

### How the Mac filter decides

The Mac filter judges each network connection by the name it is going to, not by DNS, so changing DNS servers does not get around it.

```mermaid
flowchart TD
    F["New connection"] --> P{"To this Mac, the local network<br/>or a private address?"}
    P -->|yes| OK["Allow"]
    P -->|no| A{"From an app that a<br/>group in force blocks?"}
    A -->|yes| X["Block"]
    A -->|no| N{"Is the hostname known?"}
    N -->|yes| M{"Does a group in force<br/>cover that name?"}
    M -->|yes| X
    M -->|no| OK
    N -->|no| H{"Web traffic hiding its name?<br/>Encrypted Client Hello, TLS without SNI,<br/>unnamed QUIC, encrypted DNS"}
    H -->|yes| X
    H -->|no| Q{"An 'everything except'<br/>group in force?"}
    Q -->|yes| X
    Q -->|no| OK
```

The hostname comes from the socket, the HTTP Host header or the TLS server name (SNI). Blocking encrypted DNS stops a browser quietly looking names up elsewhere. The filter keeps its last accepted policy, refuses older ones, and reports the revision it is really enforcing so the app can warn when that falls behind.

<details>
<summary>Mac tamper resistance</summary>

| Attack | Defence |
| --- | --- |
| Editing a preferences file to extend a pause or fake an unlock | Lock and pause state lives in the data-protection Keychain. Pauses are capped at the group's session maximum by both app and filter. |
| Moving the clock | The filter compares the wall clock with a clock that only runs forward, and enforces the stricter reading when they disagree. |
| Loosening a locked group from another device | Held in its stricter form for the group's unlock wait. |
| Switching the filter off in System Settings | Recorded, shown as a warning, and switched back on after 15 minutes. |
| Quitting the app before a Retreat starts | The filter starts and ends Retreats itself on their planned times. |

Every such event goes into a tamper journal that is copied to iCloud. Details: [Docs/SecurityHardening-2026-09-29.md](Docs/SecurityHardening-2026-09-29.md).

</details>

## What Holdfast cannot do

This is friction enforced in software, not a cryptographic guarantee. The honest boundary on each platform:

**The threat model.** Holdfast resists the ordinary user of the device, including that user in a weak moment. It does not resist the device's owner using administrator or recovery access, and it always keeps a visible, deliberate removal path.

| Platform | Limit | Why |
| --- | --- | --- |
| iPhone | Blocks do not survive deleting the app or revoking Screen Time access | Apple ties restrictions to the app that set them |
| iPhone | "Prevent app deletion" stops *every* app being deleted | Apple offers no narrower switch |
| iPhone | Holdfast cannot see which apps or sites you picked or visited | Apple hands over opaque tokens. Only domains you type in can be classified. |
| iPhone | "Everything except" can exempt apps and websites, not whole categories | Apple's API does not allow a category as an exception |
| iPhone | Usage limits are not exact to the second | iOS calls the app back when a threshold passes; there is no live feed |
| iPhone | About 20 scheduled monitors per app | Holdfast packs every time block into one daily monitor and every usage limit into another. Diagnostics show the budget. |
| iPhone | Real testing needs a physical device | The simulator covers the interface and pure logic only |
| Mac | VPNs and full tunnels, traffic with no readable name, and connections already open pass through | Fixing these needs device management or a forced gateway |
| Mac | Ordinary block-list groups let unidentified non-TLS traffic through | A machine-wide outage is a worse failure than one missed connection. "Everything except" groups block it instead. |
| Mac | No daily usage limit | Screen Time's usage APIs do not exist on macOS |
| Windows | No website blocking, no sync, no production signing, IPv4 only tested in an ARM64 VM | Not built yet |

On-device AI can sort typed-in domains into categories on iOS 26 or later; domain names never leave the device, and a simple heuristic is used where Apple Intelligence is unavailable.

## Build and run

Requirements: Xcode, [XcodeGen](https://github.com/yonaskolb/XcodeGen), Node 22.18 or later, an Apple Developer account. The project targets iOS 17.4 and macOS 14.

### 1. Build the shared interface

Every Apple and Windows build copies this bundle in, so it comes first.

```sh
cd SharedUI
npm ci
npm run build
cd ..        # back to the repository root for the next steps
```

To look at the screens with sample data and no enforcement, run `npm run dev` in `SharedUI` and open `http://127.0.0.1:4173/?preview=1`.

### 2. One-time Apple account set-up

| Step | Where |
| --- | --- |
| Register bundle ID `com.GabrielPrice.ExecutiveDysfunction` and App Group `group.com.GabrielPrice.ExecutiveDysfunction` | Certificates, Identifiers & Profiles |
| Enable the App Group on the app and every extension | Same |
| Add **Family Controls** to the iPhone app and its three extensions. App Store distribution needs Apple's approval of *Family Controls (Distribution)* for each. | Same |
| Enable iCloud **Key-value storage** on the shared app identifier | Same |
| Enable **Network Extensions** on the Mac app ID and on `com.GabrielPrice.ExecutiveDysfunction.WebFilter`, then regenerate their profiles | Same |

The iPhone and Mac apps deliberately share one bundle identifier.

### 3. Generate the project and run

```sh
# from the repository root
xcodegen generate
open Holdfast.xcodeproj
```

| Scheme | Runs on | Then |
| --- | --- | --- |
| `Holdfast` | A physical iPhone only | Grant Screen Time access before creating groups |
| `HoldfastMac` | A Mac on the same iCloud account | Choose **Install / turn on web filter**, approve the extension in System Settings, restart if asked |

To build, sign and install a Debug Mac build in one step, double-click [Deploy Holdfast.command](<Deploy Holdfast.command>). It installs to `/Applications/Holdfast.app` and neither launches the app nor touches the filter.

### 4. Tests

| Suite | Command |
| --- | --- |
| Interface unit tests | `cd SharedUI && npm test` |
| Interface browser tests | `cd SharedUI && npx playwright install chromium webkit && npm run test:browser` |
| Mac enforcement logic (no host app needed) | `xcodebuild test -project Holdfast.xcodeproj -scheme DesktopEnforcementTests -destination 'platform=macOS'` |
| Windows host | `./Platform/Windows/scripts/Build.ps1 -Architecture x64 -SharedUI` |

CI runs all four on every pull request ([.github/workflows/ci.yml](.github/workflows/ci.yml)). Signed extensions and real Screen Time enforcement can only be checked on real devices.

<details>
<summary>Signing notes, the Windows build, and identifiers kept from before the rename</summary>

**Mac signing.** Debug uses the development-profile value `content-filter-provider`; Release keeps `content-filter-provider-systemextension` for Developer ID distribution. Sign both targets with the same team and notarize Developer ID releases. No Endpoint Security entitlement is used. An unsigned build compiles but cannot activate the filter. **Remove Network Extension…** under **Filter controls** is the deliberate, passage-protected removal path.

**Windows.** The development package holds a portable policy core, the application-network service, an administrator tool, the optional WebView2 host and UTM test scripts. ARM64 and x64 compile separately. ARM64 VM tests cover policy validation, atomic updates, selected-process IPv4 blocking, timed expiry, crash recovery, malformed updates and reinstall. Native x64 runtime and IPv6 are unverified, and the kernel driver is an unbuilt prototype. See [Platform/Windows/README.md](Platform/Windows/README.md).

**Identifiers kept after the rename to Holdfast.** The original Apple bundle IDs, App Group, Keychain access groups, Network Extension identifier, launch-daemon label and `/Library/Application Support/ExecutiveDysfunction` directory are unchanged. They are installation and security boundaries, not branding; changing them would orphan existing settings, credentials, the installed extension and recovery state.

**If identifiers change.** For bundle IDs, update `project.yml`, the `Config/*.entitlements` files and the constants in `Sources/DesktopShared/DesktopEnforcementPolicy.swift`. For the Apple team, update `project.yml` (`DEVELOPMENT_TEAM`), `Sources/DesktopShared/DesktopEnforcementPolicy.swift` (the Keychain access-group prefix), `Config/ExportOptions-TestFlight.plist` (`teamID`) and `Scripts/release-mac-developer-id.zsh` (`HOLDFAST_TEAM_ID`), then regenerate the project. The entitlement files use `$(TeamIdentifierPrefix)` and need no change.

**Older native screens.** The SwiftUI views remain only behind the Mac `--native-ui` launch flag and as the fallback when the bundle is missing from the app.

</details>

## Releases and updates

| Platform | Channel | How |
| --- | --- | --- |
| Mac | Developer ID, notarized, auto-updating through Sparkle | `Scripts/release-mac-developer-id.zsh`, then `Scripts/publish-mac-update.zsh` |
| iPhone | TestFlight | Archive the `Holdfast` scheme, then `xcodebuild -exportArchive` with `Config/ExportOptions-TestFlight.plist` |
| Windows | Developer package, auto-updating through WinSparkle | `Platform/Windows/scripts/New-UpdatePackage.ps1`, then `Scripts/publish-windows-update.zsh` |

Updates are signed and published as GitHub Releases on this repository. Because an updater is a way around a lock, its design and remaining risks are written up in [Docs/AutoUpdates.md](Docs/AutoUpdates.md).

<details>
<summary>Release details</summary>

- **Mac.** The script builds the shared bundle and an unsigned Release app, signs the app and web filter inside out with a Developer ID Application identity, notarizes and staples. It needs that identity in the keychain (`HOLDFAST_SIGN_IDENTITY`, `HOLDFAST_TEAM_ID`), Developer ID provisioning profiles in `HOLDFAST_PROFILE_DIR`, and an App Store Connect API key as `ASC_KEY_PATH`, `ASC_KEY_ID` and `ASC_ISSUER_ID`. `HOLDFAST_DERIVED_DATA` overrides the build directory. Output: `build/mac-release/Holdfast-<version>-<build>.zip`. `--skip-notarize` stops after signing. The Mac app cannot go through TestFlight, because only Developer ID profiles carry the Release filter entitlement.
- **iPhone.** There is no script. Archive in Release for `generic/platform=iOS` with `-allowProvisioningUpdates`, then export with destination `upload` and the API key flags `-authenticationKeyPath`, `-authenticationKeyID` and `-authenticationKeyIssuerID`. Raise `CURRENT_PROJECT_VERSION` in `project.yml` above the last uploaded build first.

Both paths take the App Store Connect API key by file path at run time. Never commit the key or its identifiers.

</details>

## Further reading

| Topic | Document |
| --- | --- |
| Shared interface and its contract with hosts | [SharedUI/README.md](SharedUI/README.md) |
| Objects and how their Locks combine | [Docs/object_model.md](Docs/object_model.md), [Docs/BlockingGroupOwnership.md](Docs/BlockingGroupOwnership.md) |
| Temporary access: passage growth, waits, session rules | [Docs/TemporaryAllowanceBackoff.md](Docs/TemporaryAllowanceBackoff.md), [Docs/SeparateAccessAndChangePolicies.md](Docs/SeparateAccessAndChangePolicies.md), [Docs/SharedPauses-2026-11-03.md](Docs/SharedPauses-2026-11-03.md) |
| Hall passes, peeks and bonus peeks: exact rules | [Docs/HallPassesAndPeeks.md](Docs/HallPassesAndPeeks.md) |
| Bypass history | [Docs/BypassHistory.md](Docs/BypassHistory.md) |
| Lockdowns | [Docs/TimedLockdownEnforcement.md](Docs/TimedLockdownEnforcement.md) |
| Mac web filter design | [Docs/MacApprovalFreeWebEnforcement.md](Docs/MacApprovalFreeWebEnforcement.md), [Docs/MacBlockPage.md](Docs/MacBlockPage.md), [Docs/MacCaptivePortalCompatibility.md](Docs/MacCaptivePortalCompatibility.md) |
| Mac hardening and recovery | [Docs/SecurityHardening-2026-09-29.md](Docs/SecurityHardening-2026-09-29.md), [Docs/MacAdministratorHardening.md](Docs/MacAdministratorHardening.md), [Docs/MacEnforcementRecovery.md](Docs/MacEnforcementRecovery.md), [Docs/MacFilterSmokeTest.md](Docs/MacFilterSmokeTest.md) |
| Incident write-ups | [Docs/SafetyLock-2026-09-20.md](Docs/SafetyLock-2026-09-20.md), [Docs/DNSRecovery-2026-09-28.md](Docs/DNSRecovery-2026-09-28.md) |
| Auto-updates | [Docs/AutoUpdates.md](Docs/AutoUpdates.md) |
| Windows | [Platform/Windows/README.md](Platform/Windows/README.md), [Platform/Windows/SPEC.md](Platform/Windows/SPEC.md) |
