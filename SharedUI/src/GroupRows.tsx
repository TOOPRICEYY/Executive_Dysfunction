import {
  ArrowsClockwise,
  CaretRight,
  Clock,
  Key,
  LockKey,
  LockOpen,
} from "@phosphor-icons/react";
import type React from "react";
import { useId } from "react";
import type { Group, RetreatGroup } from "./contract.ts";
import {
  accessOffer,
  canExtendAccess,
  groupEnforced,
  groupNow,
  isBlockingState,
  lockChip,
  retreatAccessOffer,
  shownNow,
  targetSummary,
  type AccessOffer,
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
  websites = true,
  onEdit,
  access,
  peek,
}: {
  group: Group;
  note?: UnenforcedNote;
  busy?: boolean;
  /** This host blocks websites; otherwise they are not counted. */
  websites?: boolean;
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
      websites={websites}
      onEdit={onEdit}
      pending={!!accessLine}
    />
  );
  if (!accessLine && !peek) return row;
  const offer: AccessOffer = accessLine ?? {
    kind: "request",
    text: peek?.hint ?? "",
  };
  return (
    <AccessLine
      id={g.id}
      name={g.name}
      offer={offer}
      hasAccess={!!accessLine && !!access}
      busy={busy}
      row={row}
      onRequest={access?.onRequest}
      onCancel={access?.onCancel}
      peek={peek}
      // More time while access is open, when the host still offers some.
      extend={
        !!accessLine &&
        offer.kind === "open" &&
        canExtendAccess(g.temporaryPolicy)
      }
    />
  );
}
/**
 * The access line beside a row: the offer in a few words, which also
 * describes each of its buttons for a screen reader.
 */
function AccessLine({
  id,
  name,
  offer,
  hasAccess = true,
  busy,
  row,
  onRequest,
  onCancel,
  peek,
  extend = false,
}: {
  id: string;
  name: string;
  offer: AccessOffer;
  hasAccess?: boolean;
  busy?: boolean;
  row: React.ReactNode;
  onRequest?: () => void;
  onCancel?: () => void;
  peek?: PeekAction;
  extend?: boolean;
}) {
  const text = useId();
  const peekButton = peek && (
    <button
      type="button"
      className={`peek-button${peek.kind === "bonus" ? " bonus-peek-button" : ""}`}
      disabled={busy}
      aria-label={peek.label}
      aria-describedby={text}
      onClick={peek.onPeek}
    >
      {peek.kind === "bonus" ? "Bonus peek" : "Peek"}
    </button>
  );
  const accessButtons = (
    <>
      {hasAccess && offer.kind === "request" && onRequest && (
        <button
          type="button"
          disabled={busy}
          aria-label={`Temporary access for ${name}`}
          aria-describedby={text}
          onClick={onRequest}
        >
          Temporary access…
        </button>
      )}
      {hasAccess && offer.kind === "pending" && onCancel && (
        <button
          type="button"
          disabled={busy}
          aria-describedby={text}
          onClick={onCancel}
        >
          Cancel request
        </button>
      )}
      {hasAccess && offer.kind === "open" && extend && onRequest && (
        <button
          type="button"
          disabled={busy}
          aria-label={`More temporary access for ${name}`}
          aria-describedby={text}
          onClick={onRequest}
        >
          Extend…
        </button>
      )}
      {hasAccess && offer.kind === "open" && onCancel && (
        <button
          type="button"
          className="primary"
          disabled={busy}
          aria-describedby={text}
          onClick={onCancel}
        >
          Resume blocking
        </button>
      )}
    </>
  );
  return (
    <div className="row-with-access" data-group-access={id}>
      {row}
      <div
        className={`row-access access-${offer.kind}`}
        role={offer.kind === "request" ? undefined : "status"}
        {...(offer.kind === "pending" ? { "data-group-pending": id } : {})}
      >
        <span id={text}>{offer.text}</span>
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
  websites,
  onEdit,
  pending,
}: {
  group: Group;
  note?: UnenforcedNote;
  websites: boolean;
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
        <span className="row-title">
          <strong>{g.name}</strong>
          <small>{targetSummary(g, websites)}</small>
        </span>
        <span className="row-headline">{headline}</span>
        {g.status === "unsupported" && (
          <span className="row-warning">{g.detail}</span>
        )}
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
  busy,
  onOpen,
  onAccess,
}: {
  group: RetreatGroup;
  enforced: boolean;
  note?: UnenforcedNote;
  busy?: boolean;
  onOpen(): void;
  /** Opens the access dialog for this copy; absent without temporary access. */
  onAccess?: () => void;
}) {
  const now = shownNow(g.now, enforced, undefined, note);
  const blocking = isBlockingState(now.state);
  // The copy's own policy, as the host sends it, decides what is offered.
  const offer = onAccess ? retreatAccessOffer(g) : null;
  const row = (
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
  if (!offer || !onAccess) return row;
  return (
    <AccessLine
      id={g.id}
      name={g.name}
      offer={offer}
      busy={busy}
      row={row}
      onRequest={onAccess}
    />
  );
}
