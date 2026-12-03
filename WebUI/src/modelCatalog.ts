// When each local speech model's on-device (CoreML) build was published, by
// model id. Dates are the creation date of the model's FluidInference repo on
// Hugging Face, which is when it became usable on a Mac. Meeting backends that
// reuse a dictation model's weights share its date.
//
// Add a line here when a model is added to ModelRegistry or MeetingBackendKind;
// a model without a date sorts last and shows "—".

const RELEASED: Record<string, string> = {
  // Dictation (ModelRegistry ids)
  "parakeet-tdt-0.6b-v3": "2025-08-17",
  "nemotron-streaming-en-1120": "2026-01-12",
  "qwen3-asr-0.6b": "2026-01-30",
  "cohere-transcribe-q8": "2026-04-03",
  "parakeet-unified-en-1120": "2026-06-12",
  "parakeet-ultra-0.6b": "2026-09-24",
  "bark-3.0-clean": "2026-10-21",
  "nemotron-3.5-transcribe-lite": "2026-10-28",
  "nemotron-unified-multilingual-int8": "2026-10-28",
  // Meetings (MeetingBackendKind raw values)
  parakeet: "2025-08-17",
  parakeetUltra: "2026-09-24",
  nemotron35Lite: "2026-10-28",
  qwen3: "2026-01-30",
  cohere: "2026-04-03",
};

/** ISO date the model was released on this Mac, or null when unknown. */
export function releasedOn(id: string): string | null {
  return RELEASED[id] ?? null;
}

const MONTHS = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];

/** "2026-10-28" → "Oct 2026". */
export function formatReleased(iso: string | null): string {
  if (!iso) return "—";
  const [y, m] = iso.split("-");
  const month = MONTHS[Number(m) - 1];
  return month ? `${month} ${y}` : y;
}

/** Newest first; models without a date go last, in their original order. */
export function byNewest<M extends { id: string }>(models: M[]): M[] {
  return models
    .map((m, i) => ({ m, i, d: releasedOn(m.id) ?? "" }))
    .sort((a, b) => (a.d === b.d ? a.i - b.i : a.d < b.d ? 1 : -1))
    .map((x) => x.m);
}

// Which dictation model's weights each meeting backend runs on
// (MeetingBackendKind.sharedDictationModelID in Swift). One download covers both.
const SHARED_WEIGHTS: Record<string, string> = {
  parakeet: "parakeet-tdt-0.6b-v3",
  parakeetUltra: "parakeet-ultra-0.6b",
  nemotron35Lite: "nemotron-3.5-transcribe-lite",
  qwen3: "qwen3-asr-0.6b",
  cohere: "cohere-transcribe-q8",
};

/** The dictation model id whose weights a meeting backend uses, or null. */
export function sharedWeightsOf(meetingId: string): string | null {
  return SHARED_WEIGHTS[meetingId] ?? null;
}
