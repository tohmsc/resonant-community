import { useEffect, useMemo, useState } from "react";
import { call, type MeetingScreenScene, type ScreenSceneKind } from "../bridge";
import { Icons } from "./Icons";

function stamp(totalSeconds: number): string {
  const s = Math.max(0, Math.floor(totalSeconds));
  const h = Math.floor(s / 3600);
  const m = Math.floor((s % 3600) / 60);
  const sec = s % 60;
  return h > 0
    ? `${h}:${String(m).padStart(2, "0")}:${String(sec).padStart(2, "0")}`
    : `${m}:${String(sec).padStart(2, "0")}`;
}

export interface CorrelatedTranscriptTurn {
  speaker: string;
  seconds: number;
  text: string;
}

interface Props {
  meetingId: string;
  scenes: MeetingScreenScene[];
  turns: CorrelatedTranscriptTurn[];
  focusedSceneId?: string | null;
  onJumpToTranscript?: (seconds: number) => void;
  onCaptureNow?: () => void;
  canCaptureNow?: boolean;
  capturing?: boolean;
}

type KindFilter = "all" | "slides" | "code" | "diagrams" | "dashboards" | "docs";

const KIND_FILTERS: { id: KindFilter; label: string }[] = [
  { id: "all", label: "All" },
  { id: "slides", label: "Slides" },
  { id: "code", label: "Code" },
  { id: "diagrams", label: "Diagrams" },
  { id: "dashboards", label: "Dashboards" },
  { id: "docs", label: "Docs" },
];

const KIND_LABELS: Record<ScreenSceneKind, string> = {
  slide: "Slide",
  code: "Code",
  document: "Document",
  spreadsheet: "Spreadsheet",
  diagram: "Diagram",
  dashboard: "Dashboard",
  browser: "Browser",
  terminal: "Terminal",
  screen: "Screen",
};

const FILTER_KINDS: Record<Exclude<KindFilter, "all">, readonly ScreenSceneKind[]> = {
  slides: ["slide"],
  code: ["code", "terminal"],
  diagrams: ["diagram"],
  dashboards: ["dashboard", "spreadsheet"],
  docs: ["document", "browser", "screen"],
};

function matchesFilter(kind: ScreenSceneKind, filter: KindFilter): boolean {
  return filter === "all" || FILTER_KINDS[filter].includes(kind);
}

function sceneMatchesQuery(scene: MeetingScreenScene, q: string): boolean {
  if (!q) return true;
  const hay = [
    scene.title,
    scene.ocrText,
    scene.visualSummary ?? "",
    scene.presenter ?? "",
    scene.keyPoints.join(" "),
    scene.entities.urls.join(" "),
    scene.entities.filesAndTickets.join(" "),
    scene.entities.metrics.join(" "),
    scene.entities.terms.join(" "),
  ]
    .join("\n")
    .toLowerCase();
  return hay.includes(q);
}

function findNearbyTurn(
  scene: MeetingScreenScene,
  turns: CorrelatedTranscriptTurn[]
): CorrelatedTranscriptTurn | null {
  if (turns.length === 0) return null;
  const start = scene.startedAtSeconds;
  const end = Math.max(scene.endedAtSeconds, start + 15);
  const inside = turns.find((t) => t.seconds >= start - 8 && t.seconds <= end + 8);
  if (inside) return inside;
  let best = turns[0];
  let bestDist = Math.abs(turns[0].seconds - start);
  for (const t of turns) {
    const d = Math.abs(t.seconds - start);
    if (d < bestDist) {
      bestDist = d;
      best = t;
    }
  }
  return bestDist <= 60 ? best : null;
}

function formatDwell(seconds: number): string {
  const rounded = Math.max(0, Math.round(seconds));
  if (rounded < 60) return `${rounded}s`;
  const mins = Math.floor(rounded / 60);
  const rem = rounded % 60;
  return rem === 0 ? `${mins}m` : `${mins}m ${rem}s`;
}

function SceneThumbnail({
  meetingId,
  scene,
  onOpenLightbox,
}: {
  meetingId: string;
  scene: MeetingScreenScene;
  onOpenLightbox: (src: string, scene: MeetingScreenScene) => void;
}) {
  const [dataUrl, setDataUrl] = useState<string | null>(null);
  const [loaded, setLoaded] = useState(false);

  useEffect(() => {
    if (!scene.hasThumbnail) return;
    let cancelled = false;
    call("meetings.screenImage", { meetingId, sceneId: scene.id }).then(
      (res) => {
        if (!cancelled) {
          setDataUrl(res.dataUrl);
          setLoaded(true);
        }
      },
      () => {
        if (!cancelled) {
          setLoaded(true);
        }
      }
    );
    return () => {
      cancelled = true;
    };
  }, [meetingId, scene.id, scene.hasThumbnail]);

  if (!scene.hasThumbnail) return null;
  if (!loaded) {
    return <div className="md-sc-thumb md-sc-thumb-loading" aria-label="Loading screen frame" />;
  }
  if (!dataUrl) return null;

  return (
    <button
      type="button"
      className="md-sc-thumb-btn"
      onClick={() => onOpenLightbox(dataUrl, scene)}
      data-tip="Expand captured frame"
      aria-label={`Expand ${scene.title} thumbnail`}
    >
      <img className="md-sc-thumb" src={dataUrl} alt={scene.title} loading="lazy" />
    </button>
  );
}

interface CardProps {
  meetingId: string;
  scene: MeetingScreenScene;
  nearby: CorrelatedTranscriptTurn | null;
  focused: boolean;
  ocrOpen: boolean;
  copied: boolean;
  onJumpToTranscript?: (seconds: number) => void;
  onOpenLightbox: (src: string, scene: MeetingScreenScene) => void;
  onToggleOcr: () => void;
  onCopyOcr: () => void;
}

function SceneCardHeader({
  scene,
  hasTurns,
  onJumpToTranscript,
}: {
  scene: MeetingScreenScene;
  hasTurns: boolean;
  onJumpToTranscript?: (seconds: number) => void;
}) {
  const updatesText = scene.frameCount > 1 ? ` · ${scene.frameCount} updates` : "";
  return (
    <div className="md-sc-head">
      <div className="md-sc-meta">
        {hasTurns && onJumpToTranscript ? (
          <button
            type="button"
            className="md-ts md-stamp"
            onClick={() => onJumpToTranscript(scene.startedAtSeconds)}
            data-tip="Jump to transcript"
            aria-label={`${stamp(scene.startedAtSeconds)}, jump to transcript`}
          >
            {stamp(scene.startedAtSeconds)}
          </button>
        ) : (
          <span className="md-ts md-stamp">{stamp(scene.startedAtSeconds)}</span>
        )}
        <span className="md-sc-kind">{KIND_LABELS[scene.kind]}</span>
        {scene.presenter && <span className="md-sc-presenter">{scene.presenter}</span>}
        <span className="md-sc-dwell">
          {formatDwell(scene.dwellSeconds)}
          {updatesText}
        </span>
      </div>
      <h3 className="md-sc-title">{scene.title}</h3>
    </div>
  );
}

function SceneOcrBox({
  ocrText,
  ocrOpen,
  copied,
  onToggleOcr,
  onCopyOcr,
}: {
  ocrText: string;
  ocrOpen: boolean;
  copied: boolean;
  onToggleOcr: () => void;
  onCopyOcr: () => void;
}) {
  if (ocrText.trim().length === 0) return null;
  return (
    <div className="md-sc-ocr-box">
      <div className="md-sc-ocr-bar">
        <button type="button" className="md-sc-ocr-toggle" onClick={onToggleOcr}>
          {ocrOpen ? Icons.chevDown() : Icons.chev()}
          <span>{ocrOpen ? "Hide captured text" : "View captured text"}</span>
        </button>
        <button type="button" className="md-sc-copy-btn" onClick={onCopyOcr} data-tip="Copy OCR text">
          {Icons.copy()}
          <span>{copied ? "Copied" : "Copy"}</span>
        </button>
      </div>
      {ocrOpen && <pre className="md-sc-ocr-pre">{ocrText}</pre>}
    </div>
  );
}

function SceneCard({
  meetingId,
  scene,
  nearby,
  focused,
  ocrOpen,
  copied,
  onJumpToTranscript,
  onOpenLightbox,
  onToggleOcr,
  onCopyOcr,
}: CardProps) {
  const chips = [
    ...scene.entities.filesAndTickets,
    ...scene.entities.metrics,
    ...scene.entities.urls,
  ];
  return (
    <article className={`md-sc-card${focused ? " focused" : ""}`}>
      <SceneCardHeader scene={scene} hasTurns={Boolean(onJumpToTranscript)} onJumpToTranscript={onJumpToTranscript} />
      <SceneThumbnail meetingId={meetingId} scene={scene} onOpenLightbox={onOpenLightbox} />
      {scene.visualSummary && <p className="md-sc-vis">{scene.visualSummary}</p>}
      {scene.keyPoints.length > 0 && (
        <ul className="md-sc-points">
          {scene.keyPoints.map((pt, idx) => (
            <li key={idx}>{pt}</li>
          ))}
        </ul>
      )}
      {chips.length > 0 && (
        <div className="md-sc-chips" aria-label="Extracted entities">
          {chips.map((chip, idx) => (
            <span key={idx} className="md-sc-chip">{chip}</span>
          ))}
        </div>
      )}
      {nearby && (
        <div className="md-sc-quote">
          <span className="md-sc-quote-who">
            {nearby.speaker} ({stamp(nearby.seconds)}):
          </span>{" "}
          <span className="md-sc-quote-txt">{nearby.text}</span>
        </div>
      )}
      <SceneOcrBox
        ocrText={scene.ocrText}
        ocrOpen={ocrOpen}
        copied={copied}
        onToggleOcr={onToggleOcr}
        onCopyOcr={onCopyOcr}
      />
    </article>
  );
}

function SceneLightbox({
  lightbox,
  onClose,
}: {
  lightbox: { src: string; scene: MeetingScreenScene };
  onClose: () => void;
}) {
  return (
    <div
      className="md-sc-lightbox"
      role="dialog"
      aria-modal="true"
      aria-label={lightbox.scene.title}
      onClick={onClose}
    >
      <div className="md-sc-lightbox-inner" onClick={(e) => e.stopPropagation()}>
        <div className="md-sc-lightbox-head">
          <div>
            <strong>{lightbox.scene.title}</strong>
            <span className="md-muted">
              {" "}· {stamp(lightbox.scene.startedAtSeconds)}
              {lightbox.scene.presenter ? ` · ${lightbox.scene.presenter}` : ""}
            </span>
          </div>
          <button
            type="button"
            className="btn-ico"
            onClick={onClose}
            aria-label="Close image preview"
            data-tip="Close"
          >
            {Icons.x()}
          </button>
        </div>
        <img className="md-sc-lightbox-img" src={lightbox.src} alt={lightbox.scene.title} />
      </div>
    </div>
  );
}

export function MeetingScreenTimeline({
  meetingId,
  scenes,
  turns,
  focusedSceneId,
  onJumpToTranscript,
  onCaptureNow,
  canCaptureNow,
  capturing,
}: Props) {
  const [filter, setFilter] = useState<KindFilter>("all");
  const [search, setSearch] = useState("");
  const [expandedOcr, setExpandedOcr] = useState<Record<string, boolean>>({});
  const [copiedId, setCopiedId] = useState<string | null>(null);
  const [lightbox, setLightbox] = useState<{ src: string; scene: MeetingScreenScene } | null>(null);

  const normalizedQuery = search.trim().toLowerCase();
  const visibleScenes = useMemo(
    () => scenes.filter((s) => matchesFilter(s.kind, filter) && sceneMatchesQuery(s, normalizedQuery)),
    [scenes, filter, normalizedQuery]
  );

  const handleCopyOcr = (scene: MeetingScreenScene) => {
    const text = scene.ocrText.trim();
    if (!text || typeof navigator === "undefined") return;
    navigator.clipboard.writeText(text).then(
      () => {
        setCopiedId(scene.id);
        setTimeout(() => setCopiedId((prev) => (prev === scene.id ? null : prev)), 1600);
      },
      () => undefined
    );
  };

  useEffect(() => {
    if (!lightbox) return;
    const onKey = (e: KeyboardEvent) => {
      if (e.key === "Escape") setLightbox(null);
    };
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [lightbox]);

  if (scenes.length === 0) {
    return (
      <div className="md-sc-empty">
        <div className="md-sc-empty-ico">{Icons.indicator()}</div>
        <h3>No shared screens captured yet</h3>
        <p className="md-muted">
          Enable Screen Context in Settings › Meetings to automatically extract slides, diagrams, code, links, and metrics whenever someone presents.
        </p>
        {canCaptureNow && onCaptureNow && (
          <button type="button" className="btn btn-quiet" onClick={onCaptureNow} disabled={capturing}>
            {capturing ? "Capturing..." : "Capture screen now"}
          </button>
        )}
      </div>
    );
  }

  return (
    <div className="md-sc-wrap">
      <div className="md-sc-toolbar">
        <div className="md-sc-filters" role="group" aria-label="Filter shared screens">
          {KIND_FILTERS.map((f) => (
            <button
              key={f.id}
              type="button"
              className={`md-sc-pill${filter === f.id ? " active" : ""}`}
              onClick={() => setFilter(f.id)}
            >
              {f.label}
            </button>
          ))}
        </div>
        <div className="md-sc-tools">
          <div className="md-sc-search">
            {Icons.search()}
            <input
              type="search"
              placeholder="Search slides, code, links, metrics..."
              value={search}
              onChange={(e) => setSearch(e.currentTarget.value)}
              aria-label="Search shared screen scenes"
            />
          </div>
          {canCaptureNow && onCaptureNow && (
            <button
              type="button"
              className="btn btn-quiet md-sc-cap-btn"
              onClick={onCaptureNow}
              disabled={capturing}
              data-tip="Capture current call window"
            >
              {Icons.indicator()}
              <span>{capturing ? "Capturing..." : "Capture screen"}</span>
            </button>
          )}
        </div>
      </div>

      {visibleScenes.length === 0 ? (
        <p className="md-muted md-sc-no-match">No captured screen scenes match this filter.</p>
      ) : (
        <div className="md-sc-list">
          {visibleScenes.map((scene) => (
            <SceneCard
              key={scene.id}
              meetingId={meetingId}
              scene={scene}
              nearby={findNearbyTurn(scene, turns)}
              focused={focusedSceneId === scene.id}
              ocrOpen={Boolean(expandedOcr[scene.id])}
              copied={copiedId === scene.id}
              onJumpToTranscript={turns.length > 0 ? onJumpToTranscript : undefined}
              onOpenLightbox={(src, target) => setLightbox({ src, scene: target })}
              onToggleOcr={() => setExpandedOcr((prev) => ({ ...prev, [scene.id]: !prev[scene.id] }))}
              onCopyOcr={() => handleCopyOcr(scene)}
            />
          ))}
        </div>
      )}

      {lightbox && <SceneLightbox lightbox={lightbox} onClose={() => setLightbox(null)} />}
    </div>
  );
}
