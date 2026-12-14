import type {
  Adapter,
  Command,
  HallPass,
  ActivePeek,
  Snapshot,
  Group,
  GroupNow,
  Preset,
  ScheduleDay,
  Slot,
} from "./contract.ts";
import {
  hallPassDurations,
  hallPassMinimumReason,
  hallPassReasonLength,
  bonusPenaltyDaysRange,
  peekIntervalHoursRange,
  peekMinutesRange,
} from "./contract.ts";
import { daySegments, moment } from "./presentation.ts";
/** Explicit, in-memory UI fixture. Never imported by a native policy engine.
 * No localStorage persistence, native commands, iCloud or enforcement side effects.
 * The tiny schedule evaluator below exists only so the fixture can fill the same
 * host-evaluated fields (now, summary, schedule) a real host sends.
 */

const DAY = 86_400_000;
/** Peek settings loosen after 4 days; hall passes per week after 7. */
const PEEK_LOOSENING_DELAY = 4 * DAY;
const at = (day: Date, minutes: number) =>
  new Date(day.getFullYear(), day.getMonth(), day.getDate(), 0, minutes);
const startOfDay = (d: Date) =>
  new Date(d.getFullYear(), d.getMonth(), d.getDate());

/** Fixture-only equivalent of effectiveBlockingSlots(): allowance windows invert. */
function blockingSlots(g: Group): Slot[] {
  if (g.schedule.mode === "block") return g.schedule.slots;
  const out: Slot[] = [];
  for (let d = 1; d <= 7; d++) {
    const allowed = daySegments(g.schedule.slots, d).sort(
      (a, b) => a[0] - b[0],
    );
    let cursor = 0;
    for (const [s, e] of allowed) {
      if (s > cursor)
        out.push({
          id: `${d}-${cursor}`,
          weekdays: [d],
          startMinutes: cursor,
          endMinutes: s,
        });
      cursor = Math.max(cursor, e);
    }
    if (cursor < 1440)
      out.push({
        id: `${d}-${cursor}`,
        weekdays: [d],
        startMinutes: cursor,
        endMinutes: 1440,
      });
  }
  return out;
}
function intervals(slots: Slot[], from: Date, to: Date): [number, number][] {
  const raw: [number, number][] = [];
  for (
    let day = new Date(startOfDay(from).getTime() - DAY);
    day < to;
    day = new Date(day.getFullYear(), day.getMonth(), day.getDate() + 1)
  ) {
    const weekday = day.getDay() + 1;
    for (const s of slots) {
      if (!s.weekdays.includes(weekday)) continue;
      const start = at(day, s.startMinutes).getTime();
      const endDay =
        s.endMinutes > s.startMinutes
          ? day
          : new Date(day.getFullYear(), day.getMonth(), day.getDate() + 1);
      const end = at(endDay, s.endMinutes).getTime();
      if (end > start) raw.push([start, end]);
    }
  }
  raw.sort((a, b) => a[0] - b[0]);
  const merged: [number, number][] = [];
  for (const i of raw) {
    const last = merged[merged.length - 1];
    if (last && i[0] <= last[1]) last[1] = Math.max(last[1], i[1]);
    else merged.push([...i]);
  }
  return merged
    .map(
      ([s, e]) =>
        [Math.max(s, from.getTime()), Math.min(e, to.getTime())] as [
          number,
          number,
        ],
    )
    .filter(([s, e]) => s < e);
}
function evaluate(g: Group, now: Date): GroupNow {
  const iso = (t: number) => new Date(t).toISOString();
  if (g.lockdownUntil && Date.parse(g.lockdownUntil) > now.getTime())
    return {
      state: "lockdown",
      changesAt: g.lockdownUntil,
      headline: `Locked down · until ${moment(g.lockdownUntil, now)}`,
    };
  if (!g.enabled) return { state: "off", headline: "Off" };
  if (g.peekUntil && Date.parse(g.peekUntil) > now.getTime())
    return {
      state: "paused",
      changesAt: g.peekUntil,
      headline: `Peek until ${moment(g.peekUntil, now)}`,
    };
  if (g.hallPassUntil && Date.parse(g.hallPassUntil) > now.getTime())
    return {
      state: "paused",
      changesAt: g.hallPassUntil,
      headline: `Hall pass until ${moment(g.hallPassUntil, now)}`,
    };
  const horizon = new Date(now.getTime() + 8 * DAY);
  const list = intervals(blockingSlots(g), now, horizon);
  if (g.suspendedUntil && Date.parse(g.suspendedUntil) > now.getTime()) {
    return {
      state: "paused",
      changesAt: g.suspendedUntil,
      headline: `Paused · blocks again ${moment(g.suspendedUntil, now, true)}`,
    };
  }
  const current = list.find(
    ([s, e]) => s <= now.getTime() && now.getTime() < e,
  );
  // Granted access inside its wait: still blocking until it opens.
  if (
    current &&
    g.accessOpensAt &&
    Date.parse(g.accessOpensAt) > now.getTime() &&
    Date.parse(g.accessOpensAt) < current[1]
  )
    return {
      state: "waiting",
      changesAt: g.accessOpensAt,
      headline: `Access opens ${moment(g.accessOpensAt, now, true)} · blocking until then`,
    };
  if (current)
    return current[1] >= horizon.getTime()
      ? { state: "blocking", headline: "Blocking now · always on" }
      : {
          state: "blocking",
          changesAt: iso(current[1]),
          headline: `Blocking now · until ${moment(iso(current[1]), now)}`,
        };
  const next = list.find(([s]) => s > now.getTime());
  if (next)
    return {
      state: "upcoming",
      changesAt: iso(next[0]),
      headline: `Next block · ${moment(iso(next[0]), now)}`,
    };
  return { state: "idle", headline: "No blocks in the next week" };
}
function summary(groups: Group[], now: Date): Snapshot["summary"] {
  const states = groups.map((g) => ({ name: g.name, now: g.now! }));
  const blocking = states.filter(
    (s) =>
      s.now.state === "blocking" ||
      s.now.state === "lockdown" ||
      s.now.state === "waiting",
  ).length;
  const paused = states.filter((s) => s.now.state === "paused").length;
  const plural = (n: number) => `${n} ${n === 1 ? "group" : "groups"}`;
  const headline = blocking
    ? `${plural(blocking)} blocking now`
    : paused
      ? `${plural(paused)} paused`
      : "Nothing is blocked right now";
  const next = states
    .filter((s) => s.now.changesAt)
    .sort(
      (a, b) => Date.parse(a.now.changesAt!) - Date.parse(b.now.changesAt!),
    )[0];
  if (!next) return { headline, next: null };
  const verb =
    next.now.state === "upcoming"
      ? "starts"
      : next.now.state === "paused"
        ? "resumes"
        : next.now.state === "waiting"
          ? "access opens"
          : "ends";
  return {
    headline,
    next: `Next: ${next.name} ${verb} ${moment(next.now.changesAt!, now, true)}`,
  };
}
function schedule(groups: Group[], now: Date): { days: ScheduleDay[] } {
  const today = startOfDay(now);
  return {
    days: Array.from({ length: 7 }, (_, i) => {
      const start = new Date(
        today.getFullYear(),
        today.getMonth(),
        today.getDate() + i,
      );
      const end = new Date(
        today.getFullYear(),
        today.getMonth(),
        today.getDate() + i + 1,
      );
      return {
        start: start.toISOString(),
        end: end.toISOString(),
        lanes: groups.map((g) => {
          const list = g.enabled ? intervals(blockingSlots(g), start, end) : [];
          if (g.lockdownUntil) {
            const e = Math.min(Date.parse(g.lockdownUntil), end.getTime()),
              s = Math.max(now.getTime(), start.getTime());
            if (s < e) list.push([s, e]);
          }
          return {
            id: g.id,
            intervals: list.map(([s, e]) => ({
              start: new Date(s).toISOString(),
              end: new Date(e).toISOString(),
            })),
          };
        }),
      };
    }),
  };
}
const presets: Preset[] = [
  {
    id: "work-hours",
    name: "Work hours",
    summary: "Weekdays 9–5. Passage to change, up to 1 hour of extra time.",
    lock: "passage",
  },
  {
    id: "evenings-off",
    name: "Evenings off",
    summary: "Every night 21:00–07:00, so the phone and laptop wind down.",
    lock: "delay",
  },
  {
    id: "deep-work",
    name: "Deep-work retreat",
    summary: "All day, every day, while a Retreat runs. No extra time.",
    lock: "delay",
  },
  {
    id: "hard-block",
    name: "Hard block",
    summary: "Always on. Changes need a week and daily confirmations.",
    lock: "checkpoints",
  },
];
/** Re-evaluate time-dependent host fields, as a native host does on every read. */
function refresh(state: Snapshot): Snapshot {
  const now = new Date();
  const s = structuredClone(state);
  for (const g of s.groups) {
    g.now = evaluate(g, now);
    if (g.status !== "unsupported")
      g.status = (
        {
          lockdown: "lockdown",
          blocking: "blocking",
          waiting: "blocking",
          paused: "suspended",
          off: "disabled",
          upcoming: "allowed",
          idle: "allowed",
        } as const
      )[g.now.state];
    if (g.status !== "unsupported") g.detail = g.now.headline;
  }
  s.summary = summary(s.groups, now);
  s.schedule = schedule(s.groups, now);
  return s;
}

export function previewSnapshot(): Snapshot {
  const hour = new Date().getHours();
  const group = (
    id: string,
    name: string,
    domains: string[],
    slots: Omit<Slot, "id">[],
    kind: Group["changePolicy"]["kind"],
    extra: Partial<Group> = {},
  ): Group => ({
    id,
    name,
    domains,
    applications: [],
    enabled: true,
    status: "allowed",
    canEdit: kind === "none",
    detail: "Example state · no actual blocking",
    schedule: {
      mode: "block",
      slots: slots.map((s, i) => ({ ...s, id: `${id}-${i}` })),
    },
    changePolicy: { kind, words: 40, delayDays: kind === "delay" ? 1 : 0 },
    temporaryPolicy: {
      allowed: true,
      words: 40,
      maximumMinutes: 60,
      resetDays: 7,
    },
    unlock: kind === "none" ? undefined : { phase: "idle" },
    ...extra,
  });
  return refresh({
    schema: 1,
    revision: "preview-1",
    platform: "preview",
    capabilities: ["editGroups", "presets"],
    enforcement: {
      state: "disabled",
      title: "Interface preview",
      headline: "Interface preview",
      detail:
        "Sample data only. No sites or apps are being blocked by this preview.",
    },
    sync: {
      state: "unavailable",
      detail:
        "Preview is isolated. Your real groups and devices are unchanged.",
    },
    groups: [
      group(
        "news",
        "News & opinion",
        ["news.ycombinator.com", "reddit.com"],
        [
          {
            weekdays: [1, 2, 3, 4, 5, 6, 7],
            startMinutes: Math.max(0, hour - 1) * 60,
            endMinutes: Math.min(24, hour + 2) * 60,
          },
        ],
        "passage",
      ),
      group(
        "social",
        "Social feeds",
        ["x.com", "instagram.com"],
        [
          {
            weekdays: [2, 3, 4, 5, 6],
            startMinutes: 9 * 60,
            endMinutes: 17 * 60,
          },
          {
            weekdays: [1, 2, 3, 4, 5, 6, 7],
            startMinutes: 21 * 60,
            endMinutes: 7 * 60,
          },
        ],
        "delay",
        { suspendedUntil: new Date(Date.now() + 18 * 60_000).toISOString() },
      ),
      group(
        "video",
        "Video",
        ["youtube.com"],
        [{ weekdays: [1, 7], startMinutes: 18 * 60, endMinutes: 23 * 60 }],
        "none",
      ),
    ],
    retreats: [
      {
        id: "retreat",
        name: "A quieter month",
        startsAt: new Date(Date.now() - DAY).toISOString(),
        endsAt: new Date(Date.now() + 27 * DAY).toISOString(),
        state: "active",
        version: 2,
        groupNames: ["News & opinion", "Social feeds"],
        changePolicyLabel: "Passage + 3-day wait",
        canRequestEnd: false,
      },
    ],
    bypasses: [
      {
        id: "bypass-1",
        groupID: "social",
        groupName: "Social feeds",
        startedAt: new Date(Date.now() - 12 * 60_000).toISOString(),
        endsAt: new Date(Date.now() + 18 * 60_000).toISOString(),
        reason: "conscious",
      },
    ],
    lockdown: null,
    presets,
  });
}
/** Original native preview data for like-for-like layout comparison only. */
export function nativeReferenceSnapshot(): Snapshot {
  const state = previewSnapshot();
  state.groups = [
    {
      name: "Social Feeds",
      domains: ["twitter.com", "instagram.com"],
      weekdays: [2, 3, 4, 5, 6],
      start: 1080,
      end: 1320,
    },
    {
      name: "News",
      domains: ["news.ycombinator.com"],
      weekdays: [7, 1],
      start: 960,
      end: 1200,
    },
    {
      name: "Video",
      domains: ["youtube.com"],
      weekdays: [1],
      start: 1080,
      end: 1380,
    },
  ].map((g, i) => ({
    ...state.groups[i],
    id: `native-${i}`,
    name: g.name,
    domains: g.domains,
    status: "allowed",
    suspendedUntil: undefined,
    unlock: undefined,
    canEdit: true,
    temporaryPolicy: { ...state.groups[i].temporaryPolicy, allowed: false },
    changePolicy: { kind: "none", words: 20, delayDays: 0 },
    schedule: {
      mode: "block",
      slots: [
        {
          id: `native-slot-${i}`,
          weekdays: g.weekdays,
          startMinutes: g.start,
          endMinutes: g.end,
        },
      ],
    },
  }));
  state.retreats = [];
  state.bypasses = [];
  state.enforcement = {
    state: "disabled",
    title: "Not installed",
    headline: "Not installed",
    detail: "UI preview — enforcement untouched",
  };
  state.sync = {
    state: "unavailable",
    detail: "UI preview — enforcement untouched",
  };
  return refresh(state);
}
/**
 * Fixture-only hall passes for the in-memory preview: 2 a week, a used pass
 * back 7 days later, a raise held for 7 days. A real host owns all of this;
 * the preview only fills the same fields so the screens can be tried.
 */
class PreviewHallPasses {
  perWeek = 2;
  uses: number[] = [];
  pending: { value: number; at: number } | null = null;
  active: NonNullable<HallPass["active"]> | null = null;
  /** Expires what has run out and fills the host's fields on `state`. */
  apply(state: Snapshot) {
    const now = Date.now();
    if (this.pending && this.pending.at <= now) {
      this.perWeek = this.pending.value;
      this.pending = null;
    }
    if (this.active && Date.parse(this.active.endsAt) <= now)
      this.active = null;
    this.uses = this.uses.filter((t) => t + 7 * DAY > now);
    const left = Math.max(0, this.perWeek - this.uses.length);
    const nextBack = this.uses.length ? Math.min(...this.uses) + 7 * DAY : null;
    const unavailableReason = this.active
      ? "A hall pass is already running on this device."
      : this.perWeek === 0
        ? "Hall passes are set to 0 a week."
        : left === 0
          ? `No hall passes left. The next one comes back ${moment(new Date(nextBack!).toISOString(), new Date(now), true)}.`
          : undefined;
    state.hallPass = {
      perWeek: this.perWeek,
      left,
      durations: [...hallPassDurations],
      minimumReason: hallPassMinimumReason,
      ...(nextBack && left < this.perWeek
        ? { nextBackAt: new Date(nextBack).toISOString() }
        : {}),
      ...(this.pending
        ? {
            pendingPerWeek: {
              value: this.pending.value,
              effectiveAt: new Date(this.pending.at).toISOString(),
            },
          }
        : {}),
      ...(unavailableReason ? { unavailableReason } : {}),
      ...(this.active ? { active: structuredClone(this.active) } : {}),
    };
    for (const g of state.groups) {
      if (this.active?.groupIDs.includes(g.id))
        g.hallPassUntil = this.active.endsAt;
      else delete g.hallPassUntil;
      g.hallPassEligible =
        g.lockdownUntil && Date.parse(g.lockdownUntil) > now
          ? { ok: false, reason: "Held by a lockdown" }
          : g.hallPassAllowed === false
            ? { ok: false, reason: "Hall passes are off for this group" }
            : { ok: true };
    }
    if (!state.capabilities.includes("hallPass"))
      state.capabilities = [...state.capabilities, "hallPass"];
  }
  /** One of the four hall-pass commands; the message to show. */
  run(state: Snapshot, command: Command): string {
    const now = Date.now();
    switch (command.type) {
      case "useHallPass": {
        this.apply(state);
        const hp = state.hallPass!;
        if (hp.unavailableReason) throw new Error(hp.unavailableReason);
        if (!command.groupIDs.length)
          throw new Error("Choose at least one group.");
        if (!hp.durations.includes(command.minutes))
          throw new Error("Choose one of the offered durations.");
        if (hallPassReasonLength(command.reason) < hp.minimumReason)
          throw new Error(
            `Say what you are doing in at least ${hp.minimumReason} characters.`,
          );
        const groups = command.groupIDs.map((id) =>
          state.groups.find((g) => g.id === id),
        );
        for (const g of groups) {
          if (!g) throw new Error("A chosen group no longer exists.");
          if (g.hallPassEligible?.ok === false)
            throw new Error(`${g.name}: ${g.hallPassEligible.reason}.`);
        }
        const endsAt = new Date(now + command.minutes * 60_000).toISOString();
        const startedAt = new Date(now).toISOString();
        this.active = {
          groupIDs: [...command.groupIDs],
          startedAt,
          endsAt,
          reason: command.reason.trim(),
        };
        this.uses.push(now);
        for (const g of groups)
          state.bypasses.push({
            id: crypto.randomUUID(),
            groupID: g!.id,
            groupName: g!.name,
            startedAt,
            endsAt,
            reason: "hallPass",
            explanation: command.reason.trim(),
          });
        return "Hall pass started in this preview. No device settings changed.";
      }
      case "endHallPass": {
        if (!this.active) throw new Error("No hall pass is running.");
        const ended = new Date(now).toISOString();
        for (const b of state.bypasses)
          if (b.reason === "hallPass" && b.startedAt === this.active.startedAt)
            b.endsAt = ended;
        this.active = null;
        return "Hall pass ended. Blocking is back in this preview.";
      }
      case "setHallPassesPerWeek": {
        const v = command.value;
        if (!Number.isInteger(v) || v < 0 || v > 7)
          throw new Error("Choose 0 to 7 hall passes a week.");
        if (v <= this.perWeek) {
          this.perWeek = v;
          this.pending = null;
          return `Hall passes are now ${v} a week.`;
        }
        this.pending = { value: v, at: now + 7 * DAY };
        return `Hall passes go up to ${v} a week in 7 days.`;
      }
      case "cancelHallPassChange":
        this.pending = null;
        return "The raise was cancelled.";
      default:
        throw new Error("Not a hall-pass command.");
    }
  }
}

/**
 * Fixture-only peeks for the in-memory preview: each group has its own, one
 * every 8 hours (from when that group's last one started) for 8 minutes; a
 * loosening waits 4 days. Once a group's peek is used, a bonus peek costs
 * ceil(length / 5) minutes off every peek for 4 days (the setting). A real
 * host owns all of this.
 */
class PreviewPeeks {
  minutes = 8;
  intervalHours = 8;
  penaltyDays = 4;
  /** Each group's last peek start. */
  lastStart = new Map<string, number>();
  pending: { minutes: number; intervalHours: number; at: number } | null = null;
  pendingDays: { value: number; at: number } | null = null;
  /** Bonus-peek costs: minutes off every peek until `at`. */
  penalties: { minutes: number; at: number }[] = [];
  active: ActivePeek[] = [];
  /** The length a regular or bonus peek has now. */
  private effective(): number {
    const off = this.penalties.reduce((n, p) => n + p.minutes, 0);
    return Math.max(1, this.minutes - off);
  }
  private availableAt(groupID: string, now: number): number | null {
    const last = this.lastStart.get(groupID);
    if (last === undefined) return null;
    const next = last + this.intervalHours * 3_600_000;
    return next > now ? next : null;
  }
  /** Expires what has run out and fills the host's fields, before `refresh`. */
  apply(state: Snapshot) {
    const now = Date.now();
    if (this.pending && this.pending.at <= now) {
      this.minutes = this.pending.minutes;
      this.intervalHours = this.pending.intervalHours;
      this.pending = null;
    }
    if (this.pendingDays && this.pendingDays.at <= now) {
      this.penaltyDays = this.pendingDays.value;
      this.pendingDays = null;
    }
    this.penalties = this.penalties
      .filter((p) => p.at > now)
      .sort((a, b) => a.at - b.at);
    this.active = this.active.filter((a) => Date.parse(a.endsAt) > now);
    state.peek = {
      minutes: this.minutes,
      intervalHours: this.intervalHours,
      availableCount: 0,
      effectiveMinutes: this.effective(),
      bonusPenaltyDays: this.penaltyDays,
      ...(this.penalties.length
        ? {
            penalties: this.penalties.map((p) => ({
              minutes: p.minutes,
              expiresAt: new Date(p.at).toISOString(),
            })),
          }
        : {}),
      ...(this.pendingDays
        ? {
            pendingBonusPenaltyDays: {
              value: this.pendingDays.value,
              effectiveAt: new Date(this.pendingDays.at).toISOString(),
            },
          }
        : {}),
      ...(this.pending
        ? {
            pending: {
              minutes: this.pending.minutes,
              intervalHours: this.pending.intervalHours,
              effectiveAt: new Date(this.pending.at).toISOString(),
            },
          }
        : {}),
      ...(this.active.length ? { activePeeks: structuredClone(this.active) } : {}),
    };
    for (const g of state.groups) {
      const running = this.active.find((a) => a.groupID === g.id);
      if (running) g.peekUntil = running.endsAt;
      else delete g.peekUntil;
      const next = this.availableAt(g.id, now);
      if (next !== null) g.peekAvailableAt = new Date(next).toISOString();
      else delete g.peekAvailableAt;
    }
    for (const name of ["peek", "bonusPeek"] as const)
      if (!state.capabilities.includes(name))
        state.capabilities = [...state.capabilities, name];
  }
  /** Which groups can be peeked at, after `refresh` has said what blocks now. */
  judge(state: Snapshot) {
    const now = Date.now();
    let count = 0;
    let soonest: number | null = null;
    for (const g of state.groups) {
      const next = this.availableAt(g.id, now);
      const held =
        g.lockdownUntil && Date.parse(g.lockdownUntil) > now
          ? "Held by a lockdown"
          : g.hallPassAllowed === false
            ? "Peeks are off for this group"
            : null;
      if (!held && next !== null && (soonest === null || next < soonest))
        soonest = next;
      g.peekEligible = held
        ? { ok: false, reason: held }
        : g.hallPassUntil
          ? { ok: false, reason: "Already on a hall pass" }
          : g.peekUntil
            ? { ok: false, reason: "A peek is running" }
            : g.now?.state !== "blocking"
              ? { ok: false, reason: "Not blocking right now" }
              : next !== null
                ? { ok: false, reason: "Next peek later" }
                : { ok: true };
      if (g.peekEligible.ok) count += 1;
      // A bonus peek: the same rules, but only once the regular one is used.
      const minutes = this.effective();
      const cost = Math.ceil(minutes / 5);
      const regularUsedOnly = g.peekEligible.reason === "Next peek later";
      g.bonusPeek = {
        ok: regularUsedOnly && minutes - cost >= 1,
        minutes,
        cost,
        ...(g.peekEligible.ok
          ? { reason: "Your regular peek is available." }
          : !regularUsedOnly
            ? { reason: g.peekEligible.reason }
            : minutes - cost < 1
              ? { reason: "Peeks are already at 1 minute." }
              : {}),
      };
    }
    state.peek!.availableCount = count;
    if (soonest !== null)
      state.peek!.nextAvailableAt = new Date(soonest).toISOString();
    return state;
  }
  run(state: Snapshot, command: Command): string {
    const now = Date.now();
    switch (command.type) {
      case "usePeek": {
        const peek = state.peek!;
        if (peek.unavailableReason) throw new Error(peek.unavailableReason);
        const g = state.groups.find((x) => x.id === command.groupID);
        if (!g) throw new Error("A chosen group no longer exists.");
        if (!g.peekEligible?.ok)
          throw new Error(
            `${g.name}: ${g.peekEligible?.reason ?? "cannot be peeked at"}.`,
          );
        const startedAt = new Date(now).toISOString();
        const endsAt = new Date(now + this.effective() * 60_000).toISOString();
        this.active.push({ groupID: g.id, startedAt, endsAt });
        this.lastStart.set(g.id, now);
        state.bypasses.push({
          id: crypto.randomUUID(),
          groupID: g.id,
          groupName: g.name,
          startedAt,
          endsAt,
          reason: "peek",
        });
        return `Peek at ${g.name} started in this preview. No device settings changed.`;
      }
      case "useBonusPeek": {
        const peek = state.peek!;
        if (peek.unavailableReason) throw new Error(peek.unavailableReason);
        const g = state.groups.find((x) => x.id === command.groupID);
        if (!g) throw new Error("A chosen group no longer exists.");
        if (!g.bonusPeek?.ok)
          throw new Error(
            `${g.name}: ${g.bonusPeek?.reason ?? "no bonus peek now"}.`,
          );
        const minutes = this.effective();
        const cost = Math.ceil(minutes / 5);
        const startedAt = new Date(now).toISOString();
        const endsAt = new Date(now + minutes * 60_000).toISOString();
        // It never uses or resets the group's regular peek.
        this.active.push({ groupID: g.id, startedAt, endsAt, bonus: true });
        const until = now + this.penaltyDays * DAY;
        this.penalties.push({ minutes: cost, at: until });
        state.bypasses.push({
          id: crypto.randomUUID(),
          groupID: g.id,
          groupName: g.name,
          startedAt,
          endsAt,
          reason: "bonusPeek",
          bonusCostMinutes: cost,
        });
        return `Bonus peek at ${g.name} started in this preview. Peeks are ${this.effective()} min until ${moment(new Date(until).toISOString())}. No device settings changed.`;
      }
      case "setPeekSettings": {
        const { minutes, intervalHours, bonusPenaltyDays } = command;
        if (bonusPenaltyDays !== undefined) {
          const [minD, maxD] = bonusPenaltyDaysRange;
          if (
            !Number.isInteger(bonusPenaltyDays) ||
            bonusPenaltyDays < minD ||
            bonusPenaltyDays > maxD
          )
            throw new Error("Choose 1 to 14 days.");
          // Longer applies now; shorter waits 4 days.
          if (bonusPenaltyDays >= this.penaltyDays) {
            this.penaltyDays = bonusPenaltyDays;
            this.pendingDays = null;
          } else
            this.pendingDays = {
              value: bonusPenaltyDays,
              at: now + PEEK_LOOSENING_DELAY,
            };
        }
        const [minM, maxM] = peekMinutesRange;
        const [minH, maxH] = peekIntervalHoursRange;
        if (
          !Number.isInteger(minutes) ||
          minutes < minM ||
          minutes > maxM ||
          !Number.isInteger(intervalHours) ||
          intervalHours < minH ||
          intervalHours > maxH
        )
          throw new Error("Choose 1 to 30 minutes and 1 to 24 hours.");
        // Tightening applies now; any loosening waits 4 days.
        const looser =
          minutes > this.minutes || intervalHours < this.intervalHours;
        this.minutes = Math.min(this.minutes, minutes);
        this.intervalHours = Math.max(this.intervalHours, intervalHours);
        this.pending = looser
          ? { minutes, intervalHours, at: now + PEEK_LOOSENING_DELAY }
          : null;
        return looser
          ? "Longer or more frequent peeks apply in 4 days."
          : this.pendingDays
            ? "A shorter bonus peek cost applies in 4 days."
            : "Peek settings saved.";
      }
      case "cancelPeekChange":
        this.pending = null;
        this.pendingDays = null;
        return "The change was cancelled.";
      default:
        throw new Error("Not a peek command.");
    }
  }
}

export function createPreviewAdapter(reference = false): Adapter {
  let state = reference ? nativeReferenceSnapshot() : previewSnapshot(),
    revision = 1;
  const hall = reference ? null : new PreviewHallPasses();
  const peeks = reference ? null : new PreviewPeeks();
  if (hall) {
    // One group says no, so the preview shows a pass that cannot pause it.
    const video = state.groups.find((g) => g.id === "video");
    if (video) video.hallPassAllowed = false;
  }
  const reply = () => {
    hall?.apply(state);
    peeks?.apply(state);
    state = refresh(state);
    peeks?.judge(state);
    return state;
  };
  return {
    async send(command) {
      if (command.type === "snapshot") return { snapshot: reply() };
      if (
        hall &&
        (command.type === "useHallPass" ||
          command.type === "endHallPass" ||
          command.type === "setHallPassesPerWeek" ||
          command.type === "cancelHallPassChange")
      ) {
        if (command.revision !== state.revision)
          throw new Error("This view is out of date. Refresh and try again.");
        const message = hall.run(state, command);
        state = { ...state, revision: `preview-${++revision}` };
        return { snapshot: reply(), message };
      }
      if (
        peeks &&
        (command.type === "usePeek" ||
          command.type === "useBonusPeek" ||
          command.type === "setPeekSettings" ||
          command.type === "cancelPeekChange")
      ) {
        if (command.revision !== state.revision)
          throw new Error("This view is out of date. Refresh and try again.");
        reply();
        const message = peeks.run(state, command);
        state = { ...state, revision: `preview-${++revision}` };
        return { snapshot: reply(), message };
      }
      if (
        command.type === "saveGroup" ||
        command.type === "deleteGroup" ||
        command.type === "installPreset"
      ) {
        if (command.revision !== state.revision)
          throw new Error("This view is out of date. Refresh before saving.");
        if (command.type === "saveGroup") {
          const group = {
            ...structuredClone(command.group),
            status: "unsupported" as const,
            detail: "Saved in this preview only. Not enforced.",
          };
          const index = state.groups.findIndex((g) => g.id === group.id);
          if (index >= 0) state.groups[index] = group;
          else state.groups.push(group);
        } else if (command.type === "installPreset") {
          const p = presets.find((v) => v.id === command.presetID);
          if (!p) throw new Error("Unknown preset.");
          const [start, end, days] =
            p.id === "work-hours"
              ? [540, 1020, [2, 3, 4, 5, 6]]
              : p.id === "evenings-off"
                ? [1260, 420, [1, 2, 3, 4, 5, 6, 7]]
                : [0, 1440, [1, 2, 3, 4, 5, 6, 7]];
          state.groups.push({
            id: crypto.randomUUID(),
            name: p.name,
            enabled: true,
            domains: ["example.com"],
            applications: [],
            schedule: {
              mode: "block",
              slots: [
                {
                  id: crypto.randomUUID(),
                  weekdays: days as number[],
                  startMinutes: start as number,
                  endMinutes: end as number,
                },
              ],
            },
            changePolicy: {
              kind: p.lock,
              words: 40,
              delayDays:
                p.lock === "delay" ? 1 : p.lock === "checkpoints" ? 7 : 0,
            },
            temporaryPolicy: {
              allowed: p.id === "work-hours",
              words: 40,
              maximumMinutes: 60,
              resetDays: null,
            },
            status: "unsupported",
            detail: "Saved in this preview only. Not enforced.",
            canEdit: true,
          });
        } else
          state.groups = state.groups.filter((g) => g.id !== command.groupID);
        state = { ...state, revision: `preview-${++revision}` };
        return {
          snapshot: reply(),
          message: "Preview updated. No device settings changed.",
        };
      }
      throw new Error(
        "This operation requires a connected native policy engine; it is not simulated.",
      );
    },
    dispose() {},
  };
}
