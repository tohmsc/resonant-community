import { useEffect, useRef, useState } from "react";
import { Tooltip } from "@base-ui/react/tooltip";
import { isNative, onPush } from "../bridge";
import { Hole } from "./Mark";

// Top-right of the window: the hole. Dark and quiet until audio input is active
// (dictation, memo, or an active meeting), when the center and dot rings light
// up crisp white proportionally to the live microphone level.

type AudioSource = "dictation" | "memo" | "meeting" | null;

function elapsed(fromIso: string, now: number): string {
  const s = Math.max(0, Math.floor((now - new Date(fromIso).getTime()) / 1000));
  return `${Math.floor(s / 60)}:${String(s % 60).padStart(2, "0")}`;
}

export function DictationStatus({
  recording,
  startedAt,
  source: initialSource = null,
  micName: initialMicName = null,
  meetingRecording = false,
}: {
  recording: boolean;
  startedAt: string | null;
  source?: AudioSource;
  micName?: string | null;
  meetingRecording?: boolean;
}) {
  const [level, setLevel] = useState(0);
  const [pushActive, setPushActive] = useState(false);
  const [source, setSource] = useState<AudioSource>(initialSource);
  const [micName, setMicName] = useState<string | null>(initialMicName);
  const [now, setNow] = useState(() => Date.now());
  const decayTimer = useRef<number | undefined>(undefined);

  useEffect(() => { setSource(initialSource); }, [initialSource]);
  useEffect(() => { setMicName(initialMicName); }, [initialMicName]);

  useEffect(() => {
    if (!recording) return;
    const tick = setInterval(() => setNow(Date.now()), 250);
    return () => clearInterval(tick);
  }, [recording]);

  useEffect(() => {
    if (isNative) {
      const off = onPush((e) => {
        if (e.name === "mic.level") {
          clearTimeout(decayTimer.current);
          setLevel(e.payload.level);
          if (e.payload.active !== undefined) setPushActive(e.payload.active);
          if (e.payload.source !== undefined) setSource(e.payload.source);
          if (e.payload.micName !== undefined) setMicName(e.payload.micName);
          decayTimer.current = window.setTimeout(() => {
            setLevel(0);
            setPushActive(false);
          }, 700);
        } else if (e.name === "recording.changed") {
          if (e.payload.source !== undefined) setSource(e.payload.source);
          if (e.payload.micName !== undefined) setMicName(e.payload.micName);
          if (!e.payload.isRecording) {
            setLevel(0);
            setPushActive(false);
          }
        }
      });
      return () => {
        clearTimeout(decayTimer.current);
        off();
      };
    }
    if (!recording && !meetingRecording) {
      setLevel(0);
      setPushActive(false);
      return;
    }
    // Dev server and canvas: simulate a voice so the state can be designed.
    let t = 0;
    const sim = setInterval(() => {
      t += 0.18;
      setLevel(Math.max(0, Math.min(1, 0.5 + Math.sin(t) * 0.3 + Math.sin(t * 3.1) * 0.18)));
    }, 70);
    return () => clearInterval(sim);
  }, [recording, meetingRecording]);

  const activeSource: AudioSource = source ?? (meetingRecording ? "meeting" : recording ? "dictation" : null);
  const active = recording || meetingRecording || pushActive;
  const hearing = active || level > 0.03;
  const showTimer = recording && Boolean(startedAt);

  const sourceLabel = activeSource === "meeting" ? "Meeting" : activeSource === "memo" ? "Memo" : activeSource === "dictation" ? "Dictation" : null;
  const tipParts: string[] = [];
  if (hearing) {
    if (activeSource === "dictation") tipParts.push("Listening (Dictation)");
    else if (activeSource === "memo") tipParts.push("Recording memo");
    else if (activeSource === "meeting") tipParts.push("Meeting mic active");
    else tipParts.push(sourceLabel ? `${sourceLabel} active` : "Microphone active");
    if (micName) tipParts.push(micName);
    if (activeSource === "dictation") tipParts.push("let go of fn to paste");
  } else {
    tipParts.push("Hold fn to dictate · double-press to keep listening");
    if (micName) tipParts.push(micName);
  }
  const ariaLabel = hearing ? `${sourceLabel ?? "Microphone"} active${micName ? ` · ${micName}` : ""}` : "Ready to dictate";

  return (
    <Tooltip.Root>
      <Tooltip.Trigger
        render={
          <div
            className={"ds" + (showTimer ? " on" : "") + (hearing ? " hearing" : "")}
            role="img"
            aria-label={ariaLabel}
            tabIndex={0}
          >
            <span className="ds-time" aria-hidden="true">{showTimer && startedAt ? elapsed(startedAt, now) : "0:00"}</span>
            <Hole level={hearing ? Math.max(level, 0.06) : 0} active={hearing} size={22} />
          </div>
        }
      />
      <Tooltip.Portal>
        <Tooltip.Positioner side="bottom" align="end" sideOffset={8}>
          <Tooltip.Popup className="tip">{tipParts.join(" · ")}</Tooltip.Popup>
        </Tooltip.Positioner>
      </Tooltip.Portal>
    </Tooltip.Root>
  );
}
