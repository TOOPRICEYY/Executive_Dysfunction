import { useState } from "react";
import type { Snapshot } from "./contract.ts";
import { Modal } from "./components.tsx";
import { when } from "./view-format.ts";
import { endMoment, reasonLabels } from "./presentation.ts";

export function History({
  snapshot,
  initialGroup,
  onClose,
}: {
  snapshot: Snapshot;
  initialGroup: string;
  onClose(): void;
}) {
  const [group, setGroup] = useState(initialGroup),
    [range, setRange] = useState(30);
  const events = snapshot.bypasses.filter(
    (b) =>
      (group === "all" || b.groupID === group) &&
      Date.parse(b.startedAt) >= Date.now() - range * 86_400_000,
  );
  const groupNames = new Map([
    ...snapshot.groups.map((g) => [g.id, g.name] as const),
    ...snapshot.bypasses.map((b) => [b.groupID, b.groupName] as const),
  ]);
  return (
    <Modal title="Bypass history" onClose={onClose} wide>
      <div className="dialog-content">
        <div className="time-row">
          <label>
            Blocking Group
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
              {[7, 30, 90, 365].map((d) => (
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
            <article className="list-row" key={b.id}>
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
    </Modal>
  );
}
