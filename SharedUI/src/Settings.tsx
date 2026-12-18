import { useState, useEffect } from "react";
import { Moon, Sun } from "@phosphor-icons/react";
import type {
  AppLockSettings,
  Capability,
  Command,
  Reply,
  Snapshot,
} from "./contract.ts";
import { ConfirmDialog, NumberField, UnlockCard } from "./components.tsx";
import { appLockProblem } from "./controls.ts";
import { DeviceRulesSection } from "./DeviceRules.tsx";
import { deviceWord, nextBackText, pendingPerWeekText } from "./hall-pass.ts";
import {
  bonusDaysPendingText,
  bonusPenaltyDayChoices,
  effectivePeekMinutes,
  nextPeekText,
  peekDaysText,
  peekPenaltiesText,
  peekHourChoices,
  peekHoursText,
  peekMinuteChoices,
  peekMinutesText,
  peekPendingText,
  peekStricterConfirmation,
} from "./peek.ts";
import {
  downtimePendingText,
  downtimeProblem,
  downtimeText,
  downtimeUntilText,
  downtimeWindowNote,
  downtimeWindowText,
  newDowntimeWindow,
} from "./downtime.ts";
import {
  peekDowntimeMaximumWindows,
  peekDowntimePassageWords,
  type PeekDowntimeWindow,
} from "./contract.ts";
import { days as weekdayChoices } from "./presentation.ts";
import { fromTimeInput, timeInput } from "./schedule.ts";

type Send = (command: Command) => Promise<Reply | null>;

/**
 * Device settings. Every protection shown here is decided on the host: these
 * controls ask, and the host refuses anything a lock does not allow.
 */
export function Settings({
  snapshot,
  onDiagnostics,
  send,
  busy = false,
}: {
  snapshot: Snapshot;
  onDiagnostics?: () => void;
  /** Sends a command; without it the page is read-only. */
  send?: Send;
  busy?: boolean;
}) {
  const { theme, accent, choose } = useAppearance();
  const supports = (name: Capability) => snapshot.capabilities.includes(name);
  const ios = snapshot.platform === "ios";
  const protection = supports("protection") ? snapshot.protection : undefined;
  const [confirming, setConfirming] = useState<
    null | "antiUninstall" | "resetScreenTime" | "clearTrace"
  >(null);
  const revision = snapshot.revision;
  return (
    <>
      <section className="panel settings">
        <h2>Device connection</h2>
        {ios && (
          <p>
            <strong>{snapshot.enforcement.title}</strong>
          </p>
        )}
        <p>{snapshot.enforcement.detail}</p>
        <p>{snapshot.sync.detail}</p>
        {protection?.pendingSync && (
          <p className="banner warning">
            Changes from another device that would weaken, mix or remove a
            locked group wait here until that group&apos;s unlock is complete.
            Sync again afterwards to apply them.
          </p>
        )}
        <div className="actions">
          {ios &&
            !snapshot.enforcementEnabled &&
            supports("enforcementControl") && (
              <button
                className="primary"
                disabled={busy || !send}
                onClick={() =>
                  void send?.({
                    type: "setEnforcement",
                    revision,
                    enabled: true,
                  })
                }
              >
                Allow Screen Time access
              </button>
            )}
          {supports("syncNow") && (
            <button
              disabled={busy || !send}
              onClick={() => void send?.({ type: "syncNow" })}
            >
              Sync now
            </button>
          )}
          <button disabled={!onDiagnostics} onClick={onDiagnostics}>
            Open diagnostics
          </button>
        </div>
      </section>
      {supports("deviceRules") && snapshot.deviceRules && (
        <DeviceRulesSection
          snapshot={snapshot}
          rules={snapshot.deviceRules}
          send={send}
          busy={busy}
        />
      )}
      {supports("hallPass") && snapshot.hallPass && (
        <HallPassSettings
          snapshot={snapshot}
          hallPass={snapshot.hallPass}
          send={send}
          busy={busy}
        />
      )}
      {supports("peek") && snapshot.peek && (
        <PeekSettings
          snapshot={snapshot}
          peek={snapshot.peek}
          bonus={supports("bonusPeek")}
          downtime={supports("peekDowntime")}
          send={send}
          busy={busy}
        />
      )}
      <section className="panel settings">
        <h2>Appearance</h2>
        <p>Choose the interface theme and highlight color.</p>
        <label>
          Theme
          <select
            value={theme}
            onChange={(e) => {
              choose("theme", e.target.value);
            }}
          >
            {!supports("appearance") && (
              <option value="system">Follow system</option>
            )}
            <option value="light">Light</option>
            <option value="dark">Dark</option>
          </select>
        </label>
        <label>
          Accent
          <select
            value={accent}
            onChange={(e) => {
              choose("accent", e.target.value);
            }}
          >
            <option value="themeDefault">Theme default</option>
            <option value="yellow">Signal yellow</option>
            <option value="green">Phosphor green</option>
            <option value="blue">Electric blue</option>
            <option value="orange">Warning orange</option>
            <option value="magenta">Hot magenta</option>
            <option value="violet">Terminal violet</option>
          </select>
        </label>
      </section>
      {protection && (
        <section
          className="panel settings"
          aria-labelledby="protection-heading"
        >
          <h2 id="protection-heading">Protection</h2>
          {protection.antiUninstall && (
            <div>
              <label className="check">
                <input
                  type="checkbox"
                  checked={protection.antiUninstall.on}
                  disabled={busy || !send}
                  onChange={(e) =>
                    e.target.checked
                      ? setConfirming("antiUninstall")
                      : void send?.({
                          type: "setAntiUninstall",
                          revision,
                          enabled: false,
                        })
                  }
                />
                Prevent app deletion
              </label>
              <small>
                Uses Apple&apos;s setting that stops any app being deleted.
                While a lock holds, it stays on until that lock is unlocked.
              </small>
            </div>
          )}
          {protection.appLock && (
            <AppLockForm
              // A saved change comes back from the host and restarts the form.
              key={JSON.stringify({ ...protection.appLock, unlock: undefined })}
              lock={protection.appLock}
              busy={busy}
              send={send}
              revision={revision}
            />
          )}
          {ios && (
            <div>
              <h3>Recovery</h3>
              <p>
                Use this when something is still blocked and the diagnostic
                report accounts for no shield.
              </p>
              <button
                className="danger"
                disabled={busy || !send}
                onClick={() => setConfirming("resetScreenTime")}
              >
                Reset Screen Time restrictions…
              </button>
            </div>
          )}
        </section>
      )}
      {supports("debugTrace") && snapshot.debugTrace && (
        <section className="panel settings">
          <h2>Debug trace</h2>
          <p>
            A limited technical timeline to help diagnose app and web-filter
            issues. It does not record websites, URLs, page content, network
            payloads or app identities.
          </p>
          <label className="check">
            <input
              type="checkbox"
              checked={snapshot.debugTrace.recording}
              disabled={busy || !send}
              onChange={(e) =>
                void send?.({
                  type: "setDebugTrace",
                  enabled: e.target.checked,
                })
              }
            />
            Record debug trace
          </label>
          <div className="actions">
            <button
              disabled={busy || !send}
              onClick={() => void send?.({ type: "exportDebugTrace" })}
            >
              Export trace…
            </button>
            <button
              disabled={busy || !send}
              onClick={() => setConfirming("clearTrace")}
            >
              Clear trace
            </button>
          </div>
        </section>
      )}
      {ios && (
        <section className="panel">
          <h2>Privacy & limits</h2>
          <p>
            Apple exposes Screen Time selections as opaque tokens. Website
            classification applies only to domains you enter and runs on this
            device.
          </p>
          <p>
            If Screen Time access is revoked, enforcement stops. An app cannot
            install a restriction that outlives it.
          </p>
        </section>
      )}
      {confirming === "antiUninstall" && (
        <ConfirmDialog
          title="Prevent all app deletion?"
          message="Apple's setting prevents deleting any app, including Holdfast. Screen Time access can still be revoked in iOS Settings."
          confirm="Turn on"
          busy={busy}
          onCancel={() => setConfirming(null)}
          onConfirm={async () => {
            setConfirming(null);
            await send?.({ type: "setAntiUninstall", revision, enabled: true });
          }}
        />
      )}
      {confirming === "resetScreenTime" && (
        <ConfirmDialog
          title="Clear all restrictions?"
          message="This revokes Screen Time access, which discards every restriction Holdfast holds, including ones it can no longer identify, then asks for access again and reapplies your schedules. Nothing is enforced until you grant access again. Your chosen apps stay on this device, but check that each group still blocks during its next window. While a lock, Retreat or lockdown holds, you will be asked to type its passage (a lock with a waiting period must be unlocked first), and every reset is recorded in your bypass history."
          confirm="Clear restrictions"
          danger
          busy={busy}
          onCancel={() => setConfirming(null)}
          onConfirm={async () => {
            setConfirming(null);
            await send?.({ type: "resetScreenTime", revision });
          }}
        />
      )}
      {confirming === "clearTrace" && (
        <ConfirmDialog
          title="Clear the diagnostic trace?"
          message="Every recorded event is deleted. Recording keeps its current setting."
          confirm="Clear trace"
          danger
          busy={busy}
          onCancel={() => setConfirming(null)}
          onConfirm={async () => {
            setConfirming(null);
            await send?.({ type: "clearDebugTrace" });
          }}
        />
      )}
    </>
  );
}

const count = (n: number, one: string) => `${n} ${one}${n === 1 ? "" : "s"}`;

/**
 * How many hall passes each device gets a week. The setting syncs; each device
 * counts its own use. Lowering applies at once; the host holds a raise for 7
 * days, and it can be cancelled until then.
 */
function HallPassSettings({
  snapshot,
  hallPass,
  send,
  busy,
}: {
  snapshot: Snapshot;
  hallPass: NonNullable<Snapshot["hallPass"]>;
  send?: Send;
  busy: boolean;
}) {
  const revision = snapshot.revision;
  const pending = pendingPerWeekText(hallPass);
  const back = nextBackText(hallPass);
  const shown = hallPass.pendingPerWeek?.value ?? hallPass.perWeek;
  return (
    <section
      className="panel settings"
      aria-labelledby="hall-pass-heading"
      data-hall-pass-settings
    >
      <h2 id="hall-pass-heading">Hall passes</h2>
      <p>
        A hall pass pauses chosen Blocking Groups on one device for up to 8
        hours, with a short explanation and no passage. Each device counts its
        own. Lowering applies now; raising applies 7 days later.
      </p>
      <label>
        Hall passes per week
        <select
          value={shown}
          disabled={busy || !send}
          onChange={(e) =>
            void send?.({
              type: "setHallPassesPerWeek",
              revision,
              value: Number(e.target.value),
            })
          }
        >
          {[0, 1, 2, 3, 4, 5, 6, 7].map((n) => (
            <option key={n} value={n}>
              {n}
            </option>
          ))}
        </select>
      </label>
      <p data-hall-pass-left>
        {hallPass.perWeek} a week now · {hallPass.left} left on this{" "}
        {deviceWord(snapshot.platform)}
        {back ? ` · ${back.charAt(0).toLowerCase()}${back.slice(1)}` : ""}
      </p>
      {pending && (
        <div className="hall-pass-pending" data-hall-pass-pending>
          <span>{pending}</span>
          <button
            type="button"
            disabled={busy || !send}
            onClick={() =>
              void send?.({ type: "cancelHallPassChange", revision })
            }
          >
            Cancel change
          </button>
        </div>
      )}
    </section>
  );
}

/**
 * Peek length and the time between peeks. Shorter or rarer applies at once;
 * the host holds a longer or more frequent peek for 4 days, and it can be
 * cancelled until then. Both values are always sent together. With bonus
 * peeks: how long a bonus peek's cost lasts (longer at once, shorter 4 days
 * later), sent only when that select changes; the effective length and when
 * each cost's minutes come back. A change that makes anything stricter is
 * confirmed first, since it cannot be undone sooner than 4 days; a loosening
 * alone is sent straight away and shows its waiting date.
 */
function PeekSettings({
  snapshot,
  peek,
  bonus,
  downtime = false,
  send,
  busy,
}: {
  snapshot: Snapshot;
  peek: NonNullable<Snapshot["peek"]>;
  bonus: boolean;
  /** The host has peek downtime (`peek.downtime` is then always sent). */
  downtime?: boolean;
  send?: Send;
  busy: boolean;
}) {
  const revision = snapshot.revision;
  const pending = peekPendingText(peek);
  const daysPending = bonus ? bonusDaysPendingText(peek) : null;
  const showDowntime = downtime && peek.downtime !== undefined;
  const downtimePending = showDowntime ? downtimePendingText(peek) : null;
  const next = nextPeekText(peek);
  const back = bonus ? peekPenaltiesText(peek) : null;
  const effective = effectivePeekMinutes(peek);
  // What was last asked for: a waiting change, else what is in force.
  const minutes = peek.pending?.minutes ?? peek.minutes;
  const intervalHours = peek.pending?.intervalHours ?? peek.intervalHours;
  const days =
    peek.pendingBonusPenaltyDays?.value ?? peek.bonusPenaltyDays ?? 4;
  const showDays = bonus && peek.bonusPenaltyDays !== undefined;
  type Request = {
    minutes: number;
    intervalHours: number;
    bonusPenaltyDays?: number;
    downtime?: PeekDowntimeWindow[];
  };
  const [confirming, setConfirming] = useState<{
    value: Request;
    view: NonNullable<ReturnType<typeof peekStricterConfirmation>>;
  } | null>(null);
  const commit = (value: Request) =>
    void send?.({ type: "setPeekSettings", revision, ...value });
  const save = (value: Request) => {
    const view = peekStricterConfirmation(peek, value);
    if (view) setConfirming({ value, view });
    else commit(value);
  };
  return (
    <section
      className="panel settings"
      aria-labelledby="peek-heading"
      data-peek-settings
    >
      <h2 id="peek-heading">Peeks</h2>
      <p>
        A peek is a short look at one blocking group on one device, with no
        passage and no reason, and it ends on its own. Each group has its own
        peek, so peeking one never uses another's. Shorter peeks or longer
        gaps apply now; longer peeks or shorter gaps apply 4 days later.
      </p>
      {showDays && (
        <p data-bonus-peek-rule>
          Once a group's peek is used, a bonus peek can open it anyway. It
          costs a fifth of its length, rounded up, off every peek until the
          cost runs out.
        </p>
      )}
      <label>
        Peek length
        <select
          value={minutes}
          disabled={busy || !send}
          onChange={(e) =>
            save({ minutes: Number(e.target.value), intervalHours })
          }
        >
          {peekMinuteChoices.map((n) => (
            <option key={n} value={n}>
              {peekMinutesText(n)}
            </option>
          ))}
        </select>
      </label>
      <label>
        Time between a group's peeks
        <select
          value={intervalHours}
          disabled={busy || !send}
          onChange={(e) =>
            save({ minutes, intervalHours: Number(e.target.value) })
          }
        >
          {peekHourChoices.map((n) => (
            <option key={n} value={n}>
              {peekHoursText(n)}
            </option>
          ))}
        </select>
      </label>
      {showDays && (
        <label>
          Bonus peek cost lasts
          <select
            value={days}
            disabled={busy || !send}
            onChange={(e) =>
              save({
                minutes,
                intervalHours,
                bonusPenaltyDays: Number(e.target.value),
              })
            }
          >
            {bonusPenaltyDayChoices.map((n) => (
              <option key={n} value={n}>
                {peekDaysText(n)}
              </option>
            ))}
          </select>
        </label>
      )}
      <p data-peek-now>
        {effective} min per group
        {effective !== peek.minutes ? ` (${peek.minutes} set)` : ""} every{" "}
        {peek.intervalHours} h now, on this {deviceWord(snapshot.platform)}
        {next ? ` · ${next.charAt(0).toLowerCase()}${next.slice(1)}` : ""}
      </p>
      {back && <p data-peek-penalties>Bonus peek cost: {back}</p>}
      {showDowntime && (
        <DowntimeEditor
          peek={peek}
          busy={busy || !send}
          onSave={(windows) =>
            save({ minutes, intervalHours, downtime: windows })
          }
        />
      )}
      {(pending || daysPending || downtimePending) && (
        <div className="hall-pass-pending" data-peek-pending>
          <span>
            {[pending, daysPending, downtimePending]
              .filter(Boolean)
              .join(" · ")}
          </span>
          <button
            type="button"
            disabled={busy || !send}
            onClick={() => void send?.({ type: "cancelPeekChange", revision })}
          >
            Cancel change
          </button>
        </div>
      )}
      {confirming && (
        <ConfirmDialog
          title={confirming.view.title}
          message={[
            confirming.view.stricter.join(" "),
            ...(confirming.view.waiting.length
              ? [confirming.view.waiting.join(" ")]
              : []),
            confirming.view.note,
          ]}
          confirm="Make stricter"
          busy={busy}
          onCancel={() => setConfirming(null)}
          onConfirm={() => {
            const { value } = confirming;
            setConfirming(null);
            commit(value);
          }}
        />
      )}
    </section>
  );
}

/**
 * Peek downtime: hours in which no regular peek can start. The windows are
 * edited as a draft and sent together with Save; the host decides what
 * applies now (anything that adds covered time) and what waits 4 days.
 */
function DowntimeEditor({
  peek,
  busy,
  onSave,
}: {
  peek: NonNullable<Snapshot["peek"]>;
  busy: boolean;
  onSave(windows: PeekDowntimeWindow[]): void;
}) {
  // What was last asked for: a waiting change, else what is in force.
  const saved = peek.pendingDowntime?.windows ?? peek.downtime ?? [];
  const savedKey = JSON.stringify(saved);
  const [draft, setDraft] = useState<PeekDowntimeWindow[]>(saved);
  // The host's answer (or another device's change) replaces the draft.
  useEffect(() => {
    setDraft(JSON.parse(savedKey) as PeekDowntimeWindow[]);
  }, [savedKey]);
  const dirty = JSON.stringify(draft) !== savedKey;
  const problem = downtimeProblem(draft);
  const until = downtimeUntilText(peek);
  const change = (index: number, next: Partial<PeekDowntimeWindow>) =>
    setDraft((old) =>
      old.map((w, i) => (i === index ? { ...w, ...next } : w)),
    );
  return (
    <fieldset className="downtime-editor" data-peek-downtime-editor>
      <legend>Peek downtime</legend>
      <p>
        During downtime regular peeks are off for every group. A bonus peek
        still works, at its usual cost, after a {peekDowntimePassageWords}
        -word passage. Adding or widening downtime applies now; removing or
        shrinking it applies 4 days later.
      </p>
      <p data-peek-downtime-now>
        In force now: {downtimeText(peek.downtime ?? [])}
        {until ? ` · ${until.charAt(0).toLowerCase()}${until.slice(1)}` : ""}
      </p>
      {draft.length === 0 && (
        <p className="quiet-note" data-peek-downtime-empty>
          No downtime windows.
        </p>
      )}
      {draft.map((w, index) => {
        const note = downtimeWindowNote(w);
        return (
          <div
            className="downtime-window"
            key={index}
            data-downtime-window={index}
            role="group"
            aria-label={`Downtime window ${index + 1}: ${downtimeWindowText(w)}`}
          >
            <div className="weekdays" role="group" aria-label="Days">
              {weekdayChoices.map((d) => (
                <label key={d.id} className="day-toggle">
                  <input
                    type="checkbox"
                    disabled={busy}
                    checked={w.days.includes(d.id)}
                    onChange={(ev) =>
                      change(index, {
                        days: ev.target.checked
                          ? [...w.days, d.id].sort((a, b) => a - b)
                          : w.days.filter((v) => v !== d.id),
                      })
                    }
                  />
                  <span>{d.name}</span>
                </label>
              ))}
            </div>
            <div className="time-row">
              <label>
                Starts
                <input
                  type="time"
                  disabled={busy}
                  value={timeInput(w.start)}
                  onChange={(ev) => {
                    const m = fromTimeInput(ev.target.value);
                    if (m !== null) change(index, { start: m });
                  }}
                />
              </label>
              <label>
                Ends
                <input
                  type="time"
                  disabled={busy}
                  value={timeInput(w.end)}
                  onChange={(ev) => {
                    const m = fromTimeInput(ev.target.value);
                    if (m !== null) change(index, { end: m });
                  }}
                />
              </label>
              <button
                type="button"
                disabled={busy}
                aria-label={`Remove downtime window ${index + 1}`}
                onClick={() =>
                  setDraft((old) => old.filter((_, i) => i !== index))
                }
              >
                Remove
              </button>
            </div>
            {note && <small role="status">{note}</small>}
          </div>
        );
      })}
      <div className="downtime-actions">
        <button
          type="button"
          disabled={busy || draft.length >= peekDowntimeMaximumWindows}
          onClick={() =>
            setDraft((old) => [...old, structuredClone(newDowntimeWindow)])
          }
        >
          Add window
        </button>
        {dirty && (
          <>
            <button
              type="button"
              disabled={busy}
              onClick={() =>
                setDraft(JSON.parse(savedKey) as PeekDowntimeWindow[])
              }
            >
              Discard
            </button>
            <button
              type="button"
              className="primary"
              disabled={busy || !!problem}
              onClick={() => onSave(draft)}
            >
              Save downtime
            </button>
          </>
        )}
      </div>
      {(problem || draft.length >= peekDowntimeMaximumWindows) && (
        <small role="status" data-peek-downtime-problem>
          {problem || `At most ${peekDowntimeMaximumWindows} windows.`}
        </small>
      )}
    </fieldset>
  );
}

/** App-wide change protection: its settings, then its unlock. */
function AppLockForm({
  lock,
  busy,
  send,
  revision,
}: {
  lock: NonNullable<NonNullable<Snapshot["protection"]>["appLock"]>;
  busy: boolean;
  send?: Send;
  revision: string;
}) {
  const { unlock, ...saved } = lock;
  const [draft, setDraft] = useState<AppLockSettings>(saved);
  const patch = (v: Partial<AppLockSettings>) =>
    setDraft((d) => ({ ...d, ...v }));
  const problem = appLockProblem(draft);
  const changed = JSON.stringify(draft) !== JSON.stringify(saved);
  return (
    <form
      className="settings"
      onSubmit={(e) => {
        e.preventDefault();
        if (!problem && changed)
          void send?.({ type: "saveAppLock", revision, settings: draft });
      }}
    >
      <h3>App-wide change protection</h3>
      <p>
        Once on, groups, app-deletion protection and this protection itself
        cannot be weakened without completing an unlock. Adding or tightening
        protection stays available.
      </p>
      <fieldset disabled={busy || !send}>
        <label className="check">
          <input
            type="checkbox"
            checked={draft.enabled}
            onChange={(e) => patch({ enabled: e.target.checked })}
          />
          Turn on change protection
        </label>
        <NumberField
          free
          label="Unlock wait (days)"
          value={draft.unlockDelayDays}
          min={0}
          max={365}
          onChange={(unlockDelayDays) => patch({ unlockDelayDays })}
        />
        <label className="check">
          <input
            type="checkbox"
            checked={draft.repeatConfirmations}
            onChange={(e) => patch({ repeatConfirmations: e.target.checked })}
          />
          Require daily typed confirmations
        </label>
        <NumberField
          free
          label="Passage length (words)"
          value={draft.passageWordCount}
          min={20}
          max={300}
          onChange={(passageWordCount) => patch({ passageWordCount })}
        />
        {draft.repeatConfirmations && (
          <NumberField
            free
            label="Checkpoint window (hours)"
            value={draft.confirmationWindowHours}
            min={1}
            max={48}
            onChange={(confirmationWindowHours) =>
              patch({ confirmationWindowHours })
            }
          />
        )}
        <NumberField
          free
          label="Editing window (hours)"
          value={draft.editWindowHours}
          min={1}
          max={72}
          onChange={(editWindowHours) => patch({ editWindowHours })}
        />
      </fieldset>
      {problem && <small role="status">{problem}</small>}
      <div className="actions">
        <button
          className="primary"
          disabled={busy || !send || !!problem || !changed}
        >
          Save change protection
        </button>
      </div>
      {saved.enabled && (
        <UnlockCard
          unlock={unlock}
          detail={`Unlocking needs a ${saved.passageWordCount}-word passage${saved.unlockDelayDays ? `, then ${count(saved.unlockDelayDays, "full day")}${saved.repeatConfirmations ? " with a passage at each daily checkpoint" : ""}` : ""}. Editing then stays open for ${count(saved.editWindowHours, "hour")}.`}
          busy={busy}
          onRequest={
            send
              ? () => void send({ type: "requestAppUnlock", revision })
              : undefined
          }
          onCancel={
            send
              ? () => void send({ type: "cancelAppUnlock", revision })
              : undefined
          }
        />
      )}
    </form>
  );
}

export function useAppearance() {
  const [theme, setTheme] = useState(
    document.documentElement.dataset.theme ?? readPreference("theme", "light"),
  );
  const [accent, setAccent] = useState(
    document.documentElement.dataset.accent ??
      readPreference("accent", "themeDefault"),
  );
  useEffect(() => {
    const update = () => {
      setTheme(document.documentElement.dataset.theme ?? "light");
      setAccent(document.documentElement.dataset.accent ?? "themeDefault");
    };
    window.addEventListener("holdfast-appearance", update);
    return () => window.removeEventListener("holdfast-appearance", update);
  }, []);
  return {
    theme,
    accent,
    choose: (key: "theme" | "accent", value: string) => {
      try {
        localStorage.setItem(`holdfast.ui.${key}`, value);
      } catch {
        /* Keep session appearance. */
      }
      document.documentElement.dataset[key] = value;
      window.dispatchEvent(
        new CustomEvent("holdfast-appearance", { detail: { key, value } }),
      );
    },
  };
}
export function ThemeSwitch() {
  const { theme, choose } = useAppearance();
  return (
    <div className="theme-switch">
      <span>Theme</span>
      <div>
        {["light", "dark"].map((value) => (
          <button
            key={value}
            aria-pressed={theme === value}
            onClick={() => choose("theme", value)}
          >
            {value === "light" ? (
              <Sun size={16} aria-hidden="true" />
            ) : (
              <Moon size={16} aria-hidden="true" />
            )}
            {value === "light" ? "Light" : "Dark"}
          </button>
        ))}
      </div>
    </div>
  );
}
export function readPreference(key: string, fallback: string) {
  try {
    return localStorage.getItem(`holdfast.ui.${key}`) ?? fallback;
  } catch {
    return fallback;
  }
}
