import type { Peek, PeekDowntimeWindow } from "./contract.ts";
import { peekDowntimePassageWords } from "./contract.ts";
import { moment } from "./presentation.ts";
import { dayPhrase } from "./hall-pass.ts";

/**
 * Words and arithmetic for peek downtime: hours in which no regular peek can
 * start. Display only: the host decides whether downtime is in force, what a
 * change tightens and what waits. The coverage helpers exist so the
 * "Make peeks stricter?" confirmation can say what a request adds.
 */

const DAY = 1440;
const WEEK = 7 * DAY;

/** How many minutes a window lasts: an end at or before its start crosses midnight; equal is 24 hours. */
export function downtimeWindowLength(w: Pick<PeekDowntimeWindow, "start" | "end">) {
  return w.end > w.start ? w.end - w.start : w.end + DAY - w.start;
}
/** Each minute of the week (Sunday 00:00 = 0) the windows cover. */
export function downtimeCoverage(windows: PeekDowntimeWindow[]): Uint8Array {
  const covered = new Uint8Array(WEEK);
  for (const w of windows) {
    const length = downtimeWindowLength(w);
    for (const day of w.days) {
      if (!Number.isInteger(day) || day < 1 || day > 7) continue;
      const from = (day - 1) * DAY + w.start;
      for (let i = 0; i < length; i++) covered[(from + i) % WEEK] = 1;
    }
  }
  return covered;
}
/** How many covered minutes of `a` are not covered by `b`. */
function minutesOutside(a: Uint8Array, b: Uint8Array): number {
  let n = 0;
  for (let i = 0; i < WEEK; i++) if (a[i] && !b[i]) n++;
  return n;
}
/** True when `a` covers every minute `b` covers. */
export function downtimeCovers(
  a: PeekDowntimeWindow[],
  b: PeekDowntimeWindow[],
): boolean {
  return minutesOutside(downtimeCoverage(b), downtimeCoverage(a)) === 0;
}
/**
 * What moving from `current` to `requested` does: `adds` covers time that was
 * open (stricter, applies at once), `removes` uncovers time (looser, waits).
 * Both can be true. `added` lists the requested windows that add anything.
 */
export function downtimeChange(
  current: PeekDowntimeWindow[],
  requested: PeekDowntimeWindow[],
): { adds: boolean; removes: boolean; added: PeekDowntimeWindow[] } {
  const now = downtimeCoverage(current);
  const next = downtimeCoverage(requested);
  return {
    adds: minutesOutside(next, now) > 0,
    removes: minutesOutside(now, next) > 0,
    added: requested.filter(
      (w) => minutesOutside(downtimeCoverage([w]), now) > 0,
    ),
  };
}
/** True when the minute of the week `now` falls in (device-local time) is covered. */
export function inDowntime(windows: PeekDowntimeWindow[], now = new Date()) {
  const minute = now.getDay() * DAY + now.getHours() * 60 + now.getMinutes();
  return downtimeCoverage(windows)[minute] === 1;
}
/**
 * When the downtime covering `now` ends (the fixture's reading; a real host
 * sends its own), or null outside downtime. Seven days out when the whole
 * week is covered.
 */
export function downtimeEnd(
  windows: PeekDowntimeWindow[],
  now = new Date(),
): Date | null {
  const covered = downtimeCoverage(windows);
  const minute = now.getDay() * DAY + now.getHours() * 60 + now.getMinutes();
  if (!covered[minute]) return null;
  let run = 0;
  while (run < WEEK && covered[(minute + run) % WEEK]) run++;
  const start = new Date(now);
  start.setSeconds(0, 0);
  return new Date(start.getTime() + run * 60_000);
}

const dayNames = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"];
/** "Every day", "Mon–Fri", "Sat, Sun", "Mon, Wed, Fri". */
export function downtimeDaysText(days: number[]): string {
  const sorted = [...new Set(days)]
    .filter((d) => d >= 1 && d <= 7)
    .sort((a, b) => a - b);
  if (sorted.length === 0) return "No days";
  if (sorted.length === 7) return "Every day";
  // Weekends read Sat, Sun; a run of three or more reads as a range.
  if (sorted.length === 2 && sorted[0] === 1 && sorted[1] === 7)
    return "Sat, Sun";
  const consecutive = sorted.every((d, i) => i === 0 || d === sorted[i - 1] + 1);
  if (consecutive && sorted.length >= 3)
    return `${dayNames[sorted[0] - 1]}–${dayNames[sorted[sorted.length - 1] - 1]}`;
  return sorted.map((d) => dayNames[d - 1]).join(", ");
}
/** "10:00 PM" in the reader's own clock style. */
export function downtimeTimeText(minutes: number): string {
  return new Date(2001, 0, 1, 0, minutes).toLocaleTimeString([], {
    hour: "numeric",
    minute: "2-digit",
  });
}
/** "Mon–Fri 10:00 PM–7:00 AM (next day)", "Every day, all day". */
export function downtimeWindowText(w: PeekDowntimeWindow): string {
  const days = downtimeDaysText(w.days);
  if (w.start === w.end)
    return w.start === 0
      ? `${days}, all day`
      : `${days} ${downtimeTimeText(w.start)} for 24 hours`;
  const range = `${downtimeTimeText(w.start)}–${downtimeTimeText(w.end)}`;
  return `${days} ${range}${w.end < w.start ? " (next day)" : ""}`;
}
/** Every window, "; " between them, or "none". */
export function downtimeText(windows: PeekDowntimeWindow[]): string {
  return windows.length ? windows.map(downtimeWindowText).join("; ") : "none";
}
/** The note under a window's time pickers: "Ends the next day.", "24 hours." or "". */
export function downtimeWindowNote(w: PeekDowntimeWindow): string {
  if (!w.days.length) return "Choose at least one day.";
  if (w.start === w.end) return "24 hours.";
  return w.end < w.start ? "Ends the next day." : "";
}
/** The dashboard's note: "Peek downtime until 7:00 AM", "Peek downtime all week", or null outside it. */
export function downtimeUntilText(
  peek: Pick<Peek, "inDowntimeUntil">,
  now = new Date(),
): string | null {
  if (!peek.inDowntimeUntil) return null;
  const left = Date.parse(peek.inDowntimeUntil) - now.getTime();
  if (left <= 0) return null;
  // The host counts at most a week ahead, which means it never ends.
  if (left > 7 * 86_400_000 - 5 * 60_000) return "Peek downtime all week";
  return `Peek downtime until ${moment(peek.inDowntimeUntil, now)}`;
}
/** "Peek downtime changes to Mon–Fri 10:00 PM–6:00 AM (next day) on Sat 3:10 PM", or null. */
export function downtimePendingText(
  peek: Pick<Peek, "pendingDowntime">,
  now = new Date(),
): string | null {
  const p = peek.pendingDowntime;
  return p
    ? `Peek downtime changes to ${downtimeText(p.windows)} ${dayPhrase(p.effectiveAt, now)}`
    : null;
}
/** Before a bonus peek during downtime: "Peek downtime: you will type a 20-word passage first." */
export function bonusPassageText(words = peekDowntimePassageWords): string {
  return `Peek downtime: you will type a ${words}-word passage first.`;
}
/** What "Add window" starts from: every night, 10 PM to 7 AM. */
export const newDowntimeWindow: PeekDowntimeWindow = {
  days: [1, 2, 3, 4, 5, 6, 7],
  start: 22 * 60,
  end: 7 * 60,
};
/** Why these windows cannot be saved as they are, or "". */
export function downtimeProblem(windows: PeekDowntimeWindow[]): string {
  if (windows.some((w) => !w.days.length))
    return "Each window needs at least one day.";
  return "";
}
