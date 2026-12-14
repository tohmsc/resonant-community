import { useCallback, useEffect, useRef, useState } from "react";
import { call, type FullSettings } from "../../bridge";
import { invalidatePersonPhotos } from "../../components/faceIcons";
import { announceSettingsChanged } from "../../hotkeys";
import { ensureSpeakerModels } from "../SettingsModels";

export const errorText = (e: unknown) => (e instanceof Error ? e.message : String(e)).replace(/^Error:\s*/, "");

export type SettingsPatch = Partial<Record<string, boolean | number | string | string[] | null>>;
export type UpdateSettings = (patch: SettingsPatch) => Promise<void>;

/** `settings.full` for one Settings page, and `update(patch)` that flips the
 *  control at once, sends `settings.update`, and keeps the newest reply. */
export function useFullSettings() {
  const [s, setS] = useState<FullSettings | null>(null);
  const [error, setError] = useState<string | null>(null);
  const updateSeq = useRef(0);

  const load = useCallback(() => {
    return call("settings.full")
      .then((res) => {
        setS(res);
        setError(null);
      })
      .catch((e) => setError(errorText(e)));
  }, []);

  useEffect(() => {
    void load();
  }, [load]);

  const update = useCallback<UpdateSettings>(
    async (patch) => {
      const seq = ++updateSeq.current;
      setError(null);
      // Flip the control now. The reply can arrive late (Open at login waits on
      // macOS), so it never moves a control the user just set back to its old value.
      setS((prev) => (prev ? ({ ...prev, ...patch } as FullSettings) : prev));
      // Speaker learning is built in: fetch its local models quietly when it's turned on.
      if (patch.meetingVoiceprintLearningEnabled === true || patch.meetingRecordingEnabled === true) void ensureSpeakerModels();
      try {
        const next = await call("settings.update", { patch });
        if (seq === updateSeq.current) setS(next);
        if ("peopleGravatarLookupEnabled" in patch) invalidatePersonPhotos();
        announceSettingsChanged();
      } catch (e) {
        if (seq === updateSeq.current) {
          setError(errorText(e));
          void load();
        }
      }
    },
    [load],
  );

  return { s, setS, error, setError, load, update };
}
