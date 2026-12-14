import { useState } from "react";
import type { Command, DeviceRules, Reply, Snapshot } from "./contract.ts";
import { ConfirmDialog, Modal } from "./components.tsx";

type Send = (command: Command) => Promise<Reply | null>;

/**
 * What removing a locked group from this device takes, in the words of this
 * host: only an iPhone has the app-wide settings lock.
 */
function removalUnlocks(snapshot: Snapshot): string {
  return snapshot.protection?.appLock?.enabled
    ? "that group’s own unlock, or the app-wide settings unlock"
    : "that group’s own unlock";
}

/**
 * Settings section: which synced groups this device enforces. The host
 * decides every step; a removal it does not allow is shown disabled here and
 * refused there.
 */
export function DeviceRulesSection({
  snapshot,
  rules,
  send,
  busy = false,
}: {
  snapshot: Snapshot;
  rules: DeviceRules;
  send?: Send;
  busy?: boolean;
}) {
  const [removing, setRemoving] = useState<
    DeviceRules["groups"][number] | null
  >(null);
  const device = rules.deviceName;
  const revision = snapshot.revision;
  const unlocks = removalUnlocks(snapshot);
  return (
    <section className="panel settings" aria-labelledby="device-rules-heading">
      <h2 id="device-rules-heading">Groups on this {device}</h2>
      <p>
        Choose which of your synced groups this {device} enforces. Your other
        devices keep their own choice. Adding a group is always allowed.
        Removing one weakens protection, so it needs {unlocks} first.
      </p>
      {rules.groups.length ? (
        <ul className="device-rules">
          {rules.groups.map((g) => {
            const locked = g.onDevice && !g.canRemove;
            return (
              <li key={g.id}>
                <label className="check">
                  <input
                    type="checkbox"
                    checked={g.onDevice}
                    disabled={busy || !send || locked}
                    onChange={(e) =>
                      e.target.checked
                        ? void send?.({
                            type: "setGroupOnDevice",
                            revision,
                            groupID: g.id,
                            onDevice: true,
                          })
                        : setRemoving(g)
                    }
                  />
                  {g.name}
                </label>
                {locked && (
                  <small>
                    Locked. To remove it here, complete {unlocks} first.
                  </small>
                )}
                {!g.onDevice && <small>Not enforced on this {device}.</small>}
              </li>
            );
          })}
        </ul>
      ) : (
        <p className="panel-empty">No groups yet.</p>
      )}
      <label className="check">
        <input
          type="checkbox"
          checked={rules.addsNewGroups}
          disabled={busy || !send}
          onChange={(e) =>
            void send?.({
              type: "setAddsNewGroups",
              revision,
              enabled: e.target.checked,
            })
          }
        />
        Add new groups from other devices to this {device} automatically
      </label>
      <small>
        Groups you create on this {device} are always added here. When this is
        off, groups made elsewhere arrive switched off for this {device} and you
        can add them above.
      </small>
      {removing && (
        <ConfirmDialog
          title={`Remove ${removing.name} from this ${device}?`}
          message={`It stops being enforced on this ${device}. Your other devices are unchanged, and you can add it back here at any time.`}
          confirm="Remove from this device"
          danger
          busy={busy}
          onCancel={() => setRemoving(null)}
          onConfirm={async () => {
            const groupID = removing.id;
            setRemoving(null);
            await send?.({
              type: "setGroupOnDevice",
              revision,
              groupID,
              onDevice: false,
            });
          }}
        />
      )}
    </section>
  );
}

/**
 * The one-time setup question. Until it is answered every group is enforced
 * here, so answering it may leave groups off without an unlock. "Decide
 * later" keeps everything on and asks again next time.
 */
export function DeviceSetupDialog({
  snapshot,
  rules,
  send,
  busy = false,
  error = "",
  onLater,
}: {
  snapshot: Snapshot;
  rules: DeviceRules;
  send: Send;
  busy?: boolean;
  /** Why the last answer was refused, so it is not lost behind this dialog. */
  error?: string;
  onLater(): void;
}) {
  const [chosen, setChosen] = useState(
    () => new Set(rules.groups.map((g) => g.id)),
  );
  const [addsNew, setAddsNew] = useState(rules.addsNewGroups);
  const device = rules.deviceName;
  /** Enforced here and locked: the host would refuse leaving it off. */
  const kept = (g: DeviceRules["groups"][number]) => g.onDevice && !g.canRemove;
  const toggle = (id: string, on: boolean) =>
    setChosen((old) => {
      const next = new Set(old);
      if (on) next.add(id);
      else next.delete(id);
      return next;
    });
  const leftOff = rules.groups.filter((g) => !chosen.has(g.id) && !kept(g))
    .length;
  return (
    <Modal
      title={`Choose groups for this ${device}`}
      onClose={onLater}
      busy={busy}
    >
      <form
        onSubmit={(e) => {
          e.preventDefault();
          void send({
            type: "completeDeviceSetup",
            revision: snapshot.revision,
            groupIDs: rules.groups
              .filter((g) => chosen.has(g.id) || kept(g))
              .map((g) => g.id),
            addsNewGroups: addsNew,
          });
        }}
      >
        <div className="dialog-content">
          {error && (
            <div className="banner error" role="alert">
              {error}
            </div>
          )}
          <p>
            These groups are synced from your other devices. Choose the ones
            this {device} should enforce. You can add more later at any time;
            removing one later needs an unlock.
          </p>
          <fieldset disabled={busy}>
            <legend>Groups</legend>
            {rules.groups.map((g) => (
              <label key={g.id} className="check">
                <input
                  type="checkbox"
                  checked={chosen.has(g.id) || kept(g)}
                  disabled={kept(g)}
                  onChange={(e) => toggle(g.id, e.target.checked)}
                />
                <span>
                  {g.name}
                  {kept(g) && (
                    <small> Locked here: removing it needs an unlock.</small>
                  )}
                </span>
              </label>
            ))}
          </fieldset>
          <label className="check">
            <input
              type="checkbox"
              checked={addsNew}
              disabled={busy}
              onChange={(e) => setAddsNew(e.target.checked)}
            />
            Add new groups from other devices automatically
          </label>
          {leftOff > 0 && (
            <p className="banner warning">
              {leftOff} group{leftOff === 1 ? "" : "s"} will not be enforced on
              this {device}.
            </p>
          )}
        </div>
        <div className="dialog-actions">
          <button type="button" disabled={busy} onClick={onLater}>
            Decide later
          </button>
          <button type="submit" className="primary" disabled={busy}>
            Use these groups
          </button>
        </div>
      </form>
    </Modal>
  );
}
