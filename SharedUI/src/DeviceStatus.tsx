import { useState } from "react";
import type { Snapshot } from "./contract.ts";
import { Collapsible } from "./components.tsx";
import { when } from "./view-format.ts";

/** The button that opens this device's controls, named as the platform names it. */
export function controlsLabel(snapshot: Snapshot): string {
  return snapshot.platform === "ios"
    ? "Screen Time"
    : snapshot.platform === "windows"
      ? "Device controls"
      : "Filter controls";
}
/**
 * iOS: Holdfast never switches Screen Time off itself, so there is no off
 * button to offer, only where iOS keeps that switch.
 */
const screenTimeOff =
  "Screen Time access stays on while Holdfast is blocking. To stop it, remove Holdfast under Settings › Screen Time on this iPhone, or use Reset Screen Time restrictions in this app’s Settings.";
function enforcementLabel(snapshot: Snapshot): string {
  if (snapshot.enforcementEnabled)
    return snapshot.platform === "macos"
      ? "Turn web filter off…"
      : "Disable with passage…";
  return snapshot.platform === "macos"
    ? "Install / turn on web filter"
    : snapshot.platform === "ios"
      ? "Allow Screen Time access"
      : "Enable blocking";
}
const problemActions = (snapshot: Snapshot) =>
  snapshot.enforcement.actions?.filter(
    (a) => (a.placement ?? "problem") === "problem",
  ) ?? [];
/**
 * Device enforcement earns the top of the dashboard only when there is
 * something to act on: blocking is off and can be turned on, the host names a
 * problem or a recovery step, or it reports an error.
 */
export function needsAttention(
  snapshot: Snapshot,
  canTurnOn: boolean,
): boolean {
  const e = snapshot.enforcement;
  return (
    (canTurnOn && !snapshot.enforcementEnabled) ||
    !!e.problem ||
    problemActions(snapshot).length > 0 ||
    e.state === "error"
  );
}

/**
 * This device's enforcement and its controls. Prominent: a banner at the top
 * with the step that makes blocking work, never hidden. Otherwise: a quiet,
 * collapsed section at the end of the dashboard, which holds the same controls.
 */
export function DeviceStatus({
  snapshot,
  busy,
  prominent,
  onEnforcement,
  onAction,
  onDiagnostics,
}: {
  snapshot: Snapshot;
  busy: boolean;
  prominent: boolean;
  onEnforcement?: () => void;
  onAction?: (id: string) => void;
  onDiagnostics?: () => void;
}) {
  const [open, setOpen] = useState(false);
  const e = snapshot.enforcement;
  const label = controlsLabel(snapshot);
  const needsTurnOn = !!onEnforcement && !snapshot.enforcementEnabled;
  const problems = problemActions(snapshot);
  const controlActions =
    e.actions?.filter((a) => a.placement === "controls") ?? [];
  const syncName =
    snapshot.platform === "ios" || snapshot.platform === "macos"
      ? "iCloud"
      : "Sync";
  const controls = (
    <div className="status-controls">
      <p>{e.detail}</p>
      {e.title !== (e.headline ?? e.title) && <p>{e.title}</p>}
      {snapshot.sync.detail && (
        <p>
          {syncName} · {snapshot.sync.detail}
        </p>
      )}
      {!!e.held?.length && (
        <ul className="held-list" aria-label="Held changes">
          {e.held.map((h) => (
            <li key={h.name + h.appliesAt}>
              <strong>{h.name}</strong>: a looser version arrived without this
              device&apos;s unlock. The stricter one stays in force until{" "}
              {when(h.appliesAt)}, or until you unlock the group here.
            </li>
          ))}
        </ul>
      )}
      {onEnforcement && !needsTurnOn && snapshot.platform === "ios" && (
        <p data-screen-time-off>{screenTimeOff}</p>
      )}
      <div className="actions">
        {onEnforcement && !needsTurnOn && snapshot.platform !== "ios" && (
          <button disabled={busy} onClick={onEnforcement}>
            {enforcementLabel(snapshot)}
          </button>
        )}
        {controlActions.map((a) => (
          <button
            key={a.id}
            className={a.danger ? "danger" : undefined}
            title={a.detail}
            disabled={busy || a.running || !onAction}
            onClick={() => onAction?.(a.id)}
          >
            {a.label}
          </button>
        ))}
        {onDiagnostics && (
          <button disabled={busy} onClick={onDiagnostics}>
            Diagnostics
          </button>
        )}
      </div>
    </div>
  );
  if (!prominent)
    return (
      <Collapsible
        className="device-panel"
        label={label}
        title={label}
        summary={e.headline ?? e.title}
        open={open}
        setOpen={setOpen}
      >
        {controls}
      </Collapsible>
    );
  return (
    <section
      className={`status-banner tone-${e.state}`}
      aria-label="Device enforcement"
    >
      <div className="status-main">
        <h2>{e.headline ?? e.title}</h2>
        {needsTurnOn && !e.problem && (
          <button
            className="banner-cta"
            disabled={busy}
            onClick={onEnforcement}
          >
            {enforcementLabel(snapshot)}
          </button>
        )}
        <button
          className="banner-button"
          aria-expanded={open}
          onClick={() => setOpen(!open)}
        >
          {label}
        </button>
      </div>
      {(e.problem || !!problems.length) && (
        // Never behind the details toggle: this is why blocking will not start.
        <div className="status-controls status-problem" role="alert">
          {e.problem && <p>{e.problem}</p>}
          <div className="actions">
            {problems.map((a) => (
              <button
                key={a.id}
                className="primary"
                title={a.detail}
                disabled={busy || a.running || !onAction}
                onClick={() => onAction?.(a.id)}
              >
                {a.running ? `${a.label}…` : a.label}
              </button>
            ))}
          </div>
        </div>
      )}
      {open && controls}
    </section>
  );
}
