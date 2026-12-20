import { useEffect, useRef, useState } from "react";

/** "Reset learned…": asks once, in place, then clears everything learned. */
export function ResetLearned({
  onReset,
  disabled = false,
}: {
  onReset: () => Promise<void>;
  disabled?: boolean;
}) {
  const [step, setStep] = useState<"idle" | "confirm" | "busy">("idle");
  const first = useRef<HTMLButtonElement>(null);
  const moved = useRef(false);

  // The button just pressed is gone, so focus its replacement: Cancel, then "Reset learned…".
  useEffect(() => {
    if (moved.current) first.current?.focus();
  }, [step]);

  const go = (next: "idle" | "confirm") => {
    moved.current = true;
    setStep(next);
  };
  const confirm = async () => {
    if (disabled || step === "busy") return;
    setStep("busy");
    try {
      await onReset();
    } finally {
      go("idle");
    }
  };

  if (step === "idle") {
    return (
      <div className="vocab-reset">
        <button ref={first} className="btn g sm" type="button" disabled={disabled} onClick={() => go("confirm")}>Reset learned…</button>
      </div>
    );
  }
  return (
    <div className="vocab-reset" role="group" aria-label="Reset learned">
      <span className="vocab-reset-q">Clear learned edits, formatting rules and edit history? Entries in Your words stay.</span>
      <button ref={first} className="btn g sm" type="button" disabled={step === "busy"} onClick={() => go("idle")}>Cancel</button>
      <button className="btn danger sm" type="button" disabled={disabled || step === "busy"} onClick={() => void confirm()}>
        {step === "busy" ? "Resetting…" : "Confirm reset"}
      </button>
    </div>
  );
}
