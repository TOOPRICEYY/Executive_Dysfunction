import { useState } from "react";
import type { Snapshot } from "./contract.ts";
import { CancelButton, Modal } from "./components.tsx";
import { groupNow } from "./presentation.ts";
import { useNow } from "./hooks.ts";
import { peekAvailability, peekChoices, peekSummary } from "./peek.ts";

/**
 * Chooses which blocking groups a peek pauses: only those the host says a
 * peek can pause. No passage, no reason, no wait; it ends on its own.
 */
export function PeekDialog({
  snapshot,
  busy,
  error,
  onClose,
  onSubmit,
}: {
  snapshot: Snapshot;
  busy: boolean;
  error: string;
  onClose(): void;
  onSubmit(groupIDs: string[]): Promise<void>;
}) {
  const now = useNow(30_000);
  const peek = snapshot.peek!;
  const choices = peekChoices(snapshot.groups);
  // With one group to choose, it is already chosen.
  const [picked, setPicked] = useState<Set<string>>(
    () => new Set(choices.length === 1 ? [choices[0].id] : []),
  );
  const chosen = choices.filter((g) => picked.has(g.id));
  const { usable, reason } = peekAvailability(peek);
  const ready = usable && chosen.length > 0;
  return (
    <Modal title="Peek" onClose={onClose} busy={busy}>
      <form
        onSubmit={(e) => {
          e.preventDefault();
          if (ready) void onSubmit(chosen.map((g) => g.id));
        }}
      >
        <div className="dialog-content peek-dialog">
          {error && (
            <div className="banner error" role="alert">
              {error}
            </div>
          )}
          {!usable && (
            <div className="banner warning" role="status" data-peek-none>
              {reason ?? "No peek is available right now."}
            </div>
          )}
          <fieldset className="hall-pass-groups">
            <legend>Peek at which groups?</legend>
            {choices.length === 0 && (
              <p className="quiet-note">
                Nothing blocking right now can be paused by a peek.
              </p>
            )}
            {choices.map((g) => (
              <label className="check" key={g.id} data-peek-group={g.id}>
                <input
                  type="checkbox"
                  disabled={busy}
                  checked={picked.has(g.id)}
                  onChange={(e) =>
                    setPicked((old) => {
                      const next = new Set(old);
                      if (e.target.checked) next.add(g.id);
                      else next.delete(g.id);
                      return next;
                    })
                  }
                />
                <span>
                  {g.name}
                  <small>{groupNow(g).headline}</small>
                </span>
              </label>
            ))}
          </fieldset>
          <p className="hall-pass-summary" data-peek-summary>
            {chosen.length
              ? peekSummary({
                  names: chosen.map((g) => g.name),
                  minutes: peek.minutes,
                  intervalHours: peek.intervalHours,
                  platform: snapshot.platform,
                  now,
                })
              : "Choose at least one group."}
          </p>
        </div>
        <div className="dialog-actions">
          <CancelButton disabled={busy} />
          <button className="primary" type="submit" disabled={busy || !ready}>
            Peek for {peek.minutes} min
          </button>
        </div>
      </form>
    </Modal>
  );
}
