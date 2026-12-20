import { useCallback, useEffect, useRef, useState } from "react";
import type { FullSettings } from "../../bridge";
import { invalidatePersonPhotos } from "../../components/faceIcons";
import {
  enqueueFullSettingsUpdate,
  fetchFullSettings,
  invalidateFullSettingsCache,
  peekLatestFullSettings,
  primeFullSettingsCache,
  subscribeFullSettings,
  subscribeFullSettingsErrors,
  type SettingsPatch,
  type SettingsPatchInput,
} from "../../settingsCache";
import { ensureSpeakerModels } from "../SettingsModels";

export const errorText = (e: unknown) => (e instanceof Error ? e.message : String(e)).replace(/^Error:\s*/, "");

export type { SettingsPatch, SettingsPatchInput };
export type UpdateSettings = (patch: SettingsPatchInput) => Promise<void>;

/** `settings.full` for one Settings page, backed by a module-level shared queue so
 *  rapid updates across remounts cannot lose in-flight changes. */
export function useFullSettings() {
  const [s, setS] = useState<FullSettings | null>(() => peekLatestFullSettings());
  const [error, setError] = useState<string | null>(null);
  const aliveRef = useRef(true);

  useEffect(() => {
    aliveRef.current = true;
    const unsub = subscribeFullSettings((next) => {
      if (aliveRef.current) setS(next);
    });
    const unsubErr = subscribeFullSettingsErrors((err) => {
      if (aliveRef.current) setError(errorText(err));
    });
    return () => {
      aliveRef.current = false;
      unsub();
      unsubErr();
    };
  }, []);

  const setSettings = useCallback<typeof setS>((value) => {
    const base = peekLatestFullSettings();
    const next = typeof value === "function" ? value(base) : value;
    if (next) primeFullSettingsCache(next);
    else invalidateFullSettingsCache();
    if (aliveRef.current) setS(next);
  }, []);

  const load = useCallback((force = true, preserveError = false) => {
    return fetchFullSettings({ force })
      .then((res) => {
        if (!aliveRef.current) return;
        setS(res);
        if (!preserveError) setError(null);
      })
      .catch((e) => {
        if (aliveRef.current) setError(errorText(e));
      });
  }, []);

  useEffect(() => {
    void load(false);
  }, [load]);

  const update = useCallback<UpdateSettings>((patchInput) => {
    if (aliveRef.current) setError(null);
    const objPatch = typeof patchInput === "function" ? null : patchInput;
    if (objPatch?.meetingVoiceprintLearningEnabled === true || objPatch?.meetingRecordingEnabled === true) {
      void ensureSpeakerModels();
    }
    return enqueueFullSettingsUpdate(patchInput).then(() => {
      if (objPatch && "peopleGravatarLookupEnabled" in objPatch) invalidatePersonPhotos();
    });
  }, []);

  return { s, setS: setSettings, error, setError, load, update };
}
