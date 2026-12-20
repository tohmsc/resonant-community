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
  "cohere-transcribe-2-nano-q8": "2026-12-07",
  "cohere-transcribe-2-q8": "2026-12-07",
  "cohere-transcribe-2-nano-ane": "2026-12-08",
  // Meetings (MeetingBackendKind raw values)
  parakeet: "2025-08-17",
  parakeetUltra: "2026-09-24",
  nemotron35Lite: "2026-10-28",
  qwen3: "2026-01-30",
  cohere: "2026-04-03",
  cohere2Nano: "2026-12-07",
  cohere2NanoANE: "2026-12-08",
  cohere2: "2026-12-07",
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
  cohere2Nano: "cohere-transcribe-2-nano-q8",
  cohere2NanoANE: "cohere-transcribe-2-nano-ane",
  cohere2: "cohere-transcribe-2-q8",
};

/** The dictation model id whose weights a meeting backend uses, or null. */
export function sharedWeightsOf(meetingId: string): string | null {
  return SHARED_WEIGHTS[meetingId] ?? null;
}

export type SpeechBackend = "parakeet" | "nemotron" | "qwen3" | "cohere" | "bark";

const SPEECH_BACKENDS: Record<string, SpeechBackend> = {
  "parakeet-tdt-0.6b-v3": "parakeet",
  "parakeet-unified-en-1120": "parakeet",
  "parakeet-ultra-0.6b": "parakeet",
  "nemotron-streaming-en-1120": "nemotron",
  "nemotron-3.5-transcribe-lite": "nemotron",
  "nemotron-unified-multilingual-int8": "nemotron",
  "qwen3-asr-0.6b": "qwen3",
  "cohere-transcribe-q8": "cohere",
  "cohere-transcribe-2-nano-q8": "cohere",
  "cohere-transcribe-2-nano-ane": "cohere",
  "cohere-transcribe-2-q8": "cohere",
  "bark-3.0-clean": "bark",
  parakeet: "parakeet",
  parakeetUltra: "parakeet",
  nemotron35Lite: "nemotron",
  qwen3: "qwen3",
  cohere: "cohere",
  cohere2Nano: "cohere",
  cohere2NanoANE: "cohere",
  cohere2: "cohere",
};

const MEETING_BACKEND_BY_WEIGHTS: Record<string, string> = Object.fromEntries(
  Object.entries(SHARED_WEIGHTS).map(([meetingId, weightsId]) => [weightsId, meetingId]),
);

/** The meeting backend id that shares `dictationId`'s weights, or null. */
export function meetingBackendOf(dictationId: string): string | null {
  return MEETING_BACKEND_BY_WEIGHTS[dictationId] ?? null;
}

/** The typed engine backend for a catalog dictation or meeting id, or null if unknown. */
export function speechBackendOf(modelId: string): SpeechBackend | null {
  return SPEECH_BACKENDS[modelId] ?? null;
}

/** "~600 MB", "1,300 MB", "~1.3 GB", "1,3 GB" → megabytes (0 when unsized). */
export function parseSizeLabelMB(label: string): number {
  const m = /([\d.,]+)\s*(MB|GB)\b/i.exec(label);
  if (!m) return 0;
  let num = m[1];
  if (/^\d{1,3}(?:,\d{3})+(?:\.\d+)?$/.test(num)) {
    num = num.replace(/,/g, "");
  } else {
    num = num.replace(",", ".");
  }
  const n = Number.parseFloat(num);
  if (!Number.isFinite(n) || n <= 0) return 0;
  return /gb/i.test(m[2]) ? Math.round(n * 1000) : Math.round(n);
}

export interface DownloadSlotInput {
  id: string;
  sizeLabel: string;
  isDownloaded: boolean;
}

/** Combined MB still to download across dictation + meeting, deduplicating shared weights. */
export function combinedDownloadMB(
  dictation: DownloadSlotInput | null,
  meeting: DownloadSlotInput | null,
): number {
  const dictMB = dictation && !dictation.isDownloaded ? parseSizeLabelMB(dictation.sizeLabel) : 0;
  const meetMB = meeting && !meeting.isDownloaded ? parseSizeLabelMB(meeting.sizeLabel) : 0;
  const shares = Boolean(dictation && meeting && sharedWeightsOf(meeting.id) === dictation.id);
  if (!shares) return dictMB + meetMB;
  if (dictation!.isDownloaded || meeting!.isDownloaded) return 0;
  return Math.max(dictMB, meetMB);
}
