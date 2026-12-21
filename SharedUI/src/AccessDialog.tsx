import { useEffect, useState } from "react";
import {
  overlapDialogLines,
  reasonLabels,
  type AccessChoice,
} from "./presentation.ts";
import { CancelButton, Modal } from "./components.tsx";
import type { Group } from "./contract.ts";
import {
  alsoOpenChoices,
  canSelectMore,
  combinedChallenge,
  combinedChallengeText,
  sharedDurations,
} from "./batch-access.ts";
import {
  minutesText,
  offeredDurations,
  passageLengthText,
  temporaryPassageDescription,
} from "./temporary-passage.ts";

export function AccessDialog({
  group: initialGroup,
  choices,
  fixedMinutes,
  others,
  intro,
  busy,
  error,
  notice,
  onClose,
  onSubmit,
}: {
  group: AccessChoice;
  /** Groups the request may apply to (a block-screen request); the first is preselected. */
  choices?: AccessChoice[];
  /** The duration the block screen already chose. */
  fixedMinutes?: number;
  /**
   * With `batchAccess`, in the app's own flow only: every Blocking Group, so
   * others blocking now can be opened by the same request ("Also open").
   */
  others?: Group[];
  intro?: string;
  busy: boolean;
  error: string;
  /** The host's latest message, which the page behind cannot show. */
  notice?: string;
  onClose(): void;
  onSubmit(
    minutes: number,
    reason: "conscious" | "edulgence",
    reflection: string,
    groupID: string,
    /** With others ticked: every group of the request, `groupID` first. */
    groupIDs?: string[],
  ): Promise<void>;
}) {
  const [groupID, setGroupID] = useState(initialGroup.id);
  const group = choices?.find((g) => g.id === groupID) ?? initialGroup;
  // Batch: other groups the same request can open. Never on a block-screen
  // request, which names its own group and duration.
  const batching = !!others && !choices && !fixedMinutes;
  const [also, setAlso] = useState<string[]>([]);
  const requestable = batching ? alsoOpenChoices(group.id, others, undefined) : [];
  // A ticked group the host no longer offers is dropped, never sent.
  const selected = requestable
    .filter((c) => also.includes(c.group.id))
    .map((c) => c.group);
  const offered = selected.length
    ? sharedDurations([group, ...selected])
    : offeredDurations(group.temporaryPolicy);
  // What other groups blocking now keep blocked through this access.
  const overlap = overlapDialogLines(group.alsoBlockedBy);
  // A block screen's own choice stands only while the host still offers it.
  const durations = fixedMinutes
    ? offered.includes(fixedMinutes)
      ? [fixedMinutes]
      : []
    : offered;
  const [minutes, setMinutes] = useState(durations[0] ?? 0);
  // Another group, or a host update, can change what is offered: never keep
  // a choice that is no longer on the list.
  const offeredKey = `${group.id}:${durations.join(",")}`;
  useEffect(() => setAlso([]), [group.id]);
  useEffect(() => {
    setMinutes((m) => (durations.includes(m) ? m : (durations[0] ?? 0)));
  }, [offeredKey]);
  const chosen = durations.includes(minutes) ? minutes : durations[0];
  const unavailable = !durations.length;
  const alsoOpen = batching ? alsoOpenChoices(group.id, others, chosen) : [];
  const combined =
    selected.length && chosen !== undefined
      ? combinedChallenge([group, ...selected], chosen)
      : null;
  // No reason is chosen for the person: picking one is part of asking.
  const [reason, setReason] = useState<"conscious" | "edulgence" | null>(
    null,
  );
  const [reflection, setReflection] = useState("");
  const wordCount = reflection.trim().split(/\s+/).filter(Boolean).length;
  return (
    <Modal
      title={`Temporary access · ${group.name}`}
      onClose={onClose}
      busy={busy}
      notice={notice}
      dirty={!!reflection.trim()}
      discard="Discard this request?"
    >
      <form
        onSubmit={(e) => {
          e.preventDefault();
          if (chosen === undefined || !reason || wordCount < 4) return;
          void onSubmit(
            chosen,
            reason,
            reflection.trim(),
            group.id,
            selected.length
              ? [group.id, ...selected.map((g) => g.id)]
              : undefined,
          );
        }}
      >
        <div className="dialog-content">
          {error && (
            <div className="banner error" role="alert">
              {error}
            </div>
          )}
          <p>
            {intro ??
              "You will type a passage next. Your device checks it before anything opens, and blocking resumes on its own when the time is up."}
          </p>
          {choices && choices.length > 1 && (
            <label>
              Which group?
              <select
                value={groupID}
                onChange={(e) => setGroupID(e.target.value)}
              >
                {choices.map((g) => (
                  <option key={g.id} value={g.id}>
                    {g.name}
                  </option>
                ))}
              </select>
            </label>
          )}
          {overlap.length > 0 && (
            <div
              className="banner warning access-overlap"
              role="status"
              data-access-overlap
            >
              {overlap.map((line) => (
                <p key={line}>{line}</p>
              ))}
            </div>
          )}
          {unavailable ? (
            <div className="banner warning" role="status" data-access-none>
              {fixedMinutes
                ? `${group.name} cannot grant the ${minutesText(fixedMinutes)} the block screen asked for right now.`
                : selected.length
                  ? "The chosen groups have no duration in common right now. Untick one to continue."
                  : `No time can be requested for ${group.name} right now.`}
              {group.temporaryPolicy.unavailableReason
                ? ` ${group.temporaryPolicy.unavailableReason}`
                : ""}
            </div>
          ) : (
            <>
              <label>
                For how long?
                <select
                  disabled={!!fixedMinutes}
                  value={chosen}
                  onChange={(e) => setMinutes(Number(e.target.value))}
                >
                  {durations.map((m) => (
                    <option key={m} value={m}>
                      {minutesText(m)}
                    </option>
                  ))}
                </select>
              </label>
              <p data-access-timing>
                {temporaryPassageDescription(group, chosen)}
              </p>
              {chosen !== undefined && (
                <p data-access-passage>{passageLengthText(group, chosen)}</p>
              )}
            </>
          )}
          {alsoOpen.length > 0 && (
            <fieldset className="also-open" data-also-open>
              <legend>Also open</legend>
              <small>
                One passage opens every ticked group: the longest passage and
                the longest wait among them. Each group still uses its own
                allowance.
              </small>
              {alsoOpen.map((c) => {
                const ticked = also.includes(c.group.id);
                const blocked =
                  !ticked && (c.disabled || !canSelectMore(selected.length + 1));
                return (
                  <label
                    className={`check${blocked ? " is-disabled" : ""}`}
                    key={c.group.id}
                    data-also-open-group={c.group.id}
                  >
                    <input
                      type="checkbox"
                      checked={ticked}
                      disabled={busy || blocked}
                      onChange={(e) =>
                        setAlso((old) =>
                          e.target.checked
                            ? [...old, c.group.id]
                            : old.filter((id) => id !== c.group.id),
                        )
                      }
                    />
                    <span className="also-open-copy">
                      <span>{c.group.name}</span>
                      <small>{c.disabled && !ticked ? c.reason : c.text}</small>
                    </span>
                  </label>
                );
              })}
            </fieldset>
          )}
          {combined && (
            <p className="combined-challenge" data-combined-challenge>
              Together: {combinedChallengeText(combined)}
            </p>
          )}
          <fieldset disabled={unavailable}>
            <legend>Why now?</legend>
            {(["conscious", "edulgence"] as const).map((r) => (
              <label className="check" key={r}>
                <input
                  type="radio"
                  name="reason"
                  checked={reason === r}
                  onChange={() => setReason(r)}
                />
                {reasonLabels[r]}
              </label>
            ))}
          </fieldset>
          <label>
            What will you do with this time, and when will you stop?
            <textarea
              required
              maxLength={280}
              disabled={unavailable}
              value={reflection}
              onChange={(e) => setReflection(e.target.value)}
            />
            <small data-reflection-count aria-live="polite">
              {wordCount >= 4
                ? `${wordCount} words. Kept with this request in Bypass history.`
                : `At least four words (${wordCount} of 4 so far). Kept with this request in Bypass history.`}
            </small>
          </label>
        </div>
        <div className="dialog-actions">
          <CancelButton disabled={busy} />
          <button
            className="primary"
            disabled={busy || unavailable || !reason || wordCount < 4}
          >
            Continue to passage
          </button>
        </div>
      </form>
    </Modal>
  );
}
