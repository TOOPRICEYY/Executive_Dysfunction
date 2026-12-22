import { useState } from "react";
import type { Group, Snapshot } from "./contract.ts";
import { DialogError, CancelButton, Modal } from "./components.tsx";
import { useNow } from "./hooks.ts";
import {
  bonusPeekConfirmText,
  bonusPeekRowLabel,
  effectiveLengthText,
  effectivePeekMinutes,
  groupPeekState,
  peekChooserGroups,
  peekHeaderText,
  peekRowLabel,
  peekRuleText,
  peekUnavailableNote,
  runningPeeks,
} from "./peek.ts";
import { bonusPassageText, downtimeUntilText } from "./downtime.ts";

/** The cost duration to show before the host's own (4 days by default). */
const penaltyDays = (snapshot: Snapshot) =>
  snapshot.peek?.bonusPenaltyDays ?? 4;

/**
 * A bonus peek's confirm step: what it lasts and what it costs, then Take or
 * Back. Shown before `useBonusPeek` is ever sent, since it has a cost.
 */
function BonusPeekConfirm({
  group,
  snapshot,
  busy,
  onConfirm,
  onBack,
  back = "Back",
}: {
  group: Group;
  snapshot: Snapshot;
  busy: boolean;
  onConfirm(): void;
  onBack?: () => void;
  back?: string;
}) {
  const now = useNow(15_000);
  const offer = group.bonusPeek!;
  return (
    <div className="bonus-peek-confirm" data-bonus-confirm={group.id}>
      {offer.passageWords !== undefined && (
        <p data-bonus-passage>{bonusPassageText(offer.passageWords)}</p>
      )}
      <p data-bonus-confirm-text>
        {bonusPeekConfirmText(offer, penaltyDays(snapshot), now)}
      </p>
      <div className="bonus-peek-actions">
        {onBack ? (
          <button type="button" disabled={busy} onClick={onBack}>
            {back}
          </button>
        ) : (
          <CancelButton disabled={busy}>{back}</CancelButton>
        )}
        <button
          type="button"
          className="primary"
          disabled={busy || !offer.ok}
          onClick={onConfirm}
        >
          {offer.passageWords !== undefined
            ? "Continue to passage"
            : "Take bonus peek"}
        </button>
      </div>
    </div>
  );
}

/** A row's bonus peek: its confirm step in a small dialog. */
export function BonusPeekDialog({
  snapshot,
  groupID,
  busy,
  error,
  onClose,
  onConfirm,
}: {
  snapshot: Snapshot;
  groupID: string;
  busy: boolean;
  error: string;
  onClose(): void;
  onConfirm(groupID: string): Promise<void>;
}) {
  const group = snapshot.groups.find((g) => g.id === groupID);
  return (
    <Modal title="Bonus peek" onClose={onClose} busy={busy}>
      <div className="dialog-content peek-dialog">
        {error && (
          <DialogError>{error}</DialogError>
        )}
        {group?.bonusPeek?.ok ? (
          <>
            <p className="peek-chooser-summary">{group.name}</p>
            <BonusPeekConfirm
              group={group}
              snapshot={snapshot}
              busy={busy}
              back="Cancel"
              onConfirm={() => void onConfirm(group.id)}
            />
          </>
        ) : (
          <>
            <p className="quiet-note" data-bonus-unavailable>
              {group?.bonusPeek?.reason ??
                "A bonus peek is not available for this group now."}
            </p>
            <div className="dialog-actions">
              <CancelButton disabled={busy}>Done</CancelButton>
            </div>
          </>
        )}
      </div>
    </Modal>
  );
}

/**
 * The peek chooser: every Blocking Group on this device with its own peek's
 * state (available, running, when it comes back, or why not), and a one-tap
 * Peek for each group the host says yes to. A peek covers exactly one group;
 * no passage, no reason, no wait; it ends on its own. A group whose regular
 * peek is used may offer a bonus peek, which confirms its cost first.
 */
export function PeekDialog({
  snapshot,
  busy,
  error,
  onClose,
  onPeek,
  onBonus,
}: {
  snapshot: Snapshot;
  busy: boolean;
  error: string;
  onClose(): void;
  onPeek(groupID: string): Promise<void>;
  /** With `bonusPeek`: `useBonusPeek`, after the confirm step. */
  onBonus?: (groupID: string) => Promise<void>;
}) {
  const now = useNow(15_000);
  const [confirming, setConfirming] = useState<string | null>(null);
  const peek = snapshot.peek!;
  const groups = peekChooserGroups(snapshot.groups);
  const running = runningPeeks(peek, now);
  const minutes = effectivePeekMinutes(peek);
  const downtime = downtimeUntilText(peek, now);
  return (
    <Modal title="Peeks" onClose={onClose} busy={busy}>
      <div className="dialog-content peek-dialog">
        {error && (
          <DialogError>{error}</DialogError>
        )}
        <p className="quiet-note" data-peek-rule>
          {peekRuleText(peek)}
        </p>
        {peek.effectiveMinutes !== undefined &&
          (peek.effectiveMinutes !== peek.minutes ||
            peek.penalties?.length) && (
            <p className="quiet-note" data-peek-effective>
              {effectiveLengthText(peek, now)}
            </p>
          )}
        {/* The banner below gives the reason; it is not said twice. */}
        {!peekUnavailableNote(peek, now) && (
          <p className="peek-chooser-summary" data-peek-chooser-summary>
            {downtime ?? peekHeaderText(peek, now)}
          </p>
        )}
        {downtime && (
          <p className="quiet-note" data-peek-downtime-note>
            No regular peeks during downtime. A bonus peek still works, at its
            usual cost, after a typed passage.
          </p>
        )}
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
              const state = groupPeekState(g, running, now, downtime);
              const bonus =
                onBonus &&
                g.bonusPeek?.ok &&
                state.kind !== "available" &&
                state.kind !== "running"
                  ? g.bonusPeek
                  : undefined;
              const open = bonus && confirming === g.id;
              return (
                <li
                  key={g.id}
                  className={`peek-chooser-row is-${state.kind}${open ? " is-confirming" : ""}`}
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
                      aria-label={peekRowLabel(g.name, minutes)}
                      onClick={() => void onPeek(g.id)}
                    >
                      Peek
                    </button>
                  )}
                  {bonus && !open && (
                    <button
                      type="button"
                      className="peek-button bonus-peek-button"
                      disabled={busy}
                      aria-label={bonusPeekRowLabel(
                        g.name,
                        bonus.minutes,
                        bonus.cost,
                      )}
                      onClick={() => setConfirming(g.id)}
                    >
                      Bonus peek
                    </button>
                  )}
                  {open && onBonus && (
                    <BonusPeekConfirm
                      group={g}
                      snapshot={snapshot}
                      busy={busy}
                      onBack={() => setConfirming(null)}
                      onConfirm={() => void onBonus(g.id)}
                    />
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
