import { useEffect, useRef, useState } from "react";
import { isNative, onPush, type AudioSource } from "../bridge";
import { useHotkeyInfo, type HotkeyInfo } from "../hotkeys";
import { COMMANDS_HIDDEN } from "../screens/Settings";
import { Hole } from "./Mark";

// Top-right of the window: the hole. Dark and quiet until audio input is active
// (dictation, a voice command, a memo, or a meeting), when the centre and dot
// rings light up crisp white with the live microphone level.

function elapsed(fromIso: string, now: number): string {
  const s = Math.max(0, Math.floor((now - new Date(fromIso).getTime()) / 1000));
  return `${Math.floor(s / 60)}:${String(s % 60).padStart(2, "0")}`;
}

const SOURCE_LABEL: Record<AudioSource, string> = {
  dictation: "Dictation",
  command: "Command",
  memo: "Memo",
  meeting: "Meeting",
};

/** Raw mic RMS (≈0.02 quiet room … 0.35 loud speech) → 0…1 display level.
 *  A gentle curve so normal conversation reaches the outer rings without clipping. */
export function displayLevel(raw: number): number {
  const x = Math.max(0, Math.min(1, raw));
  if (x < 0.015) return 0;
  return Math.min(1, Math.pow((x - 0.015) / 0.3, 0.6));
}

/** Computes the headline, secondary hint, accessibility label, and tooltip copy for DictationStatus. */
export function dictationStatusCopy({
  hearing,
  activeSource,
  sourceLabel,
  micName,
  hotkey,
  commandsHidden = COMMANDS_HIDDEN,
}: {
  hearing: boolean;
  activeSource: AudioSource | null;
  sourceLabel: string | null;
  micName: string | null;
  hotkey: Pick<HotkeyInfo, "trigger" | "verb" | "commandKeys"> & { commandEnabled?: boolean };
  commandsHidden?: boolean;
}) {
  const key = hotkey.trigger;
  let headline: string;
  let detail: string | null = null;
  if (hearing) {
    headline =
      activeSource === "dictation" ? "Listening for dictation"
      : activeSource === "command" ? "Listening for a command"
      : activeSource === "memo" ? "Recording a memo"
      : activeSource === "meeting" ? "Recording a meeting"
      : "Microphone active";
    if (activeSource === "dictation") detail = `Let go of ${key} to paste`;
    else if (activeSource === "command") detail = "Let go to send it to your AI agent";
  } else {
    headline = hotkey.verb === "Tap" ? `Tap ${key} to dictate` : `Hold ${key} to dictate`;
    detail = commandsHidden || hotkey.commandEnabled === false ? null : `${hotkey.commandKeys.join(" + ")} for a voice command`;
  }
  const ariaLabel = hearing
    ? `${sourceLabel ?? "Microphone"} active${micName ? ` · ${micName}` : ""}`
    : `Ready to dictate. ${headline}`;
  const tipText = [headline, micName, detail].filter(Boolean).join(" · ");
  return { headline, detail, ariaLabel, tipText };
}

/** Swift `mic.level` payloads arrive already dB-linearized and curved via
 *  `perceptualMicLevel(pow(dB, 0.55))` where quiet room noise sits ~0.25–0.40
 *  and speech spans ~0.55–0.92. Rescale once without double-compressing. */
export function normalizeNativeLevel(perceptual: number): number {
  const x = Math.max(0, Math.min(1, perceptual));
  if (x < 0.32) return 0;
  return Math.min(1, (x - 0.32) / 0.62);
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
  source?: AudioSource | null;
  micName?: string | null;
  meetingRecording?: boolean;
}) {
  const hotkey = useHotkeyInfo();
  const [level, setLevel] = useState(0);
  const [pushActive, setPushActive] = useState(false);
  const [source, setSource] = useState<AudioSource | null>(initialSource);
  const [micName, setMicName] = useState<string | null>(initialMicName);
  const [now, setNow] = useState(() => Date.now());
  const decayTimer = useRef<number | undefined>(undefined);
  const lastNativePushAt = useRef(0);
  // Smoothed level: fast attack, slower release, so rings feel alive instead of flickering.
  const smooth = useRef(0);

  useEffect(() => { setSource(initialSource); }, [initialSource]);
  useEffect(() => { setMicName(initialMicName); }, [initialMicName]);

  useEffect(() => {
    if (!recording) return;
    const tick = setInterval(() => setNow(Date.now()), 250);
    return () => clearInterval(tick);
  }, [recording]);

  useEffect(() => {
    if (!isNative) return;
    const applyLevel = (target: number) => {
      const prev = smooth.current;
      smooth.current = target > prev ? prev + (target - prev) * 0.65 : prev + (target - prev) * 0.25;
      setLevel(smooth.current);
    };
    const reset = () => {
      clearTimeout(decayTimer.current);
      smooth.current = 0;
      setLevel(0);
      setPushActive(false);
    };
    const off = onPush((e) => {
      if (e.name === "mic.level") {
        lastNativePushAt.current = Date.now();
        clearTimeout(decayTimer.current);
        applyLevel(normalizeNativeLevel(e.payload.level));
        if (e.payload.active !== undefined) setPushActive(e.payload.active);
        if (e.payload.source !== undefined) setSource(e.payload.source);
        if (e.payload.micName !== undefined) setMicName(e.payload.micName);
        decayTimer.current = window.setTimeout(() => {
          smooth.current = 0;
          setLevel(0);
          setPushActive(false);
        }, 700);
      } else if (e.name === "recording.changed") {
        if (e.payload.source !== undefined) setSource(e.payload.source);
        if (e.payload.micName !== undefined) setMicName(e.payload.micName);
        if (!e.payload.isRecording) {
          reset();
        }
      }
    });
    return () => {
      clearTimeout(decayTimer.current);
      off();
    };
  }, []);

  useEffect(() => {
    if (isNative) {
      if (!recording && !meetingRecording) {
        const settleTimer = window.setTimeout(() => {
          if (Date.now() - lastNativePushAt.current >= 350) {
            smooth.current = 0;
            setLevel(0);
            setPushActive(false);
          }
        }, 350);
        return () => clearTimeout(settleTimer);
      }
      return;
    }
    if (!recording && !meetingRecording) {
      smooth.current = 0;
      setLevel(0);
      setPushActive(false);
      return;
    }
    // Dev server and canvas: simulate conversational speech (raw RMS ~0.04–0.3).
    let t = 0;
    const sim = setInterval(() => {
      t += 0.18;
      const target = displayLevel(Math.max(0, 0.15 + Math.sin(t) * 0.09 + Math.sin(t * 3.1) * 0.06));
      const prev = smooth.current;
      smooth.current = target > prev ? prev + (target - prev) * 0.65 : prev + (target - prev) * 0.25;
      setLevel(smooth.current);
    }, 70);
    return () => clearInterval(sim);
  }, [recording, meetingRecording]);

  const activeSource: AudioSource | null = source ?? (meetingRecording ? "meeting" : recording ? "dictation" : null);
  const active = recording || meetingRecording || pushActive;
  const hearing = active || level > 0.04;
  const showTimer = recording && Boolean(startedAt);
  const sourceLabel = activeSource ? SOURCE_LABEL[activeSource] : null;
  const { ariaLabel, tipText } = dictationStatusCopy({
    hearing,
    activeSource,
    sourceLabel,
    micName,
    hotkey,
  });

  return (
    <div
      className={"ds" + (showTimer ? " on" : "") + (hearing ? " hearing" : "") + (activeSource && hearing ? ` src-${activeSource}` : "")}
      role="img"
      aria-label={ariaLabel}
      tabIndex={0}
      data-tip={tipText}
    >
      {hearing && sourceLabel && activeSource !== "dictation" && (
        <span className="ds-src" aria-hidden="true">{sourceLabel}</span>
      )}
      <span className="ds-time" aria-hidden="true">{showTimer && startedAt ? elapsed(startedAt, now) : "0:00"}</span>
      <Hole level={hearing ? Math.max(level, 0.05) : 0} active={hearing} size={22} />
    </div>
  );
}
