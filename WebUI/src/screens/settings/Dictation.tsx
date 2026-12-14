import { useEffect, useState } from "react";
import { call, type DictationModel, type FullSettings, type ModelsSnapshot } from "../../bridge";
import { Icons } from "../../components/Icons";
import { Keys, chordName } from "../../components/Keys";
import { LanguagePrimingSection } from "../../components/LanguagePriming";
import { TriggerKeyboard, triggerChords } from "../../components/TriggerKeyboard";
import {
  SettingsAdvanced,
  SettingsHead,
  SettingsNavRow,
  SettingsRow,
  SettingsSection,
} from "../../components/SettingsLayout";
import { displayKeyLabel, hotkeyInfo } from "../../hotkeys";
import { dictationModelLanguageWarning, languageCoverage, recommendDictationModel } from "../../modelRecommend";
import { byPlatform, localizeCopy, modShortcut, thisDevice } from "../../platform";
import type { SettingsPage, SettingsView } from "../../settingsNav";
import { splitName, useModels } from "../SettingsModels";
import { WritingAdvanced, WritingStyleRow } from "../Writing";
import { MicCheck, SettingsError, SettingsSelect, ToggleRow, useMicTest } from "./shared";
import { errorText, useFullSettings, type UpdateSettings } from "./useFullSettings";

/** True when the Spacebar hands-free lock toggle applies (always in Hold mode, or in Toggle mode when Memo is available). */
export function showsSpacebarLockToggle(
  s: Pick<FullSettings, "hotkeyTrigger" | "hotkeyTriggerLabel" | "hotkeyMode" | "hotkeyShortcutsLegend" | "hotkeyAlternateTriggers"> | null,
): boolean {
  const isHoldMode = (s?.hotkeyMode ?? "hold") === "hold";
  return isHoldMode || hotkeyInfo(s).memoAvailable;
}

/** Settings › Dictation. On the page: trigger key, Hold/Toggle, microphone,
 *  languages, speech model, writing style, vocabulary, the memo shortcut and
 *  Auto-press Enter. Everything else is in Advanced. */
export function DictationSettings({
  onNavigate,
  onBack,
}: {
  onNavigate: (page: SettingsPage | SettingsView, anchor?: string | null) => void;
  onBack?: () => void;
}) {
  const { s, setS, error, setError, load, update } = useFullSettings();
  const mic = useMicTest(setError);
  const [vocabCount, setVocabCount] = useState<number | null>(null);
  const [hotWordDraft, setHotWordDraft] = useState("");

  useEffect(() => {
    call("dictionary.list").then((list) => setVocabCount(list.length)).catch(() => undefined);
  }, []);
  useEffect(() => {
    if (s?.hotWord !== undefined) setHotWordDraft(s.hotWord);
  }, [s?.hotWord]);

  const triggerLabel = s?.hotkeyTriggerLabel?.trim() || "fn";
  // Older app builds send no options: offer the current key alone so the row still reads.
  const triggerOptions = s?.hotkeyTriggerOptions?.length
    ? s.hotkeyTriggerOptions
    : s ? [{ id: s.hotkeyTrigger, label: triggerLabel }] : [];
  const triggerInOptions = Boolean(s && triggerOptions.some((o) => o.id === s.hotkeyTrigger));
  const isHoldMode = (s?.hotkeyMode ?? "hold") === "hold";
  const triggerKeyName = s?.hotkeyTrigger === "fn" ? "fn" : triggerLabel;
  // The trigger as the user's keyboard prints it, for sentences ("Right Alt" on Windows).
  const triggerKeyText = displayKeyLabel(triggerKeyName);
  const { memoKeys, memoAvailable } = hotkeyInfo(s);
  const selectedMicInList = Boolean(s?.inputDeviceUID && s.availableMics.some((m) => m.uid === s.inputDeviceUID));

  return (
    <section className="col set-page">
      <SettingsHead title="Dictation" sub="Your trigger key, microphone, languages and how words are written." onBack={onBack} />
      <SettingsError error={error} onRetry={() => void load()} />

      <div className="set-body">
        <SettingsSection title="Trigger key" description="Press it anywhere to dictate into the app you’re in.">
          <SettingsRow title="Trigger key" description="The key you press to start dictating.">
            <SettingsSelect label="Trigger key" disabled={!s || triggerOptions.length < 2} value={s?.hotkeyTrigger ?? ""} onChange={(v) => void update({ hotkeyTrigger: v })}>
              {s && !triggerInOptions && <option value={s.hotkeyTrigger}>{displayKeyLabel(triggerLabel)}</option>}
              {triggerOptions.map((o) => <option key={o.id} value={o.id}>{displayKeyLabel(o.label)}</option>)}
            </SettingsSelect>
          </SettingsRow>
          <SettingsRow title="Hold or toggle" description="Hold to talk, or tap once to start and again to finish.">
            <div className="set-seg" role="group" aria-label="Activation mode">
              <button type="button" className="set-seg-btn" aria-pressed={isHoldMode} disabled={!s} onClick={() => { if (!isHoldMode) void update({ hotkeyMode: "hold" }); }}>Hold</button>
              <button type="button" className="set-seg-btn" aria-pressed={s?.hotkeyMode === "toggle"} disabled={!s} onClick={() => { if (s?.hotkeyMode !== "toggle") void update({ hotkeyMode: "toggle" }); }}>Toggle</button>
            </div>
          </SettingsRow>
          <div className="sl-inline">
            <TriggerKeyboard chords={triggerChords(s)} />
          </div>
          {s?.fnFallbackReason && <div className="set-warn" role="status">{localizeCopy(s.fnFallbackReason)}</div>}
        </SettingsSection>

        <SettingsSection title="Microphone" description="The input used for dictation and voice memos.">
          <SettingsRow title="Microphone" description={s?.inputRoutingMessage ?? "Automatic follows your priority order in Advanced."}>
            <span className="wr-link-acts">
              <SettingsSelect
                label="Microphone"
                disabled={!s}
                value={s?.inputDeviceUID ? s.inputDeviceUID : (s?.followSystemMicrophone ? "__system__" : "__auto__")}
                onChange={(v) => {
                  if (v === "__auto__") void update({ microphoneSelection: "automatic", inputDeviceUID: null, followSystemMicrophone: false });
                  else if (v === "__system__") void update({ microphoneSelection: "systemDefault", inputDeviceUID: null, followSystemMicrophone: true });
                  else void update({ microphoneSelection: v, inputDeviceUID: v });
                }}
              >
                <option value="__auto__">Automatic</option>
                <option value="__system__">System Default</option>
                {s?.inputDeviceUID && !selectedMicInList && <option value={s.inputDeviceUID}>Unavailable microphone</option>}
                {(s?.availableMics ?? []).map((m) => <option key={m.uid} value={m.uid}>{m.name}</option>)}
              </SettingsSelect>
              <button type="button" className="btn s sm" onClick={mic.toggle}>{mic.testing ? "Stop" : "Test"}</button>
            </span>
          </SettingsRow>
          {mic.testing && <div className="sl-inline"><MicCheck level={mic.level?.level ?? 0} status={mic.level?.status} /></div>}
        </SettingsSection>

        <DictationLanguages s={s} onUpdate={update} onOpenSpeechModels={() => onNavigate("speech-models")} />

        <SettingsSection title="Words" description="The model that hears you, and how your words are written.">
          <div id="sec-speech-model">
            <SettingsNavRow
              icon={<Icons.speech />}
              title="Speech model"
              description={`Every model runs on ${thisDevice()}, offline.`}
              meta={<ActiveModelName />}
              onClick={() => onNavigate("speech-models")}
            />
          </div>
          <WritingStyleRow s={s} onUpdate={update} />
          <div id="sec-vocabulary">
            <SettingsNavRow
              icon={<Icons.words />}
              title="Vocabulary"
              description="Names, terms and spellings Resonant should get right."
              meta={vocabCount === null ? undefined : vocabCount === 1 ? "1 word" : `${vocabCount} words`}
              onClick={() => onNavigate("vocabulary")}
            />
          </div>
        </SettingsSection>

        <SettingsSection title="Memos &amp; sending" description="A second shortcut for quick notes, and what happens after a paste.">
          <SettingsRow
            id="sec-memos"
            title="Memo shortcut"
            description={memoAvailable
              ? `Hold ${chordName(memoKeys)} to record a memo instead of pasting. Memos are saved to your library.`
              : "Off while Control is one of your trigger keys. Choose another trigger key to use it."}
          >
            {memoAvailable ? <Keys keys={memoKeys} /> : <span className="set-badge">Off</span>}
          </SettingsRow>
          <ToggleRow s={s} k="autoSendEnabled" title="Auto-press Enter" description="Send messages right after the text is pasted." update={update} id="sec-auto-press-enter" />
        </SettingsSection>

        <SettingsAdvanced>
          <SettingsSection id="sec-trigger-options" title="Backup trigger keys &amp; hands-free" description="More keys, and ways to keep recording without holding.">
            <SettingsRow title="Backup trigger keys" description="Extra keys that also start dictation.">
              <div className="set-pills" role="group" aria-label="Backup trigger keys">
                {triggerOptions.filter((o) => o.id !== s?.hotkeyTrigger).map((o) => {
                  const active = Boolean(s?.hotkeyAlternateTriggers?.includes(o.id));
                  return (
                    <button
                      key={o.id}
                      type="button"
                      className={`set-pill ${active ? "on" : ""}`}
                      aria-pressed={active}
                      disabled={!s}
                      onClick={() => {
                        const cur = s?.hotkeyAlternateTriggers ?? [];
                        void update({ hotkeyAlternateTriggers: active ? cur.filter((id) => id !== o.id) : [...cur, o.id] });
                      }}
                    >
                      {displayKeyLabel(o.label)}
                    </button>
                  );
                })}
              </div>
            </SettingsRow>
            {showsSpacebarLockToggle(s) && (
              <ToggleRow
                s={s}
                k="hotkeyHoldLockEnabled"
                update={update}
                title={isHoldMode ? "Spacebar hands-free lock" : "Spacebar hands-free memo lock"}
                description={isHoldMode
                  ? `While holding to talk, tap Space to keep recording after releasing ${triggerKeyText}.`
                  : `While holding ${triggerKeyText} + ${byPlatform("Control", "Ctrl")} for a memo, tap Space to keep recording after releasing.`}
              />
            )}
            {isHoldMode && (
              <ToggleRow
                s={s}
                k="hotkeyDoubleTapLockEnabled"
                update={update}
                title={`Double-tap ${triggerKeyText} for hands-free`}
                description={`Tap ${triggerKeyText} twice to start dictating without holding. Tap ${triggerKeyText} again to stop.`}
              />
            )}
          </SettingsSection>

          <MicPriority s={s} setS={setS} onError={(e) => setError(e)} />

          <SettingsSection title="Delivery" description="How finished dictations reach the app you’re in.">
            <SettingsRow title="Paste delivery mode" description="How Resonant inserts text into the focused app.">
              <SettingsSelect label="Paste delivery mode" disabled={!s} value={s?.pasteDeliveryMode ?? "auto"} onChange={(v) => void update({ pasteDeliveryMode: v })}>
                <option value="auto">Automatic</option>
                <option value="clipboard">Clipboard Paste ({modShortcut("V")})</option>
                <option value="direct_typing">Direct Typing</option>
                <option value="accessibility">{byPlatform("Accessibility API", "UI Automation")}</option>
              </SettingsSelect>
            </SettingsRow>
            <ToggleRow s={s} k="copyToClipboardEnabled" update={update} title="Copy to clipboard" description="Keep dictated text on the clipboard after pasting." />
          </SettingsSection>

          <SettingsSection title="Audio" description="How Resonant treats other sound while you dictate.">
            <ToggleRow s={s} k="duckSystemAudioWhileRecording" update={update} title="Duck system audio" description="Lower other system audio while your microphone is active." />
            <ToggleRow s={s} k="lowLatencyMode" update={update} title="Low-latency capture" description="Keep the audio engine warm for instant trigger response." />
            <ToggleRow s={s} k="hotMicEnabled" update={update} title="Hot-word activation" description="Listen for a wake phrase hands-free." />
            {s?.hotMicEnabled && (
              <SettingsRow title="Wake phrase" description="Spoken phrase that starts dictation.">
                <span className="wr-link-acts">
                  <input className="ai-input narrow" value={hotWordDraft} onChange={(e) => setHotWordDraft(e.target.value)} placeholder="Hey Resonant" aria-label="Wake phrase" />
                  <button type="button" className="btn s sm" onClick={() => void update({ hotWord: hotWordDraft.trim() })}>Save</button>
                </span>
              </SettingsRow>
            )}
          </SettingsSection>

          <SettingsSection id="sec-memo-preview" title="Memo live preview">
            <ToggleRow s={s} k="memoLiveTranscriptPreviewEnabled" update={update} title="Live text while recording memos" description="Turn off to keep the preview quiet until you finish." />
          </SettingsSection>

          <WritingAdvanced s={s} onUpdate={update} />
        </SettingsAdvanced>
      </div>
    </section>
  );
}

/** The dictation model in use (its active flag, else the snapshot's active id). */
function activeDictationModel(models: ModelsSnapshot | null): DictationModel | undefined {
  if (!models) return undefined;
  const byFlag = models.dictation.find((m) => m.isActive);
  return byFlag ?? models.dictation.find((m) => m.id === models.activeDictationModelId);
}

/** The dictation model in use and what it covers, for the Speech model row: "Parakeet v3 · 25 languages". */
function ActiveModelName() {
  const { models } = useModels();
  const active = activeDictationModel(models);
  if (!active) return null;
  return <>{[splitName(active.displayName).name, languageCoverage(active)].filter(Boolean).join(" · ")}</>;
}

/** Settings › Dictation › Languages: the model in use and its languages, with a
 *  warning when it can't cover the ones you dictate in. */
function DictationLanguages({
  s,
  onUpdate,
  onOpenSpeechModels,
}: {
  s: FullSettings | null;
  onUpdate: UpdateSettings;
  onOpenSpeechModels?: () => void;
}) {
  const { models } = useModels();
  const primed = s?.primedLanguages;
  const active = activeDictationModel(models);
  const best = models ? recommendDictationModel(models.dictation, s?.transcriptionLanguage, primed) : null;
  const warning = dictationModelLanguageWarning(active, s?.transcriptionLanguage, best, primed);
  return (
    <LanguagePrimingSection
      s={s}
      onUpdate={onUpdate}
      models={models?.dictation}
      activeModel={active}
      onOpenSpeechModels={onOpenSpeechModels}
      warning={warning}
    />
  );
}

/** Automatic microphone priority: reorder, refresh, forget disconnected ones. */
function MicPriority({ s, setS, onError }: { s: FullSettings | null; setS: (next: FullSettings) => void; onError: (message: string) => void }) {
  const uids = s?.microphonePriorityUIDs ?? [];
  return (
    <SettingsSection
      title="Microphone priority"
      description="The order Automatic tries microphones in."
      action={<button type="button" className="btn g sm" onClick={() => void call("mic.refresh").then(setS).catch((e) => onError(errorText(e)))}>Refresh</button>}
    >
      {uids.length === 0 ? (
        <SettingsRow title="No microphones remembered yet" description="Connect one and it appears here." />
      ) : (
        <div className="mic-list set-flush">
          {uids.map((uid, idx, arr) => {
            const liveMic = s?.availableMics.find((m) => m.uid === uid);
            const name = liveMic?.name ?? s?.microphoneDeviceNames?.[uid] ?? uid;
            const connected = Boolean(liveMic);
            const move = (dir: -1 | 1) => {
              const target = idx + dir;
              if (target < 0 || target >= arr.length) return;
              const next = [...arr];
              const [item] = next.splice(idx, 1);
              next.splice(target, 0, item!);
              void call("mic.reorder", { uids: next }).then(setS).catch((e) => onError(errorText(e)));
            };
            return (
              <div className="mic-row" key={uid}>
                <div className="mic-row-info">
                  <b>
                    {name}
                    {!connected && <span className="set-badge warn">Disconnected</span>}
                  </b>
                  <small>{uid === s?.resolvedInputDeviceName || liveMic?.name === s?.resolvedInputDeviceName ? "Currently active" : connected ? "Available" : "Remembered"}</small>
                </div>
                <div className="mic-row-acts">
                  <button type="button" className="btn g sm" disabled={idx === 0} onClick={() => move(-1)} aria-label={`Move ${name} up`}>↑</button>
                  <button type="button" className="btn g sm" disabled={idx === arr.length - 1} onClick={() => move(1)} aria-label={`Move ${name} down`}>↓</button>
                  {!connected && (
                    <button type="button" className="btn g sm" onClick={() => void call("mic.forget", { uid }).then(setS).catch((e) => onError(errorText(e)))}>
                      Forget
                    </button>
                  )}
                </div>
              </div>
            );
          })}
        </div>
      )}
    </SettingsSection>
  );
}
