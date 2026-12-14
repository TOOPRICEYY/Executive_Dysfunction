import { useState } from "react";
import type { Snapshot } from "./contract.ts";
import { bypassCounts } from "./presentation.ts";
import { useRemembered } from "./hooks.ts";
import { Collapsible } from "./components.tsx";

/** How often temporary access was used, per group. Collapsed by default on a phone. */
export function BypassPanel({
  snapshot,
  initiallyOpen,
  onHistory,
}: {
  snapshot: Snapshot;
  initiallyOpen: boolean;
  /** Opens Bypass history on this group (or "all"), for the period shown here. */
  onHistory(id: string, days: number): void;
}) {
  const [open, setOpen] = useRemembered(
    "holdfast.ui.bypasses-expanded",
    initiallyOpen,
  );
  const [period, setPeriod] = useState(7);
  const counts = bypassCounts(
    snapshot.bypasses,
    Date.now() - period * 86_400_000,
  );
  const total = counts.reduce((n, c) => n + c.count, 0);
  return (
    <Collapsible
      className="bypass-panel"
      title="Bypasses"
      summary={`Temporary access used · ${total} in ${period} days`}
      open={open}
      setOpen={setOpen}
    >
      <div className="bypass-toolbar">
        <p>
          {snapshot.platform === "ios"
            ? "This iPhone or iPad only, including requests from a Screen Time block screen."
            : "This device only."}
        </p>
        <label className="period-control">
          <span className="sr-only">Bypass period</span>
          <select
            value={period}
            onChange={(e) => setPeriod(Number(e.target.value))}
          >
            <option value={7}>Last 7 days</option>
            <option value={30}>Last 30 days</option>
            <option value={90}>Last 90 days</option>
          </select>
        </label>
      </div>
      {snapshot.groups.length > 0 && (
        <div className="bypass-list">
          {snapshot.groups.map((g) => (
            <button
              key={g.id}
              className="bypass-row"
              onClick={() => onHistory(g.id, period)}
            >
              <span>{g.name}</span>
              <strong>
                {counts.find((c) => c.groupID === g.id)?.count ?? 0}
              </strong>
            </button>
          ))}
        </div>
      )}
      {!counts.length && (
        <p className="quiet-note">No temporary access used in this period.</p>
      )}
      <button className="link" onClick={() => onHistory("all", period)}>
        Bypass history
      </button>
    </Collapsible>
  );
}
