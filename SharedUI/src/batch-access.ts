import type { Challenge, Group, Snapshot } from "./contract.ts";
import { batchAccessMaximumGroups } from "./contract.ts";
import {
  accessOffer,
  moment,
  shortMinutes,
  type AccessChoice,
} from "./presentation.ts";
import {
  minutesText,
  offeredDurations,
  passageWordsFor,
  waitMinutes,
} from "./temporary-passage.ts";

/**
 * Words for batch temporary access: opening several groups with one
 * challenge, and adding weaker groups to access that is already open.
 * Everything here is a preview or a label. The host works out the real
 * challenge (`Challenge.batch`), which groups can be added (`batchAddable`)
 * and re-checks all of it.
 */

/** "Social", "Social and News", "Social, News and Video". */
export function joinNames(names: string[]): string {
  if (names.length <= 1) return names[0] ?? "";
  return `${names.slice(0, -1).join(", ")} and ${names[names.length - 1]}`;
}
/** What one group asks for `minutes` right now, as far as the snapshot says. */
export function groupRequirement(g: AccessChoice, minutes: number) {
  return {
    words: passageWordsFor(
      minutes,
      g.temporaryPassageWords ?? g.temporaryPolicy.words,
    ),
    waitMinutes: waitMinutes(g.temporaryPolicy),
  };
}
/** "40-word passage · opens 5 min later · up to 1 h": one group's own requirement. */
export function requirementText(g: AccessChoice, minutes: number): string {
  const { words, waitMinutes: wait } = groupRequirement(g, minutes);
  const offered = offeredDurations(g.temporaryPolicy);
  return [
    `${words}-word passage`,
    wait ? `opens ${shortMinutes(wait)} later` : "opens at once",
    offered.length ? `up to ${shortMinutes(Math.max(...offered))}` : "",
  ]
    .filter(Boolean)
    .join(" · ");
}
/** One "Also open" entry. */
export interface AlsoOpenChoice {
  group: Group;
  /** Its own requirement for the chosen duration. */
  text: string;
  disabled: boolean;
  reason?: string;
}
/**
 * The other groups the same request could open: blocking now, with temporary
 * access to ask for and nothing already open or scheduled. One that does not
 * offer `minutes` is listed disabled, with why.
 */
export function alsoOpenChoices(
  primaryID: string,
  groups: Group[],
  minutes: number | undefined,
  now = new Date(),
): AlsoOpenChoice[] {
  return groups
    .filter(
      (g) =>
        g.id !== primaryID &&
        g.onDevice !== false &&
        g.temporaryPolicy.allowed &&
        accessOffer(g, now)?.kind === "request",
    )
    .map((g) => {
      const fits =
        minutes === undefined ||
        offeredDurations(g.temporaryPolicy).includes(minutes);
      return {
        group: g,
        text: minutes === undefined ? "" : requirementText(g, minutes),
        disabled: !fits,
        ...(fits
          ? {}
          : {
              reason: `Cannot take ${minutesText(minutes!)} right now (up to ${shortMinutes(Math.max(...offeredDurations(g.temporaryPolicy)))}).`,
            }),
      };
    });
}
/** The durations every one of `groups` offers, in the first group's order. */
export function sharedDurations(groups: AccessChoice[]): number[] {
  if (!groups.length) return [];
  const [first, ...rest] = groups.map((g) => offeredDurations(g.temporaryPolicy));
  return first.filter((m) => rest.every((list) => list.includes(m)));
}
/** The one challenge several groups would share, as the snapshot lets the UI estimate it. */
export interface CombinedChallenge {
  words: number;
  waitMinutes: number;
  minutes: number;
  wordsSetBy: string;
  /** Absent when no group waits. */
  waitSetBy?: string;
}
/** The longest passage and the longest wait among `groups` for `minutes`, and who sets each. */
export function combinedChallenge(
  groups: AccessChoice[],
  minutes: number,
): CombinedChallenge | null {
  if (!groups.length) return null;
  let words = 0,
    wait = 0,
    wordsSetBy = groups[0].name,
    waitSetBy: string | undefined;
  for (const g of groups) {
    const r = groupRequirement(g, minutes);
    if (r.words > words) {
      words = r.words;
      wordsSetBy = g.name;
    }
    if (r.waitMinutes > wait) {
      wait = r.waitMinutes;
      waitSetBy = g.name;
    }
  }
  return {
    words,
    waitMinutes: wait,
    minutes,
    wordsSetBy,
    ...(waitSetBy ? { waitSetBy } : {}),
  };
}
/**
 * "80-word passage · opens 6 min later · 1 h — set by Twitter"; when one
 * group sets the passage and another the wait, both are named.
 */
export function combinedChallengeText(c: CombinedChallenge): string {
  const parts = [
    `${c.words}-word passage`,
    c.waitMinutes ? `opens ${shortMinutes(c.waitMinutes)} later` : "opens at once",
    shortMinutes(c.minutes),
  ].join(" · ");
  const by =
    !c.waitSetBy || c.waitSetBy === c.wordsSetBy
      ? `set by ${c.wordsSetBy}`
      : `passage set by ${c.wordsSetBy}, wait set by ${c.waitSetBy}`;
  return `${parts} — ${by}`;
}
/** The host's own batch challenge, in the same words, with the groups it opens. */
export function challengeBatchText(
  batch: NonNullable<Challenge["batch"]>,
  groups: Pick<Group, "id" | "name">[],
): { opens: string; challenge: string } {
  const name = (id: string) =>
    groups.find((g) => g.id === id)?.name ?? "A group";
  return {
    opens: `Opens ${joinNames(batch.groupIDs.map(name))} together.`,
    challenge: combinedChallengeText({
      words: batch.words,
      waitMinutes: batch.waitMinutes,
      minutes: batch.minutes,
      wordsSetBy: name(batch.wordsSetBy),
      ...(batch.waitSetBy ? { waitSetBy: name(batch.waitSetBy) } : {}),
    }),
  };
}
/** Whether one more group may be ticked. */
export const canSelectMore = (selected: number) =>
  selected < batchAccessMaximumGroups;

/** One entry of the "Add groups" dialog. */
export interface AddableChoice {
  group: Group;
  ok: boolean;
  /** "until 3:40 PM" when it can be added; the host's reason when not. */
  text: string;
}
/** Every group the host judged against this anchor: addable ones first. */
export function addableChoices(
  snapshot: Pick<Snapshot, "groups">,
  anchorGroupID: string,
  now = new Date(),
): AddableChoice[] {
  const judged = snapshot.groups.filter(
    (g) => g.batchAddable?.anchorGroupID === anchorGroupID,
  );
  const entry = (g: Group): AddableChoice => ({
    group: g,
    ok: g.batchAddable!.ok,
    text: g.batchAddable!.ok
      ? `until ${moment(g.batchAddable!.untilAt, now)}`
      : (g.batchAddable!.reason ?? "Cannot be added now."),
  });
  return [
    ...judged.filter((g) => g.batchAddable!.ok),
    ...judged.filter((g) => !g.batchAddable!.ok),
  ].map(entry);
}
/** What the access banner shows: every open group, and each anchor that can take more. */
export interface OpenAccess {
  /** "Temporary access open · Twitter until 3:40 PM, News until 3:40 PM". */
  text: string;
  /** Anchors with groups the host judged for adding. */
  anchors: { id: string; name: string; addable: number }[];
  /** "News was added to Twitter and ends with it." */
  notes: string[];
}
/**
 * Every group with temporary access open now (from `suspendedUntil`, never a
 * hall pass or a peek), and the anchors among them. Null when nothing is
 * open or the host sent no batches.
 */
export function openAccess(
  snapshot: Pick<Snapshot, "groups" | "accessBatches">,
  now = new Date(),
): OpenAccess | null {
  const batches = (snapshot.accessBatches ?? []).filter(
    (b) => Date.parse(b.untilAt) > now.getTime(),
  );
  if (!batches.length) return null;
  const open = snapshot.groups.filter(
    (g) =>
      g.suspendedUntil &&
      Date.parse(g.suspendedUntil) > now.getTime() &&
      !g.hallPassUntil &&
      !g.peekUntil,
  );
  const name = (id: string) =>
    snapshot.groups.find((g) => g.id === id)?.name ?? "A group";
  // Anchors and their added groups always appear, even if a row is missing.
  const listed = new Map<string, string>();
  const untilOf = (id: string, fallback: string) =>
    open.find((g) => g.id === id)?.suspendedUntil ?? fallback;
  // Each anchor, then what was added to it, then anything else open.
  for (const b of batches) {
    listed.set(b.anchorGroupID, untilOf(b.anchorGroupID, b.untilAt));
    for (const id of b.groupIDs)
      if (!listed.has(id)) listed.set(id, untilOf(id, b.untilAt));
  }
  for (const g of open)
    if (!listed.has(g.id)) listed.set(g.id, g.suspendedUntil!);
  const parts = [...listed].map(
    ([id, until]) => `${name(id)} until ${moment(until, now)}`,
  );
  return {
    text: `Temporary access open · ${parts.join(", ")}`,
    anchors: batches.map((b) => ({
      id: b.anchorGroupID,
      name: name(b.anchorGroupID),
      addable: snapshot.groups.filter(
        (g) => g.batchAddable?.anchorGroupID === b.anchorGroupID,
      ).length,
    })),
    notes: batches
      .filter((b) => b.groupIDs.length)
      .map(
        (b) =>
          `${joinNames(b.groupIDs.map(name))} ${b.groupIDs.length === 1 ? "was" : "were"} added to ${name(b.anchorGroupID)} and ${b.groupIDs.length === 1 ? "ends" : "end"} with it.`,
      ),
  };
}
