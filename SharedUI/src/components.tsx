import type React from "react";
import {
  createContext,
  useContext,
  useEffect,
  useId,
  useRef,
  useState,
} from "react";
import { LockKey, LockOpen } from "@phosphor-icons/react";
import type { Group, UnlockState } from "./contract.ts";
import { clock, days, daySegments, moment } from "./presentation.ts";
import { labels, when } from "./view-format.ts";
import { unlockView } from "./controls.ts";

export function SectionHeading({
  title,
  detail,
  action,
}: {
  title: string;
  detail?: string;
  action?: React.ReactNode;
}) {
  return (
    <div className="section-heading">
      <div>
        <h2>{title}</h2>
        {detail && <p>{detail}</p>}
      </div>
      {action}
    </div>
  );
}
export function Empty({ title, detail }: { title: string; detail: string }) {
  return (
    <section className="empty">
      <h2>{title}</h2>
      <p>{detail}</p>
    </section>
  );
}
export function ScheduleStrip({ group }: { group: Group }) {
  return (
    <div
      className="schedule-strip"
      aria-label={`${group.schedule.mode === "allow" ? "Allowance" : "Blocking"} windows by day`}
    >
      {days.map((day) => (
        <div key={day.id}>
          <span>{day.name}</span>
          <div className="day-track">
            {daySegments(group.schedule.slots, day.id).map(
              ([start, end], i) => (
                <i
                  key={i}
                  style={{
                    left: `${(start / 1440) * 100}%`,
                    width: `${((end - start) / 1440) * 100}%`,
                  }}
                  title={`${day.name} ${clock(start)}–${clock(end)}`}
                />
              ),
            )}
          </div>
        </div>
      ))}
    </div>
  );
}
export function GroupCard({
  group: g,
  onEdit,
  onAccess,
  onResume,
}: {
  group: Group;
  onEdit(): void;
  onAccess?: () => void;
  onResume?: () => void;
}) {
  return (
    <article className={`group-card panel status-${g.status}`}>
      <div className="section-heading">
        <h3>{g.name}</h3>
        <span className="tag">{labels[g.status]}</span>
      </div>
      <p className="group-detail">
        {g.detail}
        {g.suspendedUntil && <> · until {moment(g.suspendedUntil)}</>}
      </p>
      <ScheduleStrip group={g} />
      <div className="card-bottom">
        <span>
          {g.domains.length} websites ·{" "}
          {g.applicationSummary ?? `${g.applications.length} apps`}
        </span>
        <div className="actions">
          {onAccess && <button onClick={onAccess}>Temporary access</button>}
          {onResume && <button onClick={onResume}>Resume blocking</button>}
          <button aria-label={`Edit ${g.name}`} onClick={onEdit}>
            Open group
          </button>
        </div>
      </div>
    </article>
  );
}
/** Closes the surrounding dialog, asking first if it holds unsaved work. */
const ModalClose = createContext<() => void>(() => {});
/** A dialog's own Cancel button, with the same discard check as Escape. */
export function CancelButton({
  disabled,
  children = "Cancel",
}: {
  disabled?: boolean;
  children?: React.ReactNode;
}) {
  const close = useContext(ModalClose);
  return (
    <button type="button" disabled={disabled} onClick={close}>
      {children}
    </button>
  );
}
export function Modal({
  title,
  children,
  onClose,
  busy = false,
  wide = false,
  dirty = false,
  discard = "Discard your changes?",
}: {
  title: string;
  children: React.ReactNode;
  onClose(): void;
  busy?: boolean;
  wide?: boolean;
  /**
   * Real unsaved work (an edited draft, typed passage text): Escape, Close
   * and Cancel ask before throwing it away. Nothing is asked otherwise.
   */
  dirty?: boolean;
  discard?: string;
}) {
  const ref = useRef<HTMLDialogElement>(null);
  const titleID = useId();
  const [confirming, setConfirming] = useState(false);
  const keep = useRef<HTMLButtonElement>(null);
  useEffect(() => {
    if (confirming) keep.current?.focus();
  }, [confirming]);
  const requestClose = () => {
    if (busy) return;
    if (dirty && !confirming) setConfirming(true);
    else if (!dirty) onClose();
  };
  useEffect(() => {
    const dialog = ref.current;
    if (!dialog) return;
    dialog.showModal();
    // showModal() focuses the first control, which draws a focus ring on
    // "Close" and can leave a long editor scrolled part-way down on phones.
    // Start at the top with focus on the dialog itself; Tab still reaches
    // every control and the title is announced through aria-labelledby.
    dialog.focus({ preventScroll: true });
    dialog.scrollTop = 0;
    return () => dialog.close();
  }, []);
  return (
    <dialog
      ref={ref}
      className={wide ? "wide" : ""}
      tabIndex={-1}
      aria-labelledby={titleID}
      onCancel={(e) => {
        e.preventDefault();
        // Escape on the question itself means "keep editing".
        if (confirming) setConfirming(false);
        else requestClose();
      }}
    >
      <header className="dialog-heading">
        <h2 id={titleID}>{title}</h2>
        <button
          disabled={busy}
          aria-label="Close dialog"
          onClick={requestClose}
        >
          Close
        </button>
      </header>
      {confirming && (
        <div className="discard-bar" role="alert" data-discard>
          <p>{discard}</p>
          <div className="actions">
            <button
              type="button"
              ref={keep}
              onClick={() => setConfirming(false)}
            >
              Keep editing
            </button>
            <button type="button" className="danger" onClick={onClose}>
              Discard
            </button>
          </div>
        </div>
      )}
      <ModalClose.Provider value={requestClose}>{children}</ModalClose.Provider>
    </dialog>
  );
}
/** Asks once before a step the native screens also confirmed. */
export function ConfirmDialog({
  title,
  message,
  confirm,
  danger = false,
  busy = false,
  onCancel,
  onConfirm,
}: {
  title: string;
  message: string;
  confirm: string;
  danger?: boolean;
  busy?: boolean;
  onCancel(): void;
  onConfirm(): void;
}) {
  return (
    <Modal title={title} onClose={onCancel} busy={busy}>
      <div className="dialog-content">
        <p>{message}</p>
      </div>
      <div className="dialog-actions">
        <button type="button" disabled={busy} onClick={onCancel}>
          Cancel
        </button>
        <button
          type="button"
          className={danger ? "danger" : "primary"}
          disabled={busy}
          onClick={onConfirm}
        >
          {confirm}
        </button>
      </div>
    </Modal>
  );
}
/** An unlock the host tracks, with the next step it allows. */
export function UnlockCard({
  unlock,
  detail,
  busy,
  onRequest,
  onCancel,
}: {
  unlock: UnlockState | undefined;
  detail: string;
  busy: boolean;
  onRequest?: () => void;
  onCancel?: () => void;
}) {
  const view = unlockView(unlock, when);
  const open = unlock?.phase === "unlocked";
  const Icon = open ? LockOpen : LockKey;
  return (
    <div className="lock-card">
      <Icon size={20} weight="bold" aria-hidden="true" />
      <div>
        <strong>{view.title}</strong>
        <p>{detail}</p>
      </div>
      {(view.request && onRequest) || (view.cancel && onCancel) ? (
        <div className="actions">
          {view.request && onRequest && (
            <button type="button" disabled={busy} onClick={onRequest}>
              {view.request}
            </button>
          )}
          {view.cancel && onCancel && (
            <button type="button" disabled={busy} onClick={onCancel}>
              {view.cancel}
            </button>
          )}
        </div>
      ) : null}
    </div>
  );
}
export function NumberField({
  label,
  value,
  min,
  max,
  onChange,
  free = false,
  hint,
}: {
  label: string;
  value: number;
  min: number;
  max: number;
  onChange(value: number): void;
  /**
   * Keep what is typed, even empty or out of range, and report anything that
   * is not a whole number as NaN. The form validates in code and says what
   * is wrong; nothing is left to browser validation.
   */
  free?: boolean;
  /** Plain-language reading of the value, e.g. "1 hour 30 minutes". */
  hint?: string;
}) {
  const [text, setText] = useState(String(value));
  // Follow changes made elsewhere (a reset, a host update) without fighting
  // what is being typed.
  useEffect(() => {
    if (Number.isFinite(value) && Number(text) !== value)
      setText(String(value));
  }, [value]);
  const invalid =
    free && !(Number.isInteger(value) && value >= min && value <= max);
  return (
    <label className="number-field">
      {label}
      <input
        type="number"
        inputMode="numeric"
        value={free ? text : value}
        min={min}
        max={max}
        step={1}
        aria-invalid={invalid || undefined}
        onChange={(e) => {
          const raw = e.target.value;
          const n = raw.trim() === "" ? NaN : Number(raw);
          if (free) {
            setText(raw);
            onChange(Number.isInteger(n) ? n : NaN);
          } else if (Number.isInteger(n)) onChange(n);
        }}
      />
      {hint && <small className="field-note">{hint}</small>}
    </label>
  );
}
