//! Removes filler words, stutters, inline self-repairs, and false starts from ASR output.
//!
//! Mirrors `Sources/Resonant/TextProcessing/FillerRemover.swift`.

use std::collections::HashSet;
use std::ops::Range;

/// Removes filler words and false starts from ASR output.
#[derive(Debug, Default, Clone, Copy)]
pub struct FillerRemover;

const FILLERS: &[&str] = &["um", "uh", "er", "ah", "hmm", "hm", "mhm"];

const STRONG_CORRECTION_SIGNALS: &[&str] = &[
    "scratch that",
    "scratch this",
    "strike that",
    "scrap that",
    "never mind",
    "cancel that",
    "forget that",
];

const WEAK_CORRECTION_SIGNALS: &[&str] = &[
    "wait but actually",
    "wait actually",
    "but actually",
    "no actually",
    "actually no",
    "sorry no",
    "no wait",
    "wait no",
];

const UNSAFE_REPLACEMENT_LEADING_WORDS: &[&str] = &[
    "actually", "although", "and", "because", "but", "however", "never", "no", "or", "so",
    "sorry", "then", "though", "wait",
];

const REPEATED_RESTART_WEAK_WORDS: &[&str] = &[
    "a", "an", "and", "are", "be", "been", "being", "but", "did", "do", "does", "for", "get",
    "got", "had", "has", "have", "i", "in", "is", "it", "new", "of", "on", "or", "so", "that",
    "the", "this", "to", "was", "we", "were", "with", "you",
];

const STUTTER_COLLAPSIBLE_WORDS: &[&str] = &[
    "a", "an", "the", "i", "we", "he", "she", "it", "they", "my", "your", "his", "its", "our",
    "their", "i'm", "we're", "you're", "they're", "it's", "he's", "she's", "that's", "there's",
];

const BOUNDARY_CROSSING_UNSAFE_REPLACEMENTS: &[&str] = &[
    "am", "are", "can", "could", "did", "do", "does", "had", "has", "have", "how", "is", "just",
    "let", "may", "might", "must", "please", "shall", "should", "was", "were", "what", "when",
    "where", "which", "who", "why", "will", "would",
];

const MINIMUM_REPLACEMENT_TAIL_WORD_COUNT: usize = 2;
const REPEATED_RESTART_MIN_PHRASE_WORDS: usize = 3;
const REPEATED_RESTART_MAX_PHRASE_WORDS: usize = 7;
const REPEATED_RESTART_MAX_ABANDONED_WORDS: usize = 4;
const MAXIMUM_BOUNDARY_CROSSING_TRAILING_WORDS: usize = 2;

#[derive(Debug, Clone)]
struct WordToken {
    normalized: String,
    range: Range<usize>,
}

impl FillerRemover {
    pub fn new() -> Self {
        Self
    }

    pub fn process(
        &self,
        text: &str,
        remove_fillers_enabled: bool,
        remove_false_starts_enabled: bool,
    ) -> String {
        let mut result = text.to_string();

        if remove_fillers_enabled {
            result = remove_fillers_from_text(&result);
        }

        if remove_false_starts_enabled {
            result = apply_inline_repairs(&result);
            result = remove_false_starts(&result);
        }

        result
    }
}

/// Convenience helper matching `FillerRemover::new().process(...)`.
pub fn process(
    text: &str,
    remove_fillers_enabled: bool,
    remove_false_starts_enabled: bool,
) -> String {
    FillerRemover.process(text, remove_fillers_enabled, remove_false_starts_enabled)
}

fn is_word_char(c: char) -> bool {
    c.is_alphabetic() || c.is_numeric() || c == '\'' || c == '-'
}

fn is_alnum_or_underscore(c: char) -> bool {
    c.is_alphanumeric() || c == '_'
}

fn is_filler_boundary_char(c: char) -> bool {
    c.is_alphanumeric() || c == '_' || c == '-'
}

fn is_horizontal_whitespace(c: char) -> bool {
    c == ' ' || c == '\t'
}

fn is_sentence_boundary(c: char) -> bool {
    matches!(c, '.' | '!' | '?' | '…' | '\n')
}

fn is_tail_junk(c: char) -> bool {
    c.is_whitespace() || matches!(c, '.' | ',' | ';' | ':' | '!' | '?' | '-' | '–' | '—')
}

fn remove_fillers_from_text(text: &str) -> String {
    if text.is_empty() {
        return String::new();
    }

    let filler_set: HashSet<&str> = FILLERS.iter().copied().collect();
    let mut out = String::with_capacity(text.len());
    let mut idx = 0;

    while idx < text.len() {
        let ch = text[idx..].chars().next().unwrap();
        if ch.is_alphabetic() {
            let prev_ok = idx == 0
                || !text[..idx]
                    .chars()
                    .next_back()
                    .is_some_and(is_filler_boundary_char);

            let mut end = idx;
            while end < text.len() {
                let c = text[end..].chars().next().unwrap();
                if c.is_alphabetic() {
                    end += c.len_utf8();
                } else {
                    break;
                }
            }

            let next_ok = end == text.len()
                || !text[end..]
                    .chars()
                    .next()
                    .is_some_and(is_filler_boundary_char);

            let token = &text[idx..end];
            if prev_ok && next_ok && filler_set.contains(token.to_lowercase().as_str()) {
                // Consume trailing commas and horizontal whitespace (preserve newlines).
                let mut skip = end;
                while skip < text.len() {
                    let c = text[skip..].chars().next().unwrap();
                    if c == ',' || is_horizontal_whitespace(c) {
                        skip += c.len_utf8();
                    } else {
                        break;
                    }
                }
                // Replace with a single space so adjacent words stay separated.
                out.push(' ');
                idx = skip;
                continue;
            }

            out.push_str(token);
            idx = end;
        } else {
            out.push(ch);
            idx += ch.len_utf8();
        }
    }

    let collapsed = collapse_horizontal_whitespace(&out);
    collapsed
        .trim_matches(|c: char| is_horizontal_whitespace(c))
        .to_string()
}

fn apply_inline_repairs(text: &str) -> String {
    let mut result = text.to_string();
    result = replace_x_or_y_sorry(&result);
    result = replace_x_comma_i_mean_y(&result);
    result = replace_x_comma_no_comma_y(&result);
    result = replace_x_or_rather_y(&result);
    result = apply_single_word_correction_repairs(&result);
    result = collapse_adjacent_stutters(&result);
    result = remove_repeated_restart_false_starts(&result);
    collapse_horizontal_whitespace(&result)
}

#[derive(Debug, Clone)]
struct AlnumToken {
    range: Range<usize>,
    lower: String,
}

fn alnum_tokens(text: &str) -> Vec<AlnumToken> {
    let mut tokens = Vec::new();
    let mut start: Option<usize> = None;
    for (idx, ch) in text.char_indices() {
        if is_alnum_or_underscore(ch) {
            if start.is_none() {
                start = Some(idx);
            }
        } else if let Some(s) = start.take() {
            tokens.push(AlnumToken {
                range: s..idx,
                lower: text[s..idx].to_lowercase(),
            });
        }
    }
    if let Some(s) = start {
        tokens.push(AlnumToken {
            range: s..text.len(),
            lower: text[s..].to_lowercase(),
        });
    }
    tokens
}

fn is_only_whitespace(s: &str) -> bool {
    !s.is_empty() && s.chars().all(|c| c.is_whitespace())
}

fn is_optional_comma_space(s: &str) -> bool {
    let mut saw_comma = false;
    for c in s.chars() {
        if c == ',' {
            if saw_comma {
                return false;
            }
            saw_comma = true;
        } else if !c.is_whitespace() {
            return false;
        }
    }
    saw_comma || !s.is_empty()
}

fn is_required_comma_space(s: &str) -> bool {
    let mut saw_comma = false;
    for c in s.chars() {
        if c == ',' {
            if saw_comma {
                return false;
            }
            saw_comma = true;
        } else if !c.is_whitespace() {
            return false;
        }
    }
    saw_comma
}

/// "X or Y, sorry" -> "Y"
fn replace_x_or_y_sorry(text: &str) -> String {
    let tokens = alnum_tokens(text);
    if tokens.len() < 4 {
        return text.to_string();
    }
    let mut edits: Vec<(Range<usize>, String)> = Vec::new();
    let mut i = 0;
    while i + 3 < tokens.len() {
        if tokens[i + 1].lower == "or"
            && tokens[i + 3].lower == "sorry"
            && is_only_whitespace(&text[tokens[i].range.end..tokens[i + 1].range.start])
            && is_only_whitespace(&text[tokens[i + 1].range.end..tokens[i + 2].range.start])
            && is_optional_comma_space(&text[tokens[i + 2].range.end..tokens[i + 3].range.start])
        {
            edits.push((
                tokens[i].range.start..tokens[i + 3].range.end,
                text[tokens[i + 2].range.clone()].to_string(),
            ));
            i += 4;
            continue;
        }
        i += 1;
    }
    apply_edits(text, edits)
}

/// "X, I mean Y" -> "Y" (comma required)
fn replace_x_comma_i_mean_y(text: &str) -> String {
    let tokens = alnum_tokens(text);
    if tokens.len() < 4 {
        return text.to_string();
    }
    let mut edits: Vec<(Range<usize>, String)> = Vec::new();
    let mut i = 0;
    while i + 3 < tokens.len() {
        if tokens[i + 1].lower == "i"
            && tokens[i + 2].lower == "mean"
            && is_required_comma_space(&text[tokens[i].range.end..tokens[i + 1].range.start])
            && is_only_whitespace(&text[tokens[i + 1].range.end..tokens[i + 2].range.start])
            && is_only_whitespace(&text[tokens[i + 2].range.end..tokens[i + 3].range.start])
        {
            edits.push((
                tokens[i].range.start..tokens[i + 3].range.end,
                text[tokens[i + 3].range.clone()].to_string(),
            ));
            i += 4;
            continue;
        }
        i += 1;
    }
    apply_edits(text, edits)
}

/// "X, no, Y" -> "Y" (commas required on both sides)
fn replace_x_comma_no_comma_y(text: &str) -> String {
    let tokens = alnum_tokens(text);
    if tokens.len() < 3 {
        return text.to_string();
    }
    let mut edits: Vec<(Range<usize>, String)> = Vec::new();
    let mut i = 0;
    while i + 2 < tokens.len() {
        if tokens[i + 1].lower == "no"
            && is_required_comma_space(&text[tokens[i].range.end..tokens[i + 1].range.start])
            && is_required_comma_space(&text[tokens[i + 1].range.end..tokens[i + 2].range.start])
        {
            edits.push((
                tokens[i].range.start..tokens[i + 2].range.end,
                text[tokens[i + 2].range.clone()].to_string(),
            ));
            i += 3;
            continue;
        }
        i += 1;
    }
    apply_edits(text, edits)
}

/// "X, or rather Y" / "X or rather Y" -> "Y"
fn replace_x_or_rather_y(text: &str) -> String {
    let tokens = alnum_tokens(text);
    if tokens.len() < 4 {
        return text.to_string();
    }
    let mut edits: Vec<(Range<usize>, String)> = Vec::new();
    let mut i = 0;
    while i + 3 < tokens.len() {
        let gap1 = &text[tokens[i].range.end..tokens[i + 1].range.start];
        let gap1_valid = gap1.chars().any(|c| c.is_whitespace())
            && is_optional_comma_space(gap1);
        if tokens[i + 1].lower == "or"
            && tokens[i + 2].lower == "rather"
            && gap1_valid
            && is_only_whitespace(&text[tokens[i + 1].range.end..tokens[i + 2].range.start])
            && is_only_whitespace(&text[tokens[i + 2].range.end..tokens[i + 3].range.start])
        {
            edits.push((
                tokens[i].range.start..tokens[i + 3].range.end,
                text[tokens[i + 3].range.clone()].to_string(),
            ));
            i += 4;
            continue;
        }
        i += 1;
    }
    apply_edits(text, edits)
}

/// Matches `X <sep> <weak_signal> <sep2> Y` where `X` and `Y` are single words.
fn apply_single_word_correction_repairs(text: &str) -> String {
    let tokens = alnum_tokens(text);
    if tokens.len() < 4 {
        return text.to_string();
    }

    let signal_words: Vec<Vec<&str>> = WEAK_CORRECTION_SIGNALS
        .iter()
        .map(|s| s.split_whitespace().collect())
        .collect();

    let mut edits: Vec<(Range<usize>, String)> = Vec::new();
    let mut i = 0;
    while i < tokens.len() {
        let mut matched_span: Option<(usize, usize)> = None;
        'sig: for sig in &signal_words {
            let sig_len = sig.len();
            if i + 1 + sig_len >= tokens.len() {
                continue;
            }
            for (k, &word) in sig.iter().enumerate() {
                if tokens[i + 1 + k].lower != word {
                    continue 'sig;
                }
                if k > 0
                    && !is_only_whitespace(
                        &text[tokens[i + k].range.end..tokens[i + 1 + k].range.start],
                    )
                {
                    continue 'sig;
                }
            }
            let sep1 = &text[tokens[i].range.end..tokens[i + 1].range.start];
            let sep2 = &text[tokens[i + sig_len].range.end..tokens[i + 1 + sig_len].range.start];
            if is_valid_correction_sep1(sep1) && is_valid_correction_sep2(sep2) {
                matched_span = Some((sig_len, i + 1 + sig_len));
                break;
            }
        }

        if let Some((_sig_len, repl_idx)) = matched_span {
            let replacement = &text[tokens[repl_idx].range.clone()];
            let lowered = &tokens[repl_idx].lower;
            let sep1 = &text[tokens[i].range.end..tokens[i + 1].range.start];

            let mut ok = !UNSAFE_REPLACEMENT_LEADING_WORDS.contains(&lowered.as_str());
            if ok && sep1.chars().any(|c| matches!(c, '.' | '!' | '?' | '…')) {
                if BOUNDARY_CROSSING_UNSAFE_REPLACEMENTS.contains(&lowered.as_str()) {
                    ok = false;
                } else {
                    let remainder = &text[tokens[repl_idx].range.end..];
                    if word_count_before_sentence_end(remainder)
                        > MAXIMUM_BOUNDARY_CROSSING_TRAILING_WORDS
                    {
                        ok = false;
                    }
                }
            }

            if ok {
                edits.push((
                    tokens[i].range.start..tokens[repl_idx].range.end,
                    replacement.to_string(),
                ));
                i = repl_idx + 1;
                continue;
            }
        }
        i += 1;
    }

    apply_edits(text, edits)
}

fn is_valid_correction_sep1(sep: &str) -> bool {
    if sep.is_empty() {
        return false;
    }
    // Either `\s*[,.;:!?]\s+` or `\s*,?\s+`
    let has_trailing_ws = sep.chars().next_back().is_some_and(|c| c.is_whitespace());
    if !has_trailing_ws {
        return false;
    }
    let mut punct_count = 0usize;
    for c in sep.chars() {
        if c.is_whitespace() {
            continue;
        }
        if matches!(c, ',' | '.' | ';' | ':' | '!' | '?' | '…') {
            punct_count += 1;
            if punct_count > 1 {
                return false;
            }
        } else {
            return false;
        }
    }
    true
}

fn is_valid_correction_sep2(sep: &str) -> bool {
    !sep.is_empty() && sep.chars().all(|c| c.is_whitespace() || c == ',' || c == '.')
}

fn word_count_before_sentence_end(text: &str) -> usize {
    let mut count = 0;
    let mut in_word = false;
    for ch in text.chars() {
        if is_sentence_boundary(ch) {
            break;
        }
        if is_word_char(ch) {
            if !in_word {
                count += 1;
                in_word = true;
            }
        } else {
            in_word = false;
        }
    }
    count
}

fn collapse_adjacent_stutters(text: &str) -> String {
    let tokens = word_tokens(text);
    if tokens.len() < 2 {
        return text.to_string();
    }

    let mut deletions: Vec<Range<usize>> = Vec::new();
    let mut index = 0;
    while index < tokens.len() {
        let normalized = &tokens[index].normalized;
        let mut run_end = index;
        while run_end + 1 < tokens.len()
            && tokens[run_end + 1].normalized == *normalized
            && text[tokens[run_end].range.end..tokens[run_end + 1].range.start]
                .chars()
                .all(is_horizontal_whitespace)
        {
            run_end += 1;
        }
        if run_end > index
            && STUTTER_COLLAPSIBLE_WORDS.contains(&normalized.as_str())
            && !looks_like_titled_proper_noun(&tokens, index, run_end, text)
        {
            deletions.push(tokens[index].range.end..tokens[run_end].range.end);
        }
        index = run_end + 1;
    }

    if deletions.is_empty() {
        return text.to_string();
    }

    let mut result = text.to_string();
    for range in deletions.into_iter().rev() {
        result.replace_range(range, "");
    }
    normalize_spacing_after_removal(&result)
}

fn looks_like_titled_proper_noun(
    tokens: &[WordToken],
    run_start: usize,
    run_end: usize,
    text: &str,
) -> bool {
    let dropped_copy_capitalized = (run_start + 1..=run_end).any(|idx| {
        text[tokens[idx].range.start..]
            .chars()
            .next()
            .is_some_and(|c| c.is_uppercase())
    });
    if !dropped_copy_capitalized {
        return false;
    }
    if run_end + 1 >= tokens.len() {
        return true;
    }
    text[tokens[run_end + 1].range.start..]
        .chars()
        .next()
        .is_some_and(|c| c.is_uppercase())
}

fn remove_repeated_restart_false_starts(text: &str) -> String {
    let mut result = text.to_string();
    let mut stripped = false;

    for _ in 0..3 {
        let Some(range) = repeated_restart_removal_range(&result) else {
            break;
        };
        result.replace_range(range, "");
        stripped = true;
        result = normalize_spacing_after_removal(&result);
    }

    if stripped {
        if let Some(first) = result.chars().next() {
            if first.is_lowercase() {
                let upper: String = first.to_uppercase().collect();
                result.replace_range(0..first.len_utf8(), &upper);
            }
        }
    }

    result
}

fn remove_false_starts(text: &str) -> String {
    let mut result = text.to_string();

    for _ in 0..3 {
        let Some(removal) = false_start_removal_range(&result) else {
            break;
        };
        let offset = removal.start;
        result.replace_range(removal, "");
        if offset < result.len() {
            if let Some(ch) = result[offset..].chars().next() {
                if ch.is_lowercase() {
                    let upper: String = ch.to_uppercase().collect();
                    result.replace_range(offset..offset + ch.len_utf8(), &upper);
                }
            }
        }
        result = normalize_spacing_after_removal(&result);
    }

    result
}

fn find_correction_signal_ranges(text: &str) -> Vec<(Range<usize>, bool)> {
    let tokens = alnum_tokens(text);
    if tokens.is_empty() {
        return Vec::new();
    }

    let mut all_signals: Vec<(Vec<&str>, bool)> = Vec::new();
    for s in STRONG_CORRECTION_SIGNALS {
        all_signals.push((s.split_whitespace().collect(), true));
    }
    for s in WEAK_CORRECTION_SIGNALS {
        all_signals.push((s.split_whitespace().collect(), false));
    }
    all_signals.sort_by(|a, b| b.0.len().cmp(&a.0.len()));

    let mut matches = Vec::new();
    let mut i = 0;
    while i < tokens.len() {
        let mut found = None;
        'sig: for (words, is_strong) in &all_signals {
            if i + words.len() > tokens.len() {
                continue;
            }
            for (k, &w) in words.iter().enumerate() {
                if tokens[i + k].lower != w {
                    continue 'sig;
                }
                if k > 0
                    && !is_only_whitespace(
                        &text[tokens[i + k - 1].range.end..tokens[i + k].range.start],
                    )
                {
                    continue 'sig;
                }
            }
            let start = tokens[i].range.start;
            let end = tokens[i + words.len() - 1].range.end;
            found = Some((start..end, *is_strong, words.len()));
            break;
        }
        if let Some((range, is_strong, consumed)) = found {
            matches.push((range, is_strong));
            i += consumed;
        } else {
            i += 1;
        }
    }
    matches
}

fn false_start_removal_range(text: &str) -> Option<Range<usize>> {
    for (cue_range, is_strong) in find_correction_signal_ranges(text) {
        let Some(tail_start) = safe_replacement_tail_start(cue_range.end, text) else {
            continue;
        };

        let sentence_start = start_of_sentence_before(cue_range.start, text);
        if contains_word_character(&text[sentence_start..cue_range.start]) {
            return Some(sentence_start..tail_start);
        }

        if is_strong {
            if let Some(prev_start) = start_of_previous_sentence(sentence_start, text) {
                return Some(prev_start..tail_start);
            }
        }
    }
    None
}

fn safe_replacement_tail_start(cue_end: usize, text: &str) -> Option<usize> {
    let mut start = cue_end;
    while start < text.len() {
        let ch = text[start..].chars().next().unwrap();
        if is_tail_junk(ch) {
            start += ch.len_utf8();
        } else {
            break;
        }
    }
    if start >= text.len() {
        return None;
    }
    let tail = &text[start..];
    if replacement_tail_word_count(tail) < MINIMUM_REPLACEMENT_TAIL_WORD_COUNT {
        return None;
    }
    let first = first_word(tail)?.to_lowercase();
    if UNSAFE_REPLACEMENT_LEADING_WORDS.contains(&first.as_str()) {
        return None;
    }
    if starts_with_correction_signal(tail) {
        return None;
    }
    Some(start)
}

fn start_of_sentence_before(index: usize, text: &str) -> usize {
    let mut boundary_after = 0;
    for (pos, ch) in text[..index].char_indices().rev() {
        if is_sentence_boundary(ch) {
            boundary_after = pos + ch.len_utf8();
            break;
        }
    }
    let mut start = boundary_after;
    while start < index {
        let ch = text[start..].chars().next().unwrap();
        if is_word_char(ch) {
            break;
        }
        start += ch.len_utf8();
    }
    start
}

fn start_of_previous_sentence(sentence_start: usize, text: &str) -> Option<usize> {
    let mut cursor = sentence_start;
    let mut saw_sentence_punct = false;
    for (pos, ch) in text[..sentence_start].char_indices().rev() {
        if is_word_char(ch) {
            break;
        }
        if ch == '\n' {
            return None;
        }
        if matches!(ch, '.' | '!' | '?' | '…') {
            saw_sentence_punct = true;
        }
        cursor = pos;
    }
    if !saw_sentence_punct || cursor == 0 {
        return None;
    }
    let prev_start = start_of_sentence_before(cursor, text);
    if prev_start < cursor && contains_word_character(&text[prev_start..cursor]) {
        Some(prev_start)
    } else {
        None
    }
}

fn contains_word_character(s: &str) -> bool {
    s.chars().any(is_word_char)
}

fn starts_with_correction_signal(text: &str) -> bool {
    let lowered = text.to_lowercase();
    STRONG_CORRECTION_SIGNALS
        .iter()
        .chain(WEAK_CORRECTION_SIGNALS.iter())
        .any(|signal| {
            lowered == *signal
                || lowered.starts_with(&format!("{signal} "))
                || lowered.starts_with(&format!("{signal},"))
                || lowered.starts_with(&format!("{signal}."))
        })
}

fn replacement_tail_word_count(text: &str) -> usize {
    text.split(|c: char| !is_word_char(c))
        .filter(|s| !s.is_empty())
        .count()
}

fn first_word(text: &str) -> Option<&str> {
    text.split(|c: char| !is_word_char(c))
        .find(|s| !s.is_empty())
}

fn repeated_restart_removal_range(text: &str) -> Option<Range<usize>> {
    let tokens = word_tokens(text);
    if tokens.len() < REPEATED_RESTART_MIN_PHRASE_WORDS * 2 + 2 {
        return None;
    }

    let max_len = REPEATED_RESTART_MAX_PHRASE_WORDS.min((tokens.len() - 2) / 2);
    for phrase_len in (REPEATED_RESTART_MIN_PHRASE_WORDS..=max_len).rev() {
        for first_start in 0..tokens.len() {
            let first_end = first_start + phrase_len;
            if first_end >= tokens.len() {
                continue;
            }
            let min_second = first_end + 1;
            let max_second = (first_end + REPEATED_RESTART_MAX_ABANDONED_WORDS)
                .min(tokens.len().saturating_sub(phrase_len + 1));
            if min_second > max_second {
                continue;
            }
            for second_start in min_second..=max_second {
                if !phrase_matches(&tokens, first_start, second_start, phrase_len) {
                    continue;
                }
                let phrase = &tokens[first_start..first_end];
                if !phrase_has_distinctive_token(phrase) {
                    continue;
                }
                let abandoned = &tokens[first_end..second_start];
                if !abandoned_words_look_like_restart(abandoned) {
                    continue;
                }
                return Some(tokens[first_start].range.start..tokens[second_start].range.start);
            }
        }
    }
    None
}

fn word_tokens(text: &str) -> Vec<WordToken> {
    let mut tokens = Vec::new();
    let mut start: Option<usize> = None;
    for (idx, ch) in text.char_indices() {
        if is_word_char(ch) {
            if start.is_none() {
                start = Some(idx);
            }
        } else if let Some(s) = start.take() {
            tokens.push(WordToken {
                normalized: text[s..idx].to_lowercase(),
                range: s..idx,
            });
        }
    }
    if let Some(s) = start {
        tokens.push(WordToken {
            normalized: text[s..].to_lowercase(),
            range: s..text.len(),
        });
    }
    tokens
}

fn phrase_matches(
    tokens: &[WordToken],
    first_start: usize,
    second_start: usize,
    length: usize,
) -> bool {
    (0..length).all(|offset| {
        tokens[first_start + offset].normalized == tokens[second_start + offset].normalized
    })
}

fn phrase_has_distinctive_token(tokens: &[WordToken]) -> bool {
    tokens.iter().any(|t| {
        t.normalized.chars().count() > 3
            && !REPEATED_RESTART_WEAK_WORDS.contains(&t.normalized.as_str())
    })
}

fn abandoned_words_look_like_restart(tokens: &[WordToken]) -> bool {
    if tokens.is_empty() || tokens.len() > REPEATED_RESTART_MAX_ABANDONED_WORDS {
        return false;
    }
    if UNSAFE_REPLACEMENT_LEADING_WORDS.contains(&tokens[0].normalized.as_str()) {
        return false;
    }
    tokens.iter().any(|t| {
        t.normalized.chars().count() > 2
            && !REPEATED_RESTART_WEAK_WORDS.contains(&t.normalized.as_str())
    })
}

fn apply_edits(text: &str, mut edits: Vec<(Range<usize>, String)>) -> String {
    if edits.is_empty() {
        return text.to_string();
    }
    edits.sort_by(|a, b| b.0.start.cmp(&a.0.start));
    let mut result = text.to_string();
    for (range, replacement) in edits {
        result.replace_range(range, &replacement);
    }
    result
}

fn normalize_spacing_after_removal(text: &str) -> String {
    let collapsed = collapse_horizontal_whitespace(text);
    // Remove horizontal spaces directly before punctuation `.,;:!?`
    let mut out = String::with_capacity(collapsed.len());
    let chars: Vec<char> = collapsed.chars().collect();
    let mut i = 0;
    while i < chars.len() {
        if is_horizontal_whitespace(chars[i]) {
            let mut j = i;
            while j < chars.len() && is_horizontal_whitespace(chars[j]) {
                j += 1;
            }
            if j < chars.len() && matches!(chars[j], '.' | ',' | ';' | ':' | '!' | '?') {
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
    out.trim_matches(is_horizontal_whitespace).to_string()
}

/// Collapses runs of horizontal whitespace to a single space while preserving
/// newlines (single or paragraph breaks). Spaces hugging a newline are trimmed.
fn collapse_horizontal_whitespace(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let mut pending_space = false;

    for ch in text.chars() {
        if ch == '\n' {
            pending_space = false;
            out.push('\n');
        } else if ch.is_whitespace() {
            if !out.is_empty() && !out.ends_with('\n') {
                pending_space = true;
            }
        } else {
            if pending_space {
                out.push(' ');
                pending_space = false;
            }
            out.push(ch);
        }
    }

    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn strips_fillers_preserving_hyphenated_words_and_newlines() {
        let remover = FillerRemover::new();
        assert_eq!(
            remover.process("Um, I think uh we should ship it.", true, false),
            "I think we should ship it."
        );
        // Hyphen guard: "Mm-hmm" must not be mangled into "Mm-"
        assert_eq!(
            remover.process("Mm-hmm, that works.", true, false),
            "Mm-hmm, that works."
        );
        // Preserves paragraph breaks
        assert_eq!(
            remover.process("First paragraph um here.\n\nUh second paragraph.", true, false),
            "First paragraph here.\n\nsecond paragraph."
        );
    }

    #[test]
    fn respects_disabled_flags() {
        let remover = FillerRemover::new();
        assert_eq!(
            remover.process("Um, call at noon scratch that call at one", false, false),
            "Um, call at noon scratch that call at one"
        );
    }

    #[test]
    fn removes_strong_false_starts_including_across_period() {
        let remover = FillerRemover::new();
        assert_eq!(
            remover.process("call at noon scratch that call at one", false, true),
            "Call at one"
        );
        assert_eq!(
            remover.process("Call Priya at noon. Scratch that call her at one", false, true),
            "Call her at one"
        );
        // Preserves earlier completed sentences before the retracted one
        assert_eq!(
            remover.process(
                "Send the deck first. Call Priya at noon scratch that call her at one",
                false,
                true
            ),
            "Send the deck first. Call her at one"
        );
    }

    #[test]
    fn weak_signals_do_not_retract_across_sentence_start() {
        let remover = FillerRemover::new();
        assert_eq!(
            remover.process("Actually no, I disagree with that plan.", false, true),
            "Actually no, I disagree with that plan."
        );
        assert_eq!(
            remover.process("Meet on Tuesday, no actually Wednesday.", false, true),
            "Meet on Wednesday."
        );
        assert_eq!(
            remover.process("The deadline is Tuesday. Actually no Wednesday.", false, true),
            "The deadline is Wednesday."
        );
    }

    #[test]
    fn applies_inline_repairs() {
        let remover = FillerRemover::new();
        assert_eq!(
            remover.process("Meet Tuesday or Wednesday, sorry", false, true),
            "Meet Wednesday"
        );
        assert_eq!(
            remover.process("Meet Tuesday, I mean Wednesday", false, true),
            "Meet Wednesday"
        );
        // Without comma, "I mean" is preserved
        assert_eq!(
            remover.process("yeah I mean yes", false, true),
            "yeah I mean yes"
        );
        assert_eq!(
            remover.process("Send to Bob, no, Alice", false, true),
            "Send to Alice"
        );
        assert_eq!(
            remover.process("Send to Bob or rather Alice", false, true),
            "Send to Alice"
        );
    }

    #[test]
    fn collapses_weak_stutters_but_preserves_titles_and_emphatic_doubles() {
        let remover = FillerRemover::new();
        assert_eq!(
            remover.process("the the button", false, true),
            "the button"
        );
        assert_eq!(
            remover.process("I I I think so", false, true),
            "I think so"
        );
        assert_eq!(
            remover.process("the The Office is funny", false, true),
            "the The Office is funny"
        );
        assert_eq!(
            remover.process("She had had enough", false, true),
            "She had had enough"
        );
        assert_eq!(
            remover.process("very very good", false, true),
            "very very good"
        );
    }

    #[test]
    fn removes_repeated_restart_false_starts() {
        let remover = FillerRemover::new();
        assert_eq!(
            remover.process(
                "we should schedule the quarterly review we should schedule the annual review tomorrow",
                false,
                true
            ),
            "We should schedule the annual review tomorrow"
        );
    }
}
