import type { FeedItem, LiveMeeting, MeetingEvent } from "./bridge";
import { eventStatus, liveElapsed, relative } from "./meetings";

export interface FeedDayGroup {
  key: string;
  label: string;
  /** Full calendar date shown after "Today" in the feed header; only set on today's group. */
  dateLabel?: string;
  isToday: boolean;
  upcomingEvents: MeetingEvent[];
  meetings: FeedItem[];
  otherItems: FeedItem[];
  items: FeedItem[];
  totalCount: number;
  groupMeetingsAtTop: boolean;
}

export type UpcomingStatusTone = "later" | "soon" | "now" | "recording" | "paused" | "processing";
export interface UpcomingRestStatus { text: string; tone: UpcomingStatusTone; }
export interface RowHoverMeta { text: string; tabular: boolean; }

const DAY_MS = 86_400_000;
const TIME_FMT = new Intl.DateTimeFormat([], { hour: "2-digit", minute: "2-digit", hour12: false });
const WEEKDAY_FMT = new Intl.DateTimeFormat([], { weekday: "long" });
const SHORT_DATE_FMT = new Intl.DateTimeFormat([], { weekday: "short", day: "numeric", month: "short" });
const TODAY_DATE_FMT = new Intl.DateTimeFormat("en-US", { weekday: "long", month: "long", day: "numeric" });

/** Formats an ISO timestamp as a 24-hour local clock string for feed rows. */
export function formatFeedTime(iso: string): string {
  return TIME_FMT.format(new Date(iso));
}

/** Returns epoch milliseconds for local midnight of the given date. */
export function localDayStartMs(date: Date): number {
  return new Date(date.getFullYear(), date.getMonth(), date.getDate()).getTime();
}

/** Returns the canonical local calendar day key (`YYYY-MM-DD`). */
export function localDayKey(date: Date): string {
  const year = date.getFullYear();
  const month = String(date.getMonth() + 1).padStart(2, "0");
  const day = String(date.getDate()).padStart(2, "0");
  return `${year}-${month}-${day}`;
}

/** Formats a human-readable section label from a local day-start timestamp. */
export function dayLabelFromStart(dayStartMs: number, todayStartMs: number): string {
  const diff = Math.round((todayStartMs - dayStartMs) / DAY_MS);
  if (diff === 0) return "Today";
  if (diff === 1) return "Yesterday";
  const date = new Date(dayStartMs);
  return (diff > 1 && diff < 7 ? WEEKDAY_FMT : SHORT_DATE_FMT).format(date);
}

/** Formats today's full date for the feed header, e.g. `Monday, December 14`. */
export function formatTodayFeedDate(dayStartMs: number): string {
  return TODAY_DATE_FMT.format(new Date(dayStartMs));
}

/** Formats a human-readable day label (`Today`, `Yesterday`, weekday, or short date) for an ISO timestamp. */
export function dayLabel(iso: string, nowMs = Date.now()): string {
  const date = new Date(iso);
  return dayLabelFromStart(localDayStartMs(date), localDayStartMs(new Date(nowMs)));
}

function isValidTodayEvent(ev: MeetingEvent, todayKey: string, nowMs: number): boolean {
  const start = new Date(ev.start);
  const end = new Date(ev.end);
  if (Number.isNaN(start.getTime()) || Number.isNaN(end.getTime())) return false;
  if (eventStatus(ev, nowMs) === "past") return false;
  return localDayKey(start) === todayKey || localDayKey(end) === todayKey;
}

function isAlreadyRecordedToday(
  ev: MeetingEvent,
  recordedIds: ReadonlySet<string>,
  live: LiveMeeting | null | undefined,
): boolean {
  if (ev.recordedMeetingId && recordedIds.has(ev.recordedMeetingId.toLowerCase())) return true;
  return Boolean(live && live.eventId === ev.id && live.meetingId && recordedIds.has(live.meetingId.toLowerCase()));
}

/** Filters today's non-past calendar events not yet recorded, sorted earliest-first. */
export function upcomingEventsForToday(
  events: readonly MeetingEvent[],
  todayRecordedMeetings: readonly FeedItem[],
  live: LiveMeeting | null | undefined,
  nowMs: number,
): MeetingEvent[] {
  const todayKey = localDayKey(new Date(nowMs));
  const recordedIds = new Set(todayRecordedMeetings.map((it) => it.id.toLowerCase()));
  return events
    .filter((ev) => isValidTodayEvent(ev, todayKey, nowMs) && !isAlreadyRecordedToday(ev, recordedIds, live))
    .sort((a, b) => new Date(a.start).getTime() - new Date(b.start).getTime() || a.id.localeCompare(b.id));
}

function groupItemsByLocalDay(items: readonly FeedItem[]) {
  const buckets = new Map<string, { dayStartMs: number; items: FeedItem[] }>();
  for (const it of items) {
    const date = new Date(it.date);
    if (Number.isNaN(date.getTime())) continue;
    const key = localDayKey(date);
    const existing = buckets.get(key);
    if (existing) existing.items.push(it);
    else buckets.set(key, { dayStartMs: localDayStartMs(date), items: [it] });
  }
  for (const bucket of buckets.values()) {
    bucket.items.sort((a, b) => new Date(b.date).getTime() - new Date(a.date).getTime());
  }
  return buckets;
}

function toFeedDayGroup(opts: {
  key: string;
  dayStartMs: number;
  todayKey: string;
  todayStartMs: number;
  dayItems: FeedItem[];
  todayUpcoming: MeetingEvent[];
  groupHomeMeetings: boolean;
}): FeedDayGroup {
  const isToday = opts.key === opts.todayKey;
  const label = dayLabelFromStart(opts.dayStartMs, opts.todayStartMs);
  const dateLabel = isToday ? formatTodayFeedDate(opts.dayStartMs) : undefined;
  if (!opts.groupHomeMeetings) {
    return {
      key: opts.key,
      label,
      dateLabel,
      isToday,
      upcomingEvents: [],
      meetings: [],
      otherItems: opts.dayItems,
      items: opts.dayItems,
      totalCount: opts.dayItems.length,
      groupMeetingsAtTop: false,
    };
  }
  const meetings = opts.dayItems.filter((it) => it.kind === "meeting");
  const otherItems = opts.dayItems.filter((it) => it.kind !== "meeting");
  const upcomingEvents = isToday ? opts.todayUpcoming : [];
  const items = [...meetings, ...otherItems];
  const groupMeetingsAtTop = meetings.length > 0 && otherItems.length > 0;
  return {
    key: opts.key,
    label,
    dateLabel,
    isToday,
    upcomingEvents,
    meetings,
    otherItems,
    items,
    totalCount: upcomingEvents.length + items.length,
    groupMeetingsAtTop,
  };
}

/** Groups feed items by local day, optionally hoisting meetings to the top and injecting today's upcoming events. */
export function buildFeedGroups(opts: {
  items: readonly FeedItem[];
  events?: readonly MeetingEvent[];
  live?: LiveMeeting | null;
  nowMs?: number;
  groupHomeMeetings: boolean;
}): FeedDayGroup[] {
  const nowMs = opts.nowMs ?? Date.now();
  const todayDate = new Date(nowMs);
  const todayKey = localDayKey(todayDate);
  const todayStartMs = localDayStartMs(todayDate);
  const buckets = groupItemsByLocalDay(opts.items);

  let todayUpcoming: MeetingEvent[] = [];
  if (opts.groupHomeMeetings && opts.events) {
    const todayBucket = buckets.get(todayKey);
    const todayMeetings = todayBucket ? todayBucket.items.filter((it) => it.kind === "meeting") : [];
    todayUpcoming = upcomingEventsForToday(opts.events, todayMeetings, opts.live, nowMs);
    if (todayUpcoming.length > 0 && !todayBucket) {
      buckets.set(todayKey, { dayStartMs: todayStartMs, items: [] });
    }
  }

  return [...buckets.entries()]
    .sort((a, b) => b[1].dayStartMs - a[1].dayStartMs)
    .map(([key, bucket]) =>
      toFeedDayGroup({
        key,
        dayStartMs: bucket.dayStartMs,
        todayKey,
        todayStartMs,
        dayItems: bucket.items,
        todayUpcoming,
        groupHomeMeetings: opts.groupHomeMeetings,
      }),
    );
}

function joinParts(parts: (string | null)[]): string {
  return parts.filter((part): part is string => Boolean(part)).join(" · ");
}

function liveRestStatus(activeLive: LiveMeeting, nowMs: number): UpcomingRestStatus | null {
  if (activeLive.phase === "recording" || activeLive.phase === "starting") {
    const label = activeLive.paused ? "Paused" : "Recording";
    return { text: `${label} · ${liveElapsed(activeLive, nowMs)}`, tone: activeLive.paused ? "paused" : "recording" };
  }
  if (activeLive.phase === "processing") return { text: "Saving…", tone: "processing" };
  return null;
}

/** Computes the right-edge resting status text and tone for an upcoming or live calendar meeting row. */
export function upcomingRestStatus(ev: MeetingEvent, nowMs: number, live: LiveMeeting | null | undefined): UpcomingRestStatus {
  const activeLive = live && live.eventId === ev.id ? live : null;
  const liveStatus = activeLive ? liveRestStatus(activeLive, nowMs) : null;
  if (liveStatus) return liveStatus;
  const st = eventStatus(ev, nowMs);
  if (st === "now") return { text: "now", tone: "now" };
  if (st === "soon") return { text: relative(ev, nowMs), tone: "soon" };
  return { text: "", tone: "later" };
}

/** Formats hover metadata ("until HH:MM · N people") for an upcoming calendar meeting row. */
export function upcomingHoverMeta(ev: MeetingEvent): string {
  const people = ev.attendees > 1 ? `${ev.attendees} people` : null;
  return joinParts([`until ${formatFeedTime(ev.end)}`, people]);
}

function timedRowHoverMeta(kind: "meeting" | "memo", durationText: string, wordCount: number | null): RowHoverMeta | null {
  const words = wordCount ? `${wordCount.toLocaleString()} words` : null;
  const text = joinParts([durationText || null, words]);
  if (text) return { text, tabular: true };
  return kind === "memo" ? { text: "Memo", tabular: false } : null;
}

/** Builds hover-only metadata shown on the right of a feed row. */
export function rowHoverMeta(
  opts: { kind: FeedItem["kind"]; durationText: string; wordCount: number | null; where: string | null; botName: string | null },
): RowHoverMeta | null {
  if (opts.kind === "meeting" || opts.kind === "memo") return timedRowHoverMeta(opts.kind, opts.durationText, opts.wordCount);
  if (opts.kind === "command") {
    const label = opts.botName ? opts.botName : opts.where;
    return { text: label ?? "Command", tabular: false };
  }
  return { text: opts.where ?? "Dictation", tabular: false };
}
