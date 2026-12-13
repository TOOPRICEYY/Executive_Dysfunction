import type { AccessChoice } from "./presentation.ts";
import type { TemporaryPolicy } from "./contract.ts";

/** "1 minute", "10 minutes", "1 hour", "1 hour 30 minutes". */
export function minutesText(minutes: number): string {
  const m = Math.max(0, Math.round(minutes));
  const unit = (n: number, word: string) => `${n} ${word}${n === 1 ? "" : "s"}`;
  if (m < 60) return unit(m, "minute");
  const h = Math.floor(m / 60),
    rest = m % 60;
  return rest ? `${unit(h, "hour")} ${unit(rest, "minute")}` : unit(h, "hour");
}

/**
 * Offered (within the maximum) when a host sends no `durations`. Every
 * current host sends them; the host still refuses anything it cannot grant.
 */
export const fallbackDurations = [1, 5, 10, 30, 60, 120, 240, 480];
/** The longest passage any host asks for. */
export const maximumPassageWords = 38400;
/** How many one-hour passages any request longer than an hour needs. */
export const longAccessPassageMultiplier = 2;
/**
 * The passage a request of `minutes` needs, from the one-hour passage: an hour
 * or less needs the one-hour passage; any longer request needs
 * `longAccessPassageMultiplier` times it, capped at `maximumPassageWords`.
 */
export function passageWordsFor(minutes: number, oneHourWords: number): number {
  if (minutes <= 60) return oneHourWords;
  return Math.min(
    maximumPassageWords,
    oneHourWords * longAccessPassageMultiplier,
  );
}
/**
 * "8 hours needs a 320-word passage." When the host sends no current
 * requirement the device may raise it, so the base is a floor.
 */
export function passageLengthText(
  group: AccessChoice,
  minutes: number,
): string {
  const current = group.temporaryPassageWords;
  const words = passageWordsFor(
    minutes,
    current ?? group.temporaryPolicy.words,
  );
  return current === undefined
    ? `${minutesText(minutes)} needs a passage of at least ${words} words.`
    : `${minutesText(minutes)} needs ${article(words)} ${words}-word passage.`;
}
/** "an 80-word", "an 11-word", "a 320-word": said aloud, not spelled. */
function article(n: number): string {
  const d = String(n);
  const an =
    d.startsWith("8") ||
    (d.length % 3 === 2 && (d.startsWith("11") || d.startsWith("18")));
  return an ? "an" : "a";
}
/**
 * The minutes the access dialog offers: exactly the host's `durations` when it
 * sends them (an empty list means none now), otherwise the old fixed list
 * within the group's maximum.
 */
export function offeredDurations(policy: TemporaryPolicy): number[] {
  if (policy.durations) return [...policy.durations];
  return fallbackDurations.filter((m) => m <= policy.maximumMinutes);
}
/** The saved wait; an older host that sends none has no wait. */
export const waitMinutes = (policy: TemporaryPolicy) =>
  Math.min(1440, Math.max(0, policy.waitMinutes ?? 0));

/**
 * When access opens and how long it lasts, said before the person commits.
 * Empty when the group has no wait (access opens as soon as the passage is
 * accepted, as it always has).
 */
export function accessTimingDescription(
  policy: TemporaryPolicy,
  minutes?: number,
): string {
  const wait = waitMinutes(policy);
  if (!wait) return "";
  const opens = `Access opens ${minutesText(wait)} after you finish the passage`;
  return minutes === undefined
    ? `${opens}. Blocking continues until then.`
    : `${opens}, then lasts ${minutesText(minutes)}. Blocking continues until then.`;
}

export function temporaryPassageDescription(
  group: AccessChoice,
  minutes?: number,
): string {
  const timing = accessTimingDescription(group.temporaryPolicy, minutes);
  const prefix = timing ? `${timing} ` : "";
  const base = group.temporaryPolicy.words;
  const current = group.temporaryPassageWords;
  // Longer requests multiply the one-hour passage: say which one this is.
  const label =
    minutes !== undefined && minutes > 60
      ? "One-hour requirement"
      : "Current requirement";
  if (current === undefined)
    return `${prefix}Base passage: ${base} words. Your device calculates the current requirement, including increases from previous temporary access.`;
  if (current === base) return `${prefix}${label}: ${current} words.`;
  return `${prefix}${label}: ${current} words (${base}-word base, increased after previous temporary access).`;
}
