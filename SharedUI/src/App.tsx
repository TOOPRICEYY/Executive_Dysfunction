import { useEffect, useRef, useState } from "react";
import type { Adapter, Command, Group, Reply, Retreat } from "./contract.ts";
import { isDiagnosticsReport, isDomainCategories } from "./contract.ts";
import { SectionHeading } from "./components.tsx";
import { GroupEditor, newGroup } from "./GroupEditor.tsx";
import { AccessDialog } from "./AccessDialog.tsx";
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
import { accessRequestChoices, moment } from "./presentation.ts";

/**
 * After a temporary-access passage, what actually happened, from the host's
 * own snapshot: when access opens and when it ends. Null for anything else,
 * or when the snapshot does not show the grant.
 */
function accessNotice(action: Command | null, reply: Reply): string | null {
  if (
    !reply.snapshot ||
    (action?.type !== "requestTemporaryAccess" &&
      action?.type !== "answerAccessRequest")
  )
    return null;
  const id = action.groupID;
  const g = reply.snapshot.groups.find((v) => v.id === id);
  const ends = reply.snapshot.bypasses
    .filter((b) => b.groupID === id)
    .sort(
      (a, b) => Date.parse(b.startedAt) - Date.parse(a.startedAt),
    )[0]?.endsAt;
  if (g?.accessOpensAt && !g.suspendedUntil)
    return `Access opens ${moment(g.accessOpensAt, new Date(), true)}${ends ? ` and ends ${moment(ends, new Date(), true)}` : ""}. Blocking continues until it opens; you can cancel before then.`;
  // iOS: an app already open can keep drawing its block screen for minutes
  // after the shield is lifted, until it is relaunched.
  if (g?.suspendedUntil)
    return `Access is open until ${moment(g.suspendedUntil)}. Blocking resumes on its own.${reply.snapshot.platform === "ios" ? " If the app still shows the block screen, close it in the app switcher and open it again." : ""}`;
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
    hallPassEligible: _eligible,
    hallPassUntil: _hallPass,
    peekEligible: _peekEligible,
    peekAvailableAt: _peekAvailable,
    peekUntil: _peek,
    bonusPeek: _bonusPeek,
    ...saved
  } = g;
  const {
    durations: _durations,
    unavailableReason: _reason,
    ...temporary
  } = g.temporaryPolicy;
  return JSON.stringify({ ...saved, temporaryPolicy: temporary });
}

export function App({ connection }: { connection: Adapter | null }) {
  const host = useHost(connection);
  const {
    snapshot,
    shown,
    supports,
    request,
    busy,
    error,
    setError,
    notice,
    setNotice,
    challenge,
    setChallenge,
    challengeAction,
  } = host;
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
  const [access, setAccess] = useState<Group | null>(null);
  const [history, setHistory] = useState<string | null>(null);
  const [lockdownOpen, setLockdownOpen] = useState(false);
  const [hallPassOpen, setHallPassOpen] = useState(false);
  const [peekOpen, setPeekOpen] = useState(false);
  /** The group whose bonus peek is waiting on its confirm step. */
  const [bonusFor, setBonusFor] = useState<string | null>(null);
  const [diagnosticsOpen, setDiagnosticsOpen] = useState(false);
  const [retreatForm, setRetreatForm] = useState<{
    form: RetreatForm;
    revision: string;
    retreat?: Retreat;
  } | null>(null);
  /** Opens a dialog without the last screen's error (it used to carry over). */
  const open =
    <T,>(set: (v: T) => void) =>
    (v: T) => {
      setError("");
      set(v);
    };
  const edit = (group: Group) => {
    setError("");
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
  const newRetreat =
    supports("retreats") && snapshot
      ? supports("retreatForm")
        ? () => open(setRetreatForm)({ form: newRetreatForm(), revision })
        : () => void request({ type: "createRetreat", revision })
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
  /** An unlock is a change too; an open retreat edit continues on its revision. */
  const keepRetreatRevision = (next: string) =>
    setRetreatForm((old) => (old ? { ...old, revision: next } : old));
  const preset =
    supports("presets") && snapshot
      ? (p: { id: string }) =>
          void request({ type: "installPreset", revision, presetID: p.id })
      : undefined;
  const openHistory = open(setHistory);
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
  return (
    <div className={`app-shell${compact ? " compact" : ""}`}>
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
                    ? (g) =>
                        open(setAccess)(
                          snapshot.groups.find((v) => v.id === g.id) ?? g,
                        )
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
            {page === "History" && !supports("retreats") && (
              <SectionHeading
                title="Bypasses"
                detail="Every use of temporary access on this device, with its reason."
                action={
                  <button onClick={() => openHistory("all")}>
                    Bypass history
                  </button>
                }
              />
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
          hallPass={supports("hallPass")}
          peek={supports("peek")}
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
            supports("temporaryAccess")
              ? () => {
                  const live = snapshot.groups.find((g) => g.id === editor.id);
                  if (live) open(setAccess)(live);
                }
              : undefined
          }
          websiteSupport={snapshot.platform !== "windows"}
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
          onClose={() => setEditor(null)}
          onPick={() =>
            request({ type: "pickApplications", groupID: editor.id })
          }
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
      {access && snapshot && (
        <AccessDialog
          // The live group, so what it offers follows the host's updates.
          group={snapshot.groups.find((g) => g.id === access.id) ?? access}
          busy={busy}
          error={error}
          onClose={() => setAccess(null)}
          onSubmit={async (minutes, reason, reflection) => {
            if (
              await request({
                type: "requestTemporaryAccess",
                revision,
                groupID: access.id,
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
      {lockdownOpen && snapshot && (
        <LockdownDialog
          snapshot={snapshot}
          busy={busy}
          error={error}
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
                  const reply = await request({
                    type: "requestRetreatUnlock",
                    revision,
                    retreatID: retreatForm.retreat!.id,
                  });
                  if (reply?.snapshot)
                    keepRetreatRevision(reply.snapshot.revision);
                }
              : undefined
          }
          onCancelUnlock={
            retreatForm.retreat && supports("cancelUnlock")
              ? async () => {
                  const reply = await request({
                    type: "cancelRetreatUnlock",
                    revision,
                    retreatID: retreatForm.retreat!.id,
                  });
                  if (reply?.snapshot)
                    keepRetreatRevision(reply.snapshot.revision);
                }
              : undefined
          }
          busy={busy}
          error={error}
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
      {deviceSetup && snapshot && !challenge && (
        <DeviceSetupDialog
          snapshot={snapshot}
          rules={deviceSetup}
          send={request}
          busy={busy}
          onLater={() => setDeviceSetupLater(true)}
        />
      )}
      {history && snapshot && (
        <History
          snapshot={snapshot}
          initialGroup={history}
          onClose={() => setHistory(null)}
        />
      )}
      {challenge && (
        <ChallengeDialog
          challenge={challenge}
          busy={busy}
          error={error}
          ended={host.challengeEnded}
          onClose={() => setChallenge(null)}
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
              if (done) setNotice(done);
              const action = challengeAction.current;
              if (action?.type === "requestRetreatUnlock" && reply.snapshot)
                keepRetreatRevision(reply.snapshot.revision);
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
