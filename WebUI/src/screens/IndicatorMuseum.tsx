import { useCallback, useEffect, useRef, useState, type CSSProperties, type KeyboardEvent } from "react";
import { call, type DictationIndicatorStyle, type FullSettings, type MeetingIndicatorStyle } from "../bridge";
import { GLASS_CIRCLE_STATES, GlassCirclePreview } from "../components/GlassCirclePreview";
import { IndicatorClip } from "../components/IndicatorClip";
import { Icons } from "../components/Icons";
import { announceSettingsChanged } from "../hotkeys";
import { GLASS_PILL_CHIPS, clipFor, clipsAvailable, exhibitClipId, useReducedMotion } from "../indicatorClips";
import {
  WINGS,
  WING_LABEL,
  applyKeyAction,
  currentExhibit,
  exhibitAnnouncement,
  exhibitsIn,
  glassOnlyPlacard,
  goToExhibit,
  initialMuseumState,
  museumKeyAction,
  placardFor,
  stepExhibit,
  switchWing,
  wrapIndex,
  type MuseumState,
  type Wing,
} from "../indicatorMuseum";
import {
  BottomPillOptions,
  DictationWireframe,
  GLASS_CIRCLE_COPY,
  GlassOrbOptionsPanel,
  GlassShapeIcon,
  RESET_CIRCLE_POSITION,
  indicatorStylePatch,
  resolvedIndicatorStyle,
  resolvedOrbOptions,
  resolvedPillLayout,
  type OptionsPatch,
} from "./DictationIndicatorPicker";
import { MeetingWireframe, resolvedMeetingIndicatorStyle } from "./MeetingIndicatorPicker";
import { SettingsHead } from "./Settings";
import { SettingsAdvanced, SettingsRow, SettingsSection, SettingsToggleRow } from "../components/SettingsLayout";
import { LegacyOverlayControls } from "./settings/LegacyOverlayControls";
import { revealAnchor } from "../settingsNav";
import { byPlatform, isWindowsPlatform, localizeCopy } from "../platform";
import "./indicator-museum.css";

/** Placard copy on Windows: the Dock is the taskbar, the menu bar is the tray. Mac: unchanged. */
const placardText = (t: string) => !isWindowsPlatform() ? t : localizeCopy(t).replace(/\bthe Dock\b/g, "the taskbar");

// Settings › Indicators. One lit display case at a time: the real indicator,
// filmed from the shipping SwiftUI views (`indicators/*.gif`, a still poster
// under Reduce Motion), a placard, and "Use this". Step with the arrows, ← / →,
// or the thumbnail rail. Two wings, each with its own indicator in use. On
// Windows, which has no clips, the stage draws the wireframe instead.

const errorText = (e: unknown) => (e instanceof Error ? e.message : String(e)).replace(/^Error:\s*/, "");

/* ── the museum ─────────────────────────────────────────────────────────── */

export function IndicatorsScreen({
  onBack,
  initialAnchor,
  onOpenLabs,
}: {
  onBack?: () => void;
  initialAnchor?: string | null;
  onOpenLabs?: () => void;
}) {
  const [s, setS] = useState<FullSettings | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [state, setState] = useState<MuseumState>(() => initialMuseumState({}, initialAnchor));
  const [dir, setDir] = useState<1 | -1>(1);
  const [announce, setAnnounce] = useState("");
  // The Glass pill's state on the stage, and which of its clips is playing.
  const [chipId, setChipId] = useState<string>(GLASS_PILL_CHIPS[0].id);
  const [step, setStep] = useState(0);
  const moved = useRef(false);
  const updateSeq = useRef(0);
  const reduce = useReducedMotion();

  const load = useCallback(() => {
    return call("settings.full")
      .then((res) => {
        setS(res);
        setError(null);
        return res;
      })
      .catch((e) => {
        setError(errorText(e));
        return null;
      });
  }, []);

  // Open on what's in use (or the exhibit a link names) once Settings answers,
  // unless you've already started walking.
  useEffect(() => {
    void load().then((res) => {
      if (!res || moved.current) return;
      setState(initialMuseumState(
        { dictation: resolvedIndicatorStyle(res), meetings: resolvedMeetingIndicatorStyle(res) },
        // The shape choice sits with the Bottom Pill when every indicator is on offer.
        initialAnchor === "sec-glass-form" ? "bottomPill" : initialAnchor,
      ));
    });
  }, [load, initialAnchor]);

  useEffect(() => {
    if (!initialAnchor?.startsWith("sec-")) return;
    revealAnchor(initialAnchor);
  }, [initialAnchor]);

  useEffect(() => {
    const onFocus = () => { void load(); };
    window.addEventListener("focus", onFocus);
    return () => window.removeEventListener("focus", onFocus);
  }, [load]);

  const update = useCallback(async (patch: Partial<FullSettings>) => {
    const seq = ++updateSeq.current;
    setError(null);
    setS((prev) => (prev ? { ...prev, ...patch } : prev));
    try {
      const next = await call("settings.update", { patch: patch as Record<string, boolean | number | string | null> });
      if (seq === updateSeq.current) setS(next);
      announceSettingsChanged();
    } catch (e) {
      if (seq === updateSeq.current) {
        setError(errorText(e));
        void load();
      }
    }
  }, [load]);

  const hasNotch = s?.hasHardwareNotch === true;
  const inUse: Record<Wing, string> = {
    dictation: resolvedIndicatorStyle(s),
    meetings: resolvedMeetingIndicatorStyle(s),
  };
  const wing = state.wing;
  const onWindows = isWindowsPlatform();
  // This version offers one indicator per wing: the Glass pill and its meeting tab.
  // The others are parked in code, so there is nothing to step through or pick.
  const glassOnly = s?.glassOnlyIndicators === true;
  const list = glassOnly ? [wing === "dictation" ? "bottomPill" : "screenEdge"] : exhibitsIn(wing);
  const index = glassOnly ? 0 : wrapIndex(state.index[wing], list.length);
  const id = glassOnly ? list[0] : currentExhibit(state);
  const layout = resolvedPillLayout(s);
  // The Glass Circle: the same indicator as one floating circle (dictation-only on Windows,
  // and on macOS it only hosts meetings while dictation uses the Glass Bottom Pill).
  const circleOn = Boolean(s?.glassCircleEnabled);
  const sharedMeetingGlass = !onWindows && id === "screenEdge" && (glassOnly || (inUse.dictation === "bottomPill" && layout === "glass"));
  const isCircleActive = circleOn && (
    wing === "dictation"
      ? (glassOnly || (id === "bottomPill" && layout === "glass"))
      : sharedMeetingGlass
  );
  const placard = glassOnly || isCircleActive
    ? glassOnlyPlacard(wing, { glassCircle: isCircleActive })
    : placardFor(wing, id, hasNotch);
  const current = id === inUse[wing];
  const nameAt = (i: number) => placardFor(wing, list[wrapIndex(i, list.length)], hasNotch).name;

  // What the stage shows: the Glass pill with its state chips, the Glass Circle
  // with its own, one filmed exhibit, or (on Windows, or a layout with no clip) the wireframe.
  const clips = clipsAvailable();
  const glassPill = clips && !isCircleActive && (
    wing === "dictation"
      ? (glassOnly || (id === "bottomPill" && layout === "glass"))
      : sharedMeetingGlass
  );
  const circleStates = onWindows ? GLASS_CIRCLE_STATES.filter((c) => c.id !== "meeting") : GLASS_CIRCLE_STATES;
  const chip = GLASS_PILL_CHIPS.find((c) => c.id === chipId) ?? GLASS_PILL_CHIPS[0];
  const chipClips = chip.clips.map((c) => (c === "listening" && s?.glassPillClearGlass ? "clear-glass" : c));
  const circle = circleStates.find((c) => c.id === chipId) ?? circleStates[0];
  const clipId = !clips || isCircleActive ? null
    : glassPill ? chipClips[step % chipClips.length]
    : exhibitClipId(wing, id, layout);
  const clip = clipFor(clipId);

  // A wing opens on its own state: talking for dictation, the call for meetings.
  useEffect(() => {
    setChipId(wing === "meetings" ? "meeting" : GLASS_PILL_CHIPS[0].id);
  }, [wing]);
  useEffect(() => setStep(0), [chipId]);
  // A state with more than one clip plays them in turn, each for one loop. Stills stay put.
  const stepMs = glassPill && !reduce && chipClips.length > 1 ? clip?.durationMs ?? 0 : 0;
  useEffect(() => {
    if (!stepMs) return;
    const t = window.setTimeout(() => setStep((n) => n + 1), stepMs);
    return () => window.clearTimeout(t);
  }, [stepMs, step, chipId]);

  const go = (next: MuseumState, d: 1 | -1) => {
    moved.current = true;
    setDir(d);
    setState(next);
    setAnnounce(exhibitAnnouncement(next, inUse, hasNotch));
  };

  const onKeyDown = (e: KeyboardEvent<HTMLElement>) => {
    if (e.metaKey || e.ctrlKey || e.altKey) return;
    const t = e.target as HTMLElement;
    const action = museumKeyAction(e.key, {
      tagName: t.tagName,
      role: t.getAttribute("role"),
      type: t.getAttribute("type"),
      isContentEditable: t.isContentEditable,
    });
    if (!action || glassOnly) return;
    e.preventDefault();
    const next = applyKeyAction(state, action);
    go(next, action.type === "step" ? action.delta : action.index === "first" ? -1 : 1);
  };

  const use = () => {
    if (current || !s) return;
    if (wing === "dictation") {
      void update({
        ...indicatorStylePatch(id as DictationIndicatorStyle),
        ...(circleOn && id !== "bottomPill" ? { glassCircleEnabled: false } : {}),
      });
    } else {
      void update({ meetingIndicatorStyle: id as MeetingIndicatorStyle });
    }
    setAnnounce(`${placard.name} is now in use for ${WING_LABEL[wing].toLowerCase()}.`);
  };

  const setCircle = (on: boolean) => {
    if (!s || on === Boolean(s.glassCircleEnabled)) return;
    void update({ glassCircleEnabled: on });
    setAnnounce(on ? "Glass Circle is now in use." : "Glass Pill is now in use.");
  };

  const willEnableLabsTelemetry = !circleOn && !s?.extendedTelemetryEnabled && s?.analyticsEnabled !== false && !s?.hipaaMode;

  const controls = glassOnly ? null :
    wing === "dictation" && id === "bottomPill" ? (
      <BottomPillOptions
        layout={layout}
        disabled={!s}
        onChange={(p: OptionsPatch) => void update(p)}
        glassCircle={circleOn}
        hideWhenIdle={Boolean(s?.glassCircleHideWhenIdle)}
        positionPinned={Boolean(s?.glassCirclePositionPinned)}
        isAtHome={s?.isGlassCircleAtHome !== false}
        willEnableLabsTelemetry={willEnableLabsTelemetry}
        onCircleChange={(p) => void update(p)}
      />
    ) : wing === "dictation" && id === "glassOrb" ? (
      <GlassOrbOptionsPanel options={resolvedOrbOptions(s)} disabled={!s} onChange={(p: OptionsPatch) => void update(p)} />
    ) : null;

  const availableDisplays = s?.availableDisplays ?? [];
  const pinnedDisplayId = s?.pinnedDisplayId ?? null;
  const pinnedDisplay = pinnedDisplayId != null
    ? availableDisplays.find((d) => d.id === pinnedDisplayId) ?? null
    : null;
  const displayDescription = pinnedDisplayId == null
    ? "Follows your active app and cursor across displays."
    : pinnedDisplay
      ? `Pinned to ${pinnedDisplay.name}. All indicators stay on this display.`
      : "Pinned display isn’t connected right now. Indicators follow your active screen until it reconnects.";

  const notchHiddenNote = wing === "meetings" && id === "notch" && s?.notchHidden === true
    ? "The notch overlay is hidden in Advanced below, so meetings show on the screen edge until you turn it back on."
    : null;

  return (
    <section className="col set-page mu" onKeyDown={onKeyDown}>
      <SettingsHead
        title="Indicator"
        sub={glassOnly
          ? "How Resonant shows it’s listening."
          : "How Resonant shows it’s listening. Step through each one, see it live, and pick the one you want."}
        onBack={onBack}
      />
      {error && <div className="set-warn" role="alert">{error}</div>}

      <SettingsSection bare id="sec-gallery" className="mu-gallery">
      <div className="mu-wings" role="group" aria-label="Wing">
        {WINGS.map((w) => (
          <button
            key={w}
            type="button"
            className="mu-wing"
            aria-pressed={wing === w}
            onClick={() => wing !== w && go(switchWing(state, w), 1)}
          >
            {w === "dictation" ? <Icons.dictation /> : <Icons.meeting />}
            {WING_LABEL[w]}
            {!glassOnly && <span className="mu-wing-n">{exhibitsIn(w).length}</span>}
          </button>
        ))}
      </div>

      <div
        className="mu-case"
        role="group"
        aria-roledescription={glassOnly ? undefined : "exhibit"}
        aria-label={glassOnly ? placard.name : `${placard.name}, ${index + 1} of ${list.length}`}
        id={`${wing === "dictation" ? "dictation" : "meeting"}-${id}`}
      >
        <div className="mu-vitrine">
          <div
            className="mu-stage"
            data-wing={wing}
            data-dir={dir}
            data-clip={clip ? clip.id : undefined}
            style={{ "--dir": dir } as CSSProperties}
          >
            <div className="mu-desk" key={`${wing}:${id}:${isCircleActive ? "circle" : "pill"}`} data-placement={clip?.placement}>
              {isCircleActive ? (
                <>
                  <GlassCirclePreview state={circle.id} clear={Boolean(s?.glassPillClearGlass)} />
                  <span className="mu-scale">{byPlatform("Shown at 3×", "Shown at 1.7×")}</span>
                </>
              ) : clip ? (
                <IndicatorClip id={clip.id} />
              ) : (
                <span className="mu-wire">
                  {wing === "dictation" ? (
                    <DictationWireframe id={id as DictationIndicatorStyle} notch={hasNotch} />
                  ) : (
                    <MeetingWireframe id={id as MeetingIndicatorStyle} notch={hasNotch} />
                  )}
                </span>
              )}
            </div>
          </div>
          {!glassOnly && <button
            type="button"
            className="mu-arrow prev"
            aria-label={`Previous: ${nameAt(index - 1)}`}
            data-tip={`${nameAt(index - 1)} (←)`}
            onClick={() => go(stepExhibit(state, -1), -1)}
          >
            <Icons.back />
          </button>}
          {!glassOnly && <button
            type="button"
            className="mu-arrow next"
            aria-label={`Next: ${nameAt(index + 1)}`}
            data-tip={`${nameAt(index + 1)} (→)`}
            onClick={() => go(stepExhibit(state, 1), 1)}
          >
            <Icons.chev />
          </button>}
        </div>

        {isCircleActive && (
          <div className="mu-states">
            <div className="mu-chips" role="group" aria-label="Glass Circle states">
              {circleStates.map((c) => (
                <button
                  key={c.id}
                  type="button"
                  className="mu-state"
                  aria-pressed={c.id === circle.id}
                  onClick={() => setChipId(c.id)}
                >
                  {c.label}
                </button>
              ))}
            </div>
            <p className="mu-caption">{circle.caption}</p>
          </div>
        )}
        {(glassPill || clip) && (
          <div className="mu-states">
            {glassPill && (
              <div className="mu-chips" role="group" aria-label="Glass Pill states">
                {GLASS_PILL_CHIPS.map((c) => (
                  <button
                    key={c.id}
                    type="button"
                    className="mu-state"
                    aria-pressed={c.id === chip.id}
                    onClick={() => setChipId(c.id)}
                  >
                    {c.label}
                  </button>
                ))}
              </div>
            )}
            {clip && <p className="mu-caption">{clip.caption}</p>}
          </div>
        )}

        <div className="mu-placard" key={`p:${wing}:${id}:${isCircleActive ? "circle" : "pill"}`}>
          <div className="mu-placard-head">
            <div className="mu-placard-title">
              {!glassOnly && <span className="eyebrow">
                No. <span className="mu-num">{String(index + 1).padStart(2, "0")}</span> of {String(list.length).padStart(2, "0")} · {WING_LABEL[wing]} wing
              </span>}
              <h2>{placard.name}</h2>
              <p className="mu-line">{placardText(placard.line)}</p>
            </div>
            {!glassOnly && <button
              type="button"
              className={`btn sm mu-use ${current ? "s in-use" : "p"}`}
              aria-pressed={current}
              aria-disabled={current || !s || undefined}
              onClick={use}
            >
              {current ? <><Icons.check />In use</> : "Use this"}
            </button>}
          </div>

          <dl className="mu-facts">
            <div><dt>Size</dt><dd>{placardText(placard.size)}</dd></div>
            <div><dt>Appears</dt><dd>{placardText(placard.where)}</dd></div>
            <div><dt>Best for</dt><dd>{placard.bestFor}</dd></div>
            <div><dt>Microphone</dt><dd>{placard.mic}</dd></div>
          </dl>

          {controls && <div className="mu-controls" id={id === "bottomPill" ? "sec-glass-form" : undefined}>{controls}</div>}
          {(placard.note || notchHiddenNote) && (
            <p className="mu-note">{notchHiddenNote ?? placard.note}</p>
          )}
        </div>
      </div>
      </SettingsSection>

      {!glassOnly && <SettingsSection bare title="All indicators" description="Every indicator in this wing. Pick one to see it on the stage.">
      <div className="mu-rail" role="group" aria-label={`All ${WING_LABEL[wing].toLowerCase()} indicators`}>
        {list.map((x, i) => {
          const name = placardFor(wing, x, hasNotch).name;
          const used = x === inUse[wing];
          return (
            <button
              key={x}
              type="button"
              className="mu-thumb"
              aria-current={i === index ? "true" : undefined}
              aria-label={used ? `${name}, in use` : name}
              data-tip={used ? `${name} · in use` : name}
              onClick={() => i !== index && go(goToExhibit(state, i), i < index ? -1 : 1)}
            >
              {wing === "dictation" ? (
                <DictationWireframe id={x as DictationIndicatorStyle} notch={hasNotch} />
              ) : (
                <MeetingWireframe id={x as MeetingIndicatorStyle} notch={hasNotch} />
              )}
              {used && <span className="mu-thumb-used" aria-hidden="true"><Icons.check /></span>}
            </button>
          );
        })}
      </div>
      <p className="mu-hint">Use ← and → to walk the wing.</p>
      </SettingsSection>}

      {glassOnly && (!onWindows || wing === "dictation") && (
        <SettingsSection id="sec-glass-form" title="Glass shape">
          <SettingsRow title="Indicator shape" description={placardText("A bar above the Dock, or one small circle you can drag anywhere.")}>
            <div className="set-seg mu-shape" role="group" aria-label="Indicator shape">
              <button type="button" className="set-seg-btn" aria-pressed={!circleOn} onClick={() => setCircle(false)}>
                <GlassShapeIcon shape="capsule" />
                Glass Pill
              </button>
              <button type="button" className="set-seg-btn" aria-pressed={circleOn} onClick={() => setCircle(true)}>
                <GlassShapeIcon shape="circle" />
                Glass Circle
                <span className="mdl-tag beta">Beta</span>
              </button>
            </div>
          </SettingsRow>
          {circleOn && (
            <div className="mu-circle-rows set-flush">
              <div>
                <SettingsToggleRow
                  {...GLASS_CIRCLE_COPY.hide}
                  checked={Boolean(s.glassCircleHideWhenIdle)}
                  onChange={(v) => void update({ glassCircleHideWhenIdle: v })}
                />
                <SettingsToggleRow
                  {...GLASS_CIRCLE_COPY.pin}
                  checked={Boolean(s.glassCirclePositionPinned)}
                  onChange={(v) => void update({ glassCirclePositionPinned: v })}
                />
                <SettingsRow
                  title="Position"
                  description={byPlatform("Send the circle back to the bottom center of the screen.", "Send the circle back to the top center of the screen.")}
                >
                  <button
                    type="button"
                    className="btn s sm"
                    disabled={s.isGlassCircleAtHome !== false}
                    onClick={() => void update(RESET_CIRCLE_POSITION)}
                  >
                    {s.isGlassCircleAtHome === false ? "Reset position" : "At default spot"}
                  </button>
                </SettingsRow>
              </div>
            </div>
          )}
          {willEnableLabsTelemetry && (
            <p className="mu-note">Glass Circle is in Beta. Turning it on turns on Labs telemetry: anonymous flag usage, never your words or audio.</p>
          )}
        </SettingsSection>
      )}

      <SettingsSection id="sec-live-preview" title="While you speak">
        <SettingsToggleRow
          title="Show words as you speak"
          description="Your words appear on the indicator before they’re pasted."
          checked={Boolean(s?.liveTranscriptPreviewEnabled)}
          disabled={!s}
          onChange={(v) => void update({ liveTranscriptPreviewEnabled: v })}
        />
      </SettingsSection>

      <SettingsSection title="Display" description="Choose whether indicators follow your active screen or stay pinned to one display.">
        <SettingsRow title="Indicator display" description={displayDescription}>
          <div className="mu-display-ctl">
            <span className="set-select-wrap">
              <select
                className="set-select"
                aria-label="Indicator display"
                disabled={!s}
                value={pinnedDisplayId != null ? String(pinnedDisplayId) : "__follow__"}
                onChange={(e) => {
                  const v = e.target.value;
                  if (v === "__follow__") {
                    void update({ pinnedDisplayId: null });
                    setAnnounce("Indicators now follow your active screen.");
                  } else {
                    const nextId = Number(v);
                    if (!Number.isFinite(nextId)) return;
                    const label = availableDisplays.find((d) => d.id === nextId)?.name;
                    void update({ pinnedDisplayId: nextId });
                    setAnnounce(label ? `Indicators pinned to ${label}.` : "Indicators pinned to display.");
                  }
                }}
              >
                <option value="__follow__">Follow active screen</option>
                {pinnedDisplayId != null && !pinnedDisplay && (
                  <option value={String(pinnedDisplayId)}>Disconnected display</option>
                )}
                {availableDisplays.map((d) => (
                  <option key={d.id} value={String(d.id)}>
                    {d.name}{d.isPrimary && availableDisplays.length > 1 ? " (Primary)" : ""}
                  </option>
                ))}
              </select>
              <span className="set-select-chev" aria-hidden="true"><Icons.chevDown /></span>
            </span>
            <button type="button" className="btn g sm" disabled={!s} onClick={() => void load()}>
              Refresh
            </button>
          </div>
        </SettingsRow>
      </SettingsSection>

      {glassOnly && (
        <SettingsSection
          title="Other indicators"
          description="Top Notch, Glass Orb, Caret Dot, Bezel Slit, and classic pill layouts live in Labs."
        >
          <SettingsRow
            title={
              <span className="labs-title">
                <span>Additional indicators</span>
                <span className="mdl-tag beta">Beta</span>
              </span>
            }
            description="Unlock all nine dictation indicators, classic Bottom Pill layouts, and the Top Notch meeting indicator."
          >
            <button type="button" className="btn s sm" onClick={() => onOpenLabs?.()}>
              Open Labs
              <Icons.chev />
            </button>
          </SettingsRow>
        </SettingsSection>
      )}

      {s?.labsAllIndicatorsEnabled && (
        <SettingsAdvanced description="Classic notch and orb options for the indicators from Labs.">
          <LegacyOverlayControls s={s} onUpdate={(p) => void update(p)} />
        </SettingsAdvanced>
      )}

      <p className="sr-only" aria-live="polite" aria-atomic="true">{announce}</p>
    </section>
  );
}
