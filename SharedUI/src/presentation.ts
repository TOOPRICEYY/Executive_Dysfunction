import type {
  AlsoBlockedBy,
  Bypass,
  ChangePolicy,
  Group,
  GroupNow,
  NowState,
  RetreatGroup,
  Slot,
  Snapshot,
  TemporaryPolicy,
} from "./contract.ts";
import { offeredDurations, waitMinutes } from "./temporary-passage.ts";
/** The host says enforcement is on. Sample data is always shown as written. */
export function enforcementConfirmed(snapshot: Snapshot): boolean {
  return (
    snapshot.platform === "preview" || snapshot.enforcement.state === "active"
  );
}
/** Never infer active enforcement from saved schedules or sample data.
 * The host's summary (evaluated by its own schedule engine) is used only while
 * enforcement is confirmed; otherwise the heading says what needs attention. */
export function nowHeadline(snapshot: Snapshot): string {
  // No workspace, no groups to count: never "Nothing is blocked".
  if (snapshot.workspaceUnavailable) return "Blocking status unavailable";
  if (
    snapshot.summary &&
    enforcementConfirmed(snapshot) &&
    summaryTrusted(snapshot)
  )
    return snapshot.summary.headline;
  if (snapshot.platform === "preview") return "Your day at a glance";
  if (
    snapshot.enforcement.state === "unknown" ||
    snapshot.enforcement.state === "error"
  )
    return "Check device enforcement";
  if (snapshot.enforcement.state === "disabled") {
    // On iOS nothing was paused: Screen Time access was never granted or was revoked.
    if (snapshot.platform === "ios") return "Nothing is being blocked";
    // "Paused" is only true when the host says its switch is off. A Windows
    // service that is stopped or idle reports "disabled" with the switch on.
    return snapshot.enforcementEnabled === false
      ? "Enforcement is paused"
      : "Nothing is blocked right now";
  }
  // No summary, or one that counted a group the host does not enforce here:
  // count only what the host confirms.
  const retreats = (snapshot.retreatGroups ?? []).filter((r) =>
    retreatGroupEnforced(r, snapshot),
  );
  const blocked =
    snapshot.groups.filter(
      (g) => g.status === "blocking" || g.status === "lockdown",
    ).length + retreats.filter((r) => isBlockingState(r.now.state)).length;
  const paused =
    snapshot.groups.filter((g) => g.status === "suspended").length +
    retreats.filter((r) => r.now.state === "paused").length;
  if (blocked)
    return `${blocked} ${blocked === 1 ? "group is" : "groups are"} blocking now`;
  if (paused) return `${paused} ${paused === 1 ? "group" : "groups"} paused`;
  return "Nothing is blocked right now";
}
/** Groups and retreat copies the host confirms are enforced on this device. */
function confirmedEntries(
  snapshot: Snapshot,
): { name: string; now: GroupNow }[] {
  return [
    ...snapshot.groups
      .filter(
        (g) =>
          groupEnforced(g) &&
          // A blocking-state row is in force only with the host's blocking status.
          (!isBlockingState(groupNow(g).state) ||
            g.status === "blocking" ||
            g.status === "lockdown"),
      )
      .map((g) => ({ name: g.name, now: groupNow(g) })),
    ...(snapshot.retreatGroups ?? [])
      .filter((r) => retreatGroupEnforced(r, snapshot))
      .map((r) => ({ name: r.name, now: r.now })),
  ];
}
/**
 * The host's summary counts what its schedule engine says is blocking. It is
 * shown only when every group it could have counted is one the host also
 * confirms is enforced here; otherwise the UI counts the confirmed ones itself.
 */
export function summaryTrusted(snapshot: Snapshot): boolean {
  return (
    !snapshot.groups.some(
      (g) => !groupEnforced(g) && isBlockingState(groupNow(g).state),
    ) &&
    !(snapshot.retreatGroups ?? []).some(
      (r) => !retreatGroupEnforced(r, snapshot) && isBlockingState(r.now.state),
    )
  );
}
/** "Next: Social starts at 18:00" from the confirmed groups only. */
function confirmedNextLine(
  snapshot: Snapshot,
  now = new Date(),
): string | null {
  let next: { at: number; text: string } | null = null;
  for (const e of confirmedEntries(snapshot)) {
    if (!e.now.changesAt || e.now.state === "off" || e.now.state === "idle")
      continue;
    const at = Date.parse(e.now.changesAt);
    if (!Number.isFinite(at) || (next && next.at <= at)) continue;
    const verb =
      e.now.state === "upcoming"
        ? "starts"
        : e.now.state === "paused"
          ? "resumes"
          : e.now.state === "waiting"
            ? "access opens"
            : "ends";
    next = {
      at,
      text: `Next: ${e.name} ${verb} ${moment(e.now.changesAt, now, true)}`,
    };
  }
  return next?.text ?? null;
}
export const days = [
  { id: 2, name: "Mon" },
  { id: 3, name: "Tue" },
  { id: 4, name: "Wed" },
  { id: 5, name: "Thu" },
  { id: 6, name: "Fri" },
  { id: 7, name: "Sat" },
  { id: 1, name: "Sun" },
];
/** Drawing only. Native engines own schedule evaluation, DST, clocks and enforcement. */
export function daySegments(slots: Slot[], day: number): [number, number][] {
  const segments: [number, number][] = [];
  for (const slot of slots) {
    for (const startDay of new Set(slot.weekdays)) {
      if (slot.startMinutes < slot.endMinutes) {
        if (startDay === day)
          segments.push([slot.startMinutes, slot.endMinutes]);
      } else {
        if (startDay === day) segments.push([slot.startMinutes, 1440]);
        if ((startDay % 7) + 1 === day && slot.endMinutes > 0)
          segments.push([0, slot.endMinutes]);
      }
    }
  }
  return segments;
}
export function policyWarning(group: Group): string | null {
  const general = group.changePolicy,
    temporary = group.temporaryPolicy;
  if (!temporary.allowed) return null;
  if (general.kind === "inherited")
    return "Change protection inherits the app default. Check its native settings before comparing it with this group's temporary-access policy.";
  if (general.kind === "none")
    return "Changing this group needs no confirmation, but temporary access requires a passage. Permanent changes are easier than a temporary exception.";
  if (
    (general.kind === "passage" || general.delayDays === 0) &&
    general.words <= temporary.words
  )
    return "The change policy is no harder than temporary access, but can remove restrictions permanently.";
  if (general.kind === "passage" && temporary.resetDays !== null)
    return "Passage backoff may eventually make temporary access harder than permanently changing this group.";
  return null;
}
export function bypassCounts(
  events: Bypass[],
  since: number,
): { groupID: string; name: string; count: number }[] {
  const counts = new Map<
    string,
    { groupID: string; name: string; count: number }
  >();
  for (const event of events) {
    if (Date.parse(event.startedAt) < since) continue;
    const current = counts.get(event.groupID) ?? {
      groupID: event.groupID,
      name: event.groupName,
      count: 0,
    };
    current.count++;
    counts.set(event.groupID, current);
  }
  return [...counts.values()].sort(
    (a, b) => b.count - a.count || a.name.localeCompare(b.name),
  );
}

/** "Next: Social Feeds starts at 18:00", or a fallback. */
export function nextLine(snapshot: Snapshot): string {
  if (snapshot.workspaceUnavailable)
    return "Reconnecting to this device’s blocking service. Groups shown are the last it reported.";
  // A schedule's next change is not news while nothing is enforced; say what to do instead.
  if (!enforcementConfirmed(snapshot)) {
    if (snapshot.enforcement.state !== "disabled")
      return snapshot.enforcement.detail;
    if (snapshot.platform === "ios")
      return "Allow Screen Time access to start blocking. Your groups and schedules are saved.";
    // Only tell the person to turn it on when the host says the switch is off.
    return snapshot.enforcementEnabled === false
      ? "Turn enforcement on to start blocking. Your groups and schedules are saved."
      : snapshot.enforcement.detail;
  }
  if (snapshot.summary && summaryTrusted(snapshot))
    return snapshot.summary.next ?? "No changes scheduled in the next week.";
  if (snapshot.summary)
    return (
      confirmedNextLine(snapshot) ?? "No changes scheduled in the next week."
    );
  return snapshot.platform === "preview"
    ? "Sample state only — your real settings are unchanged."
    : snapshot.enforcement.detail;
}

/**
 * The hall pass or peek pausing this group on this device (the later one if
 * both), or null. Only while the host does not also say it is blocking.
 */
export function devicePause(
  g: Group,
): { kind: "hallPass" | "peek"; until: string } | null {
  if (
    g.status === "blocking" ||
    g.status === "lockdown" ||
    g.now?.state === "blocking" ||
    g.now?.state === "lockdown" ||
    g.now?.state === "waiting"
  )
    return null;
  const hall = g.hallPassUntil ? Date.parse(g.hallPassUntil) : NaN;
  const peek = g.peekUntil ? Date.parse(g.peekUntil) : NaN;
  if (g.peekUntil && !(hall > peek))
    return { kind: "peek", until: g.peekUntil };
  if (g.hallPassUntil) return { kind: "hallPass", until: g.hallPassUntil };
  return null;
}
/** Fallback when a host does not send `now`: derived from its authoritative status only. */
export function groupNow(g: Group): GroupNow {
  // A hall pass or a peek on this device: said as such, never as blocking.
  // Only while the host's own status says the group is not blocking.
  const pause = devicePause(g);
  if (pause)
    return {
      state: "paused",
      changesAt: pause.until,
      headline:
        pause.kind === "peek"
          ? peekUntilText(pause.until)
          : hallPassUntilText(pause.until),
    };
  // The waiting sentence is rebuilt from its instant, so it is worded the same
  // on every host and never shows a raw timestamp (the Windows host embeds one).
  if (g.now?.state === "waiting" && g.now.changesAt)
    return {
      ...g.now,
      headline: `Access opens ${moment(g.now.changesAt, new Date(), true)} · blocking until then`,
    };
  if (g.now) return g.now;
  const state: NowState =
    g.status === "lockdown"
      ? "lockdown"
      : g.status === "blocking"
        ? "blocking"
        : g.status === "suspended"
          ? "paused"
          : g.status === "disabled"
            ? "off"
            : "idle";
  return { state, headline: g.detail };
}
const rank: Record<NowState, number> = {
  lockdown: 0,
  blocking: 1,
  waiting: 1,
  paused: 2,
  upcoming: 3,
  idle: 4,
  off: 5,
};
/** In force first, then soonest change, then name: "now, next, later". */
export function byNow<T extends { name: string }>(
  items: T[],
  now: (item: T) => GroupNow,
): T[] {
  return [...items].sort((a, b) => {
    const x = now(a),
      y = now(b);
    if (rank[x.state] !== rank[y.state]) return rank[x.state] - rank[y.state];
    const p = x.changesAt ? Date.parse(x.changesAt) : Infinity,
      q = y.changesAt ? Date.parse(y.changesAt) : Infinity;
    if (p !== q) return p - q;
    return a.name.localeCompare(b.name, undefined, { sensitivity: "base" });
  });
}
/** A group waiting for temporary access to open is still blocking. */
export const isBlockingState = (s: NowState) =>
  s === "blocking" || s === "lockdown" || s === "waiting";

export type UnenforcedNote = "not enforced" | "not confirmed";
/** Why a scheduled block is not shown as blocking. "Not enforced" is a fact the
 * host reported (enforcement is off, or nothing is selected for this device).
 * A Mac or Windows filter that is applying, stale or in error may still be
 * blocking, so there the honest word is "not confirmed". */
export function unenforcedNote(snapshot: Snapshot): UnenforcedNote {
  const state = snapshot.enforcement.state;
  return state === "unknown" || state === "error"
    ? "not confirmed"
    : "not enforced";
}
/** A blocking or lockdown state the host does not confirm is shown as a plan, never as "Blocking now". */
export function shownNow(
  now: GroupNow,
  enforced: boolean,
  clockNow = new Date(),
  note: UnenforcedNote = "not enforced",
): GroupNow {
  if (enforced || !isBlockingState(now.state)) return now;
  const what = now.state === "lockdown" ? "Lockdown" : "Scheduled";
  return {
    ...now,
    // A waiting group's change is access opening, not the block ending.
    headline:
      now.changesAt && now.state !== "waiting"
        ? `${what} until ${moment(now.changesAt, clockNow)} · ${note}`
        : `${what} now · ${note}`,
  };
}
/**
 * What the screens show while live status cannot be read: the last snapshot,
 * with nothing in it reading as confirmed blocking. Rows, lanes, counts and the
 * headline all fall back to "not confirmed". Editing still uses the real
 * snapshot; this is display only.
 */
export function unconfirmedView(snapshot: Snapshot): Snapshot {
  const detail =
    "Live status could not be read, so blocking is not confirmed. Refresh status to check again.";
  return {
    ...snapshot,
    enforcement: {
      ...snapshot.enforcement,
      state: "unknown",
      headline: "Status not confirmed",
      detail,
    },
    summary: undefined,
    groups: snapshot.groups.map((g) =>
      g.status === "blocking" ||
      g.status === "lockdown" ||
      isBlockingState(groupNow(g).state)
        ? { ...g, status: "unsupported", detail }
        : g,
    ),
    retreatGroups: snapshot.retreatGroups?.map((r) => ({
      ...r,
      enforced: false,
    })),
  };
}
/** Group status is the host's per-group verdict; "unsupported" means scheduled but not enforced here. */
export const groupEnforced = (g: Group) => g.status !== "unsupported";
export const retreatGroupEnforced = (r: RetreatGroup, snapshot: Snapshot) =>
  r.enforced ?? enforcementConfirmed(snapshot);

/** Lock chip text and icon, matching the native dashboard row. */
export function lockChip(
  kind: ChangePolicy["kind"],
  delayDays: number,
): { label: string; icon: "open" | "key" | "clock" | "repeat" | "lock" } {
  switch (kind) {
    case "none":
      return { label: "No lock", icon: "open" };
    case "passage":
      return { label: "Passage", icon: "key" };
    case "delay":
      return { label: `${delayDays}-day lock`, icon: "clock" };
    case "checkpoints":
      return { label: "Daily confirm", icon: "repeat" };
    default:
      return { label: "App lock", icon: "lock" };
  }
}
export function policyName(kind: ChangePolicy["kind"]): string {
  return {
    none: "Not locked",
    passage: "Type a passage",
    delay: "Type a passage, then wait",
    checkpoints: "Repeated confirmations",
    inherited: "App default",
  }[kind];
}
/**
 * A retreat's change policy as the editor names it. Hosts have sent their
 * internal ids here ("repeatedConfirmations"); a real label passes through.
 */
export function changePolicyText(label: string): string {
  const kinds: Record<string, ChangePolicy["kind"]> = {
    none: "none",
    passageOnly: "passage",
    passage: "passage",
    delayed: "delay",
    delay: "delay",
    repeatedConfirmations: "checkpoints",
    checkpoints: "checkpoints",
    appDefault: "inherited",
    inherited: "inherited",
  };
  return kinds[label] ? policyName(kinds[label]) : label;
}
/** A retreat's state in words; "cancelled" is how hosts say it ended early. */
export const retreatStateText: Record<
  "draft" | "scheduled" | "active" | "completed" | "cancelled",
  string
> = {
  draft: "Draft",
  scheduled: "Scheduled",
  active: "Running",
  completed: "Completed",
  cancelled: "Ended early",
};
/** Granted access still inside its wait, said once on the group's row. */
export function pendingAccessText(opensAt: string, now = new Date()): string {
  return `Access requested · opens ${moment(opensAt, now, true)}`;
}
/** Why a bypass happened, in the person's words: the two temporary-access reasons, or a hall pass. */
export const reasonLabels: Record<Bypass["reason"], string> = {
  conscious: "I planned this",
  edulgence: "I'm giving in",
  unspecified: "Reason not recorded",
  hallPass: "Hall pass",
  peek: "Peek",
  bonusPeek: "Bonus peek",
};
/** A peeked group's row: "Peek until 6:38 PM". */
export function peekUntilText(iso: string, now = new Date()): string {
  return `Peek until ${moment(iso, now)}`;
}
/** A hall-passed group's row: "Hall pass until 6:30 PM". */
export function hallPassUntilText(iso: string, now = new Date()): string {
  return `Hall pass until ${moment(iso, now)}`;
}
/**
 * What a group's row offers for temporary access right now: the request
 * itself, cancelling a pending one, resuming blocking, or a few words on why
 * there is nothing to ask for. Null when the group is not blocking, so a calm
 * row stays calm. Built from the host's own fields; the host re-checks all of it.
 */
export type AccessOffer =
  | { kind: "request"; text: string }
  | { kind: "pending"; text: string }
  | { kind: "open"; text: string }
  | { kind: "none"; text: string };
export function accessOffer(g: Group, now = new Date()): AccessOffer | null {
  // A hall pass or a peek is not temporary access: nothing to request or
  // cancel here.
  if (devicePause(g)) return null;
  const still = overlapRowText(g.alsoBlockedBy);
  if (g.accessOpensAt && !g.suspendedUntil)
    return {
      kind: "pending",
      text: [pendingAccessText(g.accessOpensAt, now), still]
        .filter(Boolean)
        .join(" · "),
    };
  if (g.suspendedUntil)
    return {
      kind: "open",
      text: still ? `Open · ${still}` : "Temporary access is open",
    };
  const state = groupNow(g).state;
  // "unsupported" is the host saying blocking is not confirmed here (a
  // Windows filter not yet acknowledged may still be blocking): offer it too.
  if (!isBlockingState(state) && g.status !== "unsupported") return null;
  // A group with nothing to block on this device has nothing to grant here.
  if (
    g.status === "unsupported" &&
    !g.domains.length &&
    !g.applications.length &&
    !g.selectionToken &&
    !g.applicationSummary
  )
    return null;
  if (g.lockdownUntil || state === "lockdown")
    return { kind: "none", text: "No temporary access during a lockdown" };
  const policy = g.temporaryPolicy;
  if (!policy.allowed)
    return { kind: "none", text: "Temporary access is off for this group" };
  const offered = offeredDurations(policy);
  if (!offered.length)
    return {
      kind: "none",
      text: `No temporary access right now${policy.unavailableReason ? `. ${policy.unavailableReason}` : ""}`,
    };
  return { kind: "request", text: requestText(policy, g.temporaryPassageWords) };
}
/** "40-word passage · opens 10 min later · up to 1 h": what asking takes. */
function requestText(policy: TemporaryPolicy, passageWords?: number): string {
  const words =
    passageWords !== undefined
      ? `${passageWords}-word passage`
      : policy.resetDays === null
        ? `${policy.words}-word passage`
        : `passage of ${policy.words}+ words`;
  const wait = waitMinutes(policy);
  const longest = Math.max(...offeredDurations(policy));
  return [
    words[0].toUpperCase() + words.slice(1),
    wait ? `opens ${shortMinutes(wait)} later` : "",
    `up to ${shortMinutes(longest)}`,
  ]
    .filter(Boolean)
    .join(" · ");
}
/**
 * Whether open temporary access can be extended: the host lists durations it
 * accepts right now (an older host without the list is not asked).
 */
export const canExtendAccess = (policy: TemporaryPolicy) =>
  !!policy.durations && offeredDurations(policy).length > 0;
/**
 * `accessOffer` for a running Retreat's copy of a group, from the policy the
 * host sends for it. Null when it allows none or is not blocking.
 */
export function retreatAccessOffer(r: RetreatGroup): AccessOffer | null {
  const policy = r.temporaryPolicy;
  if (!policy?.allowed || !isBlockingState(r.now.state)) return null;
  if (r.now.state === "lockdown")
    return { kind: "none", text: "No temporary access during a lockdown" };
  if (!offeredDurations(policy).length)
    return {
      kind: "none",
      text: `No temporary access right now${policy.unavailableReason ? `. ${policy.unavailableReason}` : ""}`,
    };
  return { kind: "request", text: requestText(policy, r.temporaryPassageWords) };
}
/** "45 min", "1 h", "1 h 30 min": for one-line summaries. */
export function shortMinutes(minutes: number): string {
  const h = Math.floor(minutes / 60),
    m = minutes % 60;
  if (!h) return `${m} min`;
  return m ? `${h} h ${m} min` : `${h} h`;
}
/** What loosening a locked group takes, from its saved lock. */
export function unlockRequirement(policy: ChangePolicy): string {
  const passage = `a ${policy.words}-word passage`;
  const window = policy.editWindowHours
    ? ` Changes then stay open for ${policy.editWindowHours} ${policy.editWindowHours === 1 ? "hour" : "hours"}.`
    : "";
  const days = (n: number) => `${n} ${n === 1 ? "day" : "days"}`;
  switch (policy.kind) {
    case "none":
      return "Not locked: every change saves straight away.";
    case "passage":
      return `Loosening it takes ${passage}.${window}`;
    case "delay":
      return `Loosening it takes ${passage}, then a wait of ${days(policy.delayDays)}.${window}`;
    case "checkpoints":
      return `Loosening it takes ${passage}, then ${days(policy.delayDays)} of daily confirmations.${window}`;
    default:
      return "Loosening it follows the app-wide lock.";
  }
}
/**
 * `moment()`, with how far away it is when that is more than a few days:
 * "Dec 25, 9:00 AM (in 27 days)", "Nov 1, 9:00 AM (27 days ago)".
 */
export function relativeMoment(iso: string, now = new Date()): string {
  const d = new Date(iso);
  const day = (t: Date) =>
    new Date(t.getFullYear(), t.getMonth(), t.getDate()).getTime();
  const apart = Math.round((day(d) - day(now)) / 86_400_000);
  const text = moment(iso, now);
  if (apart > 6) return `${text} (in ${apart} days)`;
  if (apart < -1) return `${text} (${-apart} days ago)`;
  return text;
}
export function presetLock(kind: ChangePolicy["kind"]): string {
  return {
    none: "No lock",
    passage: "Passage to change",
    delay: "Delay + passage",
    checkpoints: "Daily confirmations",
    inherited: "App lock",
  }[kind];
}
/** Whether this host blocks websites at all (Windows does not, yet). */
export const websiteSupport = (snapshot: Pick<Snapshot, "platform">) =>
  snapshot.platform !== "windows";
/**
 * What a group blocks on this device, in a few words: "2 websites · 3 apps",
 * or the host's own app summary. Counts of zero are left out, and websites are
 * not mentioned at all on a host that cannot block them.
 */
/** A device's own count with its empty parts left out: "2 apps · 1 category". */
export function applicationSummaryText(summary: string): string {
  return summary
    .split(" · ")
    .filter((part) => !part.startsWith("0 "))
    .join(" · ");
}
export function targetSummary(
  g: Pick<Group, "domains" | "applications" | "applicationSummary">,
  websites = true,
): string {
  const count = (n: number, one: string) =>
    n ? `${n} ${one}${n === 1 ? "" : "s"}` : "";
  return (
    [
      websites ? count(g.domains.length, "website") : "",
      g.applicationSummary === undefined
        ? count(g.applications.length, "app")
        : applicationSummaryText(g.applicationSummary),
    ]
      .filter(Boolean)
      .join(" · ") ||
    (websites ? "No apps or websites on this device" : "No apps on this device")
  );
}

/** "5h 30m", "45m", or "Free". */
export function durationText(minutes: number): string {
  if (minutes <= 0) return "Free";
  const h = Math.floor(minutes / 60),
    m = Math.round(minutes % 60);
  if (h === 0) return `${m}m`;
  return m === 0 ? `${h}h` : `${h}h ${m}m`;
}
export function sameDay(a: Date, b: Date): boolean {
  return (
    a.getFullYear() === b.getFullYear() &&
    a.getMonth() === b.getMonth() &&
    a.getDate() === b.getDate()
  );
}
/** Lane subtitle: today's live state, otherwise how long the day is blocked. */
export function laneLabel(
  now: GroupNow | undefined,
  blockedMinutes: number,
  isToday: boolean,
  today: Date,
  enforced = true,
  note: UnenforcedNote = "not enforced",
): string {
  if (isToday && now) {
    if (!enforced && isBlockingState(now.state))
      return note === "not confirmed" ? "Not confirmed" : "Not enforced";
    switch (now.state) {
      case "lockdown":
        return "Locked down";
      case "blocking":
      case "waiting":
        return "Blocking";
      case "paused":
        return "Paused";
      case "off":
        return "Off";
      case "upcoming":
        if (now.changesAt && sameDay(new Date(now.changesAt), today))
          return "Later today";
        return blockedMinutes ? "Done for today" : "Not today";
      case "idle":
        return blockedMinutes ? "Done for today" : "Free today";
    }
  }
  return durationText(blockedMinutes);
}
export type LaneSource = {
  id: string;
  name: string;
  now?: GroupNow;
  enforced: boolean;
};
export function lanesFor(snapshot: Snapshot): LaneSource[] {
  const seen = new Set<string>();
  const out: LaneSource[] = [];
  for (const g of snapshot.groups)
    if (!seen.has(g.id)) {
      seen.add(g.id);
      out.push({
        id: g.id,
        name: g.name,
        now: groupNow(g),
        enforced: groupEnforced(g),
      });
    }
  for (const r of snapshot.retreatGroups ?? ([] as RetreatGroup[]))
    if (!seen.has(r.id)) {
      seen.add(r.id);
      out.push({
        id: r.id,
        name: r.name,
        now: r.now,
        enforced: retreatGroupEnforced(r, snapshot),
      });
    }
  return out;
}
/**
 * "14:00", "tomorrow 09:00", "Fri 09:00", or "Dec 3, 09:00" — matches
 * GroupNowStatus.moment. A weekday alone is used only within the coming six
 * days; anything further out, or already past, names its date so a lockdown
 * ending next week never reads as ending this week.
 */
export function moment(
  iso: string,
  now = new Date(),
  preposition = false,
): string {
  const d = new Date(iso);
  const time = d.toLocaleTimeString([], { hour: "numeric", minute: "2-digit" });
  if (sameDay(d, now)) return preposition ? `at ${time}` : time;
  const day = (offset: number) =>
    new Date(now.getFullYear(), now.getMonth(), now.getDate() + offset);
  if (sameDay(d, day(1))) return `tomorrow ${time}`;
  if (d > now && d < day(7))
    return `${d.toLocaleDateString([], { weekday: "short" })} ${time}`;
  const date = d.toLocaleDateString([], {
    month: "short",
    day: "numeric",
    ...(d.getFullYear() === now.getFullYear() ? {} : { year: "numeric" }),
  });
  return `${date}, ${time}`;
}
/** An end time read against its start: the clock alone when both share a day. */
export function endMoment(
  endIso: string,
  startIso: string,
  now = new Date(),
): string {
  const start = new Date(startIso);
  // Relative words ("tomorrow") only ever count from today.
  return sameDay(new Date(endIso), start)
    ? moment(endIso, start)
    : moment(endIso, now);
}
/** What answering temporary access needs from a group or a retreat's copy. */
export type AccessChoice = Pick<
  Group,
  "id" | "name" | "temporaryPolicy" | "temporaryPassageWords" | "alsoBlockedBy"
>;
/**
 * The groups a block-screen request may be answered for: those it names that
 * still allow temporary access. On iOS a shield can name a running retreat's
 * copy, which arrives in `retreatGroups`, not `groups`. The host re-checks all
 * of it before granting anything.
 */
export function accessRequestChoices(
  snapshot: Snapshot,
  groupIDs: string[],
): AccessChoice[] {
  const named = new Set(groupIDs);
  const out: AccessChoice[] = snapshot.groups.filter(
    (g) => named.has(g.id) && g.temporaryPolicy.allowed,
  );
  for (const r of snapshot.retreatGroups ?? ([] as RetreatGroup[]))
    if (
      named.has(r.id) &&
      r.temporaryPolicy?.allowed &&
      !out.some((g) => g.id === r.id)
    )
      out.push({
        id: r.id,
        name: `${r.name} (retreat)`,
        temporaryPolicy: r.temporaryPolicy,
        ...(r.temporaryPassageWords === undefined
          ? {}
          : { temporaryPassageWords: r.temporaryPassageWords }),
        ...(r.alsoBlockedBy ? { alsoBlockedBy: r.alsoBlockedBy } : {}),
      });
  return out;
}

const plural = (n: number, one: string, many: string) =>
  `${n} ${n === 1 ? one : many}`;
function listText(parts: string[]): string {
  return parts.length <= 1
    ? (parts[0] ?? "")
    : `${parts.slice(0, -1).join(", ")} and ${parts[parts.length - 1]}`;
}
/**
 * What another group keeps blocked, in a few words: the websites it can name,
 * then counts. App names are not available (Screen Time tokens are opaque).
 * "gmail.com and 2 apps", "3 apps and 1 category".
 */
export function overlapItemsText(o: AlsoBlockedBy): string {
  const parts = [...o.examples];
  const otherSites = o.websites - o.examples.length;
  if (otherSites > 0)
    parts.push(
      o.examples.length
        ? plural(otherSites, "other website", "other websites")
        : plural(otherSites, "website", "websites"),
    );
  if (o.apps) parts.push(plural(o.apps, "app", "apps"));
  if (o.categories) parts.push(plural(o.categories, "category", "categories"));
  return listText(parts);
}
/**
 * Said in the access dialog before the passage: one line per other group
 * (the widest three), then that this access opens only this group.
 */
export function overlapDialogLines(list?: AlsoBlockedBy[]): string[] {
  if (!list?.length) return [];
  const lines = list
    .slice(0, 3)
    .map((o) => `Still blocked by ${o.groupName}: ${overlapItemsText(o)}.`);
  if (list.length > 3)
    lines.push(
      `Also held by ${plural(list.length - 3, "other group", "other groups")}.`,
    );
  lines.push("This access opens only this group.");
  return lines;
}
/** For the row while access is open or pending: "gmail.com still blocked by Work focus". */
export function overlapRowText(list?: AlsoBlockedBy[]): string {
  const first = list?.[0];
  if (!first) return "";
  const what = first.examples.length
    ? first.items === 1
      ? first.examples[0]
      : `${first.examples[0]} and ${first.items - 1} more`
    : overlapItemsText(first);
  const more =
    list.length > 1
      ? ` and ${plural(list.length - 1, "other group", "other groups")}`
      : "";
  return `${what} still blocked by ${first.groupName}${more}`;
}
