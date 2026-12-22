import type {
  ActivePeek,
  Group,
  Peek,
  PeekDowntimeWindow,
  Snapshot,
} from "./contract.ts";
import {
  bonusPenaltyDaysRange,
  peekIntervalHoursRange,
  peekMinutesRange,
} from "./contract.ts";
import { byNow, groupNow, moment } from "./presentation.ts";
import { dayPhrase, deviceWord } from "./hall-pass.ts";
import { downtimeChange, downtimeText, downtimeUntilText } from "./downtime.ts";
export { peekUntilText } from "./presentation.ts";

/**
 * Words for the peek screens. Each Blocking Group has its own peek, one per
 * interval on this device. Like hall passes, everything here only shows what
 * the host said (each group's eligibility and availability, the running
 * peeks); the host decides and re-checks all of it when a peek is used.
 */

/** "1 peek available", "2 peeks available". */
export function peeksAvailableText(count: number): string {
  return `${count} ${count === 1 ? "peek" : "peeks"} available`;
}
/**
 * The header action's summary: "2 peeks available", during downtime "No peeks
 * in downtime" (its end is said beside it), else "Next peek at 9:40 PM", else the host's device-wide reason, else "No peeks available".
 */
export function peekHeaderText(peek: Peek, now = new Date()): string {
  if (peek.availableCount > 0) return peeksAvailableText(peek.availableCount);
  if (downtimeUntilText(peek, now)) return "No peeks in downtime";
  return (
    nextPeekText(peek, now) ?? peek.unavailableReason ?? "No peeks available"
  );
}
/** Why there are no peeks at all, when it is not a matter of waiting. */
export function peekUnavailableNote(
  peek: Peek,
  now = new Date(),
): string | null {
  if (peek.availableCount > 0 || downtimeUntilText(peek, now)) return null;
  return nextPeekText(peek, now) ? null : (peek.unavailableReason ?? null);
}
/** "Next peek at 9:40 PM", "Next peek tomorrow 7:00 AM", or null. */
export function nextPeekText(peek: Peek, now = new Date()): string | null {
  return peek.nextAvailableAt
    ? `Next peek ${moment(peek.nextAvailableAt, now, true)}`
    : null;
}
/** "1 minute", "8 minutes". */
export function peekMinutesText(minutes: number): string {
  return `${minutes} ${minutes === 1 ? "minute" : "minutes"}`;
}
/** "1 hour", "8 hours". */
export function peekHoursText(hours: number): string {
  return `${hours} ${hours === 1 ? "hour" : "hours"}`;
}
/** "8 minutes per group, once every 8 hours. Peeking one group never uses another's." */
export function peekRuleText(
  peek: Pick<Peek, "minutes" | "intervalHours" | "effectiveMinutes">,
) {
  const now = effectivePeekMinutes(peek);
  const set = now !== peek.minutes ? ` (${peek.minutes} set)` : "";
  return `Each group has its own peek: ${peekMinutesText(now)}${set}, once every ${peekHoursText(peek.intervalHours)}. Peeking one group never uses another's.`;
}
/**
 * How long a peek (regular or bonus) lasts now: the host's
 * `effectiveMinutes` (the set length less bonus-peek costs), or the set
 * length from a host without bonus peeks.
 */
export function effectivePeekMinutes(
  peek: Pick<Peek, "minutes" | "effectiveMinutes">,
): number {
  return peek.effectiveMinutes ?? peek.minutes;
}
/** "8 min" when nothing is taken off; "6 min (8 set)" while bonus-peek costs are. */
export function peekLengthText(
  peek: Pick<Peek, "minutes" | "effectiveMinutes">,
): string {
  const now = effectivePeekMinutes(peek);
  return now === peek.minutes
    ? `${now} min`
    : `${now} min (${peek.minutes} set)`;
}
/** One bonus-peek cost: "2 min back Fri 9:40 AM", "1 min back at 9:40 PM". */
export function penaltyText(
  p: { minutes: number; expiresAt: string },
  now = new Date(),
): string {
  return `${p.minutes} min back ${moment(p.expiresAt, now, true)}`;
}
/** Every unexpired cost, soonest first: "2 min back Fri 9:40 AM, 1 min back Sat 8:00 AM", or null. */
export function peekPenaltiesText(peek: Peek, now = new Date()): string | null {
  const live = (peek.penalties ?? [])
    .filter((p) => Date.parse(p.expiresAt) > now.getTime())
    .sort((a, b) => Date.parse(a.expiresAt) - Date.parse(b.expiresAt));
  return live.length ? live.map((p) => penaltyText(p, now)).join(", ") : null;
}
/** The header's one-line terms: "8 min each · every 8 h", "2 min each (5 set) · every 23 h". */
export function peekTermsText(
  peek: Pick<Peek, "minutes" | "effectiveMinutes" | "intervalHours">,
): string {
  const now = effectivePeekMinutes(peek);
  const set = now === peek.minutes ? "" : ` (${peek.minutes} set)`;
  return `${now} min each${set} · every ${peek.intervalHours} h`;
}
/**
 * The header's one-line cost: the total taken off and when the last of it
 * comes back ("3 min, last back Fri 5:08 PM"; one cost: "1 min, back at
 * 9:00 PM"), or null. The full list is in Settings and the tooltip.
 */
export function peekPenaltySummaryText(peek: Peek, now = new Date()): string | null {
  const live = (peek.penalties ?? []).filter(
    (p) => Date.parse(p.expiresAt) > now.getTime(),
  );
  if (!live.length) return null;
  const total = live.reduce((sum, p) => sum + p.minutes, 0);
  const last = live.reduce((a, b) =>
    Date.parse(b.expiresAt) > Date.parse(a.expiresAt) ? b : a,
  );
  const when = moment(last.expiresAt, now, true);
  return live.length === 1
    ? `${total} min, back ${when}`
    : `${total} min, last back ${when}`;
}
/** "6 min now (8 set) · 2 min back Fri 9:40 AM", or "8 min now" with no costs. */
export function effectiveLengthText(peek: Peek, now = new Date()): string {
  const back = peekPenaltiesText(peek, now);
  const e = effectivePeekMinutes(peek);
  const set = e !== peek.minutes ? ` (${peek.minutes} set)` : "";
  return `${e} min now${set}${back ? ` · ${back}` : ""}`;
}
/** "1 day", "4 days". */
export function peekDaysText(days: number): string {
  return `${days} ${days === 1 ? "day" : "days"}`;
}
/** A row's bonus button name: "Bonus peek at Social for 8 minutes, costs 2 minutes". */
export function bonusPeekRowLabel(
  name: string,
  minutes: number,
  cost: number,
): string {
  return `Bonus peek at ${name} for ${peekMinutesText(minutes)}, costs ${peekMinutesText(cost)}`;
}
/**
 * The confirm step's words: "Lasts 8 min. Costs 2 min: your peeks become
 * 6 min until Fri 9:40 AM." The end is now plus the cost duration, for
 * display only; the host records the real one.
 */
export function bonusPeekConfirmText(
  offer: { minutes: number; cost: number },
  penaltyDays: number,
  now = new Date(),
): string {
  const until = new Date(now.getTime() + penaltyDays * 86_400_000);
  const after = Math.max(1, offer.minutes - offer.cost);
  return `Lasts ${offer.minutes} min. Costs ${offer.cost} min: your peeks become ${after} min until ${moment(until.toISOString(), now)}.`;
}
/** A row's line beside its bonus button: "Next peek at 9:40 PM · bonus costs 2 min". */
export function bonusPeekHint(g: Group, now = new Date()): string {
  const cost = g.bonusPeek?.cost ?? 1;
  // During downtime the host asks for a typed passage first.
  const words = g.bonusPeek?.passageWords;
  const passage = words ? ` after a ${words}-word passage` : "";
  if (words) return `Peek downtime · bonus costs ${cost} min${passage}`;
  return g.peekAvailableAt && Date.parse(g.peekAvailableAt) > now.getTime()
    ? `Next peek ${moment(g.peekAvailableAt, now, true)} · bonus costs ${cost} min`
    : `Bonus peek costs ${cost} min`;
}
/** "Bonus peek cost changes to 2 days on Sat 3:10 PM", or null with nothing waiting. */
export function bonusDaysPendingText(
  peek: Peek,
  now = new Date(),
): string | null {
  const p = peek.pendingBonusPenaltyDays;
  return p
    ? `Bonus peek cost changes to ${peekDaysText(p.value)} ${dayPhrase(p.effectiveAt, now)}`
    : null;
}
/** A row's button name: "Peek at Social for 8 minutes". */
export function peekRowLabel(name: string, minutes: number): string {
  return `Peek at ${name} for ${peekMinutesText(minutes)}`;
}
/**
 * The groups a peek can pause now, in the dashboard's order: only those the
 * host says yes to (blocking now, allowed, not held, its own peek available).
 */
export function peekChoices(groups: Group[]): Group[] {
  return byNow(groups, groupNow).filter((g) => g.peekEligible?.ok === true);
}
/**
 * The chooser's list: every Blocking Group on this device the host judged,
 * in the dashboard's order, peekable ones first.
 */
export function peekChooserGroups(groups: Group[]): Group[] {
  const listed = byNow(
    groups.filter((g) => g.onDevice !== false && g.peekEligible),
    groupNow,
  );
  return [
    ...listed.filter((g) => g.peekEligible?.ok),
    ...listed.filter((g) => !g.peekEligible?.ok),
  ];
}
/** One group's peek in the chooser, in words. */
export function groupPeekState(
  g: Group,
  activePeeks: ActivePeek[] = [],
  now = new Date(),
  /** `downtimeUntilText`: said instead of the host's own downtime reason. */
  downtime: string | null = null,
):
  | { kind: "available"; text: string }
  | { kind: "running" | "waiting" | "unavailable"; text: string } {
  const running = activePeeks.find(
    (a) => a.groupID === g.id && Date.parse(a.endsAt) > now.getTime(),
  );
  if (running?.opening) return { kind: "running", text: "Opening…" };
  if (running) {
    const left = peekMinutesLeft(running.endsAt, now);
    return {
      kind: "running",
      text: `${running.bonus ? "Bonus peek" : "Peeking"} · ${left ? `${left} min left` : "ending now"}`,
    };
  }
  if (g.peekEligible?.ok) return { kind: "available", text: "Peek available" };
  if (g.peekAvailableAt && Date.parse(g.peekAvailableAt) > now.getTime()) {
    const next = `Next peek ${moment(g.peekAvailableAt, now, true)}`;
    const reason = g.peekEligible?.reason;
    // No regular peek starts in downtime, so a time before its end is untrue.
    if (reason && /^Peek downtime/.test(reason))
      return { kind: "unavailable", text: downtime ?? reason };
    // The host's reason already says when; otherwise add it.
    return {
      kind: "waiting",
      text: reason && !/^Next peek/.test(reason) ? `${reason} ${next}` : next,
    };
  }
  return {
    kind: "unavailable",
    text: g.peekEligible?.reason ?? "Cannot be peeked at now",
  };
}
/** "Social stops blocking on this iPhone until 6:38 PM. …" */
export function peekSummary({
  name,
  minutes,
  intervalHours,
  platform,
  now = new Date(),
}: {
  name: string;
  minutes: number;
  intervalHours: number;
  platform: Snapshot["platform"];
  now?: Date;
}): string {
  const ends = new Date(now.getTime() + minutes * 60_000).toISOString();
  return `${name} stops blocking on this ${deviceWord(platform)} until ${moment(ends, now)}, then blocking comes back on its own. Its next peek is ${peekHoursText(intervalHours)} after this one starts.`;
}
/** Whole minutes left, rounded up; 0 once it is over. */
export function peekMinutesLeft(endsAt: string, now = new Date()): number {
  const ms = Date.parse(endsAt) - now.getTime();
  return ms > 0 ? Math.ceil(ms / 60_000) : 0;
}
/** The running peeks still open at `now`, soonest end first. */
export function runningPeeks(peek: Peek, now = new Date()): ActivePeek[] {
  return (peek.activePeeks ?? [])
    .filter((a) => Date.parse(a.endsAt) > now.getTime())
    .sort((a, b) => Date.parse(a.endsAt) - Date.parse(b.endsAt));
}
/**
 * The running peeks' banner: "Peek · Social · 6 min left" for one,
 * "Peeks · Social 6 min, News 3 min" for several. One the host has not seen
 * open yet reads "Opening Social…", never a countdown.
 */
export function activePeekText(
  peek: Peek,
  groups: Pick<Group, "id" | "name">[],
  now = new Date(),
): string | null {
  const running = runningPeeks(peek, now);
  if (!running.length) return null;
  const name = (id: string) =>
    groups.find((g) => g.id === id)?.name ?? "A group";
  if (running.length === 1) {
    if (running[0].opening) return `Opening ${name(running[0].groupID)}…`;
    const left = peekMinutesLeft(running[0].endsAt, now);
    return `${running[0].bonus ? "Bonus peek" : "Peek"} · ${name(running[0].groupID)} · ${left ? `${left} min left` : "ending now"}`;
  }
  // Longest left first, so the one with most time leads.
  const parts = [...running]
    .reverse()
    .map(
      (a) =>
        a.opening
          ? `${name(a.groupID)} opening…`
          : `${name(a.groupID)} ${peekMinutesLeft(a.endsAt, now)} min${a.bonus ? " (bonus)" : ""}`,
    );
  return `Peeks · ${parts.join(", ")}`;
}
/** The banner's second line: when they end. */
export function activePeekEndText(peek: Peek, now = new Date()): string | null {
  const running = runningPeeks(peek, now);
  if (!running.length) return null;
  if (running.every((a) => a.opening)) return "Not open yet on this device.";
  const last = running[running.length - 1];
  return running.length === 1
    ? `Ends on its own ${moment(last.endsAt, now, true)}. Other devices keep blocking.`
    : `Each ends on its own, the last ${moment(last.endsAt, now, true)}. Other devices keep blocking.`;
}
/** "Changes to 10 min every 6 h on Sat 3:10 PM", or null with nothing waiting. */
export function peekPendingText(peek: Peek, now = new Date()): string | null {
  const p = peek.pending;
  return p
    ? `Changes to ${p.minutes} min every ${p.intervalHours} h ${dayPhrase(p.effectiveAt, now)}`
    : null;
}
/** Every value the settings offer: 1–30 minutes, 1–24 hours. */
const range = ([min, max]: number[]) =>
  Array.from({ length: max - min + 1 }, (_, i) => min + i);
export const peekMinuteChoices = range(peekMinutesRange);
export const peekHourChoices = range(peekIntervalHoursRange);
export const bonusPenaltyDayChoices = range(bonusPenaltyDaysRange);
/** How long the host holds a longer peek, a shorter gap or a shorter-lasting bonus cost. */
export const peekLooseningDelayDays = 4;
/** The words of the confirmation shown before a peek setting becomes stricter. */
export interface PeekStricterConfirmation {
  title: string;
  /** One sentence per part that becomes stricter now. */
  stricter: string[];
  /** One sentence per part of the same request that loosens, so waits. */
  waiting: string[];
  /** "This applies now. Making it less strict again takes 4 days." */
  note: string;
}
/**
 * What a `setPeekSettings` request would make stricter at once, measured
 * against what is in force (not a waiting change), or null when nothing gets
 * stricter, so a loosening alone needs no confirmation. A request without
 * `bonusPenaltyDays` or `downtime` keeps the one last asked for, as the host
 * does. Downtime is compared by the hours it covers, not by how the windows
 * are written.
 */
export function peekStricterConfirmation(
  peek: Pick<
    Peek,
    | "minutes"
    | "intervalHours"
    | "bonusPenaltyDays"
    | "pendingBonusPenaltyDays"
  > &
    Pick<Peek, "downtime" | "pendingDowntime">,
  requested: {
    minutes: number;
    intervalHours: number;
    bonusPenaltyDays?: number;
    downtime?: PeekDowntimeWindow[];
  },
): PeekStricterConfirmation | null {
  const stricter: string[] = [];
  const waiting: string[] = [];
  const wait = peekDaysText(peekLooseningDelayDays);
  const { minutes, intervalHours } = requested;
  if (minutes < peek.minutes)
    stricter.push(`Peeks become ${minutes} min (from ${peek.minutes}).`);
  else if (minutes > peek.minutes)
    waiting.push(`Longer peeks (${minutes} min) wait ${wait}.`);
  if (intervalHours > peek.intervalHours)
    stricter.push(
      `Time between peeks becomes ${intervalHours} h (from ${peek.intervalHours} h).`,
    );
  else if (intervalHours < peek.intervalHours)
    waiting.push(`A shorter time between peeks (${intervalHours} h) waits ${wait}.`);
  const current = peek.bonusPenaltyDays;
  if (current !== undefined) {
    const days =
      requested.bonusPenaltyDays ??
      peek.pendingBonusPenaltyDays?.value ??
      current;
    if (days > current)
      stricter.push(
        `Bonus peek costs last ${peekDaysText(days)} (from ${current}).`,
      );
    else if (days < current)
      waiting.push(
        `Shorter-lasting bonus peek costs (${peekDaysText(days)}) wait ${wait}.`,
      );
  }
  // Downtime: what the request adds to the covered hours is stricter now;
  // what it uncovers waits. Without `downtime` it keeps what was last asked.
  if (peek.downtime !== undefined) {
    const windows =
      requested.downtime ?? peek.pendingDowntime?.windows ?? peek.downtime;
    const change = downtimeChange(peek.downtime, windows);
    if (change.adds)
      stricter.push(`Peek downtime adds ${downtimeText(change.added)}.`);
    if (change.removes)
      waiting.push(
        change.adds
          ? `The downtime this removes waits ${wait}.`
          : `Less peek downtime waits ${wait}.`,
      );
  }
  if (stricter.length === 0) return null;
  return {
    title: "Make peeks stricter?",
    stricter,
    waiting,
    note: `This applies now. Making it less strict again takes ${wait}.`,
  };
}
