//! Final text formatting, smart bullet/numbered list detection, line-break flattening,
//! and high-confidence English question inference.
//!
//! Mirrors:
//! - `Sources/Resonant/TextProcessing/TextFormatter.swift`
//! - `Sources/Resonant/TextProcessing/QuestionInference.swift`

use serde::{Deserialize, Serialize};
use std::collections::HashSet;
use std::ops::Range;

/// Learned opening-case policy.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum OpeningCasePolicy {
    #[default]
    Inherit,
    SentenceCase,
    Lowercase,
}

/// Learned list-markers policy.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ListMarkersPolicy {
    #[default]
    Inherit,
    Require,
    Omit,
}

/// Learned trailing-period policy.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TrailingPeriodPolicy {
    #[default]
    Inherit,
    Require,
    Omit,
}

/// Structured learned style policy retained separately from surface defaults.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct StylePolicy {
    #[serde(default)]
    pub opening_case: OpeningCasePolicy,
    #[serde(default)]
    pub list_markers: ListMarkersPolicy,
    #[serde(default)]
    pub trailing_period: TrailingPeriodPolicy,
}

impl StylePolicy {
    pub const INHERIT: Self = Self {
        opening_case: OpeningCasePolicy::Inherit,
        list_markers: ListMarkersPolicy::Inherit,
        trailing_period: TrailingPeriodPolicy::Inherit,
    };
}

/// Classifies ordinary declarative trailing-period opportunity.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum OrdinaryTrailingPeriodState {
    Present,
    Absent,
    Inapplicable,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum PunctuationSpacing {
    Closed,
    French,
}

impl PunctuationSpacing {
    fn from_language(language: Option<&str>) -> Self {
        match language {
            Some(lang) if lang.to_lowercase().starts_with("fr") => Self::French,
            _ => Self::Closed,
        }
    }
}

const TERMINAL_PUNCTUATION: &[char] = &[
    '.', '!', '?', ',', ':', ';', '…', ')', ']', '"', '\'', '”', '’', '—', '-',
];

const CONTINUATION_WORDS: &[&str] = &[
    // Articles / determiners
    "a", "an", "the", "this", "that", "these", "those", "my", "your", "his", "her", "its", "our",
    "their", "some", "any", "no", "every", // Prepositions
    "to", "for", "in", "on", "at", "by", "with", "from", "of", "about", "into", "onto", "upon",
    "over", "under", "between", "through", "during", "before", "after", "without", "within",
    "among", // Conjunctions
    "and", "but", "or", "nor", "so", "yet", "because", "since", "while", "although", "though",
    "if", "unless", "until", "whether", // Relative / subordinating
    "which", "who", "whom", "whose", "when", "where", "how",
    // Auxiliary / linking verbs
    "is", "are", "was", "were", "be", "been", "being", "have", "has", "had", "do", "does", "did",
    "will", "would", "shall", "should", "can", "could", "may", "might", "must",
    // Common mid-sentence modifiers
    "not", "also", "just", "very", "really", "then", "than",
];

const AUXILIARY_VERBS: &[&str] = &[
    "is", "are", "was", "were", "have", "has", "had", "do", "does", "did", "will", "would", "can",
    "could", "should", "may", "might", "shall", "must",
];

struct ListDetection {
    preamble: Option<String>,
    items: Vec<String>,
    numbers: Option<Vec<usize>>,
}

/// Final text formatting pass (spacing, auto-bullet/numbered lists, capitalization,
/// trailing punctuation, and single-line flattening).
pub struct TextFormatter;

impl TextFormatter {
    pub fn finalize(
        text: &str,
        bullet_points_enabled: bool,
        ensure_trailing_punctuation: bool,
        capitalize_leading_letters: bool,
        language: Option<&str>,
    ) -> String {
        Self::finalize_for_sender(
            text,
            bullet_points_enabled,
            ensure_trailing_punctuation,
            capitalize_leading_letters,
            language,
            None,
        )
    }

    pub fn finalize_for_sender(
        text: &str,
        bullet_points_enabled: bool,
        ensure_trailing_punctuation: bool,
        capitalize_leading_letters: bool,
        language: Option<&str>,
        known_sender: Option<&str>,
    ) -> String {
        let spacing = PunctuationSpacing::from_language(language);
        let normalized = normalized_spacing(text, spacing);
        if normalized.is_empty() {
            return normalized;
        }

        // Explicit line structure skips list heuristics.
        if normalized.contains('\n') {
            let mut result = if capitalize_leading_letters {
                capitalized_line_leads(&normalized)
            } else {
                normalized
            };
            if ensure_trailing_punctuation {
                result = ensured_trailing_punctuation_for_sender(&result, known_sender);
            }
            return result;
        }

        if bullet_points_enabled {
            if let Some(list) = smart_bullet_list(&normalized, spacing, capitalize_leading_letters) {
                return list;
            }
        }

        let mut result = if capitalize_leading_letters {
            capitalized_leading_letter(&normalized)
        } else {
            normalized
        };

        if ensure_trailing_punctuation {
            result = ensured_trailing_punctuation_for_sender(&result, known_sender);
        }

        result
    }

    pub fn has_automatic_list_opportunity(text: &str) -> bool {
        let normalized = normalized_spacing(text, PunctuationSpacing::Closed);
        if normalized.is_empty() || normalized.contains('\n') {
            return false;
        }
        smart_list_items(&normalized).is_some()
    }

    pub fn has_list_markers(text: &str) -> bool {
        let count = text
            .split('\n')
            .filter(|line| line_has_list_marker(line))
            .count();
        count >= 2
    }

    pub fn has_list_marker_opportunity(text: &str) -> bool {
        Self::has_list_markers(text) || Self::has_automatic_list_opportunity(text)
    }

    pub fn is_continuation_word(word: &str) -> bool {
        let lower = word.to_lowercase();
        CONTINUATION_WORDS.contains(&lower.as_str())
    }

    pub fn ordinary_trailing_period_state(text: &str) -> OrdinaryTrailingPeriodState {
        let trimmed = text.trim();
        if trimmed.is_empty() || Self::has_list_markers(trimmed) {
            return OrdinaryTrailingPeriodState::Inapplicable;
        }
        if let Some(final_sentence) = QuestionInference::final_semantic_sentence(trimmed) {
            if QuestionInference::is_question(&final_sentence) {
                return OrdinaryTrailingPeriodState::Inapplicable;
            }
        }
        if trimmed.ends_with('.') && !trimmed.ends_with("..") {
            return OrdinaryTrailingPeriodState::Present;
        }
        let Some(last_char) = trimmed.chars().last() else {
            return OrdinaryTrailingPeriodState::Inapplicable;
        };
        if TERMINAL_PUNCTUATION.contains(&last_char) {
            return OrdinaryTrailingPeriodState::Inapplicable;
        }
        let Some(last_word) = trimmed.split_whitespace().last() else {
            return OrdinaryTrailingPeriodState::Inapplicable;
        };
        if Self::is_continuation_word(last_word) {
            return OrdinaryTrailingPeriodState::Inapplicable;
        }
        OrdinaryTrailingPeriodState::Absent
    }

    /// Collapses multi-line text for single-line targets: strips list markers and
    /// joins lines with `"; "` (or `" "` after `.!?…:`).
    pub fn flattened_line_breaks(text: &str) -> String {
        if !text.contains('\n') {
            return text.to_string();
        }
        let lines: Vec<String> = text
            .split('\n')
            .map(|line| strip_list_marker(line).trim().to_string())
            .filter(|line| !line.is_empty())
            .collect();

        let mut out = String::new();
        for (idx, line) in lines.iter().enumerate() {
            out.push_str(line);
            if idx + 1 >= lines.len() {
                break;
            }
            if line
                .chars()
                .last()
                .is_some_and(|c| matches!(c, '.' | '!' | '?' | '…' | ':'))
            {
                out.push(' ');
            } else {
                out.push_str("; ");
            }
        }
        out
    }
}

pub(crate) fn line_has_list_marker(line: &str) -> bool {
    strip_list_marker(line).len() < line.trim_start_matches([' ', '\t']).len()
}

pub(crate) fn strip_list_marker(line: &str) -> &str {
    let trimmed = line.trim_start_matches([' ', '\t']);
    // Unordered bullet: `- `, `* `, `+ `, `• `, `· `
    for prefix in ["- ", "* ", "+ ", "• ", "· "] {
        if let Some(rest) = trimmed.strip_prefix(prefix) {
            return rest.trim_start_matches([' ', '\t']);
        }
    }
    if let Some(rest) = trimmed.strip_prefix(['-', '*', '+', '•', '·']) {
        if rest.starts_with('\t') {
            return rest.trim_start_matches([' ', '\t']);
        }
    }
    // Numbered marker: `\d+[.)][ \t]+`
    let digit_end = trimmed
        .bytes()
        .take_while(|b| b.is_ascii_digit())
        .count();
    if digit_end > 0 && digit_end < trimmed.len() {
        let after_digits = &trimmed[digit_end..];
        if let Some(after_delim) = after_digits.strip_prefix(['.', ')']) {
            if after_delim.starts_with([' ', '\t']) {
                return after_delim.trim_start_matches([' ', '\t']);
            }
        }
    }
    line
}

fn smart_bullet_list(
    text: &str,
    spacing: PunctuationSpacing,
    capitalize_leading_letters: bool,
) -> Option<String> {
    let detection = smart_list_items(text)?;
    let format_lead = |segment: &str| -> String {
        if capitalize_leading_letters {
            capitalized_leading_letter(segment)
        } else {
            segment.to_string()
        }
    };
    let lines: Vec<String> = if let Some(numbers) = detection.numbers {
        numbers
            .into_iter()
            .zip(detection.items)
            .map(|(num, item)| format!("{num}. {}", format_lead(&normalized_spacing(&item, spacing))))
            .collect()
    } else {
        detection
            .items
            .into_iter()
            .map(|item| format!("- {}", format_lead(&normalized_spacing(&item, spacing))))
            .collect()
    };
    let body = lines.join("\n");
    if let Some(preamble) = detection.preamble {
        Some(format!("{}\n{}", format_lead(&preamble), body))
    } else {
        Some(body)
    }
}

fn smart_list_items(text: &str) -> Option<ListDetection> {
    if let Some(res) = ordinal_sequence_items(text) {
        if res.items.len() >= 2 {
            return Some(res);
        }
    }
    if let Some(res) = number_prefix_items(text) {
        if res.items.len() >= 2 {
            return Some(res);
        }
    }
    if let Some(items) = comma_list_items(text) {
        if items.len() >= 3 {
            return Some(ListDetection {
                preamble: None,
                items,
                numbers: None,
            });
        }
    }
    None
}

fn ordinal_value(token_lower: &str) -> Option<usize> {
    match token_lower {
        "first" | "1st" => Some(1),
        "second" | "2nd" => Some(2),
        "third" | "3rd" => Some(3),
        "fourth" => Some(4),
        "fifth" => Some(5),
        "sixth" => Some(6),
        "seventh" => Some(7),
        "eighth" => Some(8),
        "ninth" => Some(9),
        "tenth" => Some(10),
        other => {
            let num_part = other.strip_suffix("th")?;
            if !num_part.is_empty() && num_part.bytes().all(|b| b.is_ascii_digit()) {
                num_part.parse::<usize>().ok()
            } else {
                None
            }
        }
    }
}

fn cardinal_prefix_value(word_lower: &str) -> Option<usize> {
    match word_lower {
        "one" => Some(1),
        "two" => Some(2),
        "three" => Some(3),
        "four" => Some(4),
        "five" => Some(5),
        "six" => Some(6),
        "seven" => Some(7),
        "eight" => Some(8),
        "nine" => Some(9),
        "ten" => Some(10),
        other if !other.is_empty() && other.bytes().all(|b| b.is_ascii_digit()) => {
            other.parse::<usize>().ok()
        }
        _ => None,
    }
}

fn word_spans(text: &str) -> Vec<(Range<usize>, String)> {
    let mut spans = Vec::new();
    let mut start: Option<usize> = None;
    for (idx, ch) in text.char_indices() {
        if ch.is_alphanumeric() || ch == '_' {
            if start.is_none() {
                start = Some(idx);
            }
        } else if let Some(s) = start.take() {
            spans.push((s..idx, text[s..idx].to_lowercase()));
        }
    }
    if let Some(s) = start {
        spans.push((s..text.len(), text[s..].to_lowercase()));
    }
    spans
}

fn ordinal_sequence_items(text: &str) -> Option<ListDetection> {
    let spans = word_spans(text);
    let matches: Vec<(Range<usize>, usize, String)> = spans
        .into_iter()
        .filter_map(|(r, lower)| ordinal_value(&lower).map(|v| (r, v, lower)))
        .filter(|(r, _, _)| {
            !crate::text_processing::itn::ITNProcessor::is_calendar_date_ordinal(r.clone(), text)
        })
        .collect();

    if matches.len() < 2 {
        return None;
    }
    let distinct: HashSet<&str> = matches.iter().map(|(_, _, l)| l.as_str()).collect();
    if distinct.len() < 2 {
        return None;
    }

    let markers: Vec<(Range<usize>, usize)> =
        matches.into_iter().map(|(r, v, _)| (r, v)).collect();
    marker_list_items(text, &markers)
}

fn number_prefix_items(text: &str) -> Option<ListDetection> {
    let spans = word_spans(text);
    let mut markers = Vec::new();
    let mut i = 0;
    while i + 1 < spans.len() {
        if spans[i].1 == "number" {
            let gap = &text[spans[i].0.end..spans[i + 1].0.start];
            if !gap.is_empty() && gap.chars().all(|c| c.is_whitespace()) {
                if let Some(val) = cardinal_prefix_value(&spans[i + 1].1) {
                    markers.push((spans[i].0.start..spans[i + 1].0.end, val));
                    i += 2;
                    continue;
                }
            }
        }
        i += 1;
    }
    if markers.len() < 2 {
        return None;
    }
    marker_list_items(text, &markers)
}

fn marker_list_items(text: &str, markers: &[(Range<usize>, usize)]) -> Option<ListDetection> {
    let mut preamble_text = None;
    let preamble_end = markers[0].0.start;
    if preamble_end > 0 {
        let preamble = text[..preamble_end].trim();
        let word_count = preamble
            .split_whitespace()
            .filter(|w| w.chars().any(|c| c.is_alphabetic()))
            .count();
        if word_count > 3 {
            return None;
        }
        if !preamble.is_empty() {
            preamble_text = Some(preamble.to_string());
        }
    }

    let mut items = Vec::new();
    let mut numbers = Vec::new();
    for (i, (range, value)) in markers.iter().enumerate() {
        let content_start = range.end;
        let content_end = if i + 1 < markers.len() {
            markers[i + 1].0.start
        } else {
            text.len()
        };
        if content_start > content_end {
            continue;
        }
        let cleaned = clean_bullet_item(&text[content_start..content_end]);
        if cleaned.is_empty() {
            return None;
        }
        items.push(cleaned);
        numbers.push(*value);
    }

    if items.len() < 2 {
        return None;
    }
    Some(ListDetection {
        preamble: preamble_text,
        items,
        numbers: Some(numbers),
    })
}

fn comma_list_items(text: &str) -> Option<Vec<String>> {
    let segments: Vec<&str> = text.split(',').map(str::trim).collect();
    if segments.len() < 4 {
        return None;
    }
    if segments
        .iter()
        .any(|s| s.split(' ').filter(|w| !w.is_empty()).count() > 7)
    {
        return None;
    }
    let total_words: usize = segments
        .iter()
        .map(|s| s.split(' ').filter(|w| !w.is_empty()).count())
        .sum();
    if total_words < 8 {
        return None;
    }

    let qualifying = segments
        .iter()
        .filter(|seg| {
            let words: Vec<&str> = seg.split(' ').filter(|w| !w.is_empty()).collect();
            if !(2..=5).contains(&words.len()) {
                return false;
            }
            !contains_auxiliary_verb(seg)
        })
        .count();

    let threshold = ((segments.len() as f64) * 0.8).ceil() as usize;
    if qualifying < threshold || qualifying < 4 {
        return None;
    }

    Some(
        segments
            .into_iter()
            .filter(|s| !s.is_empty())
            .map(str::to_string)
            .collect(),
    )
}

fn contains_auxiliary_verb(segment: &str) -> bool {
    word_spans(segment)
        .iter()
        .any(|(_, lower)| AUXILIARY_VERBS.contains(&lower.as_str()))
}

fn clean_bullet_item(item: &str) -> String {
    let mut s = item.trim();
    loop {
        let next = s
            .trim_start_matches(|c: char| matches!(c, '-' | '*' | '•' | ',' | '.' | ':' | ';'))
            .trim_start();
        if next.len() == s.len() {
            break;
        }
        s = next;
    }
    s.trim().to_string()
}

fn normalized_spacing(text: &str, spacing: PunctuationSpacing) -> String {
    // Process line by line to preserve intentional newlines while collapsing spaces.
    let mut normalized_lines = Vec::new();
    for raw_line in text.split('\n') {
        let mut line = collapse_line_spaces(raw_line);
        line = fix_punctuation_spacing(&line, spacing);
        line = fix_opening_bracket_spacing(&line);
        line = collapse_line_spaces(&line);
        normalized_lines.push(line.trim_matches([' ', '\t']).to_string());
    }

    let joined = normalized_lines.join("\n");
    // Collapse 3+ newlines to \n\n
    let mut out = String::with_capacity(joined.len());
    let mut nl_run = 0usize;
    for ch in joined.chars() {
        if ch == '\n' {
            nl_run += 1;
            if nl_run <= 2 {
                out.push('\n');
            }
        } else {
            nl_run = 0;
            out.push(ch);
        }
    }
    out.trim().to_string()
}

fn collapse_line_spaces(line: &str) -> String {
    let mut out = String::with_capacity(line.len());
    let mut prev_space = false;
    for ch in line.chars() {
        if ch == ' ' || ch == '\t' {
            if !prev_space {
                out.push(' ');
                prev_space = true;
            }
        } else {
            prev_space = false;
            out.push(ch);
        }
    }
    out
}

fn fix_punctuation_spacing(line: &str, spacing: PunctuationSpacing) -> String {
    let chars: Vec<char> = line.chars().collect();
    let mut out = String::with_capacity(line.len());
    let mut i = 0;
    while i < chars.len() {
        if chars[i] == ' ' || chars[i] == '\t' {
            let mut j = i;
            while j < chars.len() && (chars[j] == ' ' || chars[j] == '\t') {
                j += 1;
            }
            if j < chars.len() {
                let next = chars[j];
                match spacing {
                    PunctuationSpacing::Closed
                        if matches!(next, ',' | '.' | ';' | ':' | '!' | '?') =>
                    {
                        i = j;
                        continue;
                    }
                    PunctuationSpacing::French if matches!(next, ',' | '.') => {
                        i = j;
                        continue;
                    }
                    PunctuationSpacing::French if matches!(next, ';' | ':' | '!' | '?') => {
                        out.push(' ');
                        i = j;
                        continue;
                    }
                    _ => {}
                }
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

fn fix_opening_bracket_spacing(line: &str) -> String {
    let chars: Vec<char> = line.chars().collect();
    let mut out = String::with_capacity(line.len());
    let mut i = 0;
    while i < chars.len() {
        out.push(chars[i]);
        if matches!(chars[i], '(' | '[' | '{') {
            i += 1;
            while i < chars.len() && (chars[i] == ' ' || chars[i] == '\t') {
                i += 1;
            }
        } else {
            i += 1;
        }
    }
    out
}

pub(crate) fn ensured_trailing_punctuation_for_sender(
    text: &str,
    known_sender: Option<&str>,
) -> String {
    let trimmed = text.trim_end();
    let Some(last_char) = trimmed.chars().last() else {
        return text.to_string();
    };
    if TERMINAL_PUNCTUATION.contains(&last_char) {
        return text.to_string();
    }
    if let Some(last_line) = trimmed.split('\n').last() {
        if line_has_list_marker(last_line) {
            return text.to_string();
        }
    }
    if crate::text_processing::writing_style::ends_with_email_closing_block_for_sender(
        trimmed,
        known_sender,
    ) {
        return text.to_string();
    }
    if let Some(last_word) = trimmed.split_whitespace().last() {
        if TextFormatter::is_continuation_word(last_word) {
            return text.to_string();
        }
    }
    format!("{trimmed}.")
}

fn capitalized_line_leads(text: &str) -> String {
    text.split('\n')
        .map(|line| {
            if let Some(rest) = line.strip_prefix("- ") {
                format!("- {}", capitalized_leading_letter(rest))
            } else {
                capitalized_leading_letter(line)
            }
        })
        .collect::<Vec<_>>()
        .join("\n")
}

pub(crate) fn capitalized_leading_letter(text: &str) -> String {
    if crate::text_processing::writing_style::should_skip_sentence_case_opening(text) {
        return text.to_string();
    }
    let mut chars = text.chars();
    let Some(first) = chars.next() else {
        return String::new();
    };
    if first.is_alphabetic() && first.is_lowercase() {
        let upper: String = first.to_uppercase().collect();
        format!("{upper}{}", chars.as_str())
    } else {
        text.to_string()
    }
}

// ---------------------------------------------------------------------------
// QuestionInference
// ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
pub(crate) struct QToken {
    pub(crate) value: String,
    pub(crate) begins_with_uppercase: bool,
}

const WH_OPENERS: &[&str] = &[
    "what", "where", "when", "why", "who", "whom", "whose", "which", "how",
];
const WH_SUBJECT_OPENERS: &[&str] = &["what", "who", "which"];
const WH_SUBJECT_PREDICATES: &[&str] = &[
    "arrived", "broke", "called", "changed", "failed", "happened", "joined", "left", "lost",
    "started", "stopped", "won",
];
const WH_NOUN_HEAD_OPENERS: &[&str] = &["what", "which", "whose"];
const WH_NOUN_HEADS: &[&str] = &[
    "build", "color", "date", "day", "file", "kind", "name", "option", "result", "team", "time",
    "turn", "type", "version",
];
const HOW_MODIFIERS: &[&str] = &["far", "long", "many", "much", "often", "old", "soon"];
const SUBJECT_PRONOUNS: &[&str] = &["i", "you", "we", "they", "he", "she", "it"];
const SUBJECT_STARTERS: &[&str] = &[
    "i", "you", "we", "they", "he", "she", "it", "the", "this", "that", "these", "those", "anyone",
    "anybody", "everyone", "everybody", "someone", "somebody", "nobody", "nothing", "something",
    "there", "each", "either", "neither", "all", "both", "some", "any", "my", "your", "his", "her",
    "its", "our", "their",
];
const COPULA_AUXILIARIES: &[&str] = &["is", "are", "was", "were", "am"];
const DIRECT_AUXILIARIES: &[&str] = &[
    "is", "are", "was", "were", "am", "can", "could", "will", "would", "shall", "should", "might",
    "must",
];
const DO_AUXILIARIES: &[&str] = &["do", "does", "did"];
const HAVE_AUXILIARIES: &[&str] = &["have", "has", "had"];
const NEGATIVE_DO_AUXILIARIES: &[&str] = &["don't", "doesn't", "didn't"];
const OTHER_NEGATIVE_AUXILIARIES: &[&str] = &[
    "isn't", "aren't", "wasn't", "weren't", "can't", "couldn't", "won't", "wouldn't", "shouldn't",
    "haven't", "hasn't",
];
const EMBEDDED_MAIN_PREDICATES: &[&str] = &[
    "is", "are", "was", "were", "depend", "depends", "determine", "determines", "deserve",
    "deserves", "get", "gets", "help", "helps", "matter", "matters", "mean", "means", "qualify",
    "qualifies", "change", "changes", "receive", "receives", "remain", "remains", "vary", "varies",
    "win", "wins",
];
const TAG_ENDINGS: &[&str] = &["right", "correct", "okay", "ok", "yeah"];
const MAY_PERMISSION_IMPOSSIBLE_CONTINUATIONS: &[&str] = &[
    "need", "needed", "want", "wanted", "am", "was", "were", "will", "would", "can", "could",
    "should", "might", "must", "just", "also", "already", "actually", "never", "don't", "didn't",
    "won't", "can't", "couldn't", "wouldn't", "said", "told", "thought", "knew", "figured",
    "guessed",
];
const TITLE_ABBREVIATIONS: &[&str] = &["dr", "jr", "mr", "mrs", "ms", "prof", "sr", "st"];
const CONTINUATION_ABBREVIATIONS: &[&str] = &[
    "co", "dept", "e.g", "etc", "fig", "i.e", "inc", "ltd", "vs",
];

/// Infers high-confidence English questions from sentence shape.
pub struct QuestionInference;

impl QuestionInference {
    pub fn apply(text: &str, append_when_unterminated: bool) -> String {
        let mut result = text.to_string();
        let ranges = semantic_sentence_ranges(&result);

        for range in ranges.into_iter().rev() {
            let sentence = result[range.clone()].to_string();
            if !sentence.ends_with('.') || sentence.ends_with("..") {
                continue;
            }
            if !Self::is_question(&sentence) {
                continue;
            }
            let period_start = range.end - 1;
            if is_protected_abbreviation_period(period_start, &result) {
                result.insert(range.end, '?');
            } else {
                result.replace_range(period_start..range.end, "?");
            }
        }

        if append_when_unterminated {
            if let Some(last) = result.chars().last() {
                if last.is_alphanumeric() {
                    if let Some(final_sentence) = Self::final_semantic_sentence(&result) {
                        if Self::is_question(&final_sentence) {
                            result.push('?');
                        }
                    }
                }
            }
        }

        result
    }

    pub fn final_semantic_sentence(text: &str) -> Option<String> {
        semantic_sentence_ranges(text)
            .last()
            .map(|r| text[r.clone()].to_string())
    }

    pub fn semantic_sentences(text: &str) -> Vec<String> {
        semantic_sentence_ranges(text)
            .into_iter()
            .map(|r| text[r].to_string())
            .collect()
    }

    pub fn is_question(sentence: &str) -> bool {
        let body = sentence_body(sentence);
        let tokens = question_tokens(body);
        let Some(first) = tokens.first().map(|t| t.value.as_str()) else {
            return false;
        };

        if is_tag_question(body, &tokens) {
            return true;
        }
        if WH_OPENERS.contains(&first) {
            return is_wh_question(body, &tokens);
        }
        is_auxiliary_question(&tokens)
    }

    pub(crate) fn question_tokens(sentence: &str) -> Vec<QToken> {
        question_tokens(sentence)
    }

    pub(crate) fn is_ambiguous_bare_do_question_candidate(sentence: &str) -> bool {
        super::question_guard::is_ambiguous_bare_do_question_candidate(sentence)
    }

    pub(crate) fn is_narrative_did_statement(sentence: &str) -> bool {
        super::question_guard::is_narrative_did_statement(sentence)
    }
}

fn is_wh_auxiliary(word: &str) -> bool {
    DIRECT_AUXILIARIES.contains(&word)
        || DO_AUXILIARIES.contains(&word)
        || HAVE_AUXILIARIES.contains(&word)
        || NEGATIVE_DO_AUXILIARIES.contains(&word)
        || OTHER_NEGATIVE_AUXILIARIES.contains(&word)
        || word == "may"
}

fn is_auxiliary_question(tokens: &[QToken]) -> bool {
    if tokens.len() < 2 {
        return false;
    }
    let first = tokens[0].value.as_str();
    let second = &tokens[1];

    if first == "may" {
        if second.value != "i" && second.value != "we" {
            return false;
        }
        if tokens.len() >= 3
            && MAY_PERMISSION_IMPOSSIBLE_CONTINUATIONS.contains(&tokens[2].value.as_str())
        {
            return false;
        }
        return true;
    }
    if matches!(first, "doesn't" | "didn't" | "has") {
        // "Don't you forget..." is commonly an emphatic imperative and falls through;
        // "doesn't"/"didn't"/"has" with subject + predicate are clearer inversions.
        if tokens.len() < 3 {
            return false;
        }
        return has_subject_evidence(second, tokens.len(), first);
    }
    if first == "do" {
        // Bare "do" opens everyday imperatives ("Do the work.", "Do that.", "Do it now.").
        return super::question_guard::BARE_DO_SUBJECT_PRONOUNS.contains(&second.value.as_str());
    }
    if DO_AUXILIARIES.contains(&first) {
        return super::question_guard::is_non_bare_do_question(tokens);
    }
    if matches!(first, "have" | "had") {
        // Keeps "Have you tried..." while rejecting fragments like "Had the meeting earlier."
        return SUBJECT_PRONOUNS.contains(&second.value.as_str()) && second.value != "it";
    }
    if OTHER_NEGATIVE_AUXILIARIES.contains(&first) || DIRECT_AUXILIARIES.contains(&first) {
        return has_subject_evidence(second, tokens.len(), first);
    }
    false
}

fn is_wh_question(body: &str, tokens: &[QToken]) -> bool {
    if tokens.len() < 2 {
        return false;
    }
    let first = tokens[0].value.as_str();
    let second = tokens[1].value.as_str();

    if is_wh_auxiliary(second) {
        if tokens.len() < 3 {
            return false;
        }
        if matches!(first, "how" | "when" | "where" | "why") {
            let min_count = if COPULA_AUXILIARIES.contains(&second) {
                3
            } else {
                4
            };
            if tokens.len() < min_count || !has_subject_evidence(&tokens[2], tokens.len(), second) {
                return false;
            }
        } else if first == "which" {
            return super::question_guard::is_inverted_which_question(body, tokens, second)
                && !has_embedded_main_predicate(tokens, 3);
        } else if WH_SUBJECT_OPENERS.contains(&first)
            && !has_subject_evidence(&tokens[2], tokens.len(), second)
            && has_plausible_embedded_matrix_predicate(tokens, 3)
        {
            return false;
        }
        return !has_embedded_main_predicate(tokens, 3);
    }

    if WH_NOUN_HEAD_OPENERS.contains(&first)
        && tokens.len() >= 4
        && WH_NOUN_HEADS.contains(&second)
        && is_wh_auxiliary(&tokens[2].value)
    {
        return !has_embedded_main_predicate(tokens, 4);
    }

    if first == "how" && HOW_MODIFIERS.contains(&second) {
        if tokens.len() >= 4
            && is_wh_auxiliary(&tokens[2].value)
            && has_subject_evidence(&tokens[3], tokens.len(), &tokens[2].value)
        {
            return !has_embedded_main_predicate(tokens, 4);
        }
        if tokens.len() >= 5 && is_wh_auxiliary(&tokens[3].value) {
            return !has_embedded_main_predicate(tokens, 5);
        }
    }

    if WH_SUBJECT_OPENERS.contains(&first) {
        if !SUBJECT_STARTERS.contains(&second)
            && WH_SUBJECT_PREDICATES.contains(&second)
            && !has_embedded_main_predicate(tokens, 2)
        {
            return true;
        }
    }

    false
}

fn has_embedded_main_predicate(tokens: &[QToken], start: usize) -> bool {
    if start >= tokens.len() {
        return false;
    }
    tokens[start..]
        .iter()
        .any(|t| EMBEDDED_MAIN_PREDICATES.contains(&t.value.as_str()) || is_wh_auxiliary(&t.value))
}

fn has_plausible_embedded_matrix_predicate(tokens: &[QToken], start: usize) -> bool {
    if start >= tokens.len() {
        return false;
    }
    for idx in start..tokens.len() {
        let val = tokens[idx].value.as_str();
        if EMBEDDED_MAIN_PREDICATES.contains(&val) || is_wh_auxiliary(val) {
            return true;
        }
        if idx + 1 < tokens.len()
            && val.chars().count() >= 3
            && (val.ends_with('s') || val.ends_with("ed"))
        {
            return true;
        }
    }
    false
}

pub(crate) fn has_subject_evidence(token: &QToken, token_count: usize, auxiliary: &str) -> bool {
    if SUBJECT_STARTERS.contains(&token.value.as_str()) {
        return true;
    }
    if token_count < 3 || !token.begins_with_uppercase {
        return false;
    }
    auxiliary != "will" && auxiliary != "would"
}

fn is_tag_question(body: &str, tokens: &[QToken]) -> bool {
    let Some(last) = tokens.last().map(|t| t.value.as_str()) else {
        return false;
    };
    if !TAG_ENDINGS.contains(&last) || tokens.len() < 2 {
        return false;
    }
    let trimmed = body.trim_end();
    let lower = trimmed.to_lowercase();
    let Some(before_tag) = lower.strip_suffix(last) else {
        return false;
    };
    before_tag.trim_end().ends_with(',')
}

pub(crate) fn sentence_body(sentence: &str) -> &str {
    let mut body = sentence.trim();
    if let Some(last) = body.chars().last() {
        if matches!(last, '.' | '!' | '?') {
            body = body[..body.len() - last.len_utf8()].trim();
        }
    }
    body
}

pub(crate) fn question_tokens(sentence: &str) -> Vec<QToken> {
    sentence
        .split_whitespace()
        .filter_map(|raw| {
            let trimmed = raw.trim_matches(|c: char| !c.is_alphanumeric() && c != '\'' && c != '’');
            if trimmed.is_empty() {
                return None;
            }
            let canonical = trimmed.replace('’', "'");
            let begins_with_uppercase = canonical.chars().next().is_some_and(|c| c.is_uppercase());
            Some(QToken {
                value: canonical.to_lowercase(),
                begins_with_uppercase,
            })
        })
        .collect()
}

fn semantic_sentence_ranges(text: &str) -> Vec<Range<usize>> {
    if text.is_empty() {
        return Vec::new();
    }
    let mut ranges = Vec::new();
    let mut segment_start: Option<usize> = None;

    for (idx, ch) in text.char_indices() {
        let next = idx + ch.len_utf8();
        if segment_start.is_none() && !ch.is_whitespace() && ch != ';' {
            segment_start = Some(idx);
        }

        if ch == '\n' || ch == ';' || (ch == ':' && is_terminal_boundary(next, text)) {
            append_trimmed_range(segment_start, idx, text, &mut ranges);
            segment_start = None;
        } else if ch == '…' && is_terminal_boundary(next, text) {
            append_trimmed_range(segment_start, next, text, &mut ranges);
            segment_start = None;
        } else if matches!(ch, '.' | '!' | '?')
            && is_terminal_boundary(next, text)
            && !(ch == '.' && is_nonterminal_period(idx, text))
        {
            append_trimmed_range(segment_start, next, text, &mut ranges);
            segment_start = None;
        }
    }

    append_trimmed_range(segment_start, text.len(), text, &mut ranges);
    ranges
}

fn append_trimmed_range(
    start: Option<usize>,
    end: usize,
    text: &str,
    ranges: &mut Vec<Range<usize>>,
) {
    let Some(mut lower) = start else {
        return;
    };
    if lower >= end {
        return;
    }
    let mut upper = end;
    while lower < upper {
        let ch = text[lower..upper].chars().next().unwrap();
        if ch.is_whitespace() {
            lower += ch.len_utf8();
        } else {
            break;
        }
    }
    while lower < upper {
        let ch = text[lower..upper].chars().next_back().unwrap();
        if ch.is_whitespace() {
            upper -= ch.len_utf8();
        } else {
            break;
        }
    }
    if lower < upper {
        ranges.push(lower..upper);
    }
}

fn is_terminal_boundary(next: usize, text: &str) -> bool {
    if next >= text.len() {
        return true;
    }
    let ch = text[next..].chars().next().unwrap();
    ch.is_whitespace() || ch == ';'
}

fn is_nonterminal_period(idx: usize, text: &str) -> bool {
    let next = idx + 1;
    if next >= text.len() {
        return false;
    }
    if idx > 0 {
        let prev_ch = text[..idx].chars().next_back().unwrap();
        let next_ch = text[next..].chars().next().unwrap();
        if prev_ch.is_numeric() && next_ch.is_numeric() {
            return true;
        }
    }

    let Some(following_rel) = text[next..].find(|c: char| !c.is_whitespace()) else {
        return false;
    };
    let following = next + following_rel;
    let following_ch = text[following..].chars().next().unwrap();

    let token = token_before_period(idx, text);
    let normalized = token.to_lowercase();

    let following_begins_question = || QuestionInference::is_question(&text[following..]);

    if TITLE_ABBREVIATIONS.contains(&normalized.as_str()) {
        return !following_begins_question();
    }
    if normalized == "no" {
        return following_ch.is_numeric();
    }
    if CONTINUATION_ABBREVIATIONS.contains(&normalized.as_str()) {
        return !following_ch.is_uppercase() && !following_begins_question();
    }
    if token.chars().count() == 1
        && token.chars().next().is_some_and(|c| c.is_alphabetic())
        && following_ch.is_uppercase()
    {
        return !following_begins_question();
    }

    let parts: Vec<&str> = token.split('.').filter(|p| !p.is_empty()).collect();
    if parts.len() >= 2
        && parts
            .iter()
            .all(|p| p.chars().count() == 1 && p.chars().next().is_some_and(|c| c.is_alphabetic()))
    {
        let following_word: String = text[following..]
            .chars()
            .take_while(|c| c.is_alphabetic())
            .collect();
        return following_word != "Do" && !following_begins_question();
    }

    false
}

fn is_protected_abbreviation_period(idx: usize, text: &str) -> bool {
    let token = token_before_period(idx, text);
    let normalized = token.to_lowercase();
    if TITLE_ABBREVIATIONS.contains(&normalized.as_str())
        || CONTINUATION_ABBREVIATIONS.contains(&normalized.as_str())
    {
        return true;
    }
    let parts: Vec<&str> = token.split('.').filter(|p| !p.is_empty()).collect();
    parts.len() >= 2
        && parts
            .iter()
            .all(|p| p.chars().count() == 1 && p.chars().next().is_some_and(|c| c.is_alphabetic()))
}

fn token_before_period(idx: usize, text: &str) -> &str {
    let mut start = idx;
    for (pos, ch) in text[..idx].char_indices().rev() {
        if ch.is_alphabetic() || ch == '.' {
            start = pos;
        } else {
            break;
        }
    }
    &text[start..idx]
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn finalizes_spacing_capitalization_and_trailing_period() {
        assert_eq!(
            TextFormatter::finalize("hello , world  ( test) today", false, true, true, None),
            "Hello, world (test) today."
        );
        // Closing parenthesis counts as terminal punctuation (no extra period appended)
        assert_eq!(
            TextFormatter::finalize("hello , world  ( test)", false, true, true, None),
            "Hello, world (test)"
        );
        // French keeps space before ? ! : ;
        assert_eq!(
            TextFormatter::finalize("pourquoi ?", false, true, true, Some("fr")),
            "Pourquoi ?"
        );
        // Continuation word does not receive a trailing period
        assert_eq!(
            TextFormatter::finalize("we are waiting for", false, true, true, None),
            "We are waiting for"
        );
    }

    #[test]
    fn detects_ordinal_and_number_prefix_lists() {
        assert_eq!(
            TextFormatter::finalize(
                "Plan: first check tests, second review diff, third ship it",
                true,
                true,
                true,
                None
            ),
            "Plan:\n1. Check tests,\n2. Review diff,\n3. Ship it"
        );
        assert_eq!(
            TextFormatter::finalize(
                "number one buy milk number two buy eggs",
                true,
                true,
                true,
                None
            ),
            "1. Buy milk\n2. Buy eggs"
        );
    }

    #[test]
    fn flattens_multiline_lists() {
        assert_eq!(
            TextFormatter::flattened_line_breaks("We need\n- Milk\n- Eggs"),
            "We need; Milk; Eggs"
        );
        assert_eq!(
            TextFormatter::flattened_line_breaks("First sentence.\nSecond sentence."),
            "First sentence. Second sentence."
        );
    }

    #[test]
    fn infers_questions_conservatively() {
        assert_eq!(
            QuestionInference::apply("How are you.", false),
            "How are you?"
        );
        assert_eq!(
            QuestionInference::apply("Where did it go.", false),
            "Where did it go?"
        );
        assert_eq!(
            QuestionInference::apply("Can you send the file.", false),
            "Can you send the file?"
        );
        assert_eq!(
            QuestionInference::apply("Are you in the U.S.", false),
            "Are you in the U.S.?"
        );
        assert_eq!(
            QuestionInference::apply("You tested it, right.", false),
            "You tested it, right?"
        );
        assert_eq!(
            QuestionInference::apply("Can you join", true),
            "Can you join?"
        );
        // Statements and imperatives must stay untouched
        assert_eq!(
            QuestionInference::apply("Do it now.", false),
            "Do it now."
        );
        assert_eq!(
            QuestionInference::apply("What matters is reliability.", false),
            "What matters is reliability."
        );
        assert_eq!(
            QuestionInference::apply("Will Smith joined the call.", false),
            "Will Smith joined the call."
        );
        assert_eq!(
            QuestionInference::apply("May I need to follow up.", false),
            "May I need to follow up."
        );
        assert_eq!(
            QuestionInference::apply("Who can attend gets priority.", false),
            "Who can attend gets priority."
        );
    }

    #[test]
    fn bare_do_imperatives_stay_statements() {
        let imperatives = [
            "Do that.",
            "Do this first.",
            "Do the latest sync.",
            "Do that for the WKO.",
            "Do that thing where you help them define their boundaries.",
            "Do that pass as a design engineer with a subagent for that bit.",
            "Do the exact same thing for the highlights on slide number 2.",
            "Do the work.",
            "Do the same thing when they open the skills page.",
            "Do both email accounts.",
            "Do all that stuff.",
            "Do all of it.",
            "Do some deep research.",
            "Do your homework.",
            "Do our best.",
            "Do Sam a favor.",
            "Do not touch that.",
            "Does it.",
            "Did it.",
            "Did that.",
            "Did it yesterday.",
            "Did it myself.",
            "Did it last week.",
            "Did it quickly.",
            "Did that yesterday.",
        ];
        for imperative in imperatives {
            assert_eq!(
                QuestionInference::apply(imperative, false),
                imperative,
                "{imperative}"
            );
            assert!(!QuestionInference::is_question(imperative), "{imperative}");
        }
        assert_eq!(
            QuestionInference::apply("Do the latest sync", true),
            "Do the latest sync"
        );
        assert_eq!(
            QuestionInference::apply("Are you in the U.S. Do the work.", false),
            "Are you in the U.S.? Do the work."
        );
    }

    #[test]
    fn do_does_did_inverted_questions_remain_supported() {
        let questions = [
            ("Do I need to restart.", "Do I need to restart?"),
            ("Do you want me to send it.", "Do you want me to send it?"),
            ("Do we have time.", "Do we have time?"),
            ("Do they support it.", "Do they support it?"),
            ("Do you.", "Do you?"),
            ("Does it work.", "Does it work?"),
            ("Does that make sense.", "Does that make sense?"),
            ("Does the build pass.", "Does the build pass?"),
            ("Did it work.", "Did it work?"),
            ("Did it actually work.", "Did it actually work?"),
            ("Did it just crash.", "Did it just crash?"),
            ("Did it already finish.", "Did it already finish?"),
            ("Did that help.", "Did that help?"),
            ("Did the build pass.", "Did the build pass?"),
        ];
        for (input, expected) in questions {
            assert_eq!(QuestionInference::apply(input, false), expected, "{input}");
        }
    }

    #[test]
    fn non_restrictive_which_relative_fragments_stay_statements() {
        let fragments = [
            "Which could be a decent ticket.",
            "Which might be a problem.",
            "Which is proprietary to them.",
            "Which is always much easier from the old side.",
            "Which is essentially AI transformation.",
            "Which is the right type of booking.",
            "Which should be automated as a solution.",
            "Which would become effective blog posts.",
            "Which can happen as background tasks.",
            "Which can happen as background tasks or intent related tasks.",
            "Which is useful, especially for teams or individuals.",
            "Which is a problem, or at least a risk.",
            "Which doesn't make sense.",
            "Which did the trick.",
            "Which does the job.",
            "Which does it automatically.",
            "Which did it yesterday.",
            "Which did it.",
            "Which has it built in.",
            "Which has you covered.",
            "Which is you.",
            "It allows organizations to produce their own intelligence. Which is proprietary to them.",
        ];
        for fragment in fragments {
            assert_eq!(
                QuestionInference::apply(fragment, false),
                fragment,
                "{fragment}"
            );
        }
    }

    #[test]
    fn inverted_which_questions_remain_supported() {
        let questions = [
            ("Which is it.", "Which is it?"),
            ("Which was it.", "Which was it?"),
            ("Which isn't it.", "Which isn't it?"),
            ("Which could it be.", "Which could it be?"),
            (
                "Which does it use by default, Wi-Fi or Bluetooth.",
                "Which does it use by default, Wi-Fi or Bluetooth?",
            ),
            ("Which does it support.", "Which does it support?"),
            ("Which did it break.", "Which did it break?"),
            (
                "Which is faster, the train or the bus.",
                "Which is faster, the train or the bus?",
            ),
            ("Which do you prefer.", "Which do you prefer?"),
            ("Which did you pick.", "Which did you pick?"),
            ("Which should we use.", "Which should we use?"),
            ("Which can they support.", "Which can they support?"),
            ("Which are you using.", "Which are you using?"),
            ("Which does he want.", "Which does he want?"),
            ("Which am I missing.", "Which am I missing?"),
            ("Which failed.", "Which failed?"),
            ("Which build did fail.", "Which build did fail?"),
        ];
        for (input, expected) in questions {
            assert_eq!(QuestionInference::apply(input, false), expected, "{input}");
        }
    }
}
