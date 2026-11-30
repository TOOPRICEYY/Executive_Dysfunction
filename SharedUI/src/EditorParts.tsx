import type React from "react";
import { useId } from "react";
import { CaretDown, LockKey, LockOpen } from "@phosphor-icons/react";
import type { Group } from "./contract.ts";
import { moment, unlockRequirement } from "./presentation.ts";

/** The lock's state in a few words, from the host's unlock progress. */
export function lockState(group: Group): { title: string; unlocked: boolean } {
  const kind = group.changePolicy.kind;
  const phase = group.unlock?.phase ?? (group.canEdit ? "unlocked" : "idle");
  const unlocked = kind === "none" || phase === "unlocked" || group.canEdit;
  const at = group.unlock?.at;
  return {
    unlocked,
    title:
      kind === "none"
        ? "Not locked"
        : unlocked
          ? at
            ? `Unlocked until ${moment(at)}`
            : "Unlocked"
          : phase === "waiting"
            ? `Unlocking · opens ${at ? moment(at) : "later"}`
            : phase === "confirmationDue"
              ? "Unlock needs today's confirmation"
              : phase === "cancelled"
                ? "Unlock request lapsed"
                : "Locked",
  };
}

/**
 * The lock, shown once: where it stands, what loosening takes (from the saved
 * lock, not the draft), and the one step it allows next.
 */
export function LockCard({
  group,
  busy,
  canSave,
  onUnlock,
  onCancelUnlock,
}: {
  group: Group;
  busy: boolean;
  canSave: boolean;
  onUnlock(): void;
  /** Re-locks: abandons an unlock in progress or closes the edit window. */
  onCancelUnlock?: () => void;
}) {
  const kind = group.changePolicy.kind;
  const phase = group.unlock?.phase ?? (group.canEdit ? "unlocked" : "idle");
  const { title, unlocked } = lockState(group);
  const Icon = unlocked ? LockOpen : LockKey;
  return (
    <div className="lock-card" data-lock-card>
      <Icon size={20} weight="bold" aria-hidden="true" />
      <div>
        <strong>{title}</strong>
        <p>
          {kind === "none"
            ? unlockRequirement(group.changePolicy)
            : unlocked
              ? "You can loosen this group now. The lock comes back on its own."
              : `Stricter changes save right away. ${unlockRequirement(group.changePolicy)}`}
        </p>
      </div>
      {!unlocked && (
        <button type="button" disabled={busy || !canSave} onClick={onUnlock}>
          {phase === "idle" || phase === "cancelled"
            ? "Start unlock…"
            : "Continue unlock…"}
        </button>
      )}
      {onCancelUnlock &&
        kind !== "none" &&
        ["waiting", "confirmationDue", "unlocked"].includes(
          group.unlock?.phase ?? "",
        ) && (
          <button type="button" disabled={busy} onClick={onCancelUnlock}>
            {group.unlock?.phase === "unlocked"
              ? "Re-lock now"
              : "Abandon unlock"}
          </button>
        )}
    </div>
  );
}

/**
 * One section of the editor. On a phone each one collapses to its title and a
 * one-line summary, so no section needs endless scrolling.
 */
export function Section({
  title,
  summary,
  collapsible,
  open,
  onToggle,
  children,
}: {
  title: string;
  summary: string;
  collapsible: boolean;
  open: boolean;
  onToggle(): void;
  children: React.ReactNode;
}) {
  const body = useId();
  const shown = !collapsible || open;
  return (
    <section
      className={`editor-section${shown ? "" : " is-closed"}`}
      aria-label={title}
    >
      <header>
        {collapsible ? (
          <h3>
            <button
              type="button"
              className="section-toggle"
              aria-expanded={open}
              aria-controls={body}
              onClick={onToggle}
            >
              <span>
                {title}
                <small>{summary}</small>
              </span>
              <CaretDown
                size={14}
                weight="bold"
                className="collapse-caret"
                aria-hidden="true"
              />
            </button>
          </h3>
        ) : (
          <>
            <h3>{title}</h3>
            <p>{summary}</p>
          </>
        )}
      </header>
      {shown && (
        <div className="section-body" id={body}>
          {children}
        </div>
      )}
    </section>
  );
}
