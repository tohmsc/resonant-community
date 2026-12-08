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
import { isWindowsPlatform } from "../platform";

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

function resolveUpcomingActions(ev: MeetingEvent, live: LiveMeeting | null | undefined, recording: boolean) {
  const activeLive = live && live.eventId === ev.id ? live : null;
  const { isLiveRecording, isLiveProcessing, liveMeetingId } = liveRowState(activeLive);
  const processingAny = live?.phase === "processing";
  return {
    liveMeetingId,
    isLiveProcessing,
    canStart: !isLiveRecording && !isLiveProcessing && !recording && !processingAny,
  };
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
  const recordedId = ev.recordedMeetingId && !isWindowsPlatform() ? ev.recordedMeetingId : null;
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
      <span className="row-meta mono">{hoverMeta}</span>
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
  const status = upcomingRestStatus(ev, now, live);
  const hoverMeta = upcomingHoverMeta(ev);
  const actions = resolveUpcomingActions(ev, live, recording);
  const ariaLabel = `${ev.title}, ${startTime} to ${endTime}${status.text ? `, ${status.text}` : ""}`;

  return (
    <div
      className="row row-upcoming"
      data-upcoming-event-id={ev.id}
      data-event-status={st}
      data-upcoming-tone={status.tone}
    >
      <div className="row-hit" aria-label={ariaLabel}>
        <span className="t">{startTime}</span>
        <span className="k">
          <UpcomingIndicator tone={status.tone} />
        </span>
        <span className="w">
          <span className="ttl">{ev.title}</span>
        </span>
        <span className="row-right">
          {status.text && (
            <span className={"row-rest mono" + (isEmphasizedTone(status.tone) ? " is-next" : "")}>{status.text}</span>
          )}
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
      <div className="group-h">{group.label}</div>
      <div className="rows">
        {upcomingRows}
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
    </div>
  );
}
