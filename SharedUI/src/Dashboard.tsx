import { useState } from "react";
import {
  ArrowUpRight,
  DoorOpen,
  Eye,
  Plus,
  ShieldCheck,
} from "@phosphor-icons/react";
import type { Group, Peek, Preset, RetreatGroup, Snapshot } from "./contract.ts";
import {
  byNow,
  changePolicyText,
  enforcementConfirmed,
  groupEnforced,
  groupNow,
  isBlockingState,
  moment,
  nextLine,
  nowHeadline,
  relativeMoment,
  retreatGroupEnforced,
  unenforcedNote,
  websiteSupport,
} from "./presentation.ts";
import { useCompact, useNow } from "./hooks.ts";
import { GroupRow, RetreatGroupRow } from "./GroupRows.tsx";
import { ScheduleLanes } from "./ScheduleLanes.tsx";
import { BypassPanel } from "./BypassPanel.tsx";
import { DeviceStatus, needsAttention } from "./DeviceStatus.tsx";
import { PresetGrid, PresetMenu } from "./Presets.tsx";
import {
  activeHallPassText,
  hallPassAvailability,
  hallPassButtonText,
  nextBackText,
} from "./hall-pass.ts";
import {
  activePeekText,
  nextPeekText,
  peekAvailability,
  peekButtonText,
  peekChoices,
  peekRowLabel,
} from "./peek.ts";

/** What the dashboard can do about peeks, when the host offers them. */
export interface PeekActions {
  /** Opens the peek chooser. */
  onOpen(): void;
  /** `usePeek` for these groups, at once. */
  onPeek(groupIDs: string[]): void;
}

/**
 * The running peek, counting down every second. It has no End or extend
 * button: a peek ends on its own.
 */
function PeekBanner({ peek, groups }: { peek: Peek; groups: Group[] }) {
  const now = useNow(1000);
  const text = activePeekText(peek, groups, now);
  if (!text || !peek.active) return null;
  return (
    <div className="banner hall-pass-banner peek-banner" data-peek-active>
      <div className="hall-pass-banner-copy">
        <strong role="timer" aria-live="off" data-peek-countdown>
          {text}
        </strong>
        <small>
          Ends on its own {moment(peek.active.endsAt, now, true)}. Other devices
          keep blocking.
        </small>
      </div>
    </div>
  );
}

/** What the dashboard can do about hall passes, when the host offers them. */
export interface HallPassActions {
  /** Opens the hall-pass dialog. */
  onOpen(): void;
  /** `endHallPass`: ends the running pass now (not given back). */
  onEnd(): void;
}

/**
 * Top to bottom: what is happening now and until when; device enforcement,
 * only when there is something to act on; the groups, blocking ones first,
 * each with its temporary-access step; running retreats; then the secondary
 * things (schedule lanes, bypasses, device controls), collapsed on a phone.
 */
export function Dashboard({
  snapshot,
  busy,
  edit,
  onNew,
  onPreset,
  onRetreats,
  onLockdown,
  onHistory,
  onEnforcement,
  onAction,
  onDiagnostics,
  onAccess,
  onRetreatAccess,
  onCancelAccess,
  hallPass,
  peek,
}: {
  snapshot: Snapshot;
  busy: boolean;
  edit(group: Group): void;
  onNew?: () => void;
  onPreset?: (p: Preset) => void;
  /** Absent: the host has no retreats, so nothing about them is shown. */
  onRetreats?: () => void;
  onLockdown?: () => void;
  onHistory(id: string, days?: number): void;
  onEnforcement?: () => void;
  onAction?: (id: string) => void;
  onDiagnostics?: () => void;
  /** Absent: the host has no temporary access. */
  onAccess?: (group: Group) => void;
  /** Temporary access on a running Retreat's copy of a group. */
  onRetreatAccess?: (group: RetreatGroup) => void;
  onCancelAccess?: (groupID: string) => void;
  /** Absent: the host has no hall passes. Needs `snapshot.hallPass`. */
  hallPass?: HallPassActions;
  /** Absent: the host has no peeks. Needs `snapshot.peek`. */
  peek?: PeekActions;
}) {
  const websites = websiteSupport(snapshot);
  const compact = useCompact();
  const confirmed = enforcementConfirmed(snapshot);
  useNow(30_000);
  const [search, setSearch] = useState("");
  const live = onRetreats
    ? snapshot.retreats.filter((r) => r.state === "active")
    : [];
  const groups = byNow(snapshot.groups, groupNow);
  const retreatGroups = byNow(snapshot.retreatGroups ?? [], (r) => r.now);
  const total = groups.length + retreatGroups.length;
  const match = (name: string) =>
    !search || name.toLowerCase().includes(search.toLowerCase());
  const presets = onPreset ? (snapshot.presets ?? []) : [];
  const note = unenforcedNote(snapshot);
  const blocking = [
    ...groups.filter(groupEnforced).map(groupNow),
    ...retreatGroups
      .filter((r) => retreatGroupEnforced(r, snapshot))
      .map((r) => r.now),
  ].some((n) => isBlockingState(n.state));
  const prominent = needsAttention(snapshot, !!onEnforcement);
  const device = (
    <DeviceStatus
      snapshot={snapshot}
      busy={busy}
      prominent={prominent}
      onEnforcement={onEnforcement}
      onAction={onAction}
      onDiagnostics={onDiagnostics}
    />
  );
  const lockdownLabel = snapshot.lockdown ? "Manage lockdowns" : "Lockdown";
  const pass = hallPass && snapshot.hallPass;
  const passState = pass ? hallPassAvailability(pass) : null;
  const passBack = pass ? nextBackText(pass) : null;
  const passActive = pass ? activeHallPassText(pass, snapshot.groups) : null;
  const hallPassAction = pass && passState && hallPass && (
    <div className="action-group" data-hall-pass-action>
      <button
        className="quick-action"
        disabled={busy || !passState.usable}
        onClick={hallPass.onOpen}
      >
        <DoorOpen size={15} aria-hidden="true" />
        {hallPassButtonText(pass)}
      </button>
      {(passState.reason || passBack) && (
        <p className="action-note">
          {passState.reason && (
            <span data-hall-pass-unavailable>{passState.reason}</span>
          )}
          {passBack && <span data-hall-pass-next>{passBack}</span>}
        </p>
      )}
    </div>
  );

  const peeks = peek && snapshot.peek;
  const peekState = peeks ? peekAvailability(peeks) : null;
  const peekNext = peeks ? nextPeekText(peeks) : null;
  const peekable = peeks ? peekChoices(snapshot.groups) : [];
  const peekAction = peeks && peekState && peek && (
    <div className="action-group" data-peek-action>
      <button
        className="quick-action"
        disabled={busy || !peekState.usable || !peekable.length}
        onClick={peek.onOpen}
      >
        <Eye size={15} aria-hidden="true" />
        {peekButtonText(peeks)}
      </button>
      <p
        className={
          peekState.usable && peekable.length ? "sr-only" : "action-note"
        }
      >
        {peekState.usable ? (
          <span data-peek-available>
            {peekable.length
              ? "Peek available"
              : "Peek available · nothing blocking it can pause"}
          </span>
        ) : (
          <>
            {peekState.reason && (
              <span data-peek-unavailable>{peekState.reason}</span>
            )}
            {peekNext && <span data-peek-next>{peekNext}</span>}
          </>
        )}
      </p>
    </div>
  );
  // A row offers a one-tap peek only while the host says yes to both.
  const rowPeek = (g: Group) =>
    peeks && peek && peekState?.usable && g.peekEligible?.ok === true
      ? {
          label: peekRowLabel(g.name, peeks.minutes),
          hint: `${peeks.minutes}-minute peek · ends on its own`,
          onPeek: () => peek.onPeek([g.id]),
        }
      : undefined;

  const groupsPanel = (
    <section className="object-panel" aria-label="Blocking Groups">
      <header className="panel-heading">
        <h2>Blocking groups</h2>
        <span className="count-badge">{total}</span>
        {!compact && (onNew || (presets.length > 0 && total > 0)) && (
          <div className="group-actions">
            {presets.length > 0 && total > 0 && (
              <PresetMenu
                presets={presets}
                disabled={busy}
                onPick={(p) => onPreset?.(p)}
              />
            )}
            {onNew && (
              <button className="primary" disabled={busy} onClick={onNew}>
                <Plus size={15} weight="bold" aria-hidden="true" />
                New blocking group
              </button>
            )}
          </div>
        )}
      </header>
      {total === 0 && snapshot.workspaceUnavailable ? (
        // No groups arrived because the workspace could not be read, not
        // because there are none: never invite starting from scratch.
        <p className="panel-empty" data-workspace-empty>
          Your groups cannot be shown until this device reconnects to its
          blocking service.
        </p>
      ) : total === 0 ? (
        presets.length ? (
          <PresetGrid
            presets={presets}
            disabled={busy}
            onPick={(p) => onPreset?.(p)}
            onCustom={onNew}
          />
        ) : (
          <p className="panel-empty">
            {websites
              ? "Create a Blocking Group to choose apps, websites and when they are blocked."
              : "Create a Blocking Group to choose apps and when they are blocked."}
          </p>
        )
      ) : (
        <>
          {total > 4 && (
            <div className="group-search">
              <input
                type="search"
                aria-label="Find a Blocking Group"
                placeholder="Find a Blocking Group"
                value={search}
                onChange={(e) => setSearch(e.target.value)}
              />
            </div>
          )}
          {groups
            .filter((g) => match(g.name))
            .map((g) => (
              <GroupRow
                key={g.id}
                group={g}
                note={note}
                busy={busy}
                websites={websites}
                onEdit={() => edit(g)}
                access={
                  onAccess && onCancelAccess
                    ? {
                        onRequest: () => onAccess(g),
                        onCancel: () => onCancelAccess(g.id),
                      }
                    : undefined
                }
                peek={rowPeek(g)}
              />
            ))}
          {retreatGroups
            .filter((g) => match(g.name))
            .map((g) => (
              <RetreatGroupRow
                key={g.id}
                group={g}
                enforced={retreatGroupEnforced(g, snapshot)}
                note={note}
                busy={busy}
                onOpen={() => onRetreats?.()}
                onAccess={onRetreatAccess && (() => onRetreatAccess(g))}
              />
            ))}
          {!!search &&
            ![...groups, ...retreatGroups].some((g) => match(g.name)) && (
              <p className="panel-empty">
                No matching groups. Try a different name.
              </p>
            )}
        </>
      )}
      {compact && total > 0 && onNew && (
        <button className="add-row" disabled={busy} onClick={onNew}>
          <Plus size={14} weight="bold" aria-hidden="true" /> New blocking group
        </button>
      )}
    </section>
  );

  const retreatsPanel = live.length > 0 && (
    <section className="object-panel" aria-label="Running retreats">
      <header className="panel-heading">
        <h2>Running retreats</h2>
        <span className="count-badge">{live.length}</span>
      </header>
      {live.map((r) => (
        <button
          // Styled as blocking only while the host confirms enforcement.
          className={`object-row${confirmed ? " is-blocking" : " not-enforced"}`}
          key={r.id}
          onClick={onRetreats}
        >
          <span className="state-bar" aria-hidden="true" />
          <span className="row-copy">
            <strong>{r.name}</strong>
            <span className="row-headline">
              Ends {relativeMoment(r.endsAt)}
            </span>
            <small>{r.groupNames.join(" · ")}</small>
            {r.detail && <small data-retreat-detail>{r.detail}</small>}
            <span className="chip">{changePolicyText(r.changePolicyLabel)}</span>
          </span>
          <ArrowUpRight size={14} weight="bold" aria-hidden="true" />
        </button>
      ))}
    </section>
  );

  return (
    <>
      {pass?.active && passActive && hallPass && (
        <div
          className="banner hall-pass-banner"
          role="status"
          data-hall-pass-active
        >
          <div className="hall-pass-banner-copy">
            <strong>{passActive}</strong>
            {pass.active.reason && (
              <small data-hall-pass-explanation>“{pass.active.reason}”</small>
            )}
            <small>
              Ending it now does not give the pass back. Other devices keep
              blocking.
            </small>
          </div>
          <button className="primary" disabled={busy} onClick={hallPass.onEnd}>
            End now
          </button>
        </div>
      )}
      {peeks?.active && <PeekBanner peek={peeks} groups={snapshot.groups} />}
      <header className="now-header">
        <div className="now-status">
          {blocking && (
            <ShieldCheck size={28} weight="duotone" aria-hidden="true" />
          )}
          <div>
            <h1>{nowHeadline(snapshot)}</h1>
            <p className="heading-detail" data-testid="dashboard-next-change">
              {nextLine(snapshot)}
            </p>
            {snapshot.lockdown && (
              <p className="row-badge" data-lockdown>
                <ShieldCheck size={13} aria-hidden="true" /> Lockdown:{" "}
                {snapshot.lockdown.groupNames.join(", ")} · ends{" "}
                {relativeMoment(snapshot.lockdown.endsAt)}
              </p>
            )}
          </div>
        </div>
        {(onLockdown || hallPassAction || peekAction) && (
          <div className="quick-actions">
            {onLockdown && (
              <button
                className="quick-action"
                disabled={busy}
                onClick={onLockdown}
              >
                <ShieldCheck size={16} aria-hidden="true" />
                {lockdownLabel}
              </button>
            )}
            {hallPassAction}
            {peekAction}
          </div>
        )}
      </header>
      {prominent && device}
      <div className={`dashboard-columns${retreatsPanel ? "" : " single"}`}>
        {groupsPanel}
        {retreatsPanel}
      </div>
      {total > 0 && (
        <ScheduleLanes
          snapshot={snapshot}
          initiallyOpen={!compact}
          onSelect={(id) => {
            const g = snapshot.groups.find((v) => v.id === id);
            if (g) edit(g);
            else onRetreats?.();
          }}
        />
      )}
      <BypassPanel
        snapshot={snapshot}
        initiallyOpen={!compact}
        onHistory={onHistory}
      />
      {!prominent && device}
    </>
  );
}
