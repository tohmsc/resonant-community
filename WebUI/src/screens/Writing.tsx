import { useCallback, useEffect, useState } from "react";
import { Switch } from "@base-ui/react/switch";
import { call, type FullSettings, type SmartLinkDTO } from "../bridge";
import { useAIStatus } from "../components/AIStatusPill";
import { Icons } from "../components/Icons";
import "../screens.css";
import { PresetSegmented, SettingsRow, SettingsSection } from "../components/SettingsLayout";
import { WritingStyleRules } from "../components/WritingStyleRules";
import { WRITING_STYLE_OPTIONS, writingStylePatch, writingStyleState } from "../mergedControls";
import { byPlatform, isWindowsPlatform } from "../platform";
import { isDictationAICleanupAvailable, rulesContextPausedReason } from "../writingStyleRules";
import type { UpdateSettings as Update } from "./settings/useFullSettings";

// Settings › Dictation: the one Writing style row on the page, and the writing
// options folded into Dictation's Advanced section (text cleanup, style by
// surface, writing style rules, email sign-off and smart links).

const errorText = (e: unknown) => (e instanceof Error ? e.message : String(e)).replace(/^Error:\s*/, "");

const POLISH_OPTIONS = [
  { id: "verbatim", label: "Verbatim" },
  { id: "clean", label: "Clean" },
  { id: "polished", label: "Polished" },
] as const;

const FINISHING_OPTIONS = [
  { id: "fast", label: "Fast" },
  { id: "balanced", label: "Balanced" },
  { id: "thorough", label: "Thorough" },
] as const;

/** Dictation › Writing style: Verbatim, Clean or Polish everywhere, or Custom when apps differ. */
export function WritingStyleRow({ s, onUpdate }: { s: FullSettings | null; onUpdate: Update }) {
  const value = writingStyleState(s);
  const contextPaused = rulesContextPausedReason(s, isWindowsPlatform());
  const description = contextPaused
    ? (value === "custom"
        ? "App detection is paused, so your app and surface overrides aren’t running and dictations use “Everything else”. Pick one style to apply it everywhere."
        : "App detection is paused, so per-app and per-surface rules aren’t running and dictations use “Everything else”.")
    : (value === "custom"
        ? "Your apps use different styles. Pick one to use it everywhere, or change them in Advanced."
        : "Verbatim keeps every word; Clean fixes mistakes; Polish lightly rewrites so it reads as written.");
  return (
    <SettingsRow
      id="sec-writing-style"
      title="Writing style"
      description={description}
    >
      <PresetSegmented label="Writing style" value={value} options={WRITING_STYLE_OPTIONS} disabled={!s} onChange={(v) => void onUpdate((cur) => writingStylePatch(v, cur.writingStyleRules))} />
    </SettingsRow>
  );
}

const NO_LINK = { trigger: "", url: "", label: "" };

/** Dictation › Advanced: everything about how dictated text is written. */
export function WritingAdvanced({ s, onUpdate }: { s: FullSettings | null; onUpdate: Update }) {
  const { status: ai } = useAIStatus();
  const [links, setLinks] = useState<SmartLinkDTO[]>([]);
  const [link, setLink] = useState(NO_LINK);
  const [signoffDraft, setSignoffDraft] = useState(s?.emailSignoffName ?? "");
  const [error, setError] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  const rulesPausedReason = rulesContextPausedReason(s, isWindowsPlatform());

  useEffect(() => {
    setSignoffDraft(s?.emailSignoffName ?? "");
  }, [s?.emailSignoffName]);

  const loadExtras = useCallback(() => {
    call("smartLinks.list")
      .then((l) => {
        setLinks(l);
        setError(null);
      })
      .catch((e) => setError(errorText(e)));
  }, []);

  useEffect(() => {
    loadExtras();
  }, [loadExtras]);

  const renderToggle = (key: keyof FullSettings, title: string, desc: string) => (
    <div className="set" key={String(key)}>
      <div>
        <b>{title}</b>
        <small>{desc}</small>
      </div>
      <Switch.Root
        className="sw"
        checked={Boolean(s?.[key])}
        disabled={!s}
        onCheckedChange={(v) => onUpdate({ [key]: v })}
        aria-label={title}
      >
        <Switch.Thumb className="sw-th" />
      </Switch.Root>
    </div>
  );

  const renderSegmented = (
    key: keyof FullSettings,
    title: string,
    desc: string,
    options: readonly { id: string; label: string }[],
  ) => (
    <div className="set" key={String(key)}>
      <div>
        <b>{title}</b>
        <small>{desc}</small>
      </div>
      <div className="set-seg" role="group" aria-label={title}>
        {options.map((opt) => (
          <button
            key={opt.id}
            type="button"
            className="set-seg-btn"
            aria-pressed={s?.[key] === opt.id}
            disabled={!s}
            onClick={() => onUpdate({ [key]: opt.id })}
          >
            {opt.label}
          </button>
        ))}
      </div>
    </div>
  );

  const addLink = async (e: React.FormEvent) => {
    e.preventDefault();
    const trigger = link.trigger.trim();
    const url = link.url.trim();
    if (!trigger || !url) return;
    setBusy(true);
    setError(null);
    try {
      setLinks(await call("smartLinks.add", { trigger, url, label: link.label.trim() || undefined, isEnabled: true }));
      setLink(NO_LINK);
    } catch (err) {
      setError(errorText(err));
    } finally {
      setBusy(false);
    }
  };

  return (
    <>
      {error && (
        <div className="scr-err" role="alert">
          <span>{error}</span>
          <button className="btn g sm" type="button" onClick={loadExtras}>Retry</button>
        </div>
      )}
        <SettingsSection title="Text cleanup" description="Small fixes applied to every dictation.">
          {renderToggle("autoPunctuationEnabled", "Add punctuation", "Insert periods, commas, and question marks automatically.")}
          {renderToggle("removeFillersEnabled", "Remove filler words", "Drop “um”, “uh”, and hesitation noises.")}
          {renderToggle("removeFalseStartsEnabled", "Remove false starts", "Clean up mid-sentence restarts and self-corrections.")}
          {renderToggle("itnEnabled", "Convert spoken numbers", "Turn spoken numbers, dates, and times into digits.")}
          {renderToggle("bulletPointsEnabled", "Bullet points", "Format spoken lists as structured bullet items.")}
          {renderToggle("vocabularyBoostEnabled", "Vocabulary boost", "Bias recognition toward your dictionary and learned names.")}
        </SettingsSection>

        <SettingsSection
          title="Writing style by surface"
          description={
            rulesPausedReason
              ? "App detection is paused, so Messages and Email rules don’t run and dictations use “Everything else”."
              : "Set a different style for messages, email and everything else. Different styles show as Custom above."
          }
        >
          {renderSegmented("polishLevelChat", "Messages", byPlatform("Slack, iMessage, and other chat apps.", "Slack, Teams, and other chat apps."), POLISH_OPTIONS)}
          {renderSegmented("polishLevelEmail", "Email", "Detected email compose windows.", POLISH_OPTIONS)}
          {renderSegmented("polishLevelOther", "Everything else", "Docs, notes, and general writing surfaces.", POLISH_OPTIONS)}
          {renderSegmented("dictationFinishingMode", "Finishing speed", "Maximum time budget for cloud polish before delivering local text.", FINISHING_OPTIONS)}
          {renderToggle("selectionTransformEnabled", "Rewrite highlighted text", "Highlight text, press your hotkey, and speak a command like “make this shorter”.")}
        </SettingsSection>

        <SettingsSection bare id="personalization" title="Writing style rules" description="Fix how dictated text looks in each place you write. Changes save as you make them.">
          <WritingStyleRules
            rules={s?.writingStyleRules ?? []}
            onEdit={(edit) => onUpdate((cur) => {
              const current = cur.writingStyleRules ?? [];
              const next = edit(current);
              return next === current ? null : { writingStyleRules: next };
            })}
            aiCleanupEnabled={isDictationAICleanupAvailable(ai)}
            autoPunctuationEnabled={s?.autoPunctuationEnabled}
            defaultPolish={{ chat: s?.polishLevelChat, email: s?.polishLevelEmail, other: s?.polishLevelOther }}
            rulesPausedReason={rulesPausedReason}
            disabled={!s}
          />
        </SettingsSection>

        <SettingsSection title="Email sign-off" description="A sign-off added to dictated emails." id="sec-email-footer">
          <div className="set">
            <div>
              <b>Sign-off name</b>
              <small>Leave empty to use your account display name.</small>
            </div>
            <input
              className="ai-input set-text-input"
              type="text"
              value={signoffDraft}
              placeholder={s?.userDisplayName ?? "Your name"}
              onChange={(e) => setSignoffDraft(e.target.value)}
              onBlur={() => onUpdate({ emailSignoffName: signoffDraft })}
              aria-label="Sign-off name"
            />
          </div>
          {renderToggle("emailSignatureEnabled", "Add Resonant footer", "Appended in detected email compose windows.")}
        </SettingsSection>

        <SettingsSection title="Smart links" description={<>Say a spoken trigger phrase to expand it into a Markdown or plain URL when dictating.</>} id="smart-links">

          <form className="wr-link-form" onSubmit={addLink}>
            <input
              className="ai-input"
              placeholder="When I say (e.g. booking link)"
              value={link.trigger}
              onChange={(e) => setLink({ ...link, trigger: e.target.value })}
              aria-label="Spoken trigger"
            />
            <input
              className="ai-input"
              placeholder="URL (https://…)"
              value={link.url}
              onChange={(e) => setLink({ ...link, url: e.target.value })}
              aria-label="Target URL"
            />
            <input
              className="ai-input"
              placeholder="Label (optional)"
              value={link.label}
              onChange={(e) => setLink({ ...link, label: e.target.value })}
              aria-label="Display label"
            />
            <button className="btn p sm" type="submit" disabled={busy || !link.trigger.trim() || !link.url.trim()}>Add</button>
          </form>

          {links.length > 0 && (
            <div className="wr-links-list">
              {links.map((lk) => (
                <div className="set" key={lk.id}>
                  <div>
                    <b>{lk.trigger}</b>
                    <small>{lk.url}</small>
                  </div>
                  <div className="wr-link-acts">
                    <Switch.Root
                      className="sw"
                      checked={lk.isEnabled}
                      onCheckedChange={(v) => call("smartLinks.update", { id: lk.id, isEnabled: v }).then(setLinks)}
                      aria-label={`Enable ${lk.trigger}`}
                    >
                      <Switch.Thumb className="sw-th" />
                    </Switch.Root>
                    <button
                      className="btn g sm"
                      type="button"
                      onClick={() => call("smartLinks.delete", { id: lk.id }).then(setLinks)}
                      aria-label={`Delete ${lk.trigger}`}
                    >
                      <Icons.trash />
                    </button>
                  </div>
                </div>
              ))}
            </div>
          )}
        </SettingsSection>
    </>
  );
}
