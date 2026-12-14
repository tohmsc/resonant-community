use std::collections::HashSet;

use base64::Engine as _;
use image::codecs::png::PngEncoder;
use image::imageops::FilterType;
use image::{ColorType, ImageEncoder, RgbaImage};
use serde::{Deserialize, Serialize};
use uuid::Uuid;

use crate::meetings::detector::{detect_running_meeting, matches_tracked_process_exe};
use crate::meetings::synthesizer::{format_citation, MeetingTranscriptLine};
use crate::meetings::truncate_clean;
use crate::text_processing::{ContextEntity, ContextEntityKind, ContextPacket};

pub const MAX_SCENES_PER_MEETING: usize = 60;
const MAX_OCR_TEXT_CHARS: usize = 4_500;
const SCENE_CHANGE_THRESHOLD: f64 = 0.085;
const SCENE_SETTLE_DELTA_MAX: f64 = 0.045;
const SCROLL_COALESCE_JACCARD_MIN: f64 = 0.78;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ScreenSceneKind {
    Slide,
    Code,
    Document,
    Spreadsheet,
    Diagram,
    Dashboard,
    Browser,
    Terminal,
    Screen,
}

impl ScreenSceneKind {
    pub fn from_wire(raw: &str) -> Self {
        match raw.trim().to_ascii_lowercase().as_str() {
            "slide" | "slides" | "presentation" => Self::Slide,
            "code" | "editor" | "ide" => Self::Code,
            "document" | "doc" | "notes" => Self::Document,
            "spreadsheet" | "sheet" | "table" => Self::Spreadsheet,
            "diagram" | "chart" | "architecture" | "whiteboard" | "design" => Self::Diagram,
            "dashboard" | "metrics" | "analytics" => Self::Dashboard,
            "browser" | "web" => Self::Browser,
            "terminal" | "console" | "cli" => Self::Terminal,
            _ => Self::Screen,
        }
    }

    pub fn display_label(self) -> &'static str {
        match self {
            Self::Slide => "Slide",
            Self::Code => "Code",
            Self::Document => "Document",
            Self::Spreadsheet => "Spreadsheet",
            Self::Diagram => "Diagram",
            Self::Dashboard => "Dashboard",
            Self::Browser => "Browser",
            Self::Terminal => "Terminal",
            Self::Screen => "Screen",
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ScreenCaptureSource {
    RemoteShare,
    LocalShare,
    WindowCapture,
    Manual,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ScreenContextMode {
    RemoteOnly,
    AutoShare,
    CallWindow,
    Manual,
}

impl ScreenContextMode {
    pub fn from_wire(raw: &str) -> Self {
        match raw.trim() {
            "remote_only" => Self::RemoteOnly,
            "call_window" => Self::CallWindow,
            "manual" => Self::Manual,
            _ => Self::AutoShare,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ScreenContextVisualAIMode {
    Off,
    Diagrams,
    All,
}

impl ScreenContextVisualAIMode {
    pub fn from_wire(raw: &str) -> Self {
        match raw.trim() {
            "off" => Self::Off,
            "all" => Self::All,
            _ => Self::Diagrams,
        }
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct ScreenSceneEntities {
    pub urls: Vec<String>,
    pub files_and_tickets: Vec<String>,
    pub metrics: Vec<String>,
    pub terms: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MeetingScreenScene {
    pub id: String,
    pub started_at_seconds: f64,
    pub ended_at_seconds: f64,
    pub dwell_seconds: f64,
    pub presenter: Option<String>,
    pub capture_source: ScreenCaptureSource,
    pub app_name: Option<String>,
    pub kind: ScreenSceneKind,
    pub title: String,
    pub ocr_text: String,
    pub visual_summary: Option<String>,
    #[serde(default)]
    pub key_points: Vec<String>,
    #[serde(default)]
    pub entities: ScreenSceneEntities,
    pub change_score: f64,
    pub frame_count: u32,
    pub has_thumbnail: bool,
}

impl MeetingScreenScene {
    pub fn to_live_preview(&self) -> LiveScreenScenePreview {
        let summary = self
            .visual_summary
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(|s| truncate_clean(s, 140))
            .or_else(|| {
                self.key_points
                    .first()
                    .map(|s| truncate_clean(s, 140))
            })
            .or_else(|| {
                let first = self.ocr_text.lines().next().unwrap_or("").trim();
                if first.is_empty() {
                    None
                } else {
                    Some(truncate_clean(first, 140))
                }
            });
        LiveScreenScenePreview {
            id: self.id.clone(),
            title: self.title.clone(),
            kind: self.kind,
            presenter: self.presenter.clone(),
            started_at_seconds: self.started_at_seconds,
            summary,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LiveScreenScenePreview {
    pub id: String,
    pub title: String,
    pub kind: ScreenSceneKind,
    pub presenter: Option<String>,
    pub started_at_seconds: f64,
    pub summary: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ScreenShareCue {
    pub is_sharing: bool,
    pub presenter: Option<String>,
    pub is_local_share: bool,
    pub app_name: String,
}

#[derive(Debug, Clone, PartialEq)]
pub struct OcrTextLine {
    pub text: String,
    pub x_norm: f64,
    pub y_norm: f64,
    pub height_norm: f64,
}

#[derive(Debug, Clone)]
pub struct CapturedFrame {
    pub width: u32,
    pub height: u32,
    /// Tightly packed top-down RGBA8 bytes (`width * height * 4`).
    pub rgba: Vec<u8>,
}

#[derive(Debug, Clone)]
pub struct FrameFingerprint {
    pub dhash: u64,
    pub block_luma: [f32; 144], // 16 x 9 mean block luminance in 0..=255
    pub visual_complexity: f64,
}

#[derive(Debug, Clone)]
pub struct ScreenFrameAnalysis {
    pub kind: ScreenSceneKind,
    pub title: String,
    pub ocr_text: String,
    pub key_points: Vec<String>,
    pub entities: ScreenSceneEntities,
    pub visual_complexity: f64,
}

// ---------------------------------------------------------------------------
// Share & Presenter Detection
// ---------------------------------------------------------------------------

/// Parses active screen-share state and presenter name from window title & UIA labels.
pub fn parse_share_cue_from_texts(
    app_name: &str,
    window_title: &str,
    ui_texts: &[String],
) -> ScreenShareCue {
    let mut all_texts = Vec::with_capacity(ui_texts.len() + 1);
    if !window_title.trim().is_empty() {
        all_texts.push(window_title.trim().to_string());
    }
    for t in ui_texts {
        let trimmed = t.trim();
        if !trimmed.is_empty() && trimmed.len() <= 140 {
            all_texts.push(trimmed.to_string());
        }
    }

    // Check explicit local sharing phrases first.
    for text in &all_texts {
        let lower = text.to_ascii_lowercase();
        if lower.contains("you are screen sharing")
            || lower.contains("you're screen sharing")
            || lower.contains("you are sharing your screen")
            || lower.contains("you're presenting")
            || lower.contains("you are presenting")
            || lower == "stop sharing"
            || lower == "stop presenting"
        {
            return ScreenShareCue {
                is_sharing: true,
                presenter: Some("You".to_string()),
                is_local_share: true,
                app_name: app_name.to_string(),
            };
        }
    }

    // Check remote presenter patterns.
    for text in &all_texts {
        if let Some(presenter) = extract_presenter_from_cue_text(text) {
            return ScreenShareCue {
                is_sharing: true,
                presenter: Some(presenter),
                is_local_share: false,
                app_name: app_name.to_string(),
            };
        }
    }

    // Check generic window-level share indicators (e.g. "Zoom Sharing").
    let lower_title = window_title.to_ascii_lowercase();
    if lower_title.contains("zoom sharing")
        || lower_title.contains("screen share")
        || lower_title.contains("presenting")
    {
        return ScreenShareCue {
            is_sharing: true,
            presenter: None,
            is_local_share: false,
            app_name: app_name.to_string(),
        };
    }

    ScreenShareCue {
        is_sharing: false,
        presenter: None,
        is_local_share: false,
        app_name: app_name.to_string(),
    }
}

fn extract_presenter_from_cue_text(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() || trimmed.len() > 120 {
        return None;
    }
    let lower = trimmed.to_ascii_lowercase();

    // "You are viewing Alice Chen's screen" / "Viewing Alice Chen's screen"
    for prefix in ["you are viewing ", "viewing "] {
        if let Some(rest_idx) = lower.find(prefix) {
            let after = &trimmed[rest_idx + prefix.len()..];
            let after_lower = after.to_ascii_lowercase();
            for suffix in ["'s screen", "’s screen", "' screen", " screen"] {
                if let Some(end_idx) = after_lower.find(suffix) {
                    return sanitize_presenter_name(&after[..end_idx]);
                }
            }
        }
    }

    // "<Name> is presenting" / "<Name> is sharing their screen" / "<Name> is sharing screen" / "<Name> is sharing"
    for marker in [
        " is presenting",
        " is sharing their screen",
        " is sharing screen",
        " is sharing",
        " is streaming",
    ] {
        if let Some(idx) = lower.find(marker) {
            let candidate = &trimmed[..idx];
            let cand_lower = candidate.to_ascii_lowercase();
            if cand_lower == "someone" || cand_lower == "a participant" {
                return None;
            }
            if let Some(name) = sanitize_presenter_name(candidate) {
                return Some(name);
            }
        }
    }

    // "Presenter: <Name>" / "Shared by <Name>"
    for prefix in ["presenter:", "shared by "] {
        if lower.starts_with(prefix) {
            return sanitize_presenter_name(&trimmed[prefix.len()..]);
        }
    }

    None
}

fn sanitize_presenter_name(raw: &str) -> Option<String> {
    let mut cleaned = raw.trim().trim_matches(|c: char| matches!(c, '"' | '\'' | '-' | '|')).trim();
    for strip_suffix in [" (Host)", " (Co-host)", " (Guest)", " (External)"] {
        if let Some(prefix) = cleaned.strip_suffix(strip_suffix) {
            cleaned = prefix.trim();
        }
    }
    if cleaned.len() < 2 || cleaned.len() > 56 {
        return None;
    }
    let lower = cleaned.to_ascii_lowercase();
    if matches!(
        lower.as_str(),
        "you" | "me" | "screen" | "share" | "presenting" | "zoom" | "teams"
    ) {
        return None;
    }
    if !cleaned.chars().any(|c| c.is_alphabetic()) {
        return None;
    }
    Some(cleaned.to_string())
}

// ---------------------------------------------------------------------------
// Perceptual Scene Hashing & Diffing
// ---------------------------------------------------------------------------

/// Computes a stage ROI inside `(width, height)` excluding conferencing chrome bars.
fn stage_roi_bounds(width: u32, height: u32) -> (u32, u32, u32, u32) {
    if width < 64 || height < 64 {
        return (0, 0, width, height);
    }
    let top = (height as f64 * 0.08) as u32;
    let bottom = (height as f64 * 0.90) as u32;
    let left = (width as f64 * 0.02) as u32;
    let right_pct = if (width as f64 / height as f64) >= 1.45 {
        0.86
    } else {
        0.98
    };
    let right = (width as f64 * right_pct) as u32;
    let roi_w = right.saturating_sub(left).max(16);
    let roi_h = bottom.saturating_sub(top).max(16);
    (left, top, roi_w, roi_h)
}

#[inline]
fn rgba_luma_at(frame: &CapturedFrame, x: u32, y: u32) -> f32 {
    let px = x.min(frame.width.saturating_sub(1)) as usize;
    let py = y.min(frame.height.saturating_sub(1)) as usize;
    let idx = (py * frame.width as usize + px) * 4;
    if idx + 2 >= frame.rgba.len() {
        return 0.0;
    }
    let r = frame.rgba[idx] as f32;
    let g = frame.rgba[idx + 1] as f32;
    let b = frame.rgba[idx + 2] as f32;
    0.299 * r + 0.587 * g + 0.114 * b
}

/// Computes a 64-bit dHash, 16x9 block luminance vector, and edge complexity over the stage ROI.
pub fn compute_frame_fingerprint(frame: &CapturedFrame) -> FrameFingerprint {
    let (rx, ry, rw, rh) = stage_roi_bounds(frame.width, frame.height);

    // 1. 9x8 dHash
    let mut grid = [0.0f32; 9 * 8];
    for gy in 0..8u32 {
        let sy = ry + ((gy * rh) / 8) + (rh / 16).min(rh.saturating_sub(1));
        for gx in 0..9u32 {
            let sx = rx + ((gx * rw) / 9) + (rw / 18).min(rw.saturating_sub(1));
            grid[(gy * 9 + gx) as usize] = rgba_luma_at(frame, sx, sy);
        }
    }
    let mut dhash: u64 = 0;
    let mut bit_idx = 0u32;
    for gy in 0..8usize {
        for gx in 0..8usize {
            let left = grid[gy * 9 + gx];
            let right = grid[gy * 9 + gx + 1];
            if left > right {
                dhash |= 1u64 << bit_idx;
            }
            bit_idx += 1;
        }
    }

    // 2. 16x9 mean block luma (4 subsamples per cell)
    let mut block_luma = [0.0f32; 144];
    for by in 0..9u32 {
        for bx in 0..16u32 {
            let mut sum = 0.0f32;
            for sy_off in [1u32, 3u32] {
                for sx_off in [1u32, 3u32] {
                    let sx = rx + ((bx * 4 + sx_off) * rw) / (16 * 4);
                    let sy = ry + ((by * 4 + sy_off) * rh) / (9 * 4);
                    sum += rgba_luma_at(frame, sx, sy);
                }
            }
            block_luma[(by * 16 + bx) as usize] = sum * 0.25;
        }
    }

    // 3. Visual edge complexity on a 48x27 grid
    let mut edge_hits = 0u32;
    let total_samples = 46u32 * 25u32;
    let mut lum_grid = [0.0f32; 48 * 27];
    for gy in 0..27u32 {
        let sy = ry + ((gy * rh) / 27);
        for gx in 0..48u32 {
            let sx = rx + ((gx * rw) / 48);
            lum_grid[(gy * 48 + gx) as usize] = rgba_luma_at(frame, sx, sy);
        }
    }
    for gy in 1..26usize {
        for gx in 1..47usize {
            let c = lum_grid[gy * 48 + gx];
            let dx = (lum_grid[gy * 48 + gx + 1] - c).abs();
            let dy = (lum_grid[(gy + 1) * 48 + gx] - c).abs();
            if dx + dy > 26.0 {
                edge_hits += 1;
            }
        }
    }
    let visual_complexity = (edge_hits as f64 / total_samples as f64).clamp(0.0, 1.0);

    FrameFingerprint {
        dhash,
        block_luma,
        visual_complexity,
    }
}

pub fn fingerprint_distance(a: &FrameFingerprint, b: &FrameFingerprint) -> f64 {
    let hamming = (a.dhash ^ b.dhash).count_ones() as f64 / 64.0;
    let luma_diff: f64 = a
        .block_luma
        .iter()
        .zip(b.block_luma.iter())
        .map(|(x, y)| ((x - y).abs() as f64) / 255.0)
        .sum::<f64>()
        / 144.0;
    (0.55 * hamming + 0.45 * luma_diff).clamp(0.0, 1.0)
}

pub fn is_frame_blank(frame: &CapturedFrame) -> bool {
    if frame.width < 120 || frame.height < 120 || frame.rgba.len() < 4 {
        return true;
    }
    let mut min_luma = 255.0f32;
    let mut max_luma = 0.0f32;
    for gy in 1..9u32 {
        let sy = (gy * frame.height) / 10;
        for gx in 1..9u32 {
            let sx = (gx * frame.width) / 10;
            let l = rgba_luma_at(frame, sx, sy);
            min_luma = min_luma.min(l);
            max_luma = max_luma.max(l);
        }
    }
    (max_luma - min_luma) < 3.5
}

// ---------------------------------------------------------------------------
// Content Analysis, Chrome Scrubbing, Classification, Entity Extraction
// ---------------------------------------------------------------------------

pub fn scrub_conferencing_chrome(lines: &[OcrTextLine]) -> Vec<OcrTextLine> {
    lines
        .iter()
        .filter(|line| {
            let trimmed = line.text.trim();
            if trimmed.len() < 2 {
                return false;
            }
            let lower = trimmed.to_ascii_lowercase();
            // Reject known meeting-app toolbar / banner labels.
            let chrome_exact = [
                "mute",
                "unmute",
                "start video",
                "stop video",
                "participants",
                "chat",
                "reactions",
                "share screen",
                "stop share",
                "stop sharing",
                "stop presenting",
                "leave",
                "end",
                "security",
                "record",
                "pause",
                "more",
                "view",
                "apps",
                "whiteboards",
                "notes",
                "ai companion",
                "raise hand",
                "captions",
                "show captions",
                "turn on captions",
                "turn off captions",
                "hide self view",
                "meeting details",
                "view options",
                "take control",
                "request control",
                "original sound: off",
                "original sound: on",
            ];
            if chrome_exact.contains(&lower.as_str()) {
                return false;
            }
            if (lower.starts_with("you are viewing ") || lower.starts_with("viewing "))
                && lower.contains("screen")
            {
                return false;
            }
            if lower.contains("is presenting") || lower.contains("sharing your screen") {
                return false;
            }
            // Reject tiny edge toolbar pills in top 5% or bottom 7% if short UI tokens.
            if (line.y_norm < 0.05 || line.y_norm > 0.93)
                && trimmed.split_whitespace().count() <= 3
                && trimmed.len() <= 24
            {
                return false;
            }
            true
        })
        .cloned()
        .collect()
}

pub fn infer_scene_title(lines: &[OcrTextLine], fallback: &str) -> String {
    // Prefer the largest or highest-positioned meaningful line in the top 42% of the stage.
    let mut best: Option<(&OcrTextLine, f64)> = None;
    for line in lines {
        let t = line.text.trim();
        let char_len = t.chars().count();
        if char_len < 4 || char_len > 96 {
            continue;
        }
        if !t.chars().any(|c| c.is_alphabetic()) {
            continue;
        }
        let lower = t.to_ascii_lowercase();
        if lower.starts_with("http://") || lower.starts_with("https://") {
            continue;
        }
        let top_bonus = if line.y_norm <= 0.38 {
            2.0 - line.y_norm
        } else {
            0.6
        };
        let score = line.height_norm * 100.0 + top_bonus;
        if best.is_none_or(|(_, b_score)| score > b_score) {
            best = Some((line, score));
        }
    }

    if let Some((line, _)) = best {
        return truncate_clean(line.text.trim(), 72);
    }
    if let Some(first) = lines.iter().find(|l| l.text.trim().len() >= 3) {
        return truncate_clean(first.text.trim(), 72);
    }
    let clean_fallback = fallback.trim();
    if clean_fallback.is_empty() {
        "Shared Screen".to_string()
    } else {
        truncate_clean(clean_fallback, 72)
    }
}

pub fn classify_scene_kind(
    ocr_text: &str,
    title: &str,
    visual_complexity: f64,
    entities: &ScreenSceneEntities,
) -> ScreenSceneKind {
    let combined = format!("{title}\n{ocr_text}");
    let lower = combined.to_ascii_lowercase();
    let word_count = combined.split_whitespace().count();
    let line_count = ocr_text.lines().filter(|l| !l.trim().is_empty()).count();

    let terminal_hits = [
        "cargo test",
        "npm run",
        "git status",
        "powershell",
        "ps c:\\",
        "bash",
        "zsh",
        "exit code",
        "traceback",
        "error[e",
        "compiling ",
        "listening on ",
        "127.0.0.1:",
    ]
    .iter()
    .filter(|k| lower.contains(*k))
    .count();
    if terminal_hits >= 1
        || ocr_text
            .lines()
            .any(|l| l.trim_start().starts_with("$ ") || l.trim_start().starts_with("> "))
    {
        return ScreenSceneKind::Terminal;
    }

    let code_hits = [
        "fn ",
        "pub fn ",
        "async fn ",
        "func ",
        "function ",
        "const ",
        "import ",
        "export ",
        "struct ",
        "interface ",
        "class ",
        "return ",
        "impl ",
        "=>",
        "::",
    ]
    .iter()
    .filter(|k| lower.contains(*k))
    .count();
    let brace_count = combined.matches('{').count() + combined.matches('}').count();
    if code_hits >= 2 || (code_hits >= 1 && brace_count >= 2) {
        return ScreenSceneKind::Code;
    }

    let sheet_hits = [
        "spreadsheet",
        "excel",
        "google sheets",
        "subtotal",
        "grand total",
        "q1",
        "q2",
        "q3",
        "q4",
    ]
    .iter()
    .filter(|k| lower.contains(*k))
    .count();
    if (sheet_hits >= 2 && entities.metrics.len() >= 2) || entities.metrics.len() >= 5 {
        return ScreenSceneKind::Spreadsheet;
    }

    let dashboard_hits = [
        "dashboard",
        "conversion",
        "latency",
        "throughput",
        "uptime",
        "revenue",
        "arr",
        "mrr",
        "churn",
        "dau",
        "mau",
        "p95",
        "p99",
        "forecast",
    ]
    .iter()
    .filter(|k| lower.contains(*k))
    .count();
    if dashboard_hits >= 2 && (!entities.metrics.is_empty() || word_count < 80) {
        return ScreenSceneKind::Dashboard;
    }

    let diagram_hits = [
        "architecture",
        "flowchart",
        "workflow",
        "pipeline",
        "sequence",
        "gateway",
        "webhook",
        "client",
        "server",
        "database",
        "queue",
        "worker",
        "figma",
        "diagram",
        "-->",
        "->",
    ]
    .iter()
    .filter(|k| lower.contains(*k))
    .count();
    if diagram_hits >= 2 || (visual_complexity >= 0.13 && word_count < 36) {
        return ScreenSceneKind::Diagram;
    }

    if !entities.urls.is_empty() && word_count <= 90 {
        return ScreenSceneKind::Browser;
    }

    if line_count >= 2 && line_count <= 14 && word_count <= 85 {
        return ScreenSceneKind::Slide;
    }

    if word_count > 85 {
        return ScreenSceneKind::Document;
    }

    ScreenSceneKind::Screen
}

pub fn extract_entities(text: &str) -> ScreenSceneEntities {
    let mut urls = Vec::new();
    let mut files_and_tickets = Vec::new();
    let mut metrics = Vec::new();
    let mut terms = Vec::new();

    for raw_tok in text.split_whitespace() {
        let tok = raw_tok.trim_matches(|c: char| matches!(c, '(' | ')' | '[' | ']' | '<' | '>' | '"' | '\'' | ',' | ';'));
        if tok.is_empty() {
            continue;
        }
        let lower = tok.to_ascii_lowercase();

        // URLs
        if lower.starts_with("https://") || lower.starts_with("http://") {
            let clean_url = tok.trim_end_matches(|c: char| matches!(c, '.' | ':' | ',' | ';' | ')'));
            if clean_url.len() > 10 {
                push_unique_capped(&mut urls, clean_url, 10);
            }
            continue;
        }

        let clean = tok.trim_end_matches(|c: char| matches!(c, '.' | ':' | ',' | ';' | ')'));
        if clean.is_empty() {
            continue;
        }

        // Jira / Linear tickets: e.g. ENG-412
        if is_ticket_key(clean) {
            push_unique_capped(&mut files_and_tickets, clean, 12);
            push_unique_capped(&mut terms, clean, 24);
            continue;
        }

        // PR / issue references: #123
        if clean.starts_with('#')
            && clean.len() >= 3
            && clean.len() <= 7
            && clean[1..].chars().all(|c| c.is_ascii_digit())
        {
            push_unique_capped(&mut files_and_tickets, clean, 12);
            push_unique_capped(&mut terms, clean, 24);
            continue;
        }

        // Source / artifact filenames or paths
        if is_file_or_path_token(clean) {
            push_unique_capped(&mut files_and_tickets, clean, 12);
            push_unique_capped(&mut terms, clean, 24);
            continue;
        }

        // Metrics: currency, percentages, latency/rates
        if is_metric_token(clean) {
            push_unique_capped(&mut metrics, clean, 12);
            continue;
        }

        // CamelCase identifiers or ALL-CAPS acronyms for ASR vocabulary biasing
        let word = clean.trim_matches(|c: char| !c.is_alphanumeric() && c != '_');
        if is_notable_term(word) {
            push_unique_capped(&mut terms, word, 24);
        }
    }

    ScreenSceneEntities {
        urls,
        files_and_tickets,
        metrics,
        terms,
    }
}

fn is_ticket_key(tok: &str) -> bool {
    let Some((prefix, num)) = tok.split_once('-') else {
        return false;
    };
    (2..=8).contains(&prefix.len())
        && prefix.chars().all(|c| c.is_ascii_uppercase())
        && (1..=6).contains(&num.len())
        && num.chars().all(|c| c.is_ascii_digit())
}

fn is_file_or_path_token(tok: &str) -> bool {
    if tok.len() < 4 || tok.len() > 80 {
        return false;
    }
    let Some((_, ext)) = tok.rsplit_once('.') else {
        return false;
    };
    matches!(
        ext.to_ascii_lowercase().as_str(),
        "rs" | "swift" | "ts" | "tsx" | "js" | "jsx" | "py" | "go" | "md" | "sql" | "json"
            | "yaml" | "yml" | "csv" | "pdf" | "fig" | "png" | "toml"
    ) && tok
        .chars()
        .all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-' | '/' | '\\'))
}

fn is_metric_token(tok: &str) -> bool {
    let bytes = tok.as_bytes();
    if bytes.is_empty() {
        return false;
    }
    let has_digit = tok.chars().any(|c| c.is_ascii_digit());
    if !has_digit {
        return false;
    }
    if let Some(rest) = tok.strip_prefix(['$', '€', '£']) {
        return rest.chars().next().is_some_and(|c| c.is_ascii_digit());
    }
    if let Some(num) = tok.strip_suffix('%') {
        let stripped = num.trim_start_matches(['+', '-']);
        return !stripped.is_empty() && stripped.chars().all(|c| c.is_ascii_digit() || c == '.');
    }
    for suffix in ["ms", "fps", "GB", "MB", "KB", "x"] {
        if let Some(num) = tok.strip_suffix(suffix) {
            return !num.is_empty() && num.chars().all(|c| c.is_ascii_digit() || c == '.');
        }
    }
    false
}

fn is_notable_term(word: &str) -> bool {
    if word.len() < 2 || word.len() > 40 {
        return false;
    }
    if word.chars().all(|c| c.is_ascii_uppercase()) && (2..=8).contains(&word.len()) {
        return !matches!(
            word,
            "AM" | "PM" | "OK" | "US" | "UK" | "EU" | "OR" | "AND" | "THE" | "FOR" | "NOT"
                | "IS" | "IN" | "TO" | "OF" | "ON" | "AT" | "BY" | "AS" | "WE" | "IT"
        );
    }
    let has_lower = word.chars().any(|c| c.is_ascii_lowercase());
    let upper_count = word.chars().filter(|c| c.is_ascii_uppercase()).count();
    let starts_alpha = word.chars().next().is_some_and(|c| c.is_ascii_alphabetic());
    starts_alpha && has_lower && upper_count >= 2 && word.chars().all(|c| c.is_ascii_alphanumeric())
}

fn push_unique_capped(target: &mut Vec<String>, candidate: &str, cap: usize) {
    let trimmed = candidate.trim();
    if trimmed.is_empty() || target.len() >= cap {
        return;
    }
    if !target.iter().any(|existing| existing.eq_ignore_ascii_case(trimmed)) {
        target.push(trimmed.to_string());
    }
}

pub fn analyze_screen_lines(
    lines: &[OcrTextLine],
    fallback_title: &str,
    visual_complexity: f64,
) -> ScreenFrameAnalysis {
    let scrubbed = scrub_conferencing_chrome(lines);
    let title = infer_scene_title(&scrubbed, fallback_title);
    let mut ocr_text = scrubbed
        .iter()
        .map(|l| l.text.trim())
        .filter(|t| !t.is_empty())
        .collect::<Vec<_>>()
        .join("\n");
    if ocr_text.chars().count() > MAX_OCR_TEXT_CHARS {
        ocr_text = truncate_clean(&ocr_text, MAX_OCR_TEXT_CHARS);
    }
    let entities = extract_entities(&ocr_text);
    let kind = classify_scene_kind(&ocr_text, &title, visual_complexity, &entities);

    let key_points: Vec<String> = scrubbed
        .iter()
        .map(|l| l.text.trim())
        .filter(|t| *t != title.as_str() && t.chars().count() >= 10)
        .take(4)
        .map(|t| truncate_clean(t, 160))
        .collect();

    ScreenFrameAnalysis {
        kind,
        title,
        ocr_text,
        key_points,
        entities,
        visual_complexity,
    }
}

pub fn should_request_visual_ai(
    analysis: &ScreenFrameAnalysis,
    visual_ai_mode: ScreenContextVisualAIMode,
) -> bool {
    match visual_ai_mode {
        ScreenContextVisualAIMode::Off => false,
        ScreenContextVisualAIMode::All => true,
        ScreenContextVisualAIMode::Diagrams => {
            let words = analysis.ocr_text.split_whitespace().count();
            matches!(
                analysis.kind,
                ScreenSceneKind::Diagram | ScreenSceneKind::Dashboard | ScreenSceneKind::Slide
            ) || (analysis.visual_complexity >= 0.13 && words < 45)
        }
    }
}

pub fn parse_vision_ai_response(raw: &str) -> Option<(String, Option<ScreenSceneKind>, Vec<String>)> {
    let trimmed = raw
        .trim()
        .trim_start_matches("```json")
        .trim_start_matches("```JSON")
        .trim_start_matches("```")
        .trim_end_matches("```")
        .trim();

    if let (Some(start), Some(end)) = (trimmed.find('{'), trimmed.rfind('}')) {
        if end > start {
            if let Ok(val) = serde_json::from_str::<serde_json::Value>(&trimmed[start..=end]) {
                let summary = val["visualSummary"]
                    .as_str()
                    .or_else(|| val["summary"].as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(|s| truncate_clean(s, 360));
                let kind = val["kind"].as_str().map(ScreenSceneKind::from_wire);
                let key_points: Vec<String> = val["keyPoints"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .filter_map(|v| v.as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .take(4)
                    .map(|s| truncate_clean(s, 180))
                    .collect();
                if let Some(s) = summary {
                    return Some((s, kind, key_points));
                }
            }
        }
    }

    if !trimmed.is_empty() {
        return Some((truncate_clean(trimmed, 360), None, Vec::new()));
    }
    None
}

// ---------------------------------------------------------------------------
// Stateful Scene Boundary & Scroll-Coalescing Engine
// ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub struct PendingSceneCandidate {
    pub fingerprint: FrameFingerprint,
    pub captured_at_seconds: f64,
    pub cue: ScreenShareCue,
    pub capture_source: ScreenCaptureSource,
    pub window_title: String,
    pub frame: CapturedFrame,
    pub change_score: f64,
}

#[derive(Debug, Clone, Default)]
pub struct ScreenSceneTracker {
    pub scenes: Vec<MeetingScreenScene>,
    last_committed_fp: Option<FrameFingerprint>,
    pending: Option<PendingSceneCandidate>,
}

#[derive(Debug)]
pub enum TrackerStepOutcome {
    UnchangedExtended,
    PendingStabilize,
    ReadyToAnalyze(PendingSceneCandidate),
}

impl ScreenSceneTracker {
    pub fn observe_frame(
        &mut self,
        frame: CapturedFrame,
        offset_seconds: f64,
        cue: ScreenShareCue,
        capture_source: ScreenCaptureSource,
        window_title: String,
        immediate: bool,
    ) -> TrackerStepOutcome {
        let fp = compute_frame_fingerprint(&frame);

        if immediate {
            let change_score = self
                .last_committed_fp
                .as_ref()
                .map(|prev| fingerprint_distance(prev, &fp))
                .unwrap_or(1.0);
            self.pending = None;
            self.last_committed_fp = Some(fp.clone());
            return TrackerStepOutcome::ReadyToAnalyze(PendingSceneCandidate {
                fingerprint: fp,
                captured_at_seconds: offset_seconds.max(0.0),
                cue,
                capture_source,
                window_title,
                frame,
                change_score,
            });
        }

        if let Some(mut pend) = self.pending.take() {
            let settle_delta = fingerprint_distance(&pend.fingerprint, &fp);
            if settle_delta <= SCENE_SETTLE_DELTA_MAX {
                // Visual transition settled on `frame`.
                pend.fingerprint = fp.clone();
                pend.frame = frame;
                self.last_committed_fp = Some(fp);
                return TrackerStepOutcome::ReadyToAnalyze(pend);
            }
            // Still scrolling/animating: replace pending with latest frame.
            let base_change = self
                .last_committed_fp
                .as_ref()
                .map(|prev| fingerprint_distance(prev, &fp))
                .unwrap_or(1.0);
            self.pending = Some(PendingSceneCandidate {
                fingerprint: fp,
                captured_at_seconds: offset_seconds.max(0.0),
                cue,
                capture_source,
                window_title,
                frame,
                change_score: base_change,
            });
            return TrackerStepOutcome::PendingStabilize;
        }

        let Some(ref last_fp) = self.last_committed_fp else {
            self.pending = Some(PendingSceneCandidate {
                fingerprint: fp,
                captured_at_seconds: offset_seconds.max(0.0),
                cue,
                capture_source,
                window_title,
                frame,
                change_score: 1.0,
            });
            return TrackerStepOutcome::PendingStabilize;
        };

        let delta = fingerprint_distance(last_fp, &fp);
        if delta >= SCENE_CHANGE_THRESHOLD {
            self.pending = Some(PendingSceneCandidate {
                fingerprint: fp,
                captured_at_seconds: offset_seconds.max(0.0),
                cue,
                capture_source,
                window_title,
                frame,
                change_score: delta,
            });
            return TrackerStepOutcome::PendingStabilize;
        }

        if let Some(active) = self.scenes.last_mut() {
            active.ended_at_seconds = active.ended_at_seconds.max(offset_seconds);
            active.dwell_seconds = (active.ended_at_seconds - active.started_at_seconds).max(0.0);
        }
        TrackerStepOutcome::UnchangedExtended
    }

    pub fn commit_analyzed(
        &mut self,
        offset_seconds: f64,
        cue: &ScreenShareCue,
        capture_source: ScreenCaptureSource,
        analysis: ScreenFrameAnalysis,
        change_score: f64,
        has_thumbnail: bool,
    ) -> (MeetingScreenScene, bool) {
        let clamped_offset = offset_seconds.max(0.0);

        // Coalesce incremental scroll updates on the same slide/document/code view.
        if let Some(last) = self.scenes.last_mut() {
            let same_presenter = last.presenter == cue.presenter;
            let same_kind = last.kind == analysis.kind;
            let jaccard = token_jaccard(&last.ocr_text, &analysis.ocr_text);
            if same_presenter && same_kind && jaccard >= SCROLL_COALESCE_JACCARD_MIN {
                merge_ocr_lines(&mut last.ocr_text, &analysis.ocr_text);
                merge_entities(&mut last.entities, &analysis.entities);
                last.ended_at_seconds = last.ended_at_seconds.max(clamped_offset);
                last.dwell_seconds = (last.ended_at_seconds - last.started_at_seconds).max(0.0);
                last.frame_count = last.frame_count.saturating_add(1);
                if has_thumbnail {
                    last.has_thumbnail = true;
                }
                return (last.clone(), false);
            }
            last.ended_at_seconds = last.ended_at_seconds.max(clamped_offset);
            last.dwell_seconds = (last.ended_at_seconds - last.started_at_seconds).max(0.0);
        }

        if self.scenes.len() >= MAX_SCENES_PER_MEETING {
            let keep_even: Vec<MeetingScreenScene> = self
                .scenes
                .iter()
                .enumerate()
                .filter(|(idx, _)| idx % 2 == 0)
                .map(|(_, s)| s.clone())
                .collect();
            self.scenes = keep_even;
        }

        let scene = MeetingScreenScene {
            id: Uuid::new_v4().to_string(),
            started_at_seconds: clamped_offset,
            ended_at_seconds: clamped_offset,
            dwell_seconds: 0.0,
            presenter: cue.presenter.clone(),
            capture_source,
            app_name: if cue.app_name.trim().is_empty() {
                None
            } else {
                Some(cue.app_name.clone())
            },
            kind: analysis.kind,
            title: analysis.title,
            ocr_text: analysis.ocr_text,
            visual_summary: None,
            key_points: analysis.key_points,
            entities: analysis.entities,
            change_score: (change_score * 100.0).round() / 100.0,
            frame_count: 1,
            has_thumbnail,
        };
        self.scenes.push(scene.clone());
        (scene, true)
    }

    pub fn finalize_dwell(&mut self, final_offset_seconds: f64) {
        if let Some(last) = self.scenes.last_mut() {
            last.ended_at_seconds = last.ended_at_seconds.max(final_offset_seconds.max(0.0));
            last.dwell_seconds = (last.ended_at_seconds - last.started_at_seconds).max(0.0);
        }
    }
}

fn token_jaccard(a: &str, b: &str) -> f64 {
    let set_a: HashSet<String> = a
        .to_ascii_lowercase()
        .split_whitespace()
        .filter(|t| t.len() >= 2)
        .map(String::from)
        .collect();
    let set_b: HashSet<String> = b
        .to_ascii_lowercase()
        .split_whitespace()
        .filter(|t| t.len() >= 2)
        .map(String::from)
        .collect();
    if set_a.is_empty() && set_b.is_empty() {
        return 1.0;
    }
    if set_a.is_empty() || set_b.is_empty() {
        return 0.0;
    }
    let inter = set_a.intersection(&set_b).count() as f64;
    let union = set_a.union(&set_b).count() as f64;
    inter / union
}

fn merge_ocr_lines(existing: &mut String, incoming: &str) {
    let existing_lines: HashSet<String> = existing
        .lines()
        .map(|l| l.trim().to_ascii_lowercase())
        .filter(|l| !l.is_empty())
        .collect();
    let mut additions = Vec::new();
    for line in incoming.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        if !existing_lines.contains(&trimmed.to_ascii_lowercase()) {
            additions.push(trimmed);
        }
    }
    if !additions.is_empty() {
        if !existing.is_empty() {
            existing.push('\n');
        }
        existing.push_str(&additions.join("\n"));
        if existing.chars().count() > MAX_OCR_TEXT_CHARS {
            *existing = truncate_clean(existing, MAX_OCR_TEXT_CHARS);
        }
    }
}

fn merge_entities(dst: &mut ScreenSceneEntities, src: &ScreenSceneEntities) {
    for u in &src.urls {
        push_unique_capped(&mut dst.urls, u, 10);
    }
    for f in &src.files_and_tickets {
        push_unique_capped(&mut dst.files_and_tickets, f, 12);
    }
    for m in &src.metrics {
        push_unique_capped(&mut dst.metrics, m, 12);
    }
    for t in &src.terms {
        push_unique_capped(&mut dst.terms, t, 24);
    }
}

// ---------------------------------------------------------------------------
// Temporal Fusion & ASR Vocabulary Context Helpers
// ---------------------------------------------------------------------------

/// Interleaves spoken utterances and screen-share scenes chronologically for LLM note synthesis & Q&A.
pub fn format_interleaved_context(
    lines: &[MeetingTranscriptLine],
    scenes: &[MeetingScreenScene],
    max_chars: usize,
) -> String {
    enum Item<'a> {
        Speech(&'a MeetingTranscriptLine),
        Screen(&'a MeetingScreenScene),
    }

    let mut timeline: Vec<(f64, u8, Item<'_>)> = Vec::with_capacity(lines.len() + scenes.len());
    for l in lines {
        timeline.push((l.offset_seconds, 1, Item::Speech(l)));
    }
    for s in scenes {
        timeline.push((s.started_at_seconds, 0, Item::Screen(s)));
    }
    timeline.sort_by(|a, b| {
        a.0.partial_cmp(&b.0)
            .unwrap_or(std::cmp::Ordering::Equal)
            .then(a.1.cmp(&b.1))
    });

    let mut out = String::new();
    for (_, _, item) in timeline {
        let entry = match item {
            Item::Speech(l) => format!(
                "[{}] {}: {}\n",
                format_citation(l.offset_seconds),
                l.speaker_label,
                l.text
            ),
            Item::Screen(s) => {
                let who = s.presenter.as_deref().unwrap_or("Presenter");
                let mut detail = format!(
                    "[{}] [SCREEN · {} · {}] \"{}\"",
                    format_citation(s.started_at_seconds),
                    s.kind.display_label(),
                    who,
                    s.title
                );
                if let Some(ref vis) = s.visual_summary {
                    if !vis.trim().is_empty() {
                        detail.push_str(&format!(" — Visual: {}", truncate_clean(vis.trim(), 220)));
                    }
                }
                let ocr_preview = truncate_clean(
                    &s.ocr_text.lines().take(6).collect::<Vec<_>>().join(" | "),
                    260,
                );
                if !ocr_preview.is_empty() {
                    detail.push_str(&format!(" | On screen: {ocr_preview}"));
                }
                if !s.entities.metrics.is_empty() {
                    detail.push_str(&format!(" | Metrics: {}", s.entities.metrics.join(", ")));
                }
                if !s.entities.urls.is_empty() {
                    detail.push_str(&format!(" | Links: {}", s.entities.urls.join(", ")));
                }
                detail.push('\n');
                detail
            }
        };
        if out.len() + entry.len() > max_chars {
            break;
        }
        out.push_str(&entry);
    }
    out
}

pub fn build_context_packet_from_scenes(
    app_name: Option<&str>,
    scenes: &[MeetingScreenScene],
) -> Option<ContextPacket> {
    if scenes.is_empty() {
        return None;
    }
    let mut entities = Vec::new();
    let mut seen = HashSet::new();
    for s in scenes {
        for ft in &s.entities.files_and_tickets {
            let key = ft.to_ascii_lowercase();
            if seen.insert(key) {
                let kind = if ft.contains('.') || ft.contains('/') || ft.contains('\\') {
                    ContextEntityKind::FileName
                } else {
                    ContextEntityKind::TicketId
                };
                entities.push(ContextEntity::new(ft.clone(), kind));
            }
        }
        for url in &s.entities.urls {
            if let Ok(parsed) = url::Url::parse(url) {
                if let Some(host) = parsed.host_str() {
                    let key = host.to_ascii_lowercase();
                    if seen.insert(key) {
                        entities.push(ContextEntity::new(host.to_string(), ContextEntityKind::SiteDomain));
                    }
                }
            }
        }
        for term in &s.entities.terms {
            let key = term.to_ascii_lowercase();
            if seen.insert(key) {
                entities.push(ContextEntity::new(term.clone(), ContextEntityKind::AppTerm));
            }
        }
    }
    if entities.is_empty() {
        return None;
    }
    Some(ContextPacket {
        app_name: app_name.map(String::from),
        window_title: scenes.last().map(|s| s.title.clone()),
        entities,
    })
}

pub fn resize_and_encode_png(frame: &CapturedFrame, max_width: u32) -> Option<Vec<u8>> {
    let img = RgbaImage::from_raw(frame.width, frame.height, frame.rgba.clone())?;
    let resized = if frame.width > max_width && max_width > 0 {
        let target_h = ((frame.height as f64) * (max_width as f64 / frame.width as f64))
            .round()
            .max(1.0) as u32;
        image::imageops::resize(&img, max_width, target_h, FilterType::Triangle)
    } else {
        img
    };
    let mut png_bytes = Vec::new();
    let encoder = PngEncoder::new(&mut png_bytes);
    encoder
        .write_image(
            resized.as_raw(),
            resized.width(),
            resized.height(),
            ColorType::Rgba8.into(),
        )
        .ok()?;
    Some(png_bytes)
}

pub fn encode_frame_png_base64(frame: &CapturedFrame, max_width: u32) -> Option<String> {
    let bytes = resize_and_encode_png(frame, max_width)?;
    Some(base64::engine::general_purpose::STANDARD.encode(bytes))
}

// ---------------------------------------------------------------------------
// Windows Win32 Window Discovery, Pixel Capture & WinRT OCR
// ---------------------------------------------------------------------------

fn is_sensitive_screen_target(exe_or_app: &str, title: &str) -> bool {
    let le = exe_or_app.to_ascii_lowercase();
    let lt = title.to_ascii_lowercase();
    const BLOCKED: &[&str] = &[
        "1password",
        "bitwarden",
        "lastpass",
        "keepass",
        "dashlane",
        "keeper",
        "enpass",
        "roboform",
        "proton pass",
        "nordpass",
        "credential manager",
        "windows security",
    ];
    BLOCKED.iter().any(|k| le.contains(k) || lt.contains(k))
}

#[cfg(windows)]
pub fn detect_active_screen_share(
    tracked_app_name: Option<&str>,
    tracked_process_hint: Option<&str>,
) -> Option<(isize, String, ScreenShareCue)> {
    detect_active_screen_share_impl(tracked_app_name, tracked_process_hint, false)
}

#[cfg(windows)]
pub fn detect_active_screen_share_manual(
    tracked_app_name: Option<&str>,
    tracked_process_hint: Option<&str>,
) -> Option<(isize, String, ScreenShareCue)> {
    detect_active_screen_share_impl(tracked_app_name, tracked_process_hint, true)
}

#[cfg(windows)]
fn detect_active_screen_share_impl(
    tracked_app_name: Option<&str>,
    tracked_process_hint: Option<&str>,
    allow_foreground_fallback: bool,
) -> Option<(isize, String, ScreenShareCue)> {
    let (hwnd_raw, title, app_name) = find_target_capture_window_with_fallback(
        tracked_app_name,
        tracked_process_hint,
        allow_foreground_fallback,
    )?;
    let ui_texts = read_window_uia_labels(hwnd_raw, 80, 6);
    let cue = parse_share_cue_from_texts(&app_name, &title, &ui_texts);
    Some((hwnd_raw, title, cue))
}

#[cfg(windows)]
pub fn find_target_capture_window(
    tracked_app_name: Option<&str>,
    tracked_process_hint: Option<&str>,
) -> Option<(isize, String, String)> {
    find_target_capture_window_with_fallback(tracked_app_name, tracked_process_hint, false)
}

#[cfg(windows)]
fn find_target_capture_window_with_fallback(
    tracked_app_name: Option<&str>,
    tracked_process_hint: Option<&str>,
    allow_foreground_fallback: bool,
) -> Option<(isize, String, String)> {
    use windows::Win32::Foundation::{HWND, LPARAM};
    use windows::Win32::UI::WindowsAndMessaging::{
        EnumWindows, GetForegroundWindow, GetWindowRect, GetWindowThreadProcessId, IsIconic,
        IsWindowVisible,
    };

    struct SearchState {
        hint: Option<String>,
        app_name: Option<String>,
        self_pid: u32,
        best: Option<(i32, isize, String, String)>,
    }

    unsafe extern "system" fn enum_proc(hwnd: HWND, lparam: LPARAM) -> windows::core::BOOL {
        let st = unsafe { &mut *(lparam.0 as *mut SearchState) };
        if !unsafe { IsWindowVisible(hwnd) }.as_bool() || unsafe { IsIconic(hwnd) }.as_bool() {
            return true.into();
        }
        let mut pid = 0u32;
        unsafe {
            GetWindowThreadProcessId(hwnd, Some(&mut pid));
        }
        if pid == 0 || pid == st.self_pid {
            return true.into();
        }
        let mut rect = windows::Win32::Foundation::RECT::default();
        if unsafe { GetWindowRect(hwnd, &mut rect) }.is_err()
            || (rect.right - rect.left) < 200
            || (rect.bottom - rect.top) < 160
        {
            return true.into();
        }
        let title = crate::win32::context::hwnd_window_title(hwnd);
        if title.trim().is_empty() {
            return true.into();
        }
        let exe = crate::win32::context::process_exe_name(pid).unwrap_or_default();
        if is_sensitive_screen_target(&exe, &title) {
            return true.into();
        }
        let proc_or_title = if exe.is_empty() {
            title.as_str()
        } else {
            exe.as_str()
        };

        let mut score = 0i32;
        if let Some(ref hint) = st.hint {
            if !exe.is_empty() && matches_tracked_process_exe(hint, &exe) {
                score += 10;
            }
        }
        if let Some(det) = crate::meetings::detector::detect_meeting_from_window(proc_or_title, &title) {
            score += 20;
            if st
                .app_name
                .as_deref()
                .is_some_and(|a| a.eq_ignore_ascii_case(&det.app_name))
            {
                score += 15;
            }
            let lower_title = title.to_ascii_lowercase();
            if lower_title.contains("zoom sharing")
                || lower_title.contains("zoom meeting")
                || lower_title.contains("presenting")
                || lower_title.contains("screen share")
            {
                score += 8;
            }
            let hwnd_val = hwnd.0 as isize;
            if st.best.as_ref().is_none_or(|(b, ..)| score > *b) {
                st.best = Some((score, hwnd_val, title, det.app_name));
            }
            return true.into();
        }
        if score > 0 {
            let app = st
                .app_name
                .clone()
                .unwrap_or_else(|| crate::win32::context::friendly_app_name_from_exe(&exe));
            let hwnd_val = hwnd.0 as isize;
            if st.best.as_ref().is_none_or(|(b, ..)| score > *b) {
                st.best = Some((score, hwnd_val, title, app));
            }
        }
        true.into()
    }

    let mut st = SearchState {
        hint: tracked_process_hint.map(String::from),
        app_name: tracked_app_name.map(String::from),
        self_pid: std::process::id(),
        best: None,
    };
    unsafe {
        let _ = EnumWindows(Some(enum_proc), LPARAM(&mut st as *mut SearchState as isize));
    }
    if let Some((_, hwnd_raw, title, app)) = st.best {
        return Some((hwnd_raw, title, app));
    }

    if let Some(det) = detect_running_meeting() {
        let mut retry_st = SearchState {
            hint: Some(det.process_hint),
            app_name: Some(det.app_name),
            self_pid: std::process::id(),
            best: None,
        };
        unsafe {
            let _ = EnumWindows(
                Some(enum_proc),
                LPARAM(&mut retry_st as *mut SearchState as isize),
            );
        }
        if let Some((_, hwnd_raw, title, app)) = retry_st.best {
            return Some((hwnd_raw, title, app));
        }
    }

    // Final fallback strictly for manual "Capture screen": foreground window if not Resonant or sensitive.
    if !allow_foreground_fallback {
        return None;
    }
    let fg = unsafe { GetForegroundWindow() };
    if !fg.is_invalid() && unsafe { IsWindowVisible(fg) }.as_bool() && !unsafe { IsIconic(fg) }.as_bool() {
        let mut pid = 0u32;
        unsafe {
            GetWindowThreadProcessId(fg, Some(&mut pid));
        }
        if pid != 0 && pid != std::process::id() {
            let title = crate::win32::context::hwnd_window_title(fg);
            let exe = crate::win32::context::process_exe_name(pid).unwrap_or_default();
            if is_sensitive_screen_target(&exe, &title) {
                return None;
            }
            let app = crate::win32::context::friendly_app_name_from_exe(&exe);
            return Some((fg.0 as isize, title, app));
        }
    }
    None
}

#[cfg(windows)]
fn read_window_uia_labels(hwnd_raw: isize, max_nodes: usize, max_depth: usize) -> Vec<String> {
    use std::collections::VecDeque;
    use windows::Win32::Foundation::HWND;
    use windows::Win32::System::Com::{
        CoCreateInstance, CoInitializeEx, CoUninitialize, CLSCTX_INPROC_SERVER, COINIT_MULTITHREADED,
    };
    use windows::Win32::UI::Accessibility::{
        CUIAutomation, IUIAutomation, IUIAutomationElement, UIA_DocumentControlTypeId,
        UIA_EditControlTypeId,
    };

    struct ComGuard(bool);
    impl Drop for ComGuard {
        fn drop(&mut self) {
            if self.0 {
                unsafe { CoUninitialize() };
            }
        }
    }

    let hwnd = HWND(hwnd_raw as *mut std::ffi::c_void);
    if hwnd.is_invalid() {
        return Vec::new();
    }
    let hr = unsafe { CoInitializeEx(None, COINIT_MULTITHREADED) };
    let _guard = ComGuard(hr.is_ok());

    let Ok(uia): windows::core::Result<IUIAutomation> =
        (unsafe { CoCreateInstance(&CUIAutomation, None, CLSCTX_INPROC_SERVER) })
    else {
        return Vec::new();
    };
    let Ok(root) = (unsafe { uia.ElementFromHandle(hwnd) }) else {
        return Vec::new();
    };
    let Ok(walker) = (unsafe { uia.ControlViewWalker() }) else {
        return Vec::new();
    };

    let mut out = Vec::new();
    let mut queue: VecDeque<(IUIAutomationElement, usize)> = VecDeque::new();
    queue.push_back((root, 0));
    let mut visited = 0usize;

    while let Some((elem, depth)) = queue.pop_front() {
        if visited >= max_nodes {
            break;
        }
        visited += 1;

        let ctrl_type = unsafe { elem.CurrentControlType() }.ok();
        if ctrl_type == Some(UIA_EditControlTypeId) || ctrl_type == Some(UIA_DocumentControlTypeId) {
            continue;
        }
        if let Ok(name) = unsafe { elem.CurrentName() } {
            let s = name.display().to_string();
            let trimmed = s.trim();
            if !trimmed.is_empty() && trimmed.len() <= 140 {
                out.push(trimmed.to_string());
            }
        }
        if depth >= max_depth {
            continue;
        }
        let mut child_opt = unsafe { walker.GetFirstChildElement(&elem) }.ok();
        let mut siblings = 0usize;
        while let Some(child) = child_opt {
            if siblings >= 28 {
                break;
            }
            siblings += 1;
            child_opt = unsafe { walker.GetNextSiblingElement(&child) }.ok();
            queue.push_back((child, depth + 1));
        }
    }
    out
}

#[cfg(windows)]
pub fn capture_window_rgba(hwnd_raw: isize) -> Option<CapturedFrame> {
    use std::mem::size_of;
    use windows::Win32::Foundation::{HWND, RECT};
    use windows::Win32::Graphics::Gdi::{
        BitBlt, CreateCompatibleBitmap, CreateCompatibleDC, DeleteDC, DeleteObject, GetDC,
        GetDIBits, ReleaseDC, SelectObject, BITMAPINFO, BITMAPINFOHEADER, BI_RGB, DIB_RGB_COLORS,
        SRCCOPY,
    };
    use windows::Win32::Storage::Xps::{PrintWindow, PRINT_WINDOW_FLAGS};
    const PW_RENDERFULLCONTENT: PRINT_WINDOW_FLAGS = PRINT_WINDOW_FLAGS(2);
    use windows::Win32::UI::WindowsAndMessaging::{GetWindowRect, IsIconic, IsWindowVisible};

    let hwnd = HWND(hwnd_raw as *mut std::ffi::c_void);
    if hwnd.is_invalid()
        || !unsafe { IsWindowVisible(hwnd) }.as_bool()
        || unsafe { IsIconic(hwnd) }.as_bool()
    {
        return None;
    }
    let mut rect = RECT::default();
    if unsafe { GetWindowRect(hwnd, &mut rect) }.is_err() {
        return None;
    }
    let width = rect.right - rect.left;
    let height = rect.bottom - rect.top;
    if width < 120 || height < 120 || width > 8192 || height > 8192 {
        return None;
    }

    unsafe {
        let window_dc = GetDC(Some(hwnd));
        if window_dc.is_invalid() {
            return None;
        }
        let mem_dc = CreateCompatibleDC(Some(window_dc));
        if mem_dc.is_invalid() {
            ReleaseDC(Some(hwnd), window_dc);
            return None;
        }
        let bitmap = CreateCompatibleBitmap(window_dc, width, height);
        if bitmap.is_invalid() {
            let _ = DeleteDC(mem_dc);
            ReleaseDC(Some(hwnd), window_dc);
            return None;
        }
        let prev_obj = SelectObject(mem_dc, bitmap.into());

        let mut captured =
            PrintWindow(hwnd, mem_dc, PW_RENDERFULLCONTENT).as_bool();
        if !captured {
            captured = BitBlt(mem_dc, 0, 0, width, height, Some(window_dc), 0, 0, SRCCOPY).is_ok();
        }

        let mut frame = None;
        if captured {
            let mut bmi = BITMAPINFO {
                bmiHeader: BITMAPINFOHEADER {
                    biSize: size_of::<BITMAPINFOHEADER>() as u32,
                    biWidth: width,
                    biHeight: -height, // top-down
                    biPlanes: 1,
                    biBitCount: 32,
                    biCompression: BI_RGB.0,
                    ..Default::default()
                },
                ..Default::default()
            };
            let byte_len = (width as usize) * (height as usize) * 4;
            let mut bgra = vec![0u8; byte_len];
            let scanlines = GetDIBits(
                mem_dc,
                bitmap,
                0,
                height as u32,
                Some(bgra.as_mut_ptr() as *mut std::ffi::c_void),
                &mut bmi,
                DIB_RGB_COLORS,
            );
            if scanlines > 0 {
                // Convert BGRA -> RGBA with opaque alpha.
                for px in bgra.chunks_exact_mut(4) {
                    px.swap(0, 2);
                    px[3] = 255;
                }
                let candidate = CapturedFrame {
                    width: width as u32,
                    height: height as u32,
                    rgba: bgra,
                };
                if !is_frame_blank(&candidate) {
                    frame = Some(candidate);
                }
            }
        }

        SelectObject(mem_dc, prev_obj);
        let _ = DeleteObject(bitmap.into());
        let _ = DeleteDC(mem_dc);
        ReleaseDC(Some(hwnd), window_dc);
        frame
    }
}

#[cfg(windows)]
pub fn recognize_text_winrt(frame: &CapturedFrame) -> Vec<OcrTextLine> {
    use windows::Graphics::Imaging::{BitmapAlphaMode, BitmapPixelFormat, SoftwareBitmap};
    use windows::Media::Ocr::OcrEngine;
    use windows::Storage::Streams::DataWriter;
    use windows::Win32::System::Com::{CoInitializeEx, CoUninitialize, COINIT_MULTITHREADED};

    struct ComGuard(bool);
    impl Drop for ComGuard {
        fn drop(&mut self) {
            if self.0 {
                unsafe { CoUninitialize() };
            }
        }
    }

    if frame.width == 0 || frame.height == 0 || frame.rgba.len() != (frame.width * frame.height * 4) as usize {
        return Vec::new();
    }

    let hr = unsafe { CoInitializeEx(None, COINIT_MULTITHREADED) };
    let _guard = ComGuard(hr.is_ok());

    let Ok(engine) = OcrEngine::TryCreateFromUserProfileLanguages() else {
        return Vec::new();
    };
    let Ok(max_dim) = OcrEngine::MaxImageDimension() else {
        return Vec::new();
    };

    let (ocr_w, ocr_h, rgba_buf) = if frame.width > max_dim || frame.height > max_dim {
        let scale = (max_dim as f64 / frame.width.max(frame.height) as f64).min(1.0);
        let nw = ((frame.width as f64) * scale).round().max(1.0) as u32;
        let nh = ((frame.height as f64) * scale).round().max(1.0) as u32;
        if let Some(img) = RgbaImage::from_raw(frame.width, frame.height, frame.rgba.clone()) {
            let resized = image::imageops::resize(&img, nw, nh, FilterType::Triangle);
            (nw, nh, resized.into_raw())
        } else {
            return Vec::new();
        }
    } else {
        (frame.width, frame.height, frame.rgba.clone())
    };

    // Convert RGBA -> BGRA8 for WinRT SoftwareBitmap.
    let mut bgra = rgba_buf;
    for px in bgra.chunks_exact_mut(4) {
        px.swap(0, 2);
        px[3] = 255;
    }

    let Ok(writer) = DataWriter::new() else {
        return Vec::new();
    };
    if writer.WriteBytes(&bgra).is_err() {
        return Vec::new();
    }
    let Ok(buffer) = writer.DetachBuffer() else {
        return Vec::new();
    };
    let Ok(bitmap) = SoftwareBitmap::CreateCopyWithAlphaFromBuffer(
        &buffer,
        BitmapPixelFormat::Bgra8,
        ocr_w as i32,
        ocr_h as i32,
        BitmapAlphaMode::Premultiplied,
    ) else {
        return Vec::new();
    };

    let Ok(op) = engine.RecognizeAsync(&bitmap) else {
        return Vec::new();
    };
    let Ok(result) = op.join() else {
        return Vec::new();
    };
    let Ok(lines) = result.Lines() else {
        return Vec::new();
    };

    let fw = ocr_w.max(1) as f64;
    let fh = ocr_h.max(1) as f64;
    let mut out = Vec::new();
    let count = lines.Size().unwrap_or(0);
    for idx in 0..count {
        let Ok(line) = lines.GetAt(idx) else {
            continue;
        };
        let Ok(text_h) = line.Text() else {
            continue;
        };
        let text = text_h.to_string_lossy().trim().to_string();
        if text.is_empty() {
            continue;
        }
        let mut min_x = f64::MAX;
        let mut min_y = f64::MAX;
        let mut max_h = 0.0f64;
        if let Ok(words) = line.Words() {
            let wc = words.Size().unwrap_or(0);
            for wi in 0..wc {
                if let Ok(word) = words.GetAt(wi) {
                    if let Ok(rect) = word.BoundingRect() {
                        min_x = min_x.min((rect.X as f64) / fw);
                        min_y = min_y.min((rect.Y as f64) / fh);
                        max_h = max_h.max((rect.Height as f64) / fh);
                    }
                }
            }
        }
        out.push(OcrTextLine {
            text,
            x_norm: if min_x.is_finite() && min_x < 1.0 {
                min_x.clamp(0.0, 1.0)
            } else {
                0.0
            },
            y_norm: if min_y.is_finite() && min_y < 1.0 {
                min_y.clamp(0.0, 1.0)
            } else {
                0.5
            },
            height_norm: max_h.clamp(0.0, 1.0),
        });
    }
    out
}

#[cfg(not(windows))]
pub fn detect_active_screen_share(
    _tracked_app_name: Option<&str>,
    _tracked_process_hint: Option<&str>,
) -> Option<(isize, String, ScreenShareCue)> {
    None
}

#[cfg(not(windows))]
pub fn detect_active_screen_share_manual(
    _tracked_app_name: Option<&str>,
    _tracked_process_hint: Option<&str>,
) -> Option<(isize, String, ScreenShareCue)> {
    None
}

#[cfg(not(windows))]
pub fn find_target_capture_window(
    _tracked_app_name: Option<&str>,
    _tracked_process_hint: Option<&str>,
) -> Option<(isize, String, String)> {
    None
}

#[cfg(not(windows))]
pub fn capture_window_rgba(_hwnd_raw: isize) -> Option<CapturedFrame> {
    None
}

#[cfg(not(windows))]
pub fn recognize_text_winrt(_frame: &CapturedFrame) -> Vec<OcrTextLine> {
    Vec::new()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn solid_frame(w: u32, h: u32, r: u8, g: u8, b: u8) -> CapturedFrame {
        let mut rgba = Vec::with_capacity((w * h * 4) as usize);
        for _ in 0..(w * h) {
            rgba.extend_from_slice(&[r, g, b, 255]);
        }
        CapturedFrame { width: w, height: h, rgba }
    }

    fn patterned_frame(w: u32, h: u32, shift: u32) -> CapturedFrame {
        let mut rgba = Vec::with_capacity((w * h * 4) as usize);
        for y in 0..h {
            for x in 0..w {
                let band = ((x + shift) / 48 + y / 36) % 3;
                let (r, g, b) = match band {
                    0 => (240, 240, 240),
                    1 => (30, 80, 180),
                    _ => (20, 20, 20),
                };
                rgba.extend_from_slice(&[r, g, b, 255]);
            }
        }
        CapturedFrame { width: w, height: h, rgba }
    }

    #[test]
    fn parses_remote_and_local_screen_share_cues() {
        let zoom = parse_share_cue_from_texts(
            "Zoom",
            "Zoom Meeting",
            &["Mute".into(), "You are viewing Alice Chen's screen".into(), "View Options".into()],
        );
        assert!(zoom.is_sharing);
        assert!(!zoom.is_local_share);
        assert_eq!(zoom.presenter.as_deref(), Some("Alice Chen"));

        let teams = parse_share_cue_from_texts(
            "Microsoft Teams",
            "Q3 Sync | Microsoft Teams",
            &["Priya Patel is presenting".into()],
        );
        assert!(teams.is_sharing);
        assert!(!teams.is_local_share);
        assert_eq!(teams.presenter.as_deref(), Some("Priya Patel"));

        let meet_local = parse_share_cue_from_texts(
            "Google Meet",
            "Meet - abc-defg-hij",
            &["You're presenting to everyone".into()],
        );
        assert!(meet_local.is_sharing);
        assert!(meet_local.is_local_share);
        assert_eq!(meet_local.presenter.as_deref(), Some("You"));

        let idle = parse_share_cue_from_texts(
            "Zoom",
            "Zoom Meeting",
            &["Mute".into(), "Participants (4)".into(), "Share Screen".into()],
        );
        assert!(!idle.is_sharing);
    }

    #[test]
    fn scrubs_chrome_classifies_content_and_extracts_entities() {
        let lines = vec![
            OcrTextLine {
                text: "You are viewing Alice Chen's screen".into(),
                x_norm: 0.3,
                y_norm: 0.02,
                height_norm: 0.03,
            },
            OcrTextLine {
                text: "Q3 Revenue Forecast".into(),
                x_norm: 0.1,
                y_norm: 0.16,
                height_norm: 0.06,
            },
            OcrTextLine {
                text: "ARR grew +34% to $4.2M, €120K, £50 with 99.95% uptime on ENG-412".into(),
                x_norm: 0.1,
                y_norm: 0.28,
                height_norm: 0.03,
            },
            OcrTextLine {
                text: "Track details at https://acme.example.com/q3-forecast".into(),
                x_norm: 0.1,
                y_norm: 0.36,
                height_norm: 0.025,
            },
            OcrTextLine {
                text: "Leave".into(),
                x_norm: 0.9,
                y_norm: 0.95,
                height_norm: 0.02,
            },
        ];

        let analysis = analyze_screen_lines(&lines, "Zoom Meeting", 0.08);
        assert_eq!(analysis.title, "Q3 Revenue Forecast");
        assert!(!analysis.ocr_text.contains("You are viewing"));
        assert!(!analysis.ocr_text.contains("\nLeave"));
        assert_eq!(
            analysis.entities.urls,
            vec!["https://acme.example.com/q3-forecast"]
        );
        assert_eq!(analysis.entities.files_and_tickets, vec!["ENG-412"]);
        assert!(analysis.entities.metrics.contains(&"+34%".to_string()));
        assert!(analysis.entities.metrics.contains(&"$4.2M".to_string()));
        assert!(analysis.entities.metrics.contains(&"€120K".to_string()));
        assert!(analysis.entities.metrics.contains(&"£50".to_string()));
        assert!(analysis.entities.terms.contains(&"ARR".to_string()));

        let code_lines = vec![
            OcrTextLine {
                text: "Windows/src/meetings/screen_context.rs".into(),
                x_norm: 0.05,
                y_norm: 0.12,
                height_norm: 0.03,
            },
            OcrTextLine {
                text: "pub async fn capture_scene(hwnd: isize) -> Result<MeetingScreenScene> {".into(),
                x_norm: 0.05,
                y_norm: 0.22,
                height_norm: 0.025,
            },
            OcrTextLine {
                text: "const MAX_SCENES: usize = 60; return Ok(scene); }".into(),
                x_norm: 0.05,
                y_norm: 0.28,
                height_norm: 0.025,
            },
        ];
        let code_analysis = analyze_screen_lines(&code_lines, "VS Code", 0.09);
        assert_eq!(code_analysis.kind, ScreenSceneKind::Code);
        assert!(code_analysis
            .entities
            .files_and_tickets
            .iter()
            .any(|f| f.contains("screen_context.rs")));
    }

    #[test]
    fn tracker_debounces_tracks_dwell_and_coalesces_scrolls() {
        let mut tracker = ScreenSceneTracker::default();
        let cue = ScreenShareCue {
            is_sharing: true,
            presenter: Some("Alice".into()),
            is_local_share: false,
            app_name: "Zoom".into(),
        };
        let frame_a = patterned_frame(640, 360, 0);
        let frame_b = patterned_frame(640, 360, 120);

        assert!(is_frame_blank(&solid_frame(640, 360, 0, 0, 0)));
        assert!(!is_frame_blank(&frame_a));

        // First sighting waits to settle.
        assert!(matches!(
            tracker.observe_frame(frame_a.clone(), 10.0, cue.clone(), ScreenCaptureSource::RemoteShare, "Zoom".into(), false),
            TrackerStepOutcome::PendingStabilize
        ));
        // Second identical frame settles and triggers analysis.
        let ready = tracker.observe_frame(frame_a.clone(), 12.0, cue.clone(), ScreenCaptureSource::RemoteShare, "Zoom".into(), false);
        let cand = match ready {
            TrackerStepOutcome::ReadyToAnalyze(c) => c,
            other => panic!("expected ReadyToAnalyze, got {other:?}"),
        };
        let analysis1 = ScreenFrameAnalysis {
            kind: ScreenSceneKind::Slide,
            title: "Architecture Plan".into(),
            ocr_text: "Architecture Plan\nGateway handles token validation\nWorker processes background queue jobs\nDatabase stores immutable events".into(),
            key_points: vec!["Gateway handles token validation".into()],
            entities: extract_entities("Gateway handles token validation ENG-101"),
            visual_complexity: 0.09,
        };
        let (_, is_new1) = tracker.commit_analyzed(
            cand.captured_at_seconds,
            &cand.cue,
            cand.capture_source,
            analysis1,
            cand.change_score,
            true,
        );
        assert!(is_new1);
        assert_eq!(tracker.scenes.len(), 1);

        // Unchanged frame extends dwell time.
        assert!(matches!(
            tracker.observe_frame(frame_a, 24.0, cue.clone(), ScreenCaptureSource::RemoteShare, "Zoom".into(), false),
            TrackerStepOutcome::UnchangedExtended
        ));
        assert_eq!(tracker.scenes[0].dwell_seconds, 14.0);

        // New visual transition settles -> if OCR has >=78% token overlap, coalesces!
        assert!(matches!(
            tracker.observe_frame(frame_b.clone(), 26.0, cue.clone(), ScreenCaptureSource::RemoteShare, "Zoom".into(), false),
            TrackerStepOutcome::PendingStabilize
        ));
        let ready2 = tracker.observe_frame(frame_b, 28.0, cue, ScreenCaptureSource::RemoteShare, "Zoom".into(), false);
        let cand2 = match ready2 {
            TrackerStepOutcome::ReadyToAnalyze(c) => c,
            other => panic!("expected ReadyToAnalyze, got {other:?}"),
        };
        let analysis_scroll = ScreenFrameAnalysis {
            kind: ScreenSceneKind::Slide,
            title: "Architecture Plan".into(),
            ocr_text: "Architecture Plan\nGateway handles token validation\nWorker processes background queue jobs\nDatabase stores immutable events\nRetry policy 3x".into(),
            key_points: vec!["Retry policy 3x".into()],
            entities: extract_entities("Retry policy 3x"),
            visual_complexity: 0.09,
        };
        let (_, is_new2) = tracker.commit_analyzed(
            cand2.captured_at_seconds,
            &cand2.cue,
            cand2.capture_source,
            analysis_scroll,
            cand2.change_score,
            true,
        );
        assert!(!is_new2);
        assert_eq!(tracker.scenes.len(), 1);
        assert_eq!(tracker.scenes[0].frame_count, 2);
        assert!(tracker.scenes[0].ocr_text.contains("Retry policy 3x"));
    }

    #[test]
    fn parses_vision_ai_json_and_interleaves_timeline() {
        let raw = "```json\n{\"visualSummary\":\"Sequence diagram showing WebSocket audio flow.\",\"kind\":\"diagram\",\"keyPoints\":[\"Audio streams to local engine\"]}\n```";
        let (summary, kind, pts) = parse_vision_ai_response(raw).unwrap();
        assert!(summary.contains("Sequence diagram"));
        assert_eq!(kind, Some(ScreenSceneKind::Diagram));
        assert_eq!(pts, vec!["Audio streams to local engine"]);

        let lines = vec![MeetingTranscriptLine {
            speaker_label: "Alice".into(),
            text: "Look at the diagram here.".into(),
            offset_seconds: 65.0,
        }];
        let scenes = vec![MeetingScreenScene {
            id: "s1".into(),
            started_at_seconds: 60.0,
            ended_at_seconds: 95.0,
            dwell_seconds: 35.0,
            presenter: Some("Alice".into()),
            capture_source: ScreenCaptureSource::RemoteShare,
            app_name: Some("Zoom".into()),
            kind: ScreenSceneKind::Diagram,
            title: "Audio Flow".into(),
            ocr_text: "Mic -> RingBuffer -> Transcriber".into(),
            visual_summary: Some(summary),
            key_points: pts,
            entities: ScreenSceneEntities::default(),
            change_score: 0.5,
            frame_count: 1,
            has_thumbnail: true,
        }];
        let timeline = format_interleaved_context(&lines, &scenes, 8_000);
        let screen_pos = timeline.find("[1:00] [SCREEN · Diagram · Alice]").unwrap();
        let speech_pos = timeline.find("[1:05] Alice:").unwrap();
        assert!(screen_pos < speech_pos);
    }

    #[test]
    fn sensitive_apps_and_remote_only_mode_parse_correctly() {
        assert_eq!(ScreenContextMode::from_wire("remote_only"), ScreenContextMode::RemoteOnly);
        assert!(is_sensitive_screen_target("1Password.exe", "Vault"));
        assert!(is_sensitive_screen_target("msedge.exe", "Bitwarden Web Vault"));
        assert!(!is_sensitive_screen_target("Zoom.exe", "Zoom Meeting"));
    }

    #[cfg(windows)]
    #[test]
    fn live_win32_gdi_render_and_winrt_ocr_end_to_end() {
        use std::ffi::c_void;
        use windows::core::PCWSTR;
        use windows::Media::Ocr::OcrEngine;
        use windows::Win32::Foundation::{COLORREF, RECT};
        use windows::Win32::Graphics::Gdi::{
            CreateCompatibleDC, CreateDIBSection, CreateFontW, CreateSolidBrush, DeleteDC,
            DeleteObject, FillRect, SelectObject, SetBkMode, SetTextColor, TextOutW, BITMAPINFO,
            BITMAPINFOHEADER, BI_RGB, CLIP_DEFAULT_PRECIS, DEFAULT_CHARSET, DEFAULT_PITCH,
            DIB_RGB_COLORS, FF_SWISS, FW_BOLD, OUT_DEFAULT_PRECIS, PROOF_QUALITY, TRANSPARENT,
        };

        let width: u32 = 960;
        let height: u32 = 360;
        let mut bits_ptr: *mut c_void = std::ptr::null_mut();

        let rgba = unsafe {
            let hdc = CreateCompatibleDC(None);
            assert!(!hdc.is_invalid());
            let mut bmi = BITMAPINFO::default();
            bmi.bmiHeader = BITMAPINFOHEADER {
                biSize: std::mem::size_of::<BITMAPINFOHEADER>() as u32,
                biWidth: width as i32,
                biHeight: -(height as i32), // top-down
                biPlanes: 1,
                biBitCount: 32,
                biCompression: BI_RGB.0,
                ..Default::default()
            };
            let hbm = CreateDIBSection(Some(hdc), &bmi, DIB_RGB_COLORS, &mut bits_ptr, None, 0)
                .expect("CreateDIBSection");
            assert!(!hbm.is_invalid() && !bits_ptr.is_null());
            let prev_bm = SelectObject(hdc, hbm.into());

            let bg_brush = CreateSolidBrush(COLORREF(0x00FF_FFFF));
            let rect = RECT {
                left: 0,
                top: 0,
                right: width as i32,
                bottom: height as i32,
            };
            let _ = FillRect(hdc, &rect, bg_brush);
            let _ = DeleteObject(bg_brush.into());

            let font_name: Vec<u16> = "Segoe UI\0".encode_utf16().collect();
            let hfont = CreateFontW(
                -34,
                0,
                0,
                0,
                FW_BOLD.0 as i32,
                0,
                0,
                0,
                DEFAULT_CHARSET,
                OUT_DEFAULT_PRECIS,
                CLIP_DEFAULT_PRECIS,
                PROOF_QUALITY,
                (DEFAULT_PITCH.0 | FF_SWISS.0) as u32,
                PCWSTR(font_name.as_ptr()),
            );
            let prev_font = SelectObject(hdc, hfont.into());
            SetBkMode(hdc, TRANSPARENT);
            SetTextColor(hdc, COLORREF(0x0011_1111));

            let lines_to_draw = [
                "Q4 Retention Dashboard",
                "Net ARR $420K with 94.2% retention",
                "Ticket ENG-412 rollout ready",
            ];
            for (idx, line) in lines_to_draw.iter().enumerate() {
                let wide: Vec<u16> = line.encode_utf16().collect();
                let _ = TextOutW(hdc, 48, 42 + (idx as i32) * 64, &wide);
            }

            let raw = std::slice::from_raw_parts(
                bits_ptr as *const u8,
                (width * height * 4) as usize,
            );
            let mut rgba_out = raw.to_vec();
            for px in rgba_out.chunks_exact_mut(4) {
                px.swap(0, 2); // BGRA -> RGBA
                px[3] = 255;
            }

            SelectObject(hdc, prev_font);
            let _ = DeleteObject(hfont.into());
            SelectObject(hdc, prev_bm);
            let _ = DeleteObject(hbm.into());
            let _ = DeleteDC(hdc);
            rgba_out
        };

        let frame = CapturedFrame {
            width,
            height,
            rgba,
        };
        assert!(!is_frame_blank(&frame));
        let fp = compute_frame_fingerprint(&frame);

        if OcrEngine::TryCreateFromUserProfileLanguages().is_ok() {
            let ocr_lines = recognize_text_winrt(&frame);
            assert!(!ocr_lines.is_empty(), "WinRT OCR should read GDI slide");
            let analysis = analyze_screen_lines(&ocr_lines, "Zoom Sharing", fp.visual_complexity);
            let joined = analysis.ocr_text.to_ascii_lowercase();
            assert!(
                joined.contains("retention") && joined.contains("eng-412"),
                "Unexpected OCR text: {}",
                analysis.ocr_text
            );
            assert!(
                analysis
                    .entities
                    .files_and_tickets
                    .iter()
                    .any(|t| t.eq_ignore_ascii_case("ENG-412")),
                "Expected ENG-412 entity in {:?}",
                analysis.entities
            );
            assert!(
                !analysis.entities.metrics.is_empty(),
                "Expected metric entities in {:?}",
                analysis.entities
            );
        }
    }
}
