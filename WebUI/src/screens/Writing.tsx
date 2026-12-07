import { useCallback, useEffect, useState } from "react";
import { Switch } from "@base-ui/react/switch";
import { call, type FullSettings, type PersonalizationStatus, type SmartLinkDTO } from "../bridge";
import { Icons } from "../components/Icons";
import { PersonalizationCloudExamplesRow, PersonalizationPrivacyCard, PersonalizationResetRow } from "../components/PersonalizationControls";
import "../screens.css";
import { PresetSegmented, SettingsRow, SettingsSection } from "../components/SettingsLayout";
import { WRITING_STYLE_OPTIONS, writingStylePatch, writingStyleState } from "../mergedControls";
import { localizeCopy } from "../platform";

// Settings › Dictation: the one Writing style row on the page, and the writing
// options folded into Dictation's Advanced section (text cleanup, per-app
// style, email sign-off, smart links and personalization memory).

const errorText = (e: unknown) => (e instanceof Error ? e.message : String(e)).replace(/^Error:\s*/, "");

type Update = (patch: Partial<Record<string, boolean | number | string | string[] | null>>) => Promise<void>;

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
  return (
    <SettingsRow
      id="sec-writing-style"
      title="Writing style"
      description={
        value === "custom"
          ? "Your apps use different styles. Pick one to use it everywhere, or change them in Advanced."
          : "Verbatim keeps every word; Clean fixes mistakes; Polish lightly rewrites so it reads as written."
      }
    >
      <PresetSegmented label="Writing style" value={value} options={WRITING_STYLE_OPTIONS} disabled={!s} onChange={(v) => void onUpdate(writingStylePatch(v))} />
    </SettingsRow>
  );
}

/** Dictation › Advanced: everything about how dictated text is written. */
export function WritingAdvanced({ s, onUpdate }: { s: FullSettings | null; onUpdate: Update }) {
  const [busyCloudExamples, setBusyCloudExamples] = useState(false);
  const [links, setLinks] = useState<SmartLinkDTO[]>([]);
  const [pers, setPers] = useState<PersonalizationStatus | null>(null);
  const [trigger, setTrigger] = useState("");
  const [url, setUrl] = useState("");
  const [label, setLabel] = useState("");
  const [signoffDraft, setSignoffDraft] = useState(s?.emailSignoffName ?? "");
  const [error, setError] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);

  useEffect(() => {
    setSignoffDraft(s?.emailSignoffName ?? "");
  }, [s?.emailSignoffName]);

  const loadExtras = useCallback(() => {
    Promise.all([call("smartLinks.list"), call("personalization.status")])
      .then(([l, p]) => {
        setLinks(l);
        setPers(p);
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
    if (!trigger.trim() || !url.trim()) return;
    setBusy(true);
    setError(null);
    try {
      setLinks(await call("smartLinks.add", { trigger: trigger.trim(), url: url.trim(), label: label.trim() || undefined, isEnabled: true }));
      setTrigger("");
      setUrl("");
      setLabel("");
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

        <SettingsSection title="Writing style per app" description="Set a different style for messages, email and everything else. Different styles show as Custom above.">
          {renderSegmented("polishLevelChat", "Messages", "Slack, iMessage, and other chat apps.", POLISH_OPTIONS)}
          {renderSegmented("polishLevelEmail", "Email", "Detected email compose windows.", POLISH_OPTIONS)}
          {renderSegmented("polishLevelOther", "Everything else", "Docs, notes, and general writing surfaces.", POLISH_OPTIONS)}
          {renderSegmented("dictationFinishingMode", "Finishing speed", "Maximum time budget for cloud polish before delivering local text.", FINISHING_OPTIONS)}
          {renderToggle("selectionTransformEnabled", "Rewrite highlighted text", "Highlight text, press your hotkey, and speak a command like “make this shorter”.")}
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
              value={trigger}
              onChange={(e) => setTrigger(e.target.value)}
              aria-label="Spoken trigger"
            />
            <input
              className="ai-input"
              placeholder="URL (https://…)"
              value={url}
              onChange={(e) => setUrl(e.target.value)}
              aria-label="Target URL"
            />
            <input
              className="ai-input"
              placeholder="Label (optional)"
              value={label}
              onChange={(e) => setLabel(e.target.value)}
              aria-label="Display label"
            />
            <button className="btn p sm" type="submit" disabled={busy || !trigger.trim() || !url.trim()}>Add</button>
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

        {pers?.debugDiagnosticsAvailable ? (
          <SettingsSection title="Personalization memory" description={<>{localizeCopy(pers.disclosureLocalMemory)}</>} action={<><button className="btn g sm" type="button" onClick={loadExtras}>Refresh</button></>} id="personalization">

            <div className="wr-stats">
              <div className="wr-stat">
                <b>{pers.eligibleTermsCount}</b>
                <small>Eligible terms</small>
              </div>
              <div className="wr-stat">
                <b>{pers.eligibleHabitsCount}</b>
                <small>Writing habits</small>
              </div>
              <div className="wr-stat">
                <b>{pers.eligibleFormattingCount}</b>
                <small>Format rules</small>
              </div>
              <div className="wr-stat">
                <b>{pers.outcomesNoEditText}</b>
                <small>No-edit readback</small>
              </div>
            </div>

            <PersonalizationCloudExamplesRow
              pers={pers}
              onToggle={(v) => {
                setError(null);
                call("personalization.setCloudExamples", { enabled: v })
                  .then(setPers)
                  .catch((e) => setError(errorText(e)));
              }}
            />

            {pers.entities.length > 0 && (
              <div className="wr-subblock">
                <span className="eyebrow">Learned terms</span>
                {pers.entities.slice(0, 12).map((ent) => (
                  <div className="set" key={ent.id}>
                    <div>
                      <b>{ent.value}</b>
                      <small>{ent.type} · {ent.scope} · {Math.round(ent.confidence * 100)}% confidence</small>
                    </div>
                    <div className="wr-link-acts">
                      <button
                        className={"btn sm " + (ent.isUserPinned ? "p" : "s")}
                        type="button"
                        onClick={() => call("personalization.toggleEntity", { id: ent.id, action: "pin" }).then(setPers)}
                      >
                        {ent.isUserPinned ? "Pinned" : "Pin"}
                      </button>
                      <button
                        className="btn g sm"
                        type="button"
                        onClick={() => call("personalization.toggleEntity", { id: ent.id, action: "suppress" }).then(setPers)}
                      >
                        {ent.isSuppressed ? "Unsuppress" : "Suppress"}
                      </button>
                    </div>
                  </div>
                ))}
              </div>
            )}

            {pers.formatPreferences.length > 0 && (
              <div className="wr-subblock">
                <span className="eyebrow">Formatting rules</span>
                {pers.formatPreferences.map((fp) => (
                  <div className="set" key={fp.id}>
                    <div>
                      <b>{fp.category} ({fp.scope})</b>
                      <small>Prefers: {fp.preferredValue}</small>
                    </div>
                    <button
                      className="btn s sm"
                      type="button"
                      onClick={() => call("personalization.togglePreference", { id: fp.id, isSuppressed: !fp.isSuppressed }).then(setPers)}
                    >
                      {fp.isSuppressed ? "Enable" : "Disable"}
                    </button>
                  </div>
                ))}
              </div>
            )}

            <PersonalizationResetRow
              onReset={async () => {
                setError(null);
                try {
                  setPers(await call("personalization.reset"));
                } catch (e) {
                  setError(errorText(e));
                  throw e;
                }
              }}
            />
          </SettingsSection>
        ) : (
          <PersonalizationPrivacyCard
            pers={pers}
            busyCloudExamples={busyCloudExamples}
            onToggleCloudExamples={async (v) => {
              setBusyCloudExamples(true);
              setError(null);
              try {
                setPers(await call("personalization.setCloudExamples", { enabled: v }));
              } catch (e) {
                setError(errorText(e));
              } finally {
                setBusyCloudExamples(false);
              }
            }}
            onReset={async () => {
              setError(null);
              try {
                setPers(await call("personalization.reset"));
              } catch (e) {
                setError(errorText(e));
                throw e;
              }
            }}
          />
        )}
    </>
  );
}
