import {
  ArrowsClockwise,
  CaretRight,
  Clock,
  Key,
  LockKey,
  LockOpen,
} from "@phosphor-icons/react";
import type { Group, RetreatGroup } from "./contract.ts";
import {
  accessOffer,
  groupEnforced,
  groupNow,
  isBlockingState,
  lockChip,
  shownNow,
  targetSummary,
  type UnenforcedNote,
} from "./presentation.ts";

const lockIcons = {
  open: LockOpen,
  key: Key,
  clock: Clock,
  repeat: ArrowsClockwise,
  lock: LockKey,
};
function LockChip({
  kind,
  delayDays,
}: {
  kind: Group["changePolicy"]["kind"];
  delayDays: number;
}) {
  const chip = lockChip(kind, delayDays);
  const Icon = lockIcons[chip.icon];
  return (
    <span className="chip" title={`Lock: ${chip.label}`}>
      <Icon size={12} weight="bold" aria-hidden="true" />
      {chip.label}
    </span>
  );
}

/** What a group row can do about temporary access, when the host offers it. */
export interface AccessActions {
  /** Opens the access dialog for this group. */
  onRequest(): void;
  /** `cancelTemporaryAccess`: drops a pending request, or ends open access. */
  onCancel(): void;
}

/** A one-tap peek (or a bonus peek, which confirms first) offered on a blocking group's row. */
export interface PeekAction {
  /** The button's accessible name: "Peek at Social for 8 minutes". */
  label: string;
  /** Said beside it when the row has no access line: "8-minute peek · ends on its own". */
  hint: string;
  /** "bonus": a bonus peek, whose button opens its confirm step. */
  kind?: "peek" | "bonus";
  onPeek(): void;
}

/**
 * One Blocking Group: its state (the host's words, once), what it blocks and
 * its lock; tapping it opens the editor. While it blocks, a second line beside
 * it offers temporary access in one step, or says in a few words why there is
 * nothing to ask for. A button cannot sit inside the row's button, so that
 * line is the row's sibling.
 */
export function GroupRow({
  group: g,
  note,
  busy,
  onEdit,
  access,
  peek,
}: {
  group: Group;
  note?: UnenforcedNote;
  busy?: boolean;
  onEdit(): void;
  /** Absent: this host has no temporary access. */
  access?: AccessActions;
  /** A peek this group can take now (the host said yes and one is available). */
  peek?: PeekAction;
}) {
  const accessLine = access ? accessOffer(g) : null;
  const row = (
    <GroupRowButton
      group={g}
      note={note}
      onEdit={onEdit}
      pending={!!accessLine}
    />
  );
  if (!accessLine && !peek) return row;
  const offer = accessLine ?? {
    kind: "request" as const,
    text: peek?.hint ?? "",
  };
  const peekButton = peek && (
    <button
      type="button"
      className={`peek-button${peek.kind === "bonus" ? " bonus-peek-button" : ""}`}
      disabled={busy}
      aria-label={peek.label}
      onClick={peek.onPeek}
    >
      {peek.kind === "bonus" ? "Bonus peek" : "Peek"}
    </button>
  );
  const accessButtons = (
    <>
      {accessLine && access && offer.kind === "request" && (
        <button
          type="button"
          disabled={busy}
          aria-label={`Temporary access for ${g.name}`}
          onClick={access.onRequest}
        >
          Temporary access…
        </button>
      )}
      {accessLine && access && offer.kind === "pending" && (
        <button type="button" disabled={busy} onClick={access.onCancel}>
          Cancel request
        </button>
      )}
      {accessLine && access && offer.kind === "open" && (
        <button
          type="button"
          className="primary"
          disabled={busy}
          onClick={access.onCancel}
        >
          Resume blocking
        </button>
      )}
    </>
  );
  return (
    <div className="row-with-access" data-group-access={g.id}>
      {row}
      <div
        className={`row-access access-${offer.kind}`}
        role={offer.kind === "request" ? undefined : "status"}
        {...(offer.kind === "pending" ? { "data-group-pending": g.id } : {})}
      >
        <span>{offer.text}</span>
        {peekButton ? (
          // Kept together so the pair wraps as one on a narrow row.
          <div className="row-buttons">
            {peekButton}
            {accessButtons}
          </div>
        ) : (
          accessButtons
        )}
      </div>
    </div>
  );
}
function GroupRowButton({
  group: g,
  note,
  onEdit,
  pending,
}: {
  group: Group;
  note?: UnenforcedNote;
  onEdit(): void;
  /** The access line below says what access is doing; the headline need not. */
  pending: boolean;
}) {
  // Worded and styled as blocking only when the host also confirms enforcement.
  const now = shownNow(groupNow(g), groupEnforced(g), undefined, note);
  const enforced = isBlockingState(now.state) && groupEnforced(g);
  const headline =
    pending && enforced && now.state === "waiting"
      ? "Blocking now"
      : now.headline;
  return (
    <button
      className={`object-row now-${now.state}${enforced ? " is-blocking" : ""}${isBlockingState(now.state) && !enforced ? " not-enforced" : ""}`}
      onClick={onEdit}
      aria-label={`Edit ${g.name}`}
    >
      <span className="state-bar" aria-hidden="true" />
      <span className="row-copy">
        <strong>{g.name}</strong>
        <span className="row-headline">{headline}</span>
        {g.status === "unsupported" && (
          <span className="row-warning">{g.detail}</span>
        )}
        <small>{targetSummary(g)}</small>
      </span>
      <LockChip
        kind={g.changePolicy.kind}
        delayDays={g.changePolicy.delayDays}
      />
      <CaretRight
        className="row-chevron"
        size={14}
        weight="bold"
        aria-hidden="true"
      />
    </button>
  );
}
/** A group in force only because a running Retreat holds it. */
export function RetreatGroupRow({
  group: g,
  enforced,
  note,
  onOpen,
}: {
  group: RetreatGroup;
  enforced: boolean;
  note?: UnenforcedNote;
  onOpen(): void;
}) {
  const now = shownNow(g.now, enforced, undefined, note);
  const blocking = isBlockingState(now.state);
  return (
    <button
      className={`object-row now-${now.state}${blocking && enforced ? " is-blocking" : ""}${blocking && !enforced ? " not-enforced" : ""}`}
      onClick={onOpen}
      aria-label={`Open retreat for ${g.name}`}
    >
      <span className="state-bar" aria-hidden="true" />
      <span className="row-copy">
        <span className="row-title">
          <strong>{g.name}</strong>
          <span className="chip">Retreat</span>
        </span>
        <span className="row-headline">{now.headline}</span>
        <small>{g.targets}</small>
      </span>
      <LockChip kind={g.lock} delayDays={g.delayDays} />
      <CaretRight
        className="row-chevron"
        size={14}
        weight="bold"
        aria-hidden="true"
      />
    </button>
  );
}
