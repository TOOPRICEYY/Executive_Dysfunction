import { useId, useState } from "react";
import type { Snapshot } from "./contract.ts";
import { hallPassMinimumReason, hallPassReasonLength } from "./contract.ts";
import { CancelButton, Modal } from "./components.tsx";
import { groupNow } from "./presentation.ts";
import { useNow } from "./hooks.ts";
import {
  deviceWord,
  hallPassAvailability,
  hallPassChoices,
  hallPassDurationText,
  hallPassSummary,
  reasonCounter,
} from "./hall-pass.ts";

/**
 * Uses one of this device's hall passes: pick groups, a duration and say why
 * in at least 20 characters. No passage and no wait; the chosen groups stop
 * blocking on this device only. The host decides which groups a pass can
 * pause and re-checks everything when it is used.
 */
export function HallPassDialog({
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
  onSubmit(groupIDs: string[], minutes: number, reason: string): Promise<void>;
}) {
  const now = useNow(30_000);
  const counterID = useId();
  const hallPass = snapshot.hallPass!;
  const choices = hallPassChoices(snapshot.groups);
  const [picked, setPicked] = useState<Set<string>>(() => new Set());
  const [minutes, setMinutes] = useState<number | null>(null);
  const [reason, setReason] = useState("");
  const minimum = hallPass.minimumReason || hallPassMinimumReason;
  // Only what the host still lets a pass pause, in the list's order.
  const chosen = choices.filter((c) => !c.disabled && picked.has(c.group.id));
  const duration =
    minutes !== null && hallPass.durations.includes(minutes) ? minutes : null;
  const counter = reasonCounter(reason, minimum);
  const { usable, reason: unavailable } = hallPassAvailability(hallPass);
  const ready =
    usable &&
    chosen.length > 0 &&
    duration !== null &&
    hallPassReasonLength(reason) >= minimum;
  const toggle = (id: string, on: boolean) =>
    setPicked((old) => {
      const next = new Set(old);
      if (on) next.add(id);
      else next.delete(id);
      return next;
    });
  return (
    <Modal
      title="Hall pass"
      onClose={onClose}
      busy={busy}
      dirty={reason.trim().length > 0}
      discard="Discard this hall pass?"
    >
      <form
        onSubmit={(e) => {
          e.preventDefault();
          if (!ready || duration === null) return;
          void onSubmit(
            chosen.map((c) => c.group.id),
            duration,
            reason.trim(),
          );
        }}
      >
        <div className="dialog-content hall-pass-dialog">
          {error && (
            <div className="banner error" role="alert">
              {error}
            </div>
          )}
          <p>
            Pause chosen groups on this {deviceWord(snapshot.platform)} only,
            with no passage and no wait. Your other devices keep blocking.
          </p>
          {!usable && (
            <div className="banner warning" role="status" data-hall-pass-none>
              {unavailable}
            </div>
          )}
          <fieldset className="hall-pass-groups">
            <legend>Which groups?</legend>
            {choices.length === 0 && (
              <p className="quiet-note">There are no Blocking Groups yet.</p>
            )}
            {choices.map(({ group: g, disabled, reason: why }) => (
              <label
                className={`check${disabled ? " is-disabled" : ""}`}
                key={g.id}
                data-hall-pass-group={g.id}
              >
                <input
                  type="checkbox"
                  disabled={disabled || busy}
                  checked={!disabled && picked.has(g.id)}
                  onChange={(e) => toggle(g.id, e.target.checked)}
                />
                <span>
                  {g.name}
                  <small data-hall-pass-reason={disabled ? "" : undefined}>
                    {disabled ? why : groupNow(g).headline}
                  </small>
                </span>
              </label>
            ))}
          </fieldset>
          <fieldset className="hall-pass-durations">
            <legend>For how long?</legend>
            <div className="choice-row">
              {hallPass.durations.map((m) => (
                <label className="check choice" key={m}>
                  <input
                    type="radio"
                    name="hall-pass-minutes"
                    disabled={busy}
                    checked={duration === m}
                    onChange={() => setMinutes(m)}
                  />
                  {hallPassDurationText(m)}
                </label>
              ))}
            </div>
          </fieldset>
          <label>
            What are you doing, and why?
            <textarea
              maxLength={500}
              value={reason}
              aria-describedby={counterID}
              onChange={(e) => setReason(e.target.value)}
            />
            <small
              id={counterID}
              className={`reason-counter${counter.ok ? " is-ok" : ""}`}
              aria-live="polite"
              data-hall-pass-counter
            >
              {counter.text}
            </small>
          </label>
          <p className="hall-pass-summary" data-hall-pass-summary>
            {chosen.length && duration !== null
              ? hallPassSummary({
                  hallPass,
                  names: chosen.map((c) => c.group.name),
                  platform: snapshot.platform,
                  minutes: duration,
                  now,
                })
              : "Choose at least one group and how long, then say what you are doing."}
          </p>
        </div>
        <div className="dialog-actions">
          <CancelButton disabled={busy} />
          <button className="primary" type="submit" disabled={busy || !ready}>
            Use hall pass
          </button>
        </div>
      </form>
    </Modal>
  );
}
