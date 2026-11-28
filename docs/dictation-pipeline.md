# Dictation pipeline

Hold and toggle are gesture policies over the same pipeline. Hold starts on
press and ends on release. Toggle prepares the microphone on press, accepts
the first tap on release, and ends on the second accepted tap. Existing
chord, bounce, release-confirmation, and release-during-start protections
remain in HotkeyManager. Physical stop timestamps survive the startup wait.

## Ownership and recovery

`DictationSession` owns an attempt ID, monotonic timing, phase transitions,
and a once-only claim for result processing. AppState connects its lifecycle
to the existing capture/finalization retirement barriers. Terminal sessions
cannot publish new partials or reopen delivery. DictationManager pins the
selected model and language for the capture.

The recording remains the recovery authority. Saving the requested audio,
history row, and activity event still precedes clearing its recovery marker.
Independent archive/activity mirrors overlap, but remain owned by the
finalizer so Clear Workspace can join them. No detached write may recreate
deleted history. `dictation_ready` measures this handoff separately from paste.

## Audio and recognition

One AVCaptureSession with one output, a canonical 16 kHz PCM tap, supplies
everything. `DictationCaptureSink` writes the recording file from that tap,
starting with the audio kept since the hotkey press; the same buffers feed the
optional batch preview and native streaming. There is no file output, second
microphone or audio engine, and starting a recording never reconfigures the
session. With Instant-on the session keeps delivering between captures, so the
first buffer after a press is already flowing. A capture that stops receiving
buffers has its session rebuilt and continues in the same file.

Batch models keep their final complete-recording decode. Their optional preview
starts after approximately one second of audio and processes at most six
seconds per update. The interval is at least two seconds and expands to keep
decoder duty cycle around 10%. Critical system load still disables preview.

Nemotron Streaming (Beta) is an explicit English model choice on Apple Silicon.
It uses FluidAudio's 1120 ms Core ML tier, persistent encoder/decoder state,
and CPU/Neural Engine execution. It does not replace Parakeet, Qwen, or Cohere.
Cloud cleanup, local dictionary repairs, and segment recovery remain applicable;
Parakeet-specific CTC vocabulary boosting is not provided by this backend.

`DictationStreamingAudioBuffer` bounds pending audio to four seconds and keeps
a half-second unprocessed tail. Overflow invalidates streaming rather than
dropping words. The recorder continues writing the complete clip.

Before streamed output can become final, SHA-256 of its decoded PCM prefix
must exactly match the same prefix of the finalized recording. This detects
missing buffers, pre-roll offsets, routing changes, and different sample
conversion. Only the file's remaining suffix is then decoded. Short clips
requiring padding and clips requiring attenuation retain batch preparation.
Long recordings validate/read canonical PCM in bounded chunks. Any mismatch,
overflow, or stream failure resets the decoder and falls back to the complete
recording. Stream outcomes are included in latency telemetry.

Decoder leases survive cancellation until non-cooperative inference retires.
Generation checks keep late callbacks and finalization from mutating a newer
capture. A slow stream must never cause two decoders to mutate the same state.

## Finishing and insertion

Settings > Writing > Polish > Finishing speed controls the
combined optional cloud cleanup/repair budget:

| Mode | Combined budget |
| --- | --- |
| Fast | 1.5 seconds |
| Balanced (default) | 8 seconds |
| Thorough | 12 seconds |

The deadline spans retries and repair and releases cancellation promptly.
Cleanup timeout returns local words; repair timeout keeps the already accepted
cleanup candidate. Late cloud results have no delivery authority.
Instant-on microphone remains independent of recognition/cleanup quality.
Explicit selection transformations retain their separate failure semantics.

Paste checks app readiness and exact insertion immediately, then makes at most
three additional checks within the existing settle budget. An unchanged field
cannot trigger fallback early. Changed/unreadable fields and posted keyboard
events are recorded as unverified rather than claimed as exact evidence.
After Cmd+V posts, no automatic second insertion is made. Existing clipboard
ownership and restoration protections remain intact.

## Measurement

The existing latency event includes gesture, a random attempt ID, first audio,
first partial, stop-to-final-text, stop-to-delivery, quality repair duration,
stream reuse/fallback, and delivery evidence. It contains no audio, transcript,
window title, URL, or selected text. Ready-for-next-capture is a separate event
after persistence and any required cancellation retirement.

Run `swift test` for regressions. The real Core ML benchmark is opt-in:

```sh
say -o .context/pipeline-performance/benchmark-speech.aiff \
  'The meeting starts at ten tomorrow morning. Please send the updated report to Sarah before lunch. We need three examples, two screenshots, and a clear explanation of the next steps.'
RESONANT_PIPELINE_BENCHMARK_AUDIO="$PWD/.context/pipeline-performance/benchmark-speech.aiff" \
RESONANT_PIPELINE_BENCHMARK_REPORT="$PWD/.context/pipeline-performance/benchmark.json" \
swift test --filter DictationPipelineBenchmarkTests
```

This downloads the Nemotron assets if missing, streams generated audio at real
time, compares three final transcripts against full decoding of identical audio,
and reports stop latency, first partial, CPU time, and process peak resident
memory. It does not record the microphone or inspect personal recordings.

Before changing the default model, measure first/last-word accuracy, names,
numbers, punctuation, mixed languages, energy, and p50/p95 latency on real
microphones. Cover hold/toggle, cold/warm starts, USB/Bluetooth routing, wake,
thermal pressure, app switches, Escape, and rapid follow-up dictations. A replay
benchmark proves decoder behavior, not microphone completeness or visible paste.

FluidAudio is pinned by Package.resolved to 0.17.5. This update includes the
iterative vocabulary-alignment fix; only the FluidAudio pin changed from the
workspace's 0.17.4 baseline. Multilingual Nemotron asset distribution and Apple
SpeechAnalyzer remain separate evaluation candidates, not automatic fallbacks.
