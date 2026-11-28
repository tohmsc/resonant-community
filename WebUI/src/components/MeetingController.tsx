import { useRef, useState } from "react";
import { Popover } from "@base-ui/react/popover";
import { call } from "../bridge";
import { clock, eventStatus, liveElapsed, relative, useMeetings } from "../meetings";
import { BrandMark } from "./AppLogo";
import { Icons } from "./Icons";

// Top-centre meeting controller: one pill that always answers "what's my
// meeting situation?" — recording now, starting soon, next today, or nothing.
// Click it for today's schedule. When a meeting is on, the panel button opens
// the side panel.

const plural = new Intl.PluralRules();
const meetingCount = (n: number) => (n === 0 ? "" : `${n} ${plural.select(n) === "one" ? "meeting" : "meetings"}`);

export function MeetingController({ panelOpen, onTogglePanel, onOpenMeetings }: { panelOpen?: boolean; onTogglePanel?: () => void; onOpenMeetings?: () => void }) {
  const { data, busy, now, recording, focus, focusStatus, record, stop, join } = useMeetings();
  const [open, setOpen] = useState(() => new URLSearchParams(location.search).get("meetings") === "open");
  const popRef = useRef<HTMLDivElement>(null);

  if (!data) return <div className="mc-slot" data-drag />;
  const live = data.live;
  const events = data.events;

  let body: React.ReactNode;
  let action: React.ReactNode = null;

  if (live && (live.phase === "recording" || live.phase === "starting")) {
    body = (
      <>
        <span className={"mc-rec" + (live.paused ? " paused" : "")} aria-hidden="true" />
        <span className="mc-time">{liveElapsed(live, now)}</span>
        <span className="mc-title">{live.title ?? "Meeting"}</span>
        {live.paused && <span className="mc-meta">Paused</span>}
      </>
    );
    action = <button className="mc-btn stop" onClick={stop} disabled={busy} aria-label="Stop recording"><span className="sq" />Stop</button>;
  } else if (live?.phase === "processing") {
    body = <><span className="mc-dots" aria-hidden="true"><i /><i /><i /></span><span className="mc-title">Writing up {live.title ?? "the meeting"}</span></>;
  } else if (live?.phase === "detecting") {
    body = <><BrandMark source={{ appName: live.appName }} size={14} fallback={<Icons.meeting />} /><span className="mc-title">{live.title ?? "Meeting detected"}</span><span className="mc-meta">detected</span></>;
    action = <button className="mc-btn rec" onClick={() => record()} disabled={busy}><span className="dot" />Record</button>;
  } else if (focus && (focusStatus === "now" || focusStatus === "soon")) {
    body = (
      <>
        <BrandMark source={{ url: focus.url }} size={14} fallback={<Icons.meeting />} />
        <span className="mc-title">{focus.title}</span>
        <span className="mc-meta">{relative(focus, now)}</span>
      </>
    );
    action = (
      <>
        {focus.url && <button className="mc-btn" onClick={() => join(focus.id)}>Join</button>}
        <button className="mc-btn rec" onClick={() => record(focus.id)} disabled={busy}><span className="dot" />Record</button>
      </>
    );
  } else if (focus) {
    body = <><span className="mc-meta">Next</span><span className="mc-time">{clock(focus.start)}</span><span className="mc-title">{focus.title}</span></>;
  } else {
    body = <span className="mc-meta">{data.calendarAccess ? "No more meetings today" : "Meetings"}</span>;
    action = <button className="mc-btn rec" onClick={() => record()} disabled={busy}><span className="dot" />Record</button>;
  }

  return (
    <div className="mc-slot" data-drag>
      <Popover.Root open={open} onOpenChange={setOpen}>
        <div className={"mc" + (recording ? " is-rec" : "")}>
          <Popover.Trigger className="mc-main" aria-haspopup="dialog" aria-describedby="mc-hint">{body}<span id="mc-hint" hidden>Opens today’s meetings</span></Popover.Trigger>
          {(action || onTogglePanel) && (
            <span className="mc-actions">
              {action}
              {onTogglePanel && (
                <button className={"mc-btn icon" + (panelOpen ? " on" : "")} onClick={onTogglePanel} aria-label={panelOpen ? "Hide meeting panel" : "Show meeting panel"} aria-pressed={panelOpen}>
                  <Icons.panel />
                </button>
              )}
            </span>
          )}
        </div>
        <Popover.Portal>
          <Popover.Positioner side="bottom" align="center" sideOffset={8}>
            <Popover.Popup className="mc-pop" ref={popRef} initialFocus={(type) => (type === "keyboard" ? true : popRef.current)}>
              <div className="mc-pop-h">
                <span className="eyebrow">Today</span>
                <span className="eyebrow">{meetingCount(events.length)}</span>
              </div>
              {!data.calendarAccess && <p className="mc-empty">Connect your calendar in Settings to see meetings here.</p>}
              {data.calendarAccess && events.length === 0 && <p className="mc-empty">Nothing on your calendar today.</p>}
              <div className="mc-list">
                {events.map((ev) => {
                  const st = eventStatus(ev, now);
                  return (
                    <div key={ev.id} className={"mc-ev " + st}>
                      <span className="mc-ev-t">{clock(ev.start)}<br /><span>{clock(ev.end)}</span></span>
                      <span className="mc-ev-k"><BrandMark source={{ url: ev.url }} size={16} fallback={<Icons.meeting />} /></span>
                      <span className="mc-ev-w">
                        <span className="ttl">{ev.title}</span>
                        <span className="sub">{st === "now" ? "Now" : st === "past" ? "Ended" : relative(ev, now)}{ev.attendees > 1 ? ` · ${ev.attendees} people` : ""}</span>
                      </span>
                      {st !== "past" && (
                        <span className={"mc-ev-a" + (st === "now" || st === "soon" ? " show" : "")}>
                          {ev.url && <button className="mc-btn" onClick={() => join(ev.id)}>Join</button>}
                          {!recording && <button className="mc-btn rec" onClick={() => record(ev.id)} disabled={busy}><span className="dot" />Record</button>}
                        </span>
                      )}
                    </div>
                  );
                })}
              </div>
              <div className="mc-pop-f">
                {!recording && <button className="btn g sm" onClick={() => record()} disabled={busy}><span className="mc-rec small" />Record without calendar</button>}
                <button className="btn g sm" onClick={() => { setOpen(false); if (onOpenMeetings) onOpenMeetings(); else call("app.openLegacy", { tab: "meetings" }); }}>All meetings<Icons.chev /></button>
              </div>
            </Popover.Popup>
          </Popover.Positioner>
        </Popover.Portal>
      </Popover.Root>
    </div>
  );
}
