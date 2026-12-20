import { useCallback, useEffect, useRef, useState } from "react";
import { Switch } from "@base-ui/react/switch";
import { siGooglecalendar, siIcloud } from "simple-icons";
import {
  call,
  onPush,
  type AppleNotesStatus,
  type AskRecipe,
  type CalendarState,
  type LocalSyncStatus,
  type MeetingTemplateDTO,
  type MeetingTemplateSectionDTO,
  type VoiceProfileStatus,
  type WebhookDeliveryDTO,
} from "../../bridge";
import { AskTemplatesManager } from "../../components/AskTemplatesManager";
import { Icons } from "../../components/Icons";
import { PresetSegmented, SettingsAdvanced, SettingsHead, SettingsRow, SettingsSection } from "../../components/SettingsLayout";
import {
  AFTER_MEETING_OPTIONS,
  afterMeetingPatch,
  afterMeetingPreset,
  MEETING_START_OPTIONS,
  meetingStartPatch,
  meetingStartPreset,
} from "../../mergedControls";
import { byPlatform, isWindowsPlatform, localizeCopy, thisDevice } from "../../platform";
import { ensureSpeakerModels } from "../SettingsModels";
import { SettingsError, SettingsSelect, ToggleRow } from "./shared";
import { errorText, useFullSettings } from "./useFullSettings";
import { useOptionalMeetings } from "../../meetings";
import { VoiceMergeSettings } from "./VoiceMergeSettings";

/** Settings › Meetings. On the page: Record meetings, Start (Ask, Automatically,
 *  Off), the calendar, the default note template and After a meeting. The rest
 *  is in Advanced. */
export function MeetingsSettings({ onBack }: { onBack?: () => void }) {
  const { s, error, setError, load, update } = useFullSettings();
  const [voice, setVoice] = useState<VoiceProfileStatus | null>(null);
  const [templates, setTemplates] = useState<MeetingTemplateDTO[]>([]);
  const [askRecipes, setAskRecipes] = useState<AskRecipe[]>([]);
  const [templateMgrOpen, setTemplateMgrOpen] = useState(false);
  const [editingTplId, setEditingTplId] = useState<string | null>(null);
  const [tplName, setTplName] = useState("");
  const [tplSummary, setTplSummary] = useState("");
  const [tplPrompt, setTplPrompt] = useState("");
  const [webhooks, setWebhooks] = useState<WebhookDeliveryDTO[]>([]);
  const [webhookUrlDraft, setWebhookUrlDraft] = useState("");
  const [webhookSecretDraft, setWebhookSecretDraft] = useState("");
  const [showWebhookSecret, setShowWebhookSecret] = useState(false);

  useEffect(() => {
    if (s?.meetingWebhookURL !== undefined) setWebhookUrlDraft(s.meetingWebhookURL);
  }, [s?.meetingWebhookURL]);
  useEffect(() => {
    // The secret only ever lives in this field's state; it is never logged.
    if (s?.meetingWebhookSecret !== undefined) setWebhookSecretDraft(s.meetingWebhookSecret);
  }, [s?.meetingWebhookSecret]);

  useEffect(() => {
    call("voice.status").then(setVoice).catch(() => undefined);
    call("templates.list").then(setTemplates).catch(() => undefined);
    call("meetings.recipes").then(setAskRecipes).catch(() => undefined);
    call("webhooks.deliveries").then(setWebhooks).catch(() => undefined);
    return onPush((e) => {
      if (e.name === "voice.enrollState") setVoice(e.payload);
      if (e.name === "meeting.changed") call("meetings.recipes").then(setAskRecipes).catch(() => undefined);
    });
  }, []);

  const selectedMicName = s?.availableMics.find((m) => m.uid === s.inputDeviceUID)?.name ?? "Selected microphone";
  const selectedTemplateInList = Boolean(s?.meetingDefaultTemplateID && s.templates.some((t) => t.id === s.meetingDefaultTemplateID));
  const start = meetingStartPreset(s);
  const after = afterMeetingPreset(s);
  const recordingOff = Boolean(s && !s.meetingRecordingEnabled);

  return (
    <section className="col set-page">
      <SettingsHead title="Meetings" sub="When meetings record, the notes they get, and what happens after." onBack={onBack} />
      <SettingsError error={error} onRetry={() => void load()} />

      <div className="set-body">
        <SettingsSection title="Recording" description="How Resonant finds your calls and when it records them.">
          <ToggleRow
            s={s}
            k="meetingRecordingEnabled"
            update={update}
            id="sec-record-meetings"
            title="Record meetings"
            description="Detect calls and capture both sides of the conversation, with notes."
          />
          <SettingsRow
            id="sec-meeting-start"
            title="Start"
            description={
              start === "custom" ? "Custom: your prompt, auto-start and auto-stop settings differ from every option."
                : start === "auto" ? "Start recording as soon as a detected call begins, and stop when it ends."
                : start === "off" ? "Only when you start a recording yourself."
                : "Offer to record when a call or meeting app opens."
            }
          >
            <PresetSegmented label="Start" value={start} options={MEETING_START_OPTIONS} disabled={!s || recordingOff} onChange={(v) => void update(meetingStartPatch(v))} />
          </SettingsRow>
          <CalendarRow onChanged={() => void load()} />
        </SettingsSection>

        <SettingsSection title="Notes" description="How finished meetings are written up.">
          <SettingsRow id="sec-note-template" title="Default note template" description="The structure used for meeting notes.">
            <span className="wr-link-acts">
              <SettingsSelect label="Default note template" disabled={!s} value={s?.meetingDefaultTemplateID ?? ""} onChange={(v) => void update({ meetingDefaultTemplateID: v })}>
                {s?.meetingDefaultTemplateID && !selectedTemplateInList && <option value={s.meetingDefaultTemplateID}>{s.meetingDefaultTemplateID}</option>}
                {(s?.templates ?? []).map((tpl) => <option key={tpl.id} value={tpl.id}>{tpl.name}</option>)}
              </SettingsSelect>
              <button type="button" className="btn s sm" onClick={() => setTemplateMgrOpen((o) => !o)}>{templateMgrOpen ? "Done" : "Manage…"}</button>
            </span>
          </SettingsRow>
          {templateMgrOpen && (
            <div className="wr-subblock">
              <div className="ins-card-head">
                <span className="eyebrow">Templates</span>
                <button
                  type="button"
                  className="btn g sm"
                  onClick={() => {
                    setEditingTplId(null);
                    setTplName("");
                    setTplSummary("");
                    setTplPrompt("");
                  }}
                >
                  New template
                </button>
              </div>
              <div className="tpl-list">
                {templates.map((tpl) => (
                  <div className={`tpl-row ${editingTplId === tpl.id ? "on" : ""}`} key={tpl.id}>
                    <div>
                      <b>{tpl.name}</b>
                      <small style={{ display: "block", color: "var(--ink-3)", fontSize: 11.5 }}>{tpl.summary || (tpl.isBuiltIn ? "Built-in" : "Custom")}</small>
                    </div>
                    <div className="wr-link-acts">
                      {!tpl.isBuiltIn && (
                        <>
                          <button
                            type="button"
                            className="btn g sm"
                            onClick={() => {
                              setEditingTplId(tpl.id);
                              setTplName(tpl.name);
                              setTplSummary(tpl.summary);
                              setTplPrompt(tpl.sections.map((sec) => `${sec.title}: ${sec.guidance}`).join("\n"));
                            }}
                          >
                            Edit
                          </button>
                          <button
                            type="button"
                            className="btn g sm"
                            onClick={() => void call("templates.delete", { id: tpl.id }).then((next) => { setTemplates(next); load(); })}
                          >
                            Delete
                          </button>
                        </>
                      )}
                    </div>
                  </div>
                ))}
              </div>
              <form
                className="tpl-editor"
                onSubmit={(e) => {
                  e.preventDefault();
                  if (!tplName.trim()) return;
                  const parsedSections = parseCustomTemplateSections(tplPrompt, tplName.trim());
                  void call("templates.save", {
                    id: editingTplId ?? undefined,
                    name: tplName.trim(),
                    summary: tplSummary.trim(),
                    sections: parsedSections,
                  })
                    .then((next) => {
                      setTemplates(next);
                      setEditingTplId(null);
                      setTplName("");
                      setTplSummary("");
                      setTplPrompt("");
                      load();
                    })
                    .catch((err) => setError(errorText(err)));
                }}
              >
                <input
                  className="ai-input"
                  placeholder="Template name"
                  value={tplName}
                  onChange={(e) => setTplName(e.target.value)}
                />
                <input
                  className="ai-input"
                  placeholder="Short description"
                  value={tplSummary}
                  onChange={(e) => setTplSummary(e.target.value)}
                />
                <textarea
                  className="tpl-textarea"
                  placeholder="Section guidance (what should be extracted?)"
                  value={tplPrompt}
                  onChange={(e) => setTplPrompt(e.target.value)}
                />
                <div className="wr-link-acts">
                  <button type="submit" className="btn p sm">{editingTplId ? "Update template" : "Create template"}</button>
                  {editingTplId && (
                    <button type="button" className="btn g sm" onClick={() => { setEditingTplId(null); setTplName(""); setTplSummary(""); setTplPrompt(""); }}>Cancel</button>
                  )}
                </div>
              </form>
            </div>
          )}
          <SettingsRow
            id="sec-after-a-meeting"
            title="After a meeting"
            description={after === "custom" ? "Custom: floating notes open while you record. Pick an option to change that." : "Open the finished notes when they’re ready."}
          >
            <PresetSegmented label="After a meeting" value={after} options={AFTER_MEETING_OPTIONS} disabled={!s} onChange={(v) => void update(afterMeetingPatch(v))} />
          </SettingsRow>
        </SettingsSection>

        <SettingsAdvanced>
          <SettingsSection title="While recording" description="What happens while a meeting is being recorded.">
            <SettingsRow
              id="sec-smart-auto-stop"
              title={
                <span className="labs-title">
                  <span>Smart meeting auto-stop</span>
                  <span className="mdl-tag beta">Beta</span>
                </span>
              }
              description="Uses per-app microphone and audio-output detection so other computer audio doesn’t keep recordings running."
            >
              <Switch.Root
                className="sw"
                checked={Boolean(s?.labsSmartAutoStopEnabled)}
                disabled={!s}
                onCheckedChange={(v) => void update({ labsSmartAutoStopEnabled: v })}
                aria-label="Smart meeting auto-stop"
              >
                <Switch.Thumb className="sw-th" />
              </Switch.Root>
            </SettingsRow>
            <ToggleRow s={s} k="pauseMediaWhileRecording" update={update} title="Pause media while recording" description="Pause Music or video playback when a meeting starts." />
            <SettingsRow
              title="Use fixed meeting microphone"
              description={s?.meetingUseSelectedMicrophone ? `Fixed mic (${selectedMicName}) instead of following the active call.` : "Off: follows the mic your call is using."}
            >
              <Switch.Root className="sw" checked={Boolean(s?.meetingUseSelectedMicrophone)} disabled={!s} onCheckedChange={(v) => void update({ meetingUseSelectedMicrophone: v })} aria-label="Use fixed meeting microphone">
                <Switch.Thumb className="sw-th" />
              </Switch.Root>
            </SettingsRow>
            <SettingsRow title="Open recording notes when a call starts" description="Resonant shows the call’s notes page as soon as recording begins.">
              <Switch.Root className="sw" checked={s?.meetingAutoOpenLiveNotes !== false} disabled={!s} onCheckedChange={(next) => void update({ meetingAutoOpenLiveNotes: next })} aria-label="Open recording notes when a call starts">
                <Switch.Thumb className="sw-th" />
              </Switch.Root>
            </SettingsRow>
            <ToggleRow s={s} k="meetingAutoOpenFloatingNotes" update={update} title="Floating notes while recording" description="A small notes window opens beside your call. Only you can see it." />
          </SettingsSection>

          <SettingsSection title="Screen context" description="Capture shared slides, code, diagrams, and documents from calls into meeting notes and Q&A.">
            <ToggleRow s={s} k="meetingScreenContextEnabled" update={update} title="Capture shared screen context" description="Detect active screen shares and index scene transitions on-device." />
            <SettingsRow title="Capture mode" description="When visual scene transitions are sampled during a meeting.">
              <SettingsSelect
                label="Capture mode"
                disabled={!s || !s.meetingScreenContextEnabled}
                value={s?.meetingScreenContextMode ?? "auto_share"}
                onChange={(v) => {
                  if (v === "remote_only" || v === "auto_share" || v === "call_window" || v === "manual") {
                    void update({ meetingScreenContextMode: v });
                  }
                }}
              >
                <option value="auto_share">Auto on screen share</option>
                <option value="remote_only">Others’ screen shares only</option>
                <option value="call_window">Call window &amp; shares</option>
                <option value="manual">Manual capture only</option>
              </SettingsSelect>
            </SettingsRow>
            <SettingsRow title="Visual AI analysis" description="Use your configured vision model to interpret diagrams, charts, and UI states (off in HIPAA mode).">
              <SettingsSelect
                label="Visual AI analysis"
                disabled={!s || !s.meetingScreenContextEnabled || Boolean(s.hipaaMode)}
                value={s?.meetingScreenContextVisualAI ?? "diagrams"}
                onChange={(v) => {
                  if (v === "off" || v === "diagrams" || v === "all") {
                    void update({ meetingScreenContextVisualAI: v });
                  }
                }}
              >
                <option value="diagrams">Diagrams &amp; dense visuals</option>
                <option value="all">All scene changes</option>
                <option value="off">On-device OCR only</option>
              </SettingsSelect>
            </SettingsRow>
            <ToggleRow
              s={s}
              k="meetingScreenContextSaveThumbnails"
              update={update}
              disabled={!s || !s.meetingScreenContextEnabled || Boolean(s.hipaaMode)}
              title="Save scene thumbnails"
              description="Keep local PNG thumbnails beside each captured scene (off in HIPAA mode)."
            />
            {byPlatform(
              !s?.screenRecordingAuthorized ? (
                <SettingsRow
                  title="Screen Recording permission"
                  description="macOS Screen Recording access lets Resonant capture shared call pixels locally."
                >
                  <button
                    type="button"
                    className="btn s sm"
                    onClick={() => {
                      void call("meetings.requestScreenPermission").then((res) => {
                        if (res.authorized) {
                          void update({ meetingScreenContextEnabled: true });
                        }
                      });
                    }}
                  >
                    Grant access
                  </button>
                </SettingsRow>
              ) : null,
              null,
            )}
          </SettingsSection>

          <SettingsSection title="Summaries" description="What the AI writes once a meeting finishes.">
            <ToggleRow s={s} k="meetingSummarizationEnabled" update={update} title="Generate AI meeting summaries" description="Structured summaries and action items once a meeting finishes." />
            <SettingsRow title="Summary detail" description="How detailed generated summaries are.">
              <SettingsSelect label="Summary detail style" disabled={!s} value={s?.meetingSummaryStyle ?? "standard"} onChange={(v) => void update({ meetingSummaryStyle: v })}>
                <option value="standard">Standard</option>
                <option value="decisionsActions">Decisions &amp; actions</option>
                <option value="detailedNotes">Detailed notes</option>
              </SettingsSelect>
            </SettingsRow>
          </SettingsSection>

          <SettingsSection title="People" description="Who’s in your meetings.">
            <div className="set" style={{ alignItems: "flex-start" }}>
              <div>
                <b>Your emails</b>
                <small>Excluded from People, Companies, and attendee counts across meetings.</small>
              </div>
              <SelfEmailsEditor
                emails={s?.selfEmails ?? []}
                detected={s?.detectedSelfEmails ?? []}
                disabled={!s}
                onChange={(next) => void update({ selfEmails: next })}
              />
            </div>
            <ToggleRow s={s} k="peopleGravatarLookupEnabled" update={update} title="Attendee profile photos" description="Look up public avatars and company marks for meeting participants." />
          </SettingsSection>

          <SettingsSection id="sec-ask-templates">
            <AskTemplatesManager recipes={askRecipes} onRecipesChange={setAskRecipes} />
          </SettingsSection>

          <SettingsSection title="Voice ID &amp; speaker learning" description="Tell your voice apart from the people you meet.">
          {voice && (
            <div className="voice-ring-card">
              <div
                className="voice-progress"
                style={{ "--pct": Math.round((voice.isRecording ? voice.progress : voice.hasVoiceProfile ? 1 : 0) * 100) } as React.CSSProperties}
              >
                <div className="voice-progress-inner">
                  {voice.isRecording ? `${Math.round(voice.elapsed)}s` : voice.hasVoiceProfile ? <Icons.check /> : `${voice.voiceprintCount}`}
                </div>
              </div>
              <div style={{ flex: 1 }}>
                <b style={{ display: "block", fontSize: 13 }}>
                  {voice.isRecording
                    ? "Speak naturally into your mic…"
                    : voice.hasVoiceProfile
                      ? "Your voice profile is enrolled"
                      : "No personal voice profile yet"}
                </b>
                <small style={{ color: "var(--ink-3)", fontSize: 12 }}>
                  {voice.errorMessage
                    ? voice.errorMessage
                    : voice.isRecording
                      ? `Record at least ${Math.round(voice.minimumDuration)}s of clear speech`
                      : `${voice.voiceprintCount} learned participant ${voice.voiceprintCount === 1 ? "voiceprint" : "voiceprints"}`}
                </small>
              </div>
              <div className="wr-link-acts">
                {voice.isRecording ? (
                  <>
                    <button
                      type="button"
                      className="btn p sm"
                      disabled={!voice.canStopAndSave || voice.isSaving}
                      onClick={() => void call("voice.enrollSave").then(setVoice).catch((e) => setError(errorText(e)))}
                    >
                      {voice.isSaving ? "Saving…" : "Save sample"}
                    </button>
                    <button
                      type="button"
                      className="btn g sm"
                      onClick={() => void call("voice.enrollCancel").then(setVoice)}
                    >
                      Cancel
                    </button>
                  </>
                ) : (
                  <>
                    <button
                      type="button"
                      className="btn s sm"
                      disabled={!voice.selectedInputDeviceAvailable}
                      onClick={async () => {
                        // Voice ID needs the local speaker model; get it first, without asking.
                        if (!voice.speakerModelReady) await ensureSpeakerModels();
                        void call("voice.enrollStart").then(setVoice).catch((e) => setError(errorText(e)));
                      }}
                    >
                      {voice.hasVoiceProfile ? "Re-enroll voice" : "Enroll voice…"}
                    </button>
                    {voice.hasVoiceProfile && (
                      <button
                        type="button"
                        className="btn g sm"
                        onClick={() => void call("voice.deleteProfile").then(setVoice)}
                      >
                        Delete
                      </button>
                    )}
                  </>
                )}
              </div>
            </div>
          )}
            <ToggleRow s={s} k="meetingVoiceprintLearningEnabled" update={update} title="Remember participant voices" description="Recognize recurring speakers across meetings automatically. Turn off for privacy." />
            <SettingsRow title="Learned speaker voiceprints" description={`Clear all saved speaker embeddings from ${thisDevice()}.`}>
              <button type="button" className="btn s sm" onClick={() => void call("voice.resetVoiceprints").then(setVoice)}>Reset voiceprints</button>
            </SettingsRow>
            {!isWindowsPlatform() && <VoiceMergeSettings voice={voice} />}
          </SettingsSection>

          <SettingsSection title="Post-meeting webhooks" description="Send finished meetings to a URL you choose.">
            <ToggleRow s={s} k="meetingWebhookEnabled" update={update} title="Send webhook after meetings" description="POST finished meeting metadata, notes, and transcript to your endpoint." />
          {s?.meetingWebhookEnabled && (<>
          <div className="set">
            <div>
              <b>Webhook URL</b>
              <small>HTTPS endpoint receiving meeting JSON payloads.</small>
            </div>
            <div className="wr-link-acts">
              <input
                className="ai-input"
                value={webhookUrlDraft}
                onChange={(e) => setWebhookUrlDraft(e.target.value)}
                placeholder="https://example.com/hooks/resonant"
                aria-label="Webhook URL"
              />
              <button
                type="button"
                className="btn s sm"
                disabled={!s}
                onClick={() => update({ meetingWebhookURL: webhookUrlDraft.trim() })}
              >
                Save
              </button>
            </div>
          </div>
          <div className="set">
            <div>
              <b>Signing secret</b>
              <small>Optional HMAC-SHA256 secret attached in the signature header.</small>
            </div>
            <div className="wr-link-acts">
              <input
                className="ai-input narrow mono"
                type={showWebhookSecret ? "text" : "password"}
                value={webhookSecretDraft}
                onChange={(e) => setWebhookSecretDraft(e.target.value)}
                placeholder="Optional secret"
                aria-label="Webhook signing secret"
              />
              <button type="button" className="btn g sm" onClick={() => setShowWebhookSecret((v) => !v)}>
                {showWebhookSecret ? "Hide" : "Show"}
              </button>
              <button
                type="button"
                className="btn s sm"
                disabled={!s}
                onClick={() => update({ meetingWebhookSecret: webhookSecretDraft })}
              >
                Save
              </button>
            </div>
          </div>
          </>)}
          {webhooks.length > 0 && (
            <div className="wr-subblock">
              <span className="eyebrow">Recent Deliveries</span>
              <div className="wh-list">
                {webhooks.slice(0, 8).map((d) => (
                  <div className="wh-row" key={d.id}>
                    <div>
                      <b>{d.state}</b>{d.lastStatusCode ? ` · HTTP ${d.lastStatusCode}` : ""}
                      <div style={{ color: "var(--ink-3)" }}>{d.webhookURL}{d.lastError ? ` — ${d.lastError}` : ""}</div>
                    </div>
                    <button
                      type="button"
                      className="btn g sm"
                      onClick={() => void call("webhooks.retry", { id: d.id }).then(setWebhooks)}
                    >
                      Retry
                    </button>
                  </div>
                ))}
              </div>
            </div>
          )}
          </SettingsSection>

          {!isWindowsPlatform() && <LocalSyncCard />}
          {!isWindowsPlatform() && <AppleNotesCard />}
        </SettingsAdvanced>
      </div>
    </section>
  );
}

const ACCOUNT_KIND: Record<CalendarState["accounts"][number]["kind"], string> = {
  google: "Google", icloud: "iCloud", exchange: "Exchange", local: localizeCopy("On this Mac"), other: "Calendar",
};

function formatCalendarTodayCount(
  cal: CalendarState | null,
  meetings: { data: { calendarAccess: boolean; events: readonly unknown[] } | null } | null,
): string {
  if (!cal) return "";
  const count = meetings?.data?.calendarAccess ? meetings.data.events.length : cal.eventsToday;
  if (count === 0) return "No meetings today";
  return count === 1 ? "1 meeting today" : `${count} meetings today`;
}

/** Calendar: connect it, and see which accounts (Google, iCloud, Exchange)
 *  Resonant reads. Accounts come from macOS Calendar's Internet Accounts. */
function CalendarRow({ onChanged }: { onChanged: () => void }) {
  const meetings = useOptionalMeetings();
  const [cal, setCal] = useState<CalendarState | null>(null);
  const [busy, setBusy] = useState(false);
  const refresh = useCallback(() => call("calendar.state").then(setCal).catch(() => undefined), []);
  useEffect(() => {
    refresh();
    // Coming back from System Settings after allowing access.
    const onFocus = () => { refresh(); };
    addEventListener("focus", onFocus);
    const offMeeting = onPush((e) => { if (e.name === "meeting.changed") void refresh(); });
    return () => {
      removeEventListener("focus", onFocus);
      offMeeting();
    };
  }, [refresh]);

  const connect = async () => {
    setBusy(true);
    try { setCal(await call("calendar.connect")); onChanged(); } finally { setBusy(false); }
  };

  const on = cal?.status === "authorized";
  const hasGoogle = cal?.accounts.some((a) => a.kind === "google");
  const today = formatCalendarTodayCount(cal, meetings);
  return (
    <div className="set set-cal" id="sec-calendar">
      <div className="set-cal-main">
        <div>
          <b>Calendar</b>
          <small>
            {!cal ? "Checking…"
              : on ? `${today}. Titles, people and join links come from here.`
              : cal.status === "denied" ? "Access is off. Turn it on in Privacy & Security › Calendars."
              : "See today’s meetings, who’s in them, and their join links."}
          </small>
        </div>
        {on ? (
          <span className="set-badge on"><span className="set-dot" aria-hidden="true" />Connected</span>
        ) : (
          <button className="btn s sm" type="button" onClick={connect} disabled={!cal || busy}>
            {cal?.status === "denied" ? "Open Privacy Settings" : "Connect calendar"}
          </button>
        )}
      </div>
      {on && (
        <div className="cal-accts">
          {cal.accounts.length > 0 && (
            <ul>
              {cal.accounts.map((a, i) => {
                const glyph = a.kind === "google" ? siGooglecalendar : a.kind === "icloud" ? siIcloud : null;
                const kind = a.kind !== "other" && a.kind !== "local" && !a.title.toLowerCase().includes(ACCOUNT_KIND[a.kind].toLowerCase()) ? ACCOUNT_KIND[a.kind] : null;
                return (
                  <li key={i}>
                    <span className="cal-ic" aria-hidden="true">
                      {glyph
                        ? <svg viewBox="0 0 24 24" width={14} height={14} fill={a.kind === "google" ? `#${glyph.hex}` : "currentColor"}><path d={glyph.path} /></svg>
                        : <Icons.calendar />}
                    </span>
                    <span className="cal-name">{a.title}{kind && <span className="cal-kind"> · {kind}</span>}</span>
                    <span className="cal-n">{a.calendars === 1 ? "1 calendar" : `${a.calendars} calendars`}</span>
                  </li>
                );
              })}
            </ul>
          )}
          <div className="cal-foot">
            <small>{cal.accounts.length === 0 ? `No calendar accounts on ${thisDevice()} yet.` : hasGoogle ? byPlatform("Accounts come from macOS Internet Accounts.", "Accounts come from Windows email & accounts.") : byPlatform("Google Calendar comes in through macOS Internet Accounts.", "Google Calendar comes in through Windows email & accounts.")}</small>
            <button className="btn g sm" type="button" onClick={() => call("calendar.openAccounts")}>
              {hasGoogle ? "Manage accounts…" : "Add Google account…"}
            </button>
          </div>
        </div>
      )}
    </div>
  );
}

/** Apple Notes backup: incremental, duplicate-free backup of every completed meeting. */
function AppleNotesCard() {
  const [st, setSt] = useState<AppleNotesStatus | null>(null);
  const [folderDraft, setFolderDraft] = useState("Resonant Meetings");
  const [actionErr, setActionErr] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);

  const refresh = useCallback(() => {
    return call("appleNotes.status")
      .then((res) => {
        setSt(res);
        setFolderDraft(res.folderName);
        setActionErr(null);
      })
      .catch((e) => setActionErr(errorText(e)));
  }, []);

  useEffect(() => {
    refresh();
    const unsub = onPush((e) => {
      if (e.name === "appleNotes.changed") {
        setSt(e.payload);
      }
    });
    const onFocus = () => { refresh(); };
    addEventListener("focus", onFocus);
    return () => {
      unsub();
      removeEventListener("focus", onFocus);
    };
  }, [refresh]);

  const configure = async (patch: {
    enabled?: boolean;
    folderName?: string;
    accountName?: string;
    includeTranscript?: boolean;
  }) => {
    setActionErr(null);
    setSt((prev) => (prev ? { ...prev, ...patch } : prev));
    try {
      const next = await call("appleNotes.configure", patch);
      setSt(next);
      setFolderDraft(next.folderName);
    } catch (e) {
      setActionErr(errorText(e));
      refresh();
    }
  };

  const commitFolder = () => {
    const trimmed = folderDraft.trim() || "Resonant Meetings";
    setFolderDraft(trimmed);
    if (st && trimmed !== st.folderName) {
      configure({ folderName: trimmed });
    }
  };

  const syncAll = async () => {
    commitFolder();
    setBusy(true);
    setActionErr(null);
    try {
      const next = await call("appleNotes.syncAll", { force: false });
      setSt(next);
    } catch (e) {
      setActionErr(errorText(e));
    } finally {
      setBusy(false);
    }
  };

  const openFolder = async () => {
    commitFolder();
    setActionErr(null);
    try {
      await call("appleNotes.openFolder");
    } catch (e) {
      setActionErr(errorText(e));
    }
  };

  const pct = st && st.progressTotal > 0 ? Math.min(100, Math.round((st.progressCompleted / st.progressTotal) * 100)) : 0;
  const badgeLabel = !st
    ? "Checking…"
    : st.isSyncing
      ? (st.progressTotal > 0 ? `Syncing ${st.progressCompleted}/${st.progressTotal}` : "Checking…")
      : st.permissionStatus === "denied"
        ? "Permission needed"
        : st.enabled
          ? `${st.syncedCount}/${st.totalCount} backed up`
          : "Off";

  const statusLine = !st
    ? "Checking Apple Notes status…"
    : st.isSyncing
      ? (st.progressTotal > 0
        ? `Backing up ${st.progressCompleted} of ${st.progressTotal} meetings…`
        : "Scanning meetings for changes…")
      : st.lastSummary
        ? st.lastSummary
        : st.totalCount > 0
          ? `${st.syncedCount} of ${st.totalCount} meetings backed up in “${st.folderName}”.`
          : "No completed meetings to back up yet.";

  const shownError = actionErr ?? st?.lastError ?? null;

  return (
    <SettingsSection title="Apple Notes backup" action={<><span className={"set-badge" + (st?.enabled && st.permissionStatus !== "denied" ? " on" : "")}>
          <span className="set-dot" aria-hidden="true" />
          {badgeLabel}
        </span></>}>

      <div className="set">
        <div>
          <b>Sync meetings to Apple Notes</b>
          <small>
            Back up finished, edited, and imported meetings to Apple Notes. Updates notes in place without duplicates and never deletes backups.
          </small>
        </div>
        <Switch.Root
          className="sw"
          checked={Boolean(st?.enabled)}
          disabled={!st}
          onCheckedChange={(v) => configure({ enabled: v })}
          aria-label="Sync meetings to Apple Notes"
        >
          <Switch.Thumb className="sw-th" />
        </Switch.Root>
      </div>

      <div className="set">
        <div>
          <b>Notes folder</b>
          <small>Dedicated folder inside Apple Notes for your meeting backups.</small>
        </div>
        <input
          className="set-input"
          type="text"
          aria-label="Apple Notes folder name"
          placeholder="Resonant Meetings"
          disabled={!st}
          value={folderDraft}
          onChange={(e) => setFolderDraft(e.target.value)}
          onBlur={commitFolder}
          onKeyDown={(e) => {
            if (e.key === "Enter") {
              e.currentTarget.blur();
            }
          }}
        />
      </div>

      {st && st.availableAccounts.length > 0 && (
        <div className="set">
          <div>
            <b>Apple Notes account</b>
            <small>Choose which Notes account stores backed-up meetings.</small>
          </div>
          <span className="set-select-wrap">
            <select
              className="set-select"
              aria-label="Apple Notes account"
              value={st.accountName}
              onChange={(e) => configure({ accountName: e.target.value })}
            >
              <option value="">Default Account</option>
              {st.availableAccounts.map((acct) => (
                <option key={acct} value={acct}>{acct}</option>
              ))}
            </select>
            <span className="set-select-chev" aria-hidden="true"><Icons.chevDown /></span>
          </span>
        </div>
      )}

      <div className="set">
        <div>
          <b>Include full transcript</b>
          <small>Append the speaker-labeled transcript below notes and action items.</small>
        </div>
        <Switch.Root
          className="sw"
          checked={st?.includeTranscript ?? true}
          disabled={!st}
          onCheckedChange={(v) => configure({ includeTranscript: v })}
          aria-label="Include full transcript in Apple Notes"
        >
          <Switch.Thumb className="sw-th" />
        </Switch.Root>
      </div>

      <div className="set">
        <div>
          <b>Backup status</b>
          <small>{statusLine}</small>
        </div>
        <div className="notes-actions">
          {st?.isSyncing ? (
            <span className="notes-prog">
              {st.progressTotal > 0 && (
                <span className="notes-bar" aria-hidden="true">
                  <span style={{ width: `${pct}%` }} />
                </span>
              )}
              <span className="set-val">
                {st.progressTotal > 0 ? `${st.progressCompleted}/${st.progressTotal}` : "Checking…"}
              </span>
            </span>
          ) : (
            <>
              <button className="btn p sm" type="button" disabled={!st || busy} onClick={syncAll}>
                Sync now
              </button>
              <button className="btn s sm" type="button" disabled={!st || busy} onClick={openFolder}>
                <Icons.note />
                Open in Notes
              </button>
            </>
          )}
        </div>
      </div>

      {st?.permissionStatus === "denied" && (
        <div className="notes-warn" role="alert">
          <span>Allow Resonant to control Apple Notes in System Settings › Privacy &amp; Security › Automation.</span>
          <button className="btn s sm" type="button" onClick={() => call("appleNotes.openPrivacy")}>
            Open Privacy Settings
          </button>
        </div>
      )}

      {shownError && st?.permissionStatus !== "denied" && (
        <div className="notes-warn" role="alert">
          <span>{shownError}</span>
        </div>
      )}
    </SettingsSection>
  );
}

/** Lifetime of a pairing code; matches `LocalMeetingSyncManager.startPairingSession(ttl: 300)`. */
const LOCAL_SYNC_PAIRING_TTL_SECONDS = 300;

/** 100% offline, zero-cloud Wi-Fi & AWDL peer-to-peer meeting sync with Resonant iPhone companion app. */
function LocalSyncCard() {
  const [st, setSt] = useState<LocalSyncStatus | null>(null);
  const [busy, setBusy] = useState(false);
  const [actionErr, setActionErr] = useState<string | null>(null);
  const [copiedCode, setCopiedCode] = useState(false);
  const [nowMs, setNowMs] = useState(() => Date.now());

  useEffect(() => {
    let alive = true;
    void call("localSync.status")
      .then((next) => {
        if (alive) setSt(next);
      })
      .catch((e) => {
        if (alive) setActionErr(errorText(e));
      });
    const off = onPush((ev) => {
      if (ev.name === "localSync.changed" && alive) {
        setSt(ev.payload);
      }
    });
    return () => {
      alive = false;
      off();
    };
  }, []);

  useEffect(() => {
    if (!st?.activePairing) return;
    setNowMs(Date.now());
    const id = window.setInterval(() => setNowMs(Date.now()), 1000);
    return () => window.clearInterval(id);
  }, [st?.activePairing?.expiresAt]);

  const setEnabled = async (enabled: boolean) => {
    setBusy(true);
    setActionErr(null);
    try {
      const next = await call("localSync.setEnabled", { enabled });
      setSt(next);
    } catch (e) {
      setActionErr(errorText(e));
    } finally {
      setBusy(false);
    }
  };

  const startPairing = async () => {
    setBusy(true);
    setActionErr(null);
    setCopiedCode(false);
    try {
      const next = await call("localSync.startPairing");
      setSt(next);
    } catch (e) {
      setActionErr(errorText(e));
    } finally {
      setBusy(false);
    }
  };

  const cancelPairing = async () => {
    setBusy(true);
    setActionErr(null);
    try {
      const next = await call("localSync.cancelPairing");
      setSt(next);
    } catch (e) {
      setActionErr(errorText(e));
    } finally {
      setBusy(false);
    }
  };

  const unpairDevice = async (deviceId: string) => {
    setBusy(true);
    setActionErr(null);
    try {
      const next = await call("localSync.unpairDevice", { deviceId });
      setSt(next);
    } catch (e) {
      setActionErr(errorText(e));
    } finally {
      setBusy(false);
    }
  };

  const copyPairingCode = async (payloadUri: string) => {
    try {
      const res = await call("clipboard.write", { text: payloadUri });
      if (!res?.ok) {
        setActionErr("Could not copy pairing code to clipboard. Select and copy the code below manually.");
        return;
      }
      setActionErr(null);
      setCopiedCode(true);
      window.setTimeout(() => setCopiedCode(false), 2000);
    } catch (e) {
      setActionErr(errorText(e));
    }
  };

  const formatTimestamp = (iso?: string | null): string => {
    if (!iso) return "Never synced";
    const d = new Date(iso);
    if (Number.isNaN(d.getTime())) return "Never synced";
    return d.toLocaleString([], { month: "short", day: "numeric", hour: "numeric", minute: "2-digit" });
  };

  const remainingSeconds = st?.activePairing
    ? Math.max(0, Math.ceil((new Date(st.activePairing.expiresAt).getTime() - nowMs) / 1000))
    : 0;
  const countdownLabel = `${Math.floor(remainingSeconds / 60)}:${String(remainingSeconds % 60).padStart(2, "0")}`;
  const pairingExpired = Boolean(st?.activePairing) && remainingSeconds <= 0;
  // Codes live for five minutes (LocalMeetingSyncManager.startPairingSession ttl: 300).
  const remainingFraction = Math.min(1, remainingSeconds / LOCAL_SYNC_PAIRING_TTL_SECONDS);

  const badgeLabel = !st
    ? "Checking…"
    : !st.enabled
      ? "Off"
      : st.isTranscribingMobileAudio
        ? "Transcribing"
        : st.activePairing && !pairingExpired
          ? "Pairing"
          : st.isRunning
            ? (st.pairedDevices.length > 0 ? `${st.pairedDevices.length} paired` : "Ready")
            : st.pairedDevices.length === 0
              ? "Ready to pair"
              : "Starting…";

  const statusLine = !st
    ? "Checking the local sync service…"
    : !st.enabled
      ? "Turn on to sync with Resonant on iPhone over Wi-Fi and AWDL."
      : st.isTranscribingMobileAudio
        ? `Transcribing an iPhone recording on this Mac${st.pendingTranscriptions > 1 ? ` (${st.pendingTranscriptions} queued)` : ""}…`
        : st.lastSummary
          ? `${st.lastSummary}${st.lastSyncedAt ? ` · ${formatTimestamp(st.lastSyncedAt)}` : ""}`
          : st.lastSyncedAt
            ? `Last synced ${formatTimestamp(st.lastSyncedAt)}.`
            : st.isRunning
              ? "Listening on this network. No account or cloud involved."
              : st.pairedDevices.length === 0
                ? "Ready to pair an iPhone. Start pairing below to connect over Wi-Fi and AWDL."
                : "Starting the local sync listener…";

  const shownError = actionErr ?? st?.lastError ?? null;

  return (
    <SettingsSection title="iPhone sync (offline)" action={<><span className={"set-badge" + (st?.enabled && st.isRunning ? " on" : "")}>
          <span className="set-dot" aria-hidden="true" />
          {badgeLabel}
        </span></>}>

      <div className="set">
        <div>
          <b>Sync meetings with iPhone</b>
          <small>
            Peer-to-peer over Wi-Fi and AWDL, end-to-end encrypted. Recordings made on iPhone are transcribed on this Mac and sent back.
          </small>
        </div>
        <Switch.Root
          className="sw"
          checked={Boolean(st?.enabled)}
          disabled={!st || busy}
          onCheckedChange={(v) => void setEnabled(v)}
          aria-label="Sync meetings with iPhone"
        >
          <Switch.Thumb className="sw-th" />
        </Switch.Root>
      </div>

      <div className="set">
        <div>
          <b>{st?.pairedDevices.length ? "Pair another iPhone" : "Pair an iPhone"}</b>
          <small>{statusLine}</small>
        </div>
        <div className="notes-actions">
          {st?.activePairing ? (
            <button className="btn s sm" type="button" disabled={busy} onClick={() => void cancelPairing()}>
              Cancel
            </button>
          ) : (
            <button className="btn p sm" type="button" disabled={!st || !st.enabled || busy} onClick={() => void startPairing()}>
              Pair iPhone
            </button>
          )}
        </div>
      </div>

      {st?.activePairing && (
        <div className={"lsync-pair" + (pairingExpired ? " expired" : "")}>
          <div className="lsync-qr" aria-live="polite">
            {st.activePairing.qrDataUrl ? (
              <img src={st.activePairing.qrDataUrl} alt="QR code to pair Resonant on iPhone" />
            ) : (
              <span className="lsync-qr-empty">Use the pairing link</span>
            )}
            {pairingExpired && (
              <div className="lsync-qr-veil">
                <span>Code expired</span>
                <button className="btn p sm" type="button" disabled={busy} onClick={() => void startPairing()}>
                  New code
                </button>
              </div>
            )}
          </div>

          <div className="lsync-pair-info">
            <div className="lsync-pair-head">
              <b>Scan with Resonant on iPhone</b>
              <span className={"lsync-countdown" + (remainingSeconds > 0 && remainingSeconds <= 30 ? " low" : "")}>
                {pairingExpired ? "Expired" : countdownLabel}
              </span>
            </div>
            <div
              className="lsync-timer"
              role="progressbar"
              aria-label="Time left on this pairing code"
              aria-valuemin={0}
              aria-valuemax={LOCAL_SYNC_PAIRING_TTL_SECONDS}
              aria-valuenow={remainingSeconds}
            >
              <span style={{ transform: `scaleX(${remainingFraction})` }} />
            </div>
            <ol className="lsync-steps">
              <li>Open Resonant on iPhone and go to <b>Sync</b>.</li>
              <li>Tap <b>Pair with Mac</b> and point the camera at this code.</li>
            </ol>
            <div className="lsync-code">
              <code>{st.activePairing.payloadUri}</code>
              <button
                className="btn g icon"
                type="button"
                aria-label={copiedCode ? "Copied" : "Copy pairing link"}
                data-tip={copiedCode ? "Copied" : "Copy pairing link"}
                onClick={() => void copyPairingCode(st.activePairing!.payloadUri)}
              >
                {copiedCode ? <Icons.check /> : <Icons.copy />}
              </button>
            </div>
            <small className="lsync-hint">No camera, or using Simulator? Paste this link under “Can’t scan?” on iPhone.</small>
          </div>
        </div>
      )}

      {st && st.pairedDevices.length > 0 && (
        <div className="wr-subblock">
          <span className="eyebrow">Paired iPhones</span>
          <ul className="lsync-devices">
            {st.pairedDevices.map((dev) => (
              <li className="lsync-dev-row" key={dev.deviceId}>
                <span className="lsync-dev-ic" aria-hidden="true"><Icons.phone /></span>
                <div className="lsync-dev-main">
                  <b>{dev.deviceName}</b>
                  <small>
                    {dev.lastSyncedAt ? `Synced ${formatTimestamp(dev.lastSyncedAt)}` : "Not synced yet"} · paired {formatTimestamp(dev.pairedAt)}
                  </small>
                </div>
                <button
                  className="btn g sm"
                  type="button"
                  disabled={busy}
                  onClick={() => void unpairDevice(dev.deviceId)}
                >
                  Unpair
                </button>
              </li>
            ))}
          </ul>
        </div>
      )}

      {shownError && (
        <div className="notes-warn" role="alert">
          <span>{shownError}</span>
        </div>
      )}
    </SettingsSection>
  );
}

function SelfEmailsEditor({
  emails,
  detected,
  disabled,
  onChange,
}: {
  emails: string[];
  detected: string[];
  disabled: boolean;
  onChange: (next: string[]) => void;
}) {
  const [draft, setDraft] = useState("");
  const inputRef = useRef<HTMLInputElement>(null);
  const detectedSet = new Set(detected.map((e) => e.toLowerCase()));

  const add = (raw: string) => {
    const clean = raw.trim().toLowerCase();
    if (!clean || !clean.includes("@")) return;
    if (!emails.some((e) => e.toLowerCase() === clean)) {
      onChange([...emails, clean]);
    }
    setDraft("");
  };

  return (
    <div style={{ flex: "1 1 260px", maxWidth: 340 }}>
      <div className="tag-box" onClick={() => inputRef.current?.focus()}>
        {emails.map((email) => (
          <span key={email} className="tag-chip" title={detectedSet.has(email.toLowerCase()) ? "Auto-detected" : "Added manually"}>
            <span>{email}</span>
            <button
              type="button"
              disabled={disabled}
              aria-label={`Remove ${email}`}
              onClick={() => onChange(emails.filter((e) => e !== email))}
            >
              <Icons.x />
            </button>
          </span>
        ))}
        <input
          ref={inputRef}
          disabled={disabled}
          value={draft}
          placeholder={emails.length ? "Add email…" : "you@company.com"}
          aria-label="Add your email address"
          onChange={(e) => {
            const v = e.target.value;
            if (v.endsWith(",") || v.endsWith(" ")) add(v.slice(0, -1));
            else setDraft(v);
          }}
          onBlur={() => { if (draft.trim()) add(draft); }}
          onKeyDown={(e) => {
            if (e.key === "Enter") {
              e.preventDefault();
              add(draft);
            }
            if (e.key === "Backspace" && !draft && emails.length) {
              onChange(emails.slice(0, -1));
            }
          }}
        />
      </div>
    </div>
  );
}

function parseCustomTemplateSections(rawPrompt: string, fallbackTitle: string): MeetingTemplateSectionDTO[] {
  const trimmed = rawPrompt.trim();
  if (!trimmed) {
    return [{
      id: "custom-main",
      title: fallbackTitle,
      guidance: "Summarize key points, decisions, and next steps.",
      kind: "custom",
    }];
  }
  const chunks = trimmed.includes("\n")
    ? trimmed.split(/\r?\n+/)
    : trimmed.split(/\s*,\s*/);
  const inferKind = (title: string): string => {
    const low = title.toLowerCase();
    if (low.includes("decision")) return "decisions";
    if (low.includes("action") || low.includes("next step") || low.includes("todo")) return "action_items";
    if (low.includes("question") || low.includes("open")) return "questions";
    if (low.includes("blocker") || low.includes("risk")) return "blockers";
    if (low.includes("overview") || low.includes("summary")) return "overview";
    if (low.includes("topic")) return "topics";
    return "custom";
  };
  const sections: MeetingTemplateSectionDTO[] = chunks
    .map((line) => line.replace(/^[-*\d.)\s]+/, "").trim())
    .filter(Boolean)
    .map((line, i) => {
      const colon = line.indexOf(":");
      const title = (colon > 0 ? line.slice(0, colon) : line).trim() || `Section ${i + 1}`;
      const guidance = (colon > 0 ? line.slice(colon + 1) : line).trim() || title;
      return {
        id: `custom-${i + 1}`,
        title,
        guidance,
        kind: inferKind(title),
      };
    });
  return sections.length > 0 ? sections : [{
    id: "custom-main",
    title: fallbackTitle,
    guidance: "Summarize key points, decisions, and next steps.",
    kind: "custom",
  }];
}
