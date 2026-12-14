import type { Retreat, Snapshot } from "./contract.ts";
import { SectionHeading } from "./components.tsx";
import { unlockView } from "./controls.ts";
import { when } from "./view-format.ts";
import {
  changePolicyText,
  endMoment,
  enforcementConfirmed,
  moment,
  relativeMoment,
  retreatStateText,
} from "./presentation.ts";

/** When a retreat runs, said relative to now where that helps. */
function timing(r: Retreat): string {
  switch (r.state) {
    case "active":
      return `Ends ${relativeMoment(r.endsAt)}`;
    case "scheduled":
    case "draft":
      return `Starts ${relativeMoment(r.startsAt)} · ends ${endMoment(r.endsAt, r.startsAt)}`;
    default:
      return `${moment(r.startsAt)} – ${endMoment(r.endsAt, r.startsAt)}`;
  }
}

/**
 * The Retreats page (running, scheduled and drafts) and the History page's
 * past retreats. The host decides what can be edited, ended or recreated.
 */
export function RetreatList({
  snapshot,
  past,
  busy,
  onNew,
  onEdit,
  onRecreate,
  onRequestEnd,
  onHistory,
}: {
  /** The display view (never confirmed blocking while reads fail). */
  snapshot: Snapshot;
  past: boolean;
  busy: boolean;
  onNew?: () => void;
  /** Present only for a retreat this host lets be edited now. */
  onEdit(r: Retreat): (() => void) | undefined;
  onRecreate?: (r: Retreat) => void;
  onRequestEnd(r: Retreat): void;
  onHistory(): void;
}) {
  const list = snapshot.retreats.filter((r) =>
    past
      ? r.state === "completed" || r.state === "cancelled"
      : r.state === "active" || r.state === "scheduled" || r.state === "draft",
  );
  return (
    <>
      <SectionHeading
        title={past ? "Past retreats" : "Running and planned"}
        detail={
          past
            ? "Retreats that have finished. Each use of temporary access is in Bypass history."
            : "Longer planned blocks built from your Blocking Groups. Ending one early follows its lock."
        }
        action={
          past ? (
            <button onClick={onHistory}>Bypass history</button>
          ) : (
            onNew && (
              <button className="primary" disabled={busy} onClick={onNew}>
                New retreat
              </button>
            )
          )
        }
      />
      <section className="object-panel">
        {list.map((r) => {
          const edit = onEdit(r);
          return (
            <article
              // Blocking styling only while the host confirms enforcement.
              className={`object-row static${r.state === "active" ? (enforcementConfirmed(snapshot) ? " is-blocking" : " not-enforced") : ""}`}
              key={r.id}
            >
              <span className="state-bar" aria-hidden="true" />
              <span className="row-copy">
                <span className="row-title">
                  <strong role="heading" aria-level={2}>
                    {r.name}
                  </strong>
                  <span className="chip">{retreatStateText[r.state]}</span>
                </span>
                <span className="row-headline">{timing(r)}</span>
                <small>{r.groupNames.join(" · ") || "No groups"}</small>
                <small>Lock: {changePolicyText(r.changePolicyLabel)}</small>
                {r.detail && <small data-retreat-detail>{r.detail}</small>}
                {/* An unlock in progress shows here, not only in its editor. */}
                {r.state === "active" &&
                  r.unlock &&
                  r.unlock.phase !== "idle" && (
                    <small className="row-unlock" data-retreat-unlock>
                      {unlockView(r.unlock, when).title}
                    </small>
                  )}
              </span>
              {edit && (
                <button
                  aria-label={`Edit ${r.name}`}
                  disabled={busy}
                  onClick={edit}
                >
                  Edit
                </button>
              )}
              {onRecreate &&
                (r.state === "completed" || r.state === "cancelled") && (
                  <button
                    aria-label={`Recreate ${r.name}`}
                    disabled={busy}
                    onClick={() => onRecreate(r)}
                  >
                    Recreate
                  </button>
                )}
              {r.state === "active" && r.canRequestEnd && (
                <button disabled={busy} onClick={() => onRequestEnd(r)}>
                  Request early end
                </button>
              )}
              {r.state === "active" && !r.canRequestEnd && (
                <small className="row-note">
                  This device cannot end this retreat early.
                </small>
              )}
              {r.state === "scheduled" && edit && (
                <small className="row-note">Editable until it starts.</small>
              )}
            </article>
          );
        })}
        {!list.length && (
          <p className="panel-empty">
            {past
              ? "No finished retreats yet."
              : "No retreats yet. Plan a longer break using your Blocking Groups."}
          </p>
        )}
      </section>
    </>
  );
}
