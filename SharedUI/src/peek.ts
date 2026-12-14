import type { ActivePeek, Group, Peek, Snapshot } from "./contract.ts";
import { peekIntervalHoursRange, peekMinutesRange } from "./contract.ts";
import { byNow, groupNow, moment } from "./presentation.ts";
import { dayPhrase, deviceWord } from "./hall-pass.ts";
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
 * The header action's summary: "2 peeks available", else "Next peek at
 * 9:40 PM", else the host's device-wide reason, else "No peeks available".
 */
export function peekHeaderText(peek: Peek, now = new Date()): string {
  if (peek.availableCount > 0) return peeksAvailableText(peek.availableCount);
  return (
    nextPeekText(peek, now) ?? peek.unavailableReason ?? "No peeks available"
  );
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
export function peekRuleText(peek: Pick<Peek, "minutes" | "intervalHours">) {
  return `Each group has its own peek: ${peekMinutesText(peek.minutes)}, once every ${peekHoursText(peek.intervalHours)}. Peeking one group never uses another's.`;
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
):
  | { kind: "available"; text: string }
  | { kind: "running" | "waiting" | "unavailable"; text: string } {
  const running = activePeeks.find(
    (a) => a.groupID === g.id && Date.parse(a.endsAt) > now.getTime(),
  );
  if (running) {
    const left = peekMinutesLeft(running.endsAt, now);
    return {
      kind: "running",
      text: `Peeking · ${left ? `${left} min left` : "ending now"}`,
    };
  }
  if (g.peekEligible?.ok) return { kind: "available", text: "Peek available" };
  if (g.peekAvailableAt && Date.parse(g.peekAvailableAt) > now.getTime()) {
    const next = `Next peek ${moment(g.peekAvailableAt, now, true)}`;
    const reason = g.peekEligible?.reason;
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
 * "Peeks · Social 6 min, News 3 min" for several.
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
    const left = peekMinutesLeft(running[0].endsAt, now);
    return `Peek · ${name(running[0].groupID)} · ${left ? `${left} min left` : "ending now"}`;
  }
  // Longest left first, so the one with most time leads.
  const parts = [...running]
    .reverse()
    .map((a) => `${name(a.groupID)} ${peekMinutesLeft(a.endsAt, now)} min`);
  return `Peeks · ${parts.join(", ")}`;
}
/** The banner's second line: when they end. */
export function activePeekEndText(peek: Peek, now = new Date()): string | null {
  const running = runningPeeks(peek, now);
  if (!running.length) return null;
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
