import { useCallback, useEffect, useRef, useState } from "react";
import { call, onPush, type LearnedVoiceprintDTO, type VoiceMergeOverviewDTO, type VoiceMergeSuggestionDTO, type VoiceProfileStatus } from "../../bridge";
import { IdentityNoticeBanner, AliasPills } from "../../components/PersonIdentity";
import { PersonFace } from "../../components/PersonFace";
import { cardNoticeMatches, MergeCardList, visibleMergeSuggestions } from "../../components/PersonMergeCard";
import {
  clearIdentityNotice,
  currentSuggestionResolutionGen,
  formatSpeech,
  personAliasIdentities,
  plural,
  reconcileResolvedSuggestions,
  subscribeIdentityChanges,
  useIdentityNotice,
  useResolvedSuggestionIds,
} from "../../personIdentity";
import { errorText } from "./useFullSettings";

function LearnedProfileRow({ vp }: { vp: LearnedVoiceprintDTO }) {
  const aliases = personAliasIdentities({
    key: vp.personKey,
    email: vp.email,
    emails: vp.aliasEmails,
    aliasKeys: vp.aliasKeys,
  });
  return (
    <li className="vm-vp">
      <PersonFace className="face pmc-face" name={vp.displayName} email={vp.email} aliasEmails={vp.aliasEmails} seed={vp.personKey} letters={2} />
      <div className="vm-vp-w">
        <div className="vm-vp-n">
          <span className="pmc-name">{vp.displayName}</span>
          {vp.email && <span className="vm-vp-e">{vp.email}</span>}
        </div>
        <AliasPills primaryKey={vp.personKey} name={vp.displayName} aliases={aliases} label="" surface="settings" />
      </div>
      <div className="vm-vp-meta">
        <span>{plural(vp.sampleCount, "sample")}</span>
        <span>{formatSpeech(vp.speechSeconds)}</span>
        <span>{plural(vp.meetingCount, "meeting")}</span>
      </div>
    </li>
  );
}

/** Suggestion cards under their heading. After the last one is answered the
 *  heading goes, and its card stays to show the result until that closes. */
function DuplicateProfiles({ suggestions }: { suggestions: VoiceMergeSuggestionDTO[] }) {
  const notice = useIdentityNotice();
  const resolved = useResolvedSuggestionIds();
  const cardNotice = cardNoticeMatches(notice, { surface: "settings" }) ? notice : null;
  const visible = visibleMergeSuggestions(suggestions, resolved, cardNotice);
  const solo = visible.every((sg) => sg.id === cardNotice?.suggestionId);
  if (visible.length === 0 && !cardNotice) return null;
  return (
    <div className={"vm-block" + (solo ? " solo" : "")} data-phase={cardNotice?.phase} id="sec-possible-duplicate-profiles">
      {!solo && (
        <div className="vm-h">
          <b>Possible duplicate profiles</b>
          <small>These look like one person under different names or emails. Merge them so meetings and voice samples stay together.</small>
        </div>
      )}
      <div className="vm-cards">
        <MergeCardList suggestions={visible} notice={cardNotice} surface="settings" />
      </div>
    </div>
  );
}

function voiceStatusKey(voice: VoiceProfileStatus | null): string {
  if (!voice) return "";
  return `${voice.voiceprintCount}|${Number(voice.hasVoiceProfile)}|${Number(voice.learningEnabled)}|${voice.mergeSuggestionCount ?? ""}|${Number(voice.isSaving)}`;
}

/** Settings › Meetings › Voice ID: duplicate-profile suggestions and the list
 *  of learned speakers. Reloads on merges / undos / unmerges / dismissals and
 *  whenever the voice status changes (enrollment, Reset voiceprints). */
export function VoiceMergeSettings({ voice }: { voice: VoiceProfileStatus | null }) {
  const [overview, setOverview] = useState<VoiceMergeOverviewDTO | null>(null);
  const [error, setError] = useState<string | null>(null);
  const seq = useRef(0);

  const load = useCallback(() => {
    const mine = ++seq.current;
    const sugGen = currentSuggestionResolutionGen();
    call("voice.mergeSuggestions").then(
      (next) => {
        if (mine !== seq.current) return;
        reconcileResolvedSuggestions(next.suggestions.map((sg) => sg.id), sugGen, "settings");
        setOverview(next);
        setError(null);
      },
      (e: unknown) => {
        if (mine === seq.current) setError(errorText(e));
      },
    );
  }, []);

  const voiceKey = voiceStatusKey(voice);

  useEffect(() => {
    load();
  }, [load, voiceKey]);
  useEffect(() => subscribeIdentityChanges(() => load()), [load]);
  useEffect(() => () => clearIdentityNotice({ surface: "settings" }), []);
  useEffect(
    () =>
      onPush((e) => {
        if (e.name !== "voice.suggestionsChanged") return;
        setOverview((prev) => (prev ? { ...prev, suggestions: [], contactsAuthorized: false } : null));
        load();
      }),
    [load],
  );

  const suggestions = overview ? overview.suggestions : [];
  const voiceprints = overview ? overview.voiceprints : [];

  return (
    <>
      <IdentityNoticeBanner className="vm-notice" surface="settings" />
      {error && (
        <div className="vm-block">
          <p className="pmc-err" role="alert">
            <span>Couldn’t load speaker profiles: {error}</span>
            <button type="button" className="md-link" onClick={load}>Retry</button>
          </p>
        </div>
      )}
      <DuplicateProfiles suggestions={suggestions} />
      {overview && (
        <div className="vm-block">
          <div className="vm-h">
            <b>Learned speaker profiles</b>
            <small>
              {voiceprints.length
                ? `${plural(voiceprints.length, "speaker")} recognized from past meetings.`
                : "Speakers you meet will appear here once their voices are learned."}
              {!overview.contactsAuthorized && " Contacts access is off, so matches use voice and names only."}
            </small>
          </div>
          {voiceprints.length > 0 && (
            <ul className="vm-vps" tabIndex={0} aria-label="Learned speakers">
              {voiceprints.map((vp) => <LearnedProfileRow key={vp.personKey} vp={vp} />)}
            </ul>
          )}
        </div>
      )}
    </>
  );
}
