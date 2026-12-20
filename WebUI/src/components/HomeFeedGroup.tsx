import type { ReactNode } from "react";
import type { FeedItem, LiveMeeting, MeetingEvent } from "../bridge";
import {
  formatFeedTime,
  upcomingHoverMeta,
  upcomingRestStatus,
  type FeedDayGroup,
  type UpcomingStatusTone,
} from "../homeFeed";
import { eventStatus } from "../meetings";
import { useMeetingsNow } from "../meetings";
import { isWindowsPlatform } from "../platform";
import { BrandMark } from "./AppLogo";
import type { MenuEntry, MenuSpec } from "./ContextMenu";
import { Icons } from "./Icons";

export interface CalendarEventMenuActions {
  now: number;
  live: LiveMeeting | null | undefined;
  recording: boolean;
  busy?: boolean;
  onOpenMeeting: (meetingId: string) => void;
  onJoin: (eventId: string) => void;
  onRecord: (eventId: string) => void;
  onContinue: (meetingId: string) => void;
  onRemove: (ev: MeetingEvent) => void;
}

interface UpcomingActionsProps {
  ev: MeetingEvent;
  now: number;
  live: LiveMeeting | null | undefined;
  busy: boolean;
  recording: boolean;
  onJoin: (eventId: string) => void;
  onRecord: (eventId: string) => void;
  onContinue: (meetingId: string) => void;
  onOpenMeeting: (meetingId: string) => void;
}

function liveRowState(activeLive: LiveMeeting | null) {
  if (!activeLive) {
    return { isLiveRecording: false, isLiveProcessing: false, liveMeetingId: null };
  }
  const isLiveRecording = activeLive.phase === "recording" || activeLive.phase === "starting";
  return {
    isLiveRecording,
    isLiveProcessing: activeLive.phase === "processing",
    liveMeetingId: isLiveRecording ? (activeLive.meetingId ?? null) : null,
  };
}

/** Shared continuation eligibility so row buttons and right-click menus agree across platforms. */
export function continuableMeetingId(ev: MeetingEvent): string | null {
  return ev.recordedMeetingId ?? null;
}

function resolveUpcomingActions(ev: MeetingEvent, live: LiveMeeting | null | undefined, recording: boolean) {
  const activeLive = live && live.eventId === ev.id ? live : null;
  const { isLiveRecording, isLiveProcessing, liveMeetingId } = liveRowState(activeLive);
  const processingAny = live?.phase === "processing";
  const winError = isWindowsPlatform() && live?.phase === "error";
  return {
    liveMeetingId,
    isLiveRecording,
    isLiveProcessing,
    canStart: !isLiveRecording && !isLiveProcessing && !recording && !processingAny && !winError,
  };
}

function calendarEventStartMenuEntry(
  ev: MeetingEvent,
  isPast: boolean,
  canStart: boolean,
  actions: CalendarEventMenuActions,
): MenuEntry | null {
  if (!canStart) return null;
  const recordedId = continuableMeetingId(ev);
  const disabled = Boolean(actions.busy);
  if (recordedId) {
    return {
      type: "item",
      label: "Continue Recording",
      icon: <Icons.record />,
      disabled,
      onSelect: () => actions.onContinue(recordedId),
    };
  }
  if (isPast) return null;
  return {
    type: "item",
    label: "Record Meeting",
    icon: <Icons.record />,
    disabled,
    onSelect: () => actions.onRecord(ev.id),
  };
}

function calendarEventTopEntries(ev: MeetingEvent, actions: CalendarEventMenuActions): MenuEntry[] {
  const isPast = eventStatus(ev, actions.now) === "past";
  const resolved = resolveUpcomingActions(ev, actions.live, actions.recording);
  const entries: MenuEntry[] = [];
  if (resolved.liveMeetingId) {
    const liveId = resolved.liveMeetingId;
    entries.push({
      type: "item",
      label: "Open Notes",
      icon: <Icons.note />,
      onSelect: () => actions.onOpenMeeting(liveId),
    });
  }
  if (!isPast && ev.url) {
    entries.push({
      type: "item",
      label: "Join Meeting",
      icon: <Icons.external />,
      onSelect: () => actions.onJoin(ev.id),
    });
  }
  const startEntry = calendarEventStartMenuEntry(ev, isPast, resolved.canStart, actions);
  if (startEntry) entries.push(startEntry);
  return entries;
}

function calendarEventRemoveEntry(ev: MeetingEvent, actions: CalendarEventMenuActions): MenuEntry {
  const resolved = resolveUpcomingActions(ev, actions.live, actions.recording);
  const disabled = resolved.isLiveRecording || resolved.isLiveProcessing;
  const hint = resolved.isLiveRecording ? "Recording" : resolved.isLiveProcessing ? "Saving" : undefined;
  return {
    type: "item",
    label: "Remove from Today",
    icon: <Icons.trash />,
    danger: true,
    disabled,
    hint,
    onSelect: () => actions.onRemove(ev),
  };
}

/** Declarative right-click context menu for calendar meeting rows across Home, schedule popover, and panel. */
export function buildCalendarEventMenuSpec(ev: MeetingEvent, actions: CalendarEventMenuActions): MenuSpec {
  const top = calendarEventTopEntries(ev, actions);
  const removeEntry = calendarEventRemoveEntry(ev, actions);
  const entries: MenuEntry[] = top.length > 0 ? [...top, { type: "separator" }, removeEntry] : [removeEntry];
  return { entries };
}

function isEmphasizedTone(tone: UpcomingStatusTone): boolean {
  return tone === "now" || tone === "soon" || tone === "recording";
}

function UpcomingIndicator({ tone }: { tone: UpcomingStatusTone }) {
  if (tone === "recording") return <span className="mc-rec small" aria-hidden="true" />;
  if (tone === "paused") return <span className="mc-rec small paused" aria-hidden="true" />;
  const cls = tone === "now" || tone === "soon" || tone === "processing" ? "up-ring is-next" : "up-ring";
  return <span className={cls} aria-hidden="true" />;
}

/** The conferencing app's own mark, with the status ring as a corner badge; in-person and live rows keep the bare indicator. */
function UpcomingMark({ url, tone }: { url: string | null; tone: UpcomingStatusTone }) {
  const indicator = <UpcomingIndicator tone={tone} />;
  if (!url || tone === "recording" || tone === "paused") return indicator;
  return (
    <span className="cal-mark">
      <BrandMark source={{ url }} size={16} fallback={<Icons.meeting />} />
      {indicator}
    </span>
  );
}

/** Right side at rest: a status pill for what's next or live, otherwise quiet "until · people" context. */
function UpcomingRest({
  ev,
  live,
  isLiveClock,
  status,
  hoverMeta,
}: {
  ev: MeetingEvent;
  live: LiveMeeting | null;
  isLiveClock: boolean;
  status: { text: string; tone: UpcomingStatusTone };
  hoverMeta: string;
}) {
  if (!status.text) return <span className="cal-rest tabular">{hoverMeta}</span>;
  return (
    <span className={"row-rest tabular" + (isEmphasizedTone(status.tone) ? " is-next" : "")}>
      {isLiveClock && live ? <LiveUpcomingRestText ev={ev} live={live} /> : status.text}
    </span>
  );
}

function UpcomingStartButton({
  ev,
  busy,
  onRecord,
  onContinue,
}: {
  ev: MeetingEvent;
  busy: boolean;
  onRecord: (eventId: string) => void;
  onContinue: (meetingId: string) => void;
}) {
  const recordedId = continuableMeetingId(ev);
  if (recordedId) {
    return (
      <button
        type="button"
        className="mc-btn rec"
        disabled={busy}
        onClick={() => onContinue(recordedId)}
        aria-label={`Continue ${ev.title}`}
      >
        <span className="dot" aria-hidden="true" />
        Continue
      </button>
    );
  }
  return (
    <button
      type="button"
      className="mc-btn rec"
      disabled={busy}
      onClick={() => onRecord(ev.id)}
      aria-label={`Record ${ev.title}`}
    >
      <span className="dot" aria-hidden="true" />
      Record
    </button>
  );
}

function UpcomingRowActions({
  ev,
  hoverMeta,
  liveMeetingId,
  busy,
  canStart,
  isLiveProcessing,
  onJoin,
  onRecord,
  onContinue,
  onOpenMeeting,
}: {
  ev: MeetingEvent;
  hoverMeta: string;
  liveMeetingId: string | null;
  busy: boolean;
  canStart: boolean;
  isLiveProcessing: boolean;
  onJoin: (eventId: string) => void;
  onRecord: (eventId: string) => void;
  onContinue: (meetingId: string) => void;
  onOpenMeeting: (meetingId: string) => void;
}) {
  if (isLiveProcessing) return null;
  const showJoin = Boolean(ev.url);
  if (!showJoin && !liveMeetingId && !canStart) return null;
  return (
    <span className="row-acts row-acts-up">
      <span className="row-meta tabular">{hoverMeta}</span>
      {showJoin && (
        <button
          type="button"
          className={liveMeetingId ? "mc-btn" : "mc-btn pri"}
          onClick={() => onJoin(ev.id)}
          aria-label={`Join ${ev.title}`}
        >
          Join
        </button>
      )}
      {liveMeetingId && (
        <button
          type="button"
          className="mc-btn pri"
          onClick={() => onOpenMeeting(liveMeetingId)}
          aria-label={`Open ${ev.title}`}
        >
          Open
        </button>
      )}
      {canStart && <UpcomingStartButton ev={ev} busy={busy} onRecord={onRecord} onContinue={onContinue} />}
    </span>
  );
}

function LiveUpcomingRestText({
  ev,
  live,
}: {
  ev: MeetingEvent;
  live: LiveMeeting;
}) {
  const now = useMeetingsNow();
  return <>{upcomingRestStatus(ev, now, live).text}</>;
}

/** Displays one of today's upcoming or active calendar meetings inside the Home All feed. */
export function UpcomingMeetingRow({
  ev,
  now,
  live,
  busy,
  recording,
  onJoin,
  onRecord,
  onContinue,
  onOpenMeeting,
}: UpcomingActionsProps) {
  const st = eventStatus(ev, now);
  const startTime = formatFeedTime(ev.start);
  const endTime = formatFeedTime(ev.end);
  const activeLive = live && live.eventId === ev.id ? live : null;
  const isLiveClock = Boolean(activeLive && (activeLive.phase === "recording" || activeLive.phase === "starting"));
  const status = upcomingRestStatus(ev, now, live);
  const hoverMeta = upcomingHoverMeta(ev);
  const actions = resolveUpcomingActions(ev, live, recording);
  const ariaLabel = `${ev.title}, ${startTime} to ${endTime}${status.text ? `, ${status.text}` : ""}`;

  return (
    <div
      className="row row-upcoming"
      data-upcoming-event-id={ev.id}
      data-ctx="calendar-event"
      data-ctx-id={ev.id}
      data-event-status={st}
      data-upcoming-tone={status.tone}
    >
      <div className="row-hit" tabIndex={0} aria-label={ariaLabel}>
        <span className="t">{startTime}</span>
        <span className="k">
          <UpcomingMark url={ev.url} tone={status.tone} />
        </span>
        <span className="w">
          <span className="ttl">{ev.title}</span>
        </span>
        <span className="row-right">
          <UpcomingRest ev={ev} live={activeLive} isLiveClock={isLiveClock} status={status} hoverMeta={hoverMeta} />
        </span>
      </div>
      <UpcomingRowActions
        ev={ev}
        hoverMeta={hoverMeta}
        liveMeetingId={actions.liveMeetingId}
        busy={busy}
        canStart={actions.canStart}
        isLiveProcessing={actions.isLiveProcessing}
        onJoin={onJoin}
        onRecord={onRecord}
        onContinue={onContinue}
        onOpenMeeting={onOpenMeeting}
      />
    </div>
  );
}

/** Groups today's calendar meetings in their own card, apart from what was captured today. */
function CalendarToday({ count, children }: { count: number; children: ReactNode }) {
  const countLabel = `${count} ${count === 1 ? "meeting" : "meetings"}`;
  return (
    <section className="cal-today" data-calendar-today aria-labelledby="cal-today-title">
      <header className="cal-today-h">
        <span className="cal-today-ic" aria-hidden="true">
          <Icons.calendar />
        </span>
        <span className="cal-today-ttl" id="cal-today-title">
          On your calendar
        </span>
        <span className="cal-today-n tabular">{countLabel}</span>
      </header>
      <div className="cal-today-rows">{children}</div>
    </section>
  );
}

/** Renders a single day group in the feed, placing meetings at the top in the Home All view. */
export function HomeFeedGroup({
  group,
  renderRow,
  now,
  live,
  busy,
  recording,
  onJoin,
  onRecord,
  onContinue,
  onOpenMeeting,
}: {
  group: FeedDayGroup;
  renderRow: (item: FeedItem) => ReactNode;
  now: number;
  live: LiveMeeting | null | undefined;
  busy: boolean;
  recording: boolean;
  onJoin: (eventId: string) => void;
  onRecord: (eventId: string) => void;
  onContinue: (meetingId: string) => void;
  onOpenMeeting: (meetingId: string) => void;
}) {
  const upcomingRows = group.upcomingEvents.map((ev) => (
    <UpcomingMeetingRow
      key={`upcoming:${ev.id}`}
      ev={ev}
      now={now}
      live={live}
      busy={busy}
      recording={recording}
      onJoin={onJoin}
      onRecord={onRecord}
      onContinue={onContinue}
      onOpenMeeting={onOpenMeeting}
    />
  ));

  return (
    <div data-day-key={group.key}>
      <div className="group-h"><span>{group.label}{group.dateLabel ? <span className="group-h-date">, {group.dateLabel}</span> : null}</span></div>
      {upcomingRows.length > 0 && <CalendarToday count={upcomingRows.length}>{upcomingRows}</CalendarToday>}
      {group.items.length > 0 && (
        <div className="rows">
          {group.groupMeetingsAtTop ? (
            <>
              {group.meetings.map(renderRow)}
              <div className="feed-split" role="separator" data-feed-split />
              {group.otherItems.map(renderRow)}
            </>
          ) : (
            group.items.map(renderRow)
          )}
        </div>
      )}
    </div>
  );
}
