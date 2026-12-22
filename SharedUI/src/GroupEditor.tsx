import type React from "react";
import { useState } from "react";
import { Section } from "./EditorParts.tsx";
import type { Group, Reply, Slot } from "./contract.ts";
import { websiteCategories, type DomainCategory } from "./contract.ts";
import {
  accessOffer,
  moment,
  policyName,
  policyWarning,
  applicationSummaryText,
  targetSummary,
  unlockRequirement,
} from "./presentation.ts";
import {
  DialogError,
  CancelButton,
  Modal,
  NumberField,
  UnlockCard,
} from "./components.tsx";
import {
  categoryLabels,
  groupEditorIssue,
  groupUnlock,
  lockTitle,
  temporaryMaximumRange,
  withGroupDetails,
  type EditorSection,
  type EditorIssue,
} from "./controls.ts";
import {
  accessTimingDescription,
  minutesText,
  offeredDurations,
  waitMinutes,
} from "./temporary-passage.ts";
import { invert, mergeRanges, weeklyMinutes } from "./schedule.ts";
import { SchedulePainter } from "./SchedulePainter.tsx";
import { ScheduleRanges } from "./ScheduleRanges.tsx";
import { useCompact } from "./hooks.ts";

export function newGroup(): Group {
  return {
    id: crypto.randomUUID(),
    name: "",
    enabled: true,
    domains: [],
    applications: [],
    status: "disabled",
    detail: "Not saved",
    canEdit: true,
    schedule: { mode: "block", slots: [] },
    changePolicy: { kind: "passage", words: 40, delayDays: 0 },
    temporaryPolicy: {
      allowed: false,
      words: 40,
      maximumMinutes: 60,
      resetDays: null,
      waitMinutes: 0,
    },
  };
}

const sectionTitles: Record<EditorSection, string> = {
  what: "What it blocks",
  when: "When",
  lock: "Lock",
  access: "Temporary access",
};
const plural = (n: number, word: string) => `${n} ${word}${n === 1 ? "" : "s"}`;

export function GroupEditor({
  group,
  live,
  isNew,
  canSave,
  canPick,
  busy,
  error,
  onClose,
  onSave,
  onPick,
  onUnlock,
  onDelete,
  onCancelUnlock,
  onAccess,
  onClassify,
  details = false,
  otherTargets = false,
  dailyLimit = false,
  hallPass = false,
  peek = false,
  websiteSupport,
  notice,
}: {
  group: Group;
  /** Latest host state for this group (status, unlock), separate from the draft. */
  live?: Group;
  isNew: boolean;
  canSave: boolean;
  canPick: boolean;
  busy: boolean;
  error: string;
  onClose(): void;
  onSave(group: Group): Promise<void>;
  onPick(): Promise<Reply | null>;
  onUnlock(): void;
  onDelete?: () => Promise<void>;
  onCancelUnlock?: () => void;
  /**
   * Opens the access dialog. Offered here while the group is not blocking
   * (asking ahead of a block) or to extend open access; a blocking group's
   * row offers the first request.
   */
  onAccess?: () => void;
  /** Classifies websites on the device; nothing is saved until the group is. */
  onClassify?: (domains: string[]) => Promise<DomainCategory[] | null>;
  /** The host takes mode, categories, budgets and lock windows (`groupDetails`). */
  details?: boolean;
  /** The host takes Windows targets too (`otherTargets`). */
  otherTargets?: boolean;
  /** The host enforces a daily usage limit (`dailyLimit`). */
  dailyLimit?: boolean;
  /** The host has hall passes: show this group's "Hall passes can pause" setting. */
  hallPass?: boolean;
  /** The host has peeks: the same setting also lets peeks pause this group. */
  peek?: boolean;
  websiteSupport: boolean;
  /** The host's latest message, which the page behind this dialog cannot show. */
  notice?: string;
}) {
  const compact = useCompact();
  const [draft, setDraft] = useState(() =>
    details ? withGroupDetails(group, otherTargets) : group,
  );
  // Raw text while typing; turned into lists only when saved.
  const [domains, setDomains] = useState(group.domains.join("\n"));
  const [identifiers, setIdentifiers] = useState(() => ({
    apps: "",
    paths: group.otherTargets?.windowsPaths.join("\n") ?? "",
    publishers: group.otherTargets?.windowsPublishers.join("\n") ?? "",
  }));
  const domainList = () => [
    ...new Set(domains.split(/[\s,]+/).filter(Boolean)),
  ];
  const lines = (text: string) => [
    ...new Set(
      text
        .split("\n")
        .map((v) => v.trim())
        .filter(Boolean),
    ),
  ];
  /** A time range's form is open and not yet applied. */
  const [rangeOpen, setRangeOpen] = useState(false);
  const issue: EditorIssue | null = rangeOpen
    ? {
        section: "when",
        message: "Finish the time range you are editing: Done or Cancel.",
      }
    : groupEditorIssue(draft, details);
  // The host's live state only: the draft's own copy can be an unlock that
  // has since closed, and must not keep the lock looking open.
  const current = live ?? group;
  const [confirmDelete, setConfirmDelete] = useState(false);
  const [open, setOpen] = useState<Set<EditorSection>>(
    () => new Set(isNew ? ["what"] : []),
  );
  const toggle = (s: EditorSection, force?: boolean) =>
    setOpen((old) => {
      const next = new Set(old);
      if (force ?? !next.has(s)) next.add(s);
      else next.delete(s);
      return next;
    });
  const patch = (value: Partial<Group>) =>
    setDraft((d) => ({ ...d, ...value }));
  const setSlots = (slots: Slot[]) =>
    patch({ schedule: { ...draft.schedule, slots } });
  const temporary = (value: Partial<Group["temporaryPolicy"]>) =>
    patch({ temporaryPolicy: { ...draft.temporaryPolicy, ...value } });
  const changePolicy = (value: Partial<Group["changePolicy"]>) =>
    patch({ changePolicy: { ...draft.changePolicy, ...value } });
  const warning = policyWarning(draft);
  // Ask before discarding only when something was really changed.
  const [opened] = useState(() =>
    JSON.stringify({ draft, domains, identifiers }),
  );
  const dirty = JSON.stringify({ draft, domains, identifiers }) !== opened;
  const blocked = weeklyMinutes(draft.schedule.slots);
  const blockedHours =
    Math.round(
      ((draft.schedule.mode === "allow" ? 7 * 1440 - blocked : blocked) / 60) *
        10,
    ) / 10;
  const ranges = mergeRanges(draft.schedule.slots).length;
  const t = draft.temporaryPolicy;
  const summaries: Record<EditorSection, string> = {
    what: [
      draft.enabled ? "" : "Off",
      targetSummary({ ...draft, domains: domainList() }, websiteSupport),
    ]
      .filter(Boolean)
      .join(" · "),
    when: `${plural(ranges, draft.schedule.mode === "allow" ? "allowed range" : "range")} · blocks ${blockedHours} h a week`,
    lock: isNew
      ? policyName(draft.changePolicy.kind)
      : `${lockTitle(current, moment)} · ${policyName(draft.changePolicy.kind)}`,
    access: [
      t.allowed
        ? [
            `Up to ${minutesText(t.maximumMinutes)}`,
            waitMinutes(t) ? `${minutesText(waitMinutes(t))} wait` : "",
            `${t.words}-word passage`,
          ]
            .filter(Boolean)
            .join(" · ")
        : "Off",
      (hallPass || peek) && draft.hallPassAllowed === false
        ? hallPass && peek
          ? "No hall passes or peeks"
          : hallPass
            ? "No hall passes"
            : "No peeks"
        : "",
    ]
      .filter(Boolean)
      .join(" · "),
  };
  const section = (id: EditorSection, children: React.ReactNode) => (
    <Section
      title={sectionTitles[id]}
      summary={summaries[id]}
      collapsible={compact}
      open={open.has(id)}
      onToggle={() => toggle(id)}
    >
      {children}
    </Section>
  );
  const readOnly = !canSave || busy;

  const what = (
    <fieldset disabled={readOnly}>
      <label>
        Name
        <input
          maxLength={120}
          value={draft.name}
          placeholder="Blocking Group name"
          onChange={(e) => patch({ name: e.target.value })}
        />
      </label>
      <label className="check">
        <input
          type="checkbox"
          checked={draft.enabled}
          onChange={(e) => patch({ enabled: e.target.checked })}
        />
        <span>
          On
          <small>
            While off it blocks nothing by itself. A Retreat or Lockdown can
            still hold it.
          </small>
        </span>
      </label>
      {details && (
        <label>
          Blocks
          <select
            value={draft.mode}
            onChange={(e) => patch({ mode: e.target.value as Group["mode"] })}
          >
            <option value="block">The apps and websites below</option>
            <option value="allowOnly">
              Everything except the apps and websites below
            </option>
          </select>
        </label>
      )}
      {/* A host that cannot block websites gets no website field at all;
          what a group already holds is kept and saved unchanged. */}
      {websiteSupport && (
        <label>
          Website domains
          <textarea
            rows={4}
            value={domains}
            onChange={(e) => setDomains(e.target.value)}
            placeholder="example.com"
            spellCheck={false}
            autoCapitalize="none"
          />
          <small>One per line. Your device checks each one when you save.</small>
        </label>
      )}
      {details && websiteSupport && (
        <fieldset className="category-grid">
          <legend>Website categories</legend>
          <small>
            A website is blocked only while its category is on. Sites you add
            count as Other until they are classified.
          </small>
          {websiteCategories.map((c) => (
            <label className="check" key={c}>
              <input
                type="checkbox"
                checked={draft.categories?.includes(c) ?? false}
                onChange={(e) =>
                  patch({
                    categories: e.target.checked
                      ? [...(draft.categories ?? []), c]
                      : (draft.categories ?? []).filter((v) => v !== c),
                  })
                }
              />
              {categoryLabels[c]}
            </label>
          ))}
          {onClassify && (
            <button
              type="button"
              disabled={busy || !domainList().length}
              onClick={async () => {
                const found = await onClassify(domainList());
                if (found)
                  patch({
                    domainCategories: found,
                    categories: [
                      ...new Set([
                        ...(draft.categories ?? []),
                        ...found.map((f) => f.category),
                      ]),
                    ],
                  });
              }}
            >
              Classify websites automatically
            </button>
          )}
        </fieldset>
      )}
      <div className="list-row">
        <span>
          {draft.applicationSummary === undefined
            ? plural(draft.applications.length, "application")
            : applicationSummaryText(draft.applicationSummary) ||
              "No apps chosen"}
        </span>
        {canPick && (
          <button
            type="button"
            onClick={async () => {
              const reply = await onPick();
              if (reply?.applications)
                patch({
                  // A picker that opened on the current selection (iPhone)
                  // returns the whole list; one that shows only what was
                  // just chosen (Mac, Windows) adds to it.
                  applications: reply.replaces
                    ? reply.applications
                    : [
                        ...new Set([
                          ...draft.applications,
                          ...reply.applications,
                        ]),
                      ],
                  applicationSummary: reply.applicationSummary,
                  selectionToken: reply.selectionToken,
                });
            }}
          >
            Choose applications
          </button>
        )}
      </div>
      {draft.applications.map((a) => (
        <div className="list-row" key={a}>
          <p className="path">{a}</p>
          <button
            type="button"
            aria-label={`Remove ${a}`}
            onClick={() =>
              patch({
                applications: draft.applications.filter((v) => v !== a),
              })
            }
          >
            Remove
          </button>
        </div>
      ))}
      {details && draft.otherTargets && (
        <details className="exact-times">
          <summary>Identifiers & other platforms</summary>
          {(
            [
              ["apps", "Add Mac bundle identifiers"],
              ["paths", "Windows executable paths"],
              ["publishers", "Windows publisher rules"],
            ] as const
          ).map(([key, label]) => (
            <label key={key}>
              {label}
              <textarea
                rows={3}
                spellCheck={false}
                autoCapitalize="none"
                value={identifiers[key]}
                onChange={(e) =>
                  setIdentifiers((v) => ({ ...v, [key]: e.target.value }))
                }
              />
            </label>
          ))}
          <small>One per line. Each device enforces only its own kind.</small>
        </details>
      )}
    </fieldset>
  );

  const ranges_ = (
    <ScheduleRanges
      slots={draft.schedule.slots}
      mode={draft.schedule.mode}
      disabled={readOnly}
      onChange={setSlots}
      onEditing={setRangeOpen}
    />
  );
  const when = (
    <fieldset disabled={readOnly}>
      <div className="segmented" role="group" aria-label="The schedule lists">
        {(
          [
            ["block", "Blocked times"],
            ["allow", "Allowed times"],
          ] as const
        ).map(([mode, label]) => (
          <button
            key={mode}
            type="button"
            aria-pressed={draft.schedule.mode === mode}
            disabled={rangeOpen}
            onClick={() =>
              mode !== draft.schedule.mode &&
              // The exact complement, so switching never rounds.
              patch({ schedule: { mode, slots: invert(draft.schedule.slots) } })
            }
          >
            {label}
          </button>
        ))}
      </div>
      {compact ? (
        ranges_
      ) : (
        <>
          <SchedulePainter
            slots={draft.schedule.slots}
            mode={draft.schedule.mode}
            disabled={readOnly}
            onChange={setSlots}
          />
          <details className="exact-times">
            <summary>Exact times · {plural(ranges, "range")}</summary>
            {ranges_}
          </details>
        </>
      )}
      <small>
        Times are this device’s local time. Lockdowns override allowed times.
      </small>
      {/* Only a limit the host enforces is offered. A weekly limit no host
          enforces yet is not shown, and one already saved is kept as is. */}
      {details && dailyLimit && (
        <fieldset className="limits">
          <legend>Usage limit</legend>
          <small>
            Outside its blocked times, this group can also block once a daily
            amount of use is spent.
          </small>
          {(() => {
            const value = draft.budget?.dailyMinutes ?? null;
            return (
              <div>
                <label className="check">
                  <input
                    type="checkbox"
                    checked={value !== null}
                    onChange={(e) =>
                      patch({
                        budget: {
                          ...draft.budget,
                          dailyMinutes: e.target.checked ? 30 : null,
                        },
                      })
                    }
                  />
                  Daily limit
                </label>
                {value !== null && (
                  <NumberField
                    free
                    label="Daily limit (minutes)"
                    value={value}
                    min={1}
                    max={1440}
                    onChange={(n) =>
                      patch({ budget: { ...draft.budget, dailyMinutes: n } })
                    }
                  />
                )}
              </div>
            );
          })()}
        </fieldset>
      )}
    </fieldset>
  );

  const lock = (
    <>
      {!isNew && (
        <UnlockCard
          unlock={groupUnlock(current)}
          title={lockTitle(current, moment)}
          format={moment}
          detail={
            current.changePolicy.kind === "none"
              ? unlockRequirement(current.changePolicy)
              : groupUnlock(current).phase === "unlocked"
                ? "You can loosen this group now. The lock comes back on its own."
                : `Stricter changes save right away. ${unlockRequirement(current.changePolicy)}`
          }
          busy={busy}
          onRequest={
            canSave && current.changePolicy.kind !== "none"
              ? onUnlock
              : undefined
          }
          // Only an unlock the host is tracking can be abandoned or re-locked.
          onCancel={
            current.changePolicy.kind !== "none" && current.unlock
              ? onCancelUnlock
              : undefined
          }
        />
      )}
      <fieldset disabled={readOnly}>
        <label>
          What unlocking takes
          <select
            value={draft.changePolicy.kind}
            onChange={(e) => {
              const kind = e.target.value as Group["changePolicy"]["kind"];
              changePolicy({
                kind,
                // A wait of 0 days is not a wait: start from one.
                delayDays:
                  (kind === "delay" || kind === "checkpoints") &&
                  !(draft.changePolicy.delayDays >= 1)
                    ? 1
                    : draft.changePolicy.delayDays,
              });
            }}
          >
            {group.changePolicy.kind === "inherited" && (
              <option value="inherited">{policyName("inherited")}</option>
            )}
            <option value="none">{policyName("none")}</option>
            <option value="passage">{policyName("passage")}</option>
            <option value="delay">{policyName("delay")}</option>
            <option value="checkpoints">{policyName("checkpoints")}</option>
          </select>
          <small>
            The lock covers loosening this group, turning it off and deleting
            it. Stricter changes never need it.
          </small>
        </label>
        {["delay", "checkpoints"].includes(draft.changePolicy.kind) && (
          <NumberField
            free
            label="Unlock wait (days)"
            value={draft.changePolicy.delayDays}
            min={1}
            max={365}
            onChange={(delayDays) => changePolicy({ delayDays })}
          />
        )}
        {draft.changePolicy.kind !== "none" && (
          <NumberField
            free
            label="Unlock passage (words)"
            value={draft.changePolicy.words}
            min={20}
            max={300}
            onChange={(words) => changePolicy({ words })}
          />
        )}
        {details &&
          !["none", "inherited"].includes(draft.changePolicy.kind) && (
            <NumberField
              free
              label="Stays unlocked for (hours)"
              value={draft.changePolicy.editWindowHours ?? 24}
              min={1}
              max={72}
              onChange={(editWindowHours) => changePolicy({ editWindowHours })}
            />
          )}
        {details && draft.changePolicy.kind === "checkpoints" && (
          <NumberField
            free
            label="Checkpoint window (hours)"
            value={draft.changePolicy.confirmationWindowHours ?? 24}
            min={1}
            max={48}
            onChange={(confirmationWindowHours) =>
              changePolicy({ confirmationWindowHours })
            }
          />
        )}
      </fieldset>
      {onDelete && (
        <div className="delete-row">
          {confirmDelete ? (
            <>
              <span>Delete this group for good?</span>
              <button
                type="button"
                disabled={busy}
                onClick={() => setConfirmDelete(false)}
              >
                Keep it
              </button>
              <button
                type="button"
                className="danger"
                disabled={busy || !canSave}
                onClick={() => void onDelete()}
              >
                Confirm delete
              </button>
            </>
          ) : (
            <button
              type="button"
              className="danger"
              disabled={busy || !canSave}
              onClick={() => setConfirmDelete(true)}
            >
              Delete group
            </button>
          )}
        </div>
      )}
    </>
  );

  // Temporary access from here: asking ahead of the next block, or more
  // time while access is open, when the host still offers some.
  const offer = accessOffer(current);
  const offered = offeredDurations(current.temporaryPolicy);
  const extend =
    offer?.kind === "open" &&
    !!current.temporaryPolicy.durations &&
    offered.length > 0;
  const ahead =
    !isNew &&
    !!onAccess &&
    current.enabled &&
    current.temporaryPolicy.allowed &&
    !current.hallPassUntil &&
    !current.peekUntil &&
    (!offer || extend);
  const access = (
    <>
      {ahead && (
        <div className="list-row access-ahead" data-access-ahead>
          <span>
            {extend
              ? "Temporary access is open. You can still ask for more time."
              : offered.length
                ? "Not blocking right now. You can still ask ahead of the next block."
                : `No temporary access right now.${current.temporaryPolicy.unavailableReason ? ` ${current.temporaryPolicy.unavailableReason}` : ""}`}
          </span>
          <button
            type="button"
            disabled={busy || !offered.length}
            onClick={onAccess}
          >
            {extend ? "Extend…" : "Temporary access…"}
          </button>
        </div>
      )}
      <fieldset disabled={readOnly}>
        <label className="check">
          <input
            type="checkbox"
            checked={t.allowed}
            onChange={(e) => temporary({ allowed: e.target.checked })}
          />
          <span>
            Allow temporary access
            <small>
              A short, timed break from this group, after a typed passage.
              Blocking resumes on its own. It never unlocks the group.
            </small>
          </span>
        </label>
        {t.allowed && (
          <>
            <NumberField
              free
              label="Maximum temporary access (minutes)"
              value={t.maximumMinutes}
              min={temporaryMaximumRange.min}
              max={temporaryMaximumRange.max}
              hint={
                Number.isInteger(t.maximumMinutes) && t.maximumMinutes >= 60
                  ? minutesText(t.maximumMinutes)
                  : undefined
              }
              onChange={(maximumMinutes) => temporary({ maximumMinutes })}
            />
            <NumberField
              free
              label="Wait before access opens (minutes)"
              value={t.waitMinutes ?? 0}
              min={0}
              max={1440}
              onChange={(minutes) => temporary({ waitMinutes: minutes })}
            />
            <small className="field-note" data-wait-note>
              {waitMinutes(t)
                ? accessTimingDescription(t)
                : "No wait: access opens as soon as the passage is accepted. 0 means no wait."}
              {!current.canEdit &&
                " A longer wait can be saved now; a shorter one needs this group unlocked first."}
            </small>
            <NumberField
              free
              label="Access passage (words)"
              value={t.words}
              min={20}
              max={300}
              onChange={(words) => temporary({ words })}
            />
            <label className="check">
              <input
                type="checkbox"
                checked={t.resetDays !== null}
                onChange={(e) =>
                  temporary({ resetDays: e.target.checked ? 7 : null })
                }
              />
              Make the passage longer with each use
            </label>
            {t.resetDays !== null && (
              <>
                <NumberField
                  free
                  label="Back to the base length after (days)"
                  value={t.resetDays}
                  min={1}
                  max={365}
                  onChange={(resetDays) => temporary({ resetDays })}
                />
                <small>
                  Each use adds the base length again (1×, 2×, 3×…) until this
                  many days pass. Your device works out the current length.
                </small>
              </>
            )}
          </>
        )}
        {warning && <div className="banner warning">{warning}</div>}
      </fieldset>
      {(hallPass || peek) && (
        <fieldset disabled={readOnly} data-hall-pass-setting>
          <label className="check">
            <input
              type="checkbox"
              checked={draft.hallPassAllowed !== false}
              onChange={(e) => {
                const on = e.target.checked;
                setDraft((d) => {
                  // Absent means on: back to what was sent, not a new field.
                  if (on && group.hallPassAllowed === undefined) {
                    const { hallPassAllowed: _, ...rest } = d;
                    return rest;
                  }
                  return { ...d, hallPassAllowed: on };
                });
              }}
            />
            <span>
              {hallPass && peek
                ? "Hall passes and peeks can pause this group"
                : hallPass
                  ? "Hall passes can pause this group"
                  : "Peeks can pause this group"}
              <small>
                {hallPass &&
                  "A hall pass pauses chosen groups on one device for up to 8 hours, without a passage. "}
                {peek &&
                  "A peek pauses a blocking group on one device for a few minutes. "}
                Turning this on for a locked group needs the group&apos;s
                unlock.
              </small>
            </span>
          </label>
        </fieldset>
      )}
    </>
  );

  return (
    <Modal
      title={isNew ? "New blocking group" : "Edit blocking group"}
      onClose={onClose}
      busy={busy}
      wide
      dirty={dirty}
      discard="Discard your changes to this group?"
      notice={notice}
    >
      <form
        className="editor"
        noValidate
        onSubmit={(e) => {
          e.preventDefault();
          if (issue) return;
          void onSave({
            ...draft,
            name: draft.name.trim(),
            domains: domainList(),
            ...(details && draft.otherTargets
              ? {
                  applications: [
                    ...new Set([
                      ...draft.applications,
                      ...lines(identifiers.apps),
                    ]),
                  ],
                  otherTargets: {
                    windowsPaths: lines(identifiers.paths),
                    windowsPublishers: lines(identifiers.publishers),
                  },
                }
              : {}),
          });
        }}
      >
        <div className="dialog-content">
          {error && (
            <DialogError>{error}</DialogError>
          )}
          {!canSave && (
            <div className="banner">
              This device cannot change groups. You can look, but not save.
            </div>
          )}
          {section("what", what)}
          {section("when", when)}
          {section("lock", lock)}
          {section("access", access)}
        </div>
        <div className="dialog-actions">
          {issue && (
            <p className="form-problem" role="status" data-editor-problem>
              <span>{issue.message}</span>
              {compact && !open.has(issue.section) && (
                <button
                  type="button"
                  className="link"
                  onClick={() => toggle(issue.section, true)}
                >
                  Show
                </button>
              )}
            </p>
          )}
          <CancelButton disabled={busy} />
          <button
            className="primary"
            disabled={!canSave || busy || !!issue}
            type="submit"
          >
            {busy ? "Saving…" : "Save group"}
          </button>
        </div>
      </form>
    </Modal>
  );
}
