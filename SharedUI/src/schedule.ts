/**
 * Weekly schedule editing, as pure functions over `schedule.slots`.
 *
 * A slot is one weekly window: `weekdays` (Sunday=1 … Saturday=7), a start
 * (0–1439) and an end (0–1440) in local minutes. An end at or before the start
 * runs overnight into the following day; an end equal to the start is a full
 * 24 hours. Two editors share this data: the painted grid (30-minute cells,
 * for a mouse) and the list of time ranges (exact minutes, for a phone).
 * Native hosts own evaluation, DST and enforcement; this only edits.
 */
import type { Slot } from "./contract.ts";
import { days, daySegments } from "./presentation.ts";

export const STEP = 30;
export const ROWS = 1440 / STEP;
export const cellKey = (weekday: number, row: number) => `${weekday}:${row}`;

const newID = () => crypto.randomUUID();

/** Painted cells for display. A cell is painted when its midpoint is covered. */
export function cellsFrom(slots: Slot[]): Set<string> {
  const cells = new Set<string>();
  for (const d of days) {
    for (const [s, e] of daySegments(slots, d.id)) {
      for (let r = 0; r < ROWS; r++) {
        const mid = r * STEP + STEP / 2;
        if (mid >= s && mid < e) cells.add(cellKey(d.id, r));
      }
    }
  }
  return cells;
}
/** Contiguous runs per day, then identical runs share one window across weekdays. */
export function slotsFrom(cells: Set<string>): Slot[] {
  const runs = new Map<string, number[]>();
  for (const d of days) {
    let start = -1;
    for (let r = 0; r <= ROWS; r++) {
      const on = r < ROWS && cells.has(cellKey(d.id, r));
      if (on && start < 0) start = r;
      if (!on && start >= 0) {
        const id = `${start * STEP}-${r * STEP}`;
        runs.set(id, [...(runs.get(id) ?? []), d.id]);
        start = -1;
      }
    }
  }
  return [...runs.entries()].map(([id, weekdays]) => {
    const [s, e] = id.split("-").map(Number);
    return { id: newID(), weekdays, startMinutes: s, endMinutes: e };
  });
}
/** Exact (minute-precision) complement, so switching meaning never rounds. */
export function invert(slots: Slot[]): Slot[] {
  const out: Slot[] = [];
  for (const d of days) {
    const segs = daySegments(slots, d.id).sort((a, b) => a[0] - b[0]);
    let cursor = 0;
    for (const [s, e] of segs) {
      if (s > cursor)
        out.push({
          id: newID(),
          weekdays: [d.id],
          startMinutes: cursor,
          endMinutes: s,
        });
      cursor = Math.max(cursor, e);
    }
    if (cursor < 1440)
      out.push({
        id: newID(),
        weekdays: [d.id],
        startMinutes: cursor,
        endMinutes: 1440,
      });
  }
  return mergeRanges(out);
}
/** One day's segments with overlaps and touching ends joined, in order. */
export function joinSegments(segments: [number, number][]): [number, number][] {
  const out: [number, number][] = [];
  for (const [s, e] of [...segments].sort((a, b) => a[0] - b[0])) {
    const last = out[out.length - 1];
    if (last && s <= last[1]) last[1] = Math.max(last[1], e);
    else out.push([s, e]);
  }
  return out;
}
/**
 * Minutes a week the slots cover, each minute once: overlapping ranges (two
 * slots that share an hour, an overnight tail over a morning range) are not
 * counted twice, so the total never passes a whole week.
 */
export function weeklyMinutes(slots: Slot[]): number {
  return days.reduce(
    (sum, d) =>
      sum +
      joinSegments(daySegments(slots, d.id)).reduce((n, [s, e]) => n + e - s, 0),
    0,
  );
}

/** One row of the range list: a window shared by one or more weekdays. */
export interface TimeRange {
  /** The id of the slot it is saved as. */
  id: string;
  /** Monday first, each day once. */
  weekdays: number[];
  startMinutes: number;
  endMinutes: number;
}
const dayOrder = (d: number) => days.findIndex((v) => v.id === d);
const sortDays = (weekdays: number[]) =>
  [...new Set(weekdays)]
    .filter((d) => dayOrder(d) >= 0)
    .sort((a, b) => dayOrder(a) - dayOrder(b));
/**
 * A midnight end is the end of the day, written the same way every time. That
 * includes the all-day range: 0–0 and 0–1440 both cover the whole day, and
 * are both written 0–1440 so they merge as one.
 */
const normalEnd = (_start: number, end: number) => (end === 0 ? 1440 : end);

/**
 * The saved slots as a list of ranges: slots with the same start and end
 * become one range across their weekdays, in Monday-first order, sorted by
 * first day and then start time. A slot that ends at midnight is the same as
 * one that ends at 24:00, and reads as one.
 */
export function mergeRanges(slots: Slot[]): TimeRange[] {
  const byTimes = new Map<string, TimeRange>();
  for (const s of slots) {
    const end = normalEnd(s.startMinutes, s.endMinutes);
    const k = `${s.startMinutes}-${end}`;
    const found = byTimes.get(k);
    if (found) found.weekdays = sortDays([...found.weekdays, ...s.weekdays]);
    else
      byTimes.set(k, {
        id: s.id,
        weekdays: sortDays(s.weekdays),
        startMinutes: s.startMinutes,
        endMinutes: end,
      });
  }
  return [...byTimes.values()].sort(
    (a, b) =>
      dayOrder(a.weekdays[0] ?? 0) - dayOrder(b.weekdays[0] ?? 0) ||
      a.startMinutes - b.startMinutes ||
      a.endMinutes - b.endMinutes,
  );
}
/** Replaces one range (matched by id) and merges again; `null` removes it. */
export function updateRange(
  slots: Slot[],
  id: string,
  next: Omit<TimeRange, "id"> | null,
): Slot[] {
  const ranges = mergeRanges(slots).filter((r) => r.id !== id);
  if (next)
    ranges.push({
      ...next,
      id,
      weekdays: sortDays(next.weekdays),
      endMinutes: normalEnd(next.startMinutes, next.endMinutes),
    });
  return mergeRanges(ranges);
}
/** Runs over the Monday-first week. */
function dayRuns(weekdays: number[]): number[][] {
  const runs: number[][] = [];
  for (const d of sortDays(weekdays)) {
    const last = runs[runs.length - 1];
    if (last && dayOrder(d) === dayOrder(last[last.length - 1]) + 1)
      last.push(d);
    else runs.push([d]);
  }
  return runs;
}
/** "Every day", "Weekdays", "Weekends", "Mon–Wed, Sat" or "No days". */
export function daysText(weekdays: number[]): string {
  const sorted = sortDays(weekdays);
  const name = (d: number) => days.find((v) => v.id === d)!.name;
  if (!sorted.length) return "No days";
  if (sorted.length === 7) return "Every day";
  if (sorted.join() === "2,3,4,5,6") return "Weekdays";
  if (sorted.join() === "7,1") return "Weekends";
  return dayRuns(sorted)
    .map((run) =>
      run.length >= 3
        ? `${name(run[0])}–${name(run[run.length - 1])}`
        : run.map(name).join(", "),
    )
    .join(", ");
}
/** "9:00 AM" (or "09:00"), as this device writes the time of day. */
export function clockText(minutes: number): string {
  const m = minutes % 1440;
  return new Date(2000, 0, 1, Math.floor(m / 60), m % 60).toLocaleTimeString(
    [],
    { hour: "numeric", minute: "2-digit" },
  );
}
/** True when the range ends on the following day. */
export const overnight = (r: Pick<TimeRange, "startMinutes" | "endMinutes">) =>
  r.endMinutes <= r.startMinutes &&
  !(r.startMinutes === 0 && r.endMinutes === 0);
/**
 * "Weekdays 9:00 AM – 5:00 PM", "Every day 9:00 PM – 7:00 AM next day",
 * "Weekends all day". `clock` formats a time of day (injectable for tests).
 */
export function rangeText(
  r: Omit<TimeRange, "id">,
  clock: (minutes: number) => string = clockText,
): string {
  const when = daysText(r.weekdays);
  const end = normalEnd(r.startMinutes, r.endMinutes);
  if (r.startMinutes === 0 && end === 1440) return `${when} all day`;
  return `${when} ${clock(r.startMinutes)} – ${clock(end)}${overnight({ startMinutes: r.startMinutes, endMinutes: end }) ? " next day" : ""}`;
}

/** "HH:MM" for a time input. The end of the day is "00:00". */
export function timeInput(minutes: number): string {
  const m = minutes % 1440;
  return `${String(Math.floor(m / 60)).padStart(2, "0")}:${String(m % 60).padStart(2, "0")}`;
}
/** Minutes from a time input's value, or null when it is empty or not a time. */
export function fromTimeInput(value: string): number | null {
  const m = /^(\d{2}):(\d{2})(?::\d{2}(?:\.\d+)?)?$/.exec(value);
  if (!m) return null;
  const h = Number(m[1]),
    min = Number(m[2]);
  return h < 24 && min < 60 ? h * 60 + min : null;
}
