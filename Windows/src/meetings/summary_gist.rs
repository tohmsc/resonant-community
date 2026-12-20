//! Derives clean, scannable one-line gists from meeting notes and filters out
//! legacy synthetic placeholder summaries (`"**Title** with ... focused on ..."`).

use regex::Regex;
use std::collections::HashSet;
use std::sync::OnceLock;

const BOILERPLATE_HEADINGS: &[&str] = &[
    "overview",
    "summary",
    "meeting summary",
    "recap",
    "discussion",
    "topics",
    "key points",
    "key discussion points",
    "key takeaways",
    "takeaways",
    "highlights",
    "decisions",
    "decisions made",
    "agreed changes",
    "next steps",
    "action items",
    "follow-ups",
    "follow ups",
    "immediate actions",
    "deal next steps",
    "hiring next steps",
    "experiments & owners",
    "experiments and owners",
    "top of mind",
    "progress & wins",
    "progress and wins",
    "blockers",
    "blockers & support needed",
    "blockers and support needed",
    "blockers & risks",
    "blockers and risks",
    "status & updates",
    "status and updates",
    "customer context & goals",
    "customer context and goals",
    "pain points & requests",
    "pain points and requests",
    "open questions",
    "open questions & objections",
    "open questions and objections",
    "overall signal",
    "experience & deep-dive highlights",
    "experience and deep-dive highlights",
    "areas to probe / questions",
    "metrics & highlights",
    "problem & scope",
    "critique & feedback",
    "what went well",
    "what slowed us down",
    "root causes & agreements",
    "your notes, expanded",
    "notes",
    "bookmarked moments",
    "shared screens",
    "transcript",
    "enhanced notes",
    "user notes",
    "post-meeting notes",
    "context",
    "context and introductions",
    "context & introductions",
    "introductions",
    "background",
    "agenda",
    "parking lot",
    "additional notes",
];

const EXACT_NOISE_PHRASES: &[&str] = &[
    "meeting notes captured",
    "no notes or speech captured yet",
    "no notes yet",
    "recording only",
    "transcript only",
    "no explicit decisions detected in transcript",
    "no concrete action items detected",
    "no blockers raised during this session",
    "no open questions recorded",
    "no additional discussion points captured",
    "no discussion points captured",
    "no action items",
    "none captured",
    "no speech captured",
];

fn re_discussion_focused() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        Regex::new(r"^discussion focused on [a-z0-9_-]+(?:,\s*[a-z0-9_-]+){0,3}\.?$").unwrap()
    })
}

fn re_trailing_duration() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"\(\d+m\)$").unwrap())
}

fn re_only_duration() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"^\(\d+m\)\.?$").unwrap())
}

fn re_space_duration_end() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r" \(\d+m\)$").unwrap())
}

fn re_sentence_break() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"[.!?]\s+").unwrap())
}

fn re_invalid_participant_punct() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"[!?;:]|[.!?]\s+").unwrap())
}

fn re_email_exact() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$").unwrap())
}

fn re_speaker_exact() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"^[Ss]peaker\s*\d+$").unwrap())
}

fn re_proper_name_exact() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        Regex::new(r"^\p{Lu}[\p{L}\p{M}'\u{2019}.-]*(?:\s+\p{Lu}[\p{L}\p{M}'\u{2019}.-]*){0,2}$")
            .unwrap()
    })
}

fn re_keyword_token() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"^[a-z0-9_-]+$").unwrap())
}

fn re_focused_on_ci() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"(?i) focused on ").unwrap())
}

fn re_with_ci() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"(?i) with ").unwrap())
}

fn re_speaker_with_prefix() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"\bwith\s+speaker\s*\d+\b").unwrap())
}

fn re_speaker_with_end() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        Regex::new(r"\bwith\s+(?:[^()\n]*,\s*)?speaker\s*\d+(?:\s*,\s*[^().\n]+)*(?:\s*\(\d+m\))?\.?$")
            .unwrap()
    })
}

fn re_them_with_prefix() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        Regex::new(r"\bwith\s+(?:[^()\n]*,\s*)?Them(?:\b\s*(?:,|\(\d+m\)|\.|$))").unwrap()
    })
}

fn re_them_with_end() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        Regex::new(r"\bwith\s+(?:[^()\n]*,\s*)?Them(?:\s*,\s*[^().\n]+)*(?:\s*\(\d+m\))?\.?$")
            .unwrap()
    })
}

fn re_email_with_prefix() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        Regex::new(r"\bwith\s+[^()\n]*[a-z0-9._%+-]+@[a-z0-9.-]+\.[a-z]{2,}[^()\n]*\(\d+m\)")
            .unwrap()
    })
}

fn re_email_with_end() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        Regex::new(
            r"\bwith\s+[^()\n]*[a-z0-9._%+-]+@[a-z0-9.-]+\.[a-z]{2,}[^()\n]*\(\d+m\)\.?$",
        )
        .unwrap()
    })
}

fn re_citation() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"\s*\[\d{1,3}:\d{2}(?::\d{2})?\]").unwrap())
}

fn re_synth_bullet_speaker() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"^-\s+\*[^*]+\*\s*:").unwrap())
}

fn re_windows_synth_bullet_speaker() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        Regex::new(r"^-\s+\[\d{1,3}:\d{2}(?::\d{2})?\]\s+\*\*[^*]+\*\*\s*:").unwrap()
    })
}

fn re_synth_tail_citation() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"\*\([^)]+\)\*\s*\[\d{1,3}:\d{2}(?::\d{2})?\]$").unwrap())
}

fn re_legacy_windows_shared_screens() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"^\d+\s+shared\s+screens?\s+captured\.?$").unwrap())
}

fn re_legacy_windows_utterances() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| {
        Regex::new(r"^(.+?)\s*\(\d+\s+utterances?\s+transcribed\)\.(?:\s+.*)?$").unwrap()
    })
}

fn is_boilerplate_heading(lower_key: &str) -> bool {
    BOILERPLATE_HEADINGS.contains(&lower_key)
}

fn is_exact_noise_phrase(lower_key: &str) -> bool {
    EXACT_NOISE_PHRASES.contains(&lower_key)
}

fn split_newlines(text: &str) -> impl Iterator<Item = &str> {
    text.split(['\n', '\r', '\u{0085}', '\u{2028}', '\u{2029}'])
}

/// Truncates `text` cleanly at a word boundary, appending an ellipsis if shortened.
pub fn word_boundary_truncate(text: &str, max_length: usize) -> String {
    let trimmed = text.trim();
    if trimmed.chars().count() <= max_length || max_length <= 4 {
        return trimmed.to_string();
    }
    let limit_byte = trimmed
        .char_indices()
        .nth(max_length)
        .map(|(idx, _)| idx)
        .unwrap_or(trimmed.len());
    let prefix = &trimmed[..limit_byte];
    let mut cut_byte = limit_byte;
    if let Some((last_ws_char_idx, (last_ws_byte_idx, _))) = prefix
        .char_indices()
        .enumerate()
        .filter(|(_, (_, ch))| ch.is_whitespace())
        .last()
    {
        if last_ws_char_idx >= max_length / 2 {
            cut_byte = last_ws_byte_idx;
        }
    }
    let clipped = trimmed[..cut_byte]
        .trim_matches(|c: char| c.is_whitespace() || matches!(c, ',' | ';' | ':' | '-'));
    format!("{clipped}\u{2026}")
}

/// Strict detector safe for destructive persistence (`summary` overwrite/clear):
/// matches only single-line legacy `LocalMeetingNoteSynthesizer` outputs and fallbacks,
/// never matching genuine prose or multiline imported summaries.
pub fn is_legacy_synthesizer_sentence(text: &str, title: Option<&str>) -> bool {
    if text.contains('\n') || text.contains('\r') {
        return false;
    }
    let stripped = normalized_whitespace_and_stripped_markdown(text);
    if stripped.is_empty() {
        return true;
    }

    let lower = stripped.to_lowercase();
    let without_trailing_dot = lower.trim_matches(|c| c == '.' || c == ':');
    if without_trailing_dot == "meeting notes captured"
        || without_trailing_dot == "no notes or speech captured yet"
        || without_trailing_dot == "no speech captured"
    {
        return true;
    }

    if let Some(cap) = re_legacy_windows_utterances().captures(&lower) {
        if let Some(prefix_m) = cap.get(1) {
            if !contains_sentence_break(prefix_m.as_str().trim()) {
                return true;
            }
        }
    }

    if let Some((prefix, rest)) = stripped.split_once(':') {
        let prefix_trimmed = prefix.trim();
        let rest_lower = rest.trim().to_lowercase();
        if !prefix_trimmed.is_empty() && !contains_sentence_break(prefix_trimmed) {
            let rest_trimmed = rest_lower.trim_matches(|c| c == '.' || c == ':');
            if rest_trimmed == "no speech captured"
                || re_legacy_windows_shared_screens().is_match(&rest_lower)
            {
                return true;
            }
        }
    }

    let clean_title = normalized_title(title);
    if re_discussion_focused().is_match(&lower) {
        return true;
    }

    if let Some(focused_idx) = lower.find(" focused on ") {
        let prefix = lower[..focused_idx].trim();
        let raw_prefix = stripped_before_focused_on(&stripped).trim();
        let suffix = lower[focused_idx + " focused on ".len()..]
            .trim_matches(|c| c == '.' || c == ' ' || c == '\t');
        if !contains_sentence_break(raw_prefix) {
            let has_duration_or_speaker_header = re_trailing_duration().is_match(prefix)
                || has_raw_speaker_or_email_with(prefix, raw_prefix, false);
            if has_duration_or_speaker_header && is_single_word_keyword_list(suffix, 1, 4) {
                return true;
            }
            if !clean_title.is_empty()
                && is_single_word_keyword_list(suffix, 2, 4)
                && (prefix == clean_title
                    || is_complete_legacy_title_with_header(
                        raw_prefix,
                        prefix,
                        &clean_title,
                        false,
                    ))
            {
                return true;
            }
        }
    }

    if !clean_title.is_empty() {
        if let Some(rest) = lower.strip_prefix(&clean_title) {
            if re_only_duration().is_match(rest.trim()) {
                return true;
            }
        }
        if is_complete_legacy_title_with_header(&stripped, &lower, &clean_title, true) {
            return true;
        }
        if let Some(raw_title) = title.map(str::trim).filter(|t| !t.is_empty()) {
            let trimmed = text.trim_matches(char::is_whitespace);
            let marker = format!("**{raw_title}** with ");
            if let Some(tail) = trimmed.strip_prefix(&marker) {
                if is_legacy_participant_header_tail(tail, false) {
                    return true;
                }
            }
        }
    }

    has_raw_speaker_or_email_with(&lower, &stripped, true)
}

/// Presentation-only filter for feed previews and topic gist extraction:
/// hides legacy synthesizer outputs as well as bare template headings or exact title echoes.
pub fn is_synthetic_noise(text: &str, title: Option<&str>) -> bool {
    let stripped = normalized_whitespace_and_stripped_markdown(text);
    if stripped.is_empty() {
        return true;
    }
    if is_legacy_synthesizer_sentence(text, title) {
        return true;
    }

    let lower = stripped.to_lowercase();
    let without_trailing_dot = lower.trim_matches(|c| c == '.' || c == ':');
    if is_exact_noise_phrase(without_trailing_dot) || is_boilerplate_heading(without_trailing_dot) {
        return true;
    }

    let clean_title = normalized_title(title);
    if !clean_title.is_empty() && without_trailing_dot == clean_title {
        return true;
    }

    if let Some(focused_idx) = lower.find(" focused on ") {
        let suffix = lower[focused_idx + " focused on ".len()..]
            .trim_matches(|c| c == '.' || c == ' ' || c == '\t');
        if is_single_word_keyword_list(suffix, 2, 4) {
            return true;
        }
    }

    false
}

/// Returns a clean one-line summary for `markdown`, or `""` when none exists.
pub fn summary_for_markdown(markdown: &str, title: Option<&str>) -> String {
    derive_summary(markdown, title).unwrap_or_default()
}

/// Returns `true` if `text` trims to a non-empty string.
pub fn has_text(text: Option<&str>) -> bool {
    cleaned_non_empty(text).is_some()
}

/// Returns `text` trimmed, or `None` when none/whitespace-only.
pub fn cleaned_non_empty(text: Option<&str>) -> Option<String> {
    let trimmed = text?.trim();
    if trimmed.is_empty() {
        None
    } else {
        Some(trimmed.to_string())
    }
}

/// Resolves the initial meeting summary during finalization without preserving legacy noise.
pub fn resolved_initial_summary(
    is_continuation: bool,
    existing: Option<&str>,
    fallback: Option<&str>,
    synthesized: &str,
    title: Option<&str>,
) -> Option<String> {
    if is_continuation {
        return non_legacy_candidate(Some(synthesized), title);
    }
    non_legacy_candidate(existing, title)
        .or_else(|| non_legacy_candidate(fallback, title))
        .or_else(|| non_legacy_candidate(Some(synthesized), title))
}

/// Updates `summary` during regeneration when empty, legacy noise, or matching
/// the gist derived from `previous_enhanced_notes`, while preserving independent summaries.
pub fn merged_regenerated_summary(
    existing: Option<&str>,
    previous_enhanced_notes: Option<&str>,
    incoming: &str,
    title: Option<&str>,
) -> Option<String> {
    merged_summary(existing, previous_enhanced_notes, Some(incoming), title)
}

/// Resolves persisted `summary` during background enhancement: updates empty, legacy noise,
/// or outdated generated gists while preserving independent authored/imported summaries.
pub fn merged_persisted_summary(
    existing: Option<&str>,
    previous_enhanced_notes: Option<&str>,
    incoming: Option<&str>,
    title: Option<&str>,
) -> Option<String> {
    merged_summary(existing, previous_enhanced_notes, incoming, title)
}

/// Builds the intro lines and summary bullet for follow-up email recaps,
/// deduplicating against the first human anchors so bullets do not repeat verbatim.
pub fn recap_intro_lines(
    title: &str,
    greeting_target: &str,
    enhanced_notes: Option<&str>,
    fallback_markdown: &str,
    anchors: &[String],
) -> Vec<String> {
    let mut lines = vec![
        format!("**Subject:** Recap & Next Steps — {title}"),
        String::new(),
        format!("Hi {greeting_target},"),
        String::new(),
        format!("Thanks for joining **{title}**. Here is a quick summary:"),
    ];
    let anchor_keys: HashSet<String> = anchors
        .iter()
        .take(3)
        .map(|a| normalized_comparison_key(a))
        .collect();
    if let Some(gist) = derive_summary(enhanced_notes.unwrap_or(fallback_markdown), Some(title)) {
        if !anchor_keys.contains(&normalized_comparison_key(&gist)) {
            lines.push(format!("- {gist}"));
            return lines;
        }
    } else if anchors.is_empty() {
        lines.push("- Recap and next steps from our conversation are below.".to_string());
    }
    lines
}

/// Extracts ordered, deduplicated topic headings (`## ...`, or `### ...` if no
/// level-2 headings exist) while discarding template/generic boilerplate headings.
pub fn extract_topic_headings(markdown: &str) -> Vec<String> {
    let lines: Vec<&str> = split_newlines(markdown).collect();
    let h2 = parse_headings(&lines, "## ");
    let candidates = if h2.is_empty() {
        parse_headings(&lines, "### ")
    } else {
        h2
    };

    let mut seen = HashSet::new();
    let mut topics = Vec::new();
    for raw_heading in candidates {
        let key = raw_heading.to_lowercase();
        if is_boilerplate_heading(&key) || !seen.insert(key) {
            continue;
        }
        topics.push(raw_heading);
    }
    topics
}

/// Derives a concise, one-line summary from structured meeting notes without LLM calls.
/// Prefers 2+ topic headings joined by ` · `, falling back to the first clean
/// substantive note bullet or sentence, then a single topic heading.
pub fn derive_summary(markdown: &str, title: Option<&str>) -> Option<String> {
    let trimmed = markdown.trim();
    if trimmed.is_empty() {
        return None;
    }

    let topics: Vec<String> = extract_topic_headings(trimmed)
        .into_iter()
        .filter(|h| !is_synthetic_noise(h, title))
        .collect();
    if topics.len() >= 2 {
        return Some(clamp_topic_list(&topics, 3, 140));
    }

    if let Some(substantive) = first_substantive_line(trimmed, title) {
        return Some(substantive);
    }

    if let Some(single_topic) = topics.first() {
        if single_topic.chars().count() >= 3 {
            return Some(word_boundary_truncate(single_topic, 140));
        }
    }
    None
}

/// Conservatively detects legacy Windows `LocalMeetingNoteSynthesizer` summaries formatted as
/// `"{title}: {first_utterance}"` only when `enhanced_notes` provides local-synthesizer provenance
/// (`- [m:ss] **Speaker**: ...` transcript bullet matching the full excerpt or proven truncation,
/// plus matching `title` or `## Overview` echo), so authored `Title: topic` summaries stay intact.
pub fn is_legacy_windows_transcript_echo(
    summary: &str,
    enhanced_notes: Option<&str>,
    title: Option<&str>,
) -> bool {
    if summary.contains('\n') || summary.contains('\r') {
        return false;
    }
    let stripped = normalized_whitespace_and_stripped_markdown(summary);
    let clean_title = normalized_title(title);
    let mut candidate_splits: Vec<(&str, &str, bool)> = Vec::new();
    if !clean_title.is_empty() {
        for (idx, _) in stripped.match_indices(':') {
            let p = stripped[..idx].trim();
            if p.to_lowercase() == clean_title {
                let r = stripped[idx + 1..].trim();
                if !p.is_empty() && !r.is_empty() {
                    candidate_splits.push((p, r, true));
                }
            }
        }
    }
    if candidate_splits.is_empty() {
        for (idx, _) in stripped.match_indices(':') {
            let p = stripped[..idx].trim();
            let r = stripped[idx + 1..].trim();
            if p.is_empty() || r.is_empty() || contains_sentence_break(p) {
                continue;
            }
            let title_matches = !clean_title.is_empty() && p.to_lowercase() == clean_title;
            candidate_splits.push((p, r, title_matches));
        }
    }
    if candidate_splits.is_empty() {
        return false;
    }
    let Some(notes) = enhanced_notes.map(str::trim).filter(|s| !s.is_empty()) else {
        return false;
    };
    let summary_key = normalized_comparison_key(&stripped);
    if summary_key.is_empty() {
        return false;
    }

    let mut in_overview = false;
    let mut has_overview_echo = false;
    let mut transcript_excerpts: Vec<String> = Vec::new();
    for raw_line in split_newlines(notes) {
        let trimmed = raw_line.trim();
        if let Some(heading) = trimmed.strip_prefix("## ") {
            in_overview = normalized_comparison_key(heading) == "overview";
            continue;
        }
        if let Some(heading) = trimmed.strip_prefix("### ") {
            in_overview = normalized_comparison_key(heading) == "overview";
            continue;
        }
        if trimmed.starts_with("# ") {
            in_overview = false;
            continue;
        }
        if in_overview {
            let mut body = trimmed;
            for bp in ["- ", "* ", "\u{2022} "] {
                if let Some(b) = body.strip_prefix(bp) {
                    body = b.trim();
                    break;
                }
            }
            if !body.is_empty() && normalized_comparison_key(body) == summary_key {
                has_overview_echo = true;
            }
        }
        if let Some(m) = re_windows_synth_bullet_speaker().find(trimmed) {
            let excerpt = trimmed[m.end()..].trim();
            let excerpt_key = normalized_comparison_key(excerpt);
            if !excerpt_key.is_empty() {
                transcript_excerpts.push(excerpt_key);
            }
        }
    }

    if transcript_excerpts.is_empty() {
        return false;
    }

    candidate_splits.into_iter().any(|(_prefix, rest, title_matches)| {
        if !(has_overview_echo || title_matches) {
            return false;
        }
        let rest_key = normalized_comparison_key(rest);
        if rest_key.is_empty() {
            return false;
        }
        transcript_excerpts.iter().any(|excerpt_key| {
            excerpt_key == &rest_key || is_proven_truncated_excerpt(rest, &rest_key, excerpt_key)
        })
    })
}

fn is_proven_truncated_excerpt(rest: &str, rest_key: &str, excerpt_key: &str) -> bool {
    if excerpt_key.len() <= rest_key.len() || !excerpt_key.starts_with(rest_key) {
        return false;
    }
    let has_ellipsis = rest.ends_with('\u{2026}') || rest.ends_with("...");
    has_ellipsis && rest_key.chars().count() >= 16
}

/// Resolves the one-line feed preview for a meeting, rejecting legacy
/// synthesizer noise so older meetings automatically upgrade from `enhanced_notes`.
pub fn feed_preview(
    summary: Option<&str>,
    enhanced_notes: Option<&str>,
    user_notes: Option<&str>,
    post_meeting_notes: Option<&str>,
    title: &str,
) -> String {
    if let Some(summary) = summary.map(str::trim).filter(|s| !s.is_empty()) {
        if !is_legacy_windows_transcript_echo(summary, enhanced_notes, Some(title)) {
            if let Some(direct) = clean_single_line(summary, Some(title)) {
                return direct;
            }
            if let Some(derived_from_summary) = derive_summary(summary, Some(title)) {
                return derived_from_summary;
            }
        }
    }

    if let Some(enhanced) = enhanced_notes.map(str::trim).filter(|s| !s.is_empty()) {
        if let Some(derived) = derive_summary(enhanced, Some(title)) {
            return derived;
        }
    }

    for raw_notes in [user_notes, post_meeting_notes].into_iter().flatten() {
        let text = raw_notes.trim();
        if text.is_empty() {
            continue;
        }
        if let Some(line) = first_substantive_line(text, Some(title)) {
            return line;
        }
    }
    String::new()
}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

fn merged_summary(
    existing: Option<&str>,
    previous_enhanced_notes: Option<&str>,
    incoming: Option<&str>,
    title: Option<&str>,
) -> Option<String> {
    let clean_incoming = non_legacy_candidate(incoming, title);
    if is_replaceable_summary(existing, previous_enhanced_notes, title) {
        return clean_incoming;
    }
    cleaned_non_empty(existing)
}

fn is_replaceable_summary(
    existing: Option<&str>,
    previous_enhanced_notes: Option<&str>,
    title: Option<&str>,
) -> bool {
    let Some(trimmed) = cleaned_non_empty(existing) else {
        return true;
    };
    if is_legacy_synthesizer_sentence(&trimmed, title)
        || is_legacy_windows_transcript_echo(&trimmed, previous_enhanced_notes, title)
    {
        return true;
    }
    if let Some(prev_notes) = previous_enhanced_notes {
        if let Some(previous_gist) = derive_summary(prev_notes, title) {
            if normalized_comparison_key(&previous_gist) == normalized_comparison_key(&trimmed) {
                return true;
            }
        }
    }
    false
}

fn non_legacy_candidate(raw: Option<&str>, title: Option<&str>) -> Option<String> {
    let trimmed = cleaned_non_empty(raw)?;
    if is_legacy_synthesizer_sentence(&trimmed, title) {
        None
    } else {
        Some(trimmed)
    }
}

fn normalized_whitespace_and_stripped_markdown(text: &str) -> String {
    strip_inline_markdown(text)
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
}

fn normalized_title(title: Option<&str>) -> String {
    let Some(title) = title else {
        return String::new();
    };
    normalized_whitespace_and_stripped_markdown(title).to_lowercase()
}

fn normalized_comparison_key(text: &str) -> String {
    normalized_whitespace_and_stripped_markdown(text)
        .trim_matches(|c| c == '.' || c == ':' || c == '\u{2026}')
        .trim()
        .to_lowercase()
}

fn stripped_before_focused_on(text: &str) -> &str {
    match re_focused_on_ci().find(text) {
        Some(m) => &text[..m.start()],
        None => text,
    }
}

fn contains_sentence_break(text: &str) -> bool {
    re_sentence_break().is_match(text)
}

fn is_legacy_participant_list(raw_list: &str) -> bool {
    let trimmed = raw_list.trim();
    if trimmed.is_empty() || re_invalid_participant_punct().is_match(trimmed) {
        return false;
    }
    let chunks: Vec<&str> = trimmed.split(',').map(str::trim).collect();
    if !(1..=4).contains(&chunks.len()) || !chunks.iter().all(|c| !c.is_empty()) {
        return false;
    }
    chunks.iter().all(|chunk| {
        if *chunk == "Them" || *chunk == "You" {
            return true;
        }
        if re_email_exact().is_match(chunk) || re_speaker_exact().is_match(chunk) {
            return true;
        }
        re_proper_name_exact().is_match(chunk)
    })
}

fn is_legacy_participant_header_tail(raw_tail: &str, require_duration: bool) -> bool {
    let mut tail = raw_tail.trim();
    if let Some(without_dot) = tail.strip_suffix('.') {
        tail = without_dot.trim();
    }
    if let Some(m) = re_space_duration_end().find(tail) {
        tail = tail[..m.start()].trim();
    } else if require_duration {
        return false;
    }
    is_legacy_participant_list(tail)
}

fn is_complete_legacy_title_with_header(
    raw_text: &str,
    lower_text: &str,
    clean_title: &str,
    require_duration: bool,
) -> bool {
    if clean_title.is_empty()
        || contains_sentence_break(raw_text)
        || !lower_text.starts_with(&format!("{clean_title} with "))
    {
        return false;
    }
    let title_chars = clean_title.chars().count();
    let search_start = raw_text
        .char_indices()
        .nth(title_chars)
        .map(|(idx, _)| idx)
        .unwrap_or(raw_text.len());
    let with_match = re_with_ci()
        .find(&raw_text[search_start..])
        .map(|m| search_start + m.end())
        .or_else(|| re_with_ci().find(raw_text).map(|m| m.end()));
    let Some(after_with) = with_match else {
        return false;
    };
    is_legacy_participant_header_tail(&raw_text[after_with..], require_duration)
}

fn is_single_word_keyword_list(suffix: &str, min_count: usize, max_count: usize) -> bool {
    let chunks: Vec<&str> = suffix
        .split(',')
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .collect();
    if chunks.len() < min_count || chunks.len() > max_count {
        return false;
    }
    chunks.iter().all(|c| re_keyword_token().is_match(c))
}

fn has_raw_speaker_or_email_with(
    lower_prefix: &str,
    raw_prefix: &str,
    require_sentence_end: bool,
) -> bool {
    let speaker_matches = if require_sentence_end {
        re_speaker_with_end().is_match(lower_prefix)
    } else {
        re_speaker_with_prefix().is_match(lower_prefix)
    };
    if speaker_matches {
        return true;
    }

    let them_matches = if require_sentence_end {
        re_them_with_end().is_match(raw_prefix)
    } else {
        re_them_with_prefix().is_match(raw_prefix)
    };
    if them_matches {
        return true;
    }

    if require_sentence_end {
        re_email_with_end().is_match(lower_prefix)
    } else {
        re_email_with_prefix().is_match(lower_prefix)
    }
}

fn parse_headings(lines: &[&str], prefix: &str) -> Vec<String> {
    let mut headings = Vec::new();
    for raw_line in lines {
        let trimmed = raw_line.trim();
        let Some(raw_title) = trimmed.strip_prefix(prefix) else {
            continue;
        };
        let cleaned = strip_inline_markdown(raw_title)
            .trim_matches(|c: char| c == ':' || c == ' ')
            .split_whitespace()
            .collect::<Vec<_>>()
            .join(" ");
        if !cleaned.is_empty() {
            headings.push(cleaned);
        }
    }
    headings
}

fn clamp_topic_list(topics: &[String], max_topics: usize, max_length: usize) -> String {
    let mut chosen: Vec<&str> = Vec::new();
    for topic in topics.iter().take(max_topics) {
        let candidate = if chosen.is_empty() {
            topic.clone()
        } else {
            format!("{} · {topic}", chosen.join(" · "))
        };
        if !chosen.is_empty() && candidate.chars().count() > max_length {
            break;
        }
        chosen.push(topic.as_str());
    }
    let joined = chosen.join(" · ");
    if joined.chars().count() > max_length {
        word_boundary_truncate(&joined, max_length)
    } else {
        joined
    }
}

fn first_substantive_line(markdown: &str, title: Option<&str>) -> Option<String> {
    let mut in_overview = false;
    for raw_line in split_newlines(markdown) {
        let leading_trimmed = raw_line.trim();
        if let Some(heading) = leading_trimmed.strip_prefix("## ") {
            in_overview = normalized_comparison_key(heading) == "overview";
            continue;
        }
        if let Some(heading) = leading_trimmed.strip_prefix("### ") {
            in_overview = normalized_comparison_key(heading) == "overview";
            continue;
        }
        if leading_trimmed.starts_with("# ") {
            in_overview = false;
            continue;
        }
        if leading_trimmed.is_empty()
            || leading_trimmed.starts_with('#')
            || leading_trimmed == "---"
        {
            continue;
        }
        if is_italic_placeholder(leading_trimmed)
            || is_synthesizer_transcript_line(raw_line, leading_trimmed)
        {
            continue;
        }
        if let Some(untruncated) = clean_single_line_untruncated(leading_trimmed, title) {
            if in_overview && is_legacy_windows_transcript_echo(&untruncated, Some(markdown), title)
            {
                continue;
            }
            return Some(word_boundary_truncate(&untruncated, 160));
        }
    }
    None
}

fn clean_single_line(raw_line: &str, title: Option<&str>) -> Option<String> {
    clean_single_line_untruncated(raw_line, title).map(|s| word_boundary_truncate(&s, 160))
}

fn clean_single_line_untruncated(raw_line: &str, title: Option<&str>) -> Option<String> {
    for line in split_newlines(raw_line) {
        let mut cleaned = line.trim();
        if cleaned.is_empty() || cleaned.starts_with('#') || cleaned == "---" {
            continue;
        }
        if is_italic_placeholder(cleaned) {
            continue;
        }
        for prefix in ["- [ ] ", "- [x] ", "- [X] ", "- ", "* ", "• "] {
            if let Some(rest) = cleaned.strip_prefix(prefix) {
                cleaned = rest;
                break;
            }
        }
        let stripped = strip_inline_markdown(cleaned);
        let without_citations = re_citation().replace_all(&stripped, "");
        let collapsed = without_citations
            .split_whitespace()
            .collect::<Vec<_>>()
            .join(" ");
        if collapsed.is_empty() || is_synthetic_noise(&collapsed, title) {
            continue;
        }
        return Some(collapsed);
    }
    None
}

fn is_italic_placeholder(trimmed: &str) -> bool {
    trimmed.starts_with('*')
        && trimmed.ends_with('*')
        && !trimmed.starts_with("**")
        && trimmed.chars().count() > 2
}

fn is_synthesizer_transcript_line(raw_line: &str, trimmed: &str) -> bool {
    if raw_line.starts_with("  - *") && !raw_line.starts_with("  - **") {
        return true;
    }
    if re_synth_bullet_speaker().is_match(trimmed) {
        return true;
    }
    if re_windows_synth_bullet_speaker().is_match(trimmed) {
        return true;
    }
    if re_synth_tail_citation().is_match(trimmed) {
        return true;
    }
    false
}

fn strip_inline_markdown(text: &str) -> String {
    text.replace("**", "")
        .replace("__", "")
        .replace('`', "")
        .trim()
        .to_string()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_legacy_synthetic_noise_and_preserves_genuine_summaries() {
        assert!(is_synthetic_noise(
            "Creator Call with Jordan Lee, alex@example.com (23m) focused on work, company, get, out.",
            Some("Creator Call")
        ));
        assert!(is_synthetic_noise(
            "Meeting · Nov 30 at 9:07 AM with Speaker 1, Them, Alex (34m) focused on get, need, build, hmm.",
            Some("Sam x Alex {UDR}")
        ));
        assert!(is_synthetic_noise(
            "**Interview about AI** with alex@example.com (41m) focused on hmm, thing, work, because.",
            Some("Interview about AI")
        ));
        assert!(is_synthetic_noise("Discussion focused on hmm, thing.", None));
        assert!(is_synthetic_noise("Meeting notes captured.", None));
        assert!(is_synthetic_noise("Context and Introductions", None));
        assert!(is_synthetic_noise("Next Steps", None));

        assert!(!is_synthetic_noise(
            "Aligned on offline iPhone sync architecture.",
            None
        ));
        assert!(!is_synthetic_noise(
            "Agreed to email ops@acme.com by Friday.",
            None
        ));
        assert!(!is_synthetic_noise(
            "Team focused on reducing onboarding drop-off in step three.",
            None
        ));
        assert!(!is_synthetic_noise("The team focused on churn.", None));
        assert!(!is_synthetic_noise("Agreed to share pricing with them.", None));
        assert!(!is_synthetic_noise(
            "Discussion focused on reducing onboarding friction. We agreed to launch Friday.",
            Some("Sync")
        ));
        assert!(!is_synthetic_noise(
            "Meeting with Acme confirmed the renewal.",
            Some("Meeting")
        ));

        let multiline_imported =
            "## Executive Summary\n- Launch confirmed for Q1\n- Owner assigned";
        assert!(!is_legacy_synthesizer_sentence(
            multiline_imported,
            Some("Launch")
        ));

        let preserved_prose_cases = [
            (
                "Discussion focused on reducing onboarding friction. We agreed to launch Friday.",
                "Sync",
            ),
            ("Meeting with Acme confirmed the renewal.", "Meeting"),
            (
                "Meeting with Acme confirmed renewal. We focused on onboarding.",
                "Meeting",
            ),
            ("**Meeting** with Acme confirmed the renewal.", "Meeting"),
            ("Meeting with Acme focused on onboarding.", "Meeting"),
        ];
        for (text, title) in preserved_prose_cases {
            assert!(!is_legacy_synthesizer_sentence(text, Some(title)), "{text}");
            assert!(!is_synthetic_noise(text, Some(title)), "{text}");
            assert_eq!(
                merged_regenerated_summary(Some(text), None, "", Some(title)).as_deref(),
                Some(text)
            );
            assert_eq!(
                merged_persisted_summary(Some(text), None, Some(""), Some(title)).as_deref(),
                Some(text)
            );
        }

        let legacy_header_cases = [
            ("**Meeting** with Alice, Bob.", "Meeting"),
            (
                "**Creator Call** with Jordan Lee, alex@example.com (23m).",
                "Creator Call",
            ),
            ("Sync with Alice, Bob focused on work, company.", "Sync"),
        ];
        for (text, title) in legacy_header_cases {
            assert!(is_legacy_synthesizer_sentence(text, Some(title)), "{text}");
            assert!(is_synthetic_noise(text, Some(title)), "{text}");
        }

        assert_eq!(
            merged_persisted_summary(
                Some(multiline_imported),
                None,
                Some(""),
                Some("Launch")
            )
            .as_deref(),
            Some(multiline_imported)
        );
    }

    #[test]
    fn handles_unicode_titles_safely() {
        let title = "Café ☕ Sync";
        assert!(is_legacy_synthesizer_sentence(
            "Café ☕ Sync with Alice, Bob focused on work, company.",
            Some(title)
        ));
        assert!(!is_legacy_synthesizer_sentence(
            "Café ☕ Sync with Acme confirmed renewal.",
            Some(title)
        ));
    }

    #[test]
    fn outdated_generated_gist_is_replaced_on_regeneration_while_authored_summary_survives() {
        let previous_notes = "\
## Pricing
- **Rate:** $40/seat

## Timeline
- **Launch:** Q1

## Next Steps
- [ ] Send deck
";
        assert_eq!(
            merged_regenerated_summary(
                Some("Pricing · Timeline"),
                Some(previous_notes),
                "Rollout · SLA",
                Some("Sync")
            )
            .as_deref(),
            Some("Rollout · SLA")
        );
        assert_eq!(
            merged_regenerated_summary(
                Some("Pricing · Timeline"),
                Some(previous_notes),
                "",
                Some("Sync")
            ),
            None
        );
        assert_eq!(
            merged_regenerated_summary(
                Some("Board prep notes."),
                Some(previous_notes),
                "Rollout · SLA",
                Some("Sync")
            )
            .as_deref(),
            Some("Board prep notes.")
        );
    }

    #[test]
    fn follow_up_email_does_not_duplicate_first_human_anchor_as_gist() {
        let lines = recap_intro_lines(
            "Pilot Review",
            "Maya",
            Some("## Your Notes, Expanded\n- **Budget approved for the pilot**\n\n## Next Steps\n*No concrete action items detected.*"),
            "",
            &["Budget approved for the pilot".to_string()],
        );
        let joined = lines.join("\n");
        let occurrences = joined.matches("Budget approved for the pilot").count();
        assert_eq!(occurrences, 0, "Should not repeat anchor:\n{joined}");
    }

    #[test]
    fn derive_summary_prefers_topic_headings_excluding_boilerplate() {
        let markdown = "\
## Context and Introductions
- **Format:** Quick intro round [00:25]

## Affiliate terms
- **Commission:** 20% recurring share for launch partners [04:10]

## Onboarding
- **Checklist:** Self-serve creator setup flow [09:30]

## Payout timing
- **Cadence:** Monthly payouts on the 5th [14:15]

## Next Steps
- [ ] Jordan — Send partner agreement by Friday [18:00]
";
        assert_eq!(
            derive_summary(markdown, Some("Creator Call")).as_deref(),
            Some("Affiliate terms · Onboarding · Payout timing")
        );
    }

    #[test]
    fn derive_summary_falls_back_to_first_substantive_bullet_when_only_generic_headings_exist() {
        let markdown = "\
## Overview

## Key Discussion Points
- **Target rate:** Aligned on $40/seat for the pilot [1:20]

## Next Steps
- [ ] Maya — Send pricing sheet [1:45]
";
        assert_eq!(
            derive_summary(markdown, Some("Pricing Review")).as_deref(),
            Some("Target rate: Aligned on $40/seat for the pilot")
        );
    }

    #[test]
    fn feed_preview_upgrades_legacy_noise_summary_from_enhanced_notes() {
        let enhanced = "\
## Affiliate terms
- **Terms:** 20% recurring partner split [02:10]

## Onboarding
- **Launch:** Self-serve partner portal [08:40]

## Next Steps
- [ ] Send agreement
";
        let preview = feed_preview(
            Some("Creator Call with Jordan Lee, alex@example.com (23m) focused on work, company, get, out."),
            Some(enhanced),
            None,
            None,
            "Creator Call",
        );
        assert_eq!(preview, "Affiliate terms · Onboarding");

        let noisy_only = feed_preview(
            Some("Meeting · Nov 30 at 9:07 AM with Speaker 1, Them, Alex (34m) focused on get, need, build, hmm."),
            None,
            None,
            None,
            "Sam x Alex {UDR}",
        );
        assert_eq!(noisy_only, "");
    }

    #[test]
    fn rejects_legacy_windows_summaries_with_conservative_provenance() {
        // Unambiguous legacy Windows formats are rejected anywhere.
        for noisy in [
            "Sync: No speech captured.",
            "No speech captured.",
            "Sync: 2 shared screens captured.",
            "Sync: 1 shared screen captured.",
            "Sync (12 utterances transcribed). Split demo work",
            "Sync (1 utterance transcribed).",
        ] {
            assert!(
                is_legacy_synthesizer_sentence(noisy, Some("Sync")),
                "expected legacy Windows noise: {noisy}"
            );
            assert!(is_synthetic_noise(noisy, Some("Sync")));
        }

        // `feed_preview` skips legacy utterance wrapper and surfaces the user note cleanly.
        assert_eq!(
            feed_preview(
                Some("Sync (12 utterances transcribed). Split demo work"),
                Some("## Overview\n- Sync (12 utterances transcribed). Split demo work\n\n## Key Discussion Points\n- [0:15] **Speaker 1**: Yeah hmm"),
                Some("Split demo work"),
                None,
                "Sync",
            ),
            "Split demo work"
        );
        assert_eq!(
            feed_preview(
                Some("Sync: No speech captured."),
                Some("## Overview\n- Sync: No speech captured."),
                None,
                None,
                "Sync",
            ),
            ""
        );

        // Conservative provenance: `Title: first utterance` is only rejected/replaced when
        // enhanced_notes corroborates local-synthesizer Overview or transcript-bullet provenance.
        let legacy_notes = "\
## Overview
- Sync: Yeah hmm we talked through the demo layout.

## Key Discussion Points
- [0:15] **Speaker 1**: Yeah hmm we talked through the demo layout.
";
        assert!(is_legacy_windows_transcript_echo(
            "Sync: Yeah hmm we talked through the demo layout.",
            Some(legacy_notes),
            Some("Sync"),
        ));
        assert_eq!(
            feed_preview(
                Some("Sync: Yeah hmm we talked through the demo layout."),
                Some(legacy_notes),
                None,
                None,
                "Sync",
            ),
            ""
        );
        assert_eq!(
            merged_regenerated_summary(
                Some("Sync: Yeah hmm we talked through the demo layout."),
                Some(legacy_notes),
                "",
                Some("Sync"),
            ),
            None
        );

        // Genuine authored summary using `Title: topic` WITHOUT legacy provenance stays untouched!
        let authored = "Sync: Aligned on Q2 launch.";
        assert!(!is_legacy_windows_transcript_echo(
            authored,
            Some("## Decisions\n- Launch Q2 cohort first"),
            Some("Sync"),
        ));
        assert_eq!(
            feed_preview(
                Some(authored),
                Some("## Decisions\n- Launch Q2 cohort first"),
                None,
                None,
                "Sync",
            ),
            authored
        );
        assert_eq!(
            merged_regenerated_summary(
                Some(authored),
                Some("## Decisions\n- Launch Q2 cohort first"),
                "",
                Some("Sync"),
            )
            .as_deref(),
            Some(authored)
        );

        // Short authored `Title: Topic` must NOT match a longer transcript bullet via prefix!
        let partial_notes = "\
## Overview
- Sync: Pricing needs another review before launch.

## Key Discussion Points
- [0:15] **Speaker 1**: Pricing needs another review before launch.
";
        assert!(!is_legacy_windows_transcript_echo(
            "Sync: Pricing",
            Some(partial_notes),
            Some("Sync"),
        ));
        assert_eq!(
            merged_regenerated_summary(
                Some("Sync: Pricing"),
                Some(partial_notes),
                "",
                Some("Sync"),
            )
            .as_deref(),
            Some("Sync: Pricing")
        );

        // Titles containing colons (e.g., `1:1: Alice`) must split on the title boundary.
        let colon_notes = "\
## Overview
- 1:1: Alice: Yeah hmm we talked through the demo layout.

## Key Discussion Points
- [0:15] **Speaker 1**: Yeah hmm we talked through the demo layout.
";
        assert!(is_legacy_windows_transcript_echo(
            "1:1: Alice: Yeah hmm we talked through the demo layout.",
            Some(colon_notes),
            Some("1:1: Alice"),
        ));
        assert_eq!(
            merged_regenerated_summary(
                Some("1:1: Alice: Yeah hmm we talked through the demo layout."),
                Some(colon_notes),
                "",
                Some("1:1: Alice"),
            ),
            None
        );
        assert!(!is_legacy_windows_transcript_echo(
            "1:1: Alice: Q2 launch priorities",
            Some("## Key Discussion Points\n- [0:15] **Speaker 1**: Q2 launch priorities need alignment."),
            Some("1:1: Alice"),
        ));

        // Proven ellipsis truncation (>= 16 chars) is still cleaned up (both ASCII `...` and Unicode `…`).
        assert!(is_legacy_windows_transcript_echo(
            "Sync: Yeah hmm we talked through...",
            Some("## Key Discussion Points\n- [0:15] **Speaker 1**: Yeah hmm we talked through the entire demo layout."),
            Some("Sync"),
        ));
        assert!(is_legacy_windows_transcript_echo(
            "Sync: Yeah hmm we talked through\u{2026}",
            Some("## Key Discussion Points\n- [0:15] **Speaker 1**: Yeah hmm we talked through the entire demo layout."),
            Some("Sync"),
        ));

        // Long (>200 chars) authored `Title: prefix` WITHOUT ellipsis is NOT treated as legacy truncation.
        let long_utterance = "We agreed to consolidate onboarding questionnaires, keep telemetry disabled by default until consent, ship dark and light alert drops together, and verify every hotkey state transition across Sleep/Wake and Lock/Unlock events before the release candidate.";
        let long_authored = format!("Sync: {}", &long_utterance[..215]);
        let long_notes = format!(
            "## Key Discussion Points\n- [0:15] **Speaker 1**: {long_utterance}"
        );
        assert!(!is_legacy_windows_transcript_echo(
            &long_authored,
            Some(&long_notes),
            Some("Sync"),
        ));
        assert_eq!(
            merged_regenerated_summary(
                Some(&long_authored),
                Some(&long_notes),
                "",
                Some("Sync"),
            )
            .as_deref(),
            Some(long_authored.as_str())
        );

        // Long (>160 chars) legacy ## Overview echo is checked BEFORE presentation truncation so it never leaks.
        let legacy_long_echo = format!("Sync: {long_utterance}");
        let legacy_long_notes = format!(
            "## Overview\n- {legacy_long_echo}\n\n## Key Discussion Points\n- [0:15] **Speaker 1**: {long_utterance}"
        );
        assert_eq!(
            derive_summary(&legacy_long_notes, Some("Sync")),
            None
        );
        assert_eq!(
            feed_preview(
                Some(&legacy_long_echo),
                Some(&legacy_long_notes),
                Some("Follow-up on release candidate"),
                None,
                "Sync",
            ),
            "Follow-up on release candidate"
        );
    }
}
