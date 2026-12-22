import { memo, useEffect, useMemo, useRef, useState } from "react";
import type { Challenge } from "./contract.ts";
import { CancelButton, DialogError, Modal } from "./components.tsx";
import { passageDiff, type DiffToken } from "./passage-diff.ts";
import { challengeBatchText } from "./batch-access.ts";

const words = (text: string) => text.trim().split(/\s+/).filter(Boolean);

// Render one manageable page at a time, including very long backoff passages.
// This prevents direct selection/copy, not screenshots or determined automation.
// Memoised: typing in the dialog must not redraw a passage of up to 38,400 words.
const LINE = 29;
const Passage = memo(function Passage({
  passage,
  position,
}: {
  passage: string;
  /** How many words have been typed, to keep that line in view. */
  position: number;
}) {
  const canvas = useRef<HTMLCanvasElement>(null);
  const view = useRef<HTMLDivElement>(null);
  /** Words on this page up to the end of each drawn line. */
  const lineEnds = useRef<number[]>([]);
  const [page, setPage] = useState(0);
  const all = useMemo(() => passage.split(/\s+/), [passage]);
  const pages = Math.ceil(all.length / 80);
  const shown = all.slice(page * 80, (page + 1) * 80);
  useEffect(() => {
    const element = canvas.current;
    if (!element) return;
    const draw = () => {
      const width = element.clientWidth;
      if (width < 1) return;
      const scale = devicePixelRatio || 1;
      const context = element.getContext("2d")!;
      context.font = "16px ui-monospace, monospace";
      const lines: string[] = [];
      let line = "";
      const ends: number[] = [];
      for (const [i, word] of shown.entries()) {
        if (context.measureText(`${line} ${word}`).width > width - 32 && line) {
          lines.push(line);
          ends.push(i);
          line = word;
        } else line += (line ? " " : "") + word;
      }
      if (line) lines.push(line);
      lineEnds.current = [...ends, shown.length];
      const height = Math.max(80, lines.length * LINE + 32);
      element.width = width * scale;
      element.height = height * scale;
      element.style.height = `${height}px`;
      context.scale(scale, scale);
      context.font = "16px ui-monospace, monospace";
      context.fillStyle = getComputedStyle(element).color;
      lines.forEach((text, i) => context.fillText(text, 16, 30 + i * LINE));
    };
    const observer = new ResizeObserver(draw);
    observer.observe(element);
    draw();
    return () => observer.disconnect();
  }, [passage, page]);
  // With a phone keyboard up only a few lines fit: follow the typing, one line
  // behind. This counts words, it never says whether they are right.
  useEffect(() => {
    if (!view.current) return;
    const at = position - page * 80;
    const line = lineEnds.current.findIndex((end) => at < end);
    view.current.scrollTop =
      (line < 0 ? lineEnds.current.length : Math.max(0, line - 1)) * LINE;
  }, [position, page]);
  return (
    <div className="passage">
      <div className="passage-view" ref={view}>
        <canvas
          ref={canvas}
          role="img"
          aria-label={`Confirmation passage, page ${page + 1}: ${shown.join(" ")}`}
        />
      </div>
      {pages > 1 && (
        <div className="actions">
          <button
            type="button"
            disabled={page === 0}
            onClick={() => setPage(page - 1)}
          >
            Previous passage page
          </button>
          <span>
            {page + 1} / {pages}
          </span>
          <button
            type="button"
            disabled={page + 1 === pages}
            onClick={() => setPage(page + 1)}
          >
            Next passage page
          </button>
        </div>
      )}
    </div>
  );
});
/** Built once per check, not on every keystroke. */
const Comparison = memo(function Comparison({
  tokens,
  spacingOnly,
}: {
  tokens: DiffToken[];
  spacingOnly: boolean;
}) {
  const count = (kind: DiffToken["kind"]) =>
    tokens.filter((t) => t.kind === kind).length;
  return (
    <section aria-label="Passage comparison" className="passage-comparison">
      <p>Correct · Incorrect · Struck = missing</p>
      <div
        className="passage-diff"
        role="status"
        aria-label={`${count("matched")} correct words, ${count("incorrect")} incorrect words, ${count("missing")} missing words`}
      >
        {tokens.map((token, i) => (
          <span key={i} className={`diff-${token.kind}`}>
            {token.text}{" "}
          </span>
        ))}
      </div>
      {spacingOnly && (
        <p role="status">
          Every word matches. Check the spacing: one space between words, and
          nothing before or after.
        </p>
      )}
      <small>
        Comparison is from your last check. After editing, check again.
      </small>
    </section>
  );
});
/** True once `expiresAt` has passed; re-renders the dialog once, not every second. */
function useExpired(expiresAt: string): boolean {
  const [expired, setExpired] = useState(
    () => Date.now() >= Date.parse(expiresAt),
  );
  useEffect(() => {
    const left = Date.parse(expiresAt) - Date.now();
    setExpired(left <= 0);
    if (left <= 0) return;
    const timer = setTimeout(
      () => setExpired(true),
      Math.min(left, 2 ** 31 - 1),
    );
    return () => clearTimeout(timer);
  }, [expiresAt]);
  return expired;
}
export function ChallengeDialog({
  challenge,
  busy,
  error,
  ended = false,
  onClose,
  onSubmit,
  onRequestNew,
  groups = [],
}: {
  /** Names for a batch challenge's groups. */
  groups?: { id: string; name: string }[];
  challenge: Challenge;
  busy: boolean;
  error: string;
  /** The host said this passage can no longer be used. */
  ended?: boolean;
  onClose(): void;
  onSubmit(typed: string): Promise<void>;
  /** Asks the host again with the command that issued this passage. */
  onRequestNew?: () => void;
}) {
  const [typed, setTyped] = useState("");
  const [comparison, setComparison] = useState<{
    tokens: DiffToken[];
    spacingOnly: boolean;
  } | null>(null);
  useEffect(() => {
    setTyped("");
    setComparison(null);
  }, [challenge.id]);
  const expired = useExpired(challenge.expiresAt);
  const strict = challenge.strict === true;
  const length = useMemo(
    () => words(challenge.passage).length,
    [challenge.passage],
  );
  const over = expired || ended;
  // The host's own combined challenge for several groups: authoritative.
  const batch = challenge.batch
    ? challengeBatchText(challenge.batch, groups)
    : null;
  return (
    <Modal
      title={challenge.title}
      onClose={onClose}
      busy={busy}
      wide
      // A typed passage is real work; a used-up one is not worth keeping.
      dirty={!!typed.trim() && !over}
      discard="Discard the passage you have typed?"
    >
      <form
        onSubmit={(e) => {
          e.preventDefault();
          if (!over) void onSubmit(typed);
        }}
      >
        <div className="dialog-content">
          {batch && (
            <div className="combined-challenge" data-challenge-batch>
              <div>{batch.opens}</div>
              <div>{batch.challenge}</div>
            </div>
          )}
          <p>{challenge.detail}</p>
          {over ? (
            <div role="alert" className="banner error" data-challenge-over>
              {/* A failed request for a new passage says why, even after expiry. */}
              {expired
                ? `${error ? `${error} ` : ""}This passage expired, so it can no longer be used.`
                : error || "This passage can no longer be used."}{" "}
              {onRequestNew
                ? "Request a new passage to try again."
                : "Close this and start again."}
              {onRequestNew && (
                <button
                  type="button"
                  className="link"
                  disabled={busy}
                  onClick={onRequestNew}
                >
                  Request a new passage
                </button>
              )}
            </div>
          ) : (
            error && (
              <DialogError>{error}</DialogError>
            )
          )}
          {/* A new passage starts on its first page, however short it is. */}
          <Passage
            key={challenge.id}
            passage={challenge.passage}
            position={Math.max(
              0,
              words(typed).length - (/\s$/.test(typed) ? 0 : 1),
            )}
          />
          <small>Confirmation passage: {length} words.</small>
          <label>
            Type the confirmation passage
            <textarea
              rows={5}
              autoComplete="off"
              autoCorrect="off"
              spellCheck={false}
              autoCapitalize="none"
              value={typed}
              disabled={over}
              onChange={(e) => setTyped(e.target.value)}
              onPaste={(e) => e.preventDefault()}
              onDrop={(e) => e.preventDefault()}
            />
          </label>
          <button
            type="button"
            disabled={busy || !typed.trim()}
            onClick={() => {
              const tokens = passageDiff(typed, challenge.passage, strict);
              setComparison({
                tokens,
                spacingOnly:
                  strict &&
                  tokens.every((t) => t.kind === "matched") &&
                  typed !== challenge.passage,
              });
            }}
          >
            {comparison ? "Check again" : "Check passage"}
          </button>
          {comparison && (
            <Comparison
              tokens={comparison.tokens}
              spacingOnly={comparison.spacingOnly}
            />
          )}
          {!over && (
            <small data-passage-rule>
              {strict
                ? "Type it exactly as shown: capitals, punctuation and single spaces all count."
                : "Case and extra whitespace do not matter."}{" "}
              Paste and drag-and-drop are disabled. Your device verifies this
              passage.
            </small>
          )}
        </div>
        <div className="dialog-actions">
          <CancelButton disabled={busy} />
          <button className="primary" disabled={busy || over || !typed.trim()}>
            Confirm passage
          </button>
        </div>
      </form>
    </Modal>
  );
}
