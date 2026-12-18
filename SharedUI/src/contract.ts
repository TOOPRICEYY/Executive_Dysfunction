/** Presentation contract, NOT a policy store or enforcement authority.
 * Dates are ISO-8601 UTC; windows use local civil time, Sunday=1 (Apple convention).
 * Hosts translate their existing models at this boundary, not in view components.
 */
export const protocolVersion = 1;
export type Capability =
  | "editGroups"
  | "temporaryAccess"
  | "retreats"
  | "lockdown"
  | "pickApplications"
  | "diagnostics"
  | "appearance"
  | "enforcementControl"
  | "presets"
  /** The host starts a lockdown from `startLockdown` with groups and hours. */
  | "lockdownForm"
  /** The host answers `diagnostics` with the report instead of opening its own window. */
  | "diagnosticsReport"
  /** The host saves a whole retreat from `saveRetreat` instead of opening its own editor. */
  | "retreatForm"
  /** Groups carry `mode`, `categories`, `budget` and the lock window hours, and `saveGroup` applies them. */
  | "groupDetails"
  /** The host closes an unlock in progress, or an open edit window, from `cancelGroupUnlock` / `cancelRetreatUnlock`. */
  | "cancelUnlock"
  /** A running retreat can be edited; weakening edits need `requestRetreatUnlock` first. */
  | "retreatChanges"
  /** The host copies a finished retreat into a new draft from `recreateRetreat`. */
  | "recreateRetreat"
  /** `startLockdown` accepts `lock` and the durations in `lockdownOptions`. */
  | "lockdownPolicy"
  /** The host writes the diagnostic report to files from `exportDiagnostics`, using its own save surface. */
  | "diagnosticsExport"
  /** A diagnostic trace that can be recorded, exported and cleared (`debugTrace`). */
  | "debugTrace"
  /** `protection` describes app-wide protection the host can change from its commands. */
  | "protection"
  /** The host pulls and pushes synced settings from `syncNow`. */
  | "syncNow"
  /** `accessRequest` carries a request made from a block screen; answered with `answerAccessRequest`. */
  | "accessRequests"
  /** The host classifies websites on the device from `classifyWebsites`. */
  | "classifyWebsites"
  /** Groups carry `otherTargets` (Windows paths and publisher rules) and `saveGroup` applies them. */
  | "otherTargets"
  /**
   * `deviceRules` says which synced groups this device enforces; the host
   * answers `setGroupOnDevice`, `setAddsNewGroups` and `completeDeviceSetup`.
   */
  | "deviceRules"
  /** The host enforces `budget.dailyMinutes` (a daily usage limit). */
  | "dailyLimit"
  /**
   * `hallPass` describes this device's hall passes; groups carry
   * `hallPassAllowed` and `hallPassEligible`; the host answers `useHallPass`,
   * `endHallPass`, `setHallPassesPerWeek` and `cancelHallPassChange`.
   */
  | "hallPass"
  /**
   * `peek` describes this device's peeks (one per Blocking Group per
   * interval); groups carry `peekEligible`, `peekAvailableAt` and
   * `peekUntil` (and share `hallPassAllowed`); the host answers `usePeek`,
   * `setPeekSettings` and `cancelPeekChange`.
   */
  | "peek"
  /**
   * With `peek`: bonus peeks. `peek` carries `effectiveMinutes`,
   * `penalties`, `bonusPenaltyDays` and `pendingBonusPenaltyDays`; groups
   * carry `bonusPeek`; running ones are marked `bonus`; history may say
   * "bonusPeek" with `bonusCostMinutes`. The host answers `useBonusPeek` and
   * `setPeekSettings.bonusPenaltyDays`. A bonus peek is offered only while a
   * group's regular peek is used; it costs ceil(length / 5) minutes off every
   * peek for `bonusPenaltyDays` days.
   */
  | "bonusPeek"
  /**
   * With `peek` and `bonusPeek`: peek downtime. `peek` carries `downtime`
   * (always sent then, possibly empty), `pendingDowntime` and
   * `inDowntimeUntil`; a group's `bonusPeek` carries `passageWords` while
   * downtime is in force; `setPeekSettings` accepts `downtime`. During
   * downtime no regular peek can start on any group (one already running
   * runs to its end); a bonus peek can, even where the regular peek is
   * unused, at its usual cost, after a typed passage: `useBonusPeek` then
   * answers with a `challenge` instead of opening at once.
   */
  | "peekDowntime"
  /**
   * Batch temporary access (the passage/wait kind; never peeks or hall
   * passes). `requestTemporaryAccess` accepts `groupIDs` to open several
   * groups with one challenge equal to the strongest requirement among them
   * (the reply's `challenge.batch` says what that is and which group sets
   * it). While a group whose challenge was performed on this device (an
   * "anchor") is open, groups strictly weaker than it carry `batchAddable`
   * and can be added with `addToTemporaryAccess`, with no new challenge, never
   * past the anchor's end. `accessBatches` lists the running anchors. The
   * host decides all of it.
   */
  | "batchAccess";
/** Fewest characters (after trimming, counted as characters, not words) a hall-pass explanation needs. */
export const hallPassMinimumReason = 20;
/** The durations a hall pass may last, in minutes. Never longer than 8 hours. */
export const hallPassDurations = [30, 60, 120, 240, 480];
/** How many characters `text` counts as for the hall-pass rule: trimmed, one per user-perceived character. */
export function hallPassReasonLength(text: string): number {
  const trimmed = text.trim();
  if (!trimmed) return 0;
  const Segmenter = (
    Intl as unknown as {
      Segmenter?: new (
        locale?: string,
        options?: { granularity: "grapheme" },
      ) => { segment(input: string): Iterable<unknown> };
    }
  ).Segmenter;
  if (Segmenter) {
    let count = 0;
    for (const _ of new Segmenter(undefined, {
      granularity: "grapheme",
    }).segment(trimmed))
      count++;
    return count;
  }
  return Array.from(trimmed).length;
}
/**
 * A hall pass: a set number per rolling week on each device that pauses
 * chosen Blocking Groups on this device only, with no passage and no wait,
 * for up to 8 hours. Host-evaluated; the UI never decides eligibility.
 */
export interface HallPass {
  /** Passes per rolling week in force now, 0–7. The setting syncs; each device counts its own use. */
  perWeek: number;
  /** Passes this device can still use now, 0…perWeek. A used pass comes back 7 days after it was used. */
  left: number;
  /** While fewer than `perWeek` are left: when the next one comes back. */
  nextBackAt?: string;
  /** A raise waiting out its 7 days (lowering applies at once). Cancelled by `cancelHallPassChange`. */
  pendingPerWeek?: { value: number; effectiveAt: string };
  /** The minutes the host accepts, each one of `hallPassDurations`. */
  durations: number[];
  /** Fewest characters the explanation needs (20). */
  minimumReason: number;
  /** Why no pass can be used now (none left, one already running, none allowed), in the host's words. */
  unavailableReason?: string;
  /** This device's running hall pass. One at a time; it can be ended early (not refunded). */
  active?: {
    groupIDs: string[];
    startedAt: string;
    endsAt: string;
    reason: string;
    /** Used, but not known to be open yet: show no end time. */
    opening?: boolean;
  };
}
/** Allowed peek lengths, in minutes: [fewest, most]. */
export const peekMinutesRange = [1, 30];
/** Allowed time between peeks, in hours: [fewest, most]. */
export const peekIntervalHoursRange = [1, 24];
/** How long a bonus peek's cost lasts, in days: [fewest, most]. */
export const bonusPenaltyDaysRange = [1, 14];
/**
 * One peek-downtime window, in the device's local civil time. `days` are the
 * days it starts on (1–7, Sunday = 1, distinct, at least one); `start` and
 * `end` are minutes after local midnight, 0–1439. An `end` at or before
 * `start` crosses midnight into the next day; equal means 24 hours.
 */
export interface PeekDowntimeWindow {
  days: number[];
  start: number;
  end: number;
}
/** Most downtime windows the setting holds. */
export const peekDowntimeMaximumWindows = 16;
/** Words in the passage a bonus peek needs during downtime. */
export const peekDowntimePassageWords = 20;
/** A peek running on this device: exactly one group. */
export interface ActivePeek {
  groupID: string;
  startedAt: string;
  /** Never more than 30 minutes after `startedAt`. */
  endsAt: string;
  /** With `bonusPeek`: a bonus peek (it did not use the group's regular peek). */
  bonus?: boolean;
  /** Used, but not known to be open yet: show no countdown. */
  opening?: boolean;
}
/** With `bonusPeek`: minutes a bonus peek took off every peek, back at `expiresAt`. */
export interface BonusPeekPenalty {
  /** 1–30. */
  minutes: number;
  expiresAt: string;
}
/**
 * Peeks: each Blocking Group has its own, one short look per rolling interval
 * on each device (default one every 8 hours, for 8 minutes). Peeking one
 * group never uses another group's peek, and several groups can be peeked at
 * once. No passage, no reason, no wait; a peek pauses one group that is
 * blocking now, on this device only, and ends on its own. Host-evaluated:
 * each group's `peekEligible` says whether it can be peeked now.
 */
export interface Peek {
  /** Peek length in force now, 1–30 minutes. */
  minutes: number;
  /** Time between a group's peeks in force now, 1–24 hours (from when that group's last one started). */
  intervalHours: number;
  /** How many groups can be peeked at now (their `peekEligible.ok`). */
  availableCount: number;
  /** While some group's peek is used: the earliest instant one comes back. */
  nextAvailableAt?: string;
  /** Why no peek can be used on this device at all (e.g. storage it needs), in the host's words. */
  unavailableReason?: string;
  /** A loosening (longer length or shorter interval) waiting 4 days; tightening applies at once. Cancelled by `cancelPeekChange`. */
  pending?: { minutes: number; intervalHours: number; effectiveAt: string };
  /** This device's running peeks, one per group. They cannot be extended or ended early. */
  activePeeks?: ActivePeek[];
  /**
   * With `bonusPeek` (always sent then; older hosts omit it): the length a
   * regular or bonus peek has now, 1–30: `minutes` less the unexpired
   * penalties, never below 1.
   */
  effectiveMinutes?: number;
  /** With `bonusPeek`: unexpired bonus-peek costs, soonest expiry first. Omitted when empty. */
  penalties?: BonusPeekPenalty[];
  /** With `bonusPeek` (always sent then): how long a bonus peek's cost lasts now, 1–14 days. */
  bonusPenaltyDays?: number;
  /** With `bonusPeek`: a shorter cost duration waiting 4 days. Cancelled by `cancelPeekChange`. */
  pendingBonusPenaltyDays?: { value: number; effectiveAt: string };
  /**
   * With `peekDowntime` (always sent then, empty when none): the downtime
   * windows in force now. Synced with the other peek settings (Windows keeps
   * its own). Adding or widening applies at once; removing or shrinking
   * waits 4 days.
   */
  downtime?: PeekDowntimeWindow[];
  /**
   * With `peekDowntime`: the windows asked for that cover less than
   * `downtime` somewhere, waiting 4 days. Cancelled by `cancelPeekChange`.
   */
  pendingDowntime?: { windows: PeekDowntimeWindow[]; effectiveAt: string };
  /**
   * With `peekDowntime`: downtime is in force now, until about this instant
   * (the host's stricter reading of its clocks and recent time zones). No
   * regular peek can start meanwhile; every group's `peekEligible` says so.
   */
  inDowntimeUntil?: string;
}
/** A recovery step only the host can decide to offer, e.g. clearing a safety lock. */
export interface EnforcementAction {
  id: string;
  label: string;
  detail?: string;
  /** In progress on the host; shown disabled. */
  running?: boolean;
  /**
   * "problem" (default): shown with the problem, never hidden. "controls":
   * an ordinary step, shown with the other device controls.
   */
  placement?: "problem" | "controls";
  /** Destructive: drawn as such. The host still decides what it requires. */
  danger?: boolean;
}
export interface JournalEntry {
  at: string;
  title: string;
  detail: string;
}
export interface DiagnosticsReport {
  text: string;
  findings: {
    severity: "critical" | "warning" | "note";
    message: string;
    hint?: string;
  }[];
  /** Tamper journal, newest first: clock changes, emergency disables, removals. */
  journal?: JournalEntry[];
}
export interface Slot {
  id: string;
  weekdays: number[];
  startMinutes: number;
  endMinutes: number;
}
export interface ChangePolicy {
  kind: "none" | "passage" | "delay" | "checkpoints" | "inherited";
  words: number;
  delayDays: number;
  /** With `groupDetails`: how long an unlock stays open, 1–72. */
  editWindowHours?: number;
  /** With `groupDetails`: how long each checkpoint may wait, 1–48. */
  confirmationWindowHours?: number;
}
export interface TemporaryPolicy {
  allowed: boolean;
  words: number;
  maximumMinutes: number;
  resetDays: number | null;
  /**
   * Minutes access stays closed after the passage is accepted, 0–1440.
   * Absent (an older host): 0, no wait. Part of the lock: lowering it is a
   * weakening the host refuses on a locked group.
   */
  waitMinutes?: number;
  /**
   * The minutes the host accepts for this group right now (its own list, the
   * session maximum and what is already used or scheduled), 1–1440 each. The
   * access dialog offers exactly these. Present but empty: nothing can be
   * requested now. Absent (an older host): the UI falls back to its own list
   * filtered by `maximumMinutes`; the host re-checks either way.
   */
  durations?: number[];
  /** With an empty `durations`: why nothing can be requested now, in the host's words. */
  unavailableReason?: string;
}
/** Host-evaluated "what is this group doing now" (GroupNowStatus on Apple). */
export type NowState =
  | "lockdown"
  | "paused"
  | "blocking"
  /** Blocking now; granted temporary access opens at `changesAt` after its wait. */
  | "waiting"
  | "upcoming"
  | "idle"
  | "off";
export interface GroupNow {
  state: NowState;
  /** When the state next changes, if known. */
  changesAt?: string;
  /** Ready-to-show sentence, e.g. "Next block · tomorrow 09:00". */
  headline: string;
  /**
   * Another group that is blocking this group's targets right now, so an idle
   * schedule does not read as an open door. Already folded into `headline`.
   * Portable targets only: Screen Time selections are opaque and cannot be
   * compared between groups.
   */
  coveredBy?: { name: string; isComplete: boolean };
}
/** Host-evaluated progress of an edit unlock. */
export interface UnlockState {
  phase: "idle" | "waiting" | "confirmationDue" | "unlocked" | "cancelled";
  /** waiting: opens at; confirmationDue: deadline; unlocked: window closes at. */
  at?: string;
}
/**
 * Another group, blocking on this device right now, that names some of this
 * group's targets. Screen Time and the Mac filter block an item if any active
 * group names it, so temporary access on this group leaves these blocked.
 * Host-evaluated; shown only, never used to decide or change a grant.
 */
export interface AlsoBlockedBy {
  groupID: string;
  /** Ready to show; a Retreat copy reads "Name (Retreat)". */
  groupName: string;
  /** Shared targets in all, ≥ 1: `websites + apps + categories`. */
  items: number;
  /** Shared websites (domains, plus Screen Time website selections). */
  websites: number;
  /** Shared Screen Time app selections, or Mac apps (no names: tokens are opaque). */
  apps: number;
  /** Shared Screen Time categories. */
  categories: number;
  /** Up to three of the shared websites' domains, for naming. */
  examples: string[];
}
/** A group in force only because a running Retreat (or lockdown) holds it. Read-only here. */
export interface RetreatGroup {
  id: string;
  name: string;
  now: GroupNow;
  /** False when the host cannot confirm this group is enforced on this device. */
  enforced?: boolean;
  lock: ChangePolicy["kind"];
  delayDays: number;
  targets: string;
  /**
   * With `accessRequests`: the copy's effective temporary-access policy, so a
   * block-screen request that names it can be answered. Absent: not offered.
   */
  temporaryPolicy?: TemporaryPolicy;
  /** As `Group.temporaryPassageWords`, for this copy. */
  temporaryPassageWords?: number;
  /** As `Group.suspendedUntil`, for this copy. */
  suspendedUntil?: string;
  /** As `Group.accessOpensAt`, for this copy. */
  accessOpensAt?: string;
  /** As `Group.alsoBlockedBy`, for this copy. */
  alsoBlockedBy?: AlsoBlockedBy[];
}
/** Concrete blocked intervals for one local day, evaluated by the host (DST, retreats, lockdowns). */
export interface ScheduleDay {
  start: string;
  end: string;
  lanes: { id: string; intervals: { start: string; end: string }[] }[];
}
export interface Preset {
  id: string;
  name: string;
  summary: string;
  lock: ChangePolicy["kind"];
}
export interface Group {
  id: string;
  name: string;
  enabled: boolean;
  domains: string[];
  applications: string[];
  applicationSummary?: string;
  selectionToken?: string;
  schedule: { mode: "block" | "allow"; slots: Slot[] };
  changePolicy: ChangePolicy;
  temporaryPolicy: TemporaryPolicy;
  temporaryPassageWords?: number;
  // Authoritative host-derived state. The UI must not infer enforcement from a schedule.
  status:
    | "blocking"
    | "allowed"
    | "suspended"
    | "disabled"
    | "unsupported"
    | "lockdown";
  detail: string;
  suspendedUntil?: string;
  /**
   * Granted temporary access that is still inside its wait opens at this
   * instant. Until then the group is blocked exactly as `status` says; this is
   * shown, never used to decide enforcement. Cancelled by `cancelTemporaryAccess`.
   */
  accessOpensAt?: string;
  canEdit: boolean;
  now?: GroupNow;
  unlock?: UnlockState;
  lockdownUntil?: string;
  /** With `groupDetails`. "allowOnly" blocks everything except the targets. */
  mode?: "block" | "allowOnly";
  /** With `groupDetails`: website categories, ids from `websiteCategories`. */
  categories?: string[];
  /** With `groupDetails`. Absent or null member: no limit. */
  budget?: { dailyMinutes?: number | null; weeklyMinutes?: number | null };
  /** Sent only after classification; the host applies it to matching websites. */
  domainCategories?: DomainCategory[];
  /** Targets for another platform's enforcement, on hosts that edit them. */
  otherTargets?: { windowsPaths: string[]; windowsPublishers: string[] };
  /**
   * With `deviceRules`: false when this group is left off this device, so it
   * is not enforced here. Absent: enforced (older hosts).
   */
  onDevice?: boolean;
  /**
   * Other groups blocking now that would keep part of this group blocked
   * through its temporary access, widest first. Absent: no overlap, or the
   * host cannot tell (an older host, or targets it cannot compare).
   */
  alsoBlockedBy?: AlsoBlockedBy[];
  /**
   * With `hallPass`: the group's "Hall passes can pause this group" setting
   * (part of the lock: turning it on for a locked group needs the group's
   * unlock; turning it off is always allowed). Absent: on.
   */
  hallPassAllowed?: boolean;
  /** With `hallPass`: whether a hall pass can pause this group now, and if not why (lockdown, Retreat, setting off…). */
  hallPassEligible?: { ok: boolean; reason?: string };
  /** A hall pass on this device stops this group blocking until this instant. `status` is not "blocking" meanwhile. */
  hallPassUntil?: string;
  /** With `peek`: whether this group can be peeked at now (blocking now, hall passes allowed, not held, and its own peek available), and if not why. */
  peekEligible?: { ok: boolean; reason?: string };
  /** With `peek`: while this group's own peek is used, when it comes back. */
  peekAvailableAt?: string;
  /** A peek on this device stops this group blocking until this instant. `status` is "suspended" and `now.state` "paused" meanwhile. */
  peekUntil?: string;
  /**
   * With `bonusPeek`, beside `peekEligible`: whether a bonus peek can be
   * taken now (only while this group's regular peek is used), how long it
   * lasts (`minutes`, the effective length) and what it costs (`cost`,
   * ceil(minutes / 5), taken off every peek for the cost duration).
   */
  bonusPeek?: {
    ok: boolean;
    reason?: string;
    minutes: number;
    cost: number;
    /**
     * With `peekDowntime`, during downtime only: `useBonusPeek` first answers
     * with a passage of this many words (20). Absent: it opens at once.
     */
    passageWords?: number;
  };
  /**
   * With `batchAccess`, while an anchor is open on this device and this group
   * is not itself open or scheduled: whether it can be added to that anchor's
   * access with `addToTemporaryAccess` (it is strictly weaker than the anchor
   * and nothing else forbids it), and if not why. `untilAt` is when its
   * access would end: the anchor's end, or earlier where this group's own
   * maximum leaves less.
   */
  batchAddable?: {
    ok: boolean;
    reason?: string;
    anchorGroupID: string;
    untilAt: string;
  };
}
/**
 * With `batchAccess`: an anchor open on this device (a group whose temporary
 * access challenge was performed here) and the groups added to it since.
 */
export interface AccessBatch {
  anchorGroupID: string;
  /** When the anchor's access ends. Added groups never outlast it. */
  untilAt: string;
  /** Groups added with `addToTemporaryAccess`, still open. */
  groupIDs: string[];
}
/** Most groups one batch request or one add may name. */
export const batchAccessMaximumGroups = 16;
/**
 * Which synced groups this device enforces. Device-local: it never changes
 * another device. Adding is always allowed. Removing weakens protection, so
 * the host only allows it with the app-wide settings unlock or the group's own
 * change unlock, and says so in `canRemove`.
 */
export interface DeviceRules {
  /** "Mac", "iPhone", … for labels. */
  deviceName: string;
  /** Groups this device has not seen yet are enforced here when they arrive. */
  addsNewGroups: boolean;
  /** The one-time "which groups belong here" question is still unanswered. */
  setupPending: boolean;
  groups: { id: string; name: string; onDevice: boolean; canRemove: boolean }[];
}
export interface DomainCategory {
  domain: string;
  category: string;
  source: "appleIntelligence" | "heuristic" | "user";
}
/** App-wide change protection (the iPhone's settings lockdown). */
export interface AppLockSettings {
  enabled: boolean;
  unlockDelayDays: number;
  repeatConfirmations: boolean;
  passageWordCount: number;
  confirmationWindowHours: number;
  editWindowHours: number;
}
export interface Protection {
  /** Screen Time's deny-app-removal setting. */
  antiUninstall?: { on: boolean };
  appLock?: AppLockSettings & { unlock: UnlockState };
  /** Synced changes are waiting for a lock's unlock before they apply here. */
  pendingSync?: boolean;
}
export interface Retreat {
  id: string;
  name: string;
  startsAt: string;
  endsAt: string;
  state: "draft" | "scheduled" | "active" | "completed" | "cancelled";
  version: number;
  groupNames: string[];
  changePolicyLabel: string;
  canRequestEnd: boolean;
  /** The host lets this retreat be changed from `saveRetreat` now (a draft or not yet started). */
  canEdit?: boolean;
  /** Present when `canEdit`, so the editor can open on what is saved. */
  goal?: string;
  changePolicy?: ChangePolicy;
  /** Selected ids, all of them from `groupChoices`. */
  groupIDs?: string[];
  /**
   * The groups an edit may choose from: this retreat's own copies, then
   * Blocking Groups it does not hold yet. A new retreat chooses from `groups`.
   */
  groupChoices?: { id: string; name: string }[];
  /** Progress of this running retreat's change policy (with `retreatChanges`). */
  unlock?: UnlockState;
  /**
   * Host-written note about this retreat right now, e.g. that it is still
   * held past its shown end because the device clock is not yet confirmed.
   */
  detail?: string;
}
/** A whole retreat to save. Without `id` it is new. The host re-validates all of it. */
export interface RetreatDraft {
  id?: string;
  name: string;
  goal: string;
  startsAt: string;
  endsAt: string;
  groupIDs: string[];
  changePolicy: ChangePolicy;
  /** Start (or schedule, when `startsAt` is later) instead of keeping a draft. */
  startNow: boolean;
}
export interface Bypass {
  id: string;
  groupID: string;
  groupName: string;
  startedAt: string;
  endsAt: string;
  /** "hallPass": a hall pass on this device (see `explanation`). "peek": a peek (no explanation). "bonusPeek": a bonus peek (see `bonusCostMinutes`). */
  reason:
    | "conscious"
    | "edulgence"
    | "unspecified"
    | "hallPass"
    | "peek"
    | "bonusPeek";
  /** What the person wrote when asking for temporary access, if anything. */
  reflection?: string;
  /** With "hallPass": the typed explanation. */
  explanation?: string;
  /** With "bonusPeek": the minutes it cost, 1–30. */
  bonusCostMinutes?: number;
}
export interface Snapshot {
  schema: 1;
  revision: string;
  platform: "windows" | "macos" | "ios" | "preview";
  capabilities: Capability[];
  appearance?: { theme: string; accent: string };
  enforcementEnabled?: boolean;
  enforcement: {
    state: "active" | "disabled" | "error" | "unknown";
    title: string;
    detail: string;
    /** Locked groups whose looser version arrived without this device's unlock. */
    held?: { name: string; appliesAt: string }[];
    /** Short banner word(s), e.g. "WEB FILTER ON". Falls back to title. */
    headline?: string;
    /** Why blocking cannot be turned on right now, in the host's words. */
    problem?: string;
    actions?: EnforcementAction[];
  };
  /** Host summary (DashboardNowSummary). Absent: the UI shows a neutral heading. */
  summary?: { headline: string; next: string | null };
  retreatGroups?: RetreatGroup[];
  /** Seven local days starting today. */
  schedule?: { days: ScheduleDay[] };
  presets?: Preset[];
  sync: { state: "current" | "pending" | "unavailable"; detail: string };
  groups: Group[];
  retreats: Retreat[];
  bypasses: Bypass[];
  lockdown: null | {
    endsAt: string;
    groupNames: string[];
    detail: string;
    /** Each running session, so one can be ended early by its typed passage. */
    sessions?: { id: string; endsAt: string; groupNames: string[] }[];
  };
  /** With `lockdownPolicy`: what a new lockdown may choose. The host re-validates. */
  lockdownOptions?: { hours: number[]; locks: LockdownLock["kind"][] };
  /** With `debugTrace`. */
  debugTrace?: { recording: boolean };
  /** With `protection`. */
  protection?: Protection;
  /** With `accessRequests`: the oldest unanswered request from a block screen. */
  accessRequest?: { id: string; groupIDs: string[]; minutes?: number };
  /** With `deviceRules`. */
  deviceRules?: DeviceRules;
  /**
   * A problem the host wants shown on the main screen, in its own words
   * (e.g. it could not read the workspace). Shown, never used to decide.
   */
  errorMessage?: string;
  /**
   * The host could not reach its workspace (Windows: the service pipe), so
   * `groups` and `retreats` are not current. The UI must not read this as
   * "nothing is blocked"; it keeps the last groups it saw, marked stale.
   */
  workspaceUnavailable?: boolean;
  /** With `hallPass`. */
  hallPass?: HallPass;
  /** With `peek`. */
  peek?: Peek;
  /** With `batchAccess`: the anchors open on this device now. Omitted when none. */
  accessBatches?: AccessBatch[];
}
export interface LockdownLock {
  kind: "passage" | "delay" | "checkpoints";
  words: number;
  delayDays: number;
}
export type Command =
  | { type: "snapshot" }
  | { type: "dismissError" }
  | { type: "setAppearance"; key: "theme" | "accent"; value: string }
  | { type: "setEnforcement"; revision: string; enabled: boolean }
  | { type: "enforcementAction"; revision: string; id: string }
  | { type: "submitChallenge"; challengeID: string; typed: string }
  | { type: "cancelTemporaryAccess"; revision: string; groupID: string }
  | { type: "saveGroup"; revision: string; group: Group }
  | { type: "deleteGroup"; revision: string; groupID: string }
  | {
      type: "requestTemporaryAccess";
      revision: string;
      groupID: string;
      /**
       * With `batchAccess`: every group to open with this one request,
       * `groupID` included, 2–16 distinct. One challenge is issued for all of
       * them (see `Challenge.batch`); each must accept `minutes` on its own.
       * Absent: `groupID` alone, as before.
       */
      groupIDs?: string[];
      minutes: number;
      reason: Exclude<Bypass["reason"], "unspecified">;
      reflection?: string;
    }
  | { type: "requestGroupUnlock"; revision: string; groupID: string }
  | { type: "requestRetreatEnd"; revision: string; retreatID: string }
  | { type: "saveRetreat"; revision: string; retreat: RetreatDraft }
  /** Without groups and hours the host opens its own lockdown window. */
  | {
      type: "startLockdown";
      revision: string;
      groupIDs?: string[];
      hours?: number;
      /** With `lockdownPolicy`. Without it the host uses one typed passage. */
      lock?: LockdownLock;
    }
  | { type: "endLockdown"; revision: string; sessionID: string }
  | { type: "installPreset"; revision: string; presetID: string }
  | { type: "pickApplications"; groupID: string }
  | { type: "discardGroupSelection"; groupID: string }
  | { type: "diagnostics"; names?: boolean; copy?: boolean }
  | { type: "exportDiagnostics"; names: boolean }
  | { type: "classifyWebsites"; domains: string[] }
  | { type: "cancelGroupUnlock"; revision: string; groupID: string }
  | { type: "requestRetreatUnlock"; revision: string; retreatID: string }
  | { type: "cancelRetreatUnlock"; revision: string; retreatID: string }
  | { type: "recreateRetreat"; revision: string; retreatID: string }
  | { type: "setDebugTrace"; enabled: boolean }
  | { type: "exportDebugTrace" }
  | { type: "clearDebugTrace" }
  | { type: "setAntiUninstall"; revision: string; enabled: boolean }
  | { type: "saveAppLock"; revision: string; settings: AppLockSettings }
  | { type: "requestAppUnlock"; revision: string }
  | { type: "cancelAppUnlock"; revision: string }
  | { type: "syncNow" }
  | { type: "resetScreenTime"; revision: string }
  | {
      type: "answerAccessRequest";
      revision: string;
      requestID: string;
      groupID: string;
      minutes: number;
      reason: Exclude<Bypass["reason"], "unspecified">;
      reflection: string;
    }
  | { type: "dismissAccessRequest"; requestID: string }
  /** Adding is free; removing needs an unlock, which the host checks. */
  | {
      type: "setGroupOnDevice";
      revision: string;
      groupID: string;
      onDevice: boolean;
    }
  | { type: "setAddsNewGroups"; revision: string; enabled: boolean }
  /** The setup answer: `groupIDs` stay on this device, the rest are left off. */
  | {
      type: "completeDeviceSetup";
      revision: string;
      groupIDs: string[];
      addsNewGroups: boolean;
    }
  /** With `hallPass`. Opens at once on this device only; the host validates everything. */
  | {
      type: "useHallPass";
      revision: string;
      groupIDs: string[];
      minutes: number;
      reason: string;
    }
  /** Ends this device's running hall pass now. The pass is not given back. */
  | { type: "endHallPass"; revision: string }
  /** 0–7. Lowering applies at once; raising applies 7 days later. */
  | { type: "setHallPassesPerWeek"; revision: string; value: number }
  /** Drops a raise that has not applied yet. */
  | { type: "cancelHallPassChange"; revision: string }
  /** With `peek`. Opens one group at once on this device only, for the peek length, from that group's own peek; the host validates everything. */
  | { type: "usePeek"; revision: string; groupID: string }
  /**
   * With `bonusPeek`. Opens one group whose regular peek is used, for the
   * effective length, at its cost; the host validates everything. With
   * `peekDowntime`, during downtime: the reply carries a `challenge` (the
   * group's `bonusPeek.passageWords` words) and the bonus peek starts, and
   * its cost is taken, only when `submitChallenge` is accepted.
   */
  | { type: "useBonusPeek"; revision: string; groupID: string }
  /**
   * With `batchAccess`. Opens `groupIDs` (1–16 distinct, each with an ok
   * `batchAddable` naming this anchor) until the anchor's access ends, with
   * no new challenge. Each uses its own budget and records its own backoff
   * and history. The host validates everything.
   */
  | {
      type: "addToTemporaryAccess";
      revision: string;
      anchorGroupID: string;
      groupIDs: string[];
    }
  /**
   * Shorter or rarer applies at once; longer or more often applies 4 days
   * later. With `bonusPeek`, `bonusPenaltyDays` (1–14): longer applies at
   * once, shorter 4 days later; absent keeps what was last asked for. A
   * change already waiting keeps the date it was given. The interface
   * confirms anything that gets stricter before sending it. With
   * `peekDowntime`, `downtime` (at most 16 windows): what it adds to the
   * covered time applies at once, what it removes 4 days later; absent keeps
   * what was last asked for.
   */
  | {
      type: "setPeekSettings";
      revision: string;
      minutes: number;
      intervalHours: number;
      bonusPenaltyDays?: number;
      downtime?: PeekDowntimeWindow[];
    }
  /** Drops a peek-settings loosening that has not applied yet. */
  | { type: "cancelPeekChange"; revision: string };
export interface Reply {
  snapshot?: Snapshot;
  applications?: string[];
  /**
   * With `applications`: they are the whole new list (a picker that opened on
   * the current selection). Absent: they are added to the group's list.
   */
  replaces?: boolean;
  applicationSummary?: string;
  selectionToken?: string;
  message?: string;
  challenge?: Challenge;
  diagnostics?: DiagnosticsReport;
  classified?: DomainCategory[];
  /**
   * Set by the bridge, never by a host: names of groups left out of
   * `snapshot` because they did not validate (see `readSnapshot`).
   */
  droppedGroups?: string[];
}
export interface Challenge {
  id: string;
  title: string;
  passage: string;
  expiresAt: string;
  detail: string;
  /**
   * The passage must be typed exactly: capitals, punctuation and spacing all
   * count (the Mac's Network Extension removal). Absent: case and extra
   * whitespace do not matter.
   */
  strict?: boolean;
  /**
   * With `batchAccess`, on a `requestTemporaryAccess` that named `groupIDs`:
   * the one challenge that opens them all. `words` is the longest passage
   * any of them needs for `minutes` now and `waitMinutes` the longest wait;
   * every group opens after that wait. `wordsSetBy` / `waitSetBy` are the
   * groups that set each (`waitSetBy` absent when no group waits).
   */
  batch?: {
    groupIDs: string[];
    minutes: number;
    words: number;
    waitMinutes: number;
    wordsSetBy: string;
    waitSetBy?: string;
  };
}
export function isChallenge(value: unknown): value is Challenge {
  if (!value || typeof value !== "object") return false;
  const c = value as Challenge;
  return (
    typeof c.id === "string" &&
    typeof c.title === "string" &&
    typeof c.detail === "string" &&
    typeof c.passage === "string" &&
    c.passage.length > 0 &&
    c.passage.length <= 400000 &&
    typeof c.expiresAt === "string" &&
    Number.isFinite(Date.parse(c.expiresAt)) &&
    (c.strict === undefined || typeof c.strict === "boolean") &&
    (c.batch === undefined ||
      (!!c.batch &&
        typeof c.batch === "object" &&
        strings(c.batch.groupIDs) &&
        c.batch.groupIDs.length >= 2 &&
        c.batch.groupIDs.length <= batchAccessMaximumGroups &&
        integer(c.batch.minutes, 1, 1440) &&
        integer(c.batch.words, 20, 38400) &&
        integer(c.batch.waitMinutes, 0, 1440) &&
        typeof c.batch.wordsSetBy === "string" &&
        (c.batch.waitSetBy === undefined ||
          typeof c.batch.waitSetBy === "string")))
  );
}
export function isDiagnosticsReport(
  value: unknown,
): value is DiagnosticsReport {
  if (!value || typeof value !== "object") return false;
  const r = value as DiagnosticsReport;
  return (
    typeof r.text === "string" &&
    Array.isArray(r.findings) &&
    r.findings.every(
      (f) =>
        !!f &&
        ["critical", "warning", "note"].includes(f.severity) &&
        typeof f.message === "string" &&
        (f.hint === undefined || typeof f.hint === "string"),
    ) &&
    (r.journal === undefined ||
      (Array.isArray(r.journal) &&
        r.journal.every(
          (j) =>
            !!j &&
            isDate(j.at) &&
            typeof j.title === "string" &&
            typeof j.detail === "string",
        )))
  );
}
export interface Adapter {
  send(command: Command): Promise<Reply>;
  dispose(): void;
}
export interface RequestEnvelope {
  version: 1;
  id: string;
  command: Command;
}
export interface ReplyEnvelope {
  version: 1;
  id: string;
  ok: boolean;
  result?: Reply;
  error?: string;
  /**
   * With `ok: false` to `submitChallenge`: the passage can no longer be used
   * (expired, invalidated, or its action consumed something), so a new one
   * must be requested. Absent: the same passage can be submitted again.
   */
  challengeEnded?: boolean;
}

const states = new Set(["active", "disabled", "error", "unknown"]);
/** Reject incomplete/mismatched hosts, instead of presenting "enabled" from arbitrary JSON. */
export function isSnapshot(value: unknown): value is Snapshot {
  if (!value || typeof value !== "object") return false;
  const s = value as Snapshot;
  return (
    s.schema === 1 &&
    typeof s.revision === "string" &&
    ["windows", "macos", "ios", "preview"].includes(s.platform) &&
    Array.isArray(s.capabilities) &&
    s.capabilities.every((v) => typeof v === "string") &&
    (s.appearance === undefined ||
      (!!s.appearance &&
        ["light", "dark", "system"].includes(s.appearance.theme) &&
        [
          "themeDefault",
          "yellow",
          "green",
          "blue",
          "orange",
          "magenta",
          "violet",
        ].includes(s.appearance.accent))) &&
    !!s.enforcement &&
    states.has(s.enforcement.state) &&
    typeof s.enforcement.title === "string" &&
    typeof s.enforcement.detail === "string" &&
    !!s.sync &&
    ["current", "pending", "unavailable"].includes(s.sync.state) &&
    typeof s.sync.detail === "string" &&
    Array.isArray(s.groups) &&
    s.groups.every(isGroup) &&
    Array.isArray(s.retreats) &&
    s.retreats.every(
      (r) =>
        !!r &&
        typeof r === "object" &&
        typeof r.id === "string" &&
        typeof r.name === "string" &&
        isDate(r.startsAt) &&
        isDate(r.endsAt) &&
        Array.isArray(r.groupNames) &&
        r.groupNames.every((n) => typeof n === "string") &&
        typeof r.changePolicyLabel === "string" &&
        ["draft", "scheduled", "active", "completed", "cancelled"].includes(
          r.state,
        ) &&
        Number.isInteger(r.version) &&
        typeof r.canRequestEnd === "boolean" &&
        (r.canEdit === undefined || typeof r.canEdit === "boolean") &&
        (r.goal === undefined || typeof r.goal === "string") &&
        (r.changePolicy === undefined || isChangePolicy(r.changePolicy)) &&
        (r.groupIDs === undefined || strings(r.groupIDs)) &&
        (r.unlock === undefined || isUnlock(r.unlock)) &&
        (r.detail === undefined || typeof r.detail === "string") &&
        (r.groupChoices === undefined ||
          (Array.isArray(r.groupChoices) &&
            r.groupChoices.every(
              (c) =>
                !!c && typeof c.id === "string" && typeof c.name === "string",
            ))),
    ) &&
    Array.isArray(s.bypasses) &&
    s.bypasses.every(
      (b) =>
        !!b &&
        typeof b === "object" &&
        typeof b.id === "string" &&
        typeof b.groupID === "string" &&
        typeof b.groupName === "string" &&
        isDate(b.startedAt) &&
        isDate(b.endsAt) &&
        [
          "conscious",
          "edulgence",
          "unspecified",
          "hallPass",
          "peek",
          "bonusPeek",
        ].includes(b.reason) &&
        (b.reflection === undefined || typeof b.reflection === "string") &&
        (b.explanation === undefined || typeof b.explanation === "string") &&
        (b.bonusCostMinutes === undefined || peekLength(b.bonusCostMinutes)),
    ) &&
    (s.errorMessage === undefined || typeof s.errorMessage === "string") &&
    (s.workspaceUnavailable === undefined ||
      typeof s.workspaceUnavailable === "boolean") &&
    (s.enforcement.headline === undefined ||
      typeof s.enforcement.headline === "string") &&
    (s.enforcement.problem === undefined ||
      typeof s.enforcement.problem === "string") &&
    (s.enforcement.actions === undefined ||
      (Array.isArray(s.enforcement.actions) &&
        s.enforcement.actions.every(
          (a) =>
            !!a &&
            typeof a.id === "string" &&
            typeof a.label === "string" &&
            (a.detail === undefined || typeof a.detail === "string") &&
            (a.running === undefined || typeof a.running === "boolean") &&
            (a.placement === undefined ||
              ["problem", "controls"].includes(a.placement)) &&
            (a.danger === undefined || typeof a.danger === "boolean"),
        ))) &&
    (s.enforcement.held === undefined ||
      (Array.isArray(s.enforcement.held) &&
        s.enforcement.held.every(
          (h) => !!h && typeof h.name === "string" && isDate(h.appliesAt),
        ))) &&
    (s.lockdownOptions === undefined ||
      (!!s.lockdownOptions &&
        Array.isArray(s.lockdownOptions.hours) &&
        s.lockdownOptions.hours.length > 0 &&
        s.lockdownOptions.hours.every((h) => integer(h, 1, 8760)) &&
        Array.isArray(s.lockdownOptions.locks) &&
        s.lockdownOptions.locks.every((k) =>
          ["passage", "delay", "checkpoints"].includes(k),
        ))) &&
    (s.debugTrace === undefined ||
      (!!s.debugTrace && typeof s.debugTrace.recording === "boolean")) &&
    (s.protection === undefined || isProtection(s.protection)) &&
    (s.deviceRules === undefined || isDeviceRules(s.deviceRules)) &&
    (s.hallPass === undefined || isHallPass(s.hallPass)) &&
    (s.peek === undefined ||
      isPeek(
        s.peek,
        s.capabilities.includes("bonusPeek"),
        s.capabilities.includes("peekDowntime"),
      )) &&
    (s.accessBatches === undefined ||
      (Array.isArray(s.accessBatches) &&
        s.accessBatches.length <= 64 &&
        s.accessBatches.every(isAccessBatch))) &&
    (s.accessRequest === undefined ||
      (!!s.accessRequest &&
        typeof s.accessRequest.id === "string" &&
        strings(s.accessRequest.groupIDs) &&
        (s.accessRequest.minutes === undefined ||
          integer(s.accessRequest.minutes, 1, 1440)))) &&
    (s.summary === undefined ||
      (!!s.summary &&
        typeof s.summary.headline === "string" &&
        (s.summary.next === null || typeof s.summary.next === "string"))) &&
    (s.retreatGroups === undefined ||
      (Array.isArray(s.retreatGroups) &&
        s.retreatGroups.every(
          (r) =>
            !!r &&
            typeof r.id === "string" &&
            typeof r.name === "string" &&
            isNow(r.now) &&
            (r.enforced === undefined || typeof r.enforced === "boolean") &&
            policyKinds.includes(r.lock) &&
            integer(r.delayDays, 0, 365) &&
            typeof r.targets === "string" &&
            (r.temporaryPolicy === undefined ||
              isTemporaryPolicy(r.temporaryPolicy)) &&
            (r.temporaryPassageWords === undefined ||
              integer(r.temporaryPassageWords, 20, 38400)) &&
            (r.suspendedUntil === undefined || isDate(r.suspendedUntil)) &&
            (r.accessOpensAt === undefined || isDate(r.accessOpensAt)) &&
            (r.alsoBlockedBy === undefined || isAlsoBlockedBy(r.alsoBlockedBy)),
        ))) &&
    (s.schedule === undefined ||
      (!!s.schedule &&
        Array.isArray(s.schedule.days) &&
        s.schedule.days.length <= 14 &&
        s.schedule.days.every(
          (d) =>
            !!d &&
            isDate(d.start) &&
            isDate(d.end) &&
            Array.isArray(d.lanes) &&
            d.lanes.every(
              (l) =>
                !!l &&
                typeof l.id === "string" &&
                Array.isArray(l.intervals) &&
                l.intervals.every(
                  (i) => !!i && isDate(i.start) && isDate(i.end),
                ),
            ),
        ))) &&
    (s.presets === undefined ||
      (Array.isArray(s.presets) &&
        s.presets.every(
          (p) =>
            !!p &&
            typeof p.id === "string" &&
            typeof p.name === "string" &&
            typeof p.summary === "string" &&
            policyKinds.includes(p.lock),
        ))) &&
    (s.lockdown === null ||
      (!!s.lockdown &&
        isDate(s.lockdown.endsAt) &&
        typeof s.lockdown.detail === "string" &&
        Array.isArray(s.lockdown.groupNames) &&
        s.lockdown.groupNames.every((n) => typeof n === "string") &&
        (s.lockdown.sessions === undefined ||
          (Array.isArray(s.lockdown.sessions) &&
            s.lockdown.sessions.every(
              (v) =>
                !!v &&
                typeof v.id === "string" &&
                isDate(v.endsAt) &&
                strings(v.groupNames),
            )))))
  );
}
/**
 * A snapshot whose only problems are in individual groups: those groups are
 * left out and named, so one bad value never blanks every screen. Anything
 * wrong at the top level still rejects the whole snapshot.
 */
export function readSnapshot(
  value: unknown,
): { snapshot: Snapshot; dropped: string[] } | null {
  if (isSnapshot(value)) return { snapshot: value, dropped: [] };
  if (!value || typeof value !== "object") return null;
  const raw = value as Snapshot;
  if (!Array.isArray(raw.groups)) return null;
  const groups = raw.groups.filter(isGroup);
  const candidate = { ...raw, groups };
  if (!isSnapshot(candidate)) return null;
  const dropped = (raw.groups as unknown[])
    .filter((g) => !isGroup(g))
    .map((g) =>
      g && typeof g === "object" && typeof (g as Group).name === "string"
        ? (g as Group).name
        : "A group without a readable name",
    );
  return { snapshot: candidate, dropped };
}
const integer = (n: unknown, min: number, max: number) =>
  typeof n === "number" && Number.isInteger(n) && n >= min && n <= max;
const strings = (v: unknown): v is string[] =>
  Array.isArray(v) && v.every((s) => typeof s === "string");
const isDate = (v: unknown) =>
  typeof v === "string" && Number.isFinite(Date.parse(v));
const policyKinds = ["none", "passage", "delay", "checkpoints", "inherited"];
/** Same ids as the Apple hosts' BlockingTargetInput.categories. */
export const websiteCategories = [
  "social",
  "video",
  "news",
  "shopping",
  "gaming",
  "adult",
  "aiTools",
  "productivity",
  "education",
  "finance",
  "health",
  "other",
];
function isChangePolicy(p: unknown): p is ChangePolicy {
  if (!p || typeof p !== "object") return false;
  const v = p as ChangePolicy;
  return (
    policyKinds.includes(v.kind) &&
    integer(v.words, 20, 300) &&
    integer(v.delayDays, 0, 365) &&
    (v.editWindowHours === undefined || integer(v.editWindowHours, 1, 72)) &&
    (v.confirmationWindowHours === undefined ||
      integer(v.confirmationWindowHours, 1, 48))
  );
}
export function isDomainCategories(v: unknown): v is DomainCategory[] {
  return (
    Array.isArray(v) &&
    v.every(
      (d) =>
        !!d &&
        typeof d.domain === "string" &&
        websiteCategories.includes(d.category) &&
        ["appleIntelligence", "heuristic", "user"].includes(d.source),
    )
  );
}
function isUnlock(u: unknown): u is UnlockState {
  if (!u || typeof u !== "object") return false;
  const v = u as UnlockState;
  return (
    ["idle", "waiting", "confirmationDue", "unlocked", "cancelled"].includes(
      v.phase,
    ) &&
    (v.at === undefined || isDate(v.at))
  );
}
export function isAppLockSettings(a: unknown): a is AppLockSettings {
  if (!a || typeof a !== "object") return false;
  const v = a as AppLockSettings;
  return (
    typeof v.enabled === "boolean" &&
    integer(v.unlockDelayDays, 0, 365) &&
    typeof v.repeatConfirmations === "boolean" &&
    integer(v.passageWordCount, 20, 300) &&
    integer(v.confirmationWindowHours, 1, 48) &&
    integer(v.editWindowHours, 1, 72)
  );
}
function isProtection(p: unknown): p is Protection {
  if (!p || typeof p !== "object") return false;
  const v = p as Protection;
  return (
    (v.antiUninstall === undefined ||
      (!!v.antiUninstall && typeof v.antiUninstall.on === "boolean")) &&
    (v.appLock === undefined ||
      (isAppLockSettings(v.appLock) && isUnlock(v.appLock.unlock))) &&
    (v.pendingSync === undefined || typeof v.pendingSync === "boolean")
  );
}
const peekLength = (n: unknown) =>
  integer(n, peekMinutesRange[0], peekMinutesRange[1]);
const peekInterval = (n: unknown) =>
  integer(n, peekIntervalHoursRange[0], peekIntervalHoursRange[1]);
function isActivePeek(a: unknown): a is ActivePeek {
  if (!a || typeof a !== "object") return false;
  const v = a as ActivePeek;
  return (
    typeof v.groupID === "string" &&
    isDate(v.startedAt) &&
    isDate(v.endsAt) &&
    Date.parse(v.endsAt) - Date.parse(v.startedAt) <=
      peekMinutesRange[1] * 60_000 &&
    (v.bonus === undefined || typeof v.bonus === "boolean") &&
    (v.opening === undefined || typeof v.opening === "boolean")
  );
}
const penaltyDays = (n: unknown) =>
  integer(n, bonusPenaltyDaysRange[0], bonusPenaltyDaysRange[1]);
function isPenalty(x: unknown): x is BonusPeekPenalty {
  if (!x || typeof x !== "object") return false;
  const v = x as BonusPeekPenalty;
  return peekLength(v.minutes) && isDate(v.expiresAt);
}
/** One downtime window: 1–7 distinct days (Sunday = 1), start and end minutes 0–1439. */
export function isPeekDowntimeWindow(x: unknown): x is PeekDowntimeWindow {
  if (!x || typeof x !== "object") return false;
  const v = x as PeekDowntimeWindow;
  return (
    Array.isArray(v.days) &&
    v.days.length >= 1 &&
    v.days.length <= 7 &&
    v.days.every((d) => integer(d, 1, 7)) &&
    new Set(v.days).size === v.days.length &&
    integer(v.start, 0, 1439) &&
    integer(v.end, 0, 1439)
  );
}
export function isPeekDowntime(x: unknown): x is PeekDowntimeWindow[] {
  return (
    Array.isArray(x) &&
    // A host may briefly hold more than the 16 it accepts in one request
    // (a mixed change keeps the old and the new windows until the wait ends).
    x.length <= peekDowntimeMaximumWindows * 4 &&
    x.every(isPeekDowntimeWindow)
  );
}
export function isAccessBatch(x: unknown): x is AccessBatch {
  if (!x || typeof x !== "object") return false;
  const v = x as AccessBatch;
  return (
    typeof v.anchorGroupID === "string" &&
    isDate(v.untilAt) &&
    strings(v.groupIDs) &&
    v.groupIDs.length <= 256
  );
}
/** A group's `bonusPeek`: ok, the effective length and its cost (ceil(length / 5), at most 6). */
export function isBonusPeekOffer(x: unknown): x is Group["bonusPeek"] {
  if (!x || typeof x !== "object") return false;
  const v = x as NonNullable<Group["bonusPeek"]>;
  return (
    typeof v.ok === "boolean" &&
    (v.reason === undefined || typeof v.reason === "string") &&
    peekLength(v.minutes) &&
    integer(v.cost, 1, 6) &&
    (v.passageWords === undefined || integer(v.passageWords, 20, 300))
  );
}
/**
 * An older host's single `active` peek (before peeks were per group) is
 * ignored, not refused. `bonus` (the host has "bonusPeek") requires
 * `effectiveMinutes` and `bonusPenaltyDays`; without it they are optional,
 * so older hosts' snapshots still read, but checked when sent. `downtime`
 * (the host has "peekDowntime") likewise requires `downtime`.
 */
export function isPeek(
  p: unknown,
  bonus = false,
  downtime = false,
): p is Peek {
  if (!p || typeof p !== "object") return false;
  const v = p as Peek;
  return (
    peekLength(v.minutes) &&
    peekInterval(v.intervalHours) &&
    integer(v.availableCount, 0, 10_000) &&
    (v.nextAvailableAt === undefined || isDate(v.nextAvailableAt)) &&
    (v.unavailableReason === undefined ||
      typeof v.unavailableReason === "string") &&
    (v.pending === undefined ||
      (!!v.pending &&
        typeof v.pending === "object" &&
        peekLength(v.pending.minutes) &&
        peekInterval(v.pending.intervalHours) &&
        isDate(v.pending.effectiveAt))) &&
    (v.activePeeks === undefined ||
      (Array.isArray(v.activePeeks) && v.activePeeks.every(isActivePeek))) &&
    (v.effectiveMinutes === undefined
      ? !bonus
      : peekLength(v.effectiveMinutes)) &&
    (v.bonusPenaltyDays === undefined
      ? !bonus
      : penaltyDays(v.bonusPenaltyDays)) &&
    (v.penalties === undefined ||
      (Array.isArray(v.penalties) && v.penalties.every(isPenalty))) &&
    (v.pendingBonusPenaltyDays === undefined ||
      (!!v.pendingBonusPenaltyDays &&
        typeof v.pendingBonusPenaltyDays === "object" &&
        penaltyDays(v.pendingBonusPenaltyDays.value) &&
        isDate(v.pendingBonusPenaltyDays.effectiveAt))) &&
    (v.downtime === undefined ? !downtime : isPeekDowntime(v.downtime)) &&
    (v.pendingDowntime === undefined ||
      (!!v.pendingDowntime &&
        typeof v.pendingDowntime === "object" &&
        isPeekDowntime(v.pendingDowntime.windows) &&
        isDate(v.pendingDowntime.effectiveAt))) &&
    (v.inDowntimeUntil === undefined || isDate(v.inDowntimeUntil))
  );
}
export function isHallPass(h: unknown): h is HallPass {
  if (!h || typeof h !== "object") return false;
  const v = h as HallPass;
  return (
    integer(v.perWeek, 0, 7) &&
    integer(v.left, 0, 7) &&
    v.left <= v.perWeek &&
    (v.nextBackAt === undefined || isDate(v.nextBackAt)) &&
    (v.pendingPerWeek === undefined ||
      (!!v.pendingPerWeek &&
        integer(v.pendingPerWeek.value, 0, 7) &&
        isDate(v.pendingPerWeek.effectiveAt))) &&
    Array.isArray(v.durations) &&
    v.durations.length <= hallPassDurations.length &&
    v.durations.every((m) => hallPassDurations.includes(m)) &&
    integer(v.minimumReason, 1, 1000) &&
    (v.unavailableReason === undefined ||
      typeof v.unavailableReason === "string") &&
    (v.active === undefined ||
      (!!v.active &&
        strings(v.active.groupIDs) &&
        v.active.groupIDs.length >= 1 &&
        isDate(v.active.startedAt) &&
        isDate(v.active.endsAt) &&
        Date.parse(v.active.endsAt) - Date.parse(v.active.startedAt) <=
          8 * 3600 * 1000 &&
        typeof v.active.reason === "string" &&
        (v.active.opening === undefined ||
          typeof v.active.opening === "boolean")))
  );
}
export function isDeviceRules(d: unknown): d is DeviceRules {
  if (!d || typeof d !== "object") return false;
  const v = d as DeviceRules;
  return (
    typeof v.deviceName === "string" &&
    typeof v.addsNewGroups === "boolean" &&
    typeof v.setupPending === "boolean" &&
    Array.isArray(v.groups) &&
    v.groups.every(
      (g) =>
        !!g &&
        typeof g.id === "string" &&
        typeof g.name === "string" &&
        typeof g.onDevice === "boolean" &&
        typeof g.canRemove === "boolean",
    )
  );
}
function isNow(n: unknown): n is GroupNow {
  if (!n || typeof n !== "object") return false;
  const v = n as GroupNow;
  return (
    [
      "lockdown",
      "paused",
      "blocking",
      "waiting",
      "upcoming",
      "idle",
      "off",
    ].includes(v.state) &&
    typeof v.headline === "string" &&
    (v.changesAt === undefined || isDate(v.changesAt)) &&
    (v.coveredBy === undefined ||
      (!!v.coveredBy &&
        typeof v.coveredBy === "object" &&
        typeof v.coveredBy.name === "string" &&
        typeof v.coveredBy.isComplete === "boolean"))
  );
}
export function isGroup(g: unknown): g is Group {
  if (!g || typeof g !== "object") return false;
  const v = g as Group;
  return (
    typeof v.id === "string" &&
    typeof v.name === "string" &&
    typeof v.enabled === "boolean" &&
    strings(v.domains) &&
    strings(v.applications) &&
    typeof v.canEdit === "boolean" &&
    (v.temporaryPassageWords === undefined ||
      integer(v.temporaryPassageWords, 20, 38400)) &&
    [
      "blocking",
      "allowed",
      "suspended",
      "disabled",
      "unsupported",
      "lockdown",
    ].includes(v.status) &&
    typeof v.detail === "string" &&
    (v.suspendedUntil === undefined || isDate(v.suspendedUntil)) &&
    (v.accessOpensAt === undefined || isDate(v.accessOpensAt)) &&
    (v.lockdownUntil === undefined || isDate(v.lockdownUntil)) &&
    (v.now === undefined || isNow(v.now)) &&
    (v.unlock === undefined || isUnlock(v.unlock)) &&
    (v.mode === undefined || ["block", "allowOnly"].includes(v.mode)) &&
    (v.categories === undefined ||
      (strings(v.categories) &&
        v.categories.every((c) => websiteCategories.includes(c)))) &&
    (v.otherTargets === undefined ||
      (!!v.otherTargets &&
        strings(v.otherTargets.windowsPaths) &&
        strings(v.otherTargets.windowsPublishers))) &&
    (v.domainCategories === undefined ||
      isDomainCategories(v.domainCategories)) &&
    (v.onDevice === undefined || typeof v.onDevice === "boolean") &&
    (v.alsoBlockedBy === undefined || isAlsoBlockedBy(v.alsoBlockedBy)) &&
    (v.hallPassAllowed === undefined ||
      typeof v.hallPassAllowed === "boolean") &&
    (v.hallPassEligible === undefined ||
      (!!v.hallPassEligible &&
        typeof v.hallPassEligible === "object" &&
        typeof v.hallPassEligible.ok === "boolean" &&
        (v.hallPassEligible.reason === undefined ||
          typeof v.hallPassEligible.reason === "string"))) &&
    (v.hallPassUntil === undefined || isDate(v.hallPassUntil)) &&
    (v.peekEligible === undefined ||
      (!!v.peekEligible &&
        typeof v.peekEligible === "object" &&
        typeof v.peekEligible.ok === "boolean" &&
        (v.peekEligible.reason === undefined ||
          typeof v.peekEligible.reason === "string"))) &&
    (v.peekAvailableAt === undefined || isDate(v.peekAvailableAt)) &&
    (v.peekUntil === undefined || isDate(v.peekUntil)) &&
    (v.bonusPeek === undefined || isBonusPeekOffer(v.bonusPeek)) &&
    (v.batchAddable === undefined ||
      (!!v.batchAddable &&
        typeof v.batchAddable === "object" &&
        typeof v.batchAddable.ok === "boolean" &&
        (v.batchAddable.reason === undefined ||
          typeof v.batchAddable.reason === "string") &&
        typeof v.batchAddable.anchorGroupID === "string" &&
        isDate(v.batchAddable.untilAt))) &&
    (v.budget === undefined ||
      (!!v.budget &&
        typeof v.budget === "object" &&
        (v.budget.dailyMinutes == null ||
          integer(v.budget.dailyMinutes, 1, 1440)) &&
        (v.budget.weeklyMinutes == null ||
          integer(v.budget.weeklyMinutes, 1, 10080)))) &&
    !!v.schedule &&
    ["block", "allow"].includes(v.schedule.mode) &&
    Array.isArray(v.schedule.slots) &&
    v.schedule.slots.every(
      (s) =>
        !!s &&
        typeof s === "object" &&
        typeof s.id === "string" &&
        Array.isArray(s.weekdays) &&
        s.weekdays.every((d) => integer(d, 1, 7)) &&
        integer(s.startMinutes, 0, 1439) &&
        integer(s.endMinutes, 0, 1440),
    ) &&
    isChangePolicy(v.changePolicy) &&
    isTemporaryPolicy(v.temporaryPolicy)
  );
}
export function isAlsoBlockedBy(a: unknown): a is AlsoBlockedBy[] {
  return (
    Array.isArray(a) &&
    a.length >= 1 &&
    a.length <= 16 &&
    a.every((o: AlsoBlockedBy) => {
      if (!o || typeof o !== "object") return false;
      return (
        typeof o.groupID === "string" &&
        typeof o.groupName === "string" &&
        integer(o.websites, 0, 100000) &&
        integer(o.apps, 0, 100000) &&
        integer(o.categories, 0, 100000) &&
        integer(o.items, 1, 300000) &&
        o.items === o.websites + o.apps + o.categories &&
        strings(o.examples) &&
        o.examples.length <= 3 &&
        o.examples.length <= o.websites
      );
    })
  );
}
function isTemporaryPolicy(t: unknown): t is TemporaryPolicy {
  const v = t as TemporaryPolicy;
  return (
    !!v &&
    typeof v === "object" &&
    typeof v.allowed === "boolean" &&
    integer(v.words, 20, 300) &&
    integer(v.maximumMinutes, 1, 1440) &&
    (v.resetDays === null || integer(v.resetDays, 1, 365)) &&
    (v.waitMinutes === undefined || integer(v.waitMinutes, 0, 1440)) &&
    (v.durations === undefined ||
      (Array.isArray(v.durations) &&
        v.durations.length <= 64 &&
        v.durations.every((m) => integer(m, 1, 1440)))) &&
    (v.unavailableReason === undefined ||
      typeof v.unavailableReason === "string")
  );
}
