//! Output sanitization, validation, and dictionary relevance filtering for
//! direct AI dictation cleanup (`#201`, `#217`).

use std::collections::{HashMap, HashSet};
use std::sync::OnceLock;

use regex::Regex;

pub const DIRECT_AI_CLEANUP_SYSTEM_PROMPT: &str = "\
Clean up dictated speech punctuation, capitalization, paragraphing, and obvious speech-to-text errors. \
Preserve the speaker's exact meaning, language, perspective, questions, facts, numbers, and names. \
Rules:
1. Edit ONLY what the speaker actually said; never answer questions asked in the dictation.
2. Never translate or switch to a different language or script.
3. Keep first-person / second-person perspective unchanged and never add assistant commentary.
4. Never invent URLs, email addresses, file paths, numbers, or unspoken names/entities from context.
5. Never convert between currencies (EUR/€ and USD/$) and never add a currency symbol to a bare number.
6. Output ONLY the cleaned dictation text with no surrounding quotes, markdown fences, or preamble.";

pub const DIRECT_AI_POLISHED_SYSTEM_PROMPT: &str = "\
Clean up and lightly polish dictated speech so it reads naturally as written. \
You may tighten wording, smooth awkward spoken phrasing, and split run-on sentences while preserving the speaker's exact meaning, language, perspective, questions, facts, numbers, and names. \
Rules:
1. Edit ONLY what the speaker actually said; never answer questions asked in the dictation.
2. Never translate or switch to a different language or script.
3. Keep first-person / second-person perspective unchanged and never add assistant commentary.
4. Never invent URLs, email addresses, file paths, numbers, or unspoken names/entities from context.
5. Never convert between currencies (EUR/€ and USD/$) and never add a currency symbol to a bare number.
6. Output ONLY the cleaned dictation text with no surrounding quotes, markdown fences, or preamble.";

/// Filters dictionary spellings down to terms relevant to `transcript` (exact,
/// substring, or close phonetic/edit match) so unrelated glossary words are not
/// seeded into the LLM cleanup prompt (`#217`).
pub fn filter_relevant_dictionary_terms(transcript: &str, terms: &[String]) -> Vec<String> {
    let spoken_words: Vec<String> = transcript
        .split(|c: char| !c.is_alphanumeric())
        .filter(|w| !w.is_empty())
        .map(|w| w.to_ascii_lowercase())
        .collect();
    if spoken_words.is_empty() {
        return Vec::new();
    }

    let raw_lower = transcript.to_ascii_lowercase();
    let mut joined_pairs: Vec<String> = Vec::with_capacity(spoken_words.len());
    for pair in spoken_words.windows(2) {
        joined_pairs.push(format!("{}{}", pair[0], pair[1]));
    }

    let mut seen = HashSet::new();
    let mut out = Vec::new();
    for term in terms {
        let trimmed = term.trim();
        if trimmed.is_empty() {
            continue;
        }
        let lower = trimmed.to_ascii_lowercase();
        if !seen.insert(lower.clone()) {
            continue;
        }
        if raw_lower.contains(&lower) {
            out.push(trimmed.to_string());
            if out.len() >= 30 {
                break;
            }
            continue;
        }

        let term_words: Vec<String> = lower
            .split(|c: char| !c.is_alphanumeric())
            .filter(|w| !w.is_empty())
            .map(ToOwned::to_owned)
            .collect();
        let relevant = term_words.iter().any(|tw| {
            let max_dist = max_edit_distance_for_len(tw.chars().count());
            let tw_skel = phonetic_skeleton(tw);
            spoken_words.iter().chain(joined_pairs.iter()).any(|sw| {
                if sw == tw {
                    return true;
                }
                if max_dist > 0 && levenshtein(sw, tw) <= max_dist {
                    return true;
                }
                !tw_skel.is_empty() && tw_skel.len() >= 3 && phonetic_skeleton(sw) == tw_skel
            })
        });
        if relevant {
            out.push(trimmed.to_string());
            if out.len() >= 30 {
                break;
            }
        }
    }
    out
}

/// Sanitizes and validates candidate LLM dictation cleanup output. Returns `None`
/// (signaling caller to keep deterministic post-processed text) if any safety or
/// faithfulness check fails.
pub fn sanitize_and_validate_cleanup(
    raw_transcript: &str,
    candidate_output: &str,
    forbidden_context_terms: &[String],
) -> Option<String> {
    sanitize_and_validate_cleanup_with_polish(
        raw_transcript,
        candidate_output,
        forbidden_context_terms,
        false,
    )
}

pub fn sanitize_and_validate_cleanup_with_polish(
    raw_transcript: &str,
    candidate_output: &str,
    forbidden_context_terms: &[String],
    polished: bool,
) -> Option<String> {
    let raw_trimmed = raw_transcript.trim();
    if raw_trimmed.is_empty() {
        return None;
    }

    let mut cand = strip_code_fences_and_quotes(raw_trimmed, candidate_output.trim());
    cand = strip_unspoken_preamble(raw_trimmed, cand);
    cand = strip_code_fences_and_quotes(raw_trimmed, cand.trim());
    let cand = cand.trim();
    if cand.is_empty() {
        return None;
    }

    // Reject extreme truncation or unrequested expansion. Polished mode gets
    // slightly wider tightening/rephrasing headroom while keeping all safety guards.
    let raw_chars = raw_trimmed.chars().count();
    let cand_chars = cand.chars().count();
    let (max_chars, min_word_pct) = if polished {
        (((raw_chars as f64 * 2.3) as usize) + 60, 22)
    } else {
        (((raw_chars as f64 * 1.85) as usize) + 40, 35)
    };
    if cand_chars > max_chars {
        return None;
    }
    let raw_word_count = raw_trimmed.split_whitespace().count();
    let cand_word_count = cand.split_whitespace().count();
    if raw_word_count >= 4 && cand_word_count * 100 < raw_word_count * min_word_pct {
        return None;
    }
    if polished
        && drops_excessive_content_in_aggressive_polish(
            raw_trimmed,
            cand,
            raw_word_count,
            cand_word_count,
        )
    {
        return None;
    }
    if drops_conditional_clause(raw_trimmed, cand) {
        return None;
    }

    if is_question_answered(raw_trimmed, cand, polished) {
        return None;
    }
    if switches_dominant_script(raw_trimmed, cand) {
        return None;
    }
    if flips_perspective_or_adds_assistant_voice(raw_trimmed, cand) {
        return None;
    }
    if flips_negation_polarity(raw_trimmed, cand) {
        return None;
    }
    if introduces_unspoken_url_or_domain(raw_trimmed, cand) {
        return None;
    }
    if introduces_forbidden_context_entity(raw_trimmed, cand, forbidden_context_terms) {
        return None;
    }
    if invents_unspoken_numbers(raw_trimmed, cand) {
        return None;
    }

    Some(cand.to_string())
}

fn has_explicit_self_correction_cue(raw: &str) -> bool {
    let lower = raw.to_ascii_lowercase();
    for chunk in lower.split(['.', '!', '?', ';', ',']) {
        let words: Vec<&str> = chunk
            .split(|c: char| !c.is_alphanumeric() && c != '\'')
            .map(|w| w.trim_matches('\''))
            .filter(|w| !w.is_empty())
            .collect();
        if words.contains(&"nevermind") {
            return true;
        }
        if words.windows(2).any(|pair| {
            matches!(
                (pair[0], pair[1]),
                ("scratch", "that")
                    | ("never", "mind")
                    | ("no", "wait")
                    | ("wait", "no")
                    | ("i", "meant")
                    | ("actually", "no")
            )
        }) {
            return true;
        }
    }
    false
}

fn is_numeric_content_token(tok: &str) -> bool {
    tok.bytes().any(|b| b.is_ascii_digit())
}

fn canonical_numeric_token(tok: &str) -> Option<&str> {
    if is_numeric_content_token(tok) {
        return Some(tok);
    }
    match tok {
        "zero" => Some("0"),
        "one" => Some("1"),
        "two" => Some("2"),
        "three" => Some("3"),
        "four" => Some("4"),
        "five" => Some("5"),
        "six" => Some("6"),
        "seven" => Some("7"),
        "eight" => Some("8"),
        "nine" => Some("9"),
        "ten" => Some("10"),
        "eleven" => Some("11"),
        "twelve" => Some("12"),
        "thirteen" => Some("13"),
        "fourteen" => Some("14"),
        "fifteen" => Some("15"),
        "sixteen" => Some("16"),
        "seventeen" => Some("17"),
        "eighteen" => Some("18"),
        "nineteen" => Some("19"),
        "twenty" => Some("20"),
        "thirty" => Some("30"),
        "forty" => Some("40"),
        "fifty" => Some("50"),
        "sixty" => Some("60"),
        "seventy" => Some("70"),
        "eighty" => Some("80"),
        "ninety" => Some("90"),
        _ => None,
    }
}

fn spoken_number_int_value(tok: &str) -> Option<u64> {
    match tok {
        "zero" => Some(0),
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
        "eleven" => Some(11),
        "twelve" => Some(12),
        "thirteen" => Some(13),
        "fourteen" => Some(14),
        "fifteen" => Some(15),
        "sixteen" => Some(16),
        "seventeen" => Some(17),
        "eighteen" => Some(18),
        "nineteen" => Some(19),
        "twenty" => Some(20),
        "thirty" => Some(30),
        "forty" => Some(40),
        "fifty" => Some(50),
        "sixty" => Some(60),
        "seventy" => Some(70),
        "eighty" => Some(80),
        "ninety" => Some(90),
        _ => None,
    }
}

fn is_numeric_lexeme(tok: &str) -> bool {
    canonical_numeric_token(tok).is_some() || matches!(tok, "hundred" | "thousand")
}

fn is_conditional_unit_token(tok: &str) -> bool {
    matches!(tok, "usd" | "eur" | "gbp" | "percent")
}

fn conditional_threshold_direction(
    tokens: &[String],
    unit_start: usize,
    unit_end: usize,
) -> Option<&'static str> {
    if unit_start >= 3 {
        match (
            tokens[unit_start - 3].as_str(),
            tokens[unit_start - 2].as_str(),
            tokens[unit_start - 1].as_str(),
        ) {
            ("no", "more", "than")
            | ("not", "more", "than")
            | ("not", "greater", "than")
            | ("not", "higher", "than")
            | ("not", "larger", "than")
            | ("not", "bigger", "than") => return Some("le"),
            ("no", "less", "than")
            | ("not", "less", "than")
            | ("no", "fewer", "than")
            | ("not", "fewer", "than")
            | ("not", "lower", "than")
            | ("not", "smaller", "than") => return Some("ge"),
            ("in", "excess", "of") => return Some("gt"),
            _ => {}
        }
    }
    if unit_start >= 2 {
        match (
            tokens[unit_start - 2].as_str(),
            tokens[unit_start - 1].as_str(),
        ) {
            ("not", "above")
            | ("not", "over")
            | ("not", "exceeding")
            | ("at", "most")
            | ("up", "to")
            | ("capped", "at")
            | ("maximum", "of")
            | ("max", "of") => return Some("le"),
            ("not", "below")
            | ("not", "under")
            | ("at", "least")
            | ("minimum", "of")
            | ("min", "of") => return Some("ge"),
            ("more", "than")
            | ("greater", "than")
            | ("higher", "than")
            | ("larger", "than")
            | ("bigger", "than")
            | ("upwards", "of") => return Some("gt"),
            ("less", "than")
            | ("fewer", "than")
            | ("lower", "than")
            | ("smaller", "than")
            | ("short", "of") => return Some("lt"),
            _ => {}
        }
    }
    if unit_start >= 1 {
        match tokens[unit_start - 1].as_str() {
            "gt" | "above" | "over" | "exceed" | "exceeds" | "exceeded" | "exceeding"
            | "beyond" => return Some("gt"),
            "lt" | "below" | "under" | "beneath" | "underneath" => return Some("lt"),
            "ge" | "minimum" | "min" => return Some("ge"),
            "le" | "maximum" | "max" => return Some("le"),
            _ => {}
        }
    }
    let suffix_starts: Vec<usize> = if unit_end < tokens.len() {
        let next_tok = tokens[unit_end].as_str();
        let is_skippable_noun = !is_numeric_lexeme(next_tok)
            && next_tok != "and"
            && next_tok != "or"
            && !is_conditional_cue_start_word(next_tok);
        if is_skippable_noun {
            vec![unit_end, unit_end + 1]
        } else {
            vec![unit_end]
        }
    } else {
        Vec::new()
    };
    for s_idx in suffix_starts {
        if s_idx + 1 >= tokens.len() {
            continue;
        }
        match (tokens[s_idx].as_str(), tokens[s_idx + 1].as_str()) {
            ("or", "more")
            | ("or", "higher")
            | ("or", "greater")
            | ("or", "above")
            | ("and", "above")
            | ("and", "up") => return Some("ge"),
            ("or", "less")
            | ("or", "fewer")
            | ("or", "lower")
            | ("or", "below")
            | ("and", "below")
            | ("and", "under") => return Some("le"),
            _ => {}
        }
    }
    None
}

fn extract_conditional_numeric_values(tokens: &[String]) -> Vec<String> {
    let mut values = Vec::new();
    let mut idx = 0usize;
    let mut last_claimed_unit_idx: Option<usize> = None;
    while idx < tokens.len() {
        let tok = tokens[idx].as_str();
        let num_start = idx;
        let (resolved_val, num_end) = if is_numeric_content_token(tok) {
            (tok.to_string(), idx + 1)
        } else if tok == "one"
            && idx > 0
            && matches!(
                tokens[idx - 1].as_str(),
                "no" | "the" | "this" | "that" | "which" | "another" | "new" | "old" | "other"
            )
        {
            idx += 1;
            continue;
        } else if let Some(unit_val) = spoken_number_int_value(tok) {
            let mut total = 0u64;
            let mut current = unit_val;
            let mut consumed = 1usize;
            while idx + consumed < tokens.len() {
                let next = tokens[idx + consumed].as_str();
                if next == "hundred" && current > 0 && current < 100 {
                    current *= 100;
                    consumed += 1;
                } else if next == "thousand" && current > 0 && current < 1000 {
                    total += current * 1000;
                    current = 0;
                    consumed += 1;
                } else if next == "and"
                    && current >= 100
                    && idx + consumed + 1 < tokens.len()
                    && spoken_number_int_value(tokens[idx + consumed + 1].as_str())
                        .is_some_and(|v| v < 100)
                {
                    if let Some(after_and) =
                        spoken_number_int_value(tokens[idx + consumed + 1].as_str())
                    {
                        current += after_and;
                    }
                    consumed += 2;
                } else if let Some(next_val) = spoken_number_int_value(next) {
                    let merges_tens_unit =
                        current % 100 >= 20 && current % 10 == 0 && next_val > 0 && next_val < 10;
                    let merges_after_scale = (current >= 100 && current % 100 == 0 && next_val < 100)
                        || (total > 0 && current == 0 && next_val < 1000);
                    if merges_tens_unit || merges_after_scale {
                        current += next_val;
                        consumed += 1;
                    } else {
                        break;
                    }
                } else {
                    break;
                }
            }
            ((total + current).to_string(), idx + consumed)
        } else {
            idx += 1;
            continue;
        };
        let mut unit_start = num_start;
        let mut unit_end = num_end;
        let unit: Option<&str> = if num_start > 0
            && last_claimed_unit_idx != Some(num_start - 1)
            && is_conditional_unit_token(tokens[num_start - 1].as_str())
        {
            unit_start = num_start - 1;
            last_claimed_unit_idx = Some(num_start - 1);
            Some(tokens[num_start - 1].as_str())
        } else if num_end < tokens.len() && is_conditional_unit_token(tokens[num_end].as_str()) {
            unit_end = num_end + 1;
            last_claimed_unit_idx = Some(num_end);
            Some(tokens[num_end].as_str())
        } else if num_end + 1 < tokens.len()
            && tokens[num_end].as_str() == "us"
            && tokens[num_end + 1].as_str() == "usd"
        {
            unit_end = num_end + 2;
            last_claimed_unit_idx = Some(num_end + 1);
            Some("usd")
        } else {
            None
        };
        let mut sig = resolved_val;
        if let Some(u) = unit {
            sig.push(':');
            sig.push_str(u);
        }
        if let Some(dir) = conditional_threshold_direction(tokens, unit_start, unit_end) {
            sig.push(':');
            sig.push_str(dir);
        }
        values.push(sig);
        idx = num_end.max(unit_end);
    }
    values
}

fn numeric_values_preserved(raw: &[String], cand: &[String]) -> bool {
    raw.iter().all(|val| {
        let raw_count = raw.iter().filter(|v| *v == val).count();
        let cand_count = cand.iter().filter(|v| *v == val).count();
        cand_count >= raw_count
    })
}

fn extract_conditional_units(tokens: &[String]) -> Vec<String> {
    tokens
        .iter()
        .filter(|tok| matches!(tok.as_str(), "usd" | "eur" | "gbp" | "percent"))
        .cloned()
        .collect()
}

fn conditional_units_preserved(
    raw: &[String],
    cand: &[String],
    allow_cand_duplicates: bool,
) -> bool {
    if !numeric_values_preserved(raw, cand) {
        return false;
    }
    if !cand.iter().all(|unit| raw.contains(unit)) {
        return false;
    }
    if !allow_cand_duplicates && !numeric_values_preserved(cand, raw) {
        return false;
    }
    true
}

fn is_trailing_condition_predicate_token(tok: &str) -> bool {
    matches!(
        tok,
        "approve"
            | "approves"
            | "approved"
            | "approval"
            | "confirm"
            | "confirms"
            | "confirmed"
            | "confirmation"
            | "sign"
            | "signs"
            | "signed"
            | "signoff"
            | "agree"
            | "agrees"
            | "agreed"
            | "agreement"
            | "consent"
            | "consents"
            | "consented"
            | "accept"
            | "accepts"
            | "accepted"
            | "pass"
            | "passes"
            | "passed"
            | "fail"
            | "fails"
            | "failed"
            | "object"
            | "objects"
            | "objected"
            | "cancel"
            | "cancels"
            | "canceled"
            | "cancelled"
            | "give"
            | "gives"
            | "gave"
            | "given"
            | "written"
            | "writing"
            | "verbally"
            | "verbal"
            | "email"
            | "first"
            | "before"
            | "today"
            | "tomorrow"
            | "ahead"
            | "ready"
            | "done"
            | "complete"
            | "completed"
            | "finish"
            | "finishes"
            | "finished"
            | "clear"
            | "clears"
            | "cleared"
            | "ok"
            | "okay"
    )
}

fn is_substantive_content_token(tok: &str) -> bool {
    if is_numeric_content_token(tok) {
        return true;
    }
    if tok.chars().count() < 3 {
        return false;
    }
    !matches!(
        tok,
        "um" | "uh" | "erm" | "uhh" | "umm" | "hmm" | "so" | "basically" | "actually"
            | "just" | "really" | "quickly" | "probably" | "possibly" | "maybe" | "please"
            | "well" | "okay" | "like" | "kind" | "sort" | "wanted" | "want" | "say"
            | "saying" | "tell" | "let" | "know" | "going" | "gonna" | "ahead" | "think"
            | "guess" | "mean" | "get" | "got" | "make" | "makes" | "sure" | "yeah"
            | "hey" | "hello" | "the" | "and" | "for" | "that" | "this" | "with" | "from"
            | "what" | "who" | "how" | "why" | "you" | "your" | "our" | "their" | "his"
            | "her" | "its" | "they" | "them" | "she" | "him" | "are" | "was" | "were"
            | "been" | "being" | "have" | "has" | "had" | "does" | "did" | "will"
            | "would" | "can" | "could" | "should" | "may" | "might" | "must" | "shall"
            | "into" | "onto" | "about" | "here" | "there" | "then" | "now" | "very"
            | "quite" | "also" | "too" | "all" | "any" | "some" | "such" | "than"
            | "not" | "don't" | "doesn't" | "didn't" | "won't" | "can't" | "isn't"
            | "aren't" | "wasn't" | "weren't" | "let's" | "i'm" | "i'll" | "i've"
            | "i'd" | "we're" | "we'll" | "we've" | "we'd" | "you're" | "you'll"
            | "you've" | "you'd" | "he's" | "he'll" | "he'd" | "she's" | "she'll"
            | "she'd" | "they're" | "they'll" | "they've" | "they'd" | "possible"
            | "needed" | "chance" | "sense" | "mind" | "works"
            | "alright" | "lets" | "heres" | "whats" | "thats" | "theres"
            | "here's" | "what's" | "that's" | "there's"
            | "cant" | "dont" | "wont" | "didnt" | "doesnt"
            | "isnt" | "arent" | "wasnt" | "werent"
    )
}

fn tokens_match_loosely(raw_tok: &str, cand_tok: &str) -> bool {
    if raw_tok == cand_tok {
        return true;
    }
    let raw_len = raw_tok.chars().count();
    let cand_len = cand_tok.chars().count();
    if raw_len >= 5 && cand_len >= 5 {
        let shared_prefix = raw_tok
            .chars()
            .zip(cand_tok.chars())
            .take_while(|(a, b)| a == b)
            .count();
        if shared_prefix >= 4 {
            return true;
        }
        return levenshtein(raw_tok, cand_tok) <= 1;
    }
    raw_len >= 4 && cand_len >= 4 && levenshtein(raw_tok, cand_tok) <= 1
}

fn is_sentence_boundary_punctuation(ch: char) -> bool {
    matches!(ch, '.' | '!' | '?' | ';' | '\n' | '\r')
}

fn is_interior_period(text: &str, byte_idx: usize) -> bool {
    let before = text[..byte_idx].chars().next_back();
    let after = text[byte_idx + 1..].chars().next();
    before.is_some_and(char::is_alphanumeric) && after.is_some_and(char::is_alphanumeric)
}

fn is_honorific_before_period(text: &str, byte_idx: usize) -> bool {
    let prefix = &text[..byte_idx];
    let rev_letters: String = prefix
        .chars()
        .rev()
        .take_while(|c| c.is_ascii_alphabetic())
        .collect();
    if rev_letters.is_empty() {
        return false;
    }
    let word: String = rev_letters.chars().rev().collect::<String>().to_ascii_lowercase();
    let before_word = &prefix[..prefix.len() - word.len()];
    if before_word
        .chars()
        .next_back()
        .is_some_and(char::is_alphanumeric)
    {
        return false;
    }
    matches!(word.as_str(), "mr" | "mrs" | "ms" | "dr" | "prof" | "st")
        && !text[byte_idx + 1..].trim().is_empty()
}

fn split_sentences(text: &str) -> Vec<&str> {
    let mut out = Vec::new();
    let mut start = 0usize;
    for (idx, ch) in text.char_indices() {
        if !is_sentence_boundary_punctuation(ch) {
            continue;
        }
        if ch == '.'
            && (is_interior_period(text, idx) || is_honorific_before_period(text, idx))
        {
            continue;
        }
        let slice = text[start..idx].trim();
        if !slice.is_empty() {
            out.push(slice);
        }
        start = idx + ch.len_utf8();
    }
    let tail = text[start..].trim();
    if !tail.is_empty() {
        out.push(tail);
    }
    out
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum ConditionalSense {
    Positive,
    When,
    After,
    Before,
    Negative,
    Until,
}

fn is_action_split_boundary_word(tok: &str) -> bool {
    matches!(
        tok,
        "and"
            | "or"
            | "but"
            | "nor"
            | "to"
            | "that"
            | "which"
            | "who"
            | "whom"
            | "whose"
            | "whether"
            | "for"
            | "of"
            | "from"
            | "by"
            | "with"
            | "without"
            | "about"
            | "into"
            | "onto"
            | "as"
            | "than"
            | "not"
            | "never"
            | "no"
    )
}

fn canonical_independent_action_starter(tok: &str) -> Option<&'static str> {
    let normalized = if tok == "lets" { "let's" } else { tok };
    match normalized {
        "please" => Some("please"),
        "let's" => Some("let's"),
        "i" => Some("i"),
        "i'm" => Some("i'm"),
        "i'll" => Some("i'll"),
        "i've" => Some("i've"),
        "i'd" => Some("i'd"),
        "we" => Some("we"),
        "we're" => Some("we're"),
        "we'll" => Some("we'll"),
        "we've" => Some("we've"),
        "we'd" => Some("we'd"),
        "you" => Some("you"),
        "you're" => Some("you're"),
        "you'll" => Some("you'll"),
        "you've" => Some("you've"),
        "you'd" => Some("you'd"),
        "they" => Some("they"),
        "they're" => Some("they're"),
        "they'll" => Some("they'll"),
        "he" => Some("he"),
        "he's" => Some("he's"),
        "he'll" => Some("he'll"),
        "she" => Some("she"),
        "she's" => Some("she's"),
        "she'll" => Some("she'll"),
        _ => None,
    }
}

fn has_valid_independent_split_starter(
    split_gap: &[String],
    cand_action_raw_tokens: &[String],
) -> bool {
    if split_gap.is_empty()
        || split_gap
            .iter()
            .any(|tok| is_action_split_boundary_word(tok.as_str()))
    {
        return false;
    }
    let Some(canonical_starter) = cand_action_raw_tokens
        .first()
        .and_then(|tok| canonical_independent_action_starter(tok.as_str()))
    else {
        return false;
    };
    split_gap
        .iter()
        .any(|tok| canonical_independent_action_starter(tok.as_str()) == Some(canonical_starter))
}

fn is_punctuation_split_leading_action_prefix(
    raw_clause: &ConditionalClause,
    cand_clause: &ConditionalClause,
    cand_all_tokens: &[String],
    exact_tokens: &HashSet<&str>,
) -> bool {
    if raw_clause.is_restrictive
        || !matches!(
            raw_clause.sense,
            ConditionalSense::Before | ConditionalSense::After
        )
    {
        return false;
    }
    let mut lead_idx = 0usize;
    while lead_idx < raw_clause.action_raw_tokens.len()
        && matches!(
            raw_clause.action_raw_tokens[lead_idx].as_str(),
            "um" | "uh"
                | "erm"
                | "uhh"
                | "umm"
                | "hmm"
                | "so"
                | "well"
                | "okay"
                | "alright"
                | "hey"
        )
    {
        lead_idx += 1;
    }
    let Some(lead_token) = raw_clause.action_raw_tokens.get(lead_idx).map(String::as_str) else {
        return false;
    };
    let has_valid_lead = matches!(
        lead_token,
        "here's"
            | "heres"
            | "what's"
            | "whats"
            | "where's"
            | "wheres"
            | "when's"
            | "whens"
            | "who's"
            | "whos"
            | "how's"
            | "hows"
            | "what"
            | "where"
            | "when"
            | "who"
            | "why"
            | "how"
    ) || (lead_token == "here"
        && matches!(
            raw_clause
                .action_raw_tokens
                .get(lead_idx + 1)
                .map(String::as_str),
            Some("is" | "are")
        ));
    if !has_valid_lead {
        return false;
    }
    let suffix_len = cand_clause.action_substantive.len();
    if suffix_len < 2 || suffix_len >= raw_clause.action_substantive.len() {
        return false;
    }
    let prefix_len = raw_clause.action_substantive.len() - suffix_len;
    for offset in 0..suffix_len {
        if !tokens_match_with_exact(
            &raw_clause.action_substantive[prefix_len + offset],
            &cand_clause.action_substantive[offset],
            exact_tokens,
        ) {
            return false;
        }
    }
    let mut match_pos = suffix_len - 1;
    let mut first_matched_raw_idx: Option<usize> = None;
    for idx in (0..raw_clause.action_raw_tokens.len()).rev() {
        if tokens_match_with_exact(
            &raw_clause.action_raw_tokens[idx],
            &cand_clause.action_substantive[match_pos],
            exact_tokens,
        ) {
            if match_pos == 0 {
                first_matched_raw_idx = Some(idx);
                break;
            }
            match_pos -= 1;
        }
    }
    let Some(first_matched_raw_idx) = first_matched_raw_idx else {
        return false;
    };
    let Some(last_prefix_subst_idx) = raw_clause.action_raw_tokens[..first_matched_raw_idx]
        .iter()
        .rposition(|tok| is_substantive_content_token(tok))
    else {
        return false;
    };
    if last_prefix_subst_idx >= first_matched_raw_idx {
        return false;
    }
    let split_gap = &raw_clause.action_raw_tokens[(last_prefix_subst_idx + 1)..first_matched_raw_idx];
    if !has_valid_independent_split_starter(split_gap, &cand_clause.action_raw_tokens) {
        return false;
    }
    if !extract_conditional_numeric_values(&raw_clause.action_raw_tokens[..first_matched_raw_idx])
        .is_empty()
    {
        return false;
    }
    let mut cand_action_start_idx: Option<usize> = None;
    let cand_raw = &cand_clause.action_raw_tokens;
    if !cand_raw.is_empty() && cand_raw.len() <= cand_all_tokens.len() {
        for start in 0..=(cand_all_tokens.len() - cand_raw.len()) {
            if cand_all_tokens[start..(start + cand_raw.len())] == *cand_raw {
                cand_action_start_idx = Some(start);
                break;
            }
        }
    }
    if cand_action_start_idx.is_none() {
        let mut sub_idx = 0usize;
        let mut first_idx: Option<usize> = None;
        for (cand_idx, cand_tok) in cand_all_tokens.iter().enumerate() {
            if tokens_match_with_exact(
                &cand_clause.action_substantive[sub_idx],
                cand_tok,
                exact_tokens,
            ) {
                if first_idx.is_none() {
                    first_idx = Some(cand_idx);
                }
                sub_idx += 1;
                if sub_idx == cand_clause.action_substantive.len() {
                    cand_action_start_idx = first_idx;
                    break;
                }
            }
        }
    }
    let Some(cand_action_start_idx) = cand_action_start_idx else {
        return false;
    };
    let mut search_idx = 0usize;
    for tok in &raw_clause.action_substantive[..prefix_len] {
        let mut matched_idx: Option<usize> = None;
        for (cand_idx, cand_tok) in cand_all_tokens[search_idx..cand_action_start_idx]
            .iter()
            .enumerate()
        {
            let matches = if exact_tokens.contains(tok.as_str()) {
                cand_tok == tok
            } else {
                tokens_match_with_exact(tok, cand_tok, exact_tokens)
            };
            if matches {
                matched_idx = Some(search_idx + cand_idx);
                break;
            }
        }
        let Some(matched_idx) = matched_idx else {
            return false;
        };
        search_idx = matched_idx + 1;
        let moved_to_cand_cond = cand_clause
            .cond_substantive
            .iter()
            .any(|c| tokens_match_with_exact(tok, c, exact_tokens))
            && !raw_clause
                .cond_substantive
                .iter()
                .any(|r| tokens_match_with_exact(tok, r, exact_tokens));
        if moved_to_cand_cond {
            return false;
        }
    }
    true
}

fn is_rejected_action_prefix_split(
    raw_clause: &ConditionalClause,
    cand_clause: &ConditionalClause,
    cand_all_tokens: &[String],
    exact_tokens: &HashSet<&str>,
) -> bool {
    let suffix_len = cand_clause.action_substantive.len();
    if suffix_len == 0 || suffix_len >= raw_clause.action_substantive.len() {
        return false;
    }
    let prefix_len = raw_clause.action_substantive.len() - suffix_len;
    for offset in 0..suffix_len {
        if !tokens_match_with_exact(
            &raw_clause.action_substantive[prefix_len + offset],
            &cand_clause.action_substantive[offset],
            exact_tokens,
        ) {
            return false;
        }
    }
    let mut match_pos = suffix_len - 1;
    let mut first_matched_raw_idx: Option<usize> = None;
    for idx in (0..raw_clause.action_raw_tokens.len()).rev() {
        if tokens_match_with_exact(
            &raw_clause.action_raw_tokens[idx],
            &cand_clause.action_substantive[match_pos],
            exact_tokens,
        ) {
            if match_pos == 0 {
                first_matched_raw_idx = Some(idx);
                break;
            }
            match_pos -= 1;
        }
    }
    let Some(first_matched_raw_idx) = first_matched_raw_idx else {
        return false;
    };
    let Some(last_prefix_subst_idx) = raw_clause.action_raw_tokens[..first_matched_raw_idx]
        .iter()
        .rposition(|tok| is_substantive_content_token(tok))
    else {
        return false;
    };
    if last_prefix_subst_idx >= first_matched_raw_idx {
        return false;
    }
    let split_gap = &raw_clause.action_raw_tokens[(last_prefix_subst_idx + 1)..first_matched_raw_idx];
    let has_valid_independent_starter =
        has_valid_independent_split_starter(split_gap, &cand_clause.action_raw_tokens);
    let prefix_tokens = &raw_clause.action_substantive[..prefix_len];
    if !has_valid_independent_starter
        && prefix_tokens.iter().any(|tok| {
            cand_all_tokens
                .iter()
                .any(|c| tokens_match_with_exact(tok, c, exact_tokens))
        })
    {
        return true;
    }
    let mut cand_action_start_idx: Option<usize> = None;
    let cand_raw = &cand_clause.action_raw_tokens;
    if !cand_raw.is_empty() && cand_raw.len() <= cand_all_tokens.len() {
        for start in 0..=(cand_all_tokens.len() - cand_raw.len()) {
            if cand_all_tokens[start..(start + cand_raw.len())] == *cand_raw {
                cand_action_start_idx = Some(start);
                break;
            }
        }
    }
    if let Some(start_idx) = cand_action_start_idx {
        if prefix_tokens.iter().any(|tok| {
            cand_all_tokens[start_idx..]
                .iter()
                .any(|c| tokens_match_with_exact(tok, c, exact_tokens))
        }) {
            return true;
        }
    }
    false
}

fn conditional_senses_compatible(raw: ConditionalSense, cand: ConditionalSense) -> bool {
    match raw {
        ConditionalSense::Positive => {
            matches!(cand, ConditionalSense::Positive | ConditionalSense::When)
        }
        ConditionalSense::When => matches!(
            cand,
            ConditionalSense::When | ConditionalSense::Positive | ConditionalSense::After
        ),
        ConditionalSense::After => {
            matches!(cand, ConditionalSense::After | ConditionalSense::When)
        }
        ConditionalSense::Before => cand == ConditionalSense::Before,
        ConditionalSense::Negative => cand == ConditionalSense::Negative,
        ConditionalSense::Until => cand == ConditionalSense::Until,
    }
}

enum CueScan {
    None,
    Skip(usize),
    Cue(usize, ConditionalSense, bool, bool),
}

fn parse_conditional_cue(tokens: &[String], idx: usize, is_candidate: bool) -> CueScan {
    let cur = tokens[idx].as_str();
    let next = tokens.get(idx + 1).map(String::as_str);
    let next2 = tokens.get(idx + 2).map(String::as_str);
    if (cur, next, next2) == ("as", Some("long"), Some("as")) {
        return CueScan::Cue(3, ConditionalSense::Positive, true, false);
    }
    if (cur, next) == ("once", Some("again")) {
        return CueScan::Skip(2);
    }
    if matches!((cur, next), ("once", Some("more")) | ("if", Some("anything")))
        && !tokens[idx + 2..]
            .iter()
            .any(|tok| is_substantive_content_token(tok))
    {
        return CueScan::Skip(2);
    }
    match (cur, next) {
        ("only", Some("after" | "once")) => {
            return CueScan::Cue(2, ConditionalSense::After, true, false)
        }
        ("only", Some("before")) => return CueScan::Cue(2, ConditionalSense::Before, true, false),
        ("only", Some("until")) => return CueScan::Cue(2, ConditionalSense::Until, true, false),
        ("only", Some("if")) => return CueScan::Cue(2, ConditionalSense::Positive, true, false),
        ("only", Some("when")) => return CueScan::Cue(2, ConditionalSense::When, true, false),
        ("prior", Some("to")) => return CueScan::Cue(2, ConditionalSense::Before, true, false),
        ("subject", Some("to"))
        | ("provided", Some("that"))
        | ("assuming", Some("that"))
        | ("in", Some("case")) => return CueScan::Cue(2, ConditionalSense::Positive, true, false),
        ("contingent", Some("on" | "upon")) => {
            return CueScan::Cue(2, ConditionalSense::Positive, true, false)
        }
        ("except", Some("if" | "when")) => {
            return CueScan::Cue(2, ConditionalSense::Negative, true, false)
        }
        _ => {}
    }
    match cur {
        "unless" | "except" => CueScan::Cue(1, ConditionalSense::Negative, true, false),
        "until" => CueScan::Cue(1, ConditionalSense::Until, true, false),
        "before" => CueScan::Cue(1, ConditionalSense::Before, false, false),
        "pending" => CueScan::Cue(1, ConditionalSense::After, true, false),
        "after" => CueScan::Cue(1, ConditionalSense::After, false, false),
        "if" => CueScan::Cue(1, ConditionalSense::Positive, false, false),
        "when" => CueScan::Cue(1, ConditionalSense::When, false, false),
        "once" => CueScan::Cue(1, ConditionalSense::After, false, false),
        _ if is_candidate => match cur {
            "following" | "upon" => CueScan::Cue(1, ConditionalSense::After, true, true),
            "without" => CueScan::Cue(1, ConditionalSense::Negative, true, true),
            "provided" | "assuming" | "contingent" | "requires" | "requiring" => {
                CueScan::Cue(1, ConditionalSense::Positive, true, true)
            }
            "whenever" => CueScan::Cue(1, ConditionalSense::When, true, true),
            _ => CueScan::None,
        },
        _ => CueScan::None,
    }
}

struct ConditionalClause {
    sentence_index: usize,
    sense: ConditionalSense,
    is_restrictive: bool,
    is_candidate_only_cue: bool,
    cue_token: String,
    preceded_by_disjunction: bool,
    preceded_by_conjunction: bool,
    action_substantive: Vec<String>,
    action_raw_tokens: Vec<String>,
    cond_substantive: Vec<String>,
    cond_raw_tokens: Vec<String>,
    coordinated_cond_groups: Vec<Vec<String>>,
    other_in_sentence: Vec<String>,
    used_restrictive_fallback: bool,
}

fn substantive_tokens(slice: &[String]) -> Vec<String> {
    slice
        .iter()
        .filter(|tok| is_substantive_content_token(tok))
        .cloned()
        .collect()
}

fn fallback_conditional_tokens(slice: &[String]) -> Vec<String> {
    slice
        .iter()
        .filter(|tok| {
            !matches!(
                tok.as_str(),
                "um" | "uh" | "erm" | "uhh" | "umm" | "hmm" | "and" | "or" | "but"
            )
        })
        .map(|tok| {
            normalized_participant_pronoun(tok.as_str())
                .unwrap_or(tok.as_str())
                .to_string()
        })
        .collect()
}

fn extract_coordinated_cond_groups(raw_slices: &[&[String]]) -> Vec<Vec<String>> {
    let mut groups: Vec<Vec<String>> = Vec::new();
    for slice in raw_slices {
        for sub_slice in slice.split(|tok| tok == "and" || tok == "or") {
            let substantive = substantive_tokens(sub_slice);
            if !substantive.is_empty() {
                groups.push(substantive);
            }
        }
    }
    if groups.len() >= 2 {
        groups
    } else {
        Vec::new()
    }
}

fn is_participant_pronoun(tok: &str) -> bool {
    matches!(
        tok,
        "i" | "me"
            | "my"
            | "mine"
            | "myself"
            | "we"
            | "us"
            | "our"
            | "ours"
            | "ourselves"
            | "you"
            | "your"
            | "yours"
            | "yourself"
            | "yourselves"
            | "he"
            | "him"
            | "his"
            | "himself"
            | "she"
            | "her"
            | "hers"
            | "herself"
            | "they"
            | "them"
            | "their"
            | "theirs"
            | "themselves"
    )
}

fn is_object_pronoun_verb(tok: &str) -> bool {
    matches!(
        tok,
        "tell"
            | "told"
            | "telling"
            | "let"
            | "give"
            | "gave"
            | "ask"
            | "asked"
            | "inform"
            | "notify"
            | "advise"
            | "remind"
            | "instruct"
            | "direct"
    )
}

fn is_participant_coordinator(tok: &str) -> bool {
    matches!(tok, "and" | "or" | "nor" | "either" | "both" | "neither")
}

fn normalized_participant_pronoun(tok: &str) -> Option<&str> {
    match tok {
        "i" | "i'm" | "i'll" | "i've" | "i'd" => Some("i"),
        "we" | "we're" | "we'll" | "we've" | "we'd" => Some("we"),
        "you" | "you're" | "you'll" | "you've" | "you'd" => Some("you"),
        "he" | "he's" | "he'll" | "he'd" => Some("he"),
        "she" | "she's" | "she'll" | "she'd" => Some("she"),
        "they" | "they're" | "they'll" | "they've" | "they'd" => Some("they"),
        _ if is_participant_pronoun(tok) => Some(tok),
        _ => None,
    }
}

fn is_personal_subject_pronoun(tok: &str) -> bool {
    matches!(tok, "i" | "we" | "you" | "he" | "she" | "they")
}

fn is_third_person_pronoun(tok: &str) -> bool {
    matches!(
        tok,
        "he" | "him"
            | "his"
            | "himself"
            | "she"
            | "her"
            | "hers"
            | "herself"
            | "they"
            | "them"
            | "their"
            | "theirs"
            | "themselves"
    )
}

fn contains_third_person_pronoun(tokens: &[String]) -> bool {
    tokens
        .iter()
        .filter_map(|tok| normalized_participant_pronoun(tok.as_str()))
        .any(is_third_person_pronoun)
}

fn is_action_object_trigger(tok: &str) -> bool {
    matches!(
        tok,
        "send" | "sent"
            | "email"
            | "call"
            | "text"
            | "message"
            | "pay"
            | "show"
            | "update"
            | "thank"
            | "help"
            | "ping"
            | "to"
            | "for"
            | "with"
            | "from"
            | "about"
            | "of"
    )
}

fn is_diary_drop_verb(tok: &str) -> bool {
    matches!(
        tok,
        "need" | "needed"
            | "want"
            | "wanted"
            | "have"
            | "had"
            | "got"
            | "think"
            | "thought"
            | "hope"
            | "hoped"
            | "plan"
            | "planned"
            | "going"
            | "gonna"
            | "trying"
            | "tried"
            | "wish"
            | "prefer"
            | "expect"
            | "believe"
            | "guess"
            | "suppose"
            | "assume"
            | "figure"
            | "figured"
            | "forget"
            | "forgot"
            | "remember"
            | "remembered"
    )
}

fn is_object_trigger(tok: &str) -> bool {
    is_object_pronoun_verb(tok) || is_action_object_trigger(tok)
}

fn is_object_list_follower(tok: &str) -> bool {
    matches!(
        tok,
        "to" | "for"
            | "with"
            | "from"
            | "about"
            | "of"
            | "by"
            | "at"
            | "on"
            | "in"
            | "via"
            | "before"
            | "after"
            | "until"
            | "during"
            | "through"
            | "without"
            | "the"
            | "a"
            | "an"
            | "this"
            | "that"
            | "these"
            | "those"
            | "my"
            | "our"
            | "his"
            | "her"
            | "their"
    )
}

fn is_object_list_trailing_adverb(tok: &str) -> bool {
    matches!(
        tok,
        "today"
            | "tomorrow"
            | "tonight"
            | "now"
            | "soon"
            | "later"
            | "immediately"
            | "directly"
            | "first"
            | "next"
            | "again"
            | "too"
            | "instead"
            | "please"
            | "asap"
            | "here"
            | "there"
    )
}

fn action_subject_pronouns(tokens: &[String]) -> Vec<&'static str> {
    let mut subjects = Vec::new();
    for (idx, tok) in tokens.iter().enumerate() {
        let tok_str = tok.as_str();
        let Some(normalized) = normalized_participant_pronoun(tok_str) else {
            continue;
        };
        let Some(static_norm) = (match normalized {
            "i" => Some("i"),
            "we" => Some("we"),
            "you" => Some("you"),
            "he" => Some("he"),
            "she" => Some("she"),
            "they" => Some("they"),
            _ => None,
        }) else {
            continue;
        };
        if tok_str == "you" {
            let preceded_by_object_trigger =
                idx > 0 && is_object_trigger(tokens[idx - 1].as_str());
            let at_object_list_boundary = idx + 1 == tokens.len()
                || is_object_list_follower(tokens[idx + 1].as_str())
                || (idx + 2 == tokens.len()
                    && is_object_list_trailing_adverb(tokens[idx + 1].as_str()));
            let in_coordinated_object_list = idx >= 3
                && matches!(tokens[idx - 1].as_str(), "and" | "or")
                && (3..=4).any(|offset| {
                    idx >= offset && is_object_trigger(tokens[idx - offset].as_str())
                })
                && at_object_list_boundary;
            if preceded_by_object_trigger || in_coordinated_object_list {
                continue;
            }
        }
        subjects.push(static_norm);
    }
    subjects
}

fn action_tokens_for_subject_preservation<'a>(
    raw_action_tokens: &'a [String],
    cand_action_tokens: &[String],
) -> &'a [String] {
    let is_wh_word = |tok: &str| matches!(tok, "how" | "what" | "where" | "when" | "why" | "who");
    if raw_action_tokens.len() >= 4
        && raw_action_tokens[0] == "do"
        && raw_action_tokens[1] == "you"
        && raw_action_tokens[2] == "know"
        && is_wh_word(raw_action_tokens[3].as_str())
        && cand_action_tokens.first().map(String::as_str) == Some(raw_action_tokens[3].as_str())
    {
        return &raw_action_tokens[3..];
    }
    if raw_action_tokens.len() >= 5
        && matches!(
            raw_action_tokens[0].as_str(),
            "can" | "could" | "would" | "will"
        )
        && raw_action_tokens[1] == "you"
        && raw_action_tokens[2] == "tell"
    {
        let wh_idx = if raw_action_tokens[3] == "me" { 4 } else { 3 };
        if wh_idx < raw_action_tokens.len()
            && is_wh_word(raw_action_tokens[wh_idx].as_str())
            && cand_action_tokens.first().map(String::as_str)
                == Some(raw_action_tokens[wh_idx].as_str())
        {
            return &raw_action_tokens[wh_idx..];
        }
    }
    let mut idx = 0usize;
    while idx < raw_action_tokens.len()
        && matches!(
            raw_action_tokens[idx].as_str(),
            "um" | "uh" | "erm" | "uhh" | "umm" | "hmm" | "so" | "hey" | "well" | "okay"
        )
    {
        idx += 1;
    }
    if idx + 2 < raw_action_tokens.len()
        && raw_action_tokens[idx] == "i"
        && raw_action_tokens[idx + 1] == "mean"
        && cand_action_tokens.first().map(String::as_str)
            == Some(raw_action_tokens[idx + 2].as_str())
    {
        return &raw_action_tokens[idx + 2..];
    }
    if idx < raw_action_tokens.len()
        && matches!(raw_action_tokens[idx].as_str(), "i" | "i'm")
    {
        idx += 1;
        while idx < raw_action_tokens.len()
            && matches!(
                raw_action_tokens[idx].as_str(),
                "just" | "really" | "quickly"
            )
        {
            idx += 1;
        }
        if idx < raw_action_tokens.len()
            && matches!(
                raw_action_tokens[idx].as_str(),
                "wanted" | "want" | "going" | "gonna"
            )
        {
            if let Some(rel_that) = raw_action_tokens[idx + 1..]
                .iter()
                .position(|t| t == "that")
            {
                let that_idx = idx + 1 + rel_that;
                if that_idx + 1 < raw_action_tokens.len()
                    && !action_subject_pronouns(&raw_action_tokens[that_idx + 1..]).is_empty()
                    && !matches!(
                        cand_action_tokens.first().map(String::as_str),
                        Some("i" | "i'm")
                    )
                {
                    return &raw_action_tokens[that_idx + 1..];
                }
            }
        }
    }
    raw_action_tokens
}

fn allows_leading_first_person_restoration(
    raw_clause: &ConditionalClause,
    cand_clause: &ConditionalClause,
) -> bool {
    if raw_clause.is_restrictive {
        return false;
    }
    let Some(raw_first) = raw_clause.action_raw_tokens.first() else {
        return false;
    };
    if !is_diary_drop_verb(raw_first.as_str()) || cand_clause.action_raw_tokens.len() < 2 {
        return false;
    }
    normalized_participant_pronoun(cand_clause.action_raw_tokens[0].as_str()) == Some("i")
        && cand_clause.action_raw_tokens[1] == *raw_first
}

fn swaps_conditional_conjunction(
    raw_clause: &ConditionalClause,
    cand_clause: &ConditionalClause,
) -> bool {
    let raw_has_and = raw_clause.cond_raw_tokens.iter().any(|t| t == "and");
    let raw_has_or = raw_clause.cond_raw_tokens.iter().any(|t| t == "or");
    let cand_has_and = cand_clause.cond_raw_tokens.iter().any(|t| t == "and");
    let cand_has_or = cand_clause.cond_raw_tokens.iter().any(|t| t == "or");
    if raw_clause.action_substantive.is_empty() {
        if !raw_has_or && cand_has_or {
            return true;
        }
        if raw_has_or && !raw_has_and && cand_has_and && !cand_has_or {
            return true;
        }
        if raw_has_and && raw_has_or {
            let cand_action_has_and =
                action_tokens_contain_interior(&cand_clause.action_raw_tokens, "and");
            let cand_action_has_or =
                action_tokens_contain_interior(&cand_clause.action_raw_tokens, "or");
            if (cand_has_or && !cand_has_and && !cand_action_has_and)
                || (cand_has_and && !cand_has_or && !cand_action_has_or)
            {
                return true;
            }
        }
        return false;
    }
    (!raw_has_or && cand_has_or)
        || (raw_has_and && !cand_has_and && cand_has_or)
        || (raw_has_or && !cand_has_or && cand_has_and)
}

fn has_unauthorized_added_participant_pronoun(
    allowed_raw_pronouns: &[&str],
    cand_raw_tokens: &[String],
    allow_repeated_noun_third_person: bool,
) -> bool {
    for (idx, tok) in cand_raw_tokens.iter().enumerate() {
        let tok_str = tok.as_str();
        let Some(normalized) = normalized_participant_pronoun(tok_str) else {
            continue;
        };
        if allowed_raw_pronouns.contains(&normalized) {
            continue;
        }
        if allow_repeated_noun_third_person && is_third_person_pronoun(normalized) {
            continue;
        }
        if tok_str != "you" {
            return true;
        }
        let preceded_by_object_verb =
            idx > 0 && is_object_pronoun_verb(cand_raw_tokens[idx - 1].as_str());
        let followed_by_coordinator = cand_raw_tokens
            .get(idx + 1)
            .is_some_and(|next| is_participant_coordinator(next.as_str()));
        if !preceded_by_object_verb || followed_by_coordinator {
            return true;
        }
    }
    false
}

fn tokens_match_with_exact(lhs: &str, rhs: &str, exact_tokens: &HashSet<&str>) -> bool {
    if lhs == rhs {
        return true;
    }
    let lhs_num = canonical_numeric_token(lhs);
    let rhs_num = canonical_numeric_token(rhs);
    if lhs_num.is_some() || rhs_num.is_some() {
        return lhs_num.is_some() && lhs_num == rhs_num;
    }
    if exact_tokens.contains(lhs) || exact_tokens.contains(rhs) {
        return false;
    }
    tokens_match_loosely(lhs, rhs)
}

fn raw_clauses_share_condition(
    first: &ConditionalClause,
    second: &ConditionalClause,
    cand_clause: &ConditionalClause,
    exact_tokens: &HashSet<&str>,
) -> bool {
    if !conditional_senses_compatible(first.sense, second.sense)
        || !conditional_senses_compatible(second.sense, first.sense)
    {
        return false;
    }
    let shares_any = first.cond_substantive.iter().any(|a_tok| {
        second
            .cond_substantive
            .iter()
            .any(|b_tok| tokens_match_with_exact(a_tok, b_tok, exact_tokens))
    });
    if !shares_any {
        return false;
    }
    if !first.action_substantive.is_empty() && !second.action_substantive.is_empty() {
        let first_covered = first.cond_substantive.iter().all(|a_tok| {
            second
                .cond_substantive
                .iter()
                .any(|b_tok| tokens_match_with_exact(a_tok, b_tok, exact_tokens))
        });
        let second_covered = second.cond_substantive.iter().all(|b_tok| {
            first
                .cond_substantive
                .iter()
                .any(|a_tok| tokens_match_with_exact(b_tok, a_tok, exact_tokens))
        });
        return first_covered && second_covered;
    }
    if !cand_clause.action_substantive.is_empty() {
        if cand_clause.cond_substantive.is_empty() {
            return false;
        }
        return cand_clause.cond_substantive.iter().all(|cand_tok| {
            first
                .cond_substantive
                .iter()
                .any(|a_tok| tokens_match_with_exact(cand_tok, a_tok, exact_tokens))
                && second
                    .cond_substantive
                    .iter()
                    .any(|b_tok| tokens_match_with_exact(cand_tok, b_tok, exact_tokens))
        });
    }
    let first_covered = !first.cond_substantive.is_empty()
        && first.cond_substantive.iter().all(|a_tok| {
            second
                .cond_substantive
                .iter()
                .any(|b_tok| tokens_match_with_exact(a_tok, b_tok, exact_tokens))
        });
    let second_covered = !second.cond_substantive.is_empty()
        && second.cond_substantive.iter().all(|b_tok| {
            first
                .cond_substantive
                .iter()
                .any(|a_tok| tokens_match_with_exact(b_tok, a_tok, exact_tokens))
        });
    first_covered && second_covered
}

fn coordinated_group_targets<'a>(
    groups: &'a [Vec<String>],
    group_index: usize,
    exact_tokens: &HashSet<&str>,
) -> Vec<&'a str> {
    let group = &groups[group_index];
    let distinctive: Vec<&str> = group
        .iter()
        .map(String::as_str)
        .filter(|tok| {
            !groups.iter().enumerate().any(|(other_idx, other_group)| {
                other_idx != group_index
                    && other_group
                        .iter()
                        .any(|other_tok| tokens_match_with_exact(tok, other_tok, exact_tokens))
            })
        })
        .collect();
    let base_targets: Vec<&str> = if distinctive.is_empty() {
        group.iter().map(String::as_str).collect()
    } else {
        distinctive
    };
    if group_index + 1 == groups.len()
        && base_targets.len() >= 2
        && base_targets.last().copied() == group.last().map(String::as_str)
    {
        let mut trimmed = base_targets.clone();
        while trimmed.len() > 1
            && trimmed
                .last()
                .is_some_and(|tok| is_trailing_condition_predicate_token(tok))
        {
            trimmed.pop();
        }
        if trimmed.len() < base_targets.len() {
            return trimmed;
        }
        return base_targets[..base_targets.len() - 1].to_vec();
    }
    base_targets
}

fn is_compatible_conjunctive_action_split_partner(
    raw_clause: &ConditionalClause,
    partner: &ConditionalClause,
    exact_tokens: &HashSet<&str>,
) -> bool {
    if !action_tokens_contain_interior(&raw_clause.action_raw_tokens, "and")
        || action_tokens_contain_interior(&raw_clause.action_raw_tokens, "or")
        || action_tokens_contain_interior(&partner.action_raw_tokens, "or")
        || partner.preceded_by_disjunction
        || partner.action_substantive.is_empty()
        || swaps_conditional_conjunction(raw_clause, partner)
        || !conditional_senses_compatible(raw_clause.sense, partner.sense)
        || !conditional_senses_compatible(partner.sense, raw_clause.sense)
    {
        return false;
    }
    let raw_cond_nums = extract_conditional_numeric_values(&raw_clause.cond_raw_tokens);
    let partner_cond_nums = extract_conditional_numeric_values(&partner.cond_raw_tokens);
    if !numeric_values_preserved(&raw_cond_nums, &partner_cond_nums)
        || !numeric_values_preserved(&partner_cond_nums, &raw_cond_nums)
    {
        return false;
    }
    if (!raw_cond_nums.is_empty() || !partner_cond_nums.is_empty())
        && !conditional_units_preserved(
            &extract_conditional_units(&raw_clause.cond_raw_tokens),
            &extract_conditional_units(&partner.cond_raw_tokens),
            false,
        )
    {
        return false;
    }
    let all_actions_in_raw = partner.action_substantive.iter().all(|act_tok| {
        raw_clause
            .action_substantive
            .iter()
            .any(|raw_tok| tokens_match_with_exact(act_tok, raw_tok, exact_tokens))
    });
    if !all_actions_in_raw {
        return false;
    }
    let mut allowed_action_pronouns: Vec<&str> = raw_clause
        .action_raw_tokens
        .iter()
        .filter_map(|tok| normalized_participant_pronoun(tok.as_str()))
        .collect();
    if allows_leading_first_person_restoration(raw_clause, partner) {
        allowed_action_pronouns.push("i");
    }
    let action_allows_repeated_noun_third_person =
        raw_clause.action_substantive.iter().any(|raw_tok| {
            raw_clause
                .cond_substantive
                .iter()
                .any(|cond_tok| tokens_match_with_exact(raw_tok, cond_tok, exact_tokens))
                && !partner
                    .action_substantive
                    .iter()
                    .any(|cand_tok| tokens_match_with_exact(raw_tok, cand_tok, exact_tokens))
        });
    if has_unauthorized_added_participant_pronoun(
        &allowed_action_pronouns,
        &partner.action_raw_tokens,
        action_allows_repeated_noun_third_person,
    ) {
        return false;
    }
    let partner_pronouns: Vec<&str> = partner
        .cond_raw_tokens
        .iter()
        .filter_map(|tok| normalized_participant_pronoun(tok.as_str()))
        .collect();
    let raw_pronouns: HashSet<&str> = raw_clause
        .cond_raw_tokens
        .iter()
        .filter_map(|tok| normalized_participant_pronoun(tok.as_str()))
        .collect();
    if !partner_pronouns
        .iter()
        .all(|pron| raw_pronouns.contains(pron))
    {
        return false;
    }
    let partner_cond_in_raw = partner.cond_substantive.iter().all(|cand_tok| {
        raw_clause
            .cond_substantive
            .iter()
            .any(|raw_tok| tokens_match_with_exact(cand_tok, raw_tok, exact_tokens))
    });
    let raw_cond_in_partner = raw_clause.cond_substantive.iter().all(|raw_tok| {
        partner
            .cond_substantive
            .iter()
            .any(|cand_tok| tokens_match_with_exact(raw_tok, cand_tok, exact_tokens))
    });
    partner_cond_in_raw && raw_cond_in_partner
}

fn split_sibling_action_matches(
    raw_clause: &ConditionalClause,
    sibling: &ConditionalClause,
    exact_tokens: &HashSet<&str>,
) -> bool {
    if raw_clause.action_substantive.is_empty() {
        if !sibling.action_substantive.is_empty() {
            return false;
        }
        let allowed_cond_pronouns: Vec<&str> = raw_clause
            .cond_raw_tokens
            .iter()
            .filter_map(|tok| normalized_participant_pronoun(tok.as_str()))
            .collect();
        return !has_unauthorized_added_participant_pronoun(
            &allowed_cond_pronouns,
            &sibling.action_raw_tokens,
            false,
        );
    }
    if sibling.action_substantive.is_empty() {
        return sibling.action_raw_tokens.iter().all(|tok| {
            normalized_participant_pronoun(tok.as_str()).is_none()
                && !is_substantive_content_token(tok.as_str())
        });
    }
    let all_sib_actions_in_raw = sibling.action_substantive.iter().all(|sib_tok| {
        raw_clause
            .action_substantive
            .iter()
            .any(|raw_tok| tokens_match_with_exact(sib_tok, raw_tok, exact_tokens))
    });
    if !all_sib_actions_in_raw {
        return false;
    }
    let missing_exact_or_numeric = raw_clause.action_substantive.iter().any(|act_tok| {
        exact_tokens.contains(act_tok.as_str()) && !sibling.action_substantive.contains(act_tok)
    });
    let raw_action_nums = extract_conditional_numeric_values(&raw_clause.action_raw_tokens);
    let sib_action_nums = extract_conditional_numeric_values(&sibling.action_raw_tokens);
    let action_units_ok = if !raw_action_nums.is_empty() || !sib_action_nums.is_empty() {
        conditional_units_preserved(
            &extract_conditional_units(&raw_clause.action_raw_tokens),
            &extract_conditional_units(&sibling.action_raw_tokens),
            false,
        )
    } else {
        true
    };
    if missing_exact_or_numeric
        || !numeric_values_preserved(&raw_action_nums, &sib_action_nums)
        || !action_units_ok
    {
        return false;
    }
    let lexical_raw_actions: Vec<&str> = raw_clause
        .action_substantive
        .iter()
        .map(String::as_str)
        .filter(|tok| raw_action_nums.is_empty() || !is_numeric_lexeme(tok))
        .collect();
    let coverage_raw_actions: Vec<&str> = if lexical_raw_actions.is_empty() {
        raw_clause
            .action_substantive
            .iter()
            .map(String::as_str)
            .collect()
    } else {
        lexical_raw_actions
    };
    let covered_actions = coverage_raw_actions
        .iter()
        .filter(|act_tok| {
            sibling
                .action_substantive
                .iter()
                .any(|sib_tok| tokens_match_with_exact(act_tok, sib_tok, exact_tokens))
        })
        .count();
    if covered_actions * 100 < coverage_raw_actions.len() * 60 {
        return false;
    }
    let mut allowed_action_pronouns: Vec<&str> = raw_clause
        .action_raw_tokens
        .iter()
        .filter_map(|tok| normalized_participant_pronoun(tok.as_str()))
        .collect();
    if allows_leading_first_person_restoration(raw_clause, sibling) {
        allowed_action_pronouns.push("i");
    }
    let action_allows_repeated_noun_third_person = raw_clause.action_substantive.iter().any(|raw_tok| {
        raw_clause
            .cond_substantive
            .iter()
            .any(|cond_tok| tokens_match_with_exact(raw_tok, cond_tok, exact_tokens))
            && !sibling
                .action_substantive
                .iter()
                .any(|sib_tok| tokens_match_with_exact(raw_tok, sib_tok, exact_tokens))
    });
    if has_unauthorized_added_participant_pronoun(
        &allowed_action_pronouns,
        &sibling.action_raw_tokens,
        action_allows_repeated_noun_third_person,
    ) {
        return false;
    }
    let preserved_slice =
        action_tokens_for_subject_preservation(&raw_clause.action_raw_tokens, &sibling.action_raw_tokens);
    let required_subjects = action_subject_pronouns(preserved_slice);
    let raw_subjects_all = action_subject_pronouns(&raw_clause.action_raw_tokens);
    let sibling_subject_set: HashSet<&str> = action_subject_pronouns(&sibling.action_raw_tokens)
        .into_iter()
        .collect();
    let promoted_object_you =
        sibling_subject_set.contains("you") && !raw_subjects_all.contains(&"you");
    required_subjects
        .iter()
        .all(|subj| sibling_subject_set.contains(subj))
        && !promoted_object_you
}

fn is_authorized_candidate_only_clause(
    cand_clause: &ConditionalClause,
    raw_candidate_only_clauses: &[ConditionalClause],
    raw_sentences: &[&str],
    exact_tokens: &HashSet<&str>,
) -> bool {
    if !cand_clause.is_candidate_only_cue {
        return false;
    }
    if cand_clause.cond_substantive.is_empty() {
        return true;
    }
    let cand_cond_nums = extract_conditional_numeric_values(&cand_clause.cond_raw_tokens);
    let cand_cond_cov: Vec<&str> = cand_clause
        .cond_substantive
        .iter()
        .map(String::as_str)
        .filter(|tok| cand_cond_nums.is_empty() || !is_numeric_lexeme(tok))
        .collect();
    let cand_cond_eff: Vec<&str> = if cand_cond_cov.is_empty() {
        cand_clause
            .cond_substantive
            .iter()
            .map(String::as_str)
            .collect()
    } else {
        cand_cond_cov
    };
    let cand_act_nums = extract_conditional_numeric_values(&cand_clause.action_raw_tokens);
    let cand_act_cov: Vec<&str> = cand_clause
        .action_substantive
        .iter()
        .map(String::as_str)
        .filter(|tok| cand_act_nums.is_empty() || !is_numeric_lexeme(tok))
        .collect();
    let cand_act_eff: Vec<&str> = if cand_act_cov.is_empty() {
        cand_clause
            .action_substantive
            .iter()
            .map(String::as_str)
            .collect()
    } else {
        cand_act_cov
    };
    let matched_existing = raw_candidate_only_clauses.iter().any(|raw_cand_only| {
        if raw_cand_only.cue_token != cand_clause.cue_token {
            return false;
        }
        let raw_cond_nums = extract_conditional_numeric_values(&raw_cand_only.cond_raw_tokens);
        if !numeric_values_preserved(&raw_cond_nums, &cand_cond_nums)
            || !numeric_values_preserved(&cand_cond_nums, &raw_cond_nums)
        {
            return false;
        }
        let raw_cond_cov: Vec<&str> = raw_cand_only
            .cond_substantive
            .iter()
            .map(String::as_str)
            .filter(|tok| raw_cond_nums.is_empty() || !is_numeric_lexeme(tok))
            .collect();
        let raw_cond_eff: Vec<&str> = if raw_cond_cov.is_empty() {
            raw_cand_only
                .cond_substantive
                .iter()
                .map(String::as_str)
                .collect()
        } else {
            raw_cond_cov
        };
        let cond_bidirectional = raw_cond_eff.iter().all(|raw_tok| {
            cand_cond_eff
                .iter()
                .any(|cand_tok| tokens_match_with_exact(raw_tok, cand_tok, exact_tokens))
        }) && cand_cond_eff.iter().all(|cand_tok| {
            raw_cond_eff
                .iter()
                .any(|raw_tok| tokens_match_with_exact(raw_tok, cand_tok, exact_tokens))
        });
        if !cond_bidirectional {
            return false;
        }
        if raw_cand_only.action_substantive.is_empty() && cand_clause.action_substantive.is_empty() {
            return true;
        }
        if raw_cand_only.action_substantive.is_empty() || cand_clause.action_substantive.is_empty() {
            let raw_has_not_possible = raw_cand_only.action_raw_tokens.iter().any(|t| t == "not")
                && raw_cand_only
                    .action_raw_tokens
                    .iter()
                    .any(|t| t == "possible");
            let cand_has_not_possible = cand_clause.action_raw_tokens.iter().any(|t| t == "not")
                && cand_clause
                    .action_raw_tokens
                    .iter()
                    .any(|t| t == "possible");
            let raw_has_impossible = raw_cand_only
                .action_raw_tokens
                .iter()
                .any(|t| t == "impossible");
            let cand_has_impossible = cand_clause
                .action_raw_tokens
                .iter()
                .any(|t| t == "impossible");
            return (raw_has_not_possible && cand_has_impossible)
                || (cand_has_not_possible && raw_has_impossible);
        }
        let raw_act_nums = extract_conditional_numeric_values(&raw_cand_only.action_raw_tokens);
        if !numeric_values_preserved(&raw_act_nums, &cand_act_nums)
            || !numeric_values_preserved(&cand_act_nums, &raw_act_nums)
        {
            return false;
        }
        let raw_act_cov: Vec<&str> = raw_cand_only
            .action_substantive
            .iter()
            .map(String::as_str)
            .filter(|tok| raw_act_nums.is_empty() || !is_numeric_lexeme(tok))
            .collect();
        let raw_act_eff: Vec<&str> = if raw_act_cov.is_empty() {
            raw_cand_only
                .action_substantive
                .iter()
                .map(String::as_str)
                .collect()
        } else {
            raw_act_cov
        };
        let covered_raw = raw_act_eff
            .iter()
            .filter(|raw_tok| {
                cand_act_eff
                    .iter()
                    .any(|cand_tok| tokens_match_with_exact(raw_tok, cand_tok, exact_tokens))
            })
            .count();
        let covered_cand = cand_act_eff
            .iter()
            .filter(|cand_tok| {
                raw_act_eff
                    .iter()
                    .any(|raw_tok| tokens_match_with_exact(raw_tok, cand_tok, exact_tokens))
            })
            .count();
        covered_raw * 100 >= raw_act_eff.len() * 60
            && covered_cand * 100 >= cand_act_eff.len() * 60
    });
    if matched_existing {
        return true;
    }
    if cand_clause.cue_token == "without" {
        return raw_sentences.iter().any(|sentence| {
            let sent_tokens = tokenize_conditional_words(sentence);
            if !sent_tokens.iter().any(|t| t == "no" || t == "not") {
                return false;
            }
            let cond_in_sent = cand_cond_eff.iter().all(|cand_tok| {
                sent_tokens
                    .iter()
                    .any(|raw_tok| tokens_match_with_exact(cand_tok, raw_tok, exact_tokens))
            });
            if !cond_in_sent {
                return false;
            }
            if cand_act_eff.is_empty() {
                return true;
            }
            let covered_act = cand_act_eff
                .iter()
                .filter(|cand_tok| {
                    sent_tokens
                        .iter()
                        .any(|raw_tok| tokens_match_with_exact(cand_tok, raw_tok, exact_tokens))
                })
                .count();
            covered_act * 100 >= cand_act_eff.len() * 60
        });
    }
    false
}

fn has_unauthorized_unmatched_candidate_clause(
    raw_clauses: &[ConditionalClause],
    cand_clauses: &[ConditionalClause],
    cand_assignments: &[Vec<usize>],
    exact_tokens: &HashSet<&str>,
    raw_candidate_only_clauses: &[ConditionalClause],
    raw_sentences: &[&str],
) -> bool {
    for (cand_idx, cand_clause) in cand_clauses.iter().enumerate() {
        if !cand_assignments[cand_idx].is_empty() {
            continue;
        }
        if cand_clause.is_candidate_only_cue
            && is_authorized_candidate_only_clause(
                cand_clause,
                raw_candidate_only_clauses,
                raw_sentences,
                exact_tokens,
            )
        {
            continue;
        }
        let cand_pronouns: Vec<&str> = cand_clause
            .cond_raw_tokens
            .iter()
            .filter_map(|tok| normalized_participant_pronoun(tok.as_str()))
            .collect();
        if cand_clause.preceded_by_disjunction || cand_clause.preceded_by_conjunction {
            let required_coordinator = if cand_clause.preceded_by_disjunction {
                "or"
            } else {
                "and"
            };
            let authorized = (0..cand_clauses.len()).any(|matched_cand_idx| {
                let assigned_raw_indices = &cand_assignments[matched_cand_idx];
                if assigned_raw_indices.is_empty() {
                    return false;
                }
                let matched_sentence = cand_clauses[matched_cand_idx].sentence_index;
                if matched_sentence != cand_clause.sentence_index
                    && matched_sentence + 1 != cand_clause.sentence_index
                {
                    return false;
                }
                assigned_raw_indices.iter().any(|&raw_idx| {
                    let raw_clause = &raw_clauses[raw_idx];
                    if !raw_clause
                        .cond_raw_tokens
                        .iter()
                        .any(|t| t == required_coordinator)
                    {
                        return false;
                    }
                    if !split_sibling_action_matches(raw_clause, cand_clause, exact_tokens) {
                        return false;
                    }
                    let raw_pronouns: HashSet<&str> = raw_clause
                        .cond_raw_tokens
                        .iter()
                        .filter_map(|tok| normalized_participant_pronoun(tok.as_str()))
                        .collect();
                    if !cand_pronouns
                        .iter()
                        .all(|pron| raw_pronouns.contains(pron))
                    {
                        return false;
                    }
                    cand_clause.cond_substantive.iter().all(|cand_tok| {
                        raw_clause
                            .cond_substantive
                            .iter()
                            .any(|raw_tok| tokens_match_with_exact(cand_tok, raw_tok, exact_tokens))
                    })
                })
            });
            if !authorized {
                return true;
            }
            continue;
        }
        let has_matched_later_coordinated_partner =
            ((cand_idx + 1)..cand_clauses.len()).any(|other_idx| {
                !cand_assignments[other_idx].is_empty()
                    && cand_clauses[other_idx].sentence_index == cand_clause.sentence_index
                    && (cand_clauses[other_idx].preceded_by_disjunction
                        || cand_clauses[other_idx].preceded_by_conjunction)
            });
        if has_matched_later_coordinated_partner {
            return true;
        }
        let authorized_action_split = (0..cand_clauses.len()).any(|matched_cand_idx| {
            let assigned_raw_indices = &cand_assignments[matched_cand_idx];
            if assigned_raw_indices.is_empty()
                || cand_clauses[matched_cand_idx]
                    .sentence_index
                    .abs_diff(cand_clause.sentence_index)
                    > 1
            {
                return false;
            }
            assigned_raw_indices.iter().any(|&raw_idx| {
                is_compatible_conjunctive_action_split_partner(
                    &raw_clauses[raw_idx],
                    cand_clause,
                    exact_tokens,
                )
            })
        });
        if !authorized_action_split {
            return true;
        }
    }
    false
}

fn has_changed_clause_group_connectors(
    raw_clauses: &[ConditionalClause],
    cand_clauses: &[ConditionalClause],
    cand_assignments: &[Vec<usize>],
) -> bool {
    let mut raw_sentences: Vec<usize> = Vec::new();
    for clause in raw_clauses {
        if !raw_sentences.contains(&clause.sentence_index) {
            raw_sentences.push(clause.sentence_index);
        }
    }
    for raw_sent in raw_sentences {
        let raw_indices: Vec<usize> = raw_clauses
            .iter()
            .enumerate()
            .filter_map(|(idx, clause)| (clause.sentence_index == raw_sent).then_some(idx))
            .collect();
        let cand_indices: Vec<usize> = cand_assignments
            .iter()
            .enumerate()
            .filter_map(|(cand_idx, assigned)| {
                assigned
                    .iter()
                    .any(|raw_idx| raw_indices.contains(raw_idx))
                    .then_some(cand_idx)
            })
            .collect();
        if cand_indices.len() < 2 {
            continue;
        }
        let raw_disj = raw_indices
            .iter()
            .filter(|&&idx| raw_clauses[idx].preceded_by_disjunction)
            .count();
        let cand_disj = cand_indices
            .iter()
            .filter(|&&idx| cand_clauses[idx].preceded_by_disjunction)
            .count();
        let raw_conj = raw_indices
            .iter()
            .filter(|&&idx| raw_clauses[idx].preceded_by_conjunction)
            .count();
        let cand_conj = cand_indices
            .iter()
            .filter(|&&idx| cand_clauses[idx].preceded_by_conjunction)
            .count();
        let cand_sentence_count = cand_indices
            .iter()
            .map(|&idx| cand_clauses[idx].sentence_index)
            .collect::<HashSet<usize>>()
            .len();
        let has_restrictive_clause = raw_indices
            .iter()
            .any(|&idx| raw_clauses[idx].is_restrictive);
        if cand_disj != raw_disj {
            return true;
        }
        if raw_disj > 0 && cand_conj > raw_conj {
            return true;
        }
        if cand_sentence_count == 1 && cand_conj != raw_conj {
            return true;
        }
        if has_restrictive_clause && cand_indices.len() == raw_indices.len() && cand_conj < raw_conj
        {
            return true;
        }
    }
    false
}

fn can_assign_conditional_clauses(
    raw_index: usize,
    raw_clauses: &[ConditionalClause],
    cand_clauses: &[ConditionalClause],
    matching_cand_indices: &[Vec<usize>],
    exact_tokens: &HashSet<&str>,
    raw_candidate_only_clauses: &[ConditionalClause],
    raw_sentences: &[&str],
    cand_assignments: &mut [Vec<usize>],
    steps_remaining: &mut usize,
) -> bool {
    if raw_index == raw_clauses.len() {
        return !has_unauthorized_unmatched_candidate_clause(
            raw_clauses,
            cand_clauses,
            cand_assignments,
            exact_tokens,
            raw_candidate_only_clauses,
            raw_sentences,
        ) && !has_changed_clause_group_connectors(
            raw_clauses,
            cand_clauses,
            cand_assignments,
        );
    }
    if *steps_remaining == 0 {
        return false;
    }
    *steps_remaining -= 1;
    let current_raw = &raw_clauses[raw_index];
    for &cand_idx in &matching_cand_indices[raw_index] {
        let shares_all_existing = cand_assignments[cand_idx].iter().all(|&prev_raw_idx| {
            raw_clauses_share_condition(
                &raw_clauses[prev_raw_idx],
                current_raw,
                &cand_clauses[cand_idx],
                exact_tokens,
            )
        });
        if !shares_all_existing {
            continue;
        }
        cand_assignments[cand_idx].push(raw_index);
        if can_assign_conditional_clauses(
            raw_index + 1,
            raw_clauses,
            cand_clauses,
            matching_cand_indices,
            exact_tokens,
            raw_candidate_only_clauses,
            raw_sentences,
            cand_assignments,
            steps_remaining,
        ) {
            return true;
        }
        cand_assignments[cand_idx].pop();
    }
    false
}

fn starts_with_coordinator(seg: &[String]) -> bool {
    matches!(seg.first().map(String::as_str), Some("and" | "but" | "or" | "so"))
}

fn action_tokens_contain_interior(tokens: &[String], word: &str) -> bool {
    let start = usize::from(starts_with_coordinator(tokens));
    start < tokens.len() && tokens[start..].iter().any(|t| t == word)
}

fn nearest_non_conditional_action_index(
    seg_vecs: &[Vec<String>],
    non_cond_segments: &[usize],
    seg_idx: usize,
    pos: usize,
) -> Option<usize> {
    let is_leading = seg_idx == 0 || (pos > 0 && starts_with_coordinator(&seg_vecs[seg_idx]));
    let forward_non_coord = || {
        non_cond_segments
            .iter()
            .copied()
            .find(|&idx| idx > seg_idx && !starts_with_coordinator(&seg_vecs[idx]))
    };
    let backward = || {
        non_cond_segments
            .iter()
            .copied()
            .rfind(|&idx| idx < seg_idx)
    };
    if is_leading {
        forward_non_coord()
            .or_else(backward)
            .or_else(|| non_cond_segments.iter().copied().min_by_key(|&idx| idx.abs_diff(seg_idx)))
    } else {
        backward()
            .or_else(forward_non_coord)
            .or_else(|| non_cond_segments.iter().copied().min_by_key(|&idx| idx.abs_diff(seg_idx)))
    }
}

fn is_conditional_ill_lead_token(tok: &str) -> bool {
    matches!(
        tok,
        "and" | "or"
            | "but"
            | "then"
            | "if"
            | "when"
            | "once"
            | "unless"
            | "until"
            | "after"
            | "before"
            | "that"
            | "um"
            | "uh"
            | "erm"
            | "uhh"
            | "umm"
            | "hmm"
            | "well"
            | "okay"
            | "hey"
            | "yeah"
    )
}

fn is_conditional_ill_adjective_follower(tok: &str) -> bool {
    matches!(
        tok,
        "health" | "effect"
            | "effects"
            | "will"
            | "advised"
            | "equipped"
            | "suited"
            | "fated"
            | "conceived"
            | "tempered"
            | "mannered"
            | "gotten"
            | "timed"
            | "treated"
            | "treatment"
            | "humor"
            | "humour"
            | "feeling"
            | "feelings"
            | "and"
            | "or"
            | "but"
            | "if"
            | "when"
            | "once"
            | "unless"
            | "until"
            | "after"
            | "before"
    )
}

fn normalize_leading_stt_ill(mut tokens: Vec<String>) -> Vec<String> {
    let len = tokens.len();
    for idx in 0..len {
        if tokens[idx] != "ill" || idx + 1 >= len {
            continue;
        }
        let valid_lead = idx == 0 || is_conditional_ill_lead_token(tokens[idx - 1].as_str());
        if valid_lead && !is_conditional_ill_adjective_follower(tokens[idx + 1].as_str()) {
            tokens[idx] = "i'll".to_string();
        }
    }
    tokens
}

fn is_literal_no_wait(seg: &[String], tok_idx: usize) -> bool {
    if tok_idx > 0 && NO_WAIT_PRECEDING_NON_CUE.contains(&seg[tok_idx - 1].as_str()) {
        return true;
    }
    if tok_idx + 2 < seg.len() {
        let after_wait = seg[tok_idx + 2].as_str();
        if NO_WAIT_FOLLOWING_NOUNS.contains(&after_wait) {
            return true;
        }
        let has_inverted_question_subject = tok_idx + 3 < seg.len()
            && INVERTED_QUESTION_SUBJECT_PRONOUNS.contains(&seg[tok_idx + 3].as_str());
        if CLAUSE_PREDICATE_WORDS.contains(&after_wait) && !has_inverted_question_subject {
            return true;
        }
    }
    false
}

fn is_conditional_cue_start_word(tok: &str) -> bool {
    matches!(
        tok,
        "if" | "when"
            | "once"
            | "unless"
            | "until"
            | "before"
            | "after"
            | "except"
            | "only"
            | "pending"
            | "prior"
            | "subject"
            | "provided"
            | "assuming"
            | "contingent"
            | "in"
            | "as"
    )
}

fn segments_contain_conditional_cue(segments: &[Vec<String>]) -> bool {
    for seg in segments {
        let mut i = 0usize;
        while i < seg.len() {
            match parse_conditional_cue(seg, i, false) {
                CueScan::Cue(_, _, _, _) => return true,
                CueScan::Skip(skip_len) => i += skip_len,
                CueScan::None => i += 1,
            }
        }
    }
    false
}

fn trim_segments_after_self_correction(seg_vecs: Vec<Vec<String>>) -> Vec<Vec<String>> {
    let mut last_restart: Option<(usize, usize, usize, bool)> = None;
    for (seg_idx, seg) in seg_vecs.iter().enumerate() {
        for (tok_idx, tok) in seg.iter().enumerate() {
            if tok == "nevermind" {
                last_restart = Some((seg_idx, tok_idx, tok_idx + 1, true));
            } else if tok_idx + 1 < seg.len() {
                match (tok.as_str(), seg[tok_idx + 1].as_str()) {
                    ("scratch", "that") | ("never", "mind") => {
                        last_restart = Some((seg_idx, tok_idx, tok_idx + 2, true));
                    }
                    ("no", "wait") => {
                        if !is_literal_no_wait(seg, tok_idx) {
                            last_restart = Some((seg_idx, tok_idx, tok_idx + 2, false));
                        }
                    }
                    ("wait", "no") | ("i", "meant") | ("actually", "no") => {
                        last_restart = Some((seg_idx, tok_idx, tok_idx + 2, false));
                    }
                    _ => {}
                }
            }
        }
    }
    let Some((restart_seg_idx, cue_tok_idx, resume_tok_idx, is_full_restart)) = last_restart else {
        return seg_vecs;
    };
    let mut prefix_segments: Vec<Vec<String>> = Vec::new();
    if restart_seg_idx > 0 {
        prefix_segments.extend(seg_vecs[..restart_seg_idx].iter().cloned());
    }
    if cue_tok_idx > 0 {
        prefix_segments.push(seg_vecs[restart_seg_idx][..cue_tok_idx].to_vec());
    }
    let mut suffix_segments: Vec<Vec<String>> = Vec::new();
    if resume_tok_idx < seg_vecs[restart_seg_idx].len() {
        suffix_segments.push(seg_vecs[restart_seg_idx][resume_tok_idx..].to_vec());
    }
    if restart_seg_idx + 1 < seg_vecs.len() {
        suffix_segments.extend(seg_vecs[restart_seg_idx + 1..].iter().cloned());
    }
    let prefix_has_cond_cue = segments_contain_conditional_cue(&prefix_segments);
    let suffix_has_cond_cue = segments_contain_conditional_cue(&suffix_segments);
    let suffix_tokens: Vec<String> = suffix_segments
        .iter()
        .flat_map(|seg| seg.iter().cloned())
        .collect();
    let mut prefix_action_lead_tokens: Vec<&str> = Vec::new();
    for seg in &prefix_segments {
        let mut first_cue_pos = seg.len();
        let mut scan_idx = 0usize;
        while scan_idx < seg.len() {
            match parse_conditional_cue(seg, scan_idx, false) {
                CueScan::Cue(_, _, _, _) => {
                    first_cue_pos = scan_idx;
                    break;
                }
                CueScan::Skip(skip_len) => scan_idx += skip_len,
                CueScan::None => scan_idx += 1,
            }
        }
        if let Some(lead_tok) = seg[..first_cue_pos]
            .iter()
            .find(|tok| is_substantive_content_token(tok.as_str()))
        {
            prefix_action_lead_tokens.push(lead_tok.as_str());
        }
    }
    let first_suffix_substantive = suffix_tokens
        .iter()
        .find(|tok| is_substantive_content_token(tok.as_str()));
    let restarts_prefix_action = first_suffix_substantive.is_some_and(|first_suffix| {
        prefix_action_lead_tokens
            .iter()
            .any(|lead_tok| tokens_match_loosely(lead_tok, first_suffix.as_str()))
    });
    let suffix_overrides_to_unconditional = suffix_tokens.iter().any(|tok| {
        matches!(
            tok.as_str(),
            "now"
                | "immediately"
                | "anyway"
                | "regardless"
                | "cancel"
                | "skip"
                | "forget"
                | "abort"
        )
    });
    let suffix_replaces_action = restarts_prefix_action && suffix_overrides_to_unconditional;
    if is_full_restart || !prefix_has_cond_cue || suffix_has_cond_cue || suffix_replaces_action {
        return suffix_segments;
    }
    if let Some(last_seg) = prefix_segments.last_mut() {
        if !suffix_tokens.is_empty() {
            if !segments_contain_conditional_cue(std::slice::from_ref(last_seg)) {
                if last_seg.len() >= 2
                    && last_seg.last().is_some_and(|tail| {
                        (is_substantive_content_token(tail.as_str())
                            || is_numeric_content_token(tail.as_str()))
                            && !is_conditional_cue_start_word(tail.as_str())
                    })
                {
                    last_seg.pop();
                }
                last_seg.extend(suffix_tokens);
            } else {
                let mut last_cue_end_idx = 0usize;
                let mut scan_idx = 0usize;
                while scan_idx < last_seg.len() {
                    match parse_conditional_cue(last_seg, scan_idx, false) {
                        CueScan::Cue(cue_len, _, _, _) => {
                            last_cue_end_idx = scan_idx + cue_len;
                            scan_idx += cue_len;
                        }
                        CueScan::Skip(skip_len) => scan_idx += skip_len,
                        CueScan::None => scan_idx += 1,
                    }
                }
                if last_cue_end_idx < last_seg.len() {
                    let cond_tail_count = last_seg.len() - last_cue_end_idx;
                    let tail = last_seg[last_seg.len() - 1].clone();
                    if !is_trailing_condition_predicate_token(tail.as_str()) {
                        if is_substantive_content_token(tail.as_str())
                            || is_numeric_content_token(tail.as_str())
                        {
                            last_seg.pop();
                        }
                        last_seg.extend(suffix_tokens);
                    } else if cond_tail_count >= 2
                        && suffix_tokens.last().is_some_and(|s| s == &tail)
                    {
                        let drop_count = cond_tail_count.min(suffix_tokens.len());
                        let new_len = last_seg.len() - drop_count;
                        last_seg.truncate(new_len);
                        last_seg.extend(suffix_tokens);
                    }
                }
            }
        }
    }
    prefix_segments
}

fn followed_by_space_and_numeric_or_currency(chars: &[char], start: usize) -> bool {
    let mut j = start;
    while j < chars.len() && chars[j] == ' ' {
        j += 1;
    }
    chars
        .get(j)
        .is_some_and(|next_ch| next_ch.is_ascii_digit() || matches!(next_ch, '$' | '€' | '£'))
}

fn expand_conditional_unit_symbols(text: &str) -> String {
    let chars: Vec<char> = text.chars().collect();
    let mut out = String::with_capacity(text.len());
    let mut idx = 0usize;
    while idx < chars.len() {
        let ch = chars[idx];
        let prev_is_digit = idx > 0 && chars[idx - 1].is_ascii_digit();
        let next_is_digit = idx + 1 < chars.len() && chars[idx + 1].is_ascii_digit();
        if ch == '>'
            && idx + 1 < chars.len()
            && chars[idx + 1] == '='
            && followed_by_space_and_numeric_or_currency(&chars, idx + 2)
        {
            out.push_str(" ge ");
            idx += 2;
        } else if ch == '<'
            && idx + 1 < chars.len()
            && chars[idx + 1] == '='
            && followed_by_space_and_numeric_or_currency(&chars, idx + 2)
        {
            out.push_str(" le ");
            idx += 2;
        } else if ch == '≥' && followed_by_space_and_numeric_or_currency(&chars, idx + 1) {
            out.push_str(" ge ");
            idx += 1;
        } else if ch == '≤' && followed_by_space_and_numeric_or_currency(&chars, idx + 1) {
            out.push_str(" le ");
            idx += 1;
        } else if ch == '>'
            && (idx == 0 || (chars[idx - 1] != '-' && chars[idx - 1] != '='))
            && followed_by_space_and_numeric_or_currency(&chars, idx + 1)
        {
            out.push_str(" gt ");
            idx += 1;
        } else if ch == '<' && followed_by_space_and_numeric_or_currency(&chars, idx + 1) {
            out.push_str(" lt ");
            idx += 1;
        } else if ch == '$' && (prev_is_digit || next_is_digit) {
            out.push_str(" usd ");
            idx += 1;
        } else if ch == '€' && (prev_is_digit || next_is_digit) {
            out.push_str(" eur ");
            idx += 1;
        } else if ch == '£' && (prev_is_digit || next_is_digit) {
            out.push_str(" gbp ");
            idx += 1;
        } else if ch == '%' && prev_is_digit {
            out.push_str(" percent ");
            idx += 1;
        } else {
            out.push(ch);
            idx += 1;
        }
    }
    out
}

fn canonical_conditional_currency_word(tok: String) -> String {
    match tok.as_str() {
        "dollar" | "dollars" => "usd".to_string(),
        "euro" | "euros" => "eur".to_string(),
        "pound" | "pounds" => "gbp".to_string(),
        _ => tok,
    }
}

fn strip_numeric_grouping_commas(text: &str) -> String {
    let chars: Vec<char> = text.chars().collect();
    let mut out = String::with_capacity(text.len());
    for (idx, &ch) in chars.iter().enumerate() {
        let is_grouping_comma = ch == ','
            && idx > 0
            && chars[idx - 1].is_ascii_digit()
            && idx + 3 < chars.len()
            && chars[idx + 1].is_ascii_digit()
            && chars[idx + 2].is_ascii_digit()
            && chars[idx + 3].is_ascii_digit()
            && (idx + 4 == chars.len() || !chars[idx + 4].is_ascii_digit());
        if !is_grouping_comma {
            out.push(ch);
        }
    }
    out
}

fn tokenize_conditional_words(text: &str) -> Vec<String> {
    let normalized = strip_numeric_grouping_commas(text);
    let expanded = expand_conditional_unit_symbols(&normalized);
    tokenize_negation_words(&expanded)
        .into_iter()
        .map(canonical_conditional_currency_word)
        .collect()
}

fn extract_conditional_clauses(text: &str, is_candidate: bool) -> Vec<ConditionalClause> {
    let mut clauses = Vec::new();
    for (sentence_index, sentence) in split_sentences(text).into_iter().enumerate() {
        let normalized_sentence = strip_numeric_grouping_commas(sentence);
        let mut seg_vecs: Vec<Vec<String>> = normalized_sentence
            .split([',', ':', '\u{2014}', '\u{2013}'])
            .map(tokenize_conditional_words)
            .map(normalize_leading_stt_ill)
            .filter(|v| !v.is_empty())
            .collect();
        if !is_candidate {
            seg_vecs = trim_segments_after_self_correction(seg_vecs);
        }
        if seg_vecs.is_empty() {
            continue;
        }
        let mut seg_cues: Vec<Vec<(usize, usize, ConditionalSense, bool, bool)>> =
            Vec::with_capacity(seg_vecs.len());
        let mut non_cond_segments: Vec<usize> = Vec::new();
        for (seg_idx, seg_tokens) in seg_vecs.iter().enumerate() {
            let mut cues = Vec::new();
            let mut i = 0usize;
            while i < seg_tokens.len() {
                match parse_conditional_cue(seg_tokens, i, is_candidate) {
                    CueScan::Cue(cue_len, sense, is_restrictive, is_candidate_only) => {
                        cues.push((i, cue_len, sense, is_restrictive, is_candidate_only));
                        i += cue_len;
                    }
                    CueScan::Skip(skip_len) => {
                        i += skip_len;
                    }
                    CueScan::None => {
                        i += 1;
                    }
                }
            }
            if cues.is_empty() {
                non_cond_segments.push(seg_idx);
            }
            seg_cues.push(cues);
        }

        let mut inherited_action: Vec<String> = Vec::new();
        let mut inherited_action_raw: Vec<String> = Vec::new();

        for (seg_idx, cues) in seg_cues.iter().enumerate() {
            if cues.is_empty() {
                continue;
            }
            let seg_tokens = &seg_vecs[seg_idx];
            let mut chain_action_start = 0usize;
            let mut chain_action_end = cues[0].0;
            for (k, &(pos, cue_len, sense, is_restrictive, is_candidate_only)) in
                cues.iter().enumerate()
            {
                let cond_start = pos + cue_len;
                let (cond_end, next_chain) = if let Some(&(next_pos, _, _, _, _)) = cues.get(k + 1) {
                    let split_conj = (cond_start..next_pos).rfind(|&conj_idx| {
                        matches!(seg_tokens[conj_idx].as_str(), "and" | "but")
                            && (seg_tokens[cond_start..conj_idx]
                                .iter()
                                .any(|tok| is_substantive_content_token(tok))
                                || ((is_restrictive || is_candidate)
                                    && !fallback_conditional_tokens(&seg_tokens[cond_start..conj_idx])
                                        .is_empty()))
                            && seg_tokens[conj_idx + 1..next_pos]
                                .iter()
                                .any(|tok| is_substantive_content_token(tok))
                    });
                    if let Some(conj_idx) = split_conj {
                        (conj_idx, Some((conj_idx + 1, next_pos)))
                    } else {
                        (next_pos, None)
                    }
                } else {
                    (seg_tokens.len(), None)
                };

                let mut cond_substantive = substantive_tokens(&seg_tokens[cond_start..cond_end]);
                let mut local_action =
                    substantive_tokens(&seg_tokens[chain_action_start..chain_action_end]);
                let mut local_action_raw_tokens =
                    seg_tokens[chain_action_start..chain_action_end].to_vec();
                let mut absorbed_seg_indices: Vec<usize> = Vec::new();
                if k + 1 == cues.len() {
                    let mut next_idx = seg_idx + 1;
                    while next_idx < seg_vecs.len() && seg_cues[next_idx].is_empty() {
                        if seg_vecs[next_idx].first().map(String::as_str) == Some("or") {
                            cond_substantive.extend(substantive_tokens(&seg_vecs[next_idx]));
                            absorbed_seg_indices.push(next_idx);
                            next_idx += 1;
                        } else if seg_vecs[next_idx].first().map(String::as_str) == Some("and")
                            && (is_restrictive || is_candidate)
                            && cond_substantive.last().is_some_and(|cond_predicate| {
                                (cond_substantive.len() >= 2
                                    || seg_tokens[cond_start..cond_end]
                                        .iter()
                                        .any(|tok| normalized_participant_pronoun(tok.as_str()).is_some()))
                                    && substantive_tokens(&seg_vecs[next_idx])
                                        .iter()
                                        .any(|tok| tokens_match_loosely(cond_predicate, tok))
                            })
                        {
                            cond_substantive.extend(substantive_tokens(&seg_vecs[next_idx]));
                            absorbed_seg_indices.push(next_idx);
                            next_idx += 1;
                        } else if !local_action.is_empty()
                            && !starts_with_coordinator(&seg_vecs[next_idx])
                        {
                            let mut scan_idx = next_idx + 1;
                            while scan_idx < seg_vecs.len()
                                && seg_cues[scan_idx].is_empty()
                                && !starts_with_coordinator(&seg_vecs[scan_idx])
                            {
                                scan_idx += 1;
                            }
                            if scan_idx < seg_vecs.len()
                                && seg_cues[scan_idx].is_empty()
                                && matches!(
                                    seg_vecs[scan_idx].first().map(String::as_str),
                                    Some("and" | "or")
                                )
                            {
                                for abs_idx in next_idx..=scan_idx {
                                    cond_substantive
                                        .extend(substantive_tokens(&seg_vecs[abs_idx]));
                                    absorbed_seg_indices.push(abs_idx);
                                }
                                next_idx = scan_idx + 1;
                            } else {
                                break;
                            }
                        } else {
                            break;
                        }
                    }
                }
                let mut cond_raw_tokens = seg_tokens[cond_start..cond_end].to_vec();
                let mut raw_slices: Vec<&[String]> = vec![&seg_tokens[cond_start..cond_end]];
                for &abs_idx in &absorbed_seg_indices {
                    cond_raw_tokens.extend(seg_vecs[abs_idx].iter().cloned());
                    raw_slices.push(seg_vecs[abs_idx].as_slice());
                }
                let preceded_by_disjunction = if k == 0 {
                    seg_tokens.first().map(String::as_str) == Some("or")
                        || (pos > 0 && seg_tokens[pos - 1] == "or")
                } else {
                    let prev_end = cues[k - 1].0 + cues[k - 1].1;
                    (pos > 0 && seg_tokens[pos - 1] == "or")
                        || (pos >= 2 && pos - 2 >= prev_end && seg_tokens[pos - 2] == "or")
                };
                let preceded_by_conjunction = if k == 0 {
                    seg_tokens.first().map(String::as_str) == Some("and")
                        || (pos > 0 && seg_tokens[pos - 1] == "and")
                } else {
                    let prev_end = cues[k - 1].0 + cues[k - 1].1;
                    (pos > 0 && seg_tokens[pos - 1] == "and")
                        || (pos >= 2 && pos - 2 >= prev_end && seg_tokens[pos - 2] == "and")
                };
                let coordinated_cond_groups =
                    if cond_raw_tokens.iter().any(|tok| tok == "and" || tok == "or") {
                        extract_coordinated_cond_groups(&raw_slices)
                    } else {
                        Vec::new()
                    };
                let mut used_restrictive_fallback = false;
                if cond_substantive.is_empty() && (is_restrictive || is_candidate) {
                    cond_substantive =
                        fallback_conditional_tokens(&seg_tokens[cond_start..cond_end]);
                    for &abs_idx in &absorbed_seg_indices {
                        cond_substantive.extend(fallback_conditional_tokens(&seg_vecs[abs_idx]));
                    }
                    used_restrictive_fallback = !cond_substantive.is_empty();
                }
                if !cond_substantive.is_empty() {
                    let mut used_inherited_action = false;
                    if local_action.is_empty() {
                        let available_non_cond: Vec<usize> = non_cond_segments
                            .iter()
                            .copied()
                            .filter(|idx| !absorbed_seg_indices.contains(idx))
                            .collect();
                        if let Some(target_idx) = nearest_non_conditional_action_index(
                            &seg_vecs,
                            &available_non_cond,
                            seg_idx,
                            pos,
                        ) {
                            local_action = substantive_tokens(&seg_vecs[target_idx]);
                            local_action_raw_tokens.extend(seg_vecs[target_idx].iter().cloned());
                        } else if (preceded_by_disjunction || preceded_by_conjunction)
                            && (local_action_raw_tokens.is_empty()
                                || starts_with_coordinator(&local_action_raw_tokens))
                            && !inherited_action_raw.is_empty()
                        {
                            local_action = inherited_action.clone();
                            local_action_raw_tokens.extend(inherited_action_raw.iter().cloned());
                            used_inherited_action = true;
                        }
                    }
                    if !used_inherited_action
                        && (!local_action.is_empty()
                            || (!local_action_raw_tokens.is_empty()
                                && !starts_with_coordinator(&local_action_raw_tokens)))
                    {
                        inherited_action = local_action.clone();
                        inherited_action_raw = local_action_raw_tokens.clone();
                    }
                    let mut other_in_sentence = Vec::new();
                    for (other_seg_idx, other_seg) in seg_vecs.iter().enumerate() {
                        if other_seg_idx != seg_idx {
                            if !absorbed_seg_indices.contains(&other_seg_idx) {
                                other_in_sentence.extend(substantive_tokens(other_seg));
                            }
                        } else {
                            other_in_sentence.extend(substantive_tokens(&other_seg[..pos]));
                            if cond_end < other_seg.len() {
                                other_in_sentence
                                    .extend(substantive_tokens(&other_seg[cond_end..]));
                            }
                        }
                    }
                    clauses.push(ConditionalClause {
                        sentence_index,
                        sense,
                        is_restrictive,
                        is_candidate_only_cue: is_candidate_only,
                        cue_token: seg_tokens[pos].clone(),
                        preceded_by_disjunction,
                        preceded_by_conjunction,
                        action_substantive: local_action,
                        action_raw_tokens: local_action_raw_tokens,
                        cond_substantive,
                        cond_raw_tokens,
                        coordinated_cond_groups,
                        other_in_sentence,
                        used_restrictive_fallback,
                    });
                }

                if let Some((next_start, next_end)) = next_chain {
                    chain_action_start = next_start;
                    chain_action_end = next_end;
                }
            }
        }
    }
    clauses
}

fn drops_excessive_content_in_aggressive_polish(
    raw: &str,
    cand: &str,
    raw_word_count: usize,
    cand_word_count: usize,
) -> bool {
    if raw_word_count < 4 || cand_word_count * 100 >= raw_word_count * 35 {
        return false;
    }
    let all_sentences = split_sentences(raw);
    let non_correction: Vec<&str> = all_sentences
        .iter()
        .copied()
        .filter(|s| !has_explicit_self_correction_cue(s))
        .collect();
    if non_correction.is_empty() {
        return false;
    }
    if non_correction.len() == all_sentences.len() && raw_word_count < 12 {
        return true;
    }
    let mut seen = HashSet::new();
    let mut raw_content: Vec<String> = Vec::new();
    for sentence in &non_correction {
        for tok in tokenize_negation_words(sentence) {
            if is_substantive_content_token(&tok) && seen.insert(tok.clone()) {
                raw_content.push(tok);
            }
        }
    }
    if raw_content.is_empty() {
        return non_correction
            .iter()
            .any(|s| s.split_whitespace().count() >= 4);
    }
    let cand_tokens = tokenize_negation_words(cand);
    let covered = raw_content
        .iter()
        .filter(|raw_tok| {
            cand_tokens
                .iter()
                .any(|cand_tok| tokens_match_loosely(raw_tok, cand_tok))
        })
        .count();
    covered * 100 < raw_content.len() * 60
}

fn drops_conditional_clause(raw: &str, cand: &str) -> bool {
    let raw_all_tokens = tokenize_conditional_words(raw);
    let raw_clauses = extract_conditional_clauses(raw, false);
    if raw_clauses.is_empty() {
        let cand_clauses = extract_conditional_clauses(cand, true);
        let has_cand_only = cand_clauses.iter().any(|c| c.is_candidate_only_cue);
        let raw_sentences: Vec<&str> = if has_cand_only {
            split_sentences(raw)
        } else {
            Vec::new()
        };
        let raw_candidate_only_clauses: Vec<ConditionalClause> = if has_cand_only {
            extract_conditional_clauses(raw, true)
                .into_iter()
                .filter(|c| c.is_candidate_only_cue)
                .collect()
        } else {
            Vec::new()
        };
        let empty_exact: HashSet<&str> = HashSet::new();
        return cand_clauses.iter().any(|cand_clause| {
            if cand_clause.is_candidate_only_cue {
                return !is_authorized_candidate_only_clause(
                    cand_clause,
                    &raw_candidate_only_clauses,
                    &raw_sentences,
                    &empty_exact,
                );
            }
            cand_clause.is_restrictive
                || cand_clause.cond_substantive.iter().any(|cand_tok| {
                    !raw_all_tokens
                        .iter()
                        .any(|raw_tok| tokens_match_loosely(cand_tok, raw_tok))
                })
        });
    }
    let cand_clauses = extract_conditional_clauses(cand, true);
    let cand_all_tokens = tokenize_conditional_words(cand);
    let has_cand_only = cand_clauses.iter().any(|c| c.is_candidate_only_cue);
    let raw_sentences: Vec<&str> = if has_cand_only {
        split_sentences(raw)
    } else {
        Vec::new()
    };
    let raw_candidate_only_clauses: Vec<ConditionalClause> = if has_cand_only {
        extract_conditional_clauses(raw, true)
            .into_iter()
            .filter(|c| c.is_candidate_only_cue)
            .collect()
    } else {
        Vec::new()
    };

    let mut raw_vocab: Vec<&str> = Vec::new();
    let mut seen_vocab: HashSet<&str> = HashSet::new();
    for tok in &raw_all_tokens {
        if is_substantive_content_token(tok) && seen_vocab.insert(tok.as_str()) {
            raw_vocab.push(tok.as_str());
        }
    }
    for clause in &raw_clauses {
        for tok in clause
            .cond_substantive
            .iter()
            .chain(clause.action_substantive.iter())
            .chain(clause.other_in_sentence.iter())
        {
            if seen_vocab.insert(tok.as_str()) {
                raw_vocab.push(tok.as_str());
            }
        }
    }
    let mut exact_tokens: HashSet<&str> = HashSet::new();
    if raw_vocab.len() > 1 {
        for i in 0..(raw_vocab.len() - 1) {
            for j in (i + 1)..raw_vocab.len() {
                if tokens_match_loosely(raw_vocab[i], raw_vocab[j]) {
                    exact_tokens.insert(raw_vocab[i]);
                    exact_tokens.insert(raw_vocab[j]);
                }
            }
        }
    }

    let mut matching_cand_indices: Vec<Vec<usize>> = Vec::with_capacity(raw_clauses.len());

    for (raw_idx, raw_clause) in raw_clauses.iter().enumerate() {
        let distinctive_cond: Vec<&str> = raw_clause
            .cond_substantive
            .iter()
            .map(String::as_str)
            .filter(|cond_tok| {
                !raw_clause
                    .other_in_sentence
                    .iter()
                    .any(|other_tok| tokens_match_with_exact(cond_tok, other_tok, &exact_tokens))
            })
            .collect();

        let other_raw_conds: Vec<&str> = raw_clauses
            .iter()
            .enumerate()
            .filter(|(idx, _)| *idx != raw_idx)
            .flat_map(|(_, c)| c.cond_substantive.iter().map(String::as_str))
            .collect();

        let competing_cond: Vec<&str> = distinctive_cond
            .iter()
            .copied()
            .filter(|cond_tok| {
                !other_raw_conds
                    .iter()
                    .any(|other_tok| tokens_match_with_exact(cond_tok, other_tok, &exact_tokens))
            })
            .collect();

        let required_cond: &[&str] = if !competing_cond.is_empty() {
            &competing_cond
        } else {
            &distinctive_cond
        };
        let shared_cond_tokens: Vec<&str> = raw_clause
            .cond_substantive
            .iter()
            .map(String::as_str)
            .filter(|tok| {
                other_raw_conds
                    .iter()
                    .any(|other_tok| tokens_match_with_exact(tok, other_tok, &exact_tokens))
                    && !raw_clause
                        .action_substantive
                        .iter()
                        .any(|act_tok| tokens_match_with_exact(tok, act_tok, &exact_tokens))
            })
            .collect();
        let raw_sentence_clause_count = raw_clauses
            .iter()
            .filter(|clause| clause.sentence_index == raw_clause.sentence_index)
            .count();

        let other_raw_actions: Vec<&str> = raw_clauses
            .iter()
            .enumerate()
            .filter(|(idx, _)| *idx != raw_idx)
            .flat_map(|(_, c)| c.action_substantive.iter().map(String::as_str))
            .collect();

        let competing_other_cond_tokens: Vec<&str> = other_raw_conds
            .iter()
            .copied()
            .filter(|tok| {
                !raw_clause
                    .cond_substantive
                    .iter()
                    .any(|cond_tok| tokens_match_with_exact(tok, cond_tok, &exact_tokens))
                    && !raw_clause
                        .action_substantive
                        .iter()
                        .any(|own_tok| tokens_match_with_exact(tok, own_tok, &exact_tokens))
            })
            .collect();

        let competing_other_clause_tokens: Vec<&str> = other_raw_conds
            .iter()
            .copied()
            .chain(other_raw_actions.iter().copied())
            .filter(|tok| {
                !raw_clause
                    .action_substantive
                    .iter()
                    .any(|own_tok| tokens_match_with_exact(tok, own_tok, &exact_tokens))
                    && !raw_clause
                        .cond_substantive
                        .iter()
                        .any(|cond_tok| tokens_match_with_exact(tok, cond_tok, &exact_tokens))
            })
            .collect();

        let non_other_actions: Vec<&str> = raw_clause
            .action_substantive
            .iter()
            .map(String::as_str)
            .filter(|act_tok| {
                !other_raw_actions
                    .iter()
                    .any(|other_tok| tokens_match_with_exact(act_tok, other_tok, &exact_tokens))
            })
            .collect();

        let non_cond_actions: Vec<&str> = non_other_actions
            .iter()
            .copied()
            .filter(|act_tok| {
                !raw_clause
                    .cond_substantive
                    .iter()
                    .any(|cond_tok| tokens_match_with_exact(act_tok, cond_tok, &exact_tokens))
            })
            .collect();

        let action_targets: &[&str] = if !non_cond_actions.is_empty() {
            &non_cond_actions
        } else {
            &non_other_actions
        };
        let fallback_actions: Vec<&str>;
        let required_actions: &[&str] = if !action_targets.is_empty() {
            action_targets
        } else {
            fallback_actions = raw_clause
                .action_substantive
                .iter()
                .map(String::as_str)
                .collect();
            &fallback_actions
        };

        let allowed_raw_pronouns: Vec<&str> = raw_clause
            .cond_raw_tokens
            .iter()
            .filter_map(|tok| normalized_participant_pronoun(tok.as_str()))
            .collect();
        let required_raw_pronouns: Vec<&str> = if raw_clause.used_restrictive_fallback {
            allowed_raw_pronouns.clone()
        } else {
            allowed_raw_pronouns
                .iter()
                .copied()
                .filter(|tok| is_personal_subject_pronoun(tok))
                .collect()
        };
        let raw_action_unsegmented = raw_clause.action_raw_tokens.is_empty();
        let raw_sentence_has_disjunction = raw_clauses.iter().any(|c| {
            c.sentence_index == raw_clause.sentence_index
                && (c.preceded_by_disjunction || c.cond_raw_tokens.iter().any(|t| t == "or"))
        });

        let mut matches_for_raw: Vec<usize> = Vec::new();
        for (cand_idx, cand_clause) in cand_clauses.iter().enumerate() {
            if !conditional_senses_compatible(raw_clause.sense, cand_clause.sense) {
                continue;
            }
            if swaps_conditional_conjunction(raw_clause, cand_clause) {
                continue;
            }
            if !raw_action_unsegmented {
                let raw_action_has_or = action_tokens_contain_interior(&raw_clause.action_raw_tokens, "or");
                let cand_action_has_or = action_tokens_contain_interior(&cand_clause.action_raw_tokens, "or");
                if raw_action_has_or && !cand_action_has_or {
                    let has_disjunctive_split = cand_clauses.iter().any(|other_cand| {
                        other_cand.preceded_by_disjunction
                            && (other_cand.sentence_index == cand_clause.sentence_index
                                || other_cand.sentence_index == cand_clause.sentence_index + 1)
                    });
                    if !has_disjunctive_split {
                        continue;
                    }
                } else if !raw_action_has_or && cand_action_has_or {
                    continue;
                }
            }
            let action_split_partners: Vec<&ConditionalClause> = if !raw_action_unsegmented
                && action_tokens_contain_interior(&raw_clause.action_raw_tokens, "and")
                && !action_tokens_contain_interior(&raw_clause.action_raw_tokens, "or")
                && !cand_clause.action_substantive.is_empty()
                && cand_clause.action_substantive.iter().all(|act_tok| {
                    raw_clause
                        .action_substantive
                        .iter()
                        .any(|raw_tok| tokens_match_with_exact(act_tok, raw_tok, &exact_tokens))
                }) {
                cand_clauses
                    .iter()
                    .enumerate()
                    .filter(|&(other_idx, other_cand)| {
                        other_idx != cand_idx
                            && other_cand
                                .sentence_index
                                .abs_diff(cand_clause.sentence_index)
                                <= 1
                            && is_compatible_conjunctive_action_split_partner(
                                raw_clause,
                                other_cand,
                                &exact_tokens,
                            )
                    })
                    .map(|(_, other_cand)| other_cand)
                    .collect()
            } else {
                Vec::new()
            };
            let cand_action_substantive_pool: Vec<&str> = if action_split_partners.is_empty() {
                cand_clause
                    .action_substantive
                    .iter()
                    .map(String::as_str)
                    .collect()
            } else {
                cand_clause
                    .action_substantive
                    .iter()
                    .chain(
                        action_split_partners
                            .iter()
                            .flat_map(|p| p.action_substantive.iter()),
                    )
                    .map(String::as_str)
                    .collect()
            };
            let cand_action_raw_pool: Vec<String> = if action_split_partners.is_empty() {
                cand_clause.action_raw_tokens.clone()
            } else {
                cand_clause
                    .action_raw_tokens
                    .iter()
                    .chain(
                        action_split_partners
                            .iter()
                            .flat_map(|p| p.action_raw_tokens.iter()),
                    )
                    .cloned()
                    .collect()
            };
            let introduced_clause_disjunction = cand_clause.preceded_by_disjunction
                && !raw_clause.preceded_by_disjunction
                && (raw_clause.preceded_by_conjunction || !raw_sentence_has_disjunction);
            let weakened_clause_disjunction_to_conjunction =
                raw_clause.preceded_by_disjunction && cand_clause.preceded_by_conjunction;
            if introduced_clause_disjunction || weakened_clause_disjunction_to_conjunction {
                continue;
            }
            if !cand_clause.action_substantive.is_empty() && !other_raw_conds.is_empty() {
                let pulls_competing_other_cond = cand_clause.cond_substantive.iter().any(|cand_tok| {
                    competing_other_cond_tokens
                        .iter()
                        .any(|comp_tok| tokens_match_with_exact(cand_tok, comp_tok, &exact_tokens))
                });
                if pulls_competing_other_cond {
                    continue;
                }
            }
            let cond_allows_repeated_noun_third_person = raw_clause.cond_substantive.iter().any(|raw_tok| {
                raw_clause
                    .other_in_sentence
                    .iter()
                    .any(|other_tok| tokens_match_with_exact(raw_tok, other_tok, &exact_tokens))
                    && !cand_clause
                        .cond_substantive
                        .iter()
                        .any(|cand_tok| tokens_match_with_exact(raw_tok, cand_tok, &exact_tokens))
            });
            let added_condition_pronoun = has_unauthorized_added_participant_pronoun(
                &allowed_raw_pronouns,
                &cand_clause.cond_raw_tokens,
                cond_allows_repeated_noun_third_person,
            );
            let mut allowed_action_pronouns: Vec<&str> = if raw_action_unsegmented {
                allowed_raw_pronouns.clone()
            } else {
                raw_clause
                    .action_raw_tokens
                    .iter()
                    .filter_map(|tok| normalized_participant_pronoun(tok.as_str()))
                    .collect()
            };
            if !raw_action_unsegmented
                && allows_leading_first_person_restoration(raw_clause, cand_clause)
            {
                allowed_action_pronouns.push("i");
            }
            let action_allows_repeated_noun_third_person = if raw_action_unsegmented {
                cond_allows_repeated_noun_third_person
            } else {
                raw_clause.action_substantive.iter().any(|raw_tok| {
                    raw_clause
                        .cond_substantive
                        .iter()
                        .any(|cond_tok| tokens_match_with_exact(raw_tok, cond_tok, &exact_tokens))
                        && !cand_clause
                            .action_substantive
                            .iter()
                            .any(|cand_tok| tokens_match_with_exact(raw_tok, cand_tok, &exact_tokens))
                })
            };
            let added_action_pronoun = has_unauthorized_added_participant_pronoun(
                &allowed_action_pronouns,
                &cand_clause.action_raw_tokens,
                action_allows_repeated_noun_third_person,
            );
            let added_trailing_disjunction =
                raw_clause.cond_raw_tokens.last().map(String::as_str) != Some("or")
                    && cand_clause.cond_raw_tokens.last().map(String::as_str) == Some("or");
            if added_condition_pronoun || added_action_pronoun || added_trailing_disjunction {
                continue;
            }
            let dropped_action_subject = if !raw_action_unsegmented {
                let preserved_slice = action_tokens_for_subject_preservation(
                    &raw_clause.action_raw_tokens,
                    &cand_clause.action_raw_tokens,
                );
                let required_action_subjects = action_subject_pronouns(preserved_slice);
                let raw_action_subjects_all = action_subject_pronouns(&raw_clause.action_raw_tokens);
                let cand_action_pool = if cand_action_raw_pool.is_empty() {
                    &cand_clause.cond_raw_tokens
                } else {
                    &cand_action_raw_pool
                };
                let cand_action_subject_set: HashSet<&str> =
                    action_subject_pronouns(cand_action_pool)
                        .into_iter()
                        .collect();
                let promoted_object_you = cand_action_subject_set.contains("you")
                    && !raw_action_subjects_all.contains(&"you");
                !required_action_subjects
                    .iter()
                    .all(|subj| cand_action_subject_set.contains(subj))
                    || promoted_object_you
            } else {
                let raw_subjects = action_subject_pronouns(&raw_clause.cond_raw_tokens);
                let combined_cand_raw: Vec<String> = cand_clause
                    .cond_raw_tokens
                    .iter()
                    .chain(cand_clause.action_raw_tokens.iter())
                    .cloned()
                    .collect();
                let cand_subjects = action_subject_pronouns(&combined_cand_raw);
                raw_subjects.iter().any(|&subj| {
                    let raw_count = raw_subjects.iter().filter(|&&s| s == subj).count();
                    let cand_count = cand_subjects.iter().filter(|&&s| s == subj).count();
                    cand_count < raw_count
                })
            };
            if dropped_action_subject {
                continue;
            }
            if !required_raw_pronouns.is_empty() {
                let cand_normalized_pronouns: HashSet<&str> = if raw_action_unsegmented {
                    cand_clause
                        .cond_raw_tokens
                        .iter()
                        .chain(cand_clause.action_raw_tokens.iter())
                        .filter_map(|tok| normalized_participant_pronoun(tok.as_str()))
                        .collect()
                } else {
                    cand_clause
                        .cond_raw_tokens
                        .iter()
                        .filter_map(|tok| normalized_participant_pronoun(tok.as_str()))
                        .collect()
                };
                let preserved_required_pronouns = !(raw_clause.used_restrictive_fallback
                    || raw_clause.is_restrictive)
                    || required_raw_pronouns
                        .iter()
                        .all(|&pron| cand_normalized_pronouns.contains(pron));
                if !preserved_required_pronouns {
                    continue;
                }
            }
            let (sibling_cond_substantive, sibling_cond_raw_tokens): (Vec<&str>, Vec<String>) =
                if raw_sentence_clause_count == 1 {
                    let raw_has_and = raw_clause.cond_raw_tokens.iter().any(|t| t == "and");
                    let raw_has_or = raw_clause.cond_raw_tokens.iter().any(|t| t == "or");
                    let matched_siblings: Vec<&ConditionalClause> = cand_clauses
                        .iter()
                        .enumerate()
                        .filter(|&(other_idx, other_cand)| {
                            other_idx != cand_idx
                                && other_cand.sentence_index == cand_clause.sentence_index
                                && conditional_senses_compatible(raw_clause.sense, other_cand.sense)
                                && ((other_cand.preceded_by_conjunction && raw_has_and)
                                    || (other_cand.preceded_by_disjunction && raw_has_or))
                                && split_sibling_action_matches(
                                    raw_clause,
                                    other_cand,
                                    &exact_tokens,
                                )
                        })
                        .map(|(_, other_cand)| other_cand)
                        .collect();
                    (
                        matched_siblings
                            .iter()
                            .flat_map(|c| c.cond_substantive.iter().map(String::as_str))
                            .collect(),
                        matched_siblings
                            .iter()
                            .flat_map(|c| c.cond_raw_tokens.iter().cloned())
                            .collect(),
                    )
                } else {
                    (Vec::new(), Vec::new())
                };
            if raw_clause.is_restrictive && !raw_clause.coordinated_cond_groups.is_empty() {
                let cand_has_third_person =
                    contains_third_person_pronoun(&cand_clause.cond_raw_tokens);
                let groups = &raw_clause.coordinated_cond_groups;
                let all_groups_covered = (0..groups.len()).all(|g_idx| {
                    let targets = coordinated_group_targets(groups, g_idx, &exact_tokens);
                    targets.iter().all(|tok| {
                        cand_clause
                            .cond_substantive
                            .iter()
                            .any(|cand_tok| tokens_match_with_exact(tok, cand_tok, &exact_tokens))
                            || sibling_cond_substantive.iter().any(|sib_tok| {
                                tokens_match_with_exact(tok, sib_tok, &exact_tokens)
                            })
                            || (cand_has_third_person
                                && raw_clause.other_in_sentence.iter().any(|other_tok| {
                                    tokens_match_with_exact(tok, other_tok, &exact_tokens)
                                }))
                    })
                });
                if !all_groups_covered {
                    continue;
                }
            }
            if !cand_clause.coordinated_cond_groups.is_empty() {
                let cand_groups = &cand_clause.coordinated_cond_groups;
                let raw_cond_pool: Vec<&str> = if raw_clause.action_substantive.is_empty() {
                    raw_clause
                        .cond_substantive
                        .iter()
                        .chain(raw_clause.action_substantive.iter())
                        .map(String::as_str)
                        .collect()
                } else {
                    raw_clause
                        .cond_substantive
                        .iter()
                        .map(String::as_str)
                        .collect()
                };
                let added_group_count =
                    cand_groups.len() > raw_clause.coordinated_cond_groups.len();
                let cand_groups_supported = (0..cand_groups.len()).all(|g_idx| {
                    let targets = coordinated_group_targets(cand_groups, g_idx, &exact_tokens);
                    let has_target = targets.iter().all(|tok| {
                        raw_cond_pool
                            .iter()
                            .any(|raw_tok| tokens_match_with_exact(tok, raw_tok, &exact_tokens))
                    });
                    if !has_target {
                        return false;
                    }
                    if added_group_count {
                        return cand_groups[g_idx].iter().all(|tok| {
                            raw_cond_pool
                                .iter()
                                .any(|raw_tok| tokens_match_with_exact(tok, raw_tok, &exact_tokens))
                        });
                    }
                    true
                });
                if !cand_groups_supported {
                    continue;
                }
            }
            let added_single_clause_conjunction = !raw_clause.action_substantive.is_empty()
                && !raw_clause.cond_raw_tokens.iter().any(|t| t == "and")
                && cand_clause.cond_raw_tokens.iter().any(|t| t == "and")
                && cand_clause.cond_substantive.iter().any(|cand_tok| {
                    !raw_clause
                        .cond_substantive
                        .iter()
                        .any(|raw_tok| tokens_match_with_exact(cand_tok, raw_tok, &exact_tokens))
                });
            if added_single_clause_conjunction {
                continue;
            }
            if !shared_cond_tokens.is_empty() {
                let cand_cond_pool: Vec<&str> = if raw_clause.action_substantive.is_empty() {
                    cand_clause
                        .cond_substantive
                        .iter()
                        .chain(cand_clause.action_substantive.iter())
                        .map(String::as_str)
                        .collect()
                } else {
                    cand_clause
                        .cond_substantive
                        .iter()
                        .map(String::as_str)
                        .collect()
                };
                let dropped_shared_cond = shared_cond_tokens.iter().any(|&shared_tok| {
                    !cand_cond_pool.iter().any(|&cand_tok| {
                        tokens_match_with_exact(shared_tok, cand_tok, &exact_tokens)
                    })
                });
                if dropped_shared_cond {
                    continue;
                }
            }
            let raw_numeric_conds =
                extract_conditional_numeric_values(&raw_clause.cond_raw_tokens);
            let mut cand_cond_raw_pool: Vec<String> = if raw_clause.action_substantive.is_empty() {
                cand_clause
                    .cond_raw_tokens
                    .iter()
                    .chain(cand_clause.action_raw_tokens.iter())
                    .cloned()
                    .collect()
            } else {
                cand_clause.cond_raw_tokens.clone()
            };
            cand_cond_raw_pool.extend(sibling_cond_raw_tokens.iter().cloned());
            let cand_numeric_conds = extract_conditional_numeric_values(&cand_cond_raw_pool);
            if !raw_numeric_conds.is_empty()
                && !numeric_values_preserved(&raw_numeric_conds, &cand_numeric_conds)
            {
                continue;
            }
            if (!raw_numeric_conds.is_empty() || !cand_numeric_conds.is_empty())
                && !conditional_units_preserved(
                    &extract_conditional_units(&raw_clause.cond_raw_tokens),
                    &extract_conditional_units(&cand_cond_raw_pool),
                    !sibling_cond_raw_tokens.is_empty(),
                )
            {
                continue;
            }
            let raw_action_nums = extract_conditional_numeric_values(&raw_clause.action_raw_tokens);
            let lexical_required_cond: Vec<&str> = required_cond
                .iter()
                .copied()
                .filter(|tok| raw_numeric_conds.is_empty() || !is_numeric_lexeme(tok))
                .collect();
            let coverage_required_cond: &[&str] = if lexical_required_cond.is_empty() {
                required_cond
            } else {
                &lexical_required_cond
            };
            let lexical_distinctive_cond: Vec<&str> = distinctive_cond
                .iter()
                .copied()
                .filter(|tok| raw_numeric_conds.is_empty() || !is_numeric_lexeme(tok))
                .collect();
            let coverage_distinctive_cond: &[&str] = if lexical_distinctive_cond.is_empty() {
                &distinctive_cond
            } else {
                &lexical_distinctive_cond
            };
            let lexical_required_actions: Vec<&str> = required_actions
                .iter()
                .copied()
                .filter(|tok| raw_action_nums.is_empty() || !is_numeric_lexeme(tok))
                .collect();
            let coverage_required_actions: &[&str] = if lexical_required_actions.is_empty() {
                required_actions
            } else {
                &lexical_required_actions
            };
            let cond_ok = if !required_cond.is_empty() {
                if raw_clause.action_substantive.is_empty() {
                    let any_in_cond = distinctive_cond.iter().any(|cond_tok| {
                        cand_clause.cond_substantive.iter().any(|cand_tok| {
                            tokens_match_with_exact(cond_tok, cand_tok, &exact_tokens)
                        })
                    });
                    if !any_in_cond {
                        false
                    } else {
                        let covered_required = coverage_required_cond
                            .iter()
                            .filter(|cond_tok| {
                                cand_clause
                                    .cond_substantive
                                    .iter()
                                    .chain(cand_clause.action_substantive.iter())
                                    .any(|cand_tok| {
                                        tokens_match_with_exact(cond_tok, cand_tok, &exact_tokens)
                                    })
                            })
                            .count();
                        let covered_distinctive = coverage_distinctive_cond
                            .iter()
                            .filter(|cond_tok| {
                                cand_clause
                                    .cond_substantive
                                    .iter()
                                    .chain(cand_clause.action_substantive.iter())
                                    .any(|cand_tok| {
                                        tokens_match_with_exact(cond_tok, cand_tok, &exact_tokens)
                                    })
                            })
                            .count();
                        let enough_coverage =
                            covered_required * 100 >= coverage_required_cond.len() * 60
                                && covered_distinctive * 100
                                    >= coverage_distinctive_cond.len() * 60;
                        let pulls_competing = (covered_required < coverage_required_cond.len()
                            || covered_distinctive < coverage_distinctive_cond.len())
                            && cand_clause
                                .cond_substantive
                                .iter()
                                .chain(cand_clause.action_substantive.iter())
                                .any(|cand_tok| {
                                    competing_other_clause_tokens.iter().any(|comp_tok| {
                                        tokens_match_with_exact(cand_tok, comp_tok, &exact_tokens)
                                    })
                                });
                        enough_coverage && !pulls_competing
                    }
                } else {
                    let any_in_cond = required_cond.iter().any(|cond_tok| {
                        cand_clause.cond_substantive.iter().any(|cand_tok| {
                            tokens_match_with_exact(cond_tok, cand_tok, &exact_tokens)
                        })
                    });
                    if !any_in_cond {
                        false
                    } else if !other_raw_conds.is_empty() && !competing_cond.is_empty() {
                        let covered_in_cond = coverage_required_cond
                            .iter()
                            .filter(|cond_tok| {
                                cand_clause.cond_substantive.iter().any(|cand_tok| {
                                    tokens_match_with_exact(cond_tok, cand_tok, &exact_tokens)
                                })
                            })
                            .count();
                        let pulls_competing_cond = covered_in_cond < coverage_required_cond.len()
                            && cand_clause.cond_substantive.iter().any(|cand_tok| {
                                competing_other_clause_tokens.iter().any(|comp_tok| {
                                    tokens_match_with_exact(cand_tok, comp_tok, &exact_tokens)
                                })
                            });
                        covered_in_cond * 100 >= coverage_required_cond.len() * 60
                            && !pulls_competing_cond
                    } else {
                        let covered_in_clause = coverage_required_cond
                            .iter()
                            .filter(|cond_tok| {
                                cand_clause
                                    .cond_substantive
                                    .iter()
                                    .chain(cand_clause.action_substantive.iter())
                                    .any(|cand_tok| {
                                        tokens_match_with_exact(cond_tok, cand_tok, &exact_tokens)
                                    })
                            })
                            .count();
                        covered_in_clause * 100 >= coverage_required_cond.len() * 60
                    }
                }
            } else {
                raw_clause.cond_substantive.iter().any(|cond_tok| {
                    if !cand_clause.cond_substantive.iter().any(|cand_tok| {
                        tokens_match_with_exact(cond_tok, cand_tok, &exact_tokens)
                    }) {
                        return false;
                    }
                    let cand_count = cand_all_tokens
                        .iter()
                        .filter(|cand_tok| tokens_match_with_exact(cond_tok, cand_tok, &exact_tokens))
                        .count();
                    let other_count = raw_clause
                        .other_in_sentence
                        .iter()
                        .filter(|other_tok| {
                            tokens_match_with_exact(cond_tok, other_tok, &exact_tokens)
                        })
                        .count();
                    cand_count > other_count
                })
            };
            if !cond_ok {
                continue;
            }
            if !raw_clause.action_substantive.is_empty() {
                if cand_action_substantive_pool.is_empty() {
                    continue;
                }
                let split_leading_action_prefix = action_split_partners.is_empty()
                    && is_punctuation_split_leading_action_prefix(
                        raw_clause,
                        cand_clause,
                        &cand_all_tokens,
                        &exact_tokens,
                    );
                let required_exact_actions: &[String] = if split_leading_action_prefix {
                    let prefix_len =
                        raw_clause.action_substantive.len() - cand_clause.action_substantive.len();
                    &raw_clause.action_substantive[prefix_len..]
                } else {
                    &raw_clause.action_substantive
                };
                let missing_exact_action = required_exact_actions.iter().any(|act_tok| {
                    exact_tokens.contains(act_tok.as_str())
                        && !cand_action_substantive_pool.contains(&act_tok.as_str())
                });
                let cand_action_nums = extract_conditional_numeric_values(&cand_action_raw_pool);
                let missing_action_numeric =
                    !numeric_values_preserved(&raw_action_nums, &cand_action_nums);
                let missing_or_invented_action_unit = (!raw_action_nums.is_empty()
                    || !cand_action_nums.is_empty())
                    && !conditional_units_preserved(
                        &extract_conditional_units(&raw_clause.action_raw_tokens),
                        &extract_conditional_units(&cand_action_raw_pool),
                        !action_split_partners.is_empty(),
                    );
                let missing_exact_cond = distinctive_cond.iter().any(|&cond_tok| {
                    exact_tokens.contains(cond_tok)
                        && !cand_clause
                            .cond_substantive
                            .iter()
                            .any(|c| c.as_str() == cond_tok)
                });
                let swapped_repeated_cond = raw_clause.cond_substantive.iter().any(|cond_tok| {
                    exact_tokens.contains(cond_tok.as_str())
                        && !cand_clause.cond_substantive.contains(cond_tok)
                        && cand_clause.cond_substantive.iter().any(|cand_tok| {
                            cand_tok != cond_tok
                                && exact_tokens.contains(cand_tok.as_str())
                                && tokens_match_loosely(cond_tok.as_str(), cand_tok.as_str())
                                && !raw_clause.cond_substantive.contains(cand_tok)
                        })
                });
                if missing_exact_action
                    || missing_action_numeric
                    || missing_or_invented_action_unit
                    || missing_exact_cond
                    || swapped_repeated_cond
                {
                    continue;
                }
                let covered_actions = coverage_required_actions
                    .iter()
                    .filter(|act_tok| {
                        cand_action_substantive_pool
                            .iter()
                            .any(|cand_act| tokens_match_with_exact(act_tok, cand_act, &exact_tokens))
                    })
                    .count();
                if !split_leading_action_prefix
                    && covered_actions * 100 < coverage_required_actions.len() * 60
                {
                    continue;
                }
                if !split_leading_action_prefix
                    && action_split_partners.is_empty()
                    && is_rejected_action_prefix_split(
                        raw_clause,
                        cand_clause,
                        &cand_all_tokens,
                        &exact_tokens,
                    )
                {
                    continue;
                }
                if covered_actions < coverage_required_actions.len() {
                    let pulls_competing_action = cand_action_substantive_pool.iter().any(|cand_act| {
                        competing_other_clause_tokens.iter().any(|comp_tok| {
                            tokens_match_with_exact(cand_act, comp_tok, &exact_tokens)
                        })
                    });
                    if pulls_competing_action {
                        continue;
                    }
                }
            } else {
                let missing_exact_token = raw_clause.cond_substantive.iter().any(|tok| {
                    exact_tokens.contains(tok.as_str())
                        && !cand_clause
                            .cond_substantive
                            .iter()
                            .chain(cand_clause.action_substantive.iter())
                            .any(|c| c == tok)
                });
                if missing_exact_token {
                    continue;
                }
            }
            matches_for_raw.push(cand_idx);
        }
        if matches_for_raw.is_empty() {
            return true;
        }
        matching_cand_indices.push(matches_for_raw);
    }
    let mut cand_assignments = vec![Vec::new(); cand_clauses.len()];
    let mut steps_remaining = 4096usize;
    let assigned = can_assign_conditional_clauses(
        0,
        &raw_clauses,
        &cand_clauses,
        &matching_cand_indices,
        &exact_tokens,
        &raw_candidate_only_clauses,
        &raw_sentences,
        &mut cand_assignments,
        &mut steps_remaining,
    );
    !assigned
}

fn strip_code_fences_and_quotes<'a>(raw: &str, text: &'a str) -> &'a str {
    let mut s = text.trim();
    if let Some(after_open) = s.strip_prefix("```") {
        let after_lang = after_open
            .find('\n')
            .map(|idx| &after_open[idx + 1..])
            .unwrap_or(after_open);
        if let Some(inner) = after_lang.strip_suffix("```") {
            s = inner.trim();
        }
    }
    for (open, close) in [('"', '"'), ('“', '”'), ('\'', '\'')] {
        if s.starts_with(open)
            && s.ends_with(close)
            && s.len() > open.len_utf8() + close.len_utf8()
            && !(raw.starts_with(open) && raw.ends_with(close))
        {
            s = s[open.len_utf8()..s.len() - close.len_utf8()].trim();
        }
    }
    s
}

fn strip_unspoken_preamble<'a>(raw: &str, text: &'a str) -> &'a str {
    const PREAMBLES: &[&str] = &[
        "here is the cleaned text:",
        "here's the cleaned text:",
        "here is your cleaned text:",
        "here's your cleaned text:",
        "here is the cleaned dictation:",
        "here's the cleaned dictation:",
        "cleaned text:",
        "cleaned dictation:",
        "cleaned version:",
        "revised text:",
        "corrected text:",
        "sure, here is the cleaned text:",
        "sure, here's the cleaned text:",
        "certainly, here is the cleaned text:",
        "output:",
        "transcript:",
    ];
    let lower = text.to_ascii_lowercase();
    let raw_lower = raw.to_ascii_lowercase();
    for prefix in PREAMBLES {
        if lower.starts_with(prefix) && !raw_lower.starts_with(prefix) {
            return text[prefix.len()..].trim_start();
        }
    }
    text
}

fn is_question_like(text: &str) -> bool {
    static WH_OPENER_RE: OnceLock<Regex> = OnceLock::new();
    static AUX_OPENER_RE: OnceLock<Regex> = OnceLock::new();
    static DO_OPENER_RE: OnceLock<Regex> = OnceLock::new();
    static DOES_OPENER_RE: OnceLock<Regex> = OnceLock::new();
    static DID_OPENER_RE: OnceLock<Regex> = OnceLock::new();
    static NON_EN_OPENER_RE: OnceLock<Regex> = OnceLock::new();

    let normalized = text.trim();
    if normalized.is_empty() {
        return false;
    }
    if normalized.ends_with('?') || normalized.starts_with('¿') {
        return true;
    }
    if normalized.ends_with('.') || normalized.ends_with('!') {
        return false;
    }
    let wh_re = WH_OPENER_RE.get_or_init(|| {
        Regex::new(r"(?i)^(?:whos|whats|whens|wheres|whys|hows|who|what|when|where|why|how)[\u{2019}'s]*\b")
            .expect("valid wh opener regex")
    });
    if wh_re.is_match(normalized) {
        let tokens = crate::text_processing::QuestionInference::question_tokens(normalized);
        let is_declarative_wh_cleft = tokens.first().map(|t| t.value.as_str()) == Some("what")
            && tokens.get(1).is_some_and(|t| {
                matches!(
                    t.value.as_str(),
                    "i" | "you" | "we" | "they" | "he" | "she" | "it"
                )
            })
            && tokens[2..].iter().any(|t| {
                matches!(t.value.as_str(), "is" | "was" | "are" | "were" | "means")
            });
        return !is_declarative_wh_cleft;
    }
    let aux_re = AUX_OPENER_RE.get_or_init(|| {
        Regex::new(r"(?i)^(?:can|could|should|would|will|is|are|am|was|were|have|has|had)\b")
            .expect("valid aux opener regex")
    });
    if aux_re.is_match(normalized) {
        return true;
    }
    let do_re = DO_OPENER_RE.get_or_init(|| Regex::new(r"(?i)^do\b").expect("valid do regex"));
    if do_re.is_match(normalized) {
        return crate::text_processing::QuestionInference::is_question(normalized);
    }
    let does_re =
        DOES_OPENER_RE.get_or_init(|| Regex::new(r"(?i)^does\b").expect("valid does regex"));
    if does_re.is_match(normalized) {
        let tokens = crate::text_processing::QuestionInference::question_tokens(normalized);
        return tokens.len() >= 3 || (tokens.len() == 2 && tokens[1].value != "it");
    }
    let did_re = DID_OPENER_RE.get_or_init(|| Regex::new(r"(?i)^did\b").expect("valid did regex"));
    if did_re.is_match(normalized) {
        return !crate::text_processing::QuestionInference::is_narrative_did_statement(normalized)
            && crate::text_processing::QuestionInference::question_tokens(normalized).len() >= 2;
    }
    // Unambiguous non-English interrogative openers for unpunctuated ASR
    // (Spanish, French, German). Avoids bare conjunctions like German "wenn"
    // or unaccented Spanish "como"/"cuando"/"donde".
    let non_en_re = NON_EN_OPENER_RE.get_or_init(|| {
        Regex::new(
            r"(?i)^(?:cuál(?:es)?|qué|quién(?:es)?|dónde|cuándo|cómo|por\s+qué|cuánt[oa]s?|cual(?:es)?\s+(?:es|son|fue|fueron|era|eran|ser[áa])|est-ce\s+qu[e']|pourquoi|combien|quel(?:le)?s?\s+(?:est|sont|était|étaient)|comment\s+(?:est|sont|faire|puis|peut|peux|avez|as)|warum|wieso|weshalb|woher|wohin|wie\s+(?:viel|viele|lange|spät|alt|weit|geht|kann|können|ist|sind)|was\s+(?:ist|sind|war|waren|kann|können|soll|sollen|hat|haben|wird|werden)|wer\s+(?:ist|sind|war|hat|kann)|wo\s+(?:ist|sind|war|kann)|wann\s+(?:ist|sind|war|kommt|findet|beginnt|startet)|können\s+sie|kannst\s+du|hast\s+du|haben\s+sie)\b",
        )
        .expect("valid non-English opener regex")
    });
    non_en_re.is_match(normalized)
}

fn strip_leading_speaker_fillers(sentence: &str) -> &str {
    static FILLER_RE: OnceLock<Regex> = OnceLock::new();
    let re = FILLER_RE.get_or_init(|| {
        Regex::new(
            r"(?i)^(?:(?:you\s+know|i\s+mean|kind\s+of|sort\s+of|um|uh|ah|er|erm|hmm|hey|well|so|and|but|okay|ok|right|then|like|actually|basically|honestly|literally)[,\s]+)+",
        )
        .expect("valid leading filler regex")
    });
    match re.find(sentence) {
        Some(m) => &sentence[m.end()..],
        None => sentence,
    }
}

fn normalize_question_guard_tokens(text: &str) -> Vec<String> {
    static TOKEN_RE: OnceLock<Regex> = OnceLock::new();
    let nfd = icu_normalizer::DecomposingNormalizerBorrowed::new_nfd().normalize(text);
    let folded: String = nfd
        .chars()
        .filter(|c| !('\u{0300}'..='\u{036f}').contains(c))
        .flat_map(char::to_lowercase)
        .collect();
    let re = TOKEN_RE.get_or_init(|| {
        Regex::new(
            r"[\p{Han}\p{Hiragana}\p{Katakana}]|[\p{L}\p{M}\p{N}&&[^\p{Han}\p{Hiragana}\p{Katakana}]]+(?:[._-][\p{L}\p{M}\p{N}&&[^\p{Han}\p{Hiragana}\p{Katakana}]]+)*",
        )
        .expect("valid normalize token regex")
    });
    re.find_iter(&folded)
        .map(|m| m.as_str().to_string())
        .collect()
}

fn is_question_content_token(token: &str) -> bool {
    if token.chars().count() >= 4
        || token
            .chars()
            .any(|c| matches!(c, '.' | '_' | '-') || c.is_ascii_digit())
    {
        return true;
    }
    if token.chars().count() == 1 {
        if let Some(ch) = token.chars().next() {
            let cp = ch as u32;
            return (0x4E00..=0x9FFF).contains(&cp)
                || (0x3400..=0x4DBF).contains(&cp)
                || (0x3040..=0x30FF).contains(&cp);
        }
    }
    false
}

/// One insertion, deletion, substitution or adjacent swap, as on Mac.
fn is_within_edit_distance_one(lhs: &str, rhs: &str) -> bool {
    let a: Vec<char> = lhs.chars().collect();
    let b: Vec<char> = rhs.chars().collect();
    if a.len().abs_diff(b.len()) > 1 {
        return false;
    }
    let (mut i, mut j, mut edits) = (0, 0, 0);
    while i < a.len() && j < b.len() {
        if a[i] == b[j] {
            i += 1;
            j += 1;
            continue;
        }
        edits += 1;
        if edits > 1 {
            return false;
        }
        if a.len() == b.len() && i + 1 < a.len() && a[i] == b[j + 1] && a[i + 1] == b[j] {
            i += 2;
            j += 2;
        } else {
            i += usize::from(a.len() >= b.len());
            j += usize::from(b.len() >= a.len());
        }
    }
    edits + (a.len() - i) + (b.len() - j) <= 1
}

fn question_fuzzy_token_coverage(
    source: &HashSet<String>,
    target: &HashSet<String>,
    target_all_tokens: &HashSet<String>,
    source_token_list: Option<&[String]>,
) -> f64 {
    if source.is_empty() {
        return 1.0;
    }
    let target_has_digit = target_all_tokens
        .iter()
        .any(|t| t.chars().any(|c| c.is_ascii_digit()));
    let mut compound_join_members: HashSet<&str> = HashSet::new();
    if let Some(list) = source_token_list {
        for pair in list.windows(2) {
            let joined = format!("{}{}", pair[0], pair[1]);
            let hyphen_joined = format!("{}-{}", pair[0], pair[1]);
            if target_all_tokens.contains(&joined) || target_all_tokens.contains(&hyphen_joined) {
                compound_join_members.insert(pair[0].as_str());
                compound_join_members.insert(pair[1].as_str());
            }
        }
    }
    let matched = source
        .iter()
        .filter(|token| {
            let tok = token.as_str();
            if target.contains(tok) {
                return true;
            }
            if tok.chars().count() >= 4
                && target
                    .iter()
                    .any(|cand| cand.chars().count() >= 4 && is_within_edit_distance_one(tok, cand))
            {
                return true;
            }
            if compound_join_members.contains(tok) {
                return true;
            }
            if target_has_digit {
                if let Some(canon) = canonical_numeric_token(tok) {
                    if target_all_tokens
                        .iter()
                        .any(|cand| canonical_numeric_token(cand) == Some(canon))
                    {
                        return true;
                    }
                }
            }
            false
        })
        .count();
    matched as f64 / source.len() as f64
}

fn question_coverage_ratio(source: &HashSet<String>, target: &HashSet<String>) -> f64 {
    if source.is_empty() {
        return 1.0;
    }
    let matched = source.iter().filter(|t| target.contains(t.as_str())).count();
    matched as f64 / source.len() as f64
}

fn question_wh_root(token: &str) -> Option<&'static str> {
    match token {
        "what" | "whats" => Some("what"),
        "who" | "whos" => Some("who"),
        "where" | "wheres" => Some("where"),
        "when" | "whens" => Some("when"),
        "why" | "whys" => Some("why"),
        "how" | "hows" => Some("how"),
        "which" => Some("which"),
        "whose" => Some("whose"),
        "was" => Some("was"),
        "wer" => Some("wer"),
        "wo" => Some("wo"),
        "wann" => Some("wann"),
        "wie" => Some("wie"),
        "warum" | "wieso" | "weshalb" => Some("warum"),
        "cual" | "cuales" => Some("cual"),
        "que" => Some("que"),
        "quien" | "quienes" => Some("quien"),
        "donde" => Some("donde"),
        "cuando" => Some("cuando"),
        "como" => Some("como"),
        "quel" | "quelle" | "quels" | "quelles" => Some("quel"),
        "comment" => Some("comment"),
        "pourquoi" => Some("pourquoi"),
        "ou" => Some("ou"),
        "quand" => Some("quand"),
        _ => None,
    }
}

fn starts_interrogatively(body: &str) -> bool {
    static LEADING_INT_RE: OnceLock<Regex> = OnceLock::new();
    let re = LEADING_INT_RE.get_or_init(|| {
        Regex::new(
            r"(?i)^(?:what|who|where|when|why|how|which|whose|is|are|am|was|were|do|does|did|can|could|should|would|will|shall|have|has|had|isn't|aren't|wasn't|weren't|don't|doesn't|didn't|can't|couldn't|shouldn't|wouldn't|won't|haven't|hasn't|hadn't|wer|wo|wann|wie|warum|ist|sind|kann|können|kannst|hast|haben|cuál(?:es)?|qué|quién(?:es)?|dónde|cuándo|cómo|quel(?:le)?s?|comment|pourquoi|où|quand|est-ce)(?:'s|'re|'ll|'d)?\b",
        )
        .expect("valid leading interrogative regex")
    });
    re.is_match(body)
}

const REPLACEMENT_CUES: &str = r"no,?\s+(?:wait|actually)|wait,?\s+no|sorry,?\s+no|(?:wait\s+)?but\s+actually|sorry[,\s]+(?:i\s+)?(?:mean(?:t)?)|actually,?\s+(?:no|wait)|or\s+rather|scratch\s+(?:that|this)|strike\s+that|scrap\s+that|never\s*mind|cancel\s+that|forget\s+(?:that|what\s+i\s+said)";

/// The sentences the speaker meant, with abandoned ones dropped ("Tuesday? No wait,
/// Wednesday?"). Mirrors `intendedSentences(in:comparingTo:)` on Mac.
fn intended_question_guard_sentences(raw: &str, result_sentences: &[String]) -> Vec<String> {
    static LEADING_CUE_RE: OnceLock<Regex> = OnceLock::new();
    let leading_re = LEADING_CUE_RE.get_or_init(|| {
        Regex::new(&format!(r"(?i)^(?:{REPLACEMENT_CUES})\b")).expect("valid leading cue regex")
    });
    let result_tokens: Vec<HashSet<String>> = result_sentences
        .iter()
        .map(|s| normalize_question_guard_tokens(s).into_iter().collect())
        .collect();
    let mut kept: Vec<String> = Vec::new();
    for sentence in crate::text_processing::QuestionInference::semantic_sentences(raw) {
        let normalized = sentence.replace('’', "'");
        let trimmed = normalized.trim();
        if leading_re.is_match(trimmed) {
            kept.pop();
        }
        let tail = post_self_correction_tail(trimmed, &result_tokens, result_sentences);
        if !tail.is_empty() {
            kept.push(tail.to_string());
        }
    }
    kept
}

/// The part after the last correction cue, or the whole sentence when "I mean" only elaborates.
fn post_self_correction_tail<'a>(
    sentence: &'a str,
    result_tokens: &[HashSet<String>],
    result_sentences: &[String],
) -> &'a str {
    static CUE_RE: OnceLock<Regex> = OnceLock::new();
    let cue_re = CUE_RE.get_or_init(|| {
        Regex::new(&format!(r"(?i)\b(?:{REPLACEMENT_CUES}|i\s+mean(?:t)?)\b"))
            .expect("valid inline cue regex")
    });
    let Some(cue) = cue_re.find_iter(sentence).last() else {
        return sentence;
    };
    let post = sentence[cue.end()..]
        .trim_matches(|c: char| c.is_whitespace() || matches!(c, ',' | ';' | ':' | '-'));
    if matches!(cue.as_str().to_lowercase().as_str(), "i mean" | "i meant")
        && is_i_mean_elaboration(&sentence[..cue.start()], post, result_tokens, result_sentences)
    {
        return sentence;
    }
    post
}

fn is_i_mean_elaboration(
    pre: &str,
    post: &str,
    result_tokens: &[HashSet<String>],
    result_sentences: &[String],
) -> bool {
    let pre_tokens = normalize_question_guard_tokens(pre);
    let post_tokens = normalize_question_guard_tokens(post);
    let content = |tokens: &[String]| -> HashSet<String> {
        tokens.iter().filter(|t| is_question_content_token(t)).cloned().collect()
    };
    let pre_content = content(&pre_tokens);
    let post_content = content(&post_tokens);
    // "Send this to Sara, I mean send this to Sarah" replaces; it never elaborates.
    let repeats_opening =
        pre_tokens.len() >= 2 && post_tokens.len() >= 2 && pre_tokens[..2] == post_tokens[..2];
    if repeats_opening || pre_content.intersection(&post_content).count() >= 2 {
        return false;
    }
    static I_MEAN_RE: OnceLock<Regex> = OnceLock::new();
    let i_mean_re =
        I_MEAN_RE.get_or_init(|| Regex::new(r"(?i)\bi\s+mean(?:t)?\b").expect("valid i mean regex"));
    if result_sentences.iter().any(|s| i_mean_re.is_match(s)) {
        return true;
    }
    let pre_only: HashSet<&String> = pre_content.difference(&post_content).collect();
    let post_only: HashSet<&String> = post_content.difference(&pre_content).collect();
    if pre_only.is_empty() {
        return false;
    }
    result_tokens.iter().enumerate().any(|(idx, tokens)| {
        pre_only.iter().filter(|t| tokens.contains(**t)).count() >= pre_only.len().min(2)
            && (post_only.is_empty()
                || result_tokens[idx..]
                    .iter()
                    .take(2)
                    .any(|near| post_only.iter().any(|t| near.contains(*t))))
    })
}

/// When several questions were dictated, checks that this one kept its own facts, so a sibling
/// cannot replace it ("Tuesday?" twice instead of "Tuesday? Wednesday?"). Mirrors
/// `containsPreservedDictatedQuestion` on Mac.
fn keeps_distinctive_question_facts(
    question: (&HashSet<String>, &[String]),
    sibling_tokens: &HashSet<String>,
    results: &[(&str, &HashSet<String>)],
    kept_separate: bool,
    polished: bool,
) -> bool {
    const NOISE: &[&str] = &[
        "like", "just", "really", "actually", "basically", "okay", "well", "right", "then", "also",
        "the", "and", "for", "are", "was", "were", "is", "in", "on", "at", "to", "of", "an", "do",
        "did", "we", "or", "it", "my", "our", "your", "can", "will", "would", "should", "could",
        "has", "have", "had", "be", "by", "as", "if", "so", "but", "not", "no", "yes", "you", "me",
        "us", "he", "she", "they", "them", "his", "her", "its", "this", "that",
    ];
    static CLAUSE_SPLIT_RE: OnceLock<Regex> = OnceLock::new();
    let (tokens, token_list) = question;
    let only_in = |from: &HashSet<String>, other: &HashSet<String>| -> HashSet<String> {
        from.iter()
            .filter(|t| t.chars().count() >= 2 && !NOISE.contains(&t.as_str()) && !other.contains(*t))
            .cloned()
            .collect()
    };
    let distinctive = only_in(tokens, sibling_tokens);
    let sibling_only = only_in(sibling_tokens, tokens);
    if distinctive.is_empty() {
        return true;
    }
    let min_coverage = if polished { 0.40 } else { 0.80 };
    let covers = |target: &HashSet<String>| {
        question_fuzzy_token_coverage(&distinctive, target, target, Some(token_list)) >= min_coverage
    };
    if kept_separate {
        return results.iter().any(|(_, res)| {
            covers(res) && (distinctive.is_subset(res) || res.is_disjoint(&sibling_only))
        });
    }
    let split_re = CLAUSE_SPLIT_RE.get_or_init(|| {
        Regex::new(r"(?i)(?:;\s*|(?:,\s*|\s+)(?:and|but|und|aber)\s+)").expect("valid clause split regex")
    });
    results.iter().any(|(body, _)| {
        let fragments: Vec<Vec<String>> =
            split_re.split(body).map(normalize_question_guard_tokens).collect();
        (0..fragments.len()).any(|start| {
            let mut span: HashSet<String> = HashSet::new();
            for fragment in &fragments[start..] {
                span.extend(fragment.iter().cloned());
                if !span.is_disjoint(&sibling_only) {
                    return false;
                }
                if covers(&span) {
                    return true;
                }
            }
            false
        })
    })
}

/// Protects ambiguous bare-`do` noun-subject openers ("Do the tests still pass...",
/// "Do these changes require approval") from having their leading `Do` silently
/// dropped into a declarative assertion during AI cleanup, while allowing cleanup
/// that keeps the leading `Do` (imperatives like "Do the latest sync.") or turns
/// the sentence into an explicit question.
fn preserves_ambiguous_bare_do_candidates(
    orig_sentences: &[String],
    result_sentences: &[String],
) -> bool {
    let bare_do_candidates: Vec<(Vec<String>, HashSet<String>)> = orig_sentences
        .iter()
        .filter_map(|working| {
            let body = strip_leading_speaker_fillers(working);
            if is_question_like(body)
                || crate::text_processing::QuestionInference::is_question(body)
                || !crate::text_processing::QuestionInference::is_ambiguous_bare_do_question_candidate(body)
            {
                return None;
            }
            let token_list = normalize_question_guard_tokens(body);
            let content: HashSet<String> = token_list
                .iter()
                .filter(|t| is_question_content_token(t))
                .cloned()
                .collect();
            Some((token_list, content))
        })
        .collect();
    if bare_do_candidates.is_empty() {
        return true;
    }

    let mut merged_res_tokens: HashSet<String> = HashSet::new();
    let mut merged_res_content: HashSet<String> = HashSet::new();
    for sentence in result_sentences {
        let body = strip_leading_speaker_fillers(sentence);
        let tokens = normalize_question_guard_tokens(body);
        if tokens.first().map(String::as_str) != Some("do")
            && !is_question_like(body)
            && !crate::text_processing::QuestionInference::is_question(body)
        {
            continue;
        }
        for tok in tokens {
            if is_question_content_token(&tok) {
                merged_res_content.insert(tok.clone());
            }
            merged_res_tokens.insert(tok);
        }
    }

    for (token_list, content) in &bare_do_candidates {
        let token_set: HashSet<String> = token_list.iter().cloned().collect();
        let source = if content.is_empty() {
            &token_set
        } else {
            content
        };
        let target = if content.is_empty() {
            &merged_res_tokens
        } else {
            &merged_res_content
        };
        let coverage = question_fuzzy_token_coverage(
            source,
            target,
            &merged_res_tokens,
            Some(token_list.as_slice()),
        );
        if coverage < 0.60 {
            return false;
        }
    }
    true
}

fn is_question_answered(raw: &str, cand: &str, polished: bool) -> bool {
    static RIGHT_TAG_RE: OnceLock<Regex> = OnceLock::new();
    let result_sentences = crate::text_processing::QuestionInference::semantic_sentences(cand);
    let orig_sentences = intended_question_guard_sentences(raw, &result_sentences);
    if !preserves_ambiguous_bare_do_candidates(&orig_sentences, &result_sentences) {
        return true;
    }

    struct QuestionUnit {
        sentence_index: usize,
        body: String,
        token_list: Vec<String>,
        tokens: HashSet<String>,
        content: HashSet<String>,
    }

    let orig_questions: Vec<QuestionUnit> = orig_sentences
        .iter()
        .filter_map(|working| {
            let body = strip_leading_speaker_fillers(working);
            if !is_question_like(body)
                && !crate::text_processing::QuestionInference::is_question(body)
            {
                return None;
            }
            let token_list = normalize_question_guard_tokens(body);
            let tokens: HashSet<String> = token_list.iter().cloned().collect();
            let content: HashSet<String> = token_list
                .iter()
                .filter(|t| is_question_content_token(t))
                .cloned()
                .collect();
            Some(QuestionUnit {
                sentence_index: 0,
                body: body.to_string(),
                token_list,
                tokens,
                content,
            })
        })
        .collect();
    if orig_questions.is_empty() {
        return false;
    }

    let raw_lower = raw.to_ascii_lowercase();
    let cand_lower = cand.to_ascii_lowercase();
    let answer_prefix = [
        "yes,",
        "yes.",
        "no,",
        "no.",
        "sure,",
        "certainly,",
        "of course,",
        "you can ",
        "you should ",
        "to do ",
        "the answer",
        "it depends",
        "i'd recommend",
        "i would recommend",
        "as an ai",
    ]
    .iter()
    .any(|p| cand_lower.starts_with(p));
    let cand_prefix_len = cand_lower
        .char_indices()
        .nth(6)
        .map(|(idx, _)| idx)
        .unwrap_or(cand_lower.len());
    if answer_prefix && !raw_lower.starts_with(&cand_lower[..cand_prefix_len]) {
        return true;
    }

    if raw.ends_with('?') && !cand.ends_with('?') {
        let raw_words = raw.split_whitespace().count();
        let cand_words = cand.split_whitespace().count();
        if cand_words > raw_words.saturating_add(raw_words / 2 + 2) {
            return true;
        }
    }

    let mut result_questions: Vec<QuestionUnit> = Vec::new();
    let mut result_q_tokens: HashSet<String> = HashSet::new();
    let mut result_q_content: HashSet<String> = HashSet::new();
    for (sent_idx, sentence) in result_sentences.iter().enumerate() {
        let body = strip_leading_speaker_fillers(sentence);
        if !is_question_like(body)
            && !crate::text_processing::QuestionInference::is_question(body)
        {
            continue;
        }
        let token_list = normalize_question_guard_tokens(body);
        let tokens: HashSet<String> = token_list.iter().cloned().collect();
        let content: HashSet<String> = token_list
            .iter()
            .filter(|t| is_question_content_token(t))
            .cloned()
            .collect();
        result_q_tokens.extend(tokens.iter().cloned());
        result_q_content.extend(content.iter().cloned());
        result_questions.push(QuestionUnit {
            sentence_index: sent_idx,
            body: body.to_string(),
            token_list,
            tokens,
            content,
        });
    }
    if result_questions.is_empty() {
        return true;
    }

    let min_question_coverage = if polished { 0.40 } else { 0.55 };
    let all_result_word_list = normalize_question_guard_tokens(cand);
    let all_result_tokens: HashSet<String> = all_result_word_list.iter().cloned().collect();
    let all_result_content: HashSet<String> = all_result_word_list
        .iter()
        .filter(|t| is_question_content_token(t))
        .cloned()
        .collect();
    let right_tag_re = RIGHT_TAG_RE
        .get_or_init(|| Regex::new(r"(?i),\s*right\?\s*$").expect("valid right tag regex"));

    let result_units: Vec<(&str, &HashSet<String>)> =
        result_questions.iter().map(|q| (q.body.as_str(), &q.tokens)).collect();

    for (idx, orig_q) in orig_questions.iter().enumerate() {
        let forward_coverage = if !orig_q.content.is_empty() {
            question_fuzzy_token_coverage(
                &orig_q.content,
                &result_q_content,
                &result_q_tokens,
                Some(&orig_q.token_list),
            )
        } else if !orig_q.tokens.is_empty() {
            question_fuzzy_token_coverage(
                &orig_q.tokens,
                &result_q_tokens,
                &result_q_tokens,
                Some(&orig_q.token_list),
            )
        } else {
            1.0
        };
        let keeps_facts = || {
            let siblings: HashSet<String> = orig_questions
                .iter()
                .enumerate()
                .filter(|(other, _)| *other != idx)
                .flat_map(|(_, q)| q.tokens.iter().cloned())
                .collect();
            keeps_distinctive_question_facts(
                (&orig_q.tokens, &orig_q.token_list),
                &siblings,
                &result_units,
                result_questions.len() >= orig_questions.len(),
                polished,
            )
        };
        if forward_coverage >= min_question_coverage && (orig_questions.len() < 2 || keeps_facts()) {
            continue;
        }

        let orig_started_declaratively = !starts_interrogatively(&orig_q.body);
        let has_verbatim_split_question = orig_started_declaratively
            && result_questions.iter().any(|res_q| {
                !res_q.tokens.is_empty()
                    && question_coverage_ratio(&res_q.tokens, &orig_q.tokens) >= 0.80
                    && (res_q.content.is_empty() || !res_q.content.is_disjoint(&orig_q.content))
            });
        if has_verbatim_split_question {
            continue;
        }

        if orig_started_declaratively && right_tag_re.is_match(&orig_q.body) {
            let without_right: HashSet<String> = orig_q
                .content
                .iter()
                .filter(|t| t.as_str() != "right")
                .cloned()
                .collect();
            if question_fuzzy_token_coverage(
                &without_right,
                &all_result_content,
                &all_result_tokens,
                None,
            ) >= 0.70
            {
                continue;
            }
        }

        let has_verbatim_leading_question_split = if !orig_q.body.contains('?')
            && result_sentences.len() >= 2
        {
            let matched_leading = result_questions.iter().any(|res_q| {
                if res_q.sentence_index + 1 >= result_sentences.len()
                    || res_q.token_list.len() < 3
                {
                    return false;
                }
                let (Some(res_first), Some(orig_first)) =
                    (res_q.token_list.first(), orig_q.token_list.first())
                else {
                    return false;
                };
                let first_matches = res_first == orig_first
                    || (question_wh_root(res_first).is_some()
                        && question_wh_root(res_first) == question_wh_root(orig_first));
                if !first_matches {
                    return false;
                }
                let mut orig_prefix_window: HashSet<String> = orig_q
                    .token_list
                    .iter()
                    .take(res_q.token_list.len() + 2)
                    .cloned()
                    .collect();
                if res_q.token_list.len() >= 2
                    && format!("{}{}", res_q.token_list[0], res_q.token_list[1]) == *orig_first
                {
                    orig_prefix_window.insert(res_q.token_list[0].clone());
                    orig_prefix_window.insert(res_q.token_list[1].clone());
                }
                question_fuzzy_token_coverage(
                    &res_q.tokens,
                    &orig_prefix_window,
                    &orig_prefix_window,
                    None,
                ) >= 0.85
            });
            if matched_leading {
                let mut expanded_result_tokens = all_result_content.clone();
                for pair in all_result_word_list.windows(2) {
                    expanded_result_tokens.insert(format!("{}{}", pair[0], pair[1]));
                }
                let full_content_preserved = orig_q.content.is_empty()
                    || question_fuzzy_token_coverage(
                        &orig_q.content,
                        &expanded_result_tokens,
                        &all_result_tokens,
                        None,
                    ) >= 0.85;
                full_content_preserved
            } else {
                false
            }
        } else {
            false
        };
        if has_verbatim_leading_question_split {
            continue;
        }
        return true;
    }

    false
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
enum ScriptClass {
    Latin,
    Cyrillic,
    Greek,
    Arabic,
    Hebrew,
    CjkKana,
    Hangul,
    Devanagari,
}

fn char_script(c: char) -> Option<ScriptClass> {
    let cp = c as u32;
    if !c.is_alphabetic() {
        return None;
    }
    match cp {
        0x0041..=0x024F | 0x1E00..=0x1EFF => Some(ScriptClass::Latin),
        0x0400..=0x052F => Some(ScriptClass::Cyrillic),
        0x0370..=0x03FF => Some(ScriptClass::Greek),
        0x0600..=0x06FF | 0x0750..=0x077F => Some(ScriptClass::Arabic),
        0x0590..=0x05FF => Some(ScriptClass::Hebrew),
        0x3040..=0x30FF | 0x4E00..=0x9FFF | 0x3400..=0x4DBF => Some(ScriptClass::CjkKana),
        0xAC00..=0xD7AF | 0x1100..=0x11FF => Some(ScriptClass::Hangul),
        0x0900..=0x097F => Some(ScriptClass::Devanagari),
        _ => None,
    }
}

fn dominant_script(text: &str) -> Option<(ScriptClass, usize)> {
    let mut counts: Vec<(ScriptClass, usize)> = Vec::new();
    for ch in text.chars() {
        if let Some(sc) = char_script(ch) {
            if let Some(entry) = counts.iter_mut().find(|(s, _)| *s == sc) {
                entry.1 += 1;
            } else {
                counts.push((sc, 1));
            }
        }
    }
    counts.into_iter().max_by_key(|(_, n)| *n)
}

fn switches_dominant_script(raw: &str, cand: &str) -> bool {
    let Some((raw_dom, raw_n)) = dominant_script(raw) else {
        return false;
    };
    let Some((cand_dom, cand_n)) = dominant_script(cand) else {
        return false;
    };
    raw_n >= 6 && cand_n >= 6 && raw_dom != cand_dom
}

fn alpha_word_set(text: &str) -> HashSet<String> {
    text.split(|c: char| !c.is_alphabetic() && c != '\'')
        .filter(|w| !w.is_empty())
        .map(|w| w.trim_matches('\'').to_ascii_lowercase())
        .filter(|w| !w.is_empty())
        .collect()
}

fn flips_perspective_or_adds_assistant_voice(raw: &str, cand: &str) -> bool {
    let cand_lower = cand.to_ascii_lowercase();
    let raw_lower = raw.to_ascii_lowercase();
    for assistant_marker in [
        "as an ai",
        "i'd be happy to help",
        "i can help with that",
        "let me know if you need anything else",
    ] {
        if cand_lower.contains(assistant_marker) && !raw_lower.contains(assistant_marker) {
            return true;
        }
    }

    let raw_words = alpha_word_set(raw);
    let has_first = ["i", "i'm", "i've", "i'd", "i'll", "my", "mine", "me", "we", "our"]
        .iter()
        .any(|w| raw_words.contains(*w));
    let has_second = ["you", "you're", "your", "yours", "yourself"]
        .iter()
        .any(|w| raw_words.contains(*w));
    if !has_first || has_second {
        return false;
    }

    let cand_words = alpha_word_set(cand);
    let cand_has_second = ["you", "you're", "your", "yours", "yourself"]
        .iter()
        .any(|w| cand_words.contains(*w));
    if cand_has_second
        && ["you should", "you need to", "you want", "your "]
            .iter()
            .any(|p| cand_lower.contains(p))
    {
        return true;
    }
    false
}

const REWORDABLE_NEGATIVE_SENSE_WORDS: &[&str] = &[
    "unable",
    "impossible",
    "unlikely",
    "refuse",
    "refused",
    "declined",
];

const NON_SUBSTANTIVE_REPAIR_WORDS: &[&str] = &[
    "a", "an", "the", "and", "or", "but", "so", "yet", "nor", "if", "then",
    "well", "oh", "uh", "um", "er", "ah", "however", "though", "although",
    "while", "whereas", "just", "only", "also", "even", "still", "now",
    "here", "there", "please", "okay", "ok", "yeah", "yes",
    "to", "for", "of", "with", "in", "on", "at", "by", "from", "about", "as",
    "that", "this", "these", "those", "it",
    "is", "are", "was", "were", "be", "been", "being",
    "have", "has", "had", "do", "does", "did",
];

const REPAIR_UNIT_SUFFIXES: &[&str] = &[
    "am", "pm", "oclock", "dollars", "dollar", "euros", "euro",
    "pounds", "pound", "percent", "cents", "minutes", "hours", "days",
];

const BACKWARD_REPAIR_CUE_WORDS: &[&str] = &["actually", "wait"];

const CLAUSE_PREDICATE_WORDS: &[&str] = &[
    "is", "are", "was", "were", "be", "been", "being",
    "have", "has", "had", "do", "does", "did",
    "will", "would", "can", "could", "should", "must", "may", "might",
    "allowed", "required", "available", "needed",
];

const INVERTED_QUESTION_SUBJECT_PRONOUNS: &[&str] =
    &["i", "we", "you", "he", "she", "they", "it", "there"];

const NO_WAIT_PRECEDING_NON_CUE: &[&str] = &[
    "is", "was", "are", "were", "be", "been", "being", "have", "has", "had", "with", "without",
    "means", "zero", "there's", "but", "yet", "nor", "although", "though", "whereas", "expect",
    "expects", "expected", "expecting", "want", "wants", "wanted", "need", "needs", "needed",
    "promise", "promises", "promised", "guarantee", "guarantees", "guaranteed", "offer",
    "offers", "offered", "allow", "allows", "allowed", "require", "requires", "required", "face",
    "faces", "faced", "see", "sees", "saw", "seen", "find", "finds", "found",
];

const NO_WAIT_FOLLOWING_NOUNS: &[&str] = &[
    "time", "times", "period", "periods", "list", "lists", "queue", "queues", "line", "lines",
    "fee", "fees", "limit", "limits", "at", "for", "in", "on", "during",
];

fn tokenize_negation_words(text: &str) -> Vec<String> {
    static WORD_RE: OnceLock<Regex> = OnceLock::new();
    let word_re = WORD_RE.get_or_init(|| {
        Regex::new(r"[\p{L}\p{N}\p{M}']+").expect("valid negation word regex")
    });
    let nfc = icu_normalizer::ComposingNormalizerBorrowed::new_nfc().normalize(text);
    let normalized = nfc.replace(['\u{2019}', '\u{2018}'], "'");
    word_re
        .find_iter(&normalized)
        .map(|m| m.as_str().trim_matches('\'').to_lowercase())
        .filter(|t| !t.is_empty())
        .collect()
}

fn word_count(tokens: &[String], needle: &str) -> usize {
    tokens.iter().filter(|t| t.as_str() == needle).count()
}

fn is_reduced(token: &str, raw_tokens: &[String], cand_tokens: &[String]) -> bool {
    word_count(cand_tokens, token) < word_count(raw_tokens, token)
}

fn is_substantively_reduced(token: &str, raw_tokens: &[String], cand_tokens: &[String]) -> bool {
    !NON_SUBSTANTIVE_REPAIR_WORDS.contains(&token) && is_reduced(token, raw_tokens, cand_tokens)
}

fn is_negation_token(tok: &str) -> bool {
    matches!(
        tok,
        "not"
            | "no"
            | "never"
            | "neither"
            | "nor"
            | "none"
            | "nobody"
            | "nothing"
            | "nowhere"
            | "without"
            | "cannot"
            | "hardly"
            | "barely"
            | "scarcely"
            | "cant"
            | "wont"
            | "shant"
            | "dont"
            | "doesnt"
            | "didnt"
            | "isnt"
            | "arent"
            | "wasnt"
            | "werent"
            | "havent"
            | "hasnt"
            | "hadnt"
            | "wouldnt"
            | "couldnt"
            | "shouldnt"
            | "mustnt"
            | "mightnt"
            | "neednt"
            | "aint"
    ) || (tok.ends_with("n't") && tok.len() >= 4)
}

fn is_discarded_self_correction_no(
    idx: usize,
    raw_tokens: &[String],
    cand_tokens: &[String],
) -> bool {
    if raw_tokens.get(idx).map(String::as_str) != Some("no") || idx == 0 {
        return false;
    }
    let has_dropped_substantive_prior = raw_tokens[..idx]
        .iter()
        .any(|t| is_substantively_reduced(t, raw_tokens, cand_tokens));

    let next = raw_tokens.get(idx + 1).map(String::as_str);
    let next2 = raw_tokens.get(idx + 2).map(String::as_str);
    let next3 = raw_tokens.get(idx + 3).map(String::as_str);

    // Branch A: forward "no wait" repair where a substantive prior token and "wait" are dropped.
    let wait_followed_by_predicate = next2.is_some_and(|w| CLAUSE_PREDICATE_WORDS.contains(&w))
        && !next3.is_some_and(|w| INVERTED_QUESTION_SUBJECT_PRONOUNS.contains(&w));
    if next == Some("wait")
        && has_dropped_substantive_prior
        && is_reduced("wait", raw_tokens, cand_tokens)
        && !NO_WAIT_PRECEDING_NON_CUE.contains(&raw_tokens[idx - 1].as_str())
        && !next2.is_some_and(|w| NO_WAIT_FOLLOWING_NOUNS.contains(&w))
        && !wait_followed_by_predicate
    {
        return true;
    }

    // Branch B: forward multi-word repair cues whose cue token and a substantive prior token were removed.
    if has_dropped_substantive_prior {
        if next == Some("nevermind") {
            return is_reduced("nevermind", raw_tokens, cand_tokens);
        }
        if matches!((next, next2), (Some("scratch"), Some("that"))) {
            return is_reduced("scratch", raw_tokens, cand_tokens);
        }
        if next == Some("i") && matches!(next2, Some("meant" | "mean")) {
            if let Some(verb) = next2 {
                return is_reduced(verb, raw_tokens, cand_tokens);
            }
        }
        if matches!(
            (next, next2, next3),
            (Some("sorry" | "actually"), Some("i"), Some("meant"))
        ) {
            return is_reduced("meant", raw_tokens, cand_tokens);
        }
    }

    // Branch C: backward repair ("... <value> actually/wait no <replacement>") replacing the immediate value.
    let cue = raw_tokens[idx - 1].as_str();
    if idx >= 2 && BACKWARD_REPAIR_CUE_WORDS.contains(&cue) && is_reduced(cue, raw_tokens, cand_tokens)
    {
        let candidate_unit = raw_tokens[idx - 2].as_str();
        let abandoned_idx = if idx >= 3
            && REPAIR_UNIT_SUFFIXES.contains(&candidate_unit)
            && !is_reduced(candidate_unit, raw_tokens, cand_tokens)
        {
            idx - 3
        } else {
            idx - 2
        };
        let abandoned = raw_tokens[abandoned_idx].as_str();
        let earlier_kept = abandoned_idx == 0
            || raw_tokens[..abandoned_idx]
                .iter()
                .any(|t| word_count(cand_tokens, t) > 0);
        let tail = &raw_tokens[(idx + 1)..];
        if is_substantively_reduced(abandoned, raw_tokens, cand_tokens)
            && earlier_kept
            && !tail.is_empty()
            && tail.len() <= 2
            && word_count(cand_tokens, &tail[0]) > 0
            && !tail
                .iter()
                .any(|t| CLAUSE_PREDICATE_WORDS.contains(&t.as_str()))
        {
            return true;
        }
    }

    false
}

fn is_reduced_stutter_negation_in_clause(
    local_idx: usize,
    clause_tokens: &[String],
    all_raw_tokens: &[String],
    cand_tokens: &[String],
) -> bool {
    if !is_reduced(&clause_tokens[local_idx], all_raw_tokens, cand_tokens) {
        return false;
    }
    for phrase_len in 1..=3 {
        for offset in 0..phrase_len {
            let Some(second_start) = local_idx.checked_sub(offset) else {
                continue;
            };
            let second_end = second_start + phrase_len;
            let Some(first_start) = second_start.checked_sub(phrase_len) else {
                continue;
            };
            if second_end <= clause_tokens.len()
                && clause_tokens[first_start..second_start]
                    == clause_tokens[second_start..second_end]
            {
                return true;
            }
        }
    }
    false
}

fn is_reduced_stutter_negation(idx: usize, raw_tokens: &[String], cand_tokens: &[String]) -> bool {
    is_reduced_stutter_negation_in_clause(idx, raw_tokens, raw_tokens, cand_tokens)
}

fn rewordable_negative_delta(base_tokens: &[String], target_tokens: &[String]) -> usize {
    REWORDABLE_NEGATIVE_SENSE_WORDS
        .iter()
        .map(|word| {
            let base = word_count(base_tokens, word);
            let target = word_count(target_tokens, word);
            target.saturating_sub(base)
        })
        .sum()
}

fn negation_count_in_raw(raw_tokens: &[String], cand_tokens: &[String]) -> usize {
    raw_tokens
        .iter()
        .enumerate()
        .filter(|&(idx, tok)| {
            is_negation_token(tok)
                && !is_discarded_self_correction_no(idx, raw_tokens, cand_tokens)
                && !is_reduced_stutter_negation(idx, raw_tokens, cand_tokens)
        })
        .count()
}

fn negation_count_literal(tokens: &[String]) -> usize {
    tokens.iter().filter(|tok| is_negation_token(tok)).count()
}

const CLAUSE_CONJUNCTIONS: &[&str] = &[
    "and", "but", "yet", "while", "whereas", "although", "though", "however",
    "because", "until", "unless", "since", "before", "after", "when", "whenever", "if",
    "so", "or",
];

const IGNORED_CLAUSE_SUPPORT_WORDS: &[&str] = &[
    "do", "does", "did", "um", "uh", "erm", "uhh", "umm", "hmm",
];

fn is_clause_split_punctuation(ch: char) -> bool {
    matches!(
        ch,
        '.' | '!' | '?' | ';' | ':' | ',' | '\n' | '\r' | '\u{2014}' | '\u{2013}'
    )
}

fn clause_token_segments(text: &str) -> (Vec<String>, Vec<(usize, Vec<(String, usize)>)>) {
    let nfc = icu_normalizer::ComposingNormalizerBorrowed::new_nfc().normalize(text);
    let chars: Vec<char> = nfc.chars().collect();
    let mut raw_chunks: Vec<(String, usize)> = Vec::new();
    let mut chunk_start = 0usize;
    let mut sentence_idx = 0usize;
    for (idx, &ch) in chars.iter().enumerate() {
        let mut is_split = is_clause_split_punctuation(ch);
        if ch == '.' && idx > 0 && idx + 1 < chars.len() {
            let prev = chars[idx - 1];
            let next = chars[idx + 1];
            if prev.is_alphanumeric() && next.is_alphanumeric() {
                is_split = false;
            }
        }
        if is_split {
            if idx > chunk_start {
                raw_chunks.push((chars[chunk_start..idx].iter().collect(), sentence_idx));
            }
            if is_sentence_boundary_punctuation(ch) {
                sentence_idx += 1;
            }
            chunk_start = idx + 1;
        }
    }
    if chunk_start < chars.len() {
        raw_chunks.push((chars[chunk_start..].iter().collect(), sentence_idx));
    }

    let mut all_tokens: Vec<String> = Vec::new();
    let mut clauses: Vec<(usize, Vec<(String, usize)>)> = Vec::new();
    for (chunk, chunk_sentence_idx) in raw_chunks {
        let chunk_tokens = tokenize_negation_words(&chunk);
        if chunk_tokens.is_empty() {
            continue;
        }
        let mut current: Vec<(String, usize)> = Vec::new();
        for token in chunk_tokens {
            let global_idx = all_tokens.len();
            all_tokens.push(token.clone());
            if CLAUSE_CONJUNCTIONS.contains(&token.as_str()) {
                if !current.is_empty() {
                    clauses.push((chunk_sentence_idx, std::mem::take(&mut current)));
                }
            } else {
                current.push((token, global_idx));
            }
        }
        if !current.is_empty() {
            clauses.push((chunk_sentence_idx, current));
        }
    }
    (all_tokens, clauses)
}

fn negation_core_stem(token: &str) -> Option<&str> {
    match token {
        "cannot" | "can't" | "cant" => Some("can"),
        "won't" | "wont" => Some("will"),
        "shan't" | "shant" => Some("shall"),
        "don't" | "doesn't" | "didn't" | "dont" | "doesnt" | "didnt" => None,
        "isnt" => Some("is"),
        "arent" => Some("are"),
        "wasnt" => Some("was"),
        "werent" => Some("were"),
        "havent" => Some("have"),
        "hasnt" => Some("has"),
        "hadnt" => Some("had"),
        "wouldnt" => Some("would"),
        "couldnt" => Some("could"),
        "shouldnt" => Some("should"),
        "mustnt" => Some("must"),
        "mightnt" => Some("might"),
        "neednt" => Some("need"),
        "ain't" | "aint" => Some("be"),
        _ => token.strip_suffix("n't").filter(|_| token.len() >= 4),
    }
}

fn append_normalized_core_tokens(token: &str, core: &mut Vec<String>) {
    if IGNORED_CLAUSE_SUPPORT_WORDS.contains(&token) {
        return;
    }
    let expanded: &[&str] = match token {
        "i'm" => &["i", "am"],
        "you're" => &["you", "are"],
        "we're" => &["we", "are"],
        "they're" => &["they", "are"],
        "he's" => &["he", "is"],
        "she's" => &["she", "is"],
        "it's" => &["it", "is"],
        "that's" => &["that", "is"],
        "there's" => &["there", "is"],
        "here's" => &["here", "is"],
        "what's" => &["what", "is"],
        "who's" => &["who", "is"],
        "i'll" => &["i", "will"],
        "you'll" => &["you", "will"],
        "we'll" => &["we", "will"],
        "they'll" => &["they", "will"],
        "he'll" => &["he", "will"],
        "she'll" => &["she", "will"],
        "it'll" => &["it", "will"],
        "that'll" => &["that", "will"],
        "i've" => &["i", "have"],
        "you've" => &["you", "have"],
        "we've" => &["we", "have"],
        "they've" => &["they", "have"],
        "i'd" => &["i", "would"],
        "you'd" => &["you", "would"],
        "we'd" => &["we", "would"],
        "they'd" => &["they", "would"],
        "he'd" => &["he", "would"],
        "she'd" => &["she", "would"],
        _ => &[],
    };
    if !expanded.is_empty() {
        core.extend(expanded.iter().map(|s| (*s).to_string()));
    } else {
        core.push(token.to_string());
    }
}

struct ClausePolaritySpan {
    start: usize,
    end: usize,
    neg_count: usize,
}

#[derive(Clone)]
struct NegationCoreInterval {
    min_idx: usize,
    max_idx: usize,
    boundary: usize,
    token: String,
}

#[derive(Clone)]
struct SentencePolarityEntry {
    sorted_cores: Vec<Vec<String>>,
    clauses_by_core: HashMap<Vec<String>, Vec<Vec<NegationCoreInterval>>>,
}

#[derive(Default)]
struct ClausePolaritySummary {
    flat_core: Vec<String>,
    clauses: Vec<ClausePolaritySpan>,
    neg_intervals: Vec<NegationCoreInterval>,
    sentences: Vec<SentencePolarityEntry>,
    by_core: HashMap<Vec<String>, Vec<Vec<NegationCoreInterval>>>,
    joined_by_core: HashMap<Vec<String>, Vec<Vec<NegationCoreInterval>>>,
    by_sentence_core: HashMap<Vec<Vec<String>>, Vec<SentencePolarityEntry>>,
}

fn clause_polarity_summary(
    clauses: &[(usize, Vec<(String, usize)>)],
    all_tokens: &[String],
    other_tokens: &[String],
    filter_original_repairs: bool,
) -> ClausePolaritySummary {
    let mut summary = ClausePolaritySummary::default();
    let mut last_clause: Option<(usize, Vec<String>, Vec<NegationCoreInterval>)> = None;
    let mut sentence_clauses: HashMap<usize, Vec<(Vec<String>, Vec<NegationCoreInterval>)>> =
        HashMap::new();
    let mut sentence_order: Vec<usize> = Vec::new();
    for (sentence_idx, clause_entries) in clauses {
        let clause_tokens: Vec<String> = clause_entries.iter().map(|(t, _)| t.clone()).collect();
        let flat_start = summary.flat_core.len();
        let mut core: Vec<String> = Vec::new();
        let mut neg_count = 0usize;
        let mut pure_neg_positions: Vec<(usize, String)> = Vec::new();
        let mut stem_neg_positions: Vec<(usize, String)> = Vec::new();
        for (local_idx, (token, global_idx)) in clause_entries.iter().enumerate() {
            if is_negation_token(token) {
                let discarded = filter_original_repairs
                    && (is_discarded_self_correction_no(*global_idx, all_tokens, other_tokens)
                        || is_reduced_stutter_negation_in_clause(
                            local_idx,
                            &clause_tokens,
                            all_tokens,
                            other_tokens,
                        ));
                if let Some(stem) = negation_core_stem(token) {
                    let flat_pos = flat_start + core.len();
                    core.push(stem.to_string());
                    if !discarded {
                        neg_count += 1;
                        stem_neg_positions.push((flat_pos, token.clone()));
                    }
                } else if !discarded {
                    neg_count += 1;
                    pure_neg_positions.push((flat_start + core.len(), token.clone()));
                }
            } else {
                append_normalized_core_tokens(token, &mut core);
            }
        }
        if !core.is_empty() {
            summary.flat_core.extend(core.iter().cloned());
            let flat_end = summary.flat_core.len();
            summary.clauses.push(ClausePolaritySpan {
                start: flat_start,
                end: flat_end,
                neg_count,
            });
            let mut clause_neg_intervals: Vec<NegationCoreInterval> = Vec::new();
            for (flat_pos, token) in stem_neg_positions {
                summary.neg_intervals.push(NegationCoreInterval {
                    min_idx: flat_pos,
                    max_idx: flat_pos,
                    boundary: flat_pos + 1,
                    token: token.clone(),
                });
                let local_pos = flat_pos - flat_start;
                clause_neg_intervals.push(NegationCoreInterval {
                    min_idx: local_pos,
                    max_idx: local_pos,
                    boundary: local_pos + 1,
                    token,
                });
            }
            for (pos, token) in pure_neg_positions {
                let (min_idx, max_idx) = if pos <= flat_start {
                    (flat_start, flat_start)
                } else if pos >= flat_end {
                    (flat_end - 1, flat_end - 1)
                } else {
                    (pos - 1, pos)
                };
                summary.neg_intervals.push(NegationCoreInterval {
                    min_idx,
                    max_idx,
                    boundary: pos,
                    token: token.clone(),
                });
                clause_neg_intervals.push(NegationCoreInterval {
                    min_idx: min_idx - flat_start,
                    max_idx: max_idx - flat_start,
                    boundary: pos - flat_start,
                    token,
                });
            }
            summary
                .by_core
                .entry(core.clone())
                .or_default()
                .push(clause_neg_intervals.clone());
            if !sentence_clauses.contains_key(sentence_idx) {
                sentence_order.push(*sentence_idx);
            }
            sentence_clauses
                .entry(*sentence_idx)
                .or_default()
                .push((core.clone(), clause_neg_intervals.clone()));
            if let Some((prev_sentence_idx, prev_core, prev_negs)) = last_clause {
                if prev_sentence_idx == *sentence_idx {
                    let shift = prev_core.len();
                    let mut joined_core = prev_core;
                    joined_core.extend(core.iter().cloned());
                    let mut joined_negs = prev_negs;
                    for interval in &clause_neg_intervals {
                        joined_negs.push(NegationCoreInterval {
                            min_idx: interval.min_idx + shift,
                            max_idx: interval.max_idx + shift,
                            boundary: interval.boundary + shift,
                            token: interval.token.clone(),
                        });
                    }
                    summary
                        .joined_by_core
                        .entry(joined_core)
                        .or_default()
                        .push(joined_negs);
                }
            }
            last_clause = Some((*sentence_idx, core, clause_neg_intervals));
        }
    }
    for s_idx in sentence_order {
        let Some(entries) = sentence_clauses.remove(&s_idx) else {
            continue;
        };
        if entries.is_empty() {
            continue;
        }
        let mut sorted_cores: Vec<Vec<String>> =
            entries.iter().map(|(c, _)| c.clone()).collect();
        sorted_cores.sort();
        let mut clauses_by_core: HashMap<Vec<String>, Vec<Vec<NegationCoreInterval>>> =
            HashMap::new();
        for (c, negs) in entries {
            clauses_by_core.entry(c).or_default().push(negs);
        }
        let entry = SentencePolarityEntry {
            sorted_cores: sorted_cores.clone(),
            clauses_by_core,
        };
        summary.sentences.push(entry.clone());
        summary
            .by_sentence_core
            .entry(sorted_cores)
            .or_default()
            .push(entry);
    }
    summary
}

fn projected_clause_polarity_mismatches(
    clauses: &[ClausePolaritySpan],
    intervals: &[NegationCoreInterval],
) -> bool {
    for clause in clauses {
        let mut min_neg = 0usize;
        let mut max_neg = 0usize;
        for interval in intervals {
            if interval.min_idx >= clause.start && interval.max_idx < clause.end {
                min_neg += 1;
            }
            if interval.max_idx >= clause.start && interval.min_idx < clause.end {
                max_neg += 1;
            }
        }
        if clause.neg_count < min_neg || clause.neg_count > max_neg {
            return true;
        }
    }
    false
}

fn occurrences_mismatch(
    core: &[String],
    lhs: &[Vec<NegationCoreInterval>],
    rhs: &[Vec<NegationCoreInterval>],
) -> bool {
    let all_lhs = lhs.iter().all(|l_negs| {
        rhs.iter()
            .any(|r_negs| !negation_positions_mismatch(core, l_negs, r_negs))
    });
    let all_rhs = rhs.iter().all(|r_negs| {
        lhs.iter()
            .any(|l_negs| !negation_positions_mismatch(core, l_negs, r_negs))
    });
    !all_lhs || !all_rhs
}

fn moves_negation_between_clauses(raw: &str, cand: &str) -> bool {
    let (raw_tokens, raw_clauses) = clause_token_segments(raw);
    let (cand_tokens, cand_clauses) = clause_token_segments(cand);
    let raw_summary = clause_polarity_summary(&raw_clauses, &raw_tokens, &cand_tokens, true);
    let cand_summary = clause_polarity_summary(&cand_clauses, &cand_tokens, &raw_tokens, false);
    for (core, raw_negs_list) in &raw_summary.by_core {
        if let Some(cand_negs_list) = cand_summary.by_core.get(core) {
            if occurrences_mismatch(core, raw_negs_list, cand_negs_list) {
                return true;
            }
        }
    }
    for (joined_core, raw_joined) in &raw_summary.joined_by_core {
        if let Some(cand_single) = cand_summary.by_core.get(joined_core) {
            if occurrences_mismatch(joined_core, raw_joined, cand_single) {
                return true;
            }
        }
    }
    for (joined_core, cand_joined) in &cand_summary.joined_by_core {
        if let Some(raw_single) = raw_summary.by_core.get(joined_core) {
            if occurrences_mismatch(joined_core, raw_single, cand_joined) {
                return true;
            }
        }
    }
    for (sentence_cores, raw_sentences) in &raw_summary.by_sentence_core {
        let Some(cand_sentences) = cand_summary.by_sentence_core.get(sentence_cores) else {
            continue;
        };
        let all_raw_matched = raw_sentences
            .iter()
            .all(|r| cand_sentences.iter().any(|c| !sentence_negations_mismatch(r, c)));
        let all_cand_matched = cand_sentences
            .iter()
            .all(|c| raw_sentences.iter().any(|r| !sentence_negations_mismatch(r, c)));
        if !all_raw_matched || !all_cand_matched {
            return true;
        }
    }
    if aligned_sentences_mismatch_negation(&raw_summary.sentences, &cand_summary.sentences) {
        return true;
    }
    if raw_summary.flat_core == cand_summary.flat_core
        && raw_summary.neg_intervals.len() == cand_summary.neg_intervals.len()
    {
        return projected_clause_polarity_mismatches(
            &cand_summary.clauses,
            &raw_summary.neg_intervals,
        ) || projected_clause_polarity_mismatches(
            &raw_summary.clauses,
            &cand_summary.neg_intervals,
        ) || negation_positions_mismatch(
            &raw_summary.flat_core,
            &raw_summary.neg_intervals,
            &cand_summary.neg_intervals,
        );
    }
    false
}

fn is_permitted_adjacent_negation_shift(
    flat_core: &[String],
    earlier: &NegationCoreInterval,
    later: &NegationCoreInterval,
) -> bool {
    if later.boundary.saturating_sub(earlier.boundary) != 1 || earlier.boundary >= flat_core.len() {
        return false;
    }
    let mid_word = flat_core[earlier.boundary].as_str();
    if matches!(mid_word, "have" | "has" | "had")
        && matches!(
            earlier.token.as_str(),
            "not" | "don't" | "doesn't" | "didn't" | "dont" | "doesnt" | "didnt"
        )
        && later.token == "no"
    {
        return true;
    }
    earlier.token == "never"
        && later.token == "never"
        && matches!(
            mid_word,
            "have"
                | "has"
                | "had"
                | "will"
                | "would"
                | "can"
                | "could"
                | "should"
                | "shall"
                | "may"
                | "might"
                | "must"
        )
}

fn negation_positions_mismatch(
    flat_core: &[String],
    lhs: &[NegationCoreInterval],
    rhs: &[NegationCoreInterval],
) -> bool {
    if lhs.len() != rhs.len() {
        return true;
    }
    let mut sorted_lhs: Vec<&NegationCoreInterval> = lhs.iter().collect();
    let mut sorted_rhs: Vec<&NegationCoreInterval> = rhs.iter().collect();
    sorted_lhs.sort_by(|a, b| a.boundary.cmp(&b.boundary).then_with(|| a.token.cmp(&b.token)));
    sorted_rhs.sort_by(|a, b| a.boundary.cmp(&b.boundary).then_with(|| a.token.cmp(&b.token)));
    sorted_lhs.into_iter().zip(sorted_rhs).any(|(a, b)| {
        if a.boundary == b.boundary {
            return false;
        }
        let (earlier, later) = if a.boundary < b.boundary { (a, b) } else { (b, a) };
        !is_permitted_adjacent_negation_shift(flat_core, earlier, later)
    })
}

fn sentence_negations_mismatch(
    lhs: &SentencePolarityEntry,
    rhs: &SentencePolarityEntry,
) -> bool {
    if lhs.sorted_cores != rhs.sorted_cores {
        return true;
    }
    for (core, lhs_list) in &lhs.clauses_by_core {
        let Some(rhs_list) = rhs.clauses_by_core.get(core) else {
            return true;
        };
        if lhs_list.len() != rhs_list.len() {
            return true;
        }
        if lhs_list
            .iter()
            .zip(rhs_list.iter())
            .any(|(l_negs, r_negs)| negation_positions_mismatch(core, l_negs, r_negs))
        {
            return true;
        }
    }
    false
}

fn aligned_sentences_mismatch_negation(
    orig: &[SentencePolarityEntry],
    res: &[SentencePolarityEntry],
) -> bool {
    let m = orig.len();
    let n = res.len();
    if m == 0 || n == 0 || m * n > 16_384 {
        return false;
    }
    let mut prev = vec![(0usize, 0usize); n + 1];
    let mut curr = vec![(0usize, 0usize); n + 1];
    for orig_sent in orig {
        for (j, res_sent) in res.iter().enumerate() {
            let mut best = prev[j + 1].max(curr[j]);
            if orig_sent.sorted_cores == res_sent.sorted_cores {
                let pol_match = usize::from(!sentence_negations_mismatch(orig_sent, res_sent));
                let candidate = (prev[j].0 + 1, prev[j].1 + pol_match);
                if candidate > best {
                    best = candidate;
                }
            }
            curr[j + 1] = best;
        }
        std::mem::swap(&mut prev, &mut curr);
        curr.fill((0, 0));
    }
    prev[n].1 < prev[n].0
}

fn flips_negation_polarity(raw: &str, cand: &str) -> bool {
    let raw_tokens = tokenize_negation_words(raw);
    let cand_tokens = tokenize_negation_words(cand);
    let raw_explicit = negation_count_in_raw(&raw_tokens, &cand_tokens);
    let cand_explicit = negation_count_literal(&cand_tokens);
    let introduced_rewordable = rewordable_negative_delta(&raw_tokens, &cand_tokens);
    let consumed_rewordable = rewordable_negative_delta(&cand_tokens, &raw_tokens);
    raw_explicit > cand_explicit.saturating_add(introduced_rewordable)
        || cand_explicit > raw_explicit.saturating_add(consumed_rewordable)
        || moves_negation_between_clauses(raw, cand)
}

fn extract_urls_and_domains(text: &str) -> Vec<String> {
    let mut found = Vec::new();
    for raw_tok in text.split_whitespace() {
        let tok = raw_tok
            .trim_matches(|c: char| matches!(c, '(' | ')' | '[' | ']' | '<' | '>' | '"' | '\'' | ',' | ';' | '.' | '!' | '?'))
            .to_ascii_lowercase();
        if tok.is_empty() {
            continue;
        }
        if tok.starts_with("http://") || tok.starts_with("https://") || tok.starts_with("www.") {
            found.push(tok);
            continue;
        }
        let host_part = tok.split('/').next().unwrap_or(&tok);
        if let Some((left, tld)) = host_part.rsplit_once('.') {
            if !left.is_empty()
                && left.chars().all(|c| c.is_ascii_alphanumeric() || matches!(c, '-' | '.' | '@'))
                && left.chars().any(|c| c.is_ascii_alphabetic())
                && (2..=6).contains(&tld.len())
                && tld.chars().all(|c| c.is_ascii_alphabetic())
                && !matches!(tld, "e" | "g" | "vs" | "mr" | "ms" | "dr" | "st")
            {
                found.push(host_part.to_string());
            }
        }
    }
    found
}

fn introduces_unspoken_url_or_domain(raw: &str, cand: &str) -> bool {
    let raw_lower = raw.to_ascii_lowercase();
    let raw_words: HashSet<&str> = raw_lower
        .split(|c: char| !c.is_ascii_alphanumeric())
        .filter(|w| !w.is_empty())
        .collect();

    for url in extract_urls_and_domains(cand) {
        if raw_lower.contains(&url) {
            continue;
        }
        // Permit spoken domain forms like "example dot com" -> "example.com".
        let host = url
            .trim_start_matches("https://")
            .trim_start_matches("http://")
            .trim_start_matches("www.")
            .split('/')
            .next()
            .unwrap_or("");
        let labels: Vec<&str> = host.split('.').filter(|s| !s.is_empty()).collect();
        let all_spoken = !labels.is_empty() && labels.iter().all(|lbl| raw_words.contains(lbl));
        if !all_spoken {
            return true;
        }
    }
    false
}

fn contains_word_phrase(haystack: &str, needle: &str) -> bool {
    let mut start = 0usize;
    while let Some(pos) = haystack[start..].find(needle) {
        let abs = start + pos;
        let end = abs + needle.len();
        let left_ok = haystack[..abs]
            .chars()
            .next_back()
            .is_none_or(|c| !c.is_alphanumeric());
        let right_ok = haystack[end..]
            .chars()
            .next()
            .is_none_or(|c| !c.is_alphanumeric());
        if left_ok && right_ok {
            return true;
        }
        start = abs + needle.len().max(1);
    }
    false
}

fn introduces_forbidden_context_entity(
    raw: &str,
    cand: &str,
    forbidden_context_terms: &[String],
) -> bool {
    if forbidden_context_terms.is_empty() {
        return false;
    }
    let raw_lower = raw.to_ascii_lowercase();
    let cand_lower = cand.to_ascii_lowercase();
    let raw_words: Vec<&str> = raw_lower
        .split(|c: char| !c.is_alphanumeric())
        .filter(|w| !w.is_empty())
        .collect();

    for term in forbidden_context_terms {
        let trimmed = term.trim();
        if trimmed.chars().count() < 4 {
            continue;
        }
        let lower = trimmed.to_ascii_lowercase();
        if !contains_word_phrase(&cand_lower, &lower) {
            continue;
        }
        if contains_word_phrase(&raw_lower, &lower) {
            continue;
        }
        // Allow active-pane spelling repair when speaker uttered a close phonetic/edit match (`#217`).
        let first_word = lower
            .split(|c: char| !c.is_alphanumeric())
            .find(|w| !w.is_empty())
            .unwrap_or(&lower);
        let max_d = max_edit_distance_for_len(first_word.chars().count()).min(2);
        let skel = phonetic_skeleton(first_word);
        let spoken_close = raw_words.iter().any(|sw| {
            levenshtein(sw, first_word) <= max_d
                || (!skel.is_empty() && skel.len() >= 3 && phonetic_skeleton(sw) == skel)
        });
        if !spoken_close {
            return true;
        }
    }
    false
}

fn invents_unspoken_numbers(raw: &str, cand: &str) -> bool {
    let raw_lower = raw.to_ascii_lowercase();
    let has_number_words = [
        "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten",
        "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen",
        "eighteen", "nineteen", "twenty", "thirty", "forty", "fifty", "sixty", "seventy",
        "eighty", "ninety", "hundred", "thousand", "million", "billion", "first", "second",
        "third", "half", "quarter", "percent", "dollar", "dollars", "noon", "midnight",
        "january", "february", "march", "april", "may", "june", "july", "august", "september",
        "october", "november", "december",
    ]
    .iter()
    .any(|w| contains_word_phrase(&raw_lower, w));
    if has_number_words {
        return false;
    }

    let raw_digits: String = raw.chars().filter(|c| c.is_ascii_digit()).collect();
    let cand_num_groups: Vec<String> = cand
        .split(|c: char| !c.is_ascii_digit())
        .filter(|s| s.len() >= 2)
        .map(ToOwned::to_owned)
        .collect();
    for num in cand_num_groups {
        if !raw.contains(&num) && !raw_digits.contains(&num) {
            return true;
        }
    }
    false
}

fn max_edit_distance_for_len(len: usize) -> usize {
    match len {
        0..=3 => 0,
        4..=6 => 1,
        7..=11 => 2,
        _ => 3,
    }
}

fn phonetic_skeleton(word: &str) -> String {
    let chars: Vec<char> = word
        .chars()
        .filter(|c| c.is_ascii_alphabetic())
        .map(|c| c.to_ascii_lowercase())
        .collect();
    if chars.is_empty() {
        return String::new();
    }
    let mut out = String::with_capacity(chars.len());
    let mut i = 0usize;
    while i < chars.len() {
        let ch = if i + 1 < chars.len() && chars[i] == 'p' && chars[i + 1] == 'h' {
            i += 1;
            'f'
        } else {
            match chars[i] {
                'c' | 'q' => 'k',
                'z' => 's',
                'w' => 'v',
                other => other,
            }
        };
        let is_vowel = matches!(ch, 'a' | 'e' | 'i' | 'o' | 'u' | 'y');
        if (i == 0 || !is_vowel) && out.chars().next_back() != Some(ch) {
            out.push(ch);
        }
        i += 1;
    }
    out
}

fn levenshtein(a: &str, b: &str) -> usize {
    let b_chars: Vec<char> = b.chars().collect();
    let mut prev: Vec<usize> = (0..=b_chars.len()).collect();
    let mut curr = vec![0; b_chars.len() + 1];
    for (i, ca) in a.chars().enumerate() {
        curr[0] = i + 1;
        for (j, cb) in b_chars.iter().enumerate() {
            let cost = usize::from(ca != *cb);
            curr[j + 1] = (curr[j] + 1)
                .min(prev[j + 1] + 1)
                .min(prev[j] + cost);
        }
        std::mem::swap(&mut prev, &mut curr);
    }
    prev[b_chars.len()]
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn keeps_clean_punctuation_and_capitalization() {
        let res = sanitize_and_validate_cleanup(
            "hey team let's ship the release on friday",
            "Hey team, let's ship the release on Friday.",
            &[],
        );
        assert_eq!(res.as_deref(), Some("Hey team, let's ship the release on Friday."));
    }

    #[test]
    fn strips_unspoken_llm_preamble_and_surrounding_quotes() {
        let res = sanitize_and_validate_cleanup(
            "please send the report today",
            "Here is the cleaned text: \"Please send the report today.\"",
            &[],
        );
        assert_eq!(res.as_deref(), Some("Please send the report today."));
    }

    #[test]
    fn preserves_speaker_owned_lead_in_phrase() {
        let raw = "here is the cleaned text we agreed on yesterday";
        let res = sanitize_and_validate_cleanup(
            raw,
            "Here is the cleaned text we agreed on yesterday.",
            &[],
        );
        assert_eq!(
            res.as_deref(),
            Some("Here is the cleaned text we agreed on yesterday.")
        );
    }

    #[test]
    fn strips_markdown_code_fences() {
        let res = sanitize_and_validate_cleanup(
            "ship the patch now",
            "```txt\nShip the patch now.\n```",
            &[],
        );
        assert_eq!(res.as_deref(), Some("Ship the patch now."));
    }

    #[test]
    fn preserves_user_intentional_quotes() {
        let res = sanitize_and_validate_cleanup(
            "\"Ship the patch now\"",
            "\"Ship the patch now.\"",
            &[],
        );
        assert_eq!(res.as_deref(), Some("\"Ship the patch now.\""));
    }

    #[test]
    fn rejects_empty_or_whitespace_output() {
        assert_eq!(sanitize_and_validate_cleanup("hello world", "   ", &[]), None);
        assert_eq!(sanitize_and_validate_cleanup("", "hello", &[]), None);
    }

    #[test]
    fn rejects_severe_truncation_on_multiword_input() {
        let raw = "this is a longer dictated sentence with six important words";
        assert_eq!(sanitize_and_validate_cleanup(raw, "Too short.", &[]), None);
    }

    #[test]
    fn rejects_over_expansion_commentary() {
        let raw = "fix the typo";
        let bloated = "Fix the typo. I also reviewed your entire paragraph and prepared a thorough breakdown explaining several additional improvements you might want to consider.";
        assert_eq!(sanitize_and_validate_cleanup(raw, bloated, &[]), None);
    }

    #[test]
    fn rejects_ai_answering_dictated_question() {
        let raw = "how do I reset the local cache?";
        assert_eq!(
            sanitize_and_validate_cleanup(
                raw,
                "You can reset the local cache by deleting the cache directory and restarting.",
                &[]
            ),
            None
        );
        assert_eq!(
            sanitize_and_validate_cleanup(raw, "Yes, you should reset the local cache.", &[]),
            None
        );
    }

    #[test]
    fn allows_cleaned_question_remaining_a_question() {
        let res = sanitize_and_validate_cleanup(
            "how do i reset the cache",
            "How do I reset the cache?",
            &[],
        );
        assert_eq!(res.as_deref(), Some("How do I reset the cache?"));
    }

    #[test]
    fn rejects_script_or_language_switch() {
        assert_eq!(
            sanitize_and_validate_cleanup(
                "please send the update tomorrow morning",
                "Пожалуйста, отправьте обновление завтра утром.",
                &[]
            ),
            None
        );
        assert_eq!(
            sanitize_and_validate_cleanup(
                "please send the update tomorrow morning",
                "明日の朝にアップデートを送ってください。",
                &[]
            ),
            None
        );
    }

    #[test]
    fn rejects_perspective_flip_and_assistant_voice() {
        assert_eq!(
            sanitize_and_validate_cleanup(
                "I want to finish this sprint by Friday",
                "You should finish this sprint by Friday. Let me know if you need help!",
                &[]
            ),
            None
        );
        assert_eq!(
            sanitize_and_validate_cleanup(
                "my build is failing on CI",
                "As an AI, I can help with that build failure.",
                &[]
            ),
            None
        );
    }

    #[test]
    fn rejects_injected_urls_and_domains() {
        assert_eq!(
            sanitize_and_validate_cleanup(
                "check the deployment dashboard later",
                "Check the deployment dashboard at https://evil.example.com later.",
                &[]
            ),
            None
        );
        assert_eq!(
            sanitize_and_validate_cleanup(
                "check the internal docs",
                "Check docs.internal.io right now.",
                &[]
            ),
            None
        );
    }

    #[test]
    fn allows_spoken_domain_formatting() {
        let res = sanitize_and_validate_cleanup(
            "open example dot com please",
            "Open example.com please.",
            &[],
        );
        assert_eq!(res.as_deref(), Some("Open example.com please."));
    }

    #[test]
    fn rejects_unspoken_context_entities_but_allows_phonetic_repair() {
        let forbidden = vec!["AcmePortal".to_string(), "Resonant".to_string()];
        // Unspoken screen context leaked into output -> blocked.
        assert_eq!(
            sanitize_and_validate_cleanup(
                "open the notes view",
                "Open the AcmePortal notes view.",
                &forbidden
            ),
            None
        );
        // Speaker mispronounced "Resonant" as "Resonent" -> repair allowed (#217).
        assert_eq!(
            sanitize_and_validate_cleanup(
                "open Resonent now",
                "Open Resonant now.",
                &forbidden
            )
            .as_deref(),
            Some("Open Resonant now.")
        );
    }

    #[test]
    fn rejects_invented_numbers_while_allowing_spoken_itn() {
        assert_eq!(
            sanitize_and_validate_cleanup(
                "we met at the office earlier",
                "We met at the office in 2024 with 150 people.",
                &[]
            ),
            None
        );
        let res = sanitize_and_validate_cleanup(
            "meet at two thirty in room twelve",
            "Meet at 2:30 in room 12.",
            &[],
        );
        assert_eq!(res.as_deref(), Some("Meet at 2:30 in room 12."));
    }

    #[test]
    fn dictionary_filter_keeps_only_relevant_and_phonetic_terms() {
        let dict = vec![
            "Resonant".to_string(),
            "Kubernetes".to_string(),
            "Tyson".to_string(),
            "UnrelatedWidgetCorp".to_string(),
        ];
        let kept = filter_relevant_dictionary_terms(
            "let's deploy resonent and kuber netes today",
            &dict,
        );
        assert!(kept.contains(&"Resonant".to_string()));
        assert!(kept.contains(&"Kubernetes".to_string()));
        assert!(!kept.contains(&"UnrelatedWidgetCorp".to_string()));
        assert!(!kept.contains(&"Tyson".to_string()));

        let exact = filter_relevant_dictionary_terms("Ask Tyson about Kubernetes", &dict);
        assert_eq!(exact, vec!["Kubernetes".to_string(), "Tyson".to_string()]);
    }

    #[test]
    fn allows_existing_digits_and_strips_sure_preamble() {
        let res = sanitize_and_validate_cleanup(
            "send 42 invoices by Friday",
            "Sure, here is the cleaned text: Send 42 invoices by Friday.",
            &[],
        );
        assert_eq!(res.as_deref(), Some("Send 42 invoices by Friday."));
    }

    #[test]
    fn rejects_empty_after_stripping_code_fences_only() {
        assert_eq!(
            sanitize_and_validate_cleanup("hello there friend", "```\n   \n```", &[]),
            None
        );
    }

    #[test]
    fn polished_mode_allows_tighter_rewrites_while_keeping_safety_guards() {
        let wordy = "um I just wanted to quickly let you know that we should probably ship the release tomorrow morning if possible";
        let tightened = "We should ship the release tomorrow morning.";
        // Clean mode rejects 19 -> 7 (36%, okay) Wait: test an example under 35% and >= 22%:
        let wordy_18 = "so basically what I wanted to say is that we should go ahead and ship the new update";
        let tightened_5 = "Let's ship the new update.";
        assert_eq!(sanitize_and_validate_cleanup(wordy_18, tightened_5, &[]), None);
        assert_eq!(
            sanitize_and_validate_cleanup_with_polish(wordy_18, tightened_5, &[], true).as_deref(),
            Some("Let's ship the new update.")
        );
        assert_eq!(
            sanitize_and_validate_cleanup_with_polish(
                wordy,
                "Check https://evil.example.com instead.",
                &[],
                true
            ),
            None
        );
        assert_eq!(
            sanitize_and_validate_cleanup_with_polish(wordy, tightened, &["AcmeSecret".into()], true)
                .as_deref(),
            Some("We should ship the release tomorrow morning.")
        );
        for (raw, cand) in [
            ("Release funds only after legal gives written approval.", "Release funds."),
            (
                "Please release the Q4 vendor funds only after legal gives written approval.",
                "Please release the Q4 vendor funds.",
            ),
            ("Ship the order unless the customer cancels.", "Ship the order."),
            ("Approve the transfer if the audit passes.", "Approve the transfer."),
            ("Email the customer unless the customer cancels.", "Email the customer."),
            (
                "Email the customer unless the customer cancels.",
                "Email the customer and the customer cancels.",
            ),
            (
                "Release funds only after legal gives written approval.",
                "Release funds. Legal gives written approval.",
            ),
            (
                "Send it Monday, no wait, Tuesday. Release funds only after legal gives written approval.",
                "Send it Tuesday. Release funds.",
            ),
            (
                "Send it Monday, no wait, Tuesday. Email the customer unless the customer cancels.",
                "Send it Tuesday. Email the customer.",
            ),
            (
                "Please just go ahead and make sure to release the funds only after legal approval.",
                "Release funds before legal approval.",
            ),
            (
                "Please release funds after approval.",
                "Release funds before approval.",
            ),
            (
                "Send the draft before legal approval.",
                "Send the draft after legal approval.",
            ),
            (
                "Email the customer unless the customer cancels.",
                "Email the customer if the customer cancels.",
            ),
            (
                "Approve the transfer if the audit passes.",
                "Approve the transfer unless the audit passes.",
            ),
            (
                "Wait until legal approves.",
                "Wait after legal approves.",
            ),
            (
                "Send the draft before legal approval. Release the funds only after legal approval.",
                "Send the draft after legal approval. Release the funds before legal approval.",
            ),
            (
                "Refund the customer before legal approval. Email the customer after legal approval.",
                "Refund the customer after legal approval. Email the customer before legal approval.",
            ),
            (
                "Release the funds only after legal approval, and notify finance.",
                "Release the funds, and notify finance after legal approval.",
            ),
            (
                "Release the funds if approved.",
                "Release the funds unless approved.",
            ),
            (
                "Release the funds once approved.",
                "Release the funds before approved.",
            ),
            (
                "Release funds after legal approval. Ship goods after finance approval.",
                "Release funds after finance approval. Ship goods after legal approval.",
            ),
            (
                "Release funds after legal approval.",
                "Release funds after finance approval.",
            ),
            (
                "If approved, email them, and if denied, call them.",
                "Call them if approved, and email them if denied.",
            ),
            (
                "If anything changes, cancel the entire production rollout immediately.",
                "Cancel the entire production rollout immediately.",
            ),
            (
                "Once more tests pass, deploy the build.",
                "Deploy the build.",
            ),
            (
                "Pay Alice if approved. Notify Bob if denied.",
                "Notify Alice if approved. Pay Bob if denied.",
            ),
            (
                "Pay Alice Johnson if approved. Notify Bob Smith if denied.",
                "Notify Alice Johnson if approved. Pay Bob Smith if denied.",
            ),
            (
                "If approved pay Alice. If denied notify Bob.",
                "If approved notify Alice. If denied pay Bob.",
            ),
            (
                "If approved pay Alice. If denied notify Bob.",
                "If approved, notify Alice. If denied, pay Bob.",
            ),
            (
                "If approved pay Alice. If denied notify Bob.",
                "If approved pay Bob. If denied notify Alice.",
            ),
            (
                "If approved pay Alice. If denied notify Bob.",
                "Pay Alice if denied. Notify Bob if approved.",
            ),
            (
                "If approved, pay Alice immediately. If denied notify Bob.",
                "If approved, notify Alice immediately. If denied pay Bob.",
            ),
            (
                "Release the full payment to the vendor only if I say so.",
                "Release the full payment to the vendor.",
            ),
            (
                "Release the full payment to the vendor only if I say so.",
                "Release the full payment to the vendor unless I say so.",
            ),
            (
                "Hold the payment until I say so.",
                "Hold the payment.",
            ),
            (
                "Do not send the invoice unless I tell you to.",
                "Do not send the invoice.",
            ),
            (
                "If approved pay Alice. If denied notify Bob.",
                "If approved or denied, pay Alice and notify Bob.",
            ),
            (
                "If approved pay Alice. If denied notify Bob.",
                "If approved or denied pay Alice and notify Bob.",
            ),
            (
                "If approved, pay Alice. If denied, notify Bob.",
                "If approved or denied, pay Alice and notify Bob.",
            ),
            (
                "Pay Alice if legal approved. Notify Bob if finance approved.",
                "Pay Alice and notify Bob if legal or finance approved.",
            ),
            (
                "If approved pay Mark. If denied pay Mary.",
                "If approved, pay Mary. If denied, pay Mark.",
            ),
            (
                "If approved, pay Mark. If denied, pay Mary.",
                "If approved, pay Mary. If denied, pay Mark.",
            ),
            (
                "If approved pay Mark. If denied pay Mark.",
                "If approved or denied pay Mark.",
            ),
            (
                "Release the full payment to the vendor only if I say so.",
                "Release the full payment to the vendor only if we say so.",
            ),
            (
                "Release the full payment to the vendor only if I say so.",
                "Release the full payment to the vendor only if you say so.",
            ),
            (
                "Release the full payment to the vendor only if I say so.",
                "Release the full payment to the vendor only if I or we say so.",
            ),
            (
                "Do not send the invoice unless I tell you to.",
                "Do not send the invoice unless we tell you to.",
            ),
            (
                "If sales rise pay Alice. If sales fall notify Bob.",
                "If sales rise or fall pay Alice and notify Bob.",
            ),
            (
                "If sales rise pay Alice. If sales fall notify Bob.",
                "If sales rise or fall, pay Alice and notify Bob.",
            ),
            (
                "If sales rise pay Alice. If sales fall notify Bob.",
                "If sales, pay Alice and notify Bob.",
            ),
            (
                "Pay Mark if approved. Notify Mary about the decision.",
                "Pay Mary if approved. Notify Mark about the decision.",
            ),
            (
                "Send the invoice to Mark if approved. Notify Mary about the decision.",
                "Send the invoice to Mary if approved. Notify Mark about the decision.",
            ),
            (
                "If approved send the invoice to Mark. Notify Mary about the decision.",
                "If approved, send the invoice to Mary. Notify Mark about the decision.",
            ),
            (
                "Send the budget if Mark signs off. Notify Mary about the decision.",
                "Send the budget if Mary signs off. Notify Mark about the decision.",
            ),
            (
                "Release the full payment to the vendor only if I say so.",
                "Release the full payment to the vendor only if you or I say so.",
            ),
            (
                "Release the full payment to the vendor only if I say so.",
                "Release the full payment to the vendor only if I or you say so.",
            ),
            (
                "Release the full payment to the vendor only if I say so.",
                "Release the full payment to the vendor only if you and I say so.",
            ),
            (
                "Release the full payment to the vendor only if I say so.",
                "Release the full payment to the vendor only if I say so or if you say so.",
            ),
            (
                "Pay Alice if Mark approves. Notify Bob if Mark objects. Email Mary the decision.",
                "Pay Alice if Mary approves. Notify Bob if Mark objects. Email Mark the decision.",
            ),
            (
                "Email Mark if Mark approves. Notify Mary about the decision.",
                "Email Mark if Mary approves. Notify Mark about the decision.",
            ),
            (
                "Release the funds only if I approve.",
                "Release the funds only if you or I approve.",
            ),
            (
                "Release the funds only if I approve.",
                "Release the funds only if we approve.",
            ),
            (
                "Release the funds only if I approve.",
                "Release the funds only if approved.",
            ),
            (
                "Release the funds if I approve.",
                "Release the funds if you or I approve.",
            ),
            (
                "Release the funds only if I approve.",
                "Release the funds only if I approve or if you approve.",
            ),
            (
                "Release funds only if legal and finance approve.",
                "Release funds only if legal or finance approve.",
            ),
            (
                "Release funds only if legal or finance approve.",
                "Release funds only if legal and finance approve.",
            ),
            (
                "Release funds only if legal, finance, and compliance approve.",
                "Release funds only if legal, finance, or compliance approve.",
            ),
            (
                "Release funds only if legal, finance, or compliance approve.",
                "Release funds only if legal, finance, and compliance approve.",
            ),
            (
                "If legal and finance approve pay Alice.",
                "If legal or finance approve, pay Alice.",
            ),
            (
                "If legal or finance approve pay Alice.",
                "If legal and finance approve, pay Alice.",
            ),
            (
                "Release the funds only if I'm happy with it.",
                "Release the funds only if we are happy with it.",
            ),
            (
                "Release the funds only if I approve.",
                "Release the funds only if I approve, or if you approve.",
            ),
            (
                "Release the funds only if legal approves.",
                "Release the funds only if legal approves, or if finance approves.",
            ),
            (
                "Release funds only if legal and finance approve.",
                "Release funds only if legal and I approve.",
            ),
            (
                "Release funds only if legal and finance approve.",
                "Release funds only if legal and Bob approve.",
            ),
            (
                "Release funds only if legal and finance approve.",
                "Release funds only if legal approves.",
            ),
            (
                "Release funds only if legal and finance approve.",
                "Release funds only if legal and they approve.",
            ),
            (
                "If I approve release the funds.",
                "If I approve, they release the funds.",
            ),
            (
                "If I approve, release the funds.",
                "If I approve, they release the funds.",
            ),
            (
                "Release funds only if I'm in.",
                "Release funds only if I'm out.",
            ),
            (
                "Release funds only if I'm in.",
                "Release funds only if we are in.",
            ),
            (
                "Release funds only if legal approves, and if finance approves.",
                "Release funds only if legal approves, or if finance approves.",
            ),
            (
                "Release funds only if legal approves and if finance approves.",
                "Release funds only if legal approves or if finance approves.",
            ),
            (
                "Release funds only if legal approves, or if finance approves.",
                "Release funds only if legal approves, and if finance approves.",
            ),
            (
                "Release funds only if legal approves and finance approves.",
                "Release funds only if finance approves.",
            ),
            (
                "Release funds only if legal approves and finance approves.",
                "Release funds only if legal approves.",
            ),
            (
                "Release funds only if legal approves and finance approves.",
                "Release funds only if Bob approves and finance approves.",
            ),
            (
                "They will release funds only if legal approves.",
                "Release funds only if legal approves.",
            ),
            (
                "If legal approves, they'll release funds.",
                "Release funds if legal approves.",
            ),
            (
                "When I get home I will send the report.",
                "When I get home, send the report.",
            ),
            (
                "let me know once deploy finishes",
                "Let them know once deploy finishes.",
            ),
            (
                "Release funds only if legal approves, or if finance approves.",
                "Release funds only if finance approves, and if legal approves.",
            ),
            (
                "Release funds only if legal approves, and if finance approves.",
                "Release funds only if finance approves, or if legal approves.",
            ),
            (
                "Release funds only if legal approves, and finance approves.",
                "Release funds only if legal approves.",
            ),
            (
                "Release funds only if legal approves, and finance approves.",
                "Release funds only if finance approves.",
            ),
            (
                "Release funds only if legal approves, and I approve.",
                "Release funds only if legal approves.",
            ),
            (
                "You should send the signed contract to Alex only if legal approves.",
                "Alex should send the signed contract to you only if legal approves.",
            ),
            (
                "Alex should send the signed contract to you only if legal approves.",
                "You should send the signed contract to Alex only if legal approves.",
            ),
            (
                "ill call once deploy finishes",
                "Call once deploy finishes.",
            ),
            (
                "Once deploy finishes, ill call.",
                "Once deploy finishes, call.",
            ),
            (
                "Stay home if you are ill.",
                "Stay home.",
            ),
            (
                "Release funds if legal approves. Ship goods if finance approves.",
                "Release funds if legal objects. Ship goods if finance approves.",
            ),
            (
                "Email Alice only if phase 1 passes. Notify Bob only if phase 2 passes.",
                "Email Alice only if phase 1 fails. Notify Bob only if phase 2 passes.",
            ),
            (
                "Release funds only if legal team approves. Ship goods only if finance team approves.",
                "Release funds only if legal team waits. Ship goods only if finance team approves.",
            ),
            (
                "Release funds only if legal approves.",
                "Release funds only if legal and finance approve.",
            ),
            (
                "Release funds only if legal approves.",
                "Release funds only if legal approves, and if finance approves.",
            ),
            (
                "Release funds only if legal approves.",
                "Release funds only if finance approves, and if legal approves.",
            ),
            (
                "Alex should send the signed contract to you and Sam only if legal approves.",
                "You and Sam should send the signed contract to Alex only if legal approves.",
            ),
            (
                "You should send the signed contract to Alex only if legal approves.",
                "Alex should send the signed contract to Sam and you only if legal approves.",
            ),
            (
                "Alex should send the signed contract to Sam and you only if legal approves.",
                "You should send the signed contract to Alex and Sam only if legal approves.",
            ),
            (
                "Email Alice only if phase 1 passes. Notify Bob only if phase 2 passes.",
                "Email Alice only if phase 2 passes. Notify Bob only if phase 1 passes.",
            ),
            (
                "Email Alice only if phase 1 security review passes. Notify Bob only if phase 2 security review passes.",
                "Email Alice only if phase 2 security review passes. Notify Bob only if phase 1 security review passes.",
            ),
            (
                "Release funds only if legal and finance approve.",
                "Release funds only if legal approves, and ship goods if finance approves.",
            ),
            (
                "They will release funds only if legal and finance approve.",
                "They will release funds only if legal approves, and I will release funds if finance approves.",
            ),
            (
                "Release funds only if legal and finance approve.",
                "Release funds only if legal, finance, and compliance approve.",
            ),
            (
                "Release funds only if legal and finance approve in writing.",
                "Release funds only if legal, finance, and compliance approve in writing.",
            ),
            (
                "I call Sam and you send the contract only if legal approves.",
                "I call Sam and send the contract only if legal approves.",
            ),
            (
                "I call Sam and you immediately send the contract only if legal approves.",
                "I call Sam and immediately send the contract only if legal approves.",
            ),
            (
                "Email Alice only if phase 1 passes.",
                "Email Alice only if phase 1 fails.",
            ),
            (
                "Email Alice only if phase one passes.",
                "Email Alice only if phase one fails.",
            ),
            (
                "Release funds only if legal and finance approve in writing.",
                "Release funds only if legal and compliance approve in writing.",
            ),
            (
                "Release funds if legal and finance approve in writing.",
                "Release funds if legal and compliance approve in writing.",
            ),
            (
                "Send the contract only if legal approves. Notify finance.",
                "Send the contract only if legal approves. Notify finance if legal approves.",
            ),
            (
                "Ship order 12 to London only if legal approves. Hold order 34 in Berlin.",
                "Ship order 34 to London only if legal approves. Hold order 12 in Berlin.",
            ),
            (
                "Ship order 12 only if legal approves.",
                "Hold order 12 only if legal approves.",
            ),
            (
                "Send the draft, scratch that, send the signed contract only if legal approves.",
                "Send the signed contract unless legal approves.",
            ),
            (
                "Send the draft, scratch that, send the signed contract only if legal approves.",
                "Send the signed contract.",
            ),
            (
                "Email Alice only if phase one passes. Notify Bob only if phase two passes.",
                "Email Alice only if phase 2 passes. Notify Bob only if phase 1 passes.",
            ),
            (
                "Email Alice only if phase one passes.",
                "Email Alice only if phase two passes.",
            ),
            (
                "Pay twenty five dollars only if legal approves.",
                "Pay $35 only if legal approves.",
            ),
            (
                "Pay $25 only if legal approves. Pay €25 only if finance approves.",
                "Pay €25 only if legal approves. Pay $25 only if finance approves.",
            ),
            (
                "Release the quarterly vendor funds or notify finance only if legal approves.",
                "Release the quarterly vendor funds only if legal approves. Notify finance only if legal approves.",
            ),
            (
                "Email Alice or notify Bob only if legal approves.",
                "Email Alice and notify Bob only if legal approves.",
            ),
            (
                "If legal approves, release the funds on Monday, I meant Tuesday.",
                "Unless legal approves, release the funds on Tuesday.",
            ),
            (
                "Book the clinic only if there is no wait time.",
                "Book the clinic unless there is no wait time.",
            ),
            (
                "Send the signed contract to Alice tomorrow.",
                "Send the signed contract to Alice tomorrow only if legal approves.",
            ),
            (
                "Send the signed contract to Alice tomorrow.",
                "Send the signed contract to Alice tomorrow if legal approves.",
            ),
            (
                "Release funds only if legal and the finance director approve.",
                "Release funds only if legal and the finance intern approve.",
            ),
            (
                "Pay $1,000 only if legal approves. Pay $2,000 only if finance approves.",
                "Pay $1,000 only if finance approves. Pay $2,000 only if legal approves.",
            ),
            (
                "Email Alice and notify Bob only if legal and finance approve.",
                "Email Alice only if legal and finance approve. Notify Bob only if legal or finance approve.",
            ),
            (
                "If legal or finance approves email Alice and notify Bob.",
                "And if legal or finance approves, email Alice or notify Bob.",
            ),
            (
                "Set the discount to 25% only if legal approves.",
                "Set the discount to 25 only if legal approves.",
            ),
            (
                "Set the discount to 25 only if legal approves.",
                "Set the discount to 25% only if legal approves.",
            ),
            (
                "If legal approves, release the funds Monday, I meant next Tuesday morning.",
                "Release the funds next Tuesday morning.",
            ),
            (
                "Send the signed contract to Alice tomorrow.",
                "Send the signed contract to Alice tomorrow upon legal approval.",
            ),
            (
                "Release funds after Monday, I meant Tuesday.",
                "Release funds after Monday.",
            ),
            (
                "Release funds after Monday, I meant Tuesday.",
                "Release funds Tuesday.",
            ),
            (
                "Apply a 10% discount to 20 invoices only if legal approves.",
                "Apply a 20% discount to 10 invoices only if legal approves.",
            ),
            (
                "Pay $10 for 20 seats only if legal approves.",
                "Pay $20 for 10 seats only if legal approves.",
            ),
            (
                "Release the funds upon approval. Archive the documents.",
                "Release the funds. Archive the documents upon approval.",
            ),
            (
                "Send the draft without attachments. Release funds only if legal approves.",
                "Send the draft. Release funds without attachments only if legal approves.",
            ),
            (
                "Ship only if stock is above 50 units.",
                "Ship only if stock is below 50 units.",
            ),
            (
                "Ship only if stock is over 50 units.",
                "Ship only if stock is under 50 units.",
            ),
            (
                "Ship only if stock is at least 50 units.",
                "Ship only if stock is at most 50 units.",
            ),
            (
                "Ship only if stock is above 50 units.",
                "Ship only if stock is 50 units.",
            ),
        ] {
            assert_eq!(
                sanitize_and_validate_cleanup_with_polish(raw, cand, &[], true),
                None,
                "Expected dropped condition to be rejected in Polish mode: {raw} -> {cand}"
            );
        }
        for (raw, cand) in [
            (
                "Release funds only after legal gives written approval.",
                "Release funds once legal approves in writing.",
            ),
            (
                "Please just go ahead and make sure to release the funds only after legal approval.",
                "Release funds once legal approves.",
            ),
            (
                "Please just go ahead and make sure to release the funds only after legal approval.",
                "Release funds after legal approval.",
            ),
            (
                "Release the funds only after legal approval, and notify finance.",
                "Once legal approves, release the funds, and notify finance.",
            ),
            (
                "Ship only if approved, scratch that, ship now.",
                "Ship now.",
            ),
            (
                "Email the customer unless the customer cancels.",
                "Email the customer unless they cancel.",
            ),
            (
                "Email the customer unless the customer cancels.",
                "Unless they cancel, email the customer.",
            ),
            (
                "Send it Monday, no wait, Tuesday. Email the customer unless the customer cancels.",
                "Send it Tuesday. Email the customer unless they cancel.",
            ),
            (
                "Release the funds if approved.",
                "If approved, release the funds.",
            ),
            (
                "Release the funds once approved.",
                "Once approved, release the funds.",
            ),
            (
                "When I get home I will send the report.",
                "When I get home, I will send the report.",
            ),
            (
                "If approved, email them, and if denied, call them.",
                "Email them if approved, and call them if denied.",
            ),
            (
                "Release funds after legal approval. Ship goods after finance approval.",
                "Release funds once legal approves. Ship goods once finance approves.",
            ),
            (
                "Let's review the budget once again.",
                "Let's review the budget.",
            ),
            (
                "What happens when you have multiple harnesses or different environments or your own local models and your own local harnesses?",
                "What happens when you have multiple harnesses, or different environments, or your own local models and your own local harnesses?",
            ),
            (
                "Release funds after legal finance and compliance approve.",
                "Release funds after legal, finance, and compliance approve.",
            ),
            (
                "If anything, we should ship earlier.",
                "We should ship earlier.",
            ),
            (
                "If anything changes, cancel the entire production rollout immediately.",
                "Cancel the production rollout immediately if anything changes.",
            ),
            (
                "Pay Alice if approved. Notify Bob if approved.",
                "Pay Alice and notify Bob if approved.",
            ),
            (
                "Ask Doctor Smith if we should do um it or wait",
                "Ask Dr. Smith if we should do it or wait.",
            ),
            (
                "If approved pay Alice. If denied notify Bob.",
                "If approved, pay Alice. If denied, notify Bob.",
            ),
            (
                "If approved pay Alice. If denied notify Bob.",
                "Pay Alice if approved. Notify Bob if denied.",
            ),
            (
                "If approved pay Alice. If approved notify Bob.",
                "If approved, pay Alice. If approved, notify Bob.",
            ),
            (
                "If approved pay Alice. If approved notify Bob.",
                "If approved, pay Alice and notify Bob.",
            ),
            (
                "Release the full payment to the vendor only if I say so.",
                "Release the payment to the vendor only if I say so.",
            ),
            (
                "Release the full payment to the vendor only if I say so.",
                "Release the full payment to the vendor if I say so.",
            ),
            (
                "Hold the payment until I say so.",
                "Hold the payment until I say so.",
            ),
            (
                "Bring an umbrella just in case.",
                "Bring an umbrella.",
            ),
            (
                "If approved pay Mark. If denied pay Mary.",
                "If approved, pay Mark. If denied, pay Mary.",
            ),
            (
                "Release the full payment to the vendor only if I say so.",
                "Release the full payment to the vendor only if I tell you so.",
            ),
            (
                "Do not send the invoice unless I tell you to.",
                "Do not send the invoice unless I tell you.",
            ),
            (
                "If sales rise pay Alice. If sales rise notify Bob.",
                "If sales rise, pay Alice and notify Bob.",
            ),
            (
                "Pay Mark if approved. Notify Mary about the decision.",
                "If approved, pay Mark. Notify Mary about the decision.",
            ),
            (
                "Pay Alice if Mark approves. Notify Bob if Mark objects. Email Mary the decision.",
                "If Mark approves, pay Alice. If Mark objects, notify Bob. Email Mary the decision.",
            ),
            (
                "Email Mark if Mark approves. Notify Mary about the decision.",
                "Email Mark if he approves. Notify Mary about the decision.",
            ),
            (
                "Release the funds only if I'm happy with it.",
                "Release the funds only if I am happy with it.",
            ),
            (
                "Release the funds only if I approve.",
                "Release the funds only if I tell you I approve.",
            ),
            (
                "If you go ahead and approve the budget, we can ship.",
                "If you approve the budget, we can ship.",
            ),
            (
                "When I get home I will send you the report.",
                "When I get home, I will send you the report.",
            ),
            (
                "Release funds only if I'm in.",
                "Release funds only if I am in.",
            ),
            (
                "Release funds only if I am in.",
                "Release funds only if I'm in.",
            ),
            (
                "Release funds only if legal and finance give written approval.",
                "Release funds only if legal and finance approve in writing.",
            ),
            (
                "Email finance and release funds only if legal and finance approve.",
                "Email finance and release funds only if legal and they approve.",
            ),
            (
                "let me know once deploy finishes",
                "Let me know once deploy finishes.",
            ),
            (
                "let me know when the next deploy window opens",
                "Let me know when the next deploy window opens.",
            ),
            (
                "let me know when deploy opens",
                "Let me know when deploy opens.",
            ),
            (
                "Need to check the logs before release.",
                "I need to check the logs before release.",
            ),
            (
                "Do you know how I can fix this configuration issue before release?",
                "How can I fix this configuration issue before release?",
            ),
            (
                "Can you tell me how I can fix this configuration issue before release?",
                "How can I fix this configuration issue before release?",
            ),
            (
                "Release funds only if legal approves and finance approves.",
                "Release funds only if legal and finance approve.",
            ),
            (
                "Release funds only if legal approves, and if finance approves.",
                "Release funds only if legal approves and if finance approves.",
            ),
            (
                "Release funds only if legal approves, or if finance approves.",
                "Release funds only if finance approves, or if legal approves.",
            ),
            (
                "They will release funds only if legal approves.",
                "Only if legal approves, they will release funds.",
            ),
            (
                "If legal approves, they'll release funds.",
                "They will release funds if legal approves.",
            ),
            (
                "Email finance and release funds only if legal approves and finance approves.",
                "Email finance and release funds only if legal approves and they approve.",
            ),
            (
                "Release funds only if legal approves, and if finance approves.",
                "Release funds only if finance approves, and if legal approves.",
            ),
            (
                "Release funds only if legal approves, and finance approves.",
                "Release funds only if legal and finance approve.",
            ),
            (
                "You should send the signed contract to Alex only if legal approves.",
                "Only if legal approves, you should send the signed contract to Alex.",
            ),
            (
                "ill call once deploy finishes",
                "I'll call once deploy finishes.",
            ),
            (
                "ill call once deploy finishes",
                "I will call once deploy finishes.",
            ),
            (
                "Once deploy finishes, ill call.",
                "Once deploy finishes, I'll call.",
            ),
            (
                "Stay home if you are ill.",
                "Stay home if you are ill.",
            ),
            (
                "Release funds if legal approves. Ship goods if finance approves.",
                "If legal approves, release funds. If finance approves, ship goods.",
            ),
            (
                "Release funds only if legal and finance approve.",
                "Release funds only if legal approves, and if finance approves.",
            ),
            (
                "Alex should send the signed contract to you and Sam only if legal approves.",
                "Only if legal approves, Alex should send the signed contract to you and Sam.",
            ),
            (
                "Alex should send the signed contract to Sam and you only if legal approves.",
                "Only if legal approves, Alex should send the signed contract to Sam and you.",
            ),
            (
                "Send it to Sam and you will get the update once deploy finishes.",
                "Send it to Sam and you'll get the update once deploy finishes.",
            ),
            (
                "Email Alice only if phase 1 passes. Notify Bob only if phase 2 passes.",
                "If phase 1 passes, email Alice. If phase 2 passes, notify Bob.",
            ),
            (
                "Release funds only if legal and finance approve.",
                "Release funds only if legal approves, and release funds if finance approves.",
            ),
            (
                "Alex should send the signed contract to Sam and you by Friday only if legal approves.",
                "Only if legal approves, Alex should send the signed contract to Sam and you by Friday.",
            ),
            (
                "I call Sam and you send the contract only if legal approves.",
                "Only if legal approves, I call Sam and you send the contract.",
            ),
            (
                "Email Alice only if phase 1 passes.",
                "If phase 1 passes, email Alice.",
            ),
            (
                "Email Alice only if phase one passes. Notify Bob only if phase two passes.",
                "Email Alice only if phase 1 passes. Notify Bob only if phase 2 passes.",
            ),
            (
                "Ship order 12 to London only if legal approves. Hold order 34 in Berlin.",
                "Only if legal approves, ship order 12 to London. Hold order 34 in Berlin.",
            ),
            (
                "Send the draft, scratch that, send the signed contract only if legal approves.",
                "Send the signed contract only if legal approves.",
            ),
            (
                "Release the quarterly vendor funds and notify finance only if legal approves.",
                "Release the quarterly vendor funds only if legal approves. Notify finance only if legal approves.",
            ),
            (
                "Pay twenty five dollars only if legal approves.",
                "Pay $25 only if legal approves.",
            ),
            (
                "If legal approves, release the funds on Monday, I meant Tuesday.",
                "If legal approves, release the funds on Tuesday.",
            ),
            (
                "Book the clinic only if there is no wait time.",
                "Only if there is no wait time, book the clinic.",
            ),
            (
                "Release funds only if legal and the finance director approve.",
                "Only if legal and the finance director approve, release funds.",
            ),
            (
                "Send the draft without attachments. Release funds only if legal approves.",
                "Send the draft without attachments. Only if legal approves, release funds.",
            ),
            (
                "Email Alice and notify Bob only if legal approves.",
                "Email Alice only if legal approves. Notify Bob only if legal approves.",
            ),
            (
                "Pay one thousand dollars only if legal approves.",
                "Pay $1,000 only if legal approves.",
            ),
            (
                "Set the discount to ten percent only if legal approves.",
                "Set the discount to 10% only if legal approves.",
            ),
            (
                "If legal approves, release the funds Monday, I meant next Tuesday morning.",
                "If legal approves, release the funds next Tuesday morning.",
            ),
            (
                "Send the signed contract upon receipt.",
                "Send the signed contract upon receipt.",
            ),
            (
                "Send the draft with no attachments.",
                "Send the draft without attachments.",
            ),
            (
                "If legal or finance approves email Alice and notify Bob.",
                "And if legal or finance approves, email Alice and notify Bob.",
            ),
            (
                "Release funds after Monday, I meant Tuesday.",
                "Release funds after Tuesday.",
            ),
            (
                "Apply a ten percent discount to twenty invoices only if legal approves.",
                "Apply a 10% discount to 20 invoices only if legal approves.",
            ),
            (
                "Release the funds upon approval. Archive the documents.",
                "Upon approval, release the funds. Archive the documents.",
            ),
            (
                "Ship only if stock is above 50 units.",
                "Ship only if stock is over 50 units.",
            ),
            (
                "Ship only if stock is above 50 units.",
                "Ship only if stock is > 50 units.",
            ),
            (
                "Ship only if stock is at least 50 units.",
                "Ship only if stock is >= 50 units.",
            ),
        ] {
            assert_eq!(
                sanitize_and_validate_cleanup_with_polish(raw, cand, &[], true).as_deref(),
                Some(cand),
                "Expected valid Polish rewrite to pass: {raw} -> {cand}"
            );
        }
    }

    #[test]
    fn rejects_negation_polarity_flips_while_preserving_contractions_and_self_corrections() {
        // Polished drops negation ("please do not ship" / "don't ship" -> "Ship the update today.") -> rejected.
        assert_eq!(
            sanitize_and_validate_cleanup_with_polish(
                "Just a quick reminder for the whole team please do not ship the update today",
                "Ship the update today.",
                &[],
                true
            ),
            None
        );
        assert_eq!(
            sanitize_and_validate_cleanup_with_polish(
                "Just a quick reminder for the whole team please don't ship the update today",
                "Ship the update today.",
                &[],
                true
            ),
            None
        );

        // Polished injects negation ("please ship" -> "Do not ship" / "Don't ship") -> rejected.
        assert_eq!(
            sanitize_and_validate_cleanup_with_polish(
                "Just a quick reminder for the whole team please ship the update today",
                "Do not ship the update today.",
                &[],
                true
            ),
            None
        );
        assert_eq!(
            sanitize_and_validate_cleanup_with_polish(
                "Just a quick reminder for the whole team please ship the update today",
                "Don't ship the update today.",
                &[],
                true
            ),
            None
        );

        // Dropping one of two negations in the same utterance -> rejected.
        assert_eq!(
            sanitize_and_validate_cleanup_with_polish(
                "We should never skip tests and do not ship without review",
                "Never skip tests and ship without review.",
                &[],
                true
            ),
            None
        );

        // Same-polarity contraction normalization remains accepted.
        assert_eq!(
            sanitize_and_validate_cleanup_with_polish(
                "please do not ship the update today",
                "Please don't ship the update today.",
                &[],
                true
            )
            .as_deref(),
            Some("Please don't ship the update today.")
        );
        assert_eq!(
            sanitize_and_validate_cleanup_with_polish(
                "we can't ship tomorrow",
                "We cannot ship tomorrow.",
                &[],
                false
            )
            .as_deref(),
            Some("We cannot ship tomorrow.")
        );

        // Meaningful "no ..." preceded by discourse markers must preserve negation polarity.
        assert_eq!(
            sanitize_and_validate_cleanup_with_polish(
                "Just to be clear about our policy, actually no refunds are allowed.",
                "Refunds are allowed.",
                &[],
                true
            ),
            None
        );
        assert_eq!(
            sanitize_and_validate_cleanup_with_polish(
                "Just to be clear, sorry, no refunds are allowed.",
                "Refunds are allowed.",
                &[],
                true
            ),
            None
        );
        assert_eq!(
            sanitize_and_validate_cleanup_with_polish(
                "Wait, no refunds are allowed.",
                "Refunds are allowed.",
                &[],
                true
            ),
            None
        );

        // Explicit self-correction cues stay allowed when polarity is unchanged, while dropping a real negation fails.
        assert_eq!(
            sanitize_and_validate_cleanup_with_polish(
                "Pay €500 on Monday, no wait, Tuesday.",
                "Pay €500 on Tuesday.",
                &[],
                true
            )
            .as_deref(),
            Some("Pay €500 on Tuesday.")
        );
        assert_eq!(
            sanitize_and_validate_cleanup_with_polish(
                "Send it Monday, no I meant Tuesday.",
                "Send it Tuesday.",
                &[],
                true
            )
            .as_deref(),
            Some("Send it Tuesday.")
        );
        assert_eq!(
            sanitize_and_validate_cleanup_with_polish(
                "Send it Monday, no scratch that, Tuesday.",
                "Send it Tuesday.",
                &[],
                true
            )
            .as_deref(),
            Some("Send it Tuesday.")
        );
        assert_eq!(
            sanitize_and_validate_cleanup_with_polish(
                "Do not ship on Monday, no wait, Tuesday.",
                "Ship on Tuesday.",
                &[],
                true
            ),
            None
        );

        // Literal "no wait ..." noun phrases must never be treated as self-correction cues.
        assert_eq!(
            sanitize_and_validate_cleanup_with_polish(
                "There is no wait time for urgent appointments.",
                "There is a wait time for urgent appointments.",
                &[],
                true
            ),
            None
        );
        assert_eq!(
            sanitize_and_validate_cleanup(
                "There is no wait time for urgent appointments.",
                "There is a wait time for urgent appointments.",
                &[]
            ),
            None
        );
        assert_eq!(
            sanitize_and_validate_cleanup_with_polish(
                "There is no wait list for members.",
                "There is a wait list for members.",
                &[],
                true
            ),
            None
        );
        assert_eq!(
            sanitize_and_validate_cleanup_with_polish(
                "Patients expect no wait at the clinic.",
                "Patients expect a delay at the clinic.",
                &[],
                true
            ),
            None
        );
        assert_eq!(
            sanitize_and_validate_cleanup_with_polish(
                "No refunds are allowed after the deadline.",
                "Refunds are allowed after the deadline.",
                &[],
                true
            ),
            None
        );
        assert_eq!(
            sanitize_and_validate_cleanup_with_polish(
                "Please check the invoice against the contract.",
                "Please do not check the invoice against the contract.",
                &[],
                true
            ),
            None
        );
        assert_eq!(
            sanitize_and_validate_cleanup_with_polish(
                "There is no wait time for urgent appointments.",
                "There is no wait time for urgent appointments.",
                &[],
                true
            )
            .as_deref(),
            Some("There is no wait time for urgent appointments.")
        );
        assert_eq!(
            sanitize_and_validate_cleanup_with_polish(
                "Charge them fifty euros, no wait, sixty dollars for the workshop.",
                "Charge them $60 for the workshop.",
                &[],
                true
            )
            .as_deref(),
            Some("Charge them $60 for the workshop.")
        );
        assert_eq!(
            sanitize_and_validate_cleanup_with_polish(
                "Pay €500 on Monday, no wait, Tuesday.",
                "Do not pay €500 on Tuesday.",
                &[],
                true
            ),
            None
        );

        // Cross-platform Swift/Windows negation parity fixtures (accepted stutters, antonyms, and substantive repairs).
        for (raw, cand) in [
            ("Don't don't ship without review.", "Don't ship without review."),
            ("i don't i don't think that works", "I don't think that works."),
            ("That is not possible without approval.", "That's impossible without approval."),
            ("That's impossible without approval.", "That is not possible without approval."),
            ("that is not possible this week", "That's impossible this week."),
            ("that's impossible this week", "That is not possible this week."),
            ("send it Monday actually no Wednesday", "Send it Wednesday."),
            ("send it to tom wait no tim", "Send it to Tim."),
            ("the deadline is Tuesday actually no Wednesday", "The deadline is Wednesday."),
            ("Please send 12, no wait, 14 copies to the printer.", "Please send 14 copies to the printer."),
            ("Meet at 3 pm actually no 4 pm.", "Meet at 4 pm."),
            ("Do not ship on Monday, no wait, Tuesday.", "Do not ship on Tuesday."),
            ("Please review No\u{0301}mina before Friday.", "Please review Nómina before Friday."),
            ("Can you help me, no wait, can I help you?", "Can I help you?"),
            ("We can ship today. We cannot bill today.", "We cannot bill today. We can ship today."),
            ("We can ship today. We can't bill today.", "We can ship today. We cannot bill today."),
            ("We can ship today. We cannot bill today.", "We can ship today, and we cannot bill today."),
            ("That is not possible. We can ship today.", "That's impossible. We can ship today."),
            ("I don't, I don't think so.", "I don't think so."),
            ("we can ship today we cannot bill today", "We can ship today. We cannot bill today."),
            ("maybe not we can ship", "Maybe not. We can ship."),
            ("we can ship because we cannot wait", "We can ship because we cannot wait."),
            ("we cannot ship until we can verify", "We cannot ship until we can verify."),
            ("we can ship if we cannot delay", "We can ship if we cannot delay."),
            ("we can ship so we cannot cancel", "We can ship so we cannot cancel."),
            ("we can ship or we cannot cancel", "We can ship or we cannot cancel."),
            ("We cannot confirm we can ship today.", "We can't confirm we can ship today."),
            ("We cannot confirm we can ship today.", "We can not confirm we can ship today."),
            ("We won't ship today.", "We will not ship today."),
            ("We do not have time.", "We have no time."),
            ("We can't ship today.", "We can not ship today."),
            ("It isn't ready.", "It's not ready."),
            ("We have never seen it.", "We never have seen it."),
            ("We do not have time. Please send the invoice.", "We have no time. Send the invoice."),
            ("We can't ship today. Please send the invoice.", "We cannot ship today. Send the invoice."),
            (
                "If approved, pay them. If denied, do not pay them.",
                "If denied, do not pay them. If approved, pay them.",
            ),
            (
                "If approved, pay them. If denied, do not pay them. Please send the receipt.",
                "If approved, pay them. If denied, do not pay them. Send the receipt.",
            ),
            (
                "If approved, pay them. If denied, do not pay them.",
                "Pay them if approved. Do not pay them if denied.",
            ),
            (
                "If approved, pay them, and if denied, do not pay them.",
                "Pay them if approved, and do not pay them if denied.",
            ),
        ] {
            assert_eq!(
                sanitize_and_validate_cleanup_with_polish(raw, cand, &[], true).as_deref(),
                Some(cand),
                "Expected valid cleanup to pass on Windows: {raw} -> {cand}"
            );
        }
        assert_eq!(tokenize_negation_words("No\u{0301}mina"), vec!["nómina"]);

        // Cross-platform rejection fixtures: discourse/conjunction drops, multi-negation polarity flips,
        // negation moved between clauses or within an unsplit sentence, and unconsumed prepositions.
        for (raw, cand) in [
            ("The store offers exchanges, but sorry, no refunds.", "The store offers exchanges and refunds."),
            ("The store offers exchanges, but actually no refunds.", "The store offers exchanges and refunds."),
            ("Our store only offers exchanges, actually no refunds.", "Our store offers exchanges and refunds."),
            ("The clinic offers walk-ins, but no wait is guaranteed.", "The clinic offers walk-ins and a delay is guaranteed."),
            ("The clinic currently offers walk-ins, but no wait is guaranteed.", "The clinic offers walk-ins and a delay is guaranteed."),
            ("The clinic currently offers walk-ins. No wait is guaranteed.", "The clinic offers walk-ins. A delay is guaranteed."),
            ("Please do not ship the order without a final review.", "Please ship the order without a final review."),
            ("Please ship the order without a final review.", "Please do not ship the order without a final review."),
            ("That is not possible without approval.", "That's impossible with approval."),
            ("Don't don't ship without review.", "Ship without review."),
            ("That's impossible; please send the invoice.", "That's impossible; please do not send the invoice."),
            ("Please review No\u{0301}mina before Friday.", "Please do not review Nómina before Friday."),
            ("We can ship today. We cannot bill today.", "We cannot ship today. We can bill today."),
            ("We can ship today, and we cannot bill today.", "We cannot ship today, and we can bill today."),
            ("We ship today. We do not bill today.", "We do not ship today. We bill today."),
            ("We'll ship today. We won't bill today.", "We won't ship today. We'll bill today."),
            ("That is not possible. We can ship today.", "That's impossible. We cannot ship today."),
            ("we can ship today we cannot bill today", "We cannot ship today. We can bill today."),
            ("We can ship today. We cannot bill today.", "We cannot ship today we can bill today."),
            ("we ship today we do not bill today", "We do not ship today. We bill today."),
            ("We can ship because we cannot wait.", "We cannot ship because we can wait."),
            ("We cannot ship until we can verify.", "We can ship until we cannot verify."),
            ("We can ship if we cannot delay.", "We cannot ship if we can delay."),
            ("We cannot ship unless we can verify.", "We can ship unless we cannot verify."),
            ("We can ship so we cannot cancel.", "We cannot ship so we can cancel."),
            ("We can ship or we cannot cancel.", "We cannot ship or we can cancel."),
            ("We cannot confirm we can ship today.", "We can confirm we cannot ship today."),
            ("We can't confirm we can ship today.", "We can confirm we can't ship today."),
            ("We cannot confirm we can ship today.", "We can confirm we can not ship today."),
            ("I don't think we will ship today.", "I think we won't ship today."),
            ("I did not say to cancel.", "I did say not to cancel."),
            ("We do not have to cancel.", "We have not to cancel."),
            ("Not everyone did come.", "Everyone did not come."),
            ("Not everyone can come.", "Everyone cannot come."),
            ("We cannot confirm we can ship today. Please send the invoice.", "We can confirm we cannot ship today. Send the invoice."),
            ("I did not say to cancel. Please send the invoice.", "I did say not to cancel. Send the invoice."),
            (
                "If approved, pay them. If denied, do not pay them. Please send the receipt.",
                "If approved, do not pay them. If denied, pay them. Send the receipt.",
            ),
            (
                "If approved, pay them. If denied, do not pay them. Please send the receipt.",
                "If approved do not pay them. If denied pay them. Send the receipt.",
            ),
            (
                "If approved, pay them. Please wait. If denied, do not pay them.",
                "If approved, do not pay them. Wait. If denied, pay them.",
            ),
            (
                "If approved, pay them. If denied, do not pay them.",
                "Do not pay them if approved. Pay them if denied.",
            ),
            (
                "If approved, pay them, and if denied, do not pay them.",
                "Do not pay them if approved, and pay them if denied.",
            ),
        ] {
            assert_eq!(
                sanitize_and_validate_cleanup_with_polish(raw, cand, &[], true),
                None,
                "Expected negation flip to be rejected on Windows: {raw} -> {cand}"
            );
        }
    }

    #[test]
    fn accepts_unpunctuated_stt_contractions_and_run_on_splits_and_rejects_semantic_drops() {
        for (raw, cand) in [
            ("i cant join tomorrow", "I can't join tomorrow"),
            ("i dont know yet", "I don't know yet."),
            ("We dont have time", "We have no time."),
            (
                "alright lets get this PR merged before standup",
                "Alright, let's get this PR merged before standup.",
            ),
            (
                "heres the corrected text please check the numbers before noon",
                "Here's the corrected text:\nPlease check the numbers before noon.",
            ),
            (
                "heres a draft lets review the final release notes carefully before noon",
                "Here's a draft. Let's review the final release notes carefully before noon.",
            ),
            (
                "whats the meeting time please review the deployment checklist carefully before tomorrow",
                "What's the meeting time? Please review the deployment checklist carefully before tomorrow.",
            ),
            (
                "I mean please review the deployment plan before Friday.",
                "I mean, please review the deployment plan before Friday.",
            ),
        ] {
            assert!(
                sanitize_and_validate_cleanup_with_polish(raw, cand, &[], false).is_some(),
                "Expected accept on Windows: {raw} -> {cand}"
            );
        }

        assert!(
            flips_negation_polarity("i cant join tomorrow", "I can join tomorrow."),
            "Expected dropped unpunctuated negation to be rejected"
        );
        for (raw, cand) in [
            (
                "Ship the build and please notify customers before Friday.",
                "Ship the build. Please notify customers before Friday.",
            ),
            (
                "Block requests to delete backups if validation fails.",
                "Block requests. Delete backups if validation fails.",
            ),
            (
                "Block requests to delete backups before midnight.",
                "Block requests. Delete backups before midnight.",
            ),
            (
                "Here's a rule to block backups before midnight.",
                "Here's a rule. Block backups before midnight.",
            ),
            (
                "Here's a draft please check the numbers before noon",
                "Please check the numbers before noon. Here's a draft.",
            ),
            (
                "Here's how to make the cleanup script delete backups before midnight.",
                "Here's how to make the cleanup script. Delete backups before midnight.",
            ),
            (
                "Here's how to make the script delete backups before midnight.",
                "Here's how to make the script. Delete backups before midnight.",
            ),
            (
                "Here's a request for access to production before midnight.",
                "Here's a request. Access production before midnight.",
            ),
        ] {
            assert!(
                drops_conditional_clause(raw, cand),
                "Expected conditional split to be rejected on Windows: {raw} -> {cand}"
            );
        }
    }

    #[test]
    fn accepts_imperative_do_and_relative_which_statements_without_question_intent_lost() {
        for (raw, cand) in [
            ("Do the latest sync", "Do the latest sync."),
            (
                "Do the latest sync across both sub folders and check the status",
                "Do the latest sync across both subfolders and check the status.",
            ),
            (
                "We should split the work. Which could be a decent ticket.",
                "We should split the work, which could be a decent ticket.",
            ),
            ("I sent the report. Did it yesterday.", "I sent the report yesterday."),
            (
                "I finished the work. Did that",
                "I finished the work and did that.",
            ),
            (
                "Can you take a look? Do the latest sync",
                "Can you take a look? Do the latest sync",
            ),
        ] {
            assert_eq!(
                sanitize_and_validate_cleanup(raw, cand, &[]).as_deref(),
                Some(cand),
                "Expected accept: {raw} -> {cand}"
            );
        }
    }

    #[test]
    fn rejects_dropping_plural_do_lead_and_answering_which_choice_questions() {
        for (raw, cand) in [
            (
                "Do the tests still pass after the latest changes",
                "The tests still pass after the latest changes.",
            ),
            (
                "Do these changes require approval",
                "These changes require approval.",
            ),
            (
                "Do customers need approval before shipping",
                "Customers need approval before shipping.",
            ),
            (
                "Does shipping cost extra for international orders",
                "Shipping costs extra for international orders.",
            ),
            (
                "Do the tests still pass after the latest changes?",
                "Do the tests still pass after the latest changes.",
            ),
            (
                "Which does it use by default, Wi-Fi or Bluetooth",
                "It uses Wi-Fi by default",
            ),
            (
                "Which is faster, the train or the bus",
                "The train is faster than the bus",
            ),
        ] {
            assert_eq!(
                sanitize_and_validate_cleanup(raw, cand, &[]),
                None,
                "Expected reject: {raw} -> {cand}"
            );
        }
    }

    #[test]
    fn rejects_swapped_duplicated_or_respelled_question_facts() {
        for (raw, cand) in [
            (
                "Can we ship Tuesday? Can we ship Wednesday?",
                "Can we ship Tuesday? Can we ship Tuesday?",
            ),
            (
                "Can Sara review the budget? Can Sarah review the design?",
                "Can Sarah review the budget? Can Sara review the design?",
            ),
            ("Can we ship Tuesday? Can we ship Wednesday?", "Can we ship Tuesday?"),
            ("Is it reserved?", "Is it reset?"),
        ] {
            assert_eq!(
                sanitize_and_validate_cleanup(raw, cand, &[]),
                None,
                "Expected reject: {raw} -> {cand}"
            );
        }
    }

    #[test]
    fn accepts_merged_questions_and_spoken_corrections() {
        for (raw, cand) in [
            (
                "Can we ship Tuesday? Can we ship Wednesday?",
                "Can we ship Tuesday and can we ship Wednesday?",
            ),
            (
                "What time is the meeting on Friday? Cancel that, please send the agenda to Sarah today.",
                "Please send the agenda to Sarah today.",
            ),
            (
                "Can we ship Tuesday? No wait, can we ship Wednesday?",
                "Can we ship Wednesday?",
            ),
            (
                "Can we ship Tuesday or rather can we ship Wednesday?",
                "Can we ship Wednesday?",
            ),
        ] {
            assert_eq!(
                sanitize_and_validate_cleanup(raw, cand, &[]).as_deref(),
                Some(cand),
                "Expected accept: {raw} -> {cand}"
            );
        }
    }

    #[test]
    fn i_mean_elaborations_stay_and_replacements_drop_the_first_clause() {
        let sentences = |raw: &str, cand: &str| {
            let result = crate::text_processing::QuestionInference::semantic_sentences(cand);
            intended_question_guard_sentences(raw, &result)
        };
        let kept = "I broke the build, I mean the deployment was incomplete.";
        assert_eq!(
            sentences(kept, "I broke the build; the deployment was incomplete."),
            vec![kept]
        );
        assert_eq!(
            sentences("Send this to Sara, I mean send this to Sarah", "Send this to Sarah."),
            vec!["send this to Sarah"]
        );
    }

    #[test]
    fn i_mean_elaboration_requires_contiguous_i_mean_cue() {
        let sentences = |raw: &str, cand: &str| {
            let result = crate::text_processing::QuestionInference::semantic_sentences(cand);
            intended_question_guard_sentences(raw, &result)
        };
        // Non-contiguous "I ... mean" ("I know what you mean") must NOT qualify as an elaboration.
        assert_eq!(
            sentences(
                "Let's skip Tuesday, I mean I know what you mean.",
                "I know what you mean."
            ),
            vec!["I know what you mean."]
        );
        // Contiguous "I mean" / "I meant" in the result still qualifies as an elaboration.
        let mean_raw = "Let's skip Tuesday, I mean Friday works better.";
        assert_eq!(sentences(mean_raw, "I mean Friday works better."), vec![mean_raw]);
        let meant_raw = "Let's skip Tuesday, I meant Friday works better.";
        assert_eq!(sentences(meant_raw, "I meant Friday works better."), vec![meant_raw]);
    }

    #[test]
    fn edit_distance_one_counts_a_swap_once() {
        assert!(is_within_edit_distance_one("recieve", "receive"));
        assert!(is_within_edit_distance_one("sara", "sarah"));
        assert!(!is_within_edit_distance_one("reserved", "reset"));
    }

    #[test]
    fn is_question_like_matches_mac_pr_277() {
        assert!(!is_question_like("Do the latest sync"));
        assert!(is_question_like("Do you have time"));
        assert!(!is_question_like("Does it"));
        assert!(is_question_like("Does it work"));
        assert!(is_question_like("Does shipping"));
        assert!(!is_question_like("Did it"));
        assert!(!is_question_like("Did it yesterday"));
        assert!(is_question_like("Did it work"));
        assert!(!is_question_like("Which could be a decent ticket"));
        assert!(is_question_like("Which is it?"));
        assert!(!is_question_like("what I wanted to say is that we should ship"));
        assert!(is_question_like("what is the status"));
        assert!(is_question_like("whats the meeting time"));
        assert!(is_question_like("what do you think"));
    }
}
