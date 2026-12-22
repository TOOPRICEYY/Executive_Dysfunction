import type React from "react";
import {
  createContext,
  useContext,
  useEffect,
  useId,
  useRef,
  useState,
} from "react";
import { CaretDown, LockKey, LockOpen, X } from "@phosphor-icons/react";
import type { UnlockState } from "./contract.ts";
import { when } from "./view-format.ts";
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
/**
 * A panel whose body can be hidden, with a one-line summary that stays
 * visible. Used for the dashboard's secondary sections.
 */
export function Collapsible({
  title,
  summary,
  label,
  open,
  setOpen,
  className = "",
  children,
}: {
  title: React.ReactNode;
  summary?: React.ReactNode;
  /** The toggle's accessible name, when the title alone is not it. */
  label?: string;
  open: boolean;
  setOpen(open: boolean): void;
  className?: string;
  children: React.ReactNode;
}) {
  const body = useId();
  return (
    <section
      className={`panel collapsible ${className}`.trim()}
      aria-label={label}
    >
      <button
        type="button"
        className="collapse-head"
        aria-expanded={open}
        aria-controls={body}
        aria-label={label}
        onClick={() => setOpen(!open)}
      >
        <span>
          <strong>{title}</strong>
          {summary && <small>{summary}</small>}
        </span>
        <CaretDown
          size={14}
          weight="bold"
          className="collapse-caret"
          aria-hidden="true"
        />
      </button>
      {open && (
        <div className="collapse-body" id={body}>
          {children}
        </div>
      )}
    </section>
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
/**
 * Why a dialog's action was refused. It sits at the top of the body while the
 * button is at the bottom, so a long form scrolls up to it: otherwise the
 * button looks as if it did nothing.
 */
export function DialogError({ children }: { children: string }) {
  const ref = useRef<HTMLDivElement>(null);
  useEffect(() => {
    ref.current?.scrollIntoView({ block: "nearest" });
  }, [children]);
  return (
    <div className="banner error" role="alert" ref={ref}>
      {children}
    </div>
  );
}
/** What had focus when each dialog opened. */
const openers = new WeakMap<Element, Element>();
/** Focus goes back there; when that was in a dialog closed since, to its opener. */
function restoreFocus(dialog: HTMLDialogElement) {
  let target = openers.get(dialog);
  while (target && !target.isConnected) {
    const closed = target.closest("dialog");
    target = closed ? openers.get(closed) : undefined;
  }
  if (target instanceof HTMLElement) {
    if (target !== document.body) target.focus({ preventScroll: true });
    return;
  }
  // The control is gone: start again at the page, not nowhere.
  const main = document.getElementById("main");
  if (main) {
    main.tabIndex = -1;
    main.focus({ preventScroll: true });
  }
}
export function Modal({
  title,
  children,
  onClose,
  busy = false,
  wide = false,
  short = false,
  dirty = false,
  discard = "Discard your changes?",
  notice,
}: {
  title: string;
  children: React.ReactNode;
  onClose(): void;
  busy?: boolean;
  wide?: boolean;
  /** A short question: on a phone it stays its own height, not full screen. */
  short?: boolean;
  /**
   * Real unsaved work (an edited draft, typed passage text): Escape, Close
   * and Cancel ask before throwing it away. Nothing is asked otherwise.
   */
  dirty?: boolean;
  discard?: string;
  /**
   * The host's latest message. A dialog covers the page's own notice, so
   * one that matters while the dialog is open is shown here too.
   */
  notice?: string;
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
    if (!dirty) onClose();
    // Asking again while the question is showing points at it once more.
    else if (confirming) keep.current?.focus();
    else setConfirming(true);
  };
  useEffect(() => {
    const dialog = ref.current;
    if (!dialog) return;
    if (document.activeElement) openers.set(dialog, document.activeElement);
    dialog.showModal();
    // showModal() focuses the first control, which draws a focus ring on
    // "Close" and can leave a long editor scrolled part-way down on phones.
    // Start at the top with focus on the dialog itself; Tab still reaches
    // every control and the title is announced through aria-labelledby.
    dialog.focus({ preventScroll: true });
    dialog.scrollTop = 0;
    // What the sticky heading covers, for scrolling and for sticking below it.
    const top = dialog.querySelector(".dialog-top");
    const measure = new ResizeObserver(() => {
      if (top instanceof HTMLElement)
        dialog.style.setProperty("--dialog-top", `${top.offsetHeight}px`);
    });
    if (top) measure.observe(top);
    return () => {
      measure.disconnect();
      dialog.close();
      restoreFocus(dialog);
    };
  }, []);
  return (
    <dialog
      ref={ref}
      className={[wide && "wide", short && "short"].filter(Boolean).join(" ")}
      tabIndex={-1}
      aria-labelledby={titleID}
      onCancel={(e) => {
        e.preventDefault();
        // Escape on the question itself means "keep editing".
        if (confirming) setConfirming(false);
        else requestClose();
      }}
      // A browser closes a dialog on repeated Escape whatever onCancel says.
      // It is still open to the app, so show it again with its text.
      onClose={(e) => {
        const dialog = e.currentTarget;
        if (e.target === dialog && dialog.isConnected && !dialog.open)
          dialog.showModal();
      }}
    >
      {/* Heading and the discard question stay in view while the body scrolls. */}
      <div className="dialog-top">
        <header className="dialog-heading">
          <h2 id={titleID}>{title}</h2>
          <button
            disabled={busy}
            aria-label="Close dialog"
            onClick={requestClose}
          >
            <X size={18} aria-hidden="true" />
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
        {notice && (
          <div className="dialog-notice" role="status" data-dialog-notice>
            {notice}
          </div>
        )}
      </div>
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
  /** One paragraph, or several in order. */
  message: string | string[];
  confirm: string;
  danger?: boolean;
  busy?: boolean;
  onCancel(): void;
  onConfirm(): void;
}) {
  return (
    <Modal title={title} onClose={onCancel} busy={busy} short>
      <div className="dialog-content">
        {(Array.isArray(message) ? message : [message]).map((line, i) => (
          <p key={i}>{line}</p>
        ))}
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
/**
 * An unlock the host tracks, with the next step it allows: the group editor's
 * lock, a running retreat's and the app-wide one all use this one card.
 */
export function UnlockCard({
  unlock,
  detail,
  busy,
  onRequest,
  onCancel,
  title,
  format = when,
}: {
  unlock: UnlockState | undefined;
  detail: string;
  busy: boolean;
  onRequest?: () => void;
  onCancel?: () => void;
  /** Replaces the phase's own title (e.g. "Not locked"). */
  title?: string;
  /** How an instant reads; defaults to a date and time. */
  format?: (iso: string) => string;
}) {
  const view = unlockView(unlock, format);
  const open = unlock?.phase === "unlocked";
  const Icon = open ? LockOpen : LockKey;
  return (
    <div className="lock-card" data-lock-card>
      <Icon size={20} weight="bold" aria-hidden="true" />
      <div>
        <strong>{title ?? view.title}</strong>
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
