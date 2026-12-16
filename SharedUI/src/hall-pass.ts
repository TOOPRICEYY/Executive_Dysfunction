import type { Group, HallPass, Snapshot } from "./contract.ts";
import { hallPassMinimumReason, hallPassReasonLength } from "./contract.ts";
import { byNow, groupNow, moment } from "./presentation.ts";
export { hallPassUntilText } from "./presentation.ts";

/**
 * Words for the hall-pass screens. Everything here only displays what the
 * host said (passes left, eligibility, the running pass); the host decides
 * and re-checks all of it when a pass is used.
 */

/** What this device is called in a sentence: "on this iPhone". */
export function deviceWord(platform: Snapshot["platform"]): string {
  return { ios: "iPhone", macos: "Mac", windows: "PC", preview: "device" }[
    platform
  ];
}
/** "A", "A and B", "A, B and C". */
export function joinNames(names: string[]): string {
  if (names.length <= 1) return names[0] ?? "";
  return `${names.slice(0, -1).join(", ")} and ${names[names.length - 1]}`;
}
/** "30 min", "1 hour", "2 hours", "1 hour 30 min". */
export function hallPassDurationText(minutes: number): string {
  const h = Math.floor(minutes / 60),
    m = minutes % 60;
  const hours = h ? `${h} ${h === 1 ? "hour" : "hours"}` : "";
  if (!m) return hours || "0 min";
  return hours ? `${hours} ${m} min` : `${m} min`;
}
/** The live counter under the explanation: "12 / 20 characters minimum". */
export function reasonCounter(
  text: string,
  minimum = hallPassMinimumReason,
): { text: string; ok: boolean } {
  const n = hallPassReasonLength(text);
  return n >= minimum
    ? { text: `${n} characters · long enough`, ok: true }
    : { text: `${n} / ${minimum} characters minimum`, ok: false };
}
/** Whether a pass can be used now, and if not the host's reason (or a plain fallback). */
export function hallPassAvailability(hp: HallPass): {
  usable: boolean;
  reason?: string;
} {
  if (!hp.unavailableReason && !hp.active && hp.left > 0)
    return { usable: true };
  return {
    usable: false,
    reason:
      hp.unavailableReason ??
      (hp.active
        ? "A hall pass is already running on this device."
        : hp.perWeek === 0
          ? "Hall passes are set to 0 a week."
          : "No hall passes left right now."),
  };
}
/** The header action: "Hall pass · 2 left". */
export function hallPassButtonText(hp: HallPass): string {
  return `Hall pass · ${hp.left} left`;
}
/** "at 6:30 PM", "tomorrow 9:00 AM", "on Sat 3:10 PM", "on Dec 20, 3:10 PM". */
export function dayPhrase(iso: string, now = new Date()): string {
  const text = moment(iso, now, true);
  return text.startsWith("at ") || text.startsWith("tomorrow ")
    ? text
    : `on ${text}`;
}
/** "Next back Sat 3:10 PM", or null when every pass is here. */
export function nextBackText(hp: HallPass, now = new Date()): string | null {
  return hp.nextBackAt && hp.left < hp.perWeek
    ? `Next back ${moment(hp.nextBackAt, now)}`
    : null;
}
/** "Goes up to 3 on Dec 20, 3:10 PM", or null with no raise waiting. */
export function pendingPerWeekText(
  hp: HallPass,
  now = new Date(),
): string | null {
  const p = hp.pendingPerWeek;
  return p ? `Goes up to ${p.value} ${dayPhrase(p.effectiveAt, now)}` : null;
}
/** One checklist entry: the group, and whether the host lets a pass pause it. */
export interface HallPassChoice {
  group: Group;
  disabled: boolean;
  /** The host's reason when disabled. */
  reason?: string;
}
/**
 * The dialog's checklist: groups blocking now first (the order the dashboard
 * uses), with the host's verdict on each. A group the host has not judged is
 * left choosable; the host checks every group again when the pass is used.
 */
export function hallPassChoices(groups: Group[]): HallPassChoice[] {
  return byNow(groups, groupNow).map((group) =>
    group.hallPassEligible?.ok === false
      ? {
          group,
          disabled: true,
          reason:
            group.hallPassEligible.reason ??
            "A hall pass cannot pause this group.",
        }
      : { group, disabled: false },
  );
}
/** What using one pass spends, said plainly. */
function spendText(hp: Pick<HallPass, "left" | "perWeek">): string {
  if (hp.left <= 1) return "Uses your last hall pass this week.";
  if (hp.left >= hp.perWeek)
    return `Uses 1 of your ${hp.perWeek} hall passes this week.`;
  return `Uses 1 of the ${hp.left} hall passes you have left this week.`;
}
/**
 * The sentence shown before confirming: "Uses 1 of your 2 hall passes this
 * week. Social and News stop blocking on this iPhone until 6:30 PM. Your
 * other devices keep blocking."
 */
export function hallPassSummary({
  hallPass,
  names,
  platform,
  minutes,
  now = new Date(),
}: {
  hallPass: Pick<HallPass, "left" | "perWeek">;
  names: string[];
  platform: Snapshot["platform"];
  minutes: number;
  now?: Date;
}): string {
  const ends = new Date(now.getTime() + minutes * 60_000).toISOString();
  const verb = names.length === 1 ? "stops" : "stop";
  return `${spendText(hallPass)} ${joinNames(names)} ${verb} blocking on this ${deviceWord(platform)} until ${moment(ends, now)}. Your other devices keep blocking.`;
}
/** The running pass's banner: "Hall pass · Social, News · until 6:30 PM". */
export function activeHallPassText(
  hp: HallPass,
  groups: Pick<Group, "id" | "name">[],
  now = new Date(),
): string | null {
  const active = hp.active;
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
  if (active.opening) return `Hall pass · Opening ${known.join(", ")}…`;
  return `Hall pass · ${known.join(", ")} · until ${moment(active.endsAt, now)}`;
}
