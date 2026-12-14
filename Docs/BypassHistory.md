# Bypass history and intention

The dashboard's **Bypasses** panel counts successful temporary-access grants per Blocking Group over the last 7, 30, or 90 days. Extending an existing pause counts as another grant. It does not count blocked visits, edit unlocks, failed requests, or measured browsing time.

## Reasons and reflections

In the app's temporary-access dialog, **Why now?** offers **I planned this** (stored as `consciousIntervention`) and **I'm giving in** (`eDulgance`). Neither is preselected. The dialog also asks what the time is for and when the person will stop. The answer must be at least four words and is stored up to 280 characters. The host enforces this again on submission (`ReflectionPrompt.swift`). The Mac block page asks for the same two reasons under their original labels, **Conscious intervention** and **e-dulgance**, but does not ask for a reflection.

Reasons and reflections are for reflection only. They never change passage requirements, backoff, duration limits, or lockdown precedence. Records without a reason, including those from before reasons existed, appear as **Reason not recorded**.

## Viewing history

Click a group in the Bypasses panel, or **Bypass history** under it, to open the history dialog for that group (or all groups), starting at the panel's period. On a host without Retreats, the **History** page shows the same list inline. Filter by Blocking Group and by the last 7, 30, 90, or 365 days. Entries appear newest first, with their time span, reason, and reflection. Filters reset each time the dialog opens. Authorized minutes are not usage measurements and may overlap.

## Recording and coverage

- History is device-local, not iCloud-synced. Recording starts with this version; resettable backoff counters are not converted into invented historical events.
- The app keeps the newest 10,000 records. Deleted groups retain their historical names; current groups use their current names.
- Stable request IDs prevent repeated imports from inflating counts. Expiration and pause cleanup do not remove history. Corrupt app history is preserved and reported instead of silently overwritten.
- Browser grants require the updated macOS block-page helper and filter provider. The root-owned helper journal retains its latest 1,000 grants for import, including grants while the app is closed. An older helper can only supply active pauses observed by the updated provider, with unspecified intention.
- As with existing rule/status metadata, the provider's bounded browser-event mirror is readable by other local users via the filter status file. It includes group names, intention, and grant timestamps, but no passages, challenge tokens, browsing URLs, or visit history. The root request journal remains private (0600).
- Recording is observational: report filters never alter enforcement. No extra network requests are needed. Unchanged imports and unrelated defaults notifications do not re-decode or rewrite the app ledger.

## Deployment

Build the app and provider with the existing macOS scheme. The app bundles the matching BlockPageServer. Installing the app alone does not replace an already-running privileged helper. Once the updated app is in Applications, the existing administrator command updates that helper without recreating certificates:

```sh
sudo /bin/bash Scripts/update-block-page-helper.sh
```

Reload an old block page before submitting a request: the new helper requires the intention field. Updating or restarting live enforcement is separate from the unit/simulator test workflow.

## Verification — build 92

This records the build 92 checks of the native SwiftUI history views, which the shared interface has since replaced. The recording, retention, and import behavior above is unchanged.

- macOS: 475 hostless tests passed, including history retention/deduplication, malformed optional metadata, browser-journal persistence, and light/dark layout captures. Full app, helper, and provider built.
- iOS: 182 unit tests passed. The simulator UI test opens history, selects both intentions, verifies the selected value, and verifies persistence after closing/reopening the view.
- Browser typing-guard script passed explicit-choice, typing, deletion, paste/drop, synthetic input, and altered-submission checks.
- Screenshots reviewed for the dashboard, report, and intention controls. iOS uses inline expandable choices to avoid the observed modal-menu selection failure.
- No live enforcement was enabled, disabled, or restarted. Applications still contained build 91 at handoff. Physical-device grants and a live browser grant/import remain to be checked after installing build 92 and updating the privileged helper/provider.
