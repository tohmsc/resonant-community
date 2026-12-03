//! User dictionary correction applier, learned casing applier, and post-paste diff learning.
//!
//! Mirrors:
//! - `Sources/Resonant/Features/Dictionary/DictionaryStore.swift` (`DictionaryCorrectionSnapshot`, `DictionaryCorrectionApplier`)
//! - `Sources/Resonant/TextProcessing/LearnedCasingApplier.swift`
//! - `Sources/Resonant/Features/Dictionary/CorrectionDiffEngine.swift`

use crate::text_processing::smart_links::{
    find_whole_word_case_insensitive_matches, SmartLink, SmartLinkProcessor,
};
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::ops::Range;

/// A snapshot of one active dictionary correction rule (`spoken` -> `written`).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DictionaryCorrectionSnapshot {
    pub spoken: String,
    pub written: String,
    /// True when the entry only lowercases the word ("Vibe" -> "vibe").
    /// Applied everywhere except sentence starts, where the capital is grammar.
    #[serde(default)]
    pub is_case_only_downcase: bool,
}

impl DictionaryCorrectionSnapshot {
    pub fn new(spoken: impl Into<String>, written: impl Into<String>) -> Self {
        let spoken = spoken.into();
        let written = written.into();
        let is_case_only_downcase = written == written.to_lowercase()
            && spoken.to_lowercase() == written.to_lowercase()
            && spoken != written;
        Self {
            spoken,
            written,
            is_case_only_downcase,
        }
    }

    pub fn with_case_only_downcase(mut self, is_case_only_downcase: bool) -> Self {
        self.is_case_only_downcase = is_case_only_downcase;
        self
    }
}

/// Applies word-boundary-aware dictionary corrections to text.
#[derive(Debug, Default, Clone, Copy)]
pub struct DictionaryCorrectionApplier;

impl DictionaryCorrectionApplier {
    pub fn apply(corrections: &[DictionaryCorrectionSnapshot], text: &str) -> String {
        if corrections.is_empty() || text.is_empty() {
            return text.to_string();
        }

        // Longest spoken phrases first so multi-word rules ("super center")
        // beat shorter component rules ("center").
        let mut ordered: Vec<&DictionaryCorrectionSnapshot> = corrections
            .iter()
            .filter(|c| !c.spoken.trim().is_empty())
            .collect();
        ordered.sort_by(|a, b| {
            b.spoken
                .chars()
                .count()
                .cmp(&a.spoken.chars().count())
                .then_with(|| a.spoken.to_lowercase().cmp(&b.spoken.to_lowercase()))
        });

        let mut result = text.to_string();
        for correction in ordered {
            let is_downcase = correction.is_case_only_downcase
                || (correction.written == correction.written.to_lowercase()
                    && correction.spoken.to_lowercase() == correction.written.to_lowercase()
                    && correction.spoken != correction.written);

            if is_downcase {
                result = apply_downcase(correction, &result);
            } else {
                result = apply_whole_word(&correction.spoken, &correction.written, &result);
            }
        }
        result
    }

    /// Applies dictionary corrections and optional smart link expansions.
    pub fn apply_with_smart_links(
        corrections: &[DictionaryCorrectionSnapshot],
        smart_links: &[SmartLink],
        text: &str,
    ) -> String {
        let corrected = Self::apply(corrections, text);
        if smart_links.is_empty() {
            corrected
        } else {
            SmartLinkProcessor::new()
                .process(&corrected, smart_links)
                .text
        }
    }
}

fn apply_whole_word(spoken: &str, written: &str, text: &str) -> String {
    let matches = find_whole_word_case_insensitive_matches(text, spoken);
    if matches.is_empty() {
        return text.to_string();
    }
    let mut result = text.to_string();
    for range in matches.into_iter().rev() {
        result.replace_range(range, written);
    }
    result
}

fn apply_downcase(correction: &DictionaryCorrectionSnapshot, text: &str) -> String {
    let matches = find_whole_word_case_insensitive_matches(text, &correction.spoken);
    if matches.is_empty() {
        return text.to_string();
    }
    let mut result = text.to_string();
    for range in matches.into_iter().rev() {
        if is_sentence_initial_byte(range.start, &result) {
            continue;
        }
        result.replace_range(range, &correction.written);
    }
    result
}

/// Scans backwards over whitespace and opening quotes/brackets; a match is
/// sentence-initial when that scan hits the text start, terminal punctuation,
/// or a line break.
fn is_sentence_initial_byte(position: usize, text: &str) -> bool {
    for ch in text[..position].chars().rev() {
        if ch == '\n' || ch == '\r' || matches!(ch, '.' | '!' | '?' | '…' | ':') {
            return true;
        }
        if ch.is_whitespace() || matches!(ch, '"' | '\'' | '\u{201C}' | '\u{2018}' | '(' | '[' | '*' | '_') {
            continue;
        }
        return false;
    }
    true
}

/// Applies learned casing preferences ("figma" -> "Figma", "John.Doe@Company.com").
/// Keys are lowercased tokens; values carry the user's preferred casing.
#[derive(Debug, Default, Clone, Copy)]
pub struct LearnedCasingApplier;

impl LearnedCasingApplier {
    const MAX_REPLACEMENTS_PER_TOKEN: usize = 12;

    pub fn apply(casings: &HashMap<String, String>, text: &str) -> String {
        if casings.is_empty() || text.is_empty() {
            return text.to_string();
        }

        let mut entries: Vec<(&String, &String)> = casings.iter().collect();
        entries.sort_by(|a, b| {
            b.0.chars()
                .count()
                .cmp(&a.0.chars().count())
                .then_with(|| a.0.cmp(b.0))
        });

        let mut result = text.to_string();
        for (key, preferred) in entries {
            if key.is_empty() {
                continue;
            }
            result = apply_one_casing(key, preferred, &result);
        }
        result
    }
}

fn is_email_before_char(c: char) -> bool {
    c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '%' | '+' | '-')
}

fn is_email_after_char(c: char) -> bool {
    c.is_ascii_alphanumeric() || matches!(c, '.' | '-')
}

fn apply_one_casing(key: &str, preferred: &str, text: &str) -> String {
    let matches = if key.contains('@') {
        find_email_casing_matches(text, key)
    } else {
        find_plain_word_casing_matches(text, key)
    };

    if matches.is_empty() {
        return text.to_string();
    }

    let capped: Vec<Range<usize>> = matches
        .into_iter()
        .take(LearnedCasingApplier::MAX_REPLACEMENTS_PER_TOKEN)
        .collect();

    let lowers_first_letter = preferred
        .chars()
        .next()
        .is_some_and(|c| c.is_lowercase());

    let mut result = text.to_string();
    for range in capped.into_iter().rev() {
        let current = &result[range.clone()];
        if current == preferred {
            continue;
        }
        if lowers_first_letter && is_sentence_initial_casing(range.start, &result) {
            continue;
        }
        result.replace_range(range, preferred);
    }
    result
}

fn find_email_casing_matches(haystack: &str, needle: &str) -> Vec<Range<usize>> {
    let needle_lower: Vec<char> = needle.chars().flat_map(|c| c.to_lowercase()).collect();
    let hay: Vec<(usize, char)> = haystack.char_indices().collect();
    let mut out = Vec::new();
    let mut i = 0;

    while i < hay.len() {
        if i > 0 && is_email_before_char(hay[i - 1].1) {
            i += 1;
            continue;
        }
        let mut h = i;
        let mut n = 0;
        let mut ok = true;
        while n < needle_lower.len() {
            if h >= hay.len() {
                ok = false;
                break;
            }
            let lc: Vec<char> = hay[h].1.to_lowercase().collect();
            if n + lc.len() > needle_lower.len()
                || lc.iter().enumerate().any(|(k, &c)| needle_lower[n + k] != c)
            {
                ok = false;
                break;
            }
            n += lc.len();
            h += 1;
        }
        if ok {
            let after_blocked = if h < hay.len() {
                let next_ch = hay[h].1;
                if next_ch == '.' || next_ch == '-' {
                    h + 1 < hay.len() && hay[h + 1].1.is_ascii_alphanumeric()
                } else {
                    is_email_after_char(next_ch)
                }
            } else {
                false
            };
            if !after_blocked {
                let start = hay[i].0;
                let end = if h < hay.len() { hay[h].0 } else { haystack.len() };
                out.push(start..end);
                i = h;
                continue;
            }
        }
        i += 1;
    }
    out
}

fn find_plain_word_casing_matches(haystack: &str, needle: &str) -> Vec<Range<usize>> {
    let raw = find_whole_word_case_insensitive_matches(haystack, needle);
    raw.into_iter()
        .filter(|range| {
            // Never re-case after `@` or `.` (handle or domain label)
            if let Some(prev) = haystack[..range.start].chars().next_back() {
                if prev == '@' || prev == '.' {
                    return false;
                }
            }
            // Never re-case before `@` or `.<2+ ASCII letters>` (email local part or domain)
            let rest = &haystack[range.end..];
            if rest.starts_with('@') {
                return false;
            }
            if let Some(after_dot) = rest.strip_prefix('.') {
                let ascii_letters = after_dot
                    .chars()
                    .take_while(|c| c.is_ascii_alphabetic())
                    .count();
                if ascii_letters >= 2 {
                    return false;
                }
            }
            true
        })
        .collect()
}

fn is_sentence_initial_casing(position: usize, text: &str) -> bool {
    for ch in text[..position].chars().rev() {
        if ch.is_whitespace() {
            continue;
        }
        return matches!(ch, '.' | '!' | '?');
    }
    true
}

// ---------------------------------------------------------------------------
// Post-paste diff learning (CorrectionDiffEngine)
// ---------------------------------------------------------------------------

/// A validated candidate correction extracted from diffing pasted text against
/// user-edited text.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CorrectionCandidate {
    pub spoken: String,
    pub written: String,
    pub spoken_is_real_word: bool,
    pub written_is_proper_noun: bool,
    pub is_case_downcase: bool,
    pub original_token_range: Option<Range<usize>>,
}

/// How a validated pair should be handled: learned silently, or offered as a suggestion.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CorrectionClassification {
    Learn(CorrectionCandidate),
    Suggest(CorrectionCandidate),
}

/// Full extraction result from [`CorrectionDiffEngine::extract_with_suggestions`].
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct DiffExtractionResult {
    pub corrections: Vec<CorrectionCandidate>,
    pub suggestions: Vec<CorrectionCandidate>,
    pub unchanged_original_token_indices: HashSet<usize>,
}

/// A run of unmatched words between two LCS anchors.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct AlignmentGap {
    pub original_words: Vec<String>,
    pub edited_words: Vec<String>,
    pub original_start_index: usize,
}

/// Extracts word-level corrections by diffing pasted text against user-edited text.
pub struct CorrectionDiffEngine;

impl CorrectionDiffEngine {
    pub const MINIMUM_SIMILARITY_RATIO: f64 = 0.5;
    pub const MAXIMUM_WORD_EDIT_DISTANCE: usize = 3;
    pub const MAXIMUM_SUGGESTION_EDIT_DISTANCE: usize = 6;
    pub const MAXIMUM_MERGED_TOKENS: usize = 3;
    pub const MAXIMUM_FUZZY_COMPARISON_WORK: usize = 2_500;

    /// Extracts auto-learnable correction candidates from a post-paste user edit.
    pub fn extract_corrections(original: &str, edited: &str) -> Vec<CorrectionCandidate> {
        Self::extract_with_suggestions(original, edited).corrections
    }

    /// Extracts both auto-learnable corrections and user-confirmed proper-noun suggestions.
    pub fn extract_with_suggestions(original: &str, edited: &str) -> DiffExtractionResult {
        let original_tokens = Self::tokenize(original);
        let edited_tokens = Self::tokenize(edited);

        if original_tokens.is_empty() || edited_tokens.is_empty() {
            return DiffExtractionResult::default();
        }

        let similarity = Self::fuzzy_overlap_ratio(&original_tokens, &edited_tokens);
        if similarity < Self::MINIMUM_SIMILARITY_RATIO {
            return DiffExtractionResult::default();
        }

        let mut corrections = Vec::new();
        let mut suggestions = Vec::new();
        let mut changed_indices = HashSet::new();

        for gap in Self::alignment_gaps(&original_tokens, &edited_tokens) {
            if !gap.original_words.is_empty() {
                for idx in gap.original_start_index..gap.original_start_index + gap.original_words.len() {
                    changed_indices.insert(idx);
                }
            }

            if gap.original_words.len() == gap.edited_words.len() {
                for (offset, (spoken, written)) in gap
                    .original_words
                    .iter()
                    .zip(gap.edited_words.iter())
                    .enumerate()
                {
                    let token_index = gap.original_start_index + offset;
                    let classification = Self::classify(
                        spoken,
                        written,
                        Self::is_sentence_initial(token_index, &original_tokens),
                        Some(token_index..token_index + 1),
                    );
                    match classification {
                        Some(CorrectionClassification::Learn(c)) => corrections.push(c),
                        Some(CorrectionClassification::Suggest(c)) => suggestions.push(c),
                        None => {}
                    }
                }
            } else if gap.edited_words.len() == 1
                && (2..=Self::MAXIMUM_MERGED_TOKENS).contains(&gap.original_words.len())
            {
                let range =
                    gap.original_start_index..gap.original_start_index + gap.original_words.len();
                match Self::classify_merge(&gap.original_words, &gap.edited_words[0], Some(range)) {
                    Some(CorrectionClassification::Learn(c)) => corrections.push(c),
                    Some(CorrectionClassification::Suggest(c)) => suggestions.push(c),
                    None => {}
                }
            }
        }

        let unchanged_original_token_indices = (0..original_tokens.len())
            .filter(|i| !changed_indices.contains(i))
            .collect();

        DiffExtractionResult {
            corrections,
            suggestions,
            unchanged_original_token_indices,
        }
    }

    pub fn tokenize(text: &str) -> Vec<String> {
        text.split_whitespace().map(str::to_string).collect()
    }

    pub fn normalize(word: &str) -> String {
        word.trim_matches(|c: char| c.is_whitespace() || is_trim_punct(c))
            .to_string()
    }

    pub fn fuzzy_overlap_ratio(a: &[String], b: &[String]) -> f64 {
        let norm_a: Vec<String> = a.iter().map(|w| Self::normalize(w).to_lowercase()).collect();
        let norm_b: Vec<String> = b.iter().map(|w| Self::normalize(w).to_lowercase()).collect();
        let max_len = norm_a.len().max(norm_b.len());
        if max_len == 0 {
            return 1.0;
        }
        if norm_a.len() * norm_b.len() > Self::MAXIMUM_FUZZY_COMPARISON_WORK {
            let set_a: HashSet<&str> = norm_a.iter().map(String::as_str).collect();
            let set_b: HashSet<&str> = norm_b.iter().map(String::as_str).collect();
            return set_a.intersection(&set_b).count() as f64 / max_len as f64;
        }

        let mut used_b = HashSet::new();
        let mut match_count = 0usize;
        for word_a in &norm_a {
            for (j, word_b) in norm_b.iter().enumerate() {
                if used_b.contains(&j) {
                    continue;
                }
                if word_a == word_b
                    || Self::levenshtein(word_a, word_b) <= Self::MAXIMUM_WORD_EDIT_DISTANCE
                {
                    match_count += 1;
                    used_b.insert(j);
                    break;
                }
            }
        }
        match_count as f64 / max_len as f64
    }

    pub fn alignment_gaps(original: &[String], edited: &[String]) -> Vec<AlignmentGap> {
        let norm_orig: Vec<String> = original.iter().map(|w| Self::normalize(w)).collect();
        let norm_edit: Vec<String> = edited.iter().map(|w| Self::normalize(w)).collect();

        let lcs = Self::longest_common_subsequence(&norm_orig, &norm_edit);

        let mut orig_idx = 0usize;
        let mut edit_idx = 0usize;
        let mut lcs_idx = 0usize;
        let mut gaps = Vec::new();

        while lcs_idx <= lcs.len() {
            let anchor = lcs.get(lcs_idx).map(String::as_str);

            let gap_start = orig_idx;
            let mut orig_gap = Vec::new();
            let mut edit_gap = Vec::new();

            while orig_idx < original.len() {
                if let Some(a) = anchor {
                    if norm_orig[orig_idx] == a {
                        break;
                    }
                }
                orig_gap.push(original[orig_idx].clone());
                orig_idx += 1;
            }
            while edit_idx < edited.len() {
                if let Some(a) = anchor {
                    if norm_edit[edit_idx] == a {
                        break;
                    }
                }
                edit_gap.push(edited[edit_idx].clone());
                edit_idx += 1;
            }

            if !orig_gap.is_empty() || !edit_gap.is_empty() {
                gaps.push(AlignmentGap {
                    original_words: orig_gap,
                    edited_words: edit_gap,
                    original_start_index: gap_start,
                });
            }

            if anchor.is_some() {
                orig_idx += 1;
                edit_idx += 1;
            }
            lcs_idx += 1;
        }

        gaps
    }

    pub fn longest_common_subsequence(a: &[String], b: &[String]) -> Vec<String> {
        let m = a.len();
        let n = b.len();
        if m == 0 || n == 0 {
            return Vec::new();
        }

        let mut dp = vec![vec![0usize; n + 1]; m + 1];
        for i in 1..=m {
            for j in 1..=n {
                dp[i][j] = if a[i - 1] == b[j - 1] {
                    dp[i - 1][j - 1] + 1
                } else {
                    dp[i - 1][j].max(dp[i][j - 1])
                };
            }
        }

        let mut result = Vec::new();
        let (mut i, mut j) = (m, n);
        while i > 0 && j > 0 {
            if a[i - 1] == b[j - 1] {
                result.push(a[i - 1].clone());
                i -= 1;
                j -= 1;
            } else if dp[i - 1][j] > dp[i][j - 1] {
                i -= 1;
            } else {
                j -= 1;
            }
        }
        result.reverse();
        result
    }

    pub fn is_sentence_initial(token_index: usize, tokens: &[String]) -> bool {
        if token_index == 0 || token_index > tokens.len() {
            return true;
        }
        let Some(prev_last) = tokens[token_index - 1].chars().last() else {
            return true;
        };
        matches!(prev_last, '.' | '!' | '?' | '…' | ':')
    }

    pub fn classify(
        spoken: &str,
        written: &str,
        is_sentence_initial: bool,
        original_token_range: Option<Range<usize>>,
    ) -> Option<CorrectionClassification> {
        let norm_spoken = Self::normalize(spoken);
        let norm_written = Self::normalize(written);

        if norm_spoken == norm_written || norm_spoken.is_empty() || norm_written.is_empty() {
            return None;
        }

        let spoken_lower = norm_spoken.to_lowercase();
        let written_lower = norm_written.to_lowercase();

        // Case-only change
        if spoken_lower == written_lower {
            let upgrades_to_proper_noun = norm_written.chars().next().is_some_and(|c| c.is_uppercase())
                && norm_spoken.chars().next().is_some_and(|c| c.is_lowercase());
            if !upgrades_to_proper_noun {
                if norm_written != written_lower || is_sentence_initial {
                    return None;
                }
                return Some(CorrectionClassification::Learn(CorrectionCandidate {
                    spoken: norm_spoken.clone(),
                    written: norm_written,
                    spoken_is_real_word: is_known_common_word(&spoken_lower),
                    written_is_proper_noun: false,
                    is_case_downcase: true,
                    original_token_range,
                }));
            }
            return Some(CorrectionClassification::Learn(CorrectionCandidate {
                spoken: norm_spoken,
                written: norm_written,
                spoken_is_real_word: is_known_common_word(&spoken_lower),
                written_is_proper_noun: !is_known_common_word(&written_lower),
                is_case_downcase: false,
                original_token_range,
            }));
        }

        // Filter out pure number/symbol differences
        let spoken_letters: String = norm_spoken.chars().filter(|c| c.is_alphabetic()).collect();
        let written_letters: String = norm_written.chars().filter(|c| c.is_alphabetic()).collect();
        if spoken_letters == written_letters {
            return None;
        }

        let dist = Self::levenshtein(&spoken_lower, &written_lower);
        let candidate = CorrectionCandidate {
            spoken: norm_spoken.clone(),
            written: norm_written.clone(),
            spoken_is_real_word: is_known_common_word(&spoken_lower),
            written_is_proper_noun: Self::is_proper_noun(&norm_spoken, &norm_written),
            is_case_downcase: false,
            original_token_range,
        };

        if dist <= Self::MAXIMUM_WORD_EDIT_DISTANCE {
            return Some(CorrectionClassification::Learn(candidate));
        }

        if candidate.written_is_proper_noun
            && dist <= Self::MAXIMUM_SUGGESTION_EDIT_DISTANCE
            && Self::phonetically_similar(&norm_spoken, &norm_written)
        {
            return Some(CorrectionClassification::Suggest(candidate));
        }

        None
    }

    pub fn classify_merge(
        spoken_words: &[String],
        written: &str,
        original_token_range: Option<Range<usize>>,
    ) -> Option<CorrectionClassification> {
        let normalized_words: Vec<String> = spoken_words
            .iter()
            .map(|w| Self::normalize(w))
            .filter(|w| !w.is_empty())
            .collect();
        if normalized_words.len() < 2 {
            return None;
        }
        let spoken_phrase = normalized_words.join(" ");
        let concatenated = normalized_words.join("").to_lowercase();
        let norm_written = Self::normalize(written);
        if concatenated.is_empty()
            || norm_written.is_empty()
            || norm_written.chars().any(|c| c.is_whitespace())
        {
            return None;
        }

        let candidate = CorrectionCandidate {
            spoken: spoken_phrase,
            written: norm_written.clone(),
            spoken_is_real_word: false,
            written_is_proper_noun: Self::is_proper_noun(&concatenated, &norm_written),
            is_case_downcase: false,
            original_token_range,
        };

        let dist = Self::levenshtein(&concatenated, &norm_written.to_lowercase());
        if dist == 0 {
            return Some(CorrectionClassification::Learn(candidate));
        }
        if candidate.written_is_proper_noun
            && dist <= Self::MAXIMUM_SUGGESTION_EDIT_DISTANCE
            && Self::phonetically_similar(&concatenated, &norm_written)
        {
            return Some(CorrectionClassification::Suggest(candidate));
        }
        None
    }

    pub fn is_proper_noun(spoken: &str, written: &str) -> bool {
        let Some(first) = written.chars().next() else {
            return false;
        };
        if !first.is_uppercase() {
            return false;
        }
        if written.chars().any(|c| c.is_whitespace()) {
            return false;
        }
        if spoken.to_lowercase() == written.to_lowercase() {
            return false;
        }
        !is_known_common_word(&written.to_lowercase())
    }

    pub fn phonetically_similar(a: &str, b: &str) -> bool {
        let skel_a = Self::phonetic_skeleton(a);
        let skel_b = Self::phonetic_skeleton(b);
        if skel_a.is_empty() || skel_b.is_empty() {
            return false;
        }
        Self::levenshtein(&skel_a, &skel_b) <= 1
    }

    pub fn phonetic_skeleton(word: &str) -> String {
        let mut text: String = word
            .to_lowercase()
            .chars()
            .filter(|c| c.is_alphabetic())
            .collect();
        if text.is_empty() {
            return String::new();
        }

        const LEADING_CLUSTERS: &[(&str, &str)] =
            &[("kn", "n"), ("wr", "r"), ("ps", "s"), ("x", "s")];
        for &(cluster, repl) in LEADING_CLUSTERS {
            if let Some(rest) = text.strip_prefix(cluster) {
                text = format!("{repl}{rest}");
                break;
            }
        }

        const CLUSTERS: &[(&str, &str)] = &[
            ("sch", "s"),
            ("tch", "c"),
            ("th", "t"),
            ("ph", "f"),
            ("gh", "g"),
            ("ch", "k"),
            ("ck", "k"),
            ("sh", "s"),
            ("wh", "w"),
            ("qu", "kw"),
            ("dg", "j"),
            ("ij", "i"),
        ];
        for &(cluster, repl) in CLUSTERS {
            text = text.replace(cluster, repl);
        }

        let chars: Vec<char> = text.chars().collect();
        let mut skeleton: Vec<char> = Vec::with_capacity(chars.len());
        for (idx, &ch) in chars.iter().enumerate() {
            if matches!(ch, 'a' | 'e' | 'i' | 'o' | 'u' | 'y' | 'h' | 'w') {
                if idx == 0 {
                    skeleton.push(ch);
                }
                continue;
            }
            let mapped = match ch {
                'c' => {
                    let next = chars.get(idx + 1).copied();
                    if matches!(next, Some('e' | 'i' | 'y')) {
                        's'
                    } else {
                        'k'
                    }
                }
                'z' => 's',
                'q' | 'x' | 'g' => 'k',
                'v' => 'f',
                'd' => 't',
                'b' => 'p',
                other => other,
            };
            if skeleton.last().copied() != Some(mapped) {
                skeleton.push(mapped);
            }
        }

        skeleton.into_iter().collect()
    }

    pub fn levenshtein(a: &str, b: &str) -> usize {
        let a_chars: Vec<char> = a.chars().collect();
        let b_chars: Vec<char> = b.chars().collect();
        let (m, n) = (a_chars.len(), b_chars.len());
        if m == 0 {
            return n;
        }
        if n == 0 {
            return m;
        }

        let mut prev: Vec<usize> = (0..=n).collect();
        let mut curr = vec![0usize; n + 1];

        for i in 1..=m {
            curr[0] = i;
            for j in 1..=n {
                let cost = usize::from(a_chars[i - 1] != b_chars[j - 1]);
                curr[j] = (prev[j] + 1)
                    .min(curr[j - 1] + 1)
                    .min(prev[j - 1] + cost);
            }
            std::mem::swap(&mut prev, &mut curr);
        }
        prev[n]
    }
}

/// Extracts corrected `(spoken, written)` word pairs from user edits made after pasting.
pub fn post_paste_diff_learn(original: &str, edited: &str) -> Vec<CorrectionCandidate> {
    CorrectionDiffEngine::extract_corrections(original, edited)
}

fn is_trim_punct(c: char) -> bool {
    matches!(
        c,
        '.' | ','
            | ';'
            | ':'
            | '!'
            | '?'
            | '"'
            | '\''
            | '('
            | ')'
            | '['
            | ']'
            | '{'
            | '}'
            | '“'
            | '”'
            | '‘'
            | '’'
            | '…'
            | '-'
            | '–'
            | '—'
    )
}

/// Compact built-in English common word check used when no platform spellchecker
/// is attached (e.g., to distinguish proper nouns like "Vercel"/"Xavier" from
/// common words like "table"/"Monday").
pub(crate) fn is_known_common_word(lower: &str) -> bool {
    COMMON_ENGLISH_WORDS.binary_search(&lower).is_ok()
}

// Keep strictly sorted for O(log n) binary_search.
const COMMON_ENGLISH_WORDS: &[&str] = &[
    "a", "about", "above", "accept", "access", "account", "across", "act", "action", "active",
    "actual", "actually", "add", "address", "after", "again", "against", "age", "ago", "agree",
    "air", "all", "allow", "almost", "alone", "along", "already", "also", "although", "always",
    "am", "among", "amount", "an", "and", "another", "answer", "any", "anyone", "anything", "app",
    "appear", "apple", "apply", "april", "are", "area", "around", "arrive", "art", "article", "as",
    "ask", "at", "august", "available", "away", "back", "bad", "balance", "bank", "base", "basic",
    "be", "because", "become", "bed", "been", "before", "begin", "behind", "being", "believe",
    "below", "best", "better", "between", "big", "bill", "billion", "bit", "black", "block",
    "blue", "board", "body", "book", "both", "box", "boy", "break", "bring", "brother", "budget",
    "build", "building", "business", "busy", "but", "button", "buy", "by", "call", "called",
    "came", "can", "cancel", "car", "card", "care", "carry", "case", "cat", "catch", "cause",
    "center", "central", "century", "certain", "chair", "chance", "change", "channel", "chapter",
    "charge", "chat", "check", "child", "children", "choice", "choose", "city", "class", "clean",
    "clear", "client", "close", "cloud", "code", "cold", "color", "column", "come", "comment",
    "common", "company", "compare", "complete", "computer", "condition", "confirm", "connect",
    "consider", "contact", "content", "continue", "contract", "control", "copy", "correct", "cost",
    "could", "count", "country", "couple", "course", "cover", "create", "credit", "current",
    "custom", "customer", "cut", "daily", "dark", "data", "date", "daughter", "day", "dead",
    "deadline", "deal", "dear", "december", "decide", "decision", "deep", "default", "delete",
    "deliver", "delivery", "demand", "demo", "department", "depend", "describe", "design", "desk",
    "detail", "detect", "develop", "device", "did", "different", "difficult", "direct", "discuss",
    "display", "do", "doc", "docs", "document", "does", "dog", "doing", "dollar", "dollars",
    "domain", "done", "door", "double", "down", "dozen", "draft", "draw", "drive", "drop",
    "during", "each", "early", "east", "easy", "eat", "edge", "edit", "editor", "effect", "eight",
    "either", "eleven", "else", "email", "empty", "enable", "end", "energy", "engine", "english",
    "enough", "enter", "entire", "entry", "error", "euro", "euros", "even", "evening", "event",
    "ever", "every", "everyone", "everything", "exact", "example", "except", "exchange", "execute",
    "exist", "expect", "experience", "explain", "export", "extra", "eye", "face", "fact", "fail",
    "failed", "fair", "fall", "family", "far", "fast", "father", "feature", "february", "fee",
    "feel", "feet", "few", "field", "fifteen", "fifth", "fifty", "figure", "file", "fill", "final",
    "find", "fine", "finish", "fire", "first", "five", "fix", "floor", "flow", "focus", "folder",
    "follow", "food", "foot", "for", "force", "forget", "form", "format", "forty", "forward",
    "found", "four", "fourteen", "fourth", "frame", "free", "friday", "friend", "from", "front",
    "full", "function", "future", "game", "gap", "gate", "general", "get", "girl", "give", "given",
    "glass", "global", "go", "goal", "going", "gold", "good", "got", "government", "grade",
    "grand", "graph", "gray", "great", "green", "ground", "group", "grow", "growth", "guard",
    "guess", "guide", "had", "half", "hand", "handle", "happen", "happened", "happy", "hard",
    "has", "have", "he", "head", "health", "hear", "heart", "heat", "heavy", "hello", "help",
    "her", "here", "hi", "high", "him", "his", "history", "hit", "hold", "home", "hope", "hot",
    "hotel", "hour", "hours", "house", "how", "however", "huge", "human", "hundred", "idea", "if",
    "image", "impact", "import", "important", "improve", "in", "include", "income", "increase",
    "index", "info", "information", "initial", "input", "inside", "install", "instead", "interest",
    "internal", "internet", "into", "invoice", "is", "issue", "it", "item", "items", "its",
    "january", "job", "join", "july", "june", "just", "keep", "key", "kind", "kitchen", "knew",
    "know", "known", "label", "labs", "land", "language", "large", "last", "late", "later",
    "latest", "launch", "law", "layer", "layout", "lead", "leader", "learn", "least", "leave",
    "left", "leg", "legal", "length", "less", "lesson", "let", "letter", "level", "library",
    "life", "light", "like", "likely", "limit", "line", "link", "list", "listen", "little", "live",
    "load", "local", "lock", "log", "login", "long", "look", "loop", "lose", "loss", "lost", "lot",
    "love", "low", "lower", "lunch", "machine", "made", "mail", "main", "major", "make", "man",
    "manage", "manager", "many", "map", "march", "mark", "market", "match", "material", "matter",
    "may", "maybe", "me", "meal", "mean", "measure", "media", "meet", "meeting", "member",
    "memory", "menu", "merge", "message", "method", "middle", "might", "mile", "million", "mind",
    "mine", "minimum", "minute", "minutes", "miss", "missing", "mix", "mobile", "mode", "model",
    "modern", "module", "moment", "monday", "money", "month", "more", "morning", "most", "mother",
    "motion", "move", "movie", "much", "music", "must", "my", "name", "narrow", "nation", "native",
    "natural", "nature", "near", "need", "negative", "neither", "network", "never", "new", "news",
    "next", "nice", "night", "nine", "nineteen", "ninety", "ninth", "no", "nobody", "node",
    "noise", "none", "noon", "nor", "normal", "north", "not", "note", "notes", "nothing", "notice",
    "november", "now", "number", "numbers", "object", "october", "of", "off", "offer", "office",
    "official", "often", "oh", "oil", "ok", "okay", "old", "on", "once", "one", "online", "only",
    "open", "operate", "option", "or", "order", "original", "other", "our", "out", "output",
    "outside", "over", "own", "owner", "pack", "package", "page", "pages", "paid", "pain", "paint",
    "pair", "panel", "paper", "paragraph", "parent", "park", "part", "partner", "party", "pass",
    "past", "patch", "path", "pattern", "pause", "pay", "payment", "peace", "peak", "people",
    "per", "percent", "perfect", "perform", "period", "person", "personal", "phase", "phone",
    "photo", "phrase", "pick", "picture", "piece", "pin", "place", "plain", "plan", "plane",
    "plant", "platform", "play", "player", "please", "plus", "point", "policy", "pool", "poor",
    "popular", "port", "position", "positive", "possible", "post", "pound", "power", "practice",
    "prefer", "prefix", "prepare", "present", "press", "pretty", "prevent", "previous", "price",
    "primary", "print", "priority", "private", "probably", "problem", "process", "produce",
    "product", "profile", "program", "project", "promise", "prompt", "proof", "proper", "property",
    "protect", "prove", "provide", "public", "pull", "push", "put", "quality", "quarter", "query",
    "question", "queue", "quick", "quiet", "quite", "quote", "race", "radio", "raise", "ran",
    "range", "rank", "rapid", "rare", "rate", "rather", "ratio", "raw", "reach", "read", "ready",
    "real", "really", "reason", "receive", "recent", "record", "recover", "red", "reduce",
    "reference", "refresh", "region", "register", "regular", "reject", "related", "release",
    "remain", "remember", "remind", "remote", "remove", "rename", "render", "rent", "repair",
    "repeat", "replace", "reply", "report", "request", "require", "research", "reset", "resolve",
    "resource", "respect", "respond", "response", "rest", "result", "resume", "retain", "return",
    "review", "revise", "rich", "ride", "right", "ring", "rise", "risk", "river", "road", "rock",
    "role", "roll", "room", "root", "rough", "round", "route", "row", "rule", "run", "running",
    "safe", "safety", "said", "sale", "sales", "same", "sample", "saturday", "save", "savior",
    "saw", "say", "scale", "scan", "scene", "schedule", "schema", "scheme", "school", "science",
    "scope", "score", "screen", "script", "scroll", "sea", "search", "season", "seat", "second",
    "secret", "section", "secure", "security", "see", "seed", "seem", "seen", "select", "self",
    "sell", "send", "senior", "sense", "sent", "sentence", "separate", "september", "sequence",
    "series", "serious", "serve", "server", "service", "session", "set", "setting", "settings",
    "settle", "seven", "seventeen", "seventh", "seventy", "several", "shall", "shape", "share",
    "sharp", "she", "sheet", "shell", "shift", "ship", "shop", "short", "shot", "should", "show",
    "shut", "side", "sign", "signal", "silent", "silver", "similar", "simple", "since", "sing",
    "single", "sir", "sister", "sit", "site", "six", "sixteen", "sixth", "sixty", "size", "skill",
    "skin", "sky", "sleep", "slice", "slide", "slow", "small", "smart", "smile", "smooth", "snap",
    "snow", "so", "social", "soft", "software", "solid", "solution", "solve", "some", "somebody",
    "someone", "something", "sometimes", "son", "song", "soon", "sorry", "sort", "sound", "source",
    "south", "space", "span", "speak", "speaker", "special", "specific", "speech", "speed",
    "spell", "spend", "spent", "split", "spoken", "spot", "spread", "spring", "sprint", "square",
    "stable", "stack", "staff", "stage", "stand", "standard", "star", "start", "started", "state",
    "station", "status", "stay", "step", "stick", "still", "stock", "stone", "stop", "stopped",
    "storage", "store", "story", "straight", "strange", "strategy", "stream", "street", "strength",
    "stress", "strict", "strike", "string", "strip", "strong", "structure", "student", "studio",
    "study", "stuff", "style", "subject", "submit", "success", "such", "sudden", "suggest", "suit",
    "sum", "summary", "summer", "sun", "sunday", "super", "supply", "support", "sure", "surface",
    "survey", "swap", "sweet", "swift", "switch", "symbol", "sync", "system", "tab", "table",
    "tag", "tail", "take", "talk", "tall", "tap", "target", "task", "taste", "tax", "tea", "teach",
    "team", "tech", "tell", "ten", "tenth", "term", "terminal", "terms", "test", "testing", "text",
    "than", "thank", "thanks", "that", "the", "their", "them", "theme", "then", "there", "these",
    "they", "thick", "thin", "thing", "things", "think", "third", "thirteen", "thirty", "this",
    "those", "though", "thought", "thousand", "thread", "three", "through", "throw", "thursday",
    "ticket", "tie", "tier", "tight", "time", "timeline", "timer", "tiny", "tip", "title", "to",
    "today", "together", "token", "told", "tomorrow", "tone", "too", "took", "tool", "top",
    "topic", "total", "touch", "tough", "tour", "toward", "town", "trace", "track", "trade",
    "traffic", "train", "training", "transfer", "transform", "tree", "trend", "trial", "trigger",
    "trim", "trip", "triple", "trouble", "true", "trust", "truth", "try", "tuesday", "turn",
    "twelve", "twenty", "twice", "two", "type", "typical", "under", "understand", "undo", "unit",
    "units", "universal", "unless", "until", "up", "update", "upgrade", "upload", "upon", "upper",
    "urban", "url", "us", "usage", "use", "used", "user", "users", "using", "usual", "usually",
    "valid", "value", "values", "variable", "variant", "various", "verb", "verify", "version",
    "very", "via", "vibe", "video", "view", "visit", "visual", "voice", "volume", "vote", "wait",
    "waiting", "wake", "walk", "wall", "want", "war", "warm", "warn", "warning", "was", "wash",
    "watch", "water", "wave", "way", "we", "weak", "wear", "weather", "web", "website",
    "wednesday", "week", "weekend", "weight", "welcome", "well", "went", "were", "west", "wet",
    "what", "whatever", "wheel", "when", "where", "whether", "which", "while", "white", "who",
    "whole", "whom", "whose", "why", "wide", "width", "wife", "wild", "will", "win", "wind",
    "window", "winter", "wire", "wise", "wish", "with", "within", "without", "woman", "women",
    "won", "wonder", "wood", "word", "words", "work", "worker", "working", "workshop", "world",
    "worry", "worse", "worst", "worth", "would", "wrap", "write", "writer", "writing", "written",
    "wrong", "wrote", "yard", "yeah", "year", "years", "yellow", "yes", "yesterday", "yet", "you",
    "young", "your", "yourself", "zero", "zone",
];

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn dictionary_applies_word_boundary_and_longest_first() {
        let corrections = vec![
            DictionaryCorrectionSnapshot::new("center", "Centre"),
            DictionaryCorrectionSnapshot::new("super center", "Supercenter"),
            DictionaryCorrectionSnapshot::new("parakeet", "Parakeet"),
        ];
        assert_eq!(
            DictionaryCorrectionApplier::apply(
                &corrections,
                "Visit the super center and center for parakeet info."
            ),
            "Visit the Supercenter and Centre for Parakeet info."
        );
        // Must not match inside another word
        assert_eq!(
            DictionaryCorrectionApplier::apply(&corrections, "centered parakeets"),
            "centered parakeets"
        );
    }

    #[test]
    fn dictionary_downcase_skips_sentence_initial() {
        let corrections = vec![DictionaryCorrectionSnapshot::new("Vibe", "vibe")];
        assert_eq!(
            DictionaryCorrectionApplier::apply(&corrections, "Vibe check. The Vibe is great."),
            "Vibe check. The vibe is great."
        );
    }

    #[test]
    fn learned_casing_respects_domains_emails_and_sentence_starts() {
        let mut casings = HashMap::new();
        casings.insert("figma".to_string(), "Figma".to_string());
        casings.insert("substack".to_string(), "Substack".to_string());
        casings.insert("vibe".to_string(), "vibe".to_string());
        casings.insert(
            "john.doe@company.com".to_string(),
            "John.Doe@Company.com".to_string(),
        );

        assert_eq!(
            LearnedCasingApplier::apply(
                &casings,
                "Open figma, check substack.com and @figma, mail john.doe@company.com. Vibe check with Vibe."
            ),
            "Open Figma, check substack.com and @figma, mail John.Doe@Company.com. Vibe check with vibe."
        );
    }

    #[test]
    fn post_paste_diff_learn_extracts_substitutions_merges_and_suggestions() {
        // Simple word correction within edit distance <= 3
        let learned = post_paste_diff_learn(
            "We deployed the app on Purcell yesterday.",
            "We deployed the app on Vercel yesterday.",
        );
        assert_eq!(learned.len(), 1);
        assert_eq!(learned[0].spoken, "Purcell");
        assert_eq!(learned[0].written, "Vercel");
        assert!(learned[0].written_is_proper_noun);

        // Multi-word merge ("web site" -> "website")
        let merge_learned = post_paste_diff_learn(
            "Check out the web site later today.",
            "Check out the website later today.",
        );
        assert_eq!(merge_learned.len(), 1);
        assert_eq!(merge_learned[0].spoken, "web site");
        assert_eq!(merge_learned[0].written, "website");

        // Phonetically close proper noun beyond strict distance becomes a suggestion
        let extracted = CorrectionDiffEngine::extract_with_suggestions(
            "Please invite savior to the design sync tomorrow.",
            "Please invite Xavier to the design sync tomorrow.",
        );
        // "savior" vs "xavier" has Levenshtein 3 -> auto-learn OR suggest; check at least one captured
        assert!(
            !extracted.corrections.is_empty() || !extracted.suggestions.is_empty()
        );

        // Distant phonetic merge ("tie s" -> "Thijs")
        let thijs = CorrectionDiffEngine::extract_with_suggestions(
            "Ask tie s about the release schedule today.",
            "Ask Thijs about the release schedule today.",
        );
        assert_eq!(thijs.suggestions.len(), 1);
        assert_eq!(thijs.suggestions[0].spoken, "tie s");
        assert_eq!(thijs.suggestions[0].written, "Thijs");

        // Completely rewritten text falls below 0.5 similarity ratio
        let unrelated = post_paste_diff_learn(
            "The quick brown fox jumps over the lazy dog.",
            "Completely unrelated sentence with zero matching words.",
        );
        assert!(unrelated.is_empty());
    }
}
