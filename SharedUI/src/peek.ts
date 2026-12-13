import type { Group, Peek, Snapshot } from "./contract.ts";
import { peekIntervalHoursRange, peekMinutesRange } from "./contract.ts";
import { byNow, groupNow, moment } from "./presentation.ts";
import { dayPhrase, deviceWord, joinNames } from "./hall-pass.ts";
export { peekUntilText } from "./presentation.ts";

/**
 * Words for the peek screens. Like hall passes, everything here only shows
 * what the host said (availability, eligibility, the running peek); the host
 * decides and re-checks all of it when a peek is used.
 */

/** Whether a peek can be used now, and if not the host's reason. */
export function peekAvailability(peek: Peek): {
  usable: boolean;
  reason?: string;
} {
  if (!peek.unavailableReason && !peek.active && !peek.availableAt)
    return { usable: true };
  return {
    usable: false,
    reason:
      peek.unavailableReason ??
      (peek.active ? "A peek is running on this device." : undefined),
  };
}
/** The header action: "Peek · 8 min". */
export function peekButtonText(peek: Peek): string {
  return `Peek · ${peek.minutes} min`;
}
/** "Next peek at 9:40 PM", "Next peek tomorrow 7:00 AM", or null. */
export function nextPeekText(peek: Peek, now = new Date()): string | null {
  return peek.availableAt
    ? `Next peek ${moment(peek.availableAt, now, true)}`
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
/** A row's button name: "Peek at Social for 8 minutes". */
export function peekRowLabel(name: string, minutes: number): string {
  return `Peek at ${name} for ${peekMinutesText(minutes)}`;
}
/**
 * The groups a peek can pause, in the dashboard's order: only those the host
 * says yes to (blocking now, allowed, not held, not already paused here).
 */
export function peekChoices(groups: Group[]): Group[] {
  return byNow(groups, groupNow).filter((g) => g.peekEligible?.ok === true);
}
/** "Social stops blocking on this iPhone until 6:38 PM. …" */
export function peekSummary({
  names,
  minutes,
  intervalHours,
  platform,
  now = new Date(),
}: {
  names: string[];
  minutes: number;
  intervalHours: number;
  platform: Snapshot["platform"];
  now?: Date;
}): string {
  const ends = new Date(now.getTime() + minutes * 60_000).toISOString();
  const verb = names.length === 1 ? "stops" : "stop";
  return `${joinNames(names)} ${verb} blocking on this ${deviceWord(platform)} until ${moment(ends, now)}, then blocking comes back on its own. Your next peek is ${peekHoursText(intervalHours)} after this one starts.`;
}
/** Whole minutes left, rounded up; 0 once it is over. */
export function peekMinutesLeft(endsAt: string, now = new Date()): number {
  const ms = Date.parse(endsAt) - now.getTime();
  return ms > 0 ? Math.ceil(ms / 60_000) : 0;
}
/** The running peek's banner: "Peek · Social · 6 min left". */
export function activePeekText(
  peek: Peek,
  groups: Pick<Group, "id" | "name">[],
  now = new Date(),
): string | null {
  const active = peek.active;
  if (!active) return null;
  const names = active.groupIDs.map(
    (id) => groups.find((g) => g.id === id)?.name,
  );
  const known = names.filter((n): n is string => !!n);
  const unknown = names.length - known.length;
  if (unknown)
    known.push(
      known.length
        ? `${unknown} more`
        : `${unknown} ${unknown === 1 ? "group" : "groups"}`,
    );
  const left = peekMinutesLeft(active.endsAt, now);
  return `Peek · ${known.join(", ")} · ${left ? `${left} min left` : "ending now"}`;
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
