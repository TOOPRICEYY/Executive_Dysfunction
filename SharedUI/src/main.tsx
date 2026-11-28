import { SectionHeading } from "./components.tsx";
import { GroupEditor, newGroup } from "./GroupEditor.tsx";
import { AccessDialog } from "./AccessDialog.tsx";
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
import { Settings, readPreference, ThemeSwitch } from "./Settings.tsx";
import { DeviceSetupDialog } from "./DeviceRules.tsx";
import { Dashboard, useCompact } from "./Dashboard.tsx";
import {
  SquaresFour,
  House,
  ClockCounterClockwise,
  Gear,
  Plus,
  ShieldCheck,
  Stack,
  CaretUp,
} from "@phosphor-icons/react";
import { when } from "./view-format.ts";
import {
  accessRequestChoices,
  changePolicyText,
  enforcementConfirmed,
  moment,
  retreatStateText,
  unconfirmedView,
} from "./presentation.ts";
import { useEffect, useRef, useState } from "react";
import { createRoot } from "react-dom/client";
import type {
  Adapter,
  Capability,
  Command,
  Group,
  Reply,
  Snapshot,
  Challenge,
  Preset,
  Retreat,
} from "./contract.ts";
import { isDiagnosticsReport, isDomainCategories } from "./contract.ts";
import { BridgeError, nativeAdapter } from "./bridge.ts";
import { createPreviewAdapter } from "./preview.ts";

/**
 * A group as saved, without the host's live state (status, pauses, unlock
 * progress, what can be requested now), so two snapshots can be compared for
 * "did anyone change this group?".
 */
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
  if (g?.suspendedUntil)
    return `Access is open until ${moment(g.suspendedUntil)}. Blocking resumes on its own.`;
  return null;
}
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
    ...saved
  } = g;
  const {
    durations: _durations,
    unavailableReason: _reason,
    ...temporary
  } = g.temporaryPolicy;
  return JSON.stringify({ ...saved, temporaryPolicy: temporary });
}
import "./style.css";

const native = nativeAdapter();
// Missing native bridge is an error, not permission to silently use fake state.
const adapter =
  native ??
  (new URLSearchParams(location.search).get("preview") === "1"
    ? createPreviewAdapter(
        new URLSearchParams(location.search).get("reference") === "swiftui",
      )
    : null);
type Page = "Status" | "Retreats" | "History" | "Settings";
const pages: Page[] = ["Status", "Retreats", "History"];
const pageIcons = {
  Status: SquaresFour,
  Retreats: House,
  History: ClockCounterClockwise,
  Settings: Gear,
};
function App({ connection }: { connection: Adapter | null }) {
  const [snapshot, setSnapshot] = useState<Snapshot | null>(null);
  const [page, showPage] = useState<Page>("Status");
  const [error, setError] = useState(
    connection
      ? ""
      : "This window is not connected to a Holdfast host. Open the installed app, or explicitly start the isolated UI preview.",
  );
  const [notice, setNotice] = useState("");
  // A notice belongs to the screen it appeared on; do not carry it to the next.
  const setPage = (next: Page) => {
    setNotice("");
    showPage(next);
  };
  const [busy, setBusy] = useState(false);
  const busyRef = useRef(false);
  const [editor, setEditor] = useState<Group | null>(null);
  const editorRevision = useRef("");
  /** The saved definition the open editor started from (see `definition`). */
  const editorBase = useRef("");
  const [access, setAccess] = useState<Group | null>(null);
  const [history, setHistory] = useState<string | null>(null);
  const [lockdownOpen, setLockdownOpen] = useState(false);
  const [diagnosticsOpen, setDiagnosticsOpen] = useState(false);
  const [retreatForm, setRetreatForm] = useState<{
    form: RetreatForm;
    revision: string;
    retreat?: Retreat;
  } | null>(null);
  const [challenge, setChallenge] = useState<Challenge | null>(null);
  const challengeAction = useRef<Command | null>(null);
  /** The host said the open passage can no longer be used. */
  const [challengeEnded, setChallengeEnded] = useState(false);
  const requestSequence = useRef(0);
  const mounted = useRef(true);
  useEffect(() => {
    if (!snapshot?.appearance) return;
    for (const key of ["theme", "accent"] as const) {
      document.documentElement.dataset[key] = snapshot.appearance[key];
      try {
        localStorage.setItem(`holdfast.ui.${key}`, snapshot.appearance[key]);
      } catch {
        /* Session appearance. */
      }
    }
    window.dispatchEvent(new Event("holdfast-appearance"));
  }, [snapshot?.appearance?.theme, snapshot?.appearance?.accent]);
  useEffect(() => {
    if (!snapshot?.capabilities.includes("appearance") || !connection) return;
    const change = (event: Event) => {
      const value = (
        event as CustomEvent<{ key: "theme" | "accent"; value: string }>
      ).detail;
      if (!value) return; // Native snapshot updates do not echo back as writes.
      void connection
        .send({ type: "setAppearance", ...value })
        .catch(() =>
          setError(
            "Appearance could not be saved on this device. Refresh to restore its current settings.",
          ),
        );
    };
    window.addEventListener("holdfast-appearance", change);
    return () => window.removeEventListener("holdfast-appearance", change);
  }, [connection, snapshot?.capabilities.includes("appearance")]);
  const reading = useRef(false);
  // Live status could not be read: what is on screen is the last snapshot, so
  // nothing in it may read as confirmed blocking until a read succeeds.
  const [statusStale, setStatusStale] = useState(false);
  /** Groups the last snapshot carried that this screen could not read. */
  const [dropped, setDropped] = useState<string[]>([]);
  const request = async (command: Command): Promise<Reply | null> => {
    if (!connection || busyRef.current) return null;
    busyRef.current = true;
    requestSequence.current++;
    setBusy(true);
    setError("");
    setNotice("");
    try {
      const reply = await connection.send(command);
      if (!mounted.current) return null;
      if (reply.snapshot) {
        setSnapshot(reply.snapshot);
        setDropped(reply.droppedGroups ?? []);
        setStatusStale(false);
      } else if (command.type === "snapshot")
        throw new Error("The device did not return a status snapshot.");
      if (reply.message) setNotice(reply.message);
      if (reply.challenge) {
        challengeAction.current = command;
        setChallengeEnded(false);
        setChallenge(reply.challenge);
      }
      return reply;
    } catch (e) {
      if (mounted.current) {
        setError(e instanceof Error ? e.message : "The request failed.");
        if (
          command.type === "submitChallenge" &&
          e instanceof BridgeError &&
          e.challengeEnded
        )
          setChallengeEnded(true);
      }
      // A later background read that succeeds retires a failed status read.
      if (command.type === "snapshot") setStatusStale(true);
      return null;
    } finally {
      busyRef.current = false;
      if (mounted.current) setBusy(false);
    }
  };
  // Background status reads never disable a control, drop a tap or clear a
  // message someone is reading. On a phone the first touch after the app comes
  // forward also fires "focus"; a blocking read there swallowed that tap.
  const read = async () => {
    if (!connection || document.hidden || busyRef.current || reading.current)
      return;
    // Never let a late read overwrite a mutation.
    const sequence = requestSequence.current;
    reading.current = true;
    try {
      const reply = await connection.send({ type: "snapshot" });
      if (
        !mounted.current ||
        sequence !== requestSequence.current ||
        !reply.snapshot
      )
        return;
      setSnapshot(reply.snapshot);
      setDropped(reply.droppedGroups ?? []);
      setStatusStale(false);
    } catch {
      if (!mounted.current || sequence !== requestSequence.current) return;
      setStatusStale(true);
    } finally {
      reading.current = false;
    }
  };
  useEffect(() => {
    mounted.current = true;
    void request({ type: "snapshot" });
    const refresh = () => void read();
    const timer = setInterval(refresh, 5000);
    window.addEventListener("focus", refresh);
    return () => {
      mounted.current = false;
      clearInterval(timer);
      window.removeEventListener("focus", refresh);
    };
  }, [connection]);
  const supports = (name: Capability) =>
    snapshot?.capabilities.includes(name) ?? false;
  /** What status displays read: never confirmed blocking while reads fail. */
  const shown = snapshot && statusStale ? unconfirmedView(snapshot) : snapshot;
  const compact = useCompact();
  const [controlsOpen, setControlsOpen] = useState(false);
  const [plusOpen, setPlusOpen] = useState(false);
  const plusMenu = useRef<HTMLDivElement>(null);
  // The compact "+" menu closes on a tap outside it and on Escape.
  useEffect(() => {
    if (!plusOpen) return;
    const outside = (e: PointerEvent) => {
      if (!plusMenu.current?.contains(e.target as Node)) setPlusOpen(false);
    };
    const escape = (e: KeyboardEvent) => {
      if (e.key === "Escape") setPlusOpen(false);
    };
    document.addEventListener("pointerdown", outside);
    document.addEventListener("keydown", escape);
    return () => {
      document.removeEventListener("pointerdown", outside);
      document.removeEventListener("keydown", escape);
    };
  }, [plusOpen]);
  // A dialog starts without the last screen's error (it used to carry over).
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
   * The editor's own unlock, re-lock and temporary-access steps are changes
   * too, so the host moves to a new revision. Keep editing on it only when the
   * group's saved definition is what the editor started from; if anything else
   * changed it meanwhile (a sync), keep the old revision so the host refuses
   * the save rather than overwrite that change.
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
  const newBlockingGroup = supports("editGroups")
    ? () => edit(newGroup())
    : undefined;
  // Hosts that have not moved their lockdown or diagnostics screen yet still
  // open their own window from the bare command.
  const lockdown =
    supports("lockdown") && snapshot
      ? supports("lockdownForm")
        ? () => {
            setError("");
            setLockdownOpen(true);
          }
        : () =>
            void request({
              type: "startLockdown",
              revision: snapshot.revision,
            })
      : undefined;
  const newRetreat =
    supports("retreats") && snapshot
      ? supports("retreatForm")
        ? () => {
            setError("");
            setRetreatForm({
              form: newRetreatForm(),
              revision: snapshot.revision,
            });
          }
        : () =>
            void request({ type: "createRetreat", revision: snapshot.revision })
      : undefined;
  // Only what the host marks editable (a draft, or one not started yet).
  const editRetreat =
    supports("retreatForm") && snapshot
      ? (retreat: Retreat) => {
          setError("");
          setRetreatForm({
            form: retreatFormFrom(retreat),
            revision: snapshot.revision,
            retreat,
          });
        }
      : undefined;
  /** An unlock is a change too; an open retreat edit continues on its revision. */
  const keepRetreatRevision = (revision: string) =>
    setRetreatForm((old) => (old ? { ...old, revision } : old));
  const preset =
    supports("presets") && snapshot
      ? (p: Preset) =>
          void request({
            type: "installPreset",
            revision: snapshot.revision,
            presetID: p.id,
          })
      : undefined;
  const openAccess = (group: Group) => {
    setError("");
    setAccess(group);
  };
  const openHistory = (id: string) => {
    setError("");
    setHistory(id);
  };
  const diagnostics = supports("diagnostics")
    ? supports("diagnosticsReport")
      ? () => {
          setError("");
          setDiagnosticsOpen(true);
        }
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
            revision: snapshot.revision,
            retreatID: r.id,
          }).then((reply) => reply && showPage("Retreats"))
      : undefined;
  // A running retreat may be edited only on a host that gates the weakening edits.
  const editable = (r: Retreat) =>
    !!r.canEdit &&
    (r.state === "draft" ||
      r.state === "scheduled" ||
      (r.state === "active" && supports("retreatChanges")));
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
  const enforcementTitle =
    snapshot?.platform === "ios"
      ? "Screen Time"
      : snapshot?.platform === "macos"
        ? "Web enforcement"
        : "Device enforcement";
  // A host without retreats has no Retreats page (History keeps the bypasses).
  const shownPages = pages.filter(
    (p) => p !== "Retreats" || supports("retreats"),
  );
  const navigation = (
    <nav aria-label="Main navigation">
      {(compact ? [...shownPages, "Settings" as Page] : shownPages).map((p) => {
        const Icon = pageIcons[p];
        return (
          <button
            key={p}
            aria-current={page === p ? "page" : undefined}
            onClick={() => setPage(p)}
          >
            <Icon size={compact ? 22 : 20} aria-hidden="true" />
            <span>{p === "Status" ? "Dashboard" : p}</span>
          </button>
        );
      })}
    </nav>
  );
  const plusItems = !!(
    lockdown ||
    newBlockingGroup ||
    newRetreat ||
    (preset && snapshot?.presets?.length)
  );
  const retreatList =
    snapshot?.retreats.filter((r) =>
      page === "History"
        ? r.state === "completed" || r.state === "cancelled"
        : r.state === "active" ||
          r.state === "scheduled" ||
          r.state === "draft",
    ) ?? [];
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
        <header className="top-bar">
          {page === "Status" ? (
            <span className="top-title">Dashboard</span>
          ) : (
            <h1 className="top-title">{page}</h1>
          )}
          {page === "Status" && snapshot && plusItems && (
            <div className="plus-menu" ref={plusMenu}>
              <button
                aria-label="Add"
                aria-expanded={plusOpen}
                onClick={() => setPlusOpen(!plusOpen)}
              >
                <Plus size={18} weight="bold" aria-hidden="true" />
              </button>
              {plusOpen && (
                <div
                  className="menu-list"
                  role="menu"
                  onClick={() => setPlusOpen(false)}
                >
                  {lockdown && (
                    <button role="menuitem" disabled={busy} onClick={lockdown}>
                      <ShieldCheck size={16} aria-hidden="true" /> Lockdown
                    </button>
                  )}
                  {newBlockingGroup && (
                    <button
                      role="menuitem"
                      disabled={busy}
                      onClick={newBlockingGroup}
                    >
                      <Plus size={16} aria-hidden="true" /> New Blocking Group
                    </button>
                  )}
                  {newRetreat && (
                    <button
                      role="menuitem"
                      disabled={busy}
                      onClick={newRetreat}
                    >
                      <House size={16} aria-hidden="true" /> New Retreat
                    </button>
                  )}
                  {preset &&
                    snapshot.presets?.map((p) => (
                      <button
                        role="menuitem"
                        key={p.id}
                        disabled={busy}
                        onClick={() => preset(p)}
                      >
                        <Stack size={16} aria-hidden="true" /> {p.name}
                      </button>
                    ))}
                </div>
              )}
            </div>
          )}
        </header>
      ) : (
        <aside className="sidebar">
          <a
            className="wordmark"
            href="#status"
            onClick={(e) => {
              e.preventDefault();
              setPage("Status");
            }}
          >
            HOLDFAST
          </a>
          {navigation}
          <button
            className={`device-label tone-${shown?.enforcement.state ?? "unknown"}`}
            onClick={() => {
              setPage("Status");
              setControlsOpen(true);
            }}
          >
            <i aria-hidden="true" />
            <span>
              <strong>{enforcementTitle}</strong>
              <span>
                {shown
                  ? shown.platform === "preview"
                    ? "Preview only"
                    : (shown.enforcement.headline ?? shown.enforcement.title)
                  : "Not connected"}
              </span>
            </span>
            <CaretUp size={12} weight="bold" aria-hidden="true" />
          </button>
          <nav aria-label="Preferences">
            <button
              aria-current={page === "Settings" ? "page" : undefined}
              onClick={() => setPage("Settings")}
            >
              <Gear size={20} aria-hidden="true" />
              Settings
            </button>
          </nav>
          <ThemeSwitch />
        </aside>
      )}
      <main id="main">
        {page !== "Status" && !compact && (
          <header className="page-heading">
            <h1>{page}</h1>
          </header>
        )}
        {page === "Status" && !snapshot && !compact && (
          <header className="page-heading">
            <h1>Dashboard</h1>
          </header>
        )}
        {error && (
          <div role="alert" className="banner error">
            {error}
            {connection && (
              <button
                className="link"
                disabled={busy}
                onClick={() => void request({ type: "snapshot" })}
              >
                Refresh status
              </button>
            )}
          </div>
        )}
        {statusStale && snapshot && (
          <div role="alert" className="banner error" data-status-stale>
            Live status could not be refreshed. Blocking is not confirmed;
            reconnect before making changes.
            {connection && (
              <button
                className="link"
                disabled={busy}
                onClick={() => void request({ type: "snapshot" })}
              >
                Refresh status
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
                onNewRetreat={newRetreat}
                onLockdown={lockdown}
                onHistory={openHistory}
                onDiagnostics={diagnostics}
                onCancelAccess={
                  supports("temporaryAccess")
                    ? (groupID) =>
                        void request({
                          type: "cancelTemporaryAccess",
                          revision: snapshot.revision,
                          groupID,
                        })
                    : undefined
                }
                controlsOpen={controlsOpen}
                setControlsOpen={setControlsOpen}
                onAction={(id) =>
                  void request({
                    type: "enforcementAction",
                    revision: snapshot.revision,
                    id,
                  })
                }
                onEnforcement={
                  supports("enforcementControl")
                    ? () =>
                        void request({
                          type: "setEnforcement",
                          revision: snapshot.revision,
                          enabled: !snapshot.enforcementEnabled,
                        })
                    : undefined
                }
              />
            )}
            {page === "History" && !supports("retreats") && (
              <SectionHeading
                title="Temporary access"
                detail="Every temporary-access grant on this device, with what it was for."
                action={
                  <button onClick={() => openHistory("all")}>
                    Bypass history
                  </button>
                }
              />
            )}
            {((page === "Retreats" && supports("retreats")) ||
              (page === "History" && supports("retreats"))) && (
              <>
                <SectionHeading
                  title={page === "History" ? "Past retreats" : "Live retreats"}
                  detail={
                    page === "History"
                      ? "Completed and ended retreats. Temporary-access history is under Bypasses."
                      : "Only retreats are versioned. Early endings follow the same policy as other changes."
                  }
                  action={
                    page === "Retreats" ? (
                      newRetreat && (
                        <button
                          className="primary"
                          disabled={busy}
                          onClick={newRetreat}
                        >
                          New retreat
                        </button>
                      )
                    ) : (
                      <button onClick={() => openHistory("all")}>
                        Bypass history
                      </button>
                    )
                  }
                />
                <section className="object-panel">
                  {retreatList.map((r) => (
                    <article
                      // Blocking styling only while the host confirms enforcement.
                      className={`object-row static${r.state === "active" ? (enforcementConfirmed(shown) ? " is-blocking" : " not-enforced") : ""}`}
                      key={r.id}
                    >
                      <span className="state-bar" aria-hidden="true" />
                      <span className="row-copy">
                        <span className="row-title">
                          <strong role="heading" aria-level={2}>
                            {r.name}
                          </strong>
                          <span className="chip">
                            {retreatStateText[r.state]} · v{r.version}
                          </span>
                        </span>
                        <span className="row-headline">
                          {when(r.startsAt)} — {when(r.endsAt)}
                        </span>
                        <small>{r.groupNames.join(" · ") || "No groups"}</small>
                        <small>
                          Changes: {changePolicyText(r.changePolicyLabel)}
                        </small>
                      </span>
                      {editRetreat && editable(r) && (
                        <button
                          aria-label={`Edit ${r.name}`}
                          disabled={busy}
                          onClick={() => editRetreat(r)}
                        >
                          Edit
                        </button>
                      )}
                      {recreateRetreat &&
                        (r.state === "completed" ||
                          r.state === "cancelled") && (
                          <button
                            aria-label={`Recreate ${r.name}`}
                            disabled={busy}
                            onClick={() => recreateRetreat(r)}
                          >
                            Recreate
                          </button>
                        )}
                      {r.state === "active" && r.canRequestEnd && (
                        <button
                          disabled={busy}
                          onClick={() =>
                            void request({
                              type: "requestRetreatEnd",
                              revision: snapshot.revision,
                              retreatID: r.id,
                            })
                          }
                        >
                          Request early end
                        </button>
                      )}
                      {r.state === "active" && !r.canRequestEnd && (
                        <small className="row-note">
                          This device cannot end this retreat early.
                        </small>
                      )}
                      {r.state === "scheduled" && (
                        // Nothing to end yet; say what can be done instead.
                        <small className="row-note">
                          Starts {when(r.startsAt)}.
                          {editRetreat && editable(r)
                            ? " Until then it can be edited."
                            : ""}
                        </small>
                      )}
                    </article>
                  ))}
                  {!retreatList.length && (
                    <p className="panel-empty">
                      {page === "History"
                        ? "No finished retreats yet."
                        : "Plan a longer break using your Blocking Groups."}
                    </p>
                  )}
                </section>
              </>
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
        <footer>
          Holdfast · Local interface ·{" "}
          {snapshot ? `Revision ${snapshot.revision}` : "Waiting for device"}
        </footer>
      </main>
      {compact && <div className="tab-bar">{navigation}</div>}
      {editor && snapshot && (
        <GroupEditor
          group={editor}
          isNew={!snapshot.groups.some((g) => g.id === editor.id)}
          live={snapshot.groups.find((g) => g.id === editor.id)}
          onAccess={
            supports("temporaryAccess")
              ? () => {
                  const live = snapshot.groups.find((g) => g.id === editor.id);
                  if (live) openAccess(live);
                }
              : undefined
          }
          onResume={
            supports("temporaryAccess")
              ? () =>
                  void request({
                    type: "cancelTemporaryAccess",
                    revision: snapshot.revision,
                    groupID: editor.id,
                  }).then(keepEditing)
              : undefined
          }
          canSave={supports("editGroups")}
          canPick={supports("pickApplications")}
          details={supports("groupDetails")}
          otherTargets={supports("otherTargets")}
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
                  const reply = await request({
                    type: "cancelGroupUnlock",
                    revision: editorRevision.current,
                    groupID: editor.id,
                  });
                  // Re-locking is a change; keep editing on the new revision.
                  keepEditing(reply);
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
                revision: snapshot.revision,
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
      {lockdownOpen && snapshot && (
        <LockdownDialog
          snapshot={snapshot}
          busy={busy}
          error={error}
          onClose={() => setLockdownOpen(false)}
          onEnd={async (sessionID) => {
            // The passage dialog takes over; one modal at a time.
            if (
              await request({
                type: "endLockdown",
                revision: snapshot.revision,
                sessionID,
              })
            )
              setLockdownOpen(false);
          }}
          onSubmit={async (groupIDs, hours, lock) => {
            if (
              await request({
                type: "startLockdown",
                revision: snapshot.revision,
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
                    revision: snapshot.revision,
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
                    revision: snapshot.revision,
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
                revision: retreatForm.retreat
                  ? retreatForm.revision
                  : snapshot.revision,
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
            intro="A block screen asked for more time. Choose the group it is for; your device shows and verifies the passage before granting it."
            busy={busy}
            error={error}
            onClose={() => setAccessRequestOpen(null)}
            onSubmit={async (minutes, reason, reflection, groupID) => {
              answering.current = accessRequest.id;
              if (
                await request({
                  type: "answerAccessRequest",
                  revision: snapshot.revision,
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
          ended={challengeEnded}
          onClose={() => setChallenge(null)}
          onRequestNew={
            challengeAction.current && snapshot
              ? async () => {
                  // The same request again, on the current revision.
                  const original = challengeAction.current!;
                  const reply = await request(
                    "revision" in original
                      ? ({
                          ...original,
                          revision: snapshot.revision,
                        } as Command)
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
              if (
                challengeAction.current?.type === "requestRetreatUnlock" &&
                reply.snapshot
              )
                keepRetreatRevision(reply.snapshot.revision);
              // An unlock or a temporary-access grant made from the open
              // editor must not make its Save fail on a stale revision.
              const action = challengeAction.current;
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
document.documentElement.dataset.theme = readPreference("theme", "light");
document.documentElement.dataset.accent = readPreference(
  "accent",
  "themeDefault",
);
createRoot(document.getElementById("root")!).render(
  <App connection={adapter} />,
);
window.addEventListener("pagehide", () => adapter?.dispose(), { once: true });
