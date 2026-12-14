import { useEffect, useRef, useState } from "react";
import type {
  Adapter,
  Capability,
  Challenge,
  Command,
  Reply,
  Snapshot,
} from "./contract.ts";
import { BridgeError } from "./bridge.ts";
import { unconfirmedView } from "./presentation.ts";

/**
 * The connection to the host: the latest snapshot, one request at a time,
 * background status reads, and the passage the host asked for. The host is
 * the authority; nothing here decides a status.
 */
export function useHost(connection: Adapter | null) {
  const [snapshot, setSnapshot] = useState<Snapshot | null>(null);
  const [error, setError] = useState(
    connection
      ? ""
      : "This window is not connected to a Holdfast host. Open the installed app, or explicitly start the isolated UI preview.",
  );
  const [notice, setNotice] = useState("");
  const [busy, setBusy] = useState(false);
  const busyRef = useRef(false);
  const [challenge, setChallenge] = useState<Challenge | null>(null);
  /** The command that issued the open passage. */
  const challengeAction = useRef<Command | null>(null);
  /** The host said the open passage can no longer be used. */
  const [challengeEnded, setChallengeEnded] = useState(false);
  const requestSequence = useRef(0);
  const mounted = useRef(true);
  const reading = useRef(false);
  // Live status could not be read: what is on screen is the last snapshot, so
  // nothing in it may read as confirmed blocking until a read succeeds.
  const [statusStale, setStatusStale] = useState(false);
  /** Groups the last snapshot carried that this screen could not read. */
  const [dropped, setDropped] = useState<string[]>([]);
  /**
   * The workspace (groups, retreats) from the last snapshot that had it. A
   * host that cannot reach its workspace sends none; the screen keeps these,
   * marked as not current, instead of an empty "nothing is blocked".
   */
  const lastWorkspace = useRef<Pick<
    Snapshot,
    "groups" | "retreats" | "retreatGroups"
  > | null>(null);
  const accept = (next: Snapshot) => {
    if (!next.workspaceUnavailable)
      lastWorkspace.current = {
        groups: next.groups,
        retreats: next.retreats,
        retreatGroups: next.retreatGroups,
      };
    setSnapshot(next);
  };

  /** The appearance the host last confirmed; a failed write goes back to it. */
  const confirmedAppearance = useRef<Snapshot["appearance"]>(undefined);
  confirmedAppearance.current = snapshot?.appearance;
  /** Shows `appearance` and remembers it on this device, without writing it back. */
  const showAppearance = (appearance: NonNullable<Snapshot["appearance"]>) => {
    for (const key of ["theme", "accent"] as const) {
      document.documentElement.dataset[key] = appearance[key];
      try {
        localStorage.setItem(`holdfast.ui.${key}`, appearance[key]);
      } catch {
        /* Session appearance. */
      }
    }
    // No detail: listeners re-read it; it is not echoed back as a write.
    window.dispatchEvent(new Event("holdfast-appearance"));
  };
  useEffect(() => {
    if (snapshot?.appearance) showAppearance(snapshot.appearance);
  }, [snapshot?.appearance?.theme, snapshot?.appearance?.accent]);
  const appearanceWrites = snapshot?.capabilities.includes("appearance");
  useEffect(() => {
    if (!appearanceWrites || !connection) return;
    const change = (event: Event) => {
      const value = (
        event as CustomEvent<{ key: "theme" | "accent"; value: string }>
      ).detail;
      if (!value) return; // Host snapshot updates do not echo back as writes.
      void connection.send({ type: "setAppearance", ...value }).catch(() => {
        // Never leave the screen showing a choice the device did not keep.
        const saved = confirmedAppearance.current;
        if (saved) showAppearance(saved);
        if (mounted.current)
          setError(
            "Appearance could not be saved on this device, so it is back to its saved setting.",
          );
      });
    };
    window.addEventListener("holdfast-appearance", change);
    return () => window.removeEventListener("holdfast-appearance", change);
  }, [connection, appearanceWrites]);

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
        accept(reply.snapshot);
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
      accept(reply.snapshot);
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

  const workspace =
    snapshot?.workspaceUnavailable && lastWorkspace.current
      ? {
          ...snapshot,
          groups: snapshot.groups.length
            ? snapshot.groups
            : lastWorkspace.current.groups,
          retreats: snapshot.retreats.length
            ? snapshot.retreats
            : lastWorkspace.current.retreats,
          retreatGroups:
            snapshot.retreatGroups ?? lastWorkspace.current.retreatGroups,
        }
      : snapshot;
  return {
    snapshot,
    /**
     * What status displays read: never confirmed blocking while reads fail
     * or the workspace cannot be reached (then with the last groups seen).
     */
    shown:
      workspace && (statusStale || workspace.workspaceUnavailable)
        ? unconfirmedView(workspace)
        : workspace,
    supports: (name: Capability) =>
      snapshot?.capabilities.includes(name) ?? false,
    request,
    busy,
    error,
    setError,
    notice,
    setNotice,
    statusStale,
    dropped,
    challenge,
    setChallenge,
    challengeAction,
    challengeEnded,
  };
}
export type Host = ReturnType<typeof useHost>;
