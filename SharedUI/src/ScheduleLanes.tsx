import { useState } from "react";
import type { Group, Snapshot } from "./contract.ts";
import {
  byNow,
  daySegments,
  isBlockingState,
  laneLabel,
  lanesFor,
  sameDay,
  shownNow,
  unenforcedNote,
} from "./presentation.ts";
import { useNow, useRemembered } from "./hooks.ts";
import { Collapsible } from "./components.tsx";

/** One lane per group across 24 hours, one day at a time, with a 7-day strip. */
export function ScheduleLanes({
  snapshot,
  onSelect,
  initiallyOpen,
}: {
  snapshot: Snapshot;
  onSelect(id: string): void;
  /** Collapsed by default on a phone, where it is secondary. */
  initiallyOpen: boolean;
}) {
  const [open, setOpen] = useRemembered(
    "holdfast.ui.schedule-expanded",
    initiallyOpen,
  );
  const [offset, setOffset] = useState(0);
  const now = useNow(60_000);
  const today = new Date(now.getFullYear(), now.getMonth(), now.getDate());
  const sources = lanesFor(snapshot);
  const note = unenforcedNote(snapshot);
  const hostDay = snapshot.schedule?.days.find((d) =>
    sameDay(
      new Date(d.start),
      new Date(today.getFullYear(), today.getMonth(), today.getDate() + offset),
    ),
  );
  const dayStart = hostDay
    ? Date.parse(hostDay.start)
    : new Date(
        today.getFullYear(),
        today.getMonth(),
        today.getDate() + offset,
      ).getTime();
  const dayEnd = hostDay
    ? Date.parse(hostDay.end)
    : new Date(
        today.getFullYear(),
        today.getMonth(),
        today.getDate() + offset + 1,
      ).getTime();
  const span = dayEnd - dayStart;
  const frac = (t: number) => Math.min(1, Math.max(0, (t - dayStart) / span));
  const weekday = new Date(dayStart).getDay() + 1;
  const isToday = offset === 0;
  const lanes = sources.map((src) => {
    let segments: [number, number][];
    if (hostDay) {
      segments = (
        hostDay.lanes.find((l) => l.id === src.id)?.intervals ?? []
      ).map((i) => [frac(Date.parse(i.start)), frac(Date.parse(i.end))]);
    } else {
      // Older hosts: draw saved windows only (never a claim about enforcement).
      const g = snapshot.groups.find((v) => v.id === src.id);
      segments =
        g && g.enabled
          ? fallbackSegments(g, weekday).map(([s, e]) => [s / 1440, e / 1440])
          : [];
    }
    const minutes = Math.round(
      segments.reduce((sum, [s, e]) => sum + (e - s), 0) * (span / 60_000),
    );
    return { ...src, segments, minutes };
  });
  const ordered = isToday
    ? byNow(lanes, (l) => l.now ?? { state: "idle", headline: "" })
    : [...lanes].sort(
        (a, b) =>
          (a.segments[0]?.[0] ?? 2) - (b.segments[0]?.[0] ?? 2) ||
          a.name.localeCompare(b.name),
      );
  const selected = new Date(dayStart);
  return (
    <Collapsible
      className="schedule-panel"
      label="Schedule"
      title="Schedule"
      summary={`${sources.length} ${sources.length === 1 ? "group" : "groups"} across the next 7 days`}
      open={open}
      setOpen={setOpen}
    >
      <div className="schedule-head">
        {isToday ? (
          <span className="schedule-now">
            Now{" "}
            {now.toLocaleTimeString([], { hour: "numeric", minute: "2-digit" })}
          </span>
        ) : (
          <span className="schedule-date">
            {selected.toLocaleDateString([], {
              weekday: "long",
              month: "short",
              day: "numeric",
            })}
          </span>
        )}
      </div>
      <div className="schedule-days" role="group" aria-label="Schedule day">
        {Array.from({ length: 7 }, (_, i) => {
          const date = new Date(
            today.getFullYear(),
            today.getMonth(),
            today.getDate() + i,
          );
          return (
            <button
              key={i}
              aria-pressed={offset === i}
              aria-label={
                i === 0
                  ? "Today"
                  : date.toLocaleDateString([], {
                      weekday: "long",
                      month: "long",
                      day: "numeric",
                    })
              }
              onClick={() => setOffset(i)}
            >
              <strong>
                {i === 0
                  ? "Today"
                  : date.toLocaleDateString([], { weekday: "short" })}
              </strong>
              <span>{date.getDate()}</span>
            </button>
          );
        })}
      </div>
      {!ordered.length ? (
        <p className="schedule-empty">
          Enable a Blocking Group to see its schedule here.
        </p>
      ) : (
        <div className="lanes">
          <div className="lane-axis" aria-hidden="true">
            <span />
            <div>
              {[0, 6, 12, 18].map((h) => (
                <span key={h} style={{ left: `${(h / 24) * 100}%` }}>
                  {new Date(2001, 0, 1, h).toLocaleTimeString([], {
                    hour: "numeric",
                  })}
                </span>
              ))}
            </div>
          </div>
          {ordered.map((lane) => {
            const label = laneLabel(
              lane.now,
              lane.minutes,
              isToday,
              now,
              lane.enforced,
              note,
            );
            const active =
              isToday &&
              lane.enforced &&
              lane.now &&
              isBlockingState(lane.now.state);
            return (
              <button
                key={lane.id}
                className="schedule-lane"
                onClick={() => onSelect(lane.id)}
                aria-label={`${lane.name}. ${isToday && lane.now ? shownNow(lane.now, lane.enforced, now, note).headline : label}`}
              >
                <span className="lane-name">
                  <strong>{lane.name}</strong>
                  <small className={active ? "is-active" : ""}>{label}</small>
                </span>
                <span className="lane-track">
                  {lane.segments.map(([s, e], i) => (
                    <span
                      key={i}
                      className="lane-window"
                      style={{
                        left: `${s * 100}%`,
                        width: `max(2px, ${(e - s) * 100}%)`,
                      }}
                      title={`${laneClock(dayStart + s * span)}–${laneClock(dayStart + e * span)}`}
                    />
                  ))}
                  {isToday && (
                    <span
                      className="lane-now"
                      style={{ left: `${frac(now.getTime()) * 100}%` }}
                    />
                  )}
                </span>
              </button>
            );
          })}
        </div>
      )}
    </Collapsible>
  );
}
/** Local clock time of an instant; DST days are 23 or 25 hours long. */
function laneClock(t: number): string {
  return new Date(t).toLocaleTimeString([], {
    hour: "numeric",
    minute: "2-digit",
  });
}
function fallbackSegments(g: Group, weekday: number): [number, number][] {
  const saved = daySegments(g.schedule.slots, weekday).sort(
    (a, b) => a[0] - b[0],
  );
  if (g.schedule.mode === "block") return saved;
  const out: [number, number][] = [];
  let cursor = 0;
  for (const [s, e] of saved) {
    if (s > cursor) out.push([cursor, s]);
    cursor = Math.max(cursor, e);
  }
  if (cursor < 1440) out.push([cursor, 1440]);
  return out;
}
