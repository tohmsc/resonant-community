//! Pure helpers for Selection Transform:
//! - Command-safe transcript extraction (avoids dictation layout/ITN mutating commands)
//! - Bounded surrounding context extraction from the focused field
//! - Homophone and phonetic target matching against `selected_text`
//! - Zero-latency deterministic local fast-paths
//!
//! Mirrors `Sources/Resonant/TextProcessing/SelectionTransformSupport.swift`.

use crate::text_processing::dictionary::CorrectionDiffEngine;
use crate::text_processing::fillers::FillerRemover;
use crate::text_processing::formatter::strip_list_marker;
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::ops::Range;

/// Character/UTF-16-like selection range within a focused field.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct SelectionRange {
    pub location: usize,
    pub length: usize,
}

/// Bounded surrounding context around a selection in the focused field.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct SurroundingContext {
    pub before: Option<String>,
    pub after: Option<String>,
}

/// Output of a deterministic local fast-path transform.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FastPathResult {
    pub text: String,
    pub kind: String,
}

const HOMOPHONE_GROUPS: &[&[&str]] = &[
    &["hi", "high"],
    &["dear", "deer"],
    &["to", "too", "two"],
    &["for", "four", "4"],
    &["there", "their", "they're"],
    &["your", "you're"],
    &["its", "it's"],
    &["no", "know"],
    &["by", "buy", "bye"],
    &["write", "right"],
    &["here", "hear"],
    &["new", "knew"],
    &["one", "won", "1"],
    &["be", "bee"],
    &["see", "sea"],
    &["hour", "our"],
    &["week", "weak"],
    &["mail", "male"],
    &["sent", "cent", "scent"],
    &["meet", "meat"],
    &["wait", "weight"],
    &["peace", "piece"],
    &["weather", "whether"],
    &["through", "threw"],
    &["plain", "plane"],
    &["principal", "principle"],
    &["stationary", "stationery"],
    &["compliment", "complement"],
    &["then", "than"],
    &["affect", "effect"],
    &["accept", "except"],
    &["loose", "lose"],
    &["sie", "see"],
    &["du", "do"],
];

const BLOCKED_SUBSTITUTION_TARGETS: &[&str] = &["of", "it", "this", "that", "them", "these", "me", "us"];

const MINOR_TITLE_CASE_WORDS: &[&str] = &[
    "a", "an", "and", "as", "at", "but", "by", "for", "from", "in", "nor", "of", "on", "or", "per",
    "the", "to", "via",
];

const LEAD_IN_PHRASES: &[&str] = &[
    "i would like you to",
    "i'd like you to",
    "i want you to",
    "go ahead and",
    "all right",
    "could you",
    "would you",
    "will you",
    "could we",
    "can you",
    "can we",
    "actually",
    "alright",
    "please",
    "let's",
    "right",
    "okay",
    "well",
    "yeah",
    "just",
    "then",
    "hmm",
    "erm",
    "hey",
    "now",
    "and",
    "ok",
    "so",
    "oh",
    "um",
    "uh",
];

/// Pure helpers for Selection Transform.
pub struct SelectionTransformSupport;

impl SelectionTransformSupport {
    /// Extracts a command-safe transcript from raw ASR text so spoken layout
    /// directives and ITN rewrites do not corrupt transform instructions.
    pub fn command_safe_transcript(raw_transcript: &str, fallback_processed: &str) -> String {
        let raw_trimmed = raw_transcript.trim();
        let fallback_trimmed = fallback_processed.trim();
        let seed = if raw_trimmed.is_empty() {
            fallback_trimmed
        } else {
            raw_trimmed
        };
        if seed.is_empty() {
            return String::new();
        }

        let stripped = strip_special_tokens(seed);
        let collapsed = collapse_horizontal_ws(&stripped);
        let trimmed = collapsed.trim();
        let cleaned = FillerRemover::new().process(trimmed, true, true);
        let single_line = cleaned.split_whitespace().collect::<Vec<_>>().join(" ");
        let final_str = single_line
            .trim_start_matches(|c: char| matches!(c, ',' | ';' | ':') || c.is_whitespace())
            .trim();

        if final_str.is_empty() {
            fallback_trimmed.to_string()
        } else {
            final_str.to_string()
        }
    }

    /// Extracts up to `max_context_characters` before and after `selected_text`.
    pub fn surrounding_context(
        focused_field_content: Option<&str>,
        selected_text: &str,
        selected_range: Option<SelectionRange>,
        max_context_characters: usize,
    ) -> SurroundingContext {
        let Some(field) = focused_field_content else {
            return SurroundingContext::default();
        };
        if field.is_empty() || max_context_characters == 0 {
            return SurroundingContext::default();
        }
        let trimmed_selection = selected_text.trim();
        if trimmed_selection.is_empty() {
            return SurroundingContext::default();
        }

        if let Some(sel) = selected_range {
            if sel.length > 0 {
                let chars: Vec<(usize, char)> = field.char_indices().collect();
                if sel.location + sel.length <= chars.len() {
                    let start_byte = chars[sel.location].0;
                    let end_byte = if sel.location + sel.length < chars.len() {
                        chars[sel.location + sel.length].0
                    } else {
                        field.len()
                    };
                    if field[start_byte..end_byte].trim() == trimmed_selection {
                        return slice_surrounding_context(
                            field,
                            start_byte..end_byte,
                            max_context_characters,
                        );
                    }
                }
            }
        }

        if let Some(first_start) = field.find(selected_text) {
            let first_end = first_start + selected_text.len();
            if !field[first_end..].contains(selected_text) {
                return slice_surrounding_context(
                    field,
                    first_start..first_end,
                    max_context_characters,
                );
            }
            return SurroundingContext::default();
        }

        if let Some(first_start) = field.find(trimmed_selection) {
            let first_end = first_start + trimmed_selection.len();
            if !field[first_end..].contains(trimmed_selection) {
                return slice_surrounding_context(
                    field,
                    first_start..first_end,
                    max_context_characters,
                );
            }
        }

        SurroundingContext::default()
    }

    pub fn find_phonetic_target_range(target: &str, selected_text: &str) -> Option<Range<usize>> {
        Self::find_all_phonetic_target_ranges(target, selected_text)
            .into_iter()
            .next()
    }

    pub fn find_all_phonetic_target_ranges(target: &str, selected_text: &str) -> Vec<Range<usize>> {
        let cleaned_target = target
            .trim()
            .trim_matches(|c: char| matches!(c, '"' | '\'' | '“' | '”' | '‘' | '’'))
            .trim();
        if cleaned_target.is_empty() || selected_text.is_empty() {
            return Vec::new();
        }

        // 1. Exact whole-word / whole-phrase match (case-insensitive)
        let exact = find_exact_bounded_ranges(cleaned_target, selected_text);
        if !exact.is_empty() {
            return exact;
        }

        // Phonetic and homophone fallbacks apply only to single-word targets.
        if cleaned_target.chars().any(|c| c.is_whitespace()) {
            return Vec::new();
        }

        let target_key = normalized_token_key(cleaned_target);
        if target_key.is_empty() {
            return Vec::new();
        }

        let word_tokens = extract_word_tokens(selected_text);
        if word_tokens.is_empty() {
            return Vec::new();
        }

        // 2. Curated homophone sets on whole-word boundaries
        let lookup = homophone_lookup();
        if let Some(homophones) = lookup.get(&target_key) {
            let ranges: Vec<Range<usize>> = word_tokens
                .iter()
                .filter(|t| homophones.contains(&t.normalized))
                .map(|t| t.range.clone())
                .collect();
            if !ranges.is_empty() {
                return ranges;
            }
        }

        // 3. Light phonetic fallback: len >= 4 ASCII alphabetic, same initial,
        //    identical Soundex, Levenshtein <= 1.
        if target_key.len() < 4 || !is_ascii_alphabetic(&target_key) {
            return Vec::new();
        }
        let target_first = target_key.as_bytes()[0];
        let Some(target_soundex) = soundex_code(&target_key) else {
            return Vec::new();
        };

        word_tokens
            .into_iter()
            .filter(|token| {
                token.normalized.len() >= 4
                    && is_ascii_alphabetic(&token.normalized)
                    && token.normalized.as_bytes()[0] == target_first
                    && soundex_code(&token.normalized).as_deref() == Some(target_soundex.as_str())
                    && CorrectionDiffEngine::levenshtein(&token.normalized, &target_key) <= 1
            })
            .map(|t| t.range)
            .collect()
    }

    pub fn preserving_boundary_whitespace(original: &str, replacement: &str) -> String {
        let trimmed_rep = replacement.trim();
        if trimmed_rep.is_empty() {
            return replacement.to_string();
        }
        let Some(first_non_ws) = original.find(|c: char| !c.is_whitespace()) else {
            return trimmed_rep.to_string();
        };
        let last_non_ws_start = original
            .rfind(|c: char| !c.is_whitespace())
            .unwrap();
        let last_ch = original[last_non_ws_start..].chars().next().unwrap();
        let last_non_ws_end = last_non_ws_start + last_ch.len_utf8();

        let leading = &original[..first_non_ws];
        let trailing = &original[last_non_ws_end..];
        format!("{leading}{trimmed_rep}{trailing}")
    }

    pub fn matches_mechanical_fast_path_command(command: &str, selected_text: &str) -> bool {
        let normalized = normalize_fast_path_command(command);
        if normalized.is_empty() || is_chained_command(&normalized) {
            return false;
        }
        if is_uppercase_command(&normalized)
            || is_lowercase_command(&normalized)
            || is_title_case_command(&normalized)
            || is_remove_dashes_command(&normalized).is_some()
            || is_remove_emojis_command(&normalized)
            || is_sort_lines_command(&normalized)
            || is_bullet_list_command(&normalized)
            || is_numbered_list_command(&normalized)
            || is_unbullet_command(&normalized)
            || is_join_lines_command(&normalized)
            || is_one_paragraph_command(&normalized)
        {
            return true;
        }
        if let Some((target, _)) = parse_single_substitution(&normalized) {
            if !Self::find_all_phonetic_target_ranges(&target, selected_text).is_empty() {
                return true;
            }
        }
        false
    }

    /// Strips object replacement, Braille blank, and zero-width attachment placeholders (`#207`).
    pub fn strip_attachment_placeholders(text: &str) -> String {
        text.chars()
            .filter(|&c| {
                !matches!(
                    c,
                    '\u{FFFC}' | '\u{2800}' | '\u{200B}' | '\u{200C}' | '\u{200D}' | '\u{FEFF}'
                )
            })
            .collect()
    }

    /// Returns true if `text` contains only whitespace and/or inline attachment placeholders.
    pub fn is_attachment_only_selection(text: &str) -> bool {
        Self::strip_attachment_placeholders(text).trim().is_empty()
    }

    /// Returns true when the selected text is just a passive single URL (e.g. focused browser bar).
    pub fn is_passive_single_url_selection(text: &str) -> bool {
        let trimmed = Self::strip_attachment_placeholders(text);
        let t = trimmed.trim();
        if t.is_empty() || t.chars().any(char::is_whitespace) {
            return false;
        }
        let lower = t.to_ascii_lowercase();
        if lower.starts_with("http://") || lower.starts_with("https://") || lower.starts_with("www.") {
            return true;
        }
        if let Some((host, path)) = lower.split_once('/') {
            return !path.is_empty() && host.contains('.') && host.chars().any(|c| c.is_ascii_alphabetic());
        }
        false
    }

    /// Returns true if an LLM selection-transform reply leaked internal XML prompt tags (`#207`).
    pub fn contains_prompt_xml_leak(output: &str) -> bool {
        let lower = output.to_ascii_lowercase();
        [
            "<selected_text>",
            "</selected_text>",
            "<instruction>",
            "</instruction>",
            "<system>",
            "</system>",
            "<user_command>",
            "</user_command>",
            "<context>",
            "</context>",
            "<transcript>",
            "</transcript>",
        ]
        .iter()
        .any(|tag| lower.contains(tag))
    }

    pub fn apply_local_fast_path(command: &str, selected_text: &str) -> Option<FastPathResult> {
        let stripped_storage = Self::strip_attachment_placeholders(selected_text);
        let selected_text = stripped_storage.as_str();
        if selected_text.trim().is_empty() {
            return None;
        }

        let normalized = normalize_fast_path_command(command);
        if normalized.is_empty() || is_chained_command(&normalized) {
            return None;
        }

        if is_uppercase_command(&normalized) {
            return Some(FastPathResult {
                text: selected_text.to_uppercase(),
                kind: "case".to_string(),
            });
        }

        if is_lowercase_command(&normalized) {
            return Some(FastPathResult {
                text: selected_text.to_lowercase(),
                kind: "case".to_string(),
            });
        }

        if is_title_case_command(&normalized) {
            return Some(FastPathResult {
                text: title_cased(selected_text),
                kind: "case".to_string(),
            });
        }

        if let Some(dash_kind) = is_remove_dashes_command(&normalized) {
            let chars: &[char] = match dash_kind {
                DashRemoveKind::EmOnly if selected_text.contains('—') => &['—'],
                DashRemoveKind::EnOnly if selected_text.contains('–') => &['–'],
                DashRemoveKind::All
                    if selected_text.contains('—') || selected_text.contains('–') =>
                {
                    &['—', '–']
                }
                _ => &[],
            };
            if !chars.is_empty() {
                let cleaned = removing_dashes(selected_text, chars);
                if cleaned != selected_text && !cleaned.trim().is_empty() {
                    return Some(FastPathResult {
                        text: cleaned,
                        kind: "remove_dashes".to_string(),
                    });
                }
            }
        }

        if is_remove_emojis_command(&normalized) && contains_emoji(selected_text) {
            let stripped = removing_emojis(selected_text);
            if stripped != selected_text && !stripped.trim().is_empty() {
                return Some(FastPathResult {
                    text: stripped,
                    kind: "remove_emojis".to_string(),
                });
            }
        }

        if is_sort_lines_command(&normalized) {
            if let Some(sorted) = sorting_lines_alphabetically(selected_text) {
                return Some(FastPathResult {
                    text: sorted,
                    kind: "sort_lines".to_string(),
                });
            }
        }

        if is_bullet_list_command(&normalized) {
            if let Some(bulleted) = formatting_as_list(selected_text, false) {
                return Some(FastPathResult {
                    text: bulleted,
                    kind: "bullet_list".to_string(),
                });
            }
        }

        if is_numbered_list_command(&normalized) {
            if let Some(numbered) = formatting_as_list(selected_text, true) {
                return Some(FastPathResult {
                    text: numbered,
                    kind: "numbered_list".to_string(),
                });
            }
        }

        if is_unbullet_command(&normalized) {
            if let Some(unbulleted) = removing_bullets(selected_text) {
                return Some(FastPathResult {
                    text: unbulleted,
                    kind: "remove_bullets".to_string(),
                });
            }
        }

        if is_join_lines_command(&normalized) {
            if let Some(joined) = joining_into_paragraph(selected_text, false) {
                return Some(FastPathResult {
                    text: joined,
                    kind: "join_paragraph".to_string(),
                });
            }
        }

        if is_one_paragraph_command(&normalized) {
            if let Some(paragraph) = joining_into_paragraph(selected_text, true) {
                return Some(FastPathResult {
                    text: paragraph,
                    kind: "join_paragraph".to_string(),
                });
            }
        }

        if let Some((target, replacement)) = parse_single_substitution(&normalized) {
            if let Some(substituted) =
                apply_single_substitution(&target, &replacement, selected_text)
            {
                return Some(FastPathResult {
                    text: substituted,
                    kind: "substitution".to_string(),
                });
            }
        }

        None
    }
}

// ---------------------------------------------------------------------------
// Helpers: transcript & context
// ---------------------------------------------------------------------------

pub(crate) fn strip_special_tokens(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut rest = text;
    while let Some(start) = rest.find("<|") {
        out.push_str(&rest[..start]);
        let after_open = &rest[start + 2..];
        if let Some(close) = after_open.find("|>") {
            if !after_open[..close].contains('|') && close > 0 {
                rest = &after_open[close + 2..];
                continue;
            }
        }
        out.push_str("<|");
        rest = after_open;
    }
    out.push_str(rest);
    out
}

fn collapse_horizontal_ws(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut prev_ws = false;
    for ch in text.chars() {
        if ch == '\n' {
            prev_ws = false;
            out.push('\n');
        } else if ch.is_whitespace() {
            if !prev_ws {
                out.push(' ');
                prev_ws = true;
            }
        } else {
            prev_ws = false;
            out.push(ch);
        }
    }
    out
}

fn slice_surrounding_context(
    field: &str,
    range: Range<usize>,
    max_chars: usize,
) -> SurroundingContext {
    let before_chars: Vec<char> = field[..range.start].chars().collect();
    let before_start = before_chars.len().saturating_sub(max_chars);
    let raw_before: String = before_chars[before_start..].iter().collect();

    let raw_after: String = field[range.end..].chars().take(max_chars).collect();

    SurroundingContext {
        before: if raw_before.trim().is_empty() {
            None
        } else {
            Some(raw_before)
        },
        after: if raw_after.trim().is_empty() {
            None
        } else {
            Some(raw_after)
        },
    }
}

// ---------------------------------------------------------------------------
// Helpers: phonetic & homophone matching
// ---------------------------------------------------------------------------

struct TokenMatch {
    normalized: String,
    range: Range<usize>,
}

fn homophone_lookup() -> HashMap<String, HashSet<String>> {
    let mut map: HashMap<String, HashSet<String>> = HashMap::new();
    for group in HOMOPHONE_GROUPS {
        let normalized: HashSet<String> = group.iter().map(|s| normalized_token_key(s)).collect();
        for member in &normalized {
            map.entry(member.clone())
                .or_default()
                .extend(normalized.iter().cloned());
        }
    }
    map
}

fn normalized_token_key(token: &str) -> String {
    token.to_lowercase().replace('\u{2019}', "'")
}

fn is_word_char(c: char) -> bool {
    c.is_alphanumeric() || c == '\'' || c == '\u{2019}'
}

fn is_ascii_alphabetic(s: &str) -> bool {
    !s.is_empty() && s.bytes().all(|b| b.is_ascii_lowercase())
}

fn extract_word_tokens(text: &str) -> Vec<TokenMatch> {
    let mut out = Vec::new();
    let chars: Vec<(usize, char)> = text.char_indices().collect();
    let mut i = 0;

    while i < chars.len() {
        if chars[i].1.is_alphanumeric() {
            let start = chars[i].0;
            let mut j = i + 1;
            while j < chars.len() {
                if chars[j].1.is_alphanumeric() {
                    j += 1;
                } else if matches!(chars[j].1, '\'' | '\u{2019}' | '-')
                    && j + 1 < chars.len()
                    && chars[j + 1].1.is_alphanumeric()
                {
                    j += 2;
                } else {
                    break;
                }
            }
            let end = if j < chars.len() { chars[j].0 } else { text.len() };
            out.push(TokenMatch {
                normalized: normalized_token_key(&text[start..end]),
                range: start..end,
            });
            i = j;
        } else {
            i += 1;
        }
    }
    out
}

fn find_exact_bounded_ranges(target: &str, text: &str) -> Vec<Range<usize>> {
    let needle: Vec<char> = target.chars().flat_map(|c| c.to_lowercase()).collect();
    if needle.is_empty() {
        return Vec::new();
    }
    let hay: Vec<(usize, char)> = text.char_indices().collect();
    let starts_with_word = target.chars().next().is_some_and(is_word_char);
    let ends_with_word = target.chars().next_back().is_some_and(is_word_char);

    let mut ranges = Vec::new();
    let mut i = 0;
    while i < hay.len() {
        if starts_with_word && i > 0 && is_word_char(hay[i - 1].1) {
            i += 1;
            continue;
        }
        let mut h = i;
        let mut n = 0;
        let mut ok = true;
        while n < needle.len() {
            if h >= hay.len() {
                ok = false;
                break;
            }
            let lc: Vec<char> = hay[h].1.to_lowercase().collect();
            if n + lc.len() > needle.len()
                || lc.iter().enumerate().any(|(k, &c)| needle[n + k] != c)
            {
                ok = false;
                break;
            }
            n += lc.len();
            h += 1;
        }
        if ok && (!ends_with_word || h >= hay.len() || !is_word_char(hay[h].1)) {
            let start = hay[i].0;
            let end = if h < hay.len() { hay[h].0 } else { text.len() };
            ranges.push(start..end);
            i = h;
            continue;
        }
        i += 1;
    }
    ranges
}

fn soundex_code(word: &str) -> Option<String> {
    let bytes: Vec<u8> = word.to_lowercase().bytes().collect();
    let &first = bytes.first()?;
    if !first.is_ascii_lowercase() {
        return None;
    }

    let code = |b: u8| -> Option<char> {
        match b {
            b'b' | b'f' | b'p' | b'v' => Some('1'),
            b'c' | b'g' | b'j' | b'k' | b'q' | b's' | b'x' | b'z' => Some('2'),
            b'd' | b't' => Some('3'),
            b'l' => Some('4'),
            b'm' | b'n' => Some('5'),
            b'r' => Some('6'),
            _ => None,
        }
    };

    let mut res = String::with_capacity(4);
    res.push((first as char).to_ascii_uppercase());
    let mut prev = code(first);

    for &b in &bytes[1..] {
        if b == b'h' || b == b'w' {
            continue;
        }
        let cur = code(b);
        if let Some(c) = cur {
            if cur != prev {
                res.push(c);
                if res.len() == 4 {
                    break;
                }
            }
        }
        prev = cur;
    }
    while res.len() < 4 {
        res.push('0');
    }
    Some(res)
}

// ---------------------------------------------------------------------------
// Helpers: fast-path command normalization & matching
// ---------------------------------------------------------------------------

fn normalize_fast_path_command(raw: &str) -> String {
    let collapsed = raw.split_whitespace().collect::<Vec<_>>().join(" ");
    if collapsed.is_empty() {
        return String::new();
    }
    let mut working = stripping_spoken_command_lead_in(&collapsed);
    // Strip trailing punctuation and optional ", please"
    loop {
        let trimmed = working
            .trim_end_matches(|c: char| matches!(c, '.' | '!' | '?' | ';' | ':' | ',') || c.is_whitespace())
            .to_string();
        let lower = trimmed.to_lowercase();
        if let Some(pos) = lower.strip_suffix(" please") {
            let cut = pos.trim_end_matches(',').trim_end();
            working = trimmed[..cut.len()].to_string();
        } else {
            working = trimmed;
            break;
        }
    }
    working.trim().to_string()
}

fn stripping_spoken_command_lead_in(text: &str) -> String {
    let mut working = text.trim();
    loop {
        let lower = working.to_lowercase();
        let mut matched_len = None;
        for &phrase in LEAD_IN_PHRASES {
            if let Some(after) = lower.strip_prefix(phrase) {
                let boundary_ok = after
                    .chars()
                    .next()
                    .is_none_or(|c| !c.is_alphanumeric() && c != '\'');
                if boundary_ok {
                    matched_len = Some(phrase.len());
                    break;
                }
            }
        }
        let Some(len) = matched_len else { break };
        let remainder = working[len..]
            .trim_start_matches(|c: char| c.is_whitespace() || matches!(c, ',' | '.' | '!' | '?'));
        if remainder.is_empty() {
            break;
        }
        working = remainder;
    }
    working.trim().to_string()
}

fn is_chained_command(normalized: &str) -> bool {
    if normalized.contains(';') {
        return true;
    }
    let words: Vec<String> = normalized
        .split_whitespace()
        .map(str::to_lowercase)
        .collect();
    if words.len() < 3 {
        return false;
    }
    words[1..words.len() - 1]
        .iter()
        .any(|w| matches!(w.as_str(), "and" | "then" | "also" | "but"))
}

fn strip_transform_prefix(lower: &str) -> &str {
    let mut s = lower.trim();
    for verb in ["make ", "turn ", "put ", "convert ", "format ", "reformat "] {
        if let Some(rest) = s.strip_prefix(verb) {
            s = rest.trim_start();
            // Optional object
            for obj in [
                "the selected text ",
                "the selection ",
                "the text ",
                "the lines ",
                "the items ",
                "the list ",
                "everything ",
                "these ",
                "this ",
                "that ",
                "them ",
                "it ",
            ] {
                if let Some(r2) = s.strip_prefix(obj) {
                    s = r2.trim_start();
                    break;
                }
            }
            // Optional preposition
            for prep in ["into ", "in ", "as ", "to "] {
                if let Some(r3) = s.strip_prefix(prep) {
                    s = r3.trim_start();
                    break;
                }
            }
            break;
        }
    }
    s
}

fn is_uppercase_command(normalized: &str) -> bool {
    let lower = normalized.to_lowercase();
    let tail = strip_transform_prefix(&lower);
    matches!(tail, "all caps" | "uppercase")
}

fn is_lowercase_command(normalized: &str) -> bool {
    let lower = normalized.to_lowercase();
    let tail = strip_transform_prefix(&lower);
    let tail = tail.strip_prefix("all ").unwrap_or(tail);
    matches!(
        tail,
        "lowercase" | "lowercase this" | "lowercase it" | "lowercase everything"
    )
}

fn is_title_case_command(normalized: &str) -> bool {
    let lower = normalized.to_lowercase();
    let tail = strip_transform_prefix(&lower);
    matches!(tail, "title case" | "title-case" | "titlecase")
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum DashRemoveKind {
    All,
    EmOnly,
    EnOnly,
}

fn strip_remove_prefix(lower: &str) -> Option<&str> {
    if let Some(rest) = lower.strip_prefix("no ") {
        return Some(rest.trim());
    }
    for verb in ["remove ", "delete ", "drop ", "strip ", "clear "] {
        if let Some(mut rest) = lower.strip_prefix(verb) {
            rest = rest.trim_start();
            for quant in ["all of the ", "all the ", "all ", "the "] {
                if let Some(r) = rest.strip_prefix(quant) {
                    rest = r.trim_start();
                    break;
                }
            }
            return Some(rest);
        }
    }
    None
}

fn is_remove_dashes_command(normalized: &str) -> Option<DashRemoveKind> {
    let lower = normalized.to_lowercase();
    let target = strip_remove_prefix(&lower)?;
    match target {
        "em dash" | "em dashes" | "em-dash" | "em-dashes" | "emdash" | "emdashes" => {
            Some(DashRemoveKind::EmOnly)
        }
        "en dash" | "en dashes" | "en-dash" | "en-dashes" | "endash" | "endashes" => {
            Some(DashRemoveKind::EnOnly)
        }
        "dash" | "dashes" => Some(DashRemoveKind::All),
        _ => None,
    }
}

fn is_remove_emojis_command(normalized: &str) -> bool {
    let lower = normalized.to_lowercase();
    matches!(strip_remove_prefix(&lower), Some("emoji" | "emojis"))
}

fn is_sort_lines_command(normalized: &str) -> bool {
    let lower = normalized.to_lowercase();
    if let Some(rest) = lower
        .strip_prefix("alphabetize")
        .or_else(|| lower.strip_prefix("alphabetise"))
    {
        return matches!(
            rest.trim(),
            "" | "this" | "it" | "these" | "them" | "the list" | "the lines" | "the items"
        );
    }
    if let Some(rest) = lower.strip_prefix("sort ") {
        if let Some(mid) = rest.strip_suffix("alphabetically") {
            return matches!(
                mid.trim(),
                "" | "this" | "it" | "these" | "them" | "the list" | "the lines" | "the items"
            );
        }
    }
    false
}

fn is_bullet_list_command(normalized: &str) -> bool {
    let lower = normalized.to_lowercase();
    let tail = strip_transform_prefix(&lower);
    let tail = tail.strip_prefix("a ").unwrap_or(tail);
    matches!(
        tail,
        "bullet point"
            | "bullet points"
            | "bulletpoint"
            | "bulletpoints"
            | "bullet list"
            | "bulleted list"
            | "bulleted points"
            | "bullet"
            | "bullets"
            | "bulletize"
            | "bulletize this"
            | "bulletize it"
            | "bulletize them"
    )
}

fn is_numbered_list_command(normalized: &str) -> bool {
    let lower = normalized.to_lowercase();
    if matches!(
        lower.as_str(),
        "number this"
            | "number this list"
            | "number these"
            | "number them"
            | "number it"
            | "number the lines"
            | "number the items"
            | "number the list"
    ) {
        return true;
    }
    let tail = strip_transform_prefix(&lower);
    let tail = tail.strip_prefix("a ").unwrap_or(tail);
    matches!(tail, "numbered list" | "numbered points" | "numbered point" | "numbered")
}

fn is_unbullet_command(normalized: &str) -> bool {
    let lower = normalized.to_lowercase();
    if let Some(rest) = lower.strip_prefix("unbullet") {
        return matches!(
            rest.trim(),
            "" | "this" | "it" | "these" | "them" | "the text" | "the selection" | "the list"
        );
    }
    matches!(
        strip_remove_prefix(&lower),
        Some(
            "bullet"
                | "bullets"
                | "bullet point"
                | "bullet points"
                | "bulletpoint"
                | "bulletpoints"
                | "numbering"
                | "list marker"
                | "list markers"
        )
    )
}

fn is_join_lines_command(normalized: &str) -> bool {
    let lower = normalized.to_lowercase();
    if matches!(
        strip_remove_prefix(&lower),
        Some("line break" | "line breaks")
    ) {
        return true;
    }
    matches!(
        lower.as_str(),
        "join lines"
            | "join these lines"
            | "join the lines"
            | "join all lines"
            | "join all the lines"
            | "combine lines"
            | "combine these lines"
            | "combine the lines"
            | "combine all lines"
            | "combine all the lines"
            | "merge lines"
            | "merge these lines"
            | "merge the lines"
            | "merge all lines"
            | "merge all the lines"
    )
}

fn is_one_paragraph_command(normalized: &str) -> bool {
    let lower = normalized.to_lowercase();
    if matches!(lower.as_str(), "one paragraph" | "a single paragraph") {
        return true;
    }
    // Also allow join/combine/merge prefix
    let adjusted = if let Some(r) = lower
        .strip_prefix("join ")
        .or_else(|| lower.strip_prefix("combine "))
        .or_else(|| lower.strip_prefix("merge "))
    {
        format!("make {r}")
    } else {
        lower
    };
    let tail = strip_transform_prefix(&adjusted);
    matches!(
        tail,
        "paragraph" | "a paragraph" | "one paragraph" | "a single paragraph"
    )
}

// ---------------------------------------------------------------------------
// Fast-path transform implementations
// ---------------------------------------------------------------------------

fn title_cased(text: &str) -> String {
    text.split('\n')
        .map(title_cased_line)
        .collect::<Vec<_>>()
        .join("\n")
}

fn title_cased_line(line: &str) -> String {
    let mut ranges = Vec::new();
    let mut start: Option<usize> = None;
    for (idx, ch) in line.char_indices() {
        if !ch.is_whitespace() {
            if start.is_none() {
                start = Some(idx);
            }
        } else if let Some(s) = start.take() {
            ranges.push(s..idx);
        }
    }
    if let Some(s) = start {
        ranges.push(s..line.len());
    }
    if ranges.is_empty() {
        return line.to_string();
    }

    let count = ranges.len();
    let mut result = line.to_string();
    for (index, range) in ranges.into_iter().enumerate().rev() {
        let token = &result[range.clone()];
        let transformed = title_case_token(token, index == 0 || index + 1 == count);
        result.replace_range(range, &transformed);
    }
    result
}

fn title_case_token(token: &str, is_edge: bool) -> String {
    if token.contains('-') {
        let parts: Vec<&str> = token.split('-').collect();
        let len = parts.len();
        return parts
            .into_iter()
            .enumerate()
            .map(|(i, p)| title_case_word(p, is_edge && (i == 0 || i + 1 == len)))
            .collect::<Vec<_>>()
            .join("-");
    }
    title_case_word(token, is_edge)
}

fn title_case_word(word: &str, is_edge: bool) -> String {
    let chars: Vec<(usize, char)> = word.char_indices().collect();
    let Some(first_idx) = chars.iter().position(|&(_, c)| c.is_alphabetic()) else {
        return word.to_string();
    };
    let last_idx = chars.iter().rposition(|&(_, c)| c.is_alphabetic()).unwrap();

    let lead_end = chars[first_idx].0;
    let core_end = if last_idx + 1 < chars.len() {
        chars[last_idx + 1].0
    } else {
        word.len()
    };

    let leading = &word[..lead_end];
    let core = &word[lead_end..core_end];
    let trailing = &word[core_end..];

    let letter_count = core.chars().filter(|c| c.is_alphabetic()).count();
    if letter_count >= 2 && core == core.to_uppercase() && core != core.to_lowercase() {
        return word.to_string();
    }

    let lowered = core.to_lowercase();
    if !is_edge && MINOR_TITLE_CASE_WORDS.contains(&lowered.as_str()) {
        return format!("{leading}{lowered}{trailing}");
    }

    let mut lc = lowered.chars();
    let Some(first) = lc.next() else {
        return word.to_string();
    };
    let upper: String = first.to_uppercase().collect();
    format!("{leading}{upper}{}{trailing}", lc.as_str())
}

fn removing_dashes(text: &str, dash_chars: &[char]) -> String {
    let mut matches = Vec::new();
    let chars: Vec<(usize, char)> = text.char_indices().collect();
    let mut i = 0;

    while i < chars.len() {
        if dash_chars.contains(&chars[i].1) {
            let mut s = i;
            while s > 0 && matches!(chars[s - 1].1, ' ' | '\t') {
                s -= 1;
            }
            let mut e = i + 1;
            while e < chars.len() && matches!(chars[e].1, ' ' | '\t') {
                e += 1;
            }
            let start_byte = chars[s].0;
            let end_byte = if e < chars.len() { chars[e].0 } else { text.len() };
            let before_ch = if s > 0 { Some(chars[s - 1].1) } else { None };
            let after_ch = if e < chars.len() { Some(chars[e].1) } else { None };
            matches.push((start_byte..end_byte, before_ch, after_ch));
            i = e;
        } else {
            i += 1;
        }
    }
    if matches.is_empty() {
        return text.to_string();
    }

    let mut working = text.to_string();
    for (range, before_ch, after_ch) in matches.into_iter().rev() {
        let repl = if after_ch.is_none()
            || after_ch == Some('\n')
            || before_ch.is_none()
            || before_ch == Some('\n')
        {
            ""
        } else if before_ch.is_some_and(|c| matches!(c, ',' | '.' | ';' | ':' | '!' | '?' | '(' | '[' | '{')) {
            " "
        } else if after_ch.is_some_and(|c| matches!(c, ',' | '.' | ';' | ':' | '!' | '?' | ')' | ' ' | ']' | '}')) {
            ""
        } else {
            ", "
        };
        working.replace_range(range, repl);
    }

    let cleaned = clean_spaces_around_newlines(&working);
    SelectionTransformSupport::preserving_boundary_whitespace(text, &cleaned)
}

fn is_emoji_char(c: char) -> bool {
    let cp = c as u32;
    matches!(
        cp,
        0x2600..=0x27BF
            | 0xFE0F
            | 0x200D
            | 0x20E3
            | 0x1F300..=0x1FAFF
            | 0x1F1E6..=0x1F1FF
    )
}

fn contains_emoji(text: &str) -> bool {
    text.chars().any(is_emoji_char)
}

fn removing_emojis(text: &str) -> String {
    let filtered: String = text.chars().filter(|&c| !is_emoji_char(c)).collect();
    let cleaned = clean_spaces_before_punct(&clean_spaces_around_newlines(&filtered));
    SelectionTransformSupport::preserving_boundary_whitespace(text, &cleaned)
}

fn clean_spaces_around_newlines(text: &str) -> String {
    text.split('\n')
        .map(|line| {
            let mut out = String::new();
            let mut prev_ws = false;
            for ch in line.trim_matches([' ', '\t']).chars() {
                if ch == ' ' || ch == '\t' {
                    if !prev_ws {
                        out.push(' ');
                        prev_ws = true;
                    }
                } else {
                    prev_ws = false;
                    out.push(ch);
                }
            }
            out
        })
        .collect::<Vec<_>>()
        .join("\n")
}

fn clean_spaces_before_punct(text: &str) -> String {
    let chars: Vec<char> = text.chars().collect();
    let mut out = String::with_capacity(text.len());
    let mut i = 0;
    while i < chars.len() {
        if chars[i] == ' ' || chars[i] == '\t' {
            let mut j = i;
            while j < chars.len() && (chars[j] == ' ' || chars[j] == '\t') {
                j += 1;
            }
            if j < chars.len() && matches!(chars[j], ',' | '.' | ';' | ':' | '!' | '?') {
                i = j;
                continue;
            }
            out.push(' ');
            i = j;
        } else {
            out.push(chars[i]);
            i += 1;
        }
    }
    out
}

fn sorting_lines_alphabetically(text: &str) -> Option<String> {
    let mut lines: Vec<&str> = text.split('\n').collect();
    while lines.last().is_some_and(|l| l.trim().is_empty()) {
        lines.pop();
    }
    while lines.first().is_some_and(|l| l.trim().is_empty()) {
        lines.remove(0);
    }
    if lines.len() < 2 || !lines.iter().all(|l| !l.trim().is_empty()) {
        return None;
    }
    // Leave numbered lists to LLM
    if lines.iter().any(|l| is_numbered_line(l)) {
        return None;
    }

    let mut parsed: Vec<(String, String)> = lines
        .into_iter()
        .map(|line| {
            let stripped = strip_bullet_prefix(line);
            if stripped.len() < line.len() {
                let prefix = &line[..line.len() - stripped.len()];
                (prefix.to_string(), stripped.to_string())
            } else {
                (String::new(), line.to_string())
            }
        })
        .collect();

    parsed.sort_by(|a, b| a.1.trim().to_lowercase().cmp(&b.1.trim().to_lowercase()));
    let joined = parsed
        .into_iter()
        .map(|(p, b)| format!("{p}{b}"))
        .collect::<Vec<_>>()
        .join("\n");
    Some(SelectionTransformSupport::preserving_boundary_whitespace(text, &joined))
}

fn is_numbered_line(line: &str) -> bool {
    let t = line.trim_start_matches([' ', '\t']);
    let d = t.bytes().take_while(|b| b.is_ascii_digit()).count();
    d > 0
        && t[d..]
            .strip_prefix(['.', ')'])
            .is_some_and(|r| r.starts_with([' ', '\t']))
}

fn strip_bullet_prefix(line: &str) -> &str {
    let t = line.trim_start_matches([' ', '\t']);
    for ch in ['-', '*', '•', '◦', '▪'] {
        if let Some(rest) = t.strip_prefix(ch) {
            if rest.starts_with([' ', '\t']) {
                return rest.trim_start_matches([' ', '\t']);
            }
        }
    }
    line
}

fn extract_list_items(text: &str) -> Option<Vec<String>> {
    let mut lines: Vec<&str> = text.split('\n').collect();
    while lines.last().is_some_and(|l| l.trim().is_empty()) {
        lines.pop();
    }
    while lines.first().is_some_and(|l| l.trim().is_empty()) {
        lines.remove(0);
    }
    if lines.is_empty() {
        return None;
    }
    if lines.len() >= 2 {
        if !lines.iter().all(|l| !l.trim().is_empty()) {
            return None;
        }
        let items: Vec<String> = lines
            .into_iter()
            .map(|l| strip_list_marker(l).trim().to_string())
            .collect();
        if items.len() >= 2 && items.iter().all(|s| !s.is_empty()) {
            return Some(items);
        }
        return None;
    }

    let single = strip_list_marker(lines[0]).trim();
    if single.is_empty() {
        return None;
    }
    let sentences = split_simple_sentences(single);
    if (2..=15).contains(&sentences.len()) {
        Some(sentences)
    } else {
        None
    }
}

fn split_simple_sentences(text: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut start = 0;
    let chars: Vec<(usize, char)> = text.char_indices().collect();
    for i in 0..chars.len() {
        if matches!(chars[i].1, '.' | '!' | '?') {
            let next_is_boundary = i + 1 == chars.len() || chars[i + 1].1.is_whitespace();
            if next_is_boundary {
                let end = chars[i].0 + chars[i].1.len_utf8();
                let seg = text[start..end].trim();
                if !seg.is_empty() {
                    out.push(seg.to_string());
                }
                start = end;
            }
        }
    }
    let tail = text[start..].trim();
    if !tail.is_empty() {
        out.push(tail.to_string());
    }
    out
}

fn formatting_as_list(text: &str, numbered: bool) -> Option<String> {
    let items = extract_list_items(text)?;
    let formatted = items
        .into_iter()
        .enumerate()
        .map(|(i, item)| {
            if numbered {
                format!("{}. {item}", i + 1)
            } else {
                format!("- {item}")
            }
        })
        .collect::<Vec<_>>()
        .join("\n");
    let output = SelectionTransformSupport::preserving_boundary_whitespace(text, &formatted);
    if output == text { None } else { Some(output) }
}

fn removing_bullets(text: &str) -> Option<String> {
    let result = text
        .split('\n')
        .map(strip_list_marker)
        .collect::<Vec<_>>()
        .join("\n");
    if result == text || result.trim().is_empty() {
        None
    } else {
        Some(result)
    }
}

fn joining_into_paragraph(
    text: &str,
    require_sentence_punctuation_for_bullets: bool,
) -> Option<String> {
    let lines: Vec<&str> = text.split('\n').collect();
    let non_empty: Vec<&str> = lines
        .iter()
        .map(|l| l.trim())
        .filter(|l| !l.is_empty())
        .collect();
    if non_empty.is_empty() {
        return None;
    }
    let had_list_markers = non_empty
        .iter()
        .any(|l| strip_list_marker(l).len() < l.len());
    if lines.len() < 2 && !had_list_markers {
        return None;
    }

    let cleaned: Vec<String> = non_empty
        .into_iter()
        .map(|l| strip_list_marker(l).trim().to_string())
        .filter(|s| !s.is_empty())
        .collect();
    if cleaned.is_empty() {
        return None;
    }

    if require_sentence_punctuation_for_bullets && had_list_markers && cleaned.len() >= 2 {
        let all_punct = cleaned[..cleaned.len() - 1]
            .iter()
            .all(|s| s.chars().last().is_some_and(|c| matches!(c, '.' | '!' | '?' | ':' | ';')));
        if !all_punct {
            return None;
        }
    }

    let joined = cleaned.join(" ").split_whitespace().collect::<Vec<_>>().join(" ");
    if joined.is_empty() {
        return None;
    }
    let output = SelectionTransformSupport::preserving_boundary_whitespace(text, &joined);
    if output == text { None } else { Some(output) }
}

// ---------------------------------------------------------------------------
// Single substitution fast-path
// ---------------------------------------------------------------------------

fn clean_operand(raw: &str) -> String {
    raw.trim()
        .trim_matches(|c: char| matches!(c, '"' | '\'' | '“' | '”' | '‘' | '’'))
        .trim()
        .to_string()
}

fn validate_pair(target: &str, replacement: &str) -> Option<(String, String)> {
    let t = clean_operand(target);
    let r = clean_operand(replacement);
    if t.is_empty()
        || r.is_empty()
        || BLOCKED_SUBSTITUTION_TARGETS.contains(&t.to_lowercase().as_str())
        || t.split_whitespace().count() > 3
        || r.split_whitespace().count() > 3
        || t.to_lowercase() == r.to_lowercase()
    {
        return None;
    }
    Some((t, r))
}

fn parse_single_substitution(command: &str) -> Option<(String, String)> {
    let lower = command.to_lowercase();

    // 1. "(use|say|write) <repl> instead of <target>"
    for lead in ["use ", "say ", "write "] {
        if let Some(rest) = lower.strip_prefix(lead) {
            if let Some(pos) = rest.find(" instead of ") {
                let start = lead.len();
                let repl = &command[start..start + pos];
                let target = &command[start + pos + " instead of ".len()..];
                return validate_pair(target, repl);
            }
        }
    }

    // 2. "instead of <target>, (say|use|write|put|to|make it)? <repl>"
    //    or "instead of <target> (say|use|write|put|to|make it) <repl>"
    if let Some(after_instead) = lower.strip_prefix("instead of ") {
        let offset = "instead of ".len();
        if let Some(comma) = after_instead.find(',') {
            let target = &command[offset..offset + comma];
            let mut repl = command[offset + comma + 1..].trim();
            let repl_lower = repl.to_lowercase();
            for kw in ["make it ", "say ", "use ", "write ", "put ", "to "] {
                if repl_lower.starts_with(kw) {
                    repl = repl[kw.len()..].trim();
                    break;
                }
            }
            return validate_pair(target, repl);
        }
        for sep in [" make it ", " say ", " use ", " write ", " put ", " to "] {
            if let Some(pos) = after_instead.find(sep) {
                let target = &command[offset..offset + pos];
                let repl = &command[offset + pos + sep.len()..];
                return validate_pair(target, repl);
            }
        }
        // Bare two-token form: "instead of <w1> <w2>"
        let parts: Vec<&str> = command[offset..].split_whitespace().collect();
        if parts.len() == 2 {
            return validate_pair(parts[0], parts[1]);
        }
        return None;
    }

    // 3. "(change|replace|swap|switch|rename) [the word|the name|it/this/that instead of] <target> (to|with|for|into|say|use|write) <repl>"
    for verb in ["change ", "replace ", "swap ", "switch ", "rename "] {
        if lower.starts_with(verb) {
            let mut offset = verb.len();
            let rest_lower = &lower[offset..];
            let mut had_instead = false;
            for opt in [
                "it instead of ",
                "this instead of ",
                "that instead of ",
                "instead of ",
                "the word ",
                "the name ",
            ] {
                if rest_lower.starts_with(opt) {
                    if opt.contains("instead of") {
                        had_instead = true;
                    }
                    offset += opt.len();
                    break;
                }
            }
            let body = &command[offset..];
            let body_lower = &lower[offset..];
            let seps: &[&str] = if had_instead {
                &[" to ", " with ", " for ", " into ", " say ", " use ", " write "]
            } else {
                &[" to ", " with ", " for ", " into "]
            };
            for sep in seps {
                if let Some(pos) = body_lower.find(sep) {
                    let target = &body[..pos];
                    let repl = &body[pos + sep.len()..];
                    if !had_instead && target.to_lowercase().contains("instead of") {
                        continue;
                    }
                    return validate_pair(target, repl);
                }
            }
        }
    }

    None
}

fn apply_single_substitution(target: &str, replacement: &str, selected_text: &str) -> Option<String> {
    let ranges = SelectionTransformSupport::find_all_phonetic_target_ranges(target, selected_text);
    if ranges.is_empty() {
        return None;
    }
    let distinct: HashSet<String> = ranges
        .iter()
        .map(|r| normalized_token_key(&selected_text[r.clone()]))
        .collect();
    if distinct.len() != 1 {
        return None;
    }

    let mut working = selected_text.to_string();
    for range in ranges.into_iter().rev() {
        let matched = working[range.clone()].to_string();
        let adjusted = mirror_casing(&matched, replacement);
        working.replace_range(range, &adjusted);
    }
    if working == selected_text {
        None
    } else {
        Some(working)
    }
}

fn mirror_casing(matched: &str, replacement: &str) -> String {
    let letter_count = matched.chars().filter(|c| c.is_alphabetic()).count();
    if letter_count >= 2
        && matched == matched.to_uppercase()
        && matched != matched.to_lowercase()
    {
        return replacement.to_uppercase();
    }
    if matched.chars().next().is_some_and(|c| c.is_uppercase())
        && replacement.chars().next().is_some_and(|c| c.is_lowercase())
    {
        let mut rep_chars = replacement.chars();
        let first = rep_chars.next().unwrap();
        let rest = rep_chars.as_str();
        if !rest.chars().any(|c| c.is_uppercase()) {
            let upper: String = first.to_uppercase().collect();
            return format!("{upper}{rest}");
        }
    }
    replacement.to_string()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn extracts_command_safe_transcript() {
        assert_eq!(
            SelectionTransformSupport::command_safe_transcript(
                "<|en|> Um, make this bullet points",
                "make this\n- points"
            ),
            "Make this bullet points"
        );
        assert_eq!(
            SelectionTransformSupport::command_safe_transcript(
                "<|en|> um make bullet point",
                "Make"
            ),
            "make bullet point"
        );
    }

    #[test]
    fn extracts_surrounding_context_safely() {
        let field = "Intro sentence here. Target text to edit. Trailing sentence here.";
        let ctx = SelectionTransformSupport::surrounding_context(
            Some(field),
            "Target text to edit.",
            None,
            250,
        );
        assert_eq!(ctx.before.as_deref(), Some("Intro sentence here. "));
        assert_eq!(ctx.after.as_deref(), Some(" Trailing sentence here."));
    }

    #[test]
    fn fast_paths_handle_case_lists_dashes_emojis_and_sort() {
        let up = SelectionTransformSupport::apply_local_fast_path("can you make this uppercase please?", "hello world").unwrap();
        assert_eq!(up.text, "HELLO WORLD");
        assert_eq!(up.kind, "case");

        let title = SelectionTransformSupport::apply_local_fast_path("title case", "the art of API design").unwrap();
        assert_eq!(title.text, "The Art of API Design");

        let dashes = SelectionTransformSupport::apply_local_fast_path("remove em dashes", "fast — reliable").unwrap();
        assert_eq!(dashes.text, "fast, reliable");
        assert_eq!(dashes.kind, "remove_dashes");

        let emojis = SelectionTransformSupport::apply_local_fast_path("no emojis", "Ship it 🚀 today!").unwrap();
        assert_eq!(emojis.text, "Ship it today!");
        assert_eq!(emojis.kind, "remove_emojis");

        let sorted = SelectionTransformSupport::apply_local_fast_path("sort alphabetically", "- Zebra\n- Apple\n- Mango").unwrap();
        assert_eq!(sorted.text, "- Apple\n- Mango\n- Zebra");
        assert_eq!(sorted.kind, "sort_lines");

        let bullets = SelectionTransformSupport::apply_local_fast_path("make this a bullet list", "Milk\nEggs").unwrap();
        assert_eq!(bullets.text, "- Milk\n- Eggs");
        assert_eq!(bullets.kind, "bullet_list");

        let unbullet = SelectionTransformSupport::apply_local_fast_path("remove bullets", "- Milk\n- Eggs").unwrap();
        assert_eq!(unbullet.text, "Milk\nEggs");
    }

    #[test]
    fn fast_path_substitution_supports_homophones_and_casing() {
        let res = SelectionTransformSupport::apply_local_fast_path(
            "change high to hello",
            "Hi team, let's start.",
        )
        .unwrap();
        assert_eq!(res.text, "Hello team, let's start.");
        assert_eq!(res.kind, "substitution");

        // Chained commands defer to LLM
        assert!(SelectionTransformSupport::apply_local_fast_path(
            "make this uppercase and remove emojis",
            "hello 🚀"
        )
        .is_none());
    }

    #[test]
    fn selection_guards_block_attachments_passive_urls_and_xml_leaks() {
        assert!(SelectionTransformSupport::is_attachment_only_selection(
            "\u{FFFC}\u{2800}\u{200B}  \u{FEFF}"
        ));
        assert!(!SelectionTransformSupport::is_attachment_only_selection(
            "\u{FFFC} hello"
        ));
        assert_eq!(
            SelectionTransformSupport::apply_local_fast_path(
                "uppercase",
                "\u{FFFC}\u{200B} hello"
            )
            .unwrap()
            .text,
            " HELLO"
        );
        assert!(SelectionTransformSupport::apply_local_fast_path(
            "uppercase",
            "\u{FFFC}\u{2800}"
        )
        .is_none());

        assert!(SelectionTransformSupport::is_passive_single_url_selection(
            "https://example.com/docs/v1?x=1"
        ));
        assert!(SelectionTransformSupport::is_passive_single_url_selection(
            "www.onresonant.com"
        ));
        assert!(!SelectionTransformSupport::is_passive_single_url_selection(
            "See https://example.com for details"
        ));

        assert!(SelectionTransformSupport::contains_prompt_xml_leak(
            "Here is <selected_text>foo</selected_text>"
        ));
        assert!(!SelectionTransformSupport::contains_prompt_xml_leak(
            "Regular edited prose."
        ));
    }
}
