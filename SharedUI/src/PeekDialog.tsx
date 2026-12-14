import type { Snapshot } from "./contract.ts";
import { CancelButton, Modal } from "./components.tsx";
import { useNow } from "./hooks.ts";
import {
  groupPeekState,
  peekChooserGroups,
  peekHeaderText,
  peekRowLabel,
  peekRuleText,
  runningPeeks,
} from "./peek.ts";

/**
 * The peek chooser: every Blocking Group on this device with its own peek's
 * state (available, running, when it comes back, or why not), and a one-tap
 * Peek for each group the host says yes to. A peek covers exactly one group;
 * no passage, no reason, no wait; it ends on its own.
 */
export function PeekDialog({
  snapshot,
  busy,
  error,
  onClose,
  onPeek,
}: {
  snapshot: Snapshot;
  busy: boolean;
  error: string;
  onClose(): void;
  onPeek(groupID: string): Promise<void>;
}) {
  const now = useNow(15_000);
  const peek = snapshot.peek!;
  const groups = peekChooserGroups(snapshot.groups);
  const running = runningPeeks(peek, now);
  return (
    <Modal title="Peeks" onClose={onClose} busy={busy}>
      <div className="dialog-content peek-dialog">
        {error && (
          <div className="banner error" role="alert">
            {error}
          </div>
        )}
        <p className="quiet-note" data-peek-rule>
          {peekRuleText(peek)}
        </p>
        <p className="peek-chooser-summary" data-peek-chooser-summary>
          {peekHeaderText(peek, now)}
        </p>
        {peek.unavailableReason && peek.availableCount === 0 && (
          <div className="banner warning" role="status" data-peek-none>
            {peek.unavailableReason}
          </div>
        )}
        {groups.length === 0 ? (
          <p className="quiet-note">No Blocking Groups on this device.</p>
        ) : (
          <ul className="peek-chooser" aria-label="Blocking Groups">
            {groups.map((g) => {
              const state = groupPeekState(g, running, now);
              return (
                <li
                  key={g.id}
                  className={`peek-chooser-row is-${state.kind}`}
                  data-peek-group={g.id}
                  data-peek-state={state.kind}
                >
                  <span className="peek-chooser-copy">
                    <strong>{g.name}</strong>
                    <small>{state.text}</small>
                  </span>
                  {state.kind === "available" && (
                    <button
                      type="button"
                      className="peek-button"
                      disabled={busy}
                      aria-label={peekRowLabel(g.name, peek.minutes)}
                      onClick={() => void onPeek(g.id)}
                    >
                      Peek
                    </button>
                  )}
                </li>
              );
            })}
          </ul>
        )}
      </div>
      <div className="dialog-actions">
        <CancelButton disabled={busy}>Done</CancelButton>
      </div>
    </Modal>
  );
}
