import { useEffect, useRef, useState } from "react";
import type {
  Adapter,
  Command,
  Group,
  Preset,
  Reply,
  Retreat,
} from "./contract.ts";
import { isDiagnosticsReport, isDomainCategories } from "./contract.ts";
import { ConfirmDialog } from "./components.tsx";
import { GroupEditor, newGroup } from "./GroupEditor.tsx";
import { AccessDialog } from "./AccessDialog.tsx";
import { AddGroupsDialog } from "./AddGroupsDialog.tsx";
import { HallPassDialog } from "./HallPassDialog.tsx";
import { BonusPeekDialog, PeekDialog } from "./PeekDialog.tsx";
import { ChallengeDialog } from "./ChallengeDialog.tsx";
import { LockdownDialog } from "./LockdownDialog.tsx";
import { DiagnosticsDialog } from "./DiagnosticsDialog.tsx";
import { RetreatDialog } from "./RetreatDialog.tsx";
import {
  newRetreatForm,
  retreatFormFrom,
  type RetreatForm,
} from "./retreat-form.ts";
import { History } from "./History.tsx";
import { Settings } from "./Settings.tsx";
import { DeviceSetupDialog } from "./DeviceRules.tsx";
import { Dashboard } from "./Dashboard.tsx";
import { RetreatList } from "./RetreatList.tsx";
import { Navigation, Sidebar, TopBar, type Page } from "./Shell.tsx";
import { useCompact } from "./hooks.ts";
import { useHost } from "./use-host.ts";
import {
  accessRequestChoices,
  moment,
  presetLock,
  websiteSupport,
} from "./presentation.ts";

/**
 * After a temporary-access passage, what actually happened, from the host's
 * own snapshot: when access opens and when it ends. Null for anything else,
 * or when the snapshot does not show the grant. True only up to `until`.
 */
function accessNotice(
  action: Command | null,
  reply: Reply,
): { text: string; until: string } | null {
  if (
    !reply.snapshot ||
    (action?.type !== "requestTemporaryAccess" &&
      action?.type !== "answerAccessRequest")
  )
    return null;
  const id = action.groupID;
  // A block-screen request can name a running Retreat's copy of a group.
  const group = reply.snapshot.groups.find((v) => v.id === id);
  const copy = reply.snapshot.retreatGroups?.find((v) => v.id === id);
  const g = group
    ? group
    : copy
      ? {
          accessOpensAt:
            copy.accessOpensAt ??
            (copy.now.state === "waiting" ? copy.now.changesAt : undefined),
          suspendedUntil:
            copy.suspendedUntil ??
            (copy.now.state === "paused" ? copy.now.changesAt : undefined),
        }
      : undefined;
  const ends = reply.snapshot.bypasses
    .filter((b) => b.groupID === id)
    .sort(
      (a, b) => Date.parse(b.startedAt) - Date.parse(a.startedAt),
    )[0]?.endsAt;
  if (g?.accessOpensAt && !g.suspendedUntil)
    return {
      until: g.accessOpensAt,
      text: `Access opens ${moment(g.accessOpensAt, new Date(), true)}${ends ? ` and ends ${moment(ends, new Date(), true)}` : ""}. Blocking continues until it opens; you can cancel before then.`,
    };
  // iOS: an app already open can keep drawing its block screen for minutes
  // after the shield is lifted, until it is relaunched.
  if (g?.suspendedUntil)
    return {
      until: g.suspendedUntil,
      text: `Access is open until ${moment(g.suspendedUntil)}. Blocking resumes on its own.${reply.snapshot.platform === "ios" ? " If the app still shows the block screen, close it in the app switcher and open it again." : ""}`,
    };
  return null;
}
/**
 * A group as saved, without the host's live state (status, pauses, unlock
 * progress, what can be requested now), so two snapshots can be compared for
 * "did anyone change this group?".
 */
function definition(g: Group | undefined): string {
  if (!g) return "";
  const {
    status: _status,
    detail: _detail,
    now: _now,
    unlock: _unlock,
    canEdit: _canEdit,
    suspendedUntil: _suspended,
    accessOpensAt: _opens,
    lockdownUntil: _lockdown,
    temporaryPassageWords: _words,
    // Another group's schedule ticking over changes this; it is not an edit.
    alsoBlockedBy: _overlap,
    hallPassEligible: _eligible,
    hallPassUntil: _hallPass,
    peekEligible: _peekEligible,
    peekAvailableAt: _peekAvailable,
    peekUntil: _peek,
    bonusPeek: _bonusPeek,
    // Follows whatever access is open on another group.
    batchAddable: _batch,
    ...saved
  } = g;
  const {
    durations: _durations,
    unavailableReason: _reason,
    ...temporary
  } = g.temporaryPolicy;
  return JSON.stringify({ ...saved, temporaryPolicy: temporary });
}
/** When a host message about a peek, hall pass or added groups stops being true. */
function messageEnds(action: Command | null, reply: Reply): string | undefined {
  const s = reply.snapshot;
  if (!s || !action) return undefined;
  if (action.type === "usePeek" || action.type === "useBonusPeek")
    return s.peek?.activePeeks?.find((p) => p.groupID === action.groupID)
      ?.endsAt;
  if (action.type === "useHallPass") return s.hallPass?.active?.endsAt;
  if (action.type === "addToTemporaryAccess")
    return s.groups
      .filter((g) => action.groupIDs.includes(g.id))
      .flatMap((g) => g.suspendedUntil ?? [])
      .sort((a, b) => Date.parse(b) - Date.parse(a))[0];
  return undefined;
}
/** A retreat as saved, without its live state (see `definition`). */
function retreatDefinition(r: Retreat | undefined): string {
  if (!r) return "";
  const {
    unlock: _unlock,
    canRequestEnd: _end,
    canEdit: _canEdit,
    detail: _detail,
    version: _version,
    ...saved
  } = r;
  return JSON.stringify(saved);
}

export function App({ connection }: { connection: Adapter | null }) {
  const host = useHost(connection);
  const {
    snapshot,
    shown,
    supports,
    request: send,
    busy,
    error,
    setError,
    notice,
    setNotice,
    challenge,
    setChallenge,
    challengeAction,
  } = host;
  // "Access is open until 5:01 PM" goes away once it is no longer true.
  const timedNotice = useRef<{ text: string; until: string } | null>(null);
  const request = async (command: Command) => {
    const action =
      command.type === "submitChallenge" ? challengeAction.current : command;
    const reply = await send(command);
    const until = reply?.message ? messageEnds(action, reply) : undefined;
    if (reply?.message && until)
      timedNotice.current = { text: reply.message, until };
    return reply;
  };
  const [page, showPage] = useState<Page>("Status");
  // A notice belongs to the screen it appeared on; do not carry it to the next.
  const setPage = (next: Page) => {
    setNotice("");
    showPage(next);
  };
  const compact = useCompact();
  const [editor, setEditor] = useState<Group | null>(null);
  const editorRevision = useRef("");
  /** The saved definition the open editor started from (see `definition`). */
  const editorBase = useRef("");
  /** Whether the iOS native app picker staged a selection in this editor session. */
  const editorPicked = useRef(false);
  /** The group (or Retreat copy) the access dialog is open for. */
  const [access, setAccess] = useState<string | null>(null);
  const [history, setHistory] = useState<{
    group: string;
    days?: number;
  } | null>(null);
  /** A locked preset waiting for "Add it" (one tap must not lock a group). */
  const [presetAsk, setPresetAsk] = useState<Preset | null>(null);
  const [lockdownOpen, setLockdownOpen] = useState(false);
  const [hallPassOpen, setHallPassOpen] = useState(false);
  const [peekOpen, setPeekOpen] = useState(false);
  /** The group whose bonus peek is waiting on its confirm step. */
  const [bonusFor, setBonusFor] = useState<string | null>(null);
  /** The anchor whose "Add groups" dialog is open. */
  const [addTo, setAddTo] = useState<string | null>(null);
  const [diagnosticsOpen, setDiagnosticsOpen] = useState(false);
  const [retreatForm, setRetreatForm] = useState<{
    form: RetreatForm;
    revision: string;
    retreat?: Retreat;
  } | null>(null);
  /** Opens a dialog without the last screen's messages (they used to carry over). */
  const open =
    <T,>(set: (v: T) => void) =>
    (v: T) => {
      setError("");
      setNotice("");
      set(v);
    };
  const edit = (group: Group) => {
    setError("");
    setNotice("");
    editorPicked.current = false;
    editorRevision.current = snapshot?.revision ?? "";
    editorBase.current = definition(
      snapshot?.groups.find((g) => g.id === group.id),
    );
    // Rows may come from the display view; the editor works on the host's own.
    setEditor(
      structuredClone(snapshot?.groups.find((g) => g.id === group.id) ?? group),
    );
  };
  /**
   * The editor's own unlock, re-lock and temporary-access steps are changes too, so the host
   * moves to a new revision. Keep editing on it only when the group's saved
   * definition is what the editor started from; if anything else changed it
   * meanwhile (a sync), keep the old revision so the host refuses the save
   * rather than overwrite that change.
   */
  const keepEditing = (reply: Reply | null) => {
    if (!reply?.snapshot) return;
    const next = reply.snapshot;
    setEditor((old) => {
      if (!old) return old;
      const live = next.groups.find((g) => g.id === old.id);
      if (!live || definition(live) !== editorBase.current) return old;
      editorRevision.current = next.revision;
      return { ...old, canEdit: live.canEdit };
    });
  };
  const revision = snapshot?.revision ?? "";
  const newBlockingGroup = supports("editGroups")
    ? () => edit(newGroup())
    : undefined;
  // Hosts that have not moved their lockdown or diagnostics screen yet still
  // open their own window from the bare command.
  const lockdown =
    supports("lockdown") && snapshot
      ? supports("lockdownForm")
        ? () => open(setLockdownOpen)(true)
        : () => void request({ type: "startLockdown", revision })
      : undefined;
  // Every host with retreats takes the whole form (`retreatForm`).
  const newRetreat =
    supports("retreats") && supports("retreatForm") && snapshot
      ? () => open(setRetreatForm)({ form: newRetreatForm(), revision })
      : undefined;
  // A running retreat may be edited only on a host that gates the weakening edits.
  const editable = (r: Retreat) =>
    !!r.canEdit &&
    (r.state === "draft" ||
      r.state === "scheduled" ||
      (r.state === "active" && supports("retreatChanges")));
  const editRetreat = (r: Retreat) =>
    supports("retreatForm") && snapshot && editable(r)
      ? () =>
          open(setRetreatForm)({
            form: retreatFormFrom(r),
            revision,
            retreat: r,
          })
      : undefined;
  /**
   * An unlock (or re-lock) is a change too, so the host moves to a new
   * revision. An open retreat edit continues on it only when the retreat as
   * saved is what the edit started from; if anything else changed it (a sync,
   * another device), the old revision stays so the host refuses the save
   * rather than overwrite that change.
   */
  const keepRetreatEditing = (reply: Reply | null) => {
    if (!reply?.snapshot) return;
    const next = reply.snapshot;
    setRetreatForm((old) => {
      if (!old?.retreat) return old;
      const live = next.retreats.find((r) => r.id === old.retreat!.id);
      if (!live || retreatDefinition(live) !== retreatDefinition(old.retreat))
        return old;
      return { ...old, revision: next.revision };
    });
  };
  const installPreset = (p: Preset) =>
    void request({ type: "installPreset", revision, presetID: p.id });
  const preset =
    supports("presets") && snapshot
      ? (p: Preset) =>
          // A preset with a lock is in force the moment it is added.
          p.lock === "none" ? installPreset(p) : open(setPresetAsk)(p)
      : undefined;
  const openHistory = (group: string, days?: number) =>
    open(setHistory)({ group, days });
  const hallPass =
    supports("hallPass") && snapshot?.hallPass
      ? {
          onOpen: () => open(setHallPassOpen)(true),
          onEnd: () => void request({ type: "endHallPass", revision }),
        }
      : undefined;
  const peek =
    supports("peek") && snapshot?.peek
      ? {
          onOpen: () => open(setPeekOpen)(true),
          onPeek: (groupID: string) =>
            void request({ type: "usePeek", revision, groupID }),
          ...(supports("bonusPeek")
            ? { onBonus: (groupID: string) => open(setBonusFor)(groupID) }
            : {}),
        }
      : undefined;
  const diagnostics = supports("diagnostics")
    ? supports("diagnosticsReport")
      ? () => open(setDiagnosticsOpen)(true)
      : () => void request({ type: "diagnostics" })
    : undefined;
  const exportReport =
    supports("diagnosticsExport") && connection
      ? async (names: boolean) => {
          // Like copying: read-only, outside `request`, never disables the page.
          try {
            const reply = await connection.send({
              type: "exportDiagnostics",
              names,
            });
            return reply.message ?? "Exported the report.";
          } catch (e) {
            return e instanceof Error ? e.message : null;
          }
        }
      : undefined;
  const recreateRetreat =
    supports("recreateRetreat") && snapshot
      ? (r: Retreat) =>
          void request({
            type: "recreateRetreat",
            revision,
            retreatID: r.id,
          }).then((reply) => reply && showPage("Retreats"))
      : undefined;
  /** The block-screen request the answer dialog is open for. */
  const [accessRequestOpen, setAccessRequestOpen] = useState<string | null>(
    null,
  );
  const answering = useRef<string | null>(null);
  // "Decide later" hides the setup question for this session only.
  const [deviceSetupLater, setDeviceSetupLater] = useState(false);
  /** Some dialog is open; the device-setup question waits for it. */
  const modalOpen =
    !!editor ||
    !!access ||
    !!history ||
    lockdownOpen ||
    diagnosticsOpen ||
    hallPassOpen ||
    peekOpen ||
    !!addTo ||
    !!bonusFor ||
    !!retreatForm ||
    !!presetAsk ||
    !!accessRequestOpen;
  // A dialog's error goes with it; it says nothing about the page behind.
  const dialogOpen = modalOpen || !!challenge;
  const dialogWasOpen = useRef(false);
  useEffect(() => {
    if (dialogWasOpen.current && !dialogOpen) setError("");
    dialogWasOpen.current = dialogOpen;
  }, [dialogOpen]);
  useEffect(() => {
    const timed = timedNotice.current;
    if (timed && notice === timed.text && Date.now() >= Date.parse(timed.until))
      setNotice("");
  }, [snapshot, notice]);
  const deviceSetup =
    supports("deviceRules") &&
    snapshot?.deviceRules?.setupPending &&
    !deviceSetupLater
      ? snapshot.deviceRules
      : null;
  const accessRequest = supports("accessRequests")
    ? snapshot?.accessRequest
    : undefined;
  const requestGroups =
    accessRequest && snapshot
      ? accessRequestChoices(snapshot, accessRequest.groupIDs)
      : [];
  // The request can expire, or be replaced by a newer one, while its dialog is
  // open: close it and say so, rather than vanish (and reopen by itself for
  // the next request).
  useEffect(() => {
    if (!accessRequestOpen || accessRequest?.id === accessRequestOpen) return;
    setAccessRequestOpen(null);
    if (answering.current !== accessRequestOpen)
      setNotice("That block-screen request expired, so nothing was granted.");
  }, [accessRequestOpen, accessRequest?.id]);
  // A host without retreats has no Retreats page (History keeps the bypasses).
  const pages: Page[] = (["Status", "Retreats", "History"] as Page[]).filter(
    (p) => p !== "Retreats" || supports("retreats"),
  );
  const navigation = (
    <Navigation
      pages={compact ? [...pages, "Settings"] : pages}
      page={page}
      compact={compact}
      onPage={setPage}
    />
  );
  const refresh = connection && (
    <button
      className="link"
      disabled={busy}
      onClick={() => void request({ type: "snapshot" })}
    >
      Refresh status
    </button>
  );
  const dropped = host.dropped;
  const websites = snapshot ? websiteSupport(snapshot) : true;
  /** The live group or Retreat copy the access dialog is for. */
  const accessGroup =
    access && snapshot
      ? (snapshot.groups.find((g) => g.id === access) ??
        accessRequestChoices(snapshot, [access])[0])
      : undefined;
  return (
    <div
      className={`app-shell${compact ? " compact" : ""}`}
      // A stable "the first status has arrived" marker for host smoke tests.
      data-holdfast-ready={snapshot ? "1" : undefined}
    >
      {snapshot?.platform === "preview" && (
        <div className="app-toolbar">
          <span>
            <b>UI preview</b> Enforcement and iCloud writes are disabled
          </span>
        </div>
      )}
      {compact ? (
        <TopBar
          page={page}
          busy={busy}
          add={
            page === "Status" && snapshot
              ? {
                  onLockdown: lockdown,
                  onNewGroup: newBlockingGroup,
                  onNewRetreat: newRetreat,
                  presets: snapshot.presets ?? [],
                  onPreset: preset,
                }
              : undefined
          }
        />
      ) : (
        <Sidebar navigation={navigation} page={page} onPage={setPage} />
      )}
      <main id="main">
        {(page !== "Status" || !snapshot) && !compact && (
          <header className="page-heading">
            <h1>{page === "Status" ? "Dashboard" : page}</h1>
          </header>
        )}
        {error && (
          <div role="alert" className="banner error">
            {error}
            {refresh}
          </div>
        )}
        {host.statusStale && snapshot && (
          <div role="alert" className="banner error" data-status-stale>
            Live status could not be refreshed. Blocking is not confirmed;
            reconnect before making changes.
            {refresh}
          </div>
        )}
        {snapshot?.workspaceUnavailable && (
          <div role="alert" className="banner error" data-workspace-unavailable>
            This device cannot reach its blocking service right now, so what is
            blocked cannot be confirmed. Reconnecting…
            {snapshot.groups.length === 0 && !!shown?.groups.length
              ? " The groups shown are the last ones it reported."
              : ""}
            {refresh}
          </div>
        )}
        {snapshot?.errorMessage && snapshot.errorMessage !== error && (
          <div role="alert" className="banner error" data-host-error>
            {snapshot.errorMessage}
            {(snapshot.platform === "macos" || snapshot.platform === "ios") && (
              <button
                type="button"
                className="banner-button"
                disabled={busy}
                onClick={() => void request({ type: "dismissError" })}
              >
                Dismiss
              </button>
            )}
          </div>
        )}
        {dropped.length > 0 && (
          <div role="alert" className="banner warning" data-dropped-groups>
            {dropped.length === 1
              ? `“${dropped[0]}” cannot be shown`
              : `${dropped.length} groups cannot be shown (${dropped.map((n) => `“${n}”`).join(", ")})`}
            : this device sent {dropped.length === 1 ? "it" : "them"} in a form
            this screen cannot read. What the device enforces is unchanged; only
            this screen is missing {dropped.length === 1 ? "it" : "them"}.
          </div>
        )}
        {notice && (
          <div role="status" className="banner">
            {notice}
          </div>
        )}
        {!snapshot && !error && <p role="status">Connecting to this device…</p>}
        {accessRequest && snapshot && (
          <div role="status" className="banner access-request">
            <span>
              A block screen asked for more time
              {accessRequest.minutes
                ? ` (${accessRequest.minutes} minutes)`
                : ""}
              .
            </span>
            <span className="actions">
              <button
                className="primary"
                disabled={busy || !requestGroups.length}
                onClick={() => {
                  setError("");
                  answering.current = null;
                  setAccessRequestOpen(accessRequest.id);
                }}
              >
                Answer…
              </button>
              <button
                disabled={busy}
                onClick={() =>
                  void request({
                    type: "dismissAccessRequest",
                    requestID: accessRequest.id,
                  })
                }
              >
                Dismiss
              </button>
            </span>
          </div>
        )}
        {snapshot && shown && (
          <>
            {page === "Status" && (
              <Dashboard
                snapshot={shown}
                busy={busy}
                edit={edit}
                onNew={newBlockingGroup}
                onPreset={preset}
                onRetreats={
                  supports("retreats") ? () => setPage("Retreats") : undefined
                }
                onLockdown={lockdown}
                onHistory={openHistory}
                onDiagnostics={diagnostics}
                onAccess={
                  supports("temporaryAccess")
                    ? (g) => open(setAccess)(g.id)
                    : undefined
                }
                onAddGroups={
                  supports("batchAccess") && supports("temporaryAccess")
                    ? (anchorID) => open(setAddTo)(anchorID)
                    : undefined
                }
                onRetreatAccess={
                  supports("temporaryAccess")
                    ? (r) => open(setAccess)(r.id)
                    : undefined
                }
                onCancelAccess={
                  supports("temporaryAccess")
                    ? (groupID) =>
                        void request({
                          type: "cancelTemporaryAccess",
                          revision,
                          groupID,
                        })
                    : undefined
                }
                onAction={(id) =>
                  void request({ type: "enforcementAction", revision, id })
                }
                hallPass={hallPass}
                peek={peek}
                onEnforcement={
                  supports("enforcementControl")
                    ? () =>
                        void request({
                          type: "setEnforcement",
                          revision,
                          enabled: !snapshot.enforcementEnabled,
                        })
                    : undefined
                }
              />
            )}
            {/* Without retreats, History is the bypass history itself. */}
            {page === "History" && !supports("retreats") && (
              <History snapshot={snapshot} initialGroup="all" inline />
            )}
            {supports("retreats") &&
              (page === "Retreats" || page === "History") && (
                <RetreatList
                  snapshot={shown}
                  past={page === "History"}
                  busy={busy}
                  onNew={newRetreat}
                  onEdit={editRetreat}
                  onRecreate={recreateRetreat}
                  onRequestEnd={(r) =>
                    void request({
                      type: "requestRetreatEnd",
                      revision,
                      retreatID: r.id,
                    })
                  }
                  onHistory={() => openHistory("all")}
                />
              )}
            {page === "Settings" && (
              <Settings
                snapshot={snapshot}
                busy={busy}
                send={request}
                onDiagnostics={diagnostics}
              />
            )}
          </>
        )}
      </main>
      {compact && <div className="tab-bar">{navigation}</div>}
      {editor && snapshot && (
        <GroupEditor
          group={editor}
          isNew={!snapshot.groups.some((g) => g.id === editor.id)}
          live={snapshot.groups.find((g) => g.id === editor.id)}
          canSave={supports("editGroups")}
          canPick={supports("pickApplications")}
          details={supports("groupDetails")}
          otherTargets={supports("otherTargets")}
          dailyLimit={supports("dailyLimit")}
          hallPass={supports("hallPass")}
          peek={supports("peek")}
          notice={notice}
          onClassify={
            supports("classifyWebsites")
              ? async (domains) => {
                  const reply = await request({
                    type: "classifyWebsites",
                    domains,
                  });
                  return reply && isDomainCategories(reply.classified)
                    ? reply.classified
                    : null;
                }
              : undefined
          }
          onCancelUnlock={
            supports("cancelUnlock")
              ? async () => {
                  // Re-locking is a change; keep editing on the new revision.
                  keepEditing(
                    await request({
                      type: "cancelGroupUnlock",
                      revision: editorRevision.current,
                      groupID: editor.id,
                    }),
                  );
                }
              : undefined
          }
          onAccess={
            supports("temporaryAccess") &&
            snapshot.groups.some((g) => g.id === editor.id)
              ? () => open(setAccess)(editor.id)
              : undefined
          }
          websiteSupport={websites}
          onDelete={
            snapshot.groups.some((g) => g.id === editor.id)
              ? async () => {
                  if (
                    await request({
                      type: "deleteGroup",
                      revision: editorRevision.current,
                      groupID: editor.id,
                    })
                  )
                    setEditor(null);
                }
              : undefined
          }
          busy={busy}
          error={error}
          onClose={() => {
            if (editorPicked.current && snapshot.platform === "ios") {
              void connection
                ?.send({ type: "discardGroupSelection", groupID: editor.id })
                .catch(() => {});
            }
            editorPicked.current = false;
            setEditor(null);
          }}
          onPick={async () => {
            const reply = await request({
              type: "pickApplications",
              groupID: editor.id,
            });
            if (reply && snapshot.platform === "ios") {
              editorPicked.current = true;
            }
            return reply;
          }}
          onUnlock={() =>
            void request({
              type: "requestGroupUnlock",
              revision: editorRevision.current,
              groupID: editor.id,
            })
          }
          onSave={async (group) => {
            if (
              await request({
                type: "saveGroup",
                revision: editorRevision.current,
                group,
              })
            )
              setEditor(null);
          }}
        />
      )}
      {accessGroup && snapshot && (
        <AccessDialog
          // The live group, so what it offers follows the host's updates.
          group={accessGroup}
          busy={busy}
          error={error}
          notice={notice}
          onClose={() => setAccess(null)}
          // Batch only for a Blocking Group of this device, never a Retreat copy.
          others={
            supports("batchAccess") &&
            snapshot.groups.some((g) => g.id === accessGroup.id)
              ? snapshot.groups
              : undefined
          }
          onSubmit={async (minutes, reason, reflection, _id, groupIDs) => {
            if (
              await request({
                type: "requestTemporaryAccess",
                revision,
                groupID: accessGroup.id,
                ...(groupIDs ? { groupIDs } : {}),
                minutes,
                reason,
                reflection,
              })
            )
              setAccess(null);
          }}
        />
      )}
      {hallPassOpen && snapshot?.hallPass && supports("hallPass") && (
        <HallPassDialog
          snapshot={snapshot}
          busy={busy}
          error={error}
          onClose={() => setHallPassOpen(false)}
          onSubmit={async (groupIDs, minutes, reason) => {
            if (
              await request({
                type: "useHallPass",
                revision,
                groupIDs,
                minutes,
                reason,
              })
            )
              setHallPassOpen(false);
          }}
        />
      )}
      {peekOpen && snapshot?.peek && supports("peek") && (
        <PeekDialog
          snapshot={snapshot}
          busy={busy}
          error={error}
          onClose={() => setPeekOpen(false)}
          onPeek={async (groupID) => {
            if (await request({ type: "usePeek", revision, groupID }))
              setPeekOpen(false);
          }}
          onBonus={
            supports("bonusPeek")
              ? async (groupID) => {
                  if (
                    await request({ type: "useBonusPeek", revision, groupID })
                  )
                    setPeekOpen(false);
                }
              : undefined
          }
        />
      )}
      {bonusFor && snapshot?.peek && supports("bonusPeek") && (
        <BonusPeekDialog
          snapshot={snapshot}
          groupID={bonusFor}
          busy={busy}
          error={error}
          onClose={() => setBonusFor(null)}
          onConfirm={async (groupID) => {
            if (await request({ type: "useBonusPeek", revision, groupID }))
              setBonusFor(null);
          }}
        />
      )}
      {addTo && snapshot && supports("batchAccess") && (
        <AddGroupsDialog
          snapshot={snapshot}
          anchorGroupID={addTo}
          busy={busy}
          error={error}
          onClose={() => setAddTo(null)}
          onSubmit={async (groupIDs) => {
            if (
              await request({
                type: "addToTemporaryAccess",
                revision,
                anchorGroupID: addTo,
                groupIDs,
              })
            )
              setAddTo(null);
          }}
        />
      )}
      {lockdownOpen && snapshot && (
        <LockdownDialog
          snapshot={snapshot}
          busy={busy}
          error={error}
          notice={notice}
          onClose={() => setLockdownOpen(false)}
          onEnd={async (sessionID) => {
            // The passage dialog takes over; one modal at a time.
            if (await request({ type: "endLockdown", revision, sessionID }))
              setLockdownOpen(false);
          }}
          onSubmit={async (groupIDs, hours, lock) => {
            if (
              await request({
                type: "startLockdown",
                revision,
                groupIDs,
                hours,
                ...(lock ? { lock } : {}),
              })
            )
              setLockdownOpen(false);
          }}
        />
      )}
      {retreatForm && snapshot && (
        <RetreatDialog
          snapshot={snapshot}
          initial={retreatForm.form}
          choices={retreatForm.retreat?.groupChoices ?? snapshot.groups}
          status={
            retreatForm.retreat?.state === "draft" ||
            retreatForm.retreat?.state === "scheduled" ||
            retreatForm.retreat?.state === "active"
              ? retreatForm.retreat.state
              : undefined
          }
          unlock={
            snapshot.retreats.find((r) => r.id === retreatForm.retreat?.id)
              ?.unlock
          }
          onRequestUnlock={
            retreatForm.retreat && supports("retreatChanges")
              ? async () => {
                  keepRetreatEditing(
                    await request({
                      type: "requestRetreatUnlock",
                      revision,
                      retreatID: retreatForm.retreat!.id,
                    }),
                  );
                }
              : undefined
          }
          onCancelUnlock={
            retreatForm.retreat && supports("cancelUnlock")
              ? async () => {
                  keepRetreatEditing(
                    await request({
                      type: "cancelRetreatUnlock",
                      revision,
                      retreatID: retreatForm.retreat!.id,
                    }),
                  );
                }
              : undefined
          }
          busy={busy}
          error={error}
          notice={notice}
          onClose={() => setRetreatForm(null)}
          onSubmit={async (retreat) => {
            // An edit keeps the revision it opened on, so a change made in
            // between is refused by the host rather than silently overwritten.
            // A new retreat has nothing to overwrite; the host still checks
            // every group it names.
            if (
              await request({
                type: "saveRetreat",
                revision: retreatForm.retreat ? retreatForm.revision : revision,
                retreat,
              })
            ) {
              setRetreatForm(null);
              // Keep the host's confirmation visible on the page it describes.
              showPage("Retreats");
            }
          }}
        />
      )}
      {diagnosticsOpen && connection && (
        <DiagnosticsDialog
          onClose={() => setDiagnosticsOpen(false)}
          // Read-only and outside `request`: a report must not disable the
          // dashboard or replace a message someone is reading.
          load={async (names) => {
            try {
              const reply = await connection.send({
                type: "diagnostics",
                names,
              });
              return isDiagnosticsReport(reply.diagnostics)
                ? reply.diagnostics
                : null;
            } catch {
              return null;
            }
          }}
          exportReport={exportReport}
          copy={async (names) => {
            try {
              const reply = await connection.send({
                type: "diagnostics",
                names,
                copy: true,
              });
              return reply.message ?? "Copied the report.";
            } catch {
              return null;
            }
          }}
        />
      )}
      {accessRequestOpen &&
        accessRequest?.id === accessRequestOpen &&
        snapshot &&
        requestGroups[0] && (
          <AccessDialog
            group={requestGroups[0]}
            choices={requestGroups}
            fixedMinutes={accessRequest.minutes}
            intro="A block screen asked for more time. Choose the group it is for; you will type a passage next, and your device checks it before anything opens."
            busy={busy}
            error={error}
            onClose={() => setAccessRequestOpen(null)}
            onSubmit={async (minutes, reason, reflection, groupID) => {
              answering.current = accessRequest.id;
              if (
                await request({
                  type: "answerAccessRequest",
                  revision,
                  requestID: accessRequest.id,
                  groupID,
                  minutes,
                  reason,
                  reflection,
                })
              )
                setAccessRequestOpen(null);
            }}
          />
        )}
      {deviceSetup && snapshot && !challenge && !modalOpen && (
        <DeviceSetupDialog
          snapshot={snapshot}
          rules={deviceSetup}
          send={request}
          busy={busy}
          error={error}
          onLater={() => {
            setError("");
            setDeviceSetupLater(true);
          }}
        />
      )}
      {history && snapshot && (
        <History
          snapshot={snapshot}
          initialGroup={history.group}
          initialRange={history.days}
          onClose={() => setHistory(null)}
        />
      )}
      {presetAsk && snapshot && (
        <ConfirmDialog
          title={`Add “${presetAsk.name}”?`}
          message={`${presetAsk.summary} It is added switched on and starts blocking on its schedule, with its lock (${presetLock(presetAsk.lock).toLowerCase()}) already in force: making it stricter saves right away, but loosening it, switching it off or deleting it needs that lock first.`}
          confirm="Add it"
          busy={busy}
          onCancel={() => setPresetAsk(null)}
          onConfirm={() => {
            const p = presetAsk;
            setPresetAsk(null);
            installPreset(p);
          }}
        />
      )}
      {challenge && (
        <ChallengeDialog
          challenge={challenge}
          groups={snapshot?.groups}
          busy={busy}
          error={error}
          ended={host.challengeEnded}
          onClose={() => {
            setError("");
            setChallenge(null);
          }}
          onRequestNew={
            challengeAction.current && snapshot
              ? async () => {
                  // The same request again, on the current revision.
                  const original = challengeAction.current!;
                  const reply = await request(
                    "revision" in original
                      ? ({ ...original, revision } as Command)
                      : original,
                  );
                  // Answered without a passage (already done, or refused):
                  // the old passage is of no further use.
                  if (reply && !reply.challenge) setChallenge(null);
                }
              : undefined
          }
          onSubmit={async (typed) => {
            const reply = await request({
              type: "submitChallenge",
              challengeID: challenge.id,
              typed,
            });
            if (reply) {
              setChallenge(null);
              const done = accessNotice(challengeAction.current, reply);
              if (done) {
                timedNotice.current = done;
                setNotice(done.text);
              }
              const action = challengeAction.current;
              if (action?.type === "requestRetreatUnlock")
                keepRetreatEditing(reply);
              // An unlock or a temporary-access grant made from the open
              // editor must not make its Save fail on a stale revision.
              if (
                (action?.type === "requestGroupUnlock" ||
                  action?.type === "requestTemporaryAccess") &&
                action.groupID === editor?.id
              )
                keepEditing(reply);
            }
          }}
        />
      )}
    </div>
  );
}
