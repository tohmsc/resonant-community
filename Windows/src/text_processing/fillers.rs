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

// Function words that genuinely cannot end a clause before a comma.
const COMMA_UNSAFE_PRECEDING_WORDS: &[&str] = &[
    "a", "an", "the", "of", "into", "onto", "every", "my", "your", "our", "their", "its", "and",
    "or", "but", "if", "whether", "because", "although", "while", "unless", "until",
];

const SCOPING_MODIFIER_PREPOSITIONS: &[&str] = &[
    "in", "on", "at", "for", "of", "to", "with", "from", "by", "about", "under", "within",
    "across", "during", "regarding", "concerning",
];

const REPEATED_RESTART_SUBJECT_PRONOUN_STARTS: &[&str] = &[
    "i", "we", "you", "he", "she", "they", "i'm", "we're", "you're", "they're", "he's", "she's",
];

const REPEATED_RESTART_DANGLING_PREPOSITIONS: &[&str] = &[
    "in", "at", "on", "to", "for", "with", "of", "from", "into", "onto", "by", "about",
];

const LOWERCASE_CONTINUING_ABBREVIATIONS: &[&str] = &[
    "e.g", "i.e", "etc", "vs", "dr", "mr", "mrs", "ms", "st", "prof", "sr", "jr",
];

const REPEATED_RESTART_COORDINATOR_WORDS: &[&str] =
    &["and", "or", "but", "nor", "yet", "versus", "vs"];

const REPEATED_RESTART_UNSAFE_PHRASE_START_WORDS: &[&str] = &[
    "a", "an", "the", "and", "or", "but", "nor", "yet", "if", "then", "also", "so", "while",
    "when", "where", "because", "although", "though", "unless", "until", "since", "that",
    "which", "who",
];

const REPEATED_RESTART_ABANDONED_FORBIDDEN_WORDS: &[&str] = &[
    "and", "or", "but", "nor", "yet", "plus", "versus", "vs", "than", "while", "whereas",
    "when", "where", "if", "because", "although", "though", "after", "before", "until", "unless",
    "since", "so", "then", "should", "must", "will", "would", "can", "could", "may", "might",
    "shall",
];

const REPEATED_RESTART_ABANDONED_FORBIDDEN_FIRST_WORDS: &[&str] = &["is", "was", "are", "were"];

const REPEATED_RESTART_ABANDONED_FORBIDDEN_LAST_WORDS: &[&str] = &[
    "of", "at", "to", "in", "on", "for", "from", "with", "by", "into", "onto", "about", "over",
    "under", "through", "between", "against", "as", "than", "that", "is", "was", "are", "were",
    "be", "been", "being", "become", "becomes", "became", "equal", "equals", "equaled", "match",
    "matches", "matched", "beat", "beats", "exceed", "exceeds", "exceeded", "replace",
    "replaces", "replaced", "follow", "follows", "followed", "precede", "precedes", "preceded",
    "mirror", "mirrors", "mirrored", "resemble", "resembles", "resembled", "override",
    "overrides", "overrode", "outweigh", "outweighs", "compare", "compares", "compared", "differ",
    "differs", "differed", "complement", "complements", "complemented", "called", "calls",
    "know", "knows", "knew", "think", "thinks", "thought", "said", "says", "below", "above",
];

const REPEATED_RESTART_TRAILING_ARTICLES: &[&str] = &["a", "an", "the"];

const ENUMERATOR_NUMBER_WORDS: &[&str] = &[
    "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten",
    "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen",
    "nineteen", "twenty", "thirty", "forty", "fifty", "first", "second", "third", "fourth",
    "fifth", "sixth", "seventh", "eighth", "ninth", "tenth",
];

const CONTRASTIVE_WORD_PAIRS: &[&str] = &[
    "left|right", "right|left", "top|bottom", "bottom|top", "start|end", "end|start",
    "open|close", "close|open", "in|out", "out|in", "up|down", "down|up", "high|low", "low|high",
    "small|large", "large|small", "short|long", "long|short", "old|new", "new|old",
    "before|after", "after|before", "public|private", "private|public", "local|remote",
    "remote|local", "client|server", "server|client", "light|dark", "dark|light", "true|false",
    "false|true", "on|off", "off|on", "yes|no", "no|yes", "a|b", "b|c", "x|y", "y|z",
    "here|there", "there|here",
];

const INLINE_REPAIR_ALWAYS_UNSAFE_SOURCE_WORDS: &[&str] = &[
    "yeah", "yep", "yup", "nah", "nope", "actually", "honestly", "basically", "anyway",
    "alright", "hmm", "uh", "um", "so", "well", "really", "totally", "definitely", "obviously",
    "clearly", "apparently", "maybe", "perhaps", "please", "thanks", "hello", "hi",
];

const INLINE_REPAIR_BOUNDARY_UNSAFE_SOURCE_WORDS: &[&str] = &[
    "no", "yes", "okay", "ok", "right", "sure", "great", "fine", "true", "good", "cool", "nice",
    "look", "listen", "hey", "wait", "sorry", "like", "just", "mean", "oh", "boy", "man", "wow",
    "dude", "bro", "gosh", "jeez",
];

const INLINE_REPAIR_SAME_CLASS_FAMILIES: &[&[&str]] = &[
    &["a", "an", "the"],
    &["yes", "no"],
    &["here", "there"],
    &["this", "that"],
    &["these", "those"],
    &["i", "you", "he", "she", "it", "we", "they"],
    &["me", "you", "him", "her", "it", "us", "them"],
    &["my", "your", "his", "her", "its", "our", "their"],
    &["mine", "yours", "his", "hers", "its", "ours", "theirs"],
];

const DEFINITIONAL_CONTINUATION_REJECT_LEADING_WORDS: &[&str] = &[
    "not", "never", "rather", "instead", "meaning", "especially", "specifically", "unless", "as",
    "if", "when", "whenever", "while", "whereas", "although", "though", "because", "since",
    "until", "where", "whether", "excluding", "including", "except", "beyond",
];

const INLINE_REPAIR_TEMPORAL_WORDS: &[&str] = &[
    "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday", "january",
    "february", "march", "april", "may", "june", "july", "august", "september", "october",
    "november", "december", "today", "tomorrow", "yesterday", "tonight", "noon", "midnight",
    "morning", "afternoon", "evening", "night",
];

const INLINE_REPAIR_UNSAFE_TARGET_WORDS: &[&str] = &[
    "a", "an", "the", "this", "that", "these", "those", "i", "you", "he", "she", "it", "we",
    "they", "me", "him", "her", "us", "them", "my", "your", "his", "its", "our", "their", "how",
    "what", "when", "where", "who", "whom", "whose", "why", "which", "if", "whether", "yes",
    "no", "yeah", "yep", "nah", "nope", "not", "never", "just", "like", "there", "here", "all",
    "some", "any", "every", "both", "each", "maybe", "perhaps", "actually", "basically",
    "really", "so", "and", "or", "but", "because", "although", "though", "then", "still",
    "also", "well", "okay", "ok", "sorry", "wait", "do", "does", "did", "can", "could", "will",
    "would", "should", "shall", "may", "might", "must", "is", "are", "was", "were", "be",
    "been", "being", "have", "has", "had", "let",
];

const DEFINITIONAL_BY_CONNECTORS: &[&str] = &["and", "but", "so", "well", "now", "also", "here"];
const DEFINITIONAL_LOCATIVE_DETERMINERS: &[&str] =
    &["the", "a", "an", "my", "your", "our", "his", "her", "their", "this", "that"];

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

fn is_trailing_punctuation_char(c: char) -> bool {
    matches!(
        c,
        '.' | ',' | ';' | ':' | '!' | '?' | '…' | ')' | ']' | '}' | '"' | '”' | '’'
    )
}

fn find_filler_run_ranges(text: &str, filler_set: &HashSet<&str>) -> Vec<Range<usize>> {
    let mut single_hits: Vec<Range<usize>> = Vec::new();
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

            if prev_ok
                && next_ok
                && filler_set.contains(text[idx..end].to_lowercase().as_str())
            {
                single_hits.push(idx..end);
            }
            idx = end;
        } else {
            idx += ch.len_utf8();
        }
    }

    let mut runs: Vec<Range<usize>> = Vec::new();
    for hit in single_hits {
        if let Some(last) = runs.last_mut() {
            let gap = &text[last.end..hit.start];
            if !gap.is_empty() && gap.chars().all(|c| c == ',' || c == ' ' || c == '\t') {
                last.end = hit.end;
                continue;
            }
        }
        runs.push(hit);
    }
    runs
}

fn sentence_terminator_end(index: usize, text: &str) -> Option<usize> {
    let ch = text[index..].chars().next()?;
    if !matches!(ch, '.' | '!' | '?' | '…') {
        return None;
    }
    if ch == '.' {
        let mut end = index + ch.len_utf8();
        while end < text.len() && text[end..].starts_with('.') {
            end += 1;
        }
        Some(end)
    } else {
        Some(index + ch.len_utf8())
    }
}

fn word_immediately_before(index: usize, text: &str) -> Option<&str> {
    let mut end = index;
    while end > 0 {
        let prev_ch = text[..end].chars().next_back()?;
        if is_horizontal_whitespace(prev_ch) {
            end -= prev_ch.len_utf8();
        } else {
            break;
        }
    }
    let mut start = end;
    while start > 0 {
        let prev_ch = text[..start].chars().next_back()?;
        if is_word_char(prev_ch) {
            start -= prev_ch.len_utf8();
        } else {
            break;
        }
    }
    (start < end).then(|| &text[start..end])
}

fn is_lowercase_continuing_abbreviation_ending(dot_idx: usize, text: &str) -> bool {
    let mut start = dot_idx;
    while start > 0 {
        let ch = text[..start].chars().next_back().unwrap();
        if ch.is_alphabetic() || ch == '.' {
            start -= ch.len_utf8();
        } else {
            break;
        }
    }
    let token = text[start..dot_idx].to_lowercase();
    LOWERCASE_CONTINUING_ABBREVIATIONS.contains(&token.as_str())
}

fn line_has_sentence_punctuation(from: usize, text: &str) -> bool {
    for ch in text[from..].chars() {
        if ch == '\n' {
            return false;
        }
        if matches!(ch, '.' | '!' | '?' | '…') {
            return true;
        }
    }
    false
}

fn capitalize_word_start_if_appropriate(byte_offset: usize, text: &mut String) {
    if byte_offset >= text.len() {
        return;
    }
    let Some(first) = text[byte_offset..].chars().next() else {
        return;
    };
    if !first.is_lowercase() {
        return;
    }
    // Preserve camelCase identifiers like "iPhone" or "macOS".
    let mut cursor = byte_offset + first.len_utf8();
    while cursor < text.len() {
        let ch = text[cursor..].chars().next().unwrap();
        if !is_word_char(ch) {
            break;
        }
        if ch.is_uppercase() {
            return;
        }
        cursor += ch.len_utf8();
    }
    let upper: String = first.to_uppercase().collect();
    text.replace_range(byte_offset..byte_offset + first.len_utf8(), &upper);
}

fn remove_fillers_from_text(text: &str) -> String {
    if text.is_empty() {
        return String::new();
    }

    let filler_set: HashSet<&str> = FILLERS.iter().copied().collect();
    let matches = find_filler_run_ranges(text, &filler_set);
    if matches.is_empty() {
        return collapse_horizontal_whitespace(text)
            .trim_matches(is_horizontal_whitespace)
            .to_string();
    }

    let mut result = text.to_string();
    for match_range in matches.into_iter().rev() {
        let run_started_uppercase = result[match_range.start..]
            .chars()
            .next()
            .is_some_and(|c| c.is_uppercase());

        // Scan left across horizontal whitespace only (never cross newlines).
        let mut before_ws = match_range.start;
        while before_ws > 0 {
            let prev = result[..before_ws].chars().next_back().unwrap();
            if is_horizontal_whitespace(prev) {
                before_ws -= prev.len_utf8();
            } else {
                break;
            }
        }

        let at_line_start = before_ws == 0 || result[..before_ws].ends_with('\n');
        let after_ellipsis = if before_ws > 0 {
            let prev = result[..before_ws].chars().next_back().unwrap();
            let prev_idx = before_ws - prev.len_utf8();
            prev == '…' || (prev == '.' && prev_idx > 0 && result[..prev_idx].ends_with('.'))
        } else {
            false
        };
        let after_hard_sentence_end = if before_ws > 0 && !after_ellipsis {
            let prev = result[..before_ws].chars().next_back().unwrap();
            let prev_idx = before_ws - prev.len_utf8();
            matches!(prev, '.' | '!' | '?')
                && !(prev == '.' && is_lowercase_continuing_abbreviation_ending(prev_idx, &result))
        } else {
            false
        };
        let after_sentence_end = after_hard_sentence_end || after_ellipsis;
        let after_comma = before_ws > 0 && result[..before_ws].ends_with(',');

        // Scan right across horizontal whitespace only.
        let mut after_ws = match_range.end;
        while after_ws < result.len() {
            let c = result[after_ws..].chars().next().unwrap();
            if is_horizontal_whitespace(c) {
                after_ws += c.len_utf8();
            } else {
                break;
            }
        }

        let mut delete_start;
        let mut delete_end;
        let mut replacement;
        let mut should_capitalize_next = false;

        if at_line_start || after_sentence_end {
            if let Some(terminator_end) = sentence_terminator_end(after_ws, &result) {
                delete_start = before_ws;
                delete_end = terminator_end;
                while delete_end < result.len() {
                    let c = result[delete_end..].chars().next().unwrap();
                    if is_horizontal_whitespace(c) {
                        delete_end += c.len_utf8();
                    } else {
                        break;
                    }
                }
                let has_following_same_line_text =
                    delete_end < result.len() && !result[delete_end..].starts_with('\n');
                replacement = if after_sentence_end && has_following_same_line_text {
                    " "
                } else {
                    ""
                };
                should_capitalize_next =
                    after_hard_sentence_end || at_line_start || run_started_uppercase;
            } else {
                delete_start = before_ws;
                delete_end = match_range.end;
                let mut consumed_comma = false;
                while delete_end < result.len() {
                    let c = result[delete_end..].chars().next().unwrap();
                    if c == ',' || is_horizontal_whitespace(c) {
                        if c == ',' {
                            consumed_comma = true;
                        }
                        delete_end += c.len_utf8();
                    } else {
                        break;
                    }
                }
                let needs_space = after_sentence_end
                    && delete_end < result.len()
                    && !result[delete_end..].starts_with('\n')
                    && !result[delete_end..]
                        .chars()
                        .next()
                        .is_some_and(is_trailing_punctuation_char);
                replacement = if needs_space { " " } else { "" };
                should_capitalize_next = after_hard_sentence_end
                    || run_started_uppercase
                    || (at_line_start
                        && (consumed_comma || line_has_sentence_punctuation(delete_end, &result)));
            }

            if at_line_start
                && (delete_end == result.len() || result[delete_end..].starts_with('\n'))
            {
                while delete_end < result.len() {
                    let c = result[delete_end..].chars().next().unwrap();
                    if c == '\n' || is_horizontal_whitespace(c) {
                        delete_end += c.len_utf8();
                    } else {
                        break;
                    }
                }
                if delete_end == result.len() {
                    while delete_start > 0 {
                        let c = result[..delete_start].chars().next_back().unwrap();
                        if c == '\n' || is_horizontal_whitespace(c) {
                            delete_start -= c.len_utf8();
                        } else {
                            break;
                        }
                    }
                    replacement = "";
                    should_capitalize_next = false;
                } else {
                    replacement = "";
                    should_capitalize_next = true;
                }
            }
        } else if after_comma {
            let comma_idx = before_ws - 1;
            let unsafe_before_comma = word_immediately_before(comma_idx, &result)
                .is_some_and(|w| COMMA_UNSAFE_PRECEDING_WORDS.contains(&w.to_lowercase().as_str()));

            if result[after_ws..].starts_with(',') {
                delete_end = after_ws + 1;
                while delete_end < result.len() {
                    let c = result[delete_end..].chars().next().unwrap();
                    if is_horizontal_whitespace(c) {
                        delete_end += c.len_utf8();
                    } else {
                        break;
                    }
                }
                delete_start = if unsafe_before_comma {
                    comma_idx
                } else {
                    before_ws
                };
                let needs_space = delete_end < result.len()
                    && !result[delete_end..].starts_with('\n')
                    && !result[delete_end..]
                        .chars()
                        .next()
                        .is_some_and(is_trailing_punctuation_char);
                replacement = if needs_space { " " } else { "" };
            } else if result[after_ws..]
                .chars()
                .next()
                .is_some_and(is_trailing_punctuation_char)
            {
                delete_start = comma_idx;
                delete_end = after_ws;
                replacement = "";
            } else {
                delete_start = if unsafe_before_comma {
                    comma_idx
                } else {
                    before_ws
                };
                delete_end = after_ws;
                let needs_space = delete_end < result.len()
                    && !result[delete_end..].starts_with('\n')
                    && !result[delete_end..]
                        .chars()
                        .next()
                        .is_some_and(is_trailing_punctuation_char);
                replacement = if needs_space { " " } else { "" };
            }
        } else {
            delete_start = before_ws;
            delete_end = match_range.end;
            while delete_end < result.len() {
                let c = result[delete_end..].chars().next().unwrap();
                if c == ',' || is_horizontal_whitespace(c) {
                    delete_end += c.len_utf8();
                } else {
                    break;
                }
            }
            let needs_space = delete_end < result.len()
                && !result[delete_end..].starts_with('\n')
                && !result[delete_end..]
                    .chars()
                    .next()
                    .is_some_and(is_trailing_punctuation_char);
            replacement = if needs_space { " " } else { "" };
        }

        let offset_after = delete_start + replacement.len();
        result.replace_range(delete_start..delete_end, replacement);

        if should_capitalize_next {
            capitalize_word_start_if_appropriate(offset_after, &mut result);
        }
    }

    collapse_horizontal_whitespace(&result)
        .trim_matches(is_horizontal_whitespace)
        .to_string()
}

fn apply_inline_repairs(text: &str) -> String {
    let mut result = text.to_string();
    result = replace_x_or_y_sorry(&result);
    result = apply_guarded_word_swap(&result, GuardedSwapKind::IMean);
    result = apply_guarded_word_swap(&result, GuardedSwapKind::CommaNo);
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

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum GuardedSwapKind {
    IMean,
    CommaNo,
}

fn apply_guarded_word_swap(text: &str, kind: GuardedSwapKind) -> String {
    let tokens = word_tokens(text);
    let min_tokens = match kind {
        GuardedSwapKind::IMean => 4,
        GuardedSwapKind::CommaNo => 3,
    };
    if tokens.len() < min_tokens {
        return text.to_string();
    }

    let mut candidate_matches: Vec<(Range<usize>, Range<usize>, Range<usize>)> = Vec::new();
    let mut i = 0;
    match kind {
        GuardedSwapKind::IMean => {
            while i + 3 < tokens.len() {
                if tokens[i + 1].normalized == "i"
                    && tokens[i + 2].normalized == "mean"
                    && is_required_comma_space(&text[tokens[i].range.end..tokens[i + 1].range.start])
                    && is_only_whitespace(&text[tokens[i + 1].range.end..tokens[i + 2].range.start])
                    && is_only_whitespace(&text[tokens[i + 2].range.end..tokens[i + 3].range.start])
                {
                    candidate_matches.push((
                        tokens[i].range.start..tokens[i + 3].range.end,
                        tokens[i].range.clone(),
                        tokens[i + 3].range.clone(),
                    ));
                    i += 4;
                    continue;
                }
                i += 1;
            }
        }
        GuardedSwapKind::CommaNo => {
            while i + 2 < tokens.len() {
                if tokens[i + 1].normalized == "no"
                    && is_required_comma_space(&text[tokens[i].range.end..tokens[i + 1].range.start])
                    && is_required_comma_space(&text[tokens[i + 1].range.end..tokens[i + 2].range.start])
                {
                    candidate_matches.push((
                        tokens[i].range.start..tokens[i + 2].range.end,
                        tokens[i].range.clone(),
                        tokens[i + 2].range.clone(),
                    ));
                    i += 3;
                    continue;
                }
                i += 1;
            }
        }
    }

    if candidate_matches.is_empty() {
        return text.to_string();
    }

    let mut result = text.to_string();
    for (full_range, source_range, target_range) in candidate_matches.into_iter().rev() {
        let source = &result[source_range.clone()];
        let target = &result[target_range.clone()];
        let source_lower = source.to_lowercase();
        let target_lower = target.to_lowercase();

        if source_lower == target_lower {
            continue;
        }
        if INLINE_REPAIR_ALWAYS_UNSAFE_SOURCE_WORDS.contains(&source_lower.as_str()) {
            continue;
        }
        if kind == GuardedSwapKind::CommaNo && source_lower == "yes" {
            continue;
        }

        let remainder_after_target = &result[target_range.end..];
        if let Some(next_word) = first_word(remainder_after_target) {
            if next_word.eq_ignore_ascii_case(&source_lower) {
                continue;
            }
        }

        let same_closed_class = INLINE_REPAIR_SAME_CLASS_FAMILIES
            .iter()
            .any(|fam| fam.contains(&source_lower.as_str()) && fam.contains(&target_lower.as_str()));
        if !same_closed_class
            && INLINE_REPAIR_UNSAFE_TARGET_WORDS.contains(&target_lower.as_str())
        {
            continue;
        }

        let prefix_before_source = &result[..source_range.start];
        if INLINE_REPAIR_BOUNDARY_UNSAFE_SOURCE_WORDS.contains(&source_lower.as_str())
            && is_at_sentence_or_clause_start(prefix_before_source)
        {
            continue;
        }

        let prefix_through_source = &result[..source_range.end];
        if ends_with_multiword_discourse_starter(prefix_through_source) {
            continue;
        }

        if kind == GuardedSwapKind::IMean && source_range.start > 0 {
            if ends_with_definitional_when_say_prefix(prefix_before_source) {
                continue;
            }
            if ends_with_definitional_by_prefix(prefix_before_source) {
                let trimmed_rem = remainder_after_target.trim_start_matches(char::is_whitespace);
                let is_fronted_temporal_deadline = if INLINE_REPAIR_TEMPORAL_WORDS
                    .contains(&source_lower.as_str())
                    && INLINE_REPAIR_TEMPORAL_WORDS.contains(&target_lower.as_str())
                    && trimmed_rem.starts_with(',')
                {
                    let sentence_tail: String = trimmed_rem[1..]
                        .chars()
                        .take_while(|&c| !is_sentence_boundary(c))
                        .collect();
                    sentence_tail.split(',').any(|segment| {
                        word_count_before_sentence_end(segment) >= 2
                            && first_word(segment).is_some_and(|w| {
                                let w_lower = w.to_lowercase();
                                !DEFINITIONAL_CONTINUATION_REJECT_LEADING_WORDS
                                    .contains(&w_lower.as_str())
                                    && !SCOPING_MODIFIER_PREPOSITIONS.contains(&w_lower.as_str())
                            })
                    })
                } else {
                    false
                };
                if !is_fronted_temporal_deadline {
                    continue;
                }
            }
        }

        let mut replacement = target.to_string();
        if source.chars().next().is_some_and(|c| c.is_uppercase())
            && is_at_sentence_start(prefix_before_source)
        {
            capitalize_word_start_if_appropriate(0, &mut replacement);
        }
        result.replace_range(full_range, &replacement);
    }

    result
}

fn is_at_sentence_start(prefix: &str) -> bool {
    let trimmed = prefix.trim_end_matches(char::is_whitespace);
    trimmed
        .chars()
        .next_back()
        .is_none_or(is_sentence_boundary)
}

fn is_at_sentence_or_clause_start(prefix: &str) -> bool {
    let trimmed = prefix.trim_end_matches(char::is_whitespace);
    trimmed.chars().next_back().is_none_or(|last| {
        is_sentence_boundary(last)
            || matches!(last, ',' | ';' | ':' | '—' | '–' | '"' | '“' | '(')
    })
}

fn ends_with_multiword_discourse_starter(prefix_through_source: &str) -> bool {
    const STARTERS: &[&str] = &[
        "as i said",
        "as i know",
        "as i mentioned",
        "as we said",
        "as we know",
        "as we mentioned",
        "as you said",
        "as you know",
        "as you mentioned",
        "like i said",
        "like we said",
        "to be honest",
        "to be fair",
        "in fact",
        "of course",
        "for sure",
        "for real",
        "no kidding",
        "no way",
        "no doubt",
        "no worries",
        "no problem",
        "you know",
        "my bad",
        "fair enough",
        "all good",
        "sounds good",
        "make sense",
        "makes sense",
        "hold on",
        "hang on",
        "come on",
        "wait a second",
        "wait a minute",
        "excuse me",
        "trust me",
        "believe me",
    ];
    let normalized = collapse_horizontal_whitespace(&prefix_through_source.to_lowercase());
    let trimmed = normalized.trim_end();
    for starter in STARTERS {
        if let Some(before) = trimmed.strip_suffix(starter) {
            let b = before.trim_end_matches(is_horizontal_whitespace);
            if b.is_empty()
                || b.chars()
                    .next_back()
                    .is_some_and(|c| is_sentence_boundary(c) || matches!(c, ',' | ';' | ':'))
            {
                return true;
            }
        }
    }
    false
}

fn ends_with_definitional_when_say_prefix(prefix: &str) -> bool {
    if !prefix.chars().next_back().is_some_and(char::is_whitespace) {
        return false;
    }
    let words: Vec<&str> = prefix.split_whitespace().collect();
    // Look for `\bwhen (i|we|you) (say|said|use|used|write|wrote|mention|mentioned) [0..5 words]$`
    for start in 0..words.len() {
        let len_after = words.len() - start;
        if !(3..=8).contains(&len_after) {
            continue;
        }
        let w0 = words[start].trim_start_matches(|c: char| !c.is_alphabetic());
        if w0.eq_ignore_ascii_case("when")
            && matches!(words[start + 1].to_lowercase().as_str(), "i" | "we" | "you")
            && matches!(
                words[start + 2].to_lowercase().as_str(),
                "say" | "said" | "use" | "used" | "write" | "wrote" | "mention" | "mentioned"
            )
            && words[start + 3..]
                .iter()
                .all(|w| w.chars().all(is_word_char))
        {
            return true;
        }
    }
    false
}

fn ends_with_definitional_by_prefix(prefix: &str) -> bool {
    if !prefix.chars().next_back().is_some_and(char::is_whitespace) {
        return false;
    }
    let toks = word_tokens(prefix);
    for idx in 0..toks.len() {
        if toks[idx].normalized != "by" {
            continue;
        }
        let np_count = toks.len() - (idx + 1);
        if np_count > 5 {
            continue;
        }
        // Only horizontal spaces between post-"by" NP words
        let post_gap_ok = (idx + 1..toks.len()).all(|k| {
            prefix[toks[k - 1].range.end..toks[k].range.start]
                .chars()
                .all(is_horizontal_whitespace)
        }) && (toks.len() == idx + 1
            || prefix[toks.last().unwrap().range.end..]
                .chars()
                .all(is_horizontal_whitespace));
        if !post_gap_ok {
            continue;
        }
        let before = prefix[..toks[idx].range.start].trim_end_matches(is_horizontal_whitespace);
        if before.is_empty()
            || before
                .chars()
                .next_back()
                .is_some_and(|c| is_sentence_boundary(c) || matches!(c, ';' | ':'))
        {
            return true;
        }
        if np_count <= 4 && before.ends_with(',') {
            let next_np_first = toks.get(idx + 1).map(|t| t.normalized.as_str());
            if !next_np_first.is_some_and(|w| DEFINITIONAL_LOCATIVE_DETERMINERS.contains(&w)) {
                return true;
            }
        }
        if let Some(prev_tok) = toks.get(idx.wrapping_sub(1)) {
            let between = prefix[prev_tok.range.end..toks[idx].range.start]
                .trim_matches(is_horizontal_whitespace);
            if matches!(prev_tok.normalized.as_str(), "and" | "but" | "so" | "or")
                && between.is_empty()
            {
                return true;
            }
            if DEFINITIONAL_BY_CONNECTORS.contains(&prev_tok.normalized.as_str())
                && (between.is_empty() || between == ",")
            {
                let before_conn =
                    prefix[..prev_tok.range.start].trim_end_matches(is_horizontal_whitespace);
                if before_conn.is_empty()
                    || before_conn
                        .chars()
                        .next_back()
                        .is_some_and(|c| is_sentence_boundary(c) || matches!(c, ';' | ':'))
                {
                    return true;
                }
            }
        }
    }
    false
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
    let mut stripped_at_start = false;

    for _ in 0..3 {
        let Some(range) = repeated_restart_removal_range(&result) else {
            break;
        };
        let removed_started_upper = result[range.start..]
            .chars()
            .next()
            .is_some_and(|c| c.is_uppercase());
        let removed_at_start = range.start == 0;
        let offset = range.start;
        result.replace_range(range, "");
        if removed_at_start {
            stripped_at_start = true;
        } else if removed_started_upper {
            capitalize_word_start_if_appropriate(offset, &mut result);
        }
        result = normalize_spacing_after_removal(&result);
    }

    if stripped_at_start {
        capitalize_word_start_if_appropriate(0, &mut result);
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

fn has_only_horizontal_whitespace_between_tokens(
    tokens: &[WordToken],
    start: usize,
    end: usize,
    text: &str,
) -> bool {
    if start >= end {
        return true;
    }
    for idx in start..end {
        let gap = &text[tokens[idx].range.end..tokens[idx + 1].range.start];
        if gap.is_empty() || !gap.chars().all(is_horizontal_whitespace) {
            return false;
        }
    }
    true
}

fn exact_adjacent_phrase_repeat_range(tokens: &[WordToken], text: &str) -> Option<Range<usize>> {
    let min_exact_len = REPEATED_RESTART_MIN_PHRASE_WORDS + 1;
    if tokens.len() < min_exact_len * 2 + 1 {
        return None;
    }
    let max_len = REPEATED_RESTART_MAX_PHRASE_WORDS.min((tokens.len() - 1) / 2);
    for phrase_len in (min_exact_len..=max_len).rev() {
        for first_start in 0..tokens.len() {
            let second_start = first_start + phrase_len;
            let second_end = second_start + phrase_len;
            if second_end >= tokens.len() {
                continue;
            }
            if !phrase_matches(tokens, first_start, second_start, phrase_len) {
                continue;
            }
            if !has_only_horizontal_whitespace_between_tokens(
                tokens,
                first_start,
                second_end - 1,
                text,
            ) {
                continue;
            }
            let phrase = &tokens[first_start..second_start];
            if !phrase_looks_like_restart_prefix(phrase) {
                continue;
            }
            let distinct: HashSet<&str> = phrase.iter().map(|t| t.normalized.as_str()).collect();
            if distinct.len() < 2 {
                continue;
            }
            return Some(tokens[first_start].range.start..tokens[second_start].range.start);
        }
    }
    None
}

fn repeated_restart_removal_range(text: &str) -> Option<Range<usize>> {
    let tokens = word_tokens(text);
    if tokens.len() < REPEATED_RESTART_MIN_PHRASE_WORDS * 2 + 2 {
        return None;
    }

    if let Some(exact_range) = exact_adjacent_phrase_repeat_range(&tokens, text) {
        return Some(exact_range);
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
                let second_end = second_start + phrase_len;
                if !has_only_horizontal_whitespace_between_tokens(
                    &tokens,
                    first_start,
                    second_end - 1,
                    text,
                ) {
                    continue;
                }
                if first_start > 0
                    && second_start - first_end >= 2
                    && tokens[first_start - 1].normalized == tokens[second_start - 1].normalized
                    && text[tokens[first_start - 1].range.end..tokens[first_start].range.start]
                        .chars()
                        .all(is_horizontal_whitespace)
                {
                    continue;
                }
                if second_end < tokens.len()
                    && tokens[first_end].normalized == tokens[second_end].normalized
                    && text[tokens[second_end - 1].range.end..tokens[second_end].range.start]
                        .chars()
                        .all(is_horizontal_whitespace)
                {
                    continue;
                }

                let phrase = &tokens[first_start..first_end];
                if !phrase_looks_like_restart_prefix(phrase) {
                    continue;
                }
                let abandoned = &tokens[first_end..second_start];
                let is_dangling_fragment = is_dangling_article_fragment(abandoned)
                    && phrase.first().is_some_and(|t| {
                        REPEATED_RESTART_SUBJECT_PRONOUN_STARTS.contains(&t.normalized.as_str())
                    });
                if !is_dangling_fragment && !abandoned_words_look_like_restart(abandoned) {
                    continue;
                }
                if second_end < tokens.len()
                    && looks_like_enumerative_or_contrastive_pair(
                        abandoned,
                        &tokens[second_end].normalized,
                    )
                {
                    continue;
                }
                if !is_dangling_fragment && abandoned_ends_with_relational_word(abandoned) {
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

fn phrase_looks_like_restart_prefix(tokens: &[WordToken]) -> bool {
    let Some(first) = tokens.first().map(|t| t.normalized.as_str()) else {
        return false;
    };
    if REPEATED_RESTART_UNSAFE_PHRASE_START_WORDS.contains(&first)
        || tokens
            .iter()
            .any(|t| REPEATED_RESTART_COORDINATOR_WORDS.contains(&t.normalized.as_str()))
    {
        return false;
    }
    phrase_has_distinctive_token(tokens)
}

fn phrase_has_distinctive_token(tokens: &[WordToken]) -> bool {
    tokens.iter().any(|t| {
        t.normalized.chars().count() > 3
            && !REPEATED_RESTART_WEAK_WORDS.contains(&t.normalized.as_str())
    })
}

fn is_dangling_article_fragment(tokens: &[WordToken]) -> bool {
    if tokens.len() == 1 {
        return REPEATED_RESTART_TRAILING_ARTICLES.contains(&tokens[0].normalized.as_str());
    }
    if tokens.len() == 2 {
        return REPEATED_RESTART_DANGLING_PREPOSITIONS.contains(&tokens[0].normalized.as_str())
            && REPEATED_RESTART_TRAILING_ARTICLES.contains(&tokens[1].normalized.as_str());
    }
    false
}

fn abandoned_words_look_like_restart(tokens: &[WordToken]) -> bool {
    if tokens.is_empty() || tokens.len() > REPEATED_RESTART_MAX_ABANDONED_WORDS {
        return false;
    }
    let first = tokens[0].normalized.as_str();
    if UNSAFE_REPLACEMENT_LEADING_WORDS.contains(&first)
        || REPEATED_RESTART_ABANDONED_FORBIDDEN_FIRST_WORDS.contains(&first)
        || tokens
            .iter()
            .any(|t| REPEATED_RESTART_ABANDONED_FORBIDDEN_WORDS.contains(&t.normalized.as_str()))
    {
        return false;
    }
    if let Some(last) = tokens.last().map(|t| t.normalized.as_str()) {
        if REPEATED_RESTART_ABANDONED_FORBIDDEN_LAST_WORDS.contains(&last) {
            return false;
        }
        if REPEATED_RESTART_TRAILING_ARTICLES.contains(&last)
            && tokens.len() >= 2
            && REPEATED_RESTART_ABANDONED_FORBIDDEN_LAST_WORDS
                .contains(&tokens[tokens.len() - 2].normalized.as_str())
        {
            return false;
        }
    }
    tokens.iter().any(|t| {
        t.normalized.chars().count() > 2
            && !REPEATED_RESTART_WEAK_WORDS.contains(&t.normalized.as_str())
    })
}

fn is_numeric_enumerator(token: &str) -> bool {
    ENUMERATOR_NUMBER_WORDS.contains(&token)
        || (!token.is_empty() && token.chars().all(|c| c.is_ascii_digit()))
}

fn looks_like_enumerative_or_contrastive_pair(
    abandoned: &[WordToken],
    following_second: &str,
) -> bool {
    let candidates = [
        abandoned.first().map(|t| t.normalized.as_str()),
        abandoned.last().map(|t| t.normalized.as_str()),
    ];
    for first in candidates.into_iter().flatten() {
        if first == following_second {
            continue;
        }
        if is_numeric_enumerator(first) && is_numeric_enumerator(following_second) {
            return true;
        }
        let pair = format!("{first}|{following_second}");
        if CONTRASTIVE_WORD_PAIRS.contains(&pair.as_str()) {
            return true;
        }
    }
    false
}

fn abandoned_ends_with_relational_word(abandoned: &[WordToken]) -> bool {
    let Some(last) = abandoned.last() else {
        return false;
    };
    let target = if REPEATED_RESTART_TRAILING_ARTICLES.contains(&last.normalized.as_str())
        && abandoned.len() >= 2
    {
        &abandoned[abandoned.len() - 2]
    } else {
        last
    };
    REPEATED_RESTART_ABANDONED_FORBIDDEN_LAST_WORDS.contains(&target.normalized.as_str())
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
        // Preserves paragraph breaks and capitalizes sentence starts after vacated fillers
        assert_eq!(
            remover.process("First paragraph um here.\n\nUh second paragraph.", true, false),
            "First paragraph here.\n\nSecond paragraph."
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

    #[test]
    fn repeated_restart_does_not_cross_sentence_terminators() {
        let remover = FillerRemover::new();
        let cases = [
            "I love the hero right now. I love the section below the hero.",
            "Make sure it's referenced in the vault. Make sure it's referenced in the blog on my site.",
            "Where do we look? Where do we go? Where are you like?",
            "And they're on Big Hill. They're on Big Hill.",
            "You don't buy if you're neutral. You buy if you're scared.",
            "It's not just a harness. It's not just an individual workflow.",
            "First sentence about the model.\n\nFirst sentence about the server.",
        ];
        for input in cases {
            assert_eq!(remover.process(input, false, true), input);
        }
    }

    #[test]
    fn repeated_restart_does_not_collapse_parallel_or_relational_clauses() {
        let remover = FillerRemover::new();
        let cases = [
            "You can do number two, you can do number three for what makes sense.",
            "Get meetings there as well and also be an iPhone keyboard and also be a sync.",
            "It clicks and then it shimmers and then it goes back.",
            "Change the border radius in the bottom left and in the bottom right of the preview.",
            "So the AI models used for dictation and the AI models used for meetings are separate.",
            "Use either option, or FN and control holding, or FN and control spacebar.",
            "If I sign in with Google or if I sign in with Apple, both work.",
            "That could be data, that could be wood shavings, that could be anything.",
            "Hit the top point of the logo and the lowest point of the logo and align them.",
            "Make it so that the color of the progression orb matches the color of the default dictation orb.",
            "The settings you change here should match the settings you change there.",
            "The value in column A must equal the value in column B.",
            "The color of A complements the color of B.",
            "The color of A is below the color of B.",
            "The manager of Alice called the manager of Bob.",
            "The primary color of Alice complements the primary color of Bob.",
            "A public page is just a public page.",
            "It is better to use their voice than to use their hands to type.",
            "A design that I based off of a design that I liked.",
            "I would prefer it if the bottom of the hero was at the bottom of the above the fold.",
            "They focus on their roadmap while we focus on their AI roadmap.",
            "She said that he said that she said that he lied.",
            "I know that you know that I know that you care.",
            "I know you know I know you care.",
            "I think you think I think you are wrong.",
            "You can do number two you can do number three for what makes sense.",
            "You can click number one you can click number two and then continue.",
            "You can do number two iterations you can do number three iterations.",
            "Move it to the left move it to the right at the same time.",
            "Move it to the left side move it to the right side.",
        ];
        for input in cases {
            assert_eq!(remover.process(input, false, true), input);
        }
    }

    #[test]
    fn repeated_restart_preserves_exact_adjacent_repeats_and_dangling_articles() {
        let remover = FillerRemover::new();
        assert_eq!(
            remover.process("Done. We get a new recent mem we get a new recent session.", false, true),
            "Done. We get a new recent session."
        );
        assert_eq!(
            remover.process("I want to eat I want to eat dinner.", false, true),
            "I want to eat dinner."
        );
        assert_eq!(
            remover.process("We need to build we need to build it differently.", false, true),
            "We need to build it differently."
        );
        assert_eq!(
            remover.process("I need to put it in the I need to put it away.", false, true),
            "I need to put it away."
        );
        assert_eq!(
            remover.process("I want to look at the I want to look at it differently.", false, true),
            "I want to look at it differently."
        );
    }

    #[test]
    fn i_mean_and_comma_no_preserve_discourse_starters_and_definitions() {
        let remover = FillerRemover::new();
        let preserve = [
            "No, I mean the SVS.",
            "Yeah, I mean we can capture both, right?",
            "Okay, I mean Dad is already here.",
            "Great, I mean you can test all of it.",
            "Oh, I mean wow, that's impressive.",
            "Boy, I mean wow, that's fast.",
            "Man, I mean wow, that works.",
            "Think for those kinds of companies, I mean yes, it's similar.",
            "By the system, I mean the connected devices inside.",
            "By the connected system, I mean Resonant and the devices.",
            "By Resonant, I mean Resonant Mac.",
            "When I say local, I mean private.",
            "When I say Friday, I mean Saturday.",
            "When I say morning, I mean evening.",
            "By evening, I mean night.",
            "By evening, I mean night, not afternoon.",
            "By evening, I mean night, not afternoon, in this document.",
            "By evening, I mean night, in this document, unless otherwise specified.",
            "By evening, I mean night, in this document, as amended from time to time.",
            "We use local here and by local, I mean private.",
            "In this document, by local, I mean private.",
            "In this document, by local search, I mean private search.",
            "No kidding, I mean truly impressive.",
            "Use the red folder, I mean blue folder.",
            "Open the first window, I mean second window.",
            "Check off yes, no, maybe on the form.",
            "The options are yes, no, sometimes.",
            "Actually, no, keep them there.",
            "As I said, no, do not touch it.",
            "No, no, no, we are not going.",
            "Need engineers, no, you can help make every department faster.",
            "Slack and email forward pack, no, not necessary.",
            "Use the red folder, no, blue folder.",
        ];
        for input in preserve {
            assert_eq!(remover.process(input, false, true), input);
        }

        let rewrites = [
            ("Turn right, I mean left at the light.", "Turn left at the light."),
            ("Turn right, no, left at the light.", "Turn left at the light."),
            ("Click okay, I mean cancel in the dialog.", "Click cancel in the dialog."),
            ("Meet me by the bank, I mean library.", "Meet me by the library."),
            (
                "At the corner, by the bank, I mean library, wait there.",
                "At the corner, by the library, wait there.",
            ),
            ("Choose yes, I mean no before continuing.", "Choose no before continuing."),
            ("Move it there, I mean here please.", "Move it here please."),
            ("Send it to him, I mean her instead.", "Send it to her instead."),
            ("Send it to him, I mean you instead.", "Send it to you instead."),
            ("Pick mine, I mean his instead.", "Pick his instead."),
            ("I, I mean we should go.", "We should go."),
            ("hello, I, I mean we should go.", "hello, we should go."),
            (
                "By Friday, I mean Saturday, not Sunday, we need to ship.",
                "By Saturday, not Sunday, we need to ship.",
            ),
            ("By Friday, I mean Saturday, the team ships.", "By Saturday, the team ships."),
            (
                "By Friday, I mean Saturday, at the latest, we need to ship.",
                "By Saturday, at the latest, we need to ship.",
            ),
            (
                "By Friday, I mean Saturday, in the worst case, we need to ship.",
                "By Saturday, in the worst case, we need to ship.",
            ),
            ("Use John's, I mean Mary's.", "Use Mary's."),
            ("Choose check-in, I mean check-out.", "Choose check-out."),
            ("Use a, I mean the red folder.", "Use the red folder."),
            ("Use the, no, a red folder.", "Use a red folder."),
        ];
        for (input, expected) in rewrites {
            assert_eq!(remover.process(input, false, true), expected);
        }
    }

    #[test]
    fn filler_removal_guards_capitalization_commas_ellipses_and_abbreviations() {
        let remover = FillerRemover::new();
        assert_eq!(
            remover.process("Update the login section. Um and yeah that works.", true, true),
            "Update the login section. And yeah that works."
        );
        assert_eq!(
            remover.process("Update the login section. um and yeah that works.", true, true),
            "Update the login section. And yeah that works."
        );
        assert_eq!(
            remover.process("Keep it as they like. Uh um but for now wait.", true, true),
            "Keep it as they like. But for now wait."
        );
        assert_eq!(
            remover.process("How do I use it? Um and then click save.", true, true),
            "How do I use it? And then click save."
        );
        assert_eq!(
            remover.process(
                "Um, before emailing people, check the footer.",
                true,
                true
            ),
            "Before emailing people, check the footer."
        );
        assert_eq!(
            remover.process("Check the docs. Um iPhone sync works now.", true, true),
            "Check the docs. iPhone sync works now."
        );
        assert_eq!(
            remover.process("Ship it. Uh macOS 15 is ready.", true, true),
            "Ship it. macOS 15 is ready."
        );
        assert_eq!(
            remover.process("Check if it's on or off. Hmm. I'm not sure.", true, true),
            "Check if it's on or off. I'm not sure."
        );
        assert_eq!(
            remover.process("Yeah, got it. Hmm. Hmm. Okay.", true, true),
            "Yeah, got it. Okay."
        );
        assert_eq!(remover.process("Hmm. Let's go.", true, true), "Let's go.");
        assert_eq!(
            remover.process("I think we should go, um.", true, true),
            "I think we should go."
        );
        assert_eq!(
            remover.process("Bring in all of the, um, PRs from today.", true, true),
            "Bring in all of the PRs from today."
        );
        assert_eq!(
            remover.process("He said he would, um, which surprised me.", true, true),
            "He said he would, which surprised me."
        );
        assert_eq!(
            remover.process("He said he would, um, I think.", true, true),
            "He said he would, I think."
        );
        assert_eq!(
            remover.process("You can, um, can't you?", true, true),
            "You can, can't you?"
        );
        assert_eq!(
            remover.process("If you are looking for that, um, check the manual.", true, true),
            "If you are looking for that, check the manual."
        );
        assert_eq!(
            remover.process("Use tools e.g. um Rust helpers.", true, true),
            "Use tools e.g. Rust helpers."
        );
        assert_eq!(
            remover.process("First line. Um\n\nUm, second line.", true, true),
            "First line.\n\nSecond line."
        );
        assert_eq!(
            remover.process("First line.\n\nUm\n\nsecond line.", true, true),
            "First line.\n\nSecond line."
        );
        assert_eq!(
            remover.process("Um\nnext sentence is here.", true, true),
            "Next sentence is here."
        );
        assert_eq!(
            remover.process("Next sentence is here.\nUm", true, true),
            "Next sentence is here."
        );
        assert_eq!(
            remover.process("Wait... um... okay.", true, true),
            "Wait... okay."
        );
        assert_eq!(remover.process("Um... okay.", true, true), "Okay.");
    }
}
