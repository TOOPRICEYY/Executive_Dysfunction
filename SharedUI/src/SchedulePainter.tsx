import { useEffect, useMemo, useRef, useState } from "react";
import type { Slot } from "./contract.ts";
import { days } from "./presentation.ts";
import {
  cellKey,
  cellsFrom,
  clockText,
  ROWS,
  slotsFrom,
  STEP,
} from "./schedule.ts";

/** "9 AM" or "09", as this device writes the hour. */
const hour = (m: number) =>
  new Date(2000, 0, 1, Math.floor(m / 60) % 24).toLocaleTimeString([], {
    hour: "numeric",
  });
/** A finger held this long without moving starts painting. */
const HOLD_MS = 400;
/** Moving further than this before then is a scroll, not a press. */
const SLOP_PX = 10;

/**
 * The weekly painter. With a mouse, click and drag paints (right-drag or a
 * drag from a painted cell erases). On a touch screen a scroll gesture never
 * changes the schedule: a vertical drag scrolls the page, a tap toggles one
 * cell, and a press held still for a moment starts painting under the
 * finger. Arrow keys move between cells and Space or Enter toggles one.
 */
export function SchedulePainter({
  slots,
  mode,
  onChange,
  disabled = false,
}: {
  slots: Slot[];
  mode: "block" | "allow";
  onChange(slots: Slot[]): void;
  /** Read-only (a save in flight, or a host that cannot save): nothing paints. */
  disabled?: boolean;
}) {
  const cells = useMemo(() => cellsFrom(slots), [slots]);
  const paint = useRef<{ value: boolean; cells: Set<string> } | null>(null);
  const press = useRef<{
    id: string;
    x: number;
    y: number;
    timer: number;
    painting: boolean;
  } | null>(null);
  const grid = useRef<HTMLDivElement>(null);
  // The one cell in the tab order (roving focus); Monday 9:00 to start.
  const [focused, setFocused] = useState(cellKey(2, 18));
  const exact = slots.some(
    (s) => s.startMinutes % STEP !== 0 || s.endMinutes % STEP !== 0,
  );
  const meaning = mode === "allow" ? "Allowed" : "Blocked";
  const other = mode === "allow" ? "Blocked" : "Not blocked";
  const apply = (id: string | undefined) => {
    const p = paint.current;
    if (!p || !id || disabled) return;
    if (p.value) p.cells.add(id);
    else p.cells.delete(id);
    onChange(slotsFrom(p.cells));
  };
  const toggle = (id: string) => {
    if (disabled) return;
    const next = new Set(cells);
    if (next.has(id)) next.delete(id);
    else next.add(id);
    onChange(slotsFrom(next));
  };
  const cellAt = (x: number, y: number) =>
    (document.elementFromPoint(x, y) as HTMLElement | null)?.dataset?.cell;
  const endPress = () => {
    if (press.current) clearTimeout(press.current.timer);
    press.current = null;
    paint.current = null;
  };
  // While painting after a hold, the finger's moves paint instead of
  // scrolling. Only a non-passive listener can stop the scroll.
  useEffect(() => {
    const element = grid.current;
    if (!element) return;
    const move = (e: TouchEvent) => {
      if (press.current?.painting) e.preventDefault();
    };
    element.addEventListener("touchmove", move, { passive: false });
    return () => element.removeEventListener("touchmove", move);
  }, []);
  useEffect(() => endPress, []);
  const moveFocus = (id: string) => {
    setFocused(id);
    grid.current?.querySelector<HTMLElement>(`[data-cell="${id}"]`)?.focus();
  };
  return (
    <div className="painter">
      <div className="painter-head" aria-hidden="true">
        <span className="key">
          <i className="on" /> {meaning}
        </span>
        <span className="key">
          <i /> {other}
        </span>
      </div>
      <div
        ref={grid}
        className={`painter-grid${disabled ? " is-disabled" : ""}`}
        role="grid"
        aria-disabled={disabled || undefined}
        aria-label={`Weekly schedule. Painted cells are ${meaning.toLowerCase()}.`}
        onContextMenu={(e) => e.preventDefault()}
        onPointerDown={(e) => {
          const id = (e.target as HTMLElement).dataset.cell;
          if (!id) return;
          setFocused(id);
          if (disabled) return;
          if (e.pointerType === "mouse") {
            e.preventDefault();
            paint.current = {
              value: e.button === 2 ? false : !cells.has(id),
              cells: new Set(cells),
            };
            apply(id);
            return;
          }
          // Touch or pen: nothing changes yet. This may be the start of a
          // scroll; only a tap or a held press paints.
          endPress();
          const current = {
            id,
            x: e.clientX,
            y: e.clientY,
            painting: false,
            timer: 0,
          };
          current.timer = window.setTimeout(() => {
            if (press.current !== current) return;
            current.painting = true;
            paint.current = { value: !cells.has(id), cells: new Set(cells) };
            apply(id);
          }, HOLD_MS);
          press.current = current;
        }}
        onPointerMove={(e) => {
          if (e.pointerType === "mouse") {
            if (paint.current) apply(cellAt(e.clientX, e.clientY));
            return;
          }
          const current = press.current;
          if (!current) return;
          if (current.painting) apply(cellAt(e.clientX, e.clientY));
          else if (
            Math.hypot(e.clientX - current.x, e.clientY - current.y) > SLOP_PX
          )
            endPress(); // A scroll: leave the schedule alone.
        }}
        onPointerUp={(e) => {
          if (e.pointerType === "mouse") {
            paint.current = null;
            return;
          }
          const current = press.current;
          endPress();
          // A tap: lifted before the hold, without moving.
          if (current && !current.painting) toggle(current.id);
        }}
        onPointerCancel={endPress}
        onPointerLeave={(e) => {
          if (e.pointerType === "mouse") paint.current = null;
        }}
        onKeyDown={(e) => {
          const id = (e.target as HTMLElement).dataset.cell;
          if (!id) return;
          const [day, row] = id.split(":").map(Number);
          const column = days.findIndex((d) => d.id === day);
          const step: Record<string, [number, number]> = {
            ArrowUp: [0, -1],
            ArrowDown: [0, 1],
            ArrowLeft: [-1, 0],
            ArrowRight: [1, 0],
          };
          if (e.key in step) {
            e.preventDefault();
            const [dx, dy] = step[e.key];
            const c = Math.min(days.length - 1, Math.max(0, column + dx));
            const r = Math.min(ROWS - 1, Math.max(0, row + dy));
            moveFocus(cellKey(days[c].id, r));
          } else if (e.key === " " || e.key === "Enter") {
            e.preventDefault();
            toggle(id);
          }
        }}
      >
        <div role="row">
          <span className="corner" />
          {days.map((d) => (
            <span key={d.id} className="day-head" role="columnheader">
              {d.name}
            </span>
          ))}
        </div>
        {Array.from({ length: ROWS }, (_, r) => (
          <Row key={r} r={r} cells={cells} focused={focused} />
        ))}
      </div>
      <p className="painter-help mouse-help">
        Drag to paint {meaning.toLowerCase()} time · drag from a painted cell,
        or right-drag, to erase · 30-minute steps
      </p>
      <p className="painter-help touch-help">
        On a touch screen: tap a cell to paint or clear it · press and hold,
        then drag, to paint several · scrolling never paints
      </p>
      {exact && (
        <p className="painter-help warn">
          Some times use exact minutes. Painting rounds them to 30-minute steps;
          change them under Exact times to keep them.
        </p>
      )}
      <div className="actions">
        <button
          type="button"
          disabled={disabled}
          onClick={() => {
            const next = new Set(cells);
            for (const d of days)
              for (let r = 36; r < 44; r++) next.add(cellKey(d.id, r));
            onChange(slotsFrom(next));
          }}
        >
          Paint evenings
        </button>
        <button
          type="button"
          className="danger"
          disabled={disabled}
          onClick={() => onChange([])}
        >
          Clear all
        </button>
      </div>
    </div>
  );
}
function Row({
  r,
  cells,
  focused,
}: {
  r: number;
  cells: Set<string>;
  focused: string;
}) {
  return (
    <div role="row">
      <span
        className="time-label"
        role="rowheader"
        aria-label={clockText(r * STEP)}
      >
        {r % 4 === 0 ? hour(r * STEP) : ""}
      </span>
      {days.map((d) => {
        const id = cellKey(d.id, r);
        return (
          <span
            key={id}
            data-cell={id}
            className={`cell${cells.has(id) ? " on" : ""}${r % 2 === 0 ? " hour" : ""}`}
            role="gridcell"
            tabIndex={id === focused ? 0 : -1}
            aria-selected={cells.has(id)}
            aria-label={`${d.name} ${clockText(r * STEP)}`}
          />
        );
      })}
    </div>
  );
}
