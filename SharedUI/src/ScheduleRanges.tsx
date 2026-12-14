import { useEffect, useState } from "react";
import type { Slot } from "./contract.ts";
import { days } from "./presentation.ts";
import {
  fromTimeInput,
  mergeRanges,
  overnight,
  rangeText,
  timeInput,
  updateRange,
  type TimeRange,
} from "./schedule.ts";

/**
 * The schedule as a list of time ranges ("Weekdays 9:00 AM – 5:00 PM"), each
 * with edit and remove, and native time inputs. The phone's schedule editor,
 * and the exact-minutes editor under the painted grid on a wide screen. Both
 * edit the same `schedule.slots`.
 */
export function ScheduleRanges({
  slots,
  mode,
  disabled,
  onChange,
  onEditing,
}: {
  slots: Slot[];
  mode: "block" | "allow";
  disabled?: boolean;
  onChange(slots: Slot[]): void;
  /** True while a range's form is open and not yet applied. */
  onEditing(editing: boolean): void;
}) {
  const ranges = mergeRanges(slots);
  const [editing, setEditing] = useState<string | null>(null);
  // The range being edited can disappear underneath its form: the painted
  // grid rewrites every slot (new ids) and "Clear all" removes them. Its form
  // goes with it, so Save is never held by a form that is no longer there.
  const gone =
    editing !== null && editing !== NEW && !ranges.some((r) => r.id === editing);
  useEffect(() => {
    if (gone) setEditing(null);
  }, [gone]);
  const open = editing !== null && !gone;
  useEffect(() => onEditing(open), [open]);
  // Collapsing "When" on a phone unmounts this list: an open form closes
  // with it and must not keep blocking Save.
  useEffect(() => () => onEditing(false), []);
  const what = mode === "allow" ? "allowed" : "blocked";
  return (
    <div className="ranges">
      <p className="ranges-intro">
        {mode === "allow"
          ? "Allowed during these times. Outside them, this group blocks."
          : "Blocked during these times. Outside them, this group does not block."}
      </p>
      {ranges.length > 0 ? (
        <ul className="range-list" aria-label={`Times ${what}`}>
          {ranges.map((r) => {
            const text = rangeText(r);
            return (
              <li key={r.id}>
                {editing === r.id ? (
                  <RangeForm
                    range={r}
                    onDone={(next) => {
                      setEditing(null);
                      if (next) onChange(updateRange(slots, r.id, next));
                    }}
                  />
                ) : (
                  <div className="range-row">
                    <span>{text}</span>
                    <button
                      type="button"
                      disabled={disabled || editing !== null}
                      aria-label={`Edit ${text}`}
                      onClick={() => setEditing(r.id)}
                    >
                      Edit
                    </button>
                    <button
                      type="button"
                      disabled={disabled || editing !== null}
                      aria-label={`Remove ${text}`}
                      onClick={() => onChange(updateRange(slots, r.id, null))}
                    >
                      Remove
                    </button>
                  </div>
                )}
              </li>
            );
          })}
        </ul>
      ) : editing === NEW ? null : (
        <p className="quiet-note" data-ranges-empty>
          {mode === "allow"
            ? "No allowed times: while it is on, this group blocks all the time."
            : "No blocked times: this group blocks only while a Retreat or Lockdown holds it."}
        </p>
      )}
      {editing === NEW ? (
        <RangeForm
          range={newRange}
          onDone={(next) => {
            setEditing(null);
            if (next) onChange(updateRange(slots, crypto.randomUUID(), next));
          }}
        />
      ) : (
        <button
          type="button"
          disabled={disabled || editing !== null}
          onClick={() => setEditing(NEW)}
        >
          Add time range
        </button>
      )}
    </div>
  );
}

const NEW = "new";
/** What "Add time range" starts from: weekdays, 9 to 5. */
const newRange: TimeRange = {
  id: NEW,
  weekdays: [2, 3, 4, 5, 6],
  startMinutes: 540,
  endMinutes: 1020,
};
/** One range's days and times. Applied with Done; Cancel leaves it as it was. */
function RangeForm({
  range,
  onDone,
}: {
  range: TimeRange;
  onDone(next: Omit<TimeRange, "id"> | null): void;
}) {
  const [weekdays, setWeekdays] = useState(range.weekdays);
  const [start, setStart] = useState(timeInput(range.startMinutes));
  const [end, setEnd] = useState(timeInput(range.endMinutes));
  const s = fromTimeInput(start),
    e = fromTimeInput(end);
  const problem = !weekdays.length
    ? "Choose at least one day."
    : s === null || e === null
      ? "Give it a start and an end time."
      : "";
  const endMinutes = e === 0 && s !== 0 ? 1440 : (e ?? 0);
  return (
    <fieldset className="range-form" data-range-form>
      <legend>Days and times</legend>
      <div className="weekdays" role="group" aria-label="Days">
        {days.map((d) => (
          <label key={d.id} className="day-toggle">
            <input
              type="checkbox"
              checked={weekdays.includes(d.id)}
              onChange={(ev) =>
                setWeekdays((old) =>
                  ev.target.checked
                    ? [...old, d.id]
                    : old.filter((v) => v !== d.id),
                )
              }
            />
            <span>{d.name}</span>
          </label>
        ))}
      </div>
      <div className="time-row">
        <label>
          Starts
          <input
            type="time"
            value={start}
            onChange={(ev) => setStart(ev.target.value)}
          />
        </label>
        <label>
          Ends
          <input
            type="time"
            value={end}
            onChange={(ev) => setEnd(ev.target.value)}
          />
        </label>
      </div>
      <small role="status">
        {problem ||
          (s !== null && s === 0 && endMinutes === 0
            ? "All day."
            : s !== null && overnight({ startMinutes: s, endMinutes })
              ? "Ends the next day."
              : "")}
      </small>
      <div className="actions">
        <button
          type="button"
          aria-label="Cancel editing this range"
          onClick={() => onDone(null)}
        >
          Cancel
        </button>
        <button
          type="button"
          className="primary"
          disabled={!!problem}
          onClick={() => onDone({ weekdays, startMinutes: s!, endMinutes })}
        >
          Done
        </button>
      </div>
    </fieldset>
  );
}
