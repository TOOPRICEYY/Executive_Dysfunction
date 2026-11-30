import { test } from "node:test";
import assert from "node:assert/strict";
import type { Slot } from "../src/contract.ts";
import { daySegments } from "../src/presentation.ts";
import {
  cellsFrom,
  daysText,
  fromTimeInput,
  invert,
  mergeRanges,
  overnight,
  rangeText,
  slotsFrom,
  timeInput,
  updateRange,
  weeklyMinutes,
} from "../src/schedule.ts";
import { isGroup } from "../src/contract.ts";
import { previewSnapshot } from "../src/preview.ts";

const slot = (
  weekdays: number[],
  startMinutes: number,
  endMinutes: number,
  id = `${weekdays.join("")}-${startMinutes}-${endMinutes}`,
): Slot => ({ id, weekdays, startMinutes, endMinutes });
/** 24-hour clock, so the expectations do not depend on the machine's locale. */
const h24 = (m: number) =>
  `${String(Math.floor((m % 1440) / 60)).padStart(2, "0")}:${String(m % 60).padStart(2, "0")}`;
/** What a set of slots blocks, minute by minute, per weekday. */
const minutesCovered = (slots: Slot[]) =>
  [1, 2, 3, 4, 5, 6, 7].map((d) => {
    const on = new Array(1440).fill(false);
    for (const [s, e] of daySegments(slots, d))
      for (let m = s; m < e; m++) on[m] = true;
    return on.map((v) => (v ? "1" : "0")).join("");
  });

test("identical times on different days become one range, Monday first", () => {
  const ranges = mergeRanges([
    slot([2], 540, 1020, "a"),
    slot([4, 3], 540, 1020, "b"),
    slot([6, 5], 540, 1020, "c"),
    slot([1], 600, 660, "d"),
  ]);
  assert.equal(ranges.length, 2);
  assert.deepEqual(ranges[0], {
    id: "a",
    weekdays: [2, 3, 4, 5, 6],
    startMinutes: 540,
    endMinutes: 1020,
  });
  assert.deepEqual(ranges[1].weekdays, [1]);
  assert.equal(rangeText(ranges[0], h24), "Weekdays 09:00 – 17:00");
  assert.equal(rangeText(ranges[1], h24), "Sun 10:00 – 11:00");
});

test("merging never changes what is blocked", () => {
  const slots = [
    slot([2, 3], 540, 1020),
    slot([3, 4], 540, 1020),
    slot([1, 7], 1260, 420),
    slot([5], 0, 1440),
    slot([6], 1200, 0),
  ];
  assert.deepEqual(minutesCovered(mergeRanges(slots)), minutesCovered(slots));
});

test("days read the way people say them", () => {
  assert.equal(daysText([1, 2, 3, 4, 5, 6, 7]), "Every day");
  assert.equal(daysText([6, 2, 3, 4, 5]), "Weekdays");
  assert.equal(daysText([1, 7]), "Weekends");
  assert.equal(daysText([2, 3, 4, 7]), "Mon–Wed, Sat");
  assert.equal(daysText([2, 4]), "Mon, Wed");
  assert.equal(daysText([1, 2]), "Mon, Sun");
  assert.equal(daysText([]), "No days");
  assert.equal(daysText([2, 2, 3]), "Mon, Tue");
});

test("overnight, full-day and midnight ranges are worded honestly", () => {
  assert.equal(
    rangeText(slot([1, 2, 3, 4, 5, 6, 7], 1260, 420), h24),
    "Every day 21:00 – 07:00 next day",
  );
  assert.equal(rangeText(slot([7, 1], 0, 1440), h24), "Weekends all day");
  assert.equal(rangeText(slot([7, 1], 0, 0), h24), "Weekends all day");
  // A midnight end is the end of the same day, not overnight.
  assert.equal(rangeText(slot([2], 1200, 0), h24), "Mon 20:00 – 00:00");
  assert.equal(overnight({ startMinutes: 1200, endMinutes: 1440 }), false);
  assert.equal(overnight({ startMinutes: 1260, endMinutes: 420 }), true);
  // Equal start and end: a whole day from that time.
  assert.equal(
    rangeText(slot([2], 540, 540), h24),
    "Mon 09:00 – 09:00 next day",
  );
});

test("a midnight end is saved as 1440 and reads as the same range", () => {
  const ranges = mergeRanges([
    slot([2], 1200, 0, "a"),
    slot([3], 1200, 1440, "b"),
  ]);
  assert.equal(ranges.length, 1);
  assert.deepEqual(ranges[0].weekdays, [2, 3]);
  assert.equal(ranges[0].endMinutes, 1440);
});

test("edit, add and remove keep every slot inside the contract's bounds", () => {
  let slots: Slot[] = [slot([2, 3, 4, 5, 6], 540, 1020, "work")];
  // Adding is an update under a new id; identical times join the same row.
  slots = updateRange(slots, "new", {
    weekdays: [2],
    startMinutes: 540,
    endMinutes: 1020,
  });
  assert.equal(mergeRanges(slots).length, 1);
  slots = updateRange(slots, "work", {
    weekdays: [2, 3, 4, 5, 6],
    startMinutes: 540,
    endMinutes: 1020,
  });
  slots = [...slots, slot([7, 1], 1320, 360, "late")];
  // Overnight edit.
  slots = updateRange(slots, "late", {
    weekdays: [1, 7, 6],
    startMinutes: 1290,
    endMinutes: 420,
  });
  const late = mergeRanges(slots).find((r) => r.id === "late")!;
  assert.deepEqual(late.weekdays, [6, 7, 1]);
  assert.equal(rangeText(late, h24), "Fri–Sun 21:30 – 07:00 next day");
  // Two ranges edited to the same times become one.
  slots = updateRange(slots, "late", {
    weekdays: [7],
    startMinutes: 540,
    endMinutes: 1020,
  });
  assert.equal(mergeRanges(slots).length, 1);
  assert.deepEqual(mergeRanges(slots)[0].weekdays, [2, 3, 4, 5, 6, 7]);
  // Remove.
  slots = updateRange(slots, mergeRanges(slots)[0].id, null);
  assert.deepEqual(slots, []);
  // Whatever the edits, the group still passes strict validation.
  const g = previewSnapshot().groups[0];
  g.schedule.slots = updateRange(
    [slot([1], 1200, 0, "x"), slot([2], 0, 1440, "y")],
    "x",
    { weekdays: [1], startMinutes: 1439, endMinutes: 0 },
  );
  assert.ok(isGroup(g));
  for (const s of g.schedule.slots) {
    assert.ok(s.startMinutes >= 0 && s.startMinutes <= 1439);
    assert.ok(s.endMinutes >= 0 && s.endMinutes <= 1440);
    assert.ok(s.weekdays.every((d) => d >= 1 && d <= 7));
  }
});

test("time inputs round-trip, and the end of the day is 00:00", () => {
  assert.equal(timeInput(0), "00:00");
  assert.equal(timeInput(1440), "00:00");
  assert.equal(timeInput(545), "09:05");
  assert.equal(fromTimeInput("09:05"), 545);
  assert.equal(fromTimeInput("23:59"), 1439);
  assert.equal(fromTimeInput("09:05:00"), 545);
  assert.equal(fromTimeInput(""), null);
  assert.equal(fromTimeInput("24:00"), null);
  assert.equal(fromTimeInput("9:5"), null);
});

test("the painter's cells and the exact complement keep their meaning", () => {
  const slots = [slot([2, 3], 540, 1020), slot([1], 1260, 420)];
  // Cells round-trip exactly for 30-minute windows.
  assert.deepEqual(
    minutesCovered(slotsFrom(cellsFrom(slots))),
    minutesCovered(slots),
  );
  // The complement covers exactly the other minutes, and twice is the original.
  const inverse = invert(slots);
  const a = minutesCovered(slots),
    b = minutesCovered(inverse);
  for (let d = 0; d < 7; d++)
    for (let m = 0; m < 1440; m++) assert.notEqual(a[d][m], b[d][m]);
  assert.deepEqual(minutesCovered(invert(inverse)), a);
  assert.equal(weeklyMinutes(slots) + weeklyMinutes(inverse), 7 * 1440);
});
