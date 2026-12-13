import { useState } from "react";
import {
  ArrowUpRight,
  DoorOpen,
  Plus,
  ShieldCheck,
} from "@phosphor-icons/react";
import type { Group, Preset, Snapshot } from "./contract.ts";
import {
  byNow,
  changePolicyText,
  enforcementConfirmed,
  groupEnforced,
  groupNow,
  isBlockingState,
  nextLine,
  nowHeadline,
  relativeMoment,
  retreatGroupEnforced,
  unenforcedNote,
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
  onCancelAccess,
  hallPass,
}: {
  snapshot: Snapshot;
  busy: boolean;
  edit(group: Group): void;
  onNew?: () => void;
  onPreset?: (p: Preset) => void;
  /** Absent: the host has no retreats, so nothing about them is shown. */
  onRetreats?: () => void;
  onLockdown?: () => void;
  onHistory(id: string): void;
  onEnforcement?: () => void;
  onAction?: (id: string) => void;
  onDiagnostics?: () => void;
  /** Absent: the host has no temporary access. */
  onAccess?: (group: Group) => void;
  onCancelAccess?: (groupID: string) => void;
  /** Absent: the host has no hall passes. Needs `snapshot.hallPass`. */
  hallPass?: HallPassActions;
}) {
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
    <div className="hall-pass-action" data-hall-pass-action>
      <button
        className="hall-pass-button"
        disabled={busy || !passState.usable}
        onClick={hallPass.onOpen}
      >
        <DoorOpen size={15} aria-hidden="true" />
        {hallPassButtonText(pass)}
      </button>
      {(passState.reason || passBack) && (
        <p className="hall-pass-note">
          {passState.reason && (
            <span data-hall-pass-unavailable>{passState.reason}</span>
          )}
          {passBack && <span data-hall-pass-next>{passBack}</span>}
        </p>
      )}
    </div>
  );

  const groupsPanel = (
    <section className="object-panel" aria-label="Blocking Groups">
      <header className="panel-heading">
        <h2>Blocking Groups</h2>
        <span className="count-badge">{total}</span>
      </header>
      {total === 0 ? (
        presets.length ? (
          <PresetGrid
            presets={presets}
            disabled={busy}
            onPick={(p) => onPreset?.(p)}
            onCustom={onNew}
          />
        ) : (
          <p className="panel-empty">
            Create a Blocking Group to choose apps, websites and when they are
            blocked.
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
                onEdit={() => edit(g)}
                access={
                  onAccess && onCancelAccess
                    ? {
                        onRequest: () => onAccess(g),
                        onCancel: () => onCancelAccess(g.id),
                      }
                    : undefined
                }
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
                onOpen={() => onRetreats?.()}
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
          </span>
          <span className="chip">{changePolicyText(r.changePolicyLabel)}</span>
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
      <header
        className={`now-header${compact ? " hero" : ""}${compact && blocking ? " is-blocking" : ""}`}
      >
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
        {compact && onLockdown && (
          <button className="hero-button" disabled={busy} onClick={onLockdown}>
            <ShieldCheck size={15} aria-hidden="true" />
            {lockdownLabel}
          </button>
        )}
        {hallPassAction}
      </header>
      {prominent && device}
      <div className={`dashboard-columns${retreatsPanel ? "" : " single"}`}>
        {groupsPanel}
        {retreatsPanel}
      </div>
      {!compact && (onNew || presets.length > 0 || onLockdown) && (
        <div className="dashboard-actions">
          {onNew && (
            <button className="primary" disabled={busy} onClick={onNew}>
              New blocking group
            </button>
          )}
          {presets.length > 0 && total > 0 && (
            <PresetMenu
              presets={presets}
              disabled={busy}
              onPick={(p) => onPreset?.(p)}
            />
          )}
          <span className="spacer" />
          {onLockdown && (
            <button disabled={busy} onClick={onLockdown}>
              {lockdownLabel}
            </button>
          )}
        </div>
      )}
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
