import { useState } from "react";
import type { Snapshot } from "./contract.ts";
import { Modal } from "./components.tsx";
import { when } from "./view-format.ts";
import { endMoment, reasonLabels } from "./presentation.ts";

/** Periods the history can show, in days. */
export const historyRanges = [7, 30, 90, 365];

/**
 * Every use of temporary access on this device, with its reason and what the
 * person wrote. A dialog, or (where there is no Retreats page to share the
 * History tab with) the History page itself.
 */
export function History({
  snapshot,
  initialGroup,
  initialRange = 30,
  inline = false,
  onClose,
}: {
  snapshot: Snapshot;
  initialGroup: string;
  /** Days shown first, e.g. the period the Bypasses panel was showing. */
  initialRange?: number;
  /** Drawn on the page instead of in a dialog. */
  inline?: boolean;
  onClose?: () => void;
}) {
  const [group, setGroup] = useState(initialGroup),
    [range, setRange] = useState(
      historyRanges.includes(initialRange) ? initialRange : 30,
    );
  const events = snapshot.bypasses.filter(
    (b) =>
      (group === "all" || b.groupID === group) &&
      Date.parse(b.startedAt) >= Date.now() - range * 86_400_000,
  );
  const groupNames = new Map([
    ...snapshot.groups.map((g) => [g.id, g.name] as const),
    ...snapshot.bypasses.map((b) => [b.groupID, b.groupName] as const),
  ]);
  const body = (
    <div className={inline ? "history-page" : "dialog-content"}>
      <div className="time-row">
        <label>
          Blocking group
          <select value={group} onChange={(e) => setGroup(e.target.value)}>
            <option value="all">All groups</option>
            {[...groupNames].map(([id, name]) => (
              <option value={id} key={id}>
                {name}
              </option>
            ))}
          </select>
        </label>
        <label>
          Time range
          <select
            value={range}
            onChange={(e) => setRange(Number(e.target.value))}
          >
            {historyRanges.map((d) => (
              <option value={d} key={d}>
                Last {d} days
              </option>
            ))}
          </select>
        </label>
      </div>
      <p>
        {events.length} {events.length === 1 ? "use" : "uses"} of temporary
        access on this device
      </p>
      {events
        .sort((a, b) => Date.parse(b.startedAt) - Date.parse(a.startedAt))
        .map((b) => (
          <article className="list-row bypass-event" key={b.id}>
            <div>
              <strong>{b.groupName}</strong>
              <p>
                {when(b.startedAt)} — {endMoment(b.endsAt, b.startedAt)}
              </p>
              {b.reason === "hallPass" && b.explanation && (
                <p className="bypass-explanation" data-bypass-explanation>
                  “{b.explanation}”
                </p>
              )}
              {b.reason !== "hallPass" && b.reflection && (
                <p className="bypass-reflection" data-bypass-reflection>
                  “{b.reflection}”
                </p>
              )}
            </div>
            <span data-bypass-reason>
              {reasonLabels[b.reason] ?? b.reason}
              {b.reason === "bonusPeek" && b.bonusCostMinutes
                ? ` · cost ${b.bonusCostMinutes} min`
                : ""}
            </span>
          </article>
        ))}
      {!events.length && <p>No temporary access used in this range.</p>}
    </div>
  );
  if (inline)
    return (
      <section className="panel" aria-labelledby="bypass-history-heading">
        <h2 id="bypass-history-heading">Bypass history</h2>
        {body}
      </section>
    );
  return (
    <Modal title="Bypass history" onClose={() => onClose?.()} wide>
      {body}
    </Modal>
  );
}
