import { useState } from "react";
import type { Snapshot } from "./contract.ts";
import { batchAccessMaximumGroups } from "./contract.ts";
import { CancelButton, Modal } from "./components.tsx";
import { useNow } from "./hooks.ts";
import { addableChoices } from "./batch-access.ts";
import { moment } from "./presentation.ts";

/**
 * Adds other groups to temporary access that is already open on an anchor.
 * It lists every group the host judged against that anchor: the ones it says
 * can be added as checkboxes, the rest disabled with the host's reason. The
 * host checks everything again when the request is sent.
 */
export function AddGroupsDialog({
  snapshot,
  anchorGroupID,
  busy,
  error,
  onClose,
  onSubmit,
}: {
  snapshot: Snapshot;
  anchorGroupID: string;
  busy: boolean;
  error: string;
  onClose(): void;
  onSubmit(groupIDs: string[]): Promise<void>;
}) {
  const now = useNow(15_000);
  const [chosen, setChosen] = useState<string[]>([]);
  const anchor = snapshot.groups.find((g) => g.id === anchorGroupID);
  const batch = snapshot.accessBatches?.find(
    (b) => b.anchorGroupID === anchorGroupID,
  );
  const choices = addableChoices(snapshot, anchorGroupID, now);
  // Only what the host still says yes to is ever sent.
  const sending = choices
    .filter((c) => c.ok && chosen.includes(c.group.id))
    .map((c) => c.group.id);
  const name = anchor?.name ?? "this group";
  return (
    <Modal title={`Add groups · ${name}`} onClose={onClose} busy={busy}>
      <form
        onSubmit={(e) => {
          e.preventDefault();
          if (sending.length) void onSubmit(sending);
        }}
      >
        <div className="dialog-content">
          {error && (
            <div className="banner error" role="alert">
              {error}
            </div>
          )}
          {!batch ? (
            <div className="banner warning" role="status" data-add-groups-over>
              Temporary access on {name} is no longer open, so nothing can be
              added to it.
            </div>
          ) : (
            <>
              <p data-add-groups-rule>
                No new passage. Each group you add uses its own allowance and
                is recorded on its own. They end when {name} ends
                {` (${moment(batch.untilAt, now)})`}, and ending {name} early
                ends them too. Only groups with a weaker requirement than{" "}
                {name} can be added.
              </p>
              {choices.length === 0 ? (
                <p className="quiet-note">No other groups to add.</p>
              ) : (
                <fieldset className="also-open" data-add-groups-list>
                  <legend>Groups</legend>
                  {choices.map((c) => {
                    const ticked = chosen.includes(c.group.id);
                    const full =
                      !ticked && sending.length >= batchAccessMaximumGroups;
                    return (
                      <label
                        className={`check${!c.ok || full ? " is-disabled" : ""}`}
                        key={c.group.id}
                        data-add-group={c.group.id}
                      >
                        <input
                          type="checkbox"
                          checked={c.ok && ticked}
                          disabled={busy || !c.ok || full}
                          onChange={(e) =>
                            setChosen((old) =>
                              e.target.checked
                                ? [...old, c.group.id]
                                : old.filter((id) => id !== c.group.id),
                            )
                          }
                        />
                        <span className="also-open-copy">
                          <span>{c.group.name}</span>
                          <small>{c.text}</small>
                        </span>
                      </label>
                    );
                  })}
                </fieldset>
              )}
            </>
          )}
        </div>
        <div className="dialog-actions">
          <CancelButton disabled={busy} />
          <button className="primary" disabled={busy || !sending.length}>
            {sending.length > 1
              ? `Add ${sending.length} groups`
              : "Add group"}
          </button>
        </div>
      </form>
    </Modal>
  );
}
