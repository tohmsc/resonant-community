//! Output sanitization, validation, and dictionary relevance filtering for
//! direct AI dictation cleanup (`#201`, `#217`).

use std::collections::HashSet;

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

    // Reject extreme truncation or unrequested expansion.
    let raw_chars = raw_trimmed.chars().count();
    let cand_chars = cand.chars().count();
    if cand_chars > ((raw_chars as f64 * 1.85) as usize) + 40 {
        return None;
    }
    let raw_word_count = raw_trimmed.split_whitespace().count();
    let cand_word_count = cand.split_whitespace().count();
    if raw_word_count >= 4 && cand_word_count * 100 < raw_word_count * 35 {
        return None;
    }

    if is_question_answered(raw_trimmed, cand) {
        return None;
    }
    if switches_dominant_script(raw_trimmed, cand) {
        return None;
    }
    if flips_perspective_or_adds_assistant_voice(raw_trimmed, cand) {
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

fn is_question_answered(raw: &str, cand: &str) -> bool {
    let raw_lower = raw.to_ascii_lowercase();
    let raw_is_q = raw.ends_with('?')
        || [
            "what ", "how ", "why ", "who ", "whom ", "whose ", "when ", "where ", "which ",
            "can you ", "could you ", "would you ", "will you ", "should we ", "should i ",
            "is there ", "are there ", "do you ", "does ", "did ",
        ]
        .iter()
        .any(|p| raw_lower.starts_with(p));
    if !raw_is_q {
        return false;
    }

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
    if answer_prefix && !raw_lower.starts_with(&cand_lower[..cand_lower.len().min(6)]) {
        return true;
    }

    if raw.ends_with('?') && !cand.ends_with('?') {
        let raw_words = raw.split_whitespace().count();
        let cand_words = cand.split_whitespace().count();
        if cand_words > raw_words.saturating_add(raw_words / 2 + 2) {
            return true;
        }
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
}
