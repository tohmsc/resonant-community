import { useState } from "react";
import { Switch } from "@base-ui/react/switch";
import type { PersonalizationStatus } from "../bridge";
import { localizeCopy, thisDevice } from "../platform";

export function PersonalizationCloudExamplesRow({
  pers,
  busy = false,
  onToggle,
}: {
  pers: PersonalizationStatus;
  busy?: boolean;
  onToggle: (enabled: boolean) => Promise<void> | void;
}) {
  return (
    <div className="set">
      <div>
        <b>Share correction examples</b>
        <small>
          {pers.hipaaMode
            ? pers.disclosureHipaaDisabled
            : `${pers.disclosureCloudExamples} ${pers.disclosureDeviceConsent}`}
        </small>
      </div>
      <Switch.Root
        className="sw"
        checked={pers.cloudExamplesEnabled}
        disabled={pers.hipaaMode || busy}
        onCheckedChange={onToggle}
        aria-label="Share correction examples"
      >
        <Switch.Thumb className="sw-th" />
      </Switch.Root>
    </div>
  );
}

export function PersonalizationResetRow({
  onReset,
}: {
  onReset: () => Promise<void>;
}) {
  const [confirmReset, setConfirmReset] = useState(false);
  const [resetting, setResetting] = useState(false);
  const [resetDone, setResetDone] = useState(false);

  const handleConfirm = async () => {
    setResetting(true);
    try {
      await onReset();
      setConfirmReset(false);
      setResetDone(true);
    } finally {
      setResetting(false);
    }
  };

  return (
    <>
      <div className="set">
        <div>
          <b>Reset learned memory</b>
          <small>Clears learned terms, writing habits, and formatting rules stored on {thisDevice()}.</small>
        </div>
        {confirmReset ? (
          <div className="wr-link-acts">
            <button
              className="btn sm danger"
              type="button"
              disabled={resetting}
              onClick={handleConfirm}
            >
              {resetting ? "Resetting…" : "Confirm Reset"}
            </button>
            <button
              className="btn g sm"
              type="button"
              disabled={resetting}
              onClick={() => setConfirmReset(false)}
            >
              Cancel
            </button>
          </div>
        ) : (
          <button
            className="btn s sm"
            type="button"
            onClick={() => {
              setResetDone(false);
              setConfirmReset(true);
            }}
          >
            Reset…
          </button>
        )}
      </div>
      {resetDone && <small role="status">Personalization memory reset.</small>}
    </>
  );
}

export function PersonalizationPrivacyCard({
  pers,
  busyCloudExamples = false,
  onToggleCloudExamples,
  onReset,
}: {
  pers: PersonalizationStatus | null;
  busyCloudExamples?: boolean;
  onToggleCloudExamples: (enabled: boolean) => Promise<void>;
  onReset: () => Promise<void>;
}) {
  return (
    <div className="set-card" id="personalization">
      <span className="eyebrow">Personalization</span>
      <p className="set-card-desc">
        {localizeCopy(pers?.disclosureLocalMemory ??
          "Learned memory is stored on this Mac. Cloud cleanup can use structured writing preferences without sending raw correction snippets.")}
      </p>
      {pers && (
        <>
          <PersonalizationCloudExamplesRow
            pers={pers}
            busy={busyCloudExamples}
            onToggle={onToggleCloudExamples}
          />
          <PersonalizationResetRow onReset={onReset} />
        </>
      )}
    </div>
  );
}
