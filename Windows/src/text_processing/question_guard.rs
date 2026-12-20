//! Guard rules for `QuestionInference` matching
//! `Sources/Resonant/TextProcessing/QuestionInference+GuardRules.swift`.

use super::formatter::{QToken, has_subject_evidence, question_tokens, sentence_body};

pub(crate) const BARE_DO_SUBJECT_PRONOUNS: &[&str] = &["i", "you", "we", "they"];

const BARE_DO_NON_SUBJECT_FOLLOWERS: &[&str] = &[
    "not", "it", "me", "us", "him", "her", "them", "myself", "yourself", "yourselves", "ourselves",
    "themselves", "himself", "herself", "so",
];

const DID_ELLIPTICAL_NARRATIVE_OBJECTS: &[&str] = &["it", "this", "that"];

/// Continuations after "Did it/that/this" or "Which does/did it" that indicate a
/// completed action or relative clause regardless of sentence length.
const DID_IT_ALWAYS_NARRATIVE_CONTINUATIONS: &[&str] = &[
    "yesterday", "today", "tonight", "tomorrow", "earlier", "before", "after", "last", "this",
    "that", "next", "myself", "yourself", "ourselves", "themselves", "himself", "herself", "on",
    "in", "at", "by", "for", "with", "from", "to", "about", "around", "through", "over", "under",
    "into", "offline", "manually", "automatically",
];

/// Adverbs that indicate a completed action when terminal ("Did it already."),
/// while still allowing a following verb ("Did it already finish?", "Did it just crash?").
const DID_IT_TERMINAL_NARRATIVE_CONTINUATIONS: &[&str] = &[
    "already", "again", "now", "then", "once", "twice", "well", "fast", "fine", "right", "just",
    "too", "here", "there", "all", "both", "solo", "alone",
];

const CHOICE_CLAUSE_NON_OPTION_OPENERS: &[&str] = &[
    "or", "especially", "particularly", "mostly", "mainly", "usually", "typically", "often", "for",
    "with", "in", "on", "to", "at", "from", "by", "as", "like", "because", "since", "although",
    "though", "while", "when", "where", "if", "unless", "even", "whether", "such", "including",
    "not", "without",
];

const INVERTED_WHICH_SHORT_COPULAS: &[&str] = &[
    "is", "are", "was", "were", "am", "isn't", "aren't", "wasn't", "weren't",
];

/// Disallowed auxiliaries per personal-pronoun subject in bare `which + aux + subject`
/// questions. Unlisted tokens (adjectives, verbs, determiners, nouns) fail closed so
/// paused sentential relative clauses ("Which is proprietary to them.") stay statements.
fn inverted_which_disallowed_auxiliaries(subject: &str) -> Option<&'static [&'static str]> {
    match subject {
        "i" => Some(&[
            "is", "isn't", "are", "aren't", "were", "weren't", "has", "hasn't", "does", "doesn't",
        ]),
        "you" | "we" | "they" => Some(&[
            "am", "is", "was", "isn't", "wasn't", "has", "hasn't", "does", "doesn't",
        ]),
        "he" | "she" => Some(&[
            "am", "are", "aren't", "were", "weren't", "do", "don't", "have", "haven't",
        ]),
        "it" => Some(&[
            "am", "are", "aren't", "were", "weren't", "do", "have", "has", "had",
        ]),
        _ => None,
    }
}

/// True when a sentence opens with bare `do` plus a noun-phrase or plural-noun subject
/// ("Do the tests still pass...", "Do customers need approval"). Punctuation inference
/// fails closed because imperatives share the shape, while cleanup guards use this to
/// block silently dropping the leading `Do` into an assertion.
pub(crate) fn is_ambiguous_bare_do_question_candidate(sentence: &str) -> bool {
    let tokens = question_tokens(sentence_body(sentence));
    if tokens.len() < 3 || tokens[0].value != "do" {
        return false;
    }
    let second = tokens[1].value.as_str();
    !BARE_DO_SUBJECT_PRONOUNS.contains(&second) && !BARE_DO_NON_SUBJECT_FOLLOWERS.contains(&second)
}

pub(crate) fn is_narrative_did_statement(sentence: &str) -> bool {
    let tokens = question_tokens(sentence_body(sentence));
    if tokens.len() < 2 || tokens[0].value != "did" {
        return false;
    }
    is_narrative_did_tokens(&tokens)
}

fn is_narrative_did_tokens(tokens: &[QToken]) -> bool {
    if tokens.len() < 2
        || tokens[0].value != "did"
        || !DID_ELLIPTICAL_NARRATIVE_OBJECTS.contains(&tokens[1].value.as_str())
    {
        return false;
    }
    if tokens.len() < 3 {
        return true;
    }
    let third = tokens[2].value.as_str();
    if DID_IT_ALWAYS_NARRATIVE_CONTINUATIONS.contains(&third) {
        return true;
    }
    tokens.len() == 3
        && (DID_IT_TERMINAL_NARRATIVE_CONTINUATIONS.contains(&third) || third.ends_with("ly"))
}

pub(crate) fn is_non_bare_do_question(tokens: &[QToken]) -> bool {
    let first = tokens[0].value.as_str();
    let second = &tokens[1];
    if second.value == "it" && tokens.len() < 3 {
        return false;
    }
    !is_narrative_did_tokens(tokens) && has_subject_evidence(second, tokens.len(), first)
}

fn has_explicit_choice_tail(body: &str) -> bool {
    let Some(comma_idx) = body.rfind(',') else {
        return false;
    };
    let tail = body[comma_idx + 1..].trim();
    let tail_tokens: Vec<String> = question_tokens(tail).into_iter().map(|t| t.value).collect();
    if !(3..=9).contains(&tail_tokens.len()) {
        return false;
    }
    if CHOICE_CLAUSE_NON_OPTION_OPENERS.contains(&tail_tokens[0].as_str()) {
        return false;
    }
    let Some(or_idx) = tail_tokens.iter().position(|t| t == "or") else {
        return false;
    };
    let left_count = or_idx;
    let right_count = tail_tokens.len() - or_idx - 1;
    (1..=4).contains(&left_count) && (1..=4).contains(&right_count)
}

pub(crate) fn is_inverted_which_question(body: &str, tokens: &[QToken], auxiliary: &str) -> bool {
    if has_explicit_choice_tail(body) {
        return true;
    }
    let subject = tokens[2].value.as_str();
    let Some(disallowed) = inverted_which_disallowed_auxiliaries(subject) else {
        return false;
    };
    if disallowed.contains(&auxiliary) {
        return false;
    }
    let is_long_enough = tokens.len() >= 4 || INVERTED_WHICH_SHORT_COPULAS.contains(&auxiliary);
    let is_narrative_which_it = subject == "it"
        && matches!(auxiliary, "does" | "did")
        && tokens.len() >= 4
        && (DID_IT_ALWAYS_NARRATIVE_CONTINUATIONS.contains(&tokens[3].value.as_str())
            || (tokens.len() == 4
                && (DID_IT_TERMINAL_NARRATIVE_CONTINUATIONS.contains(&tokens[3].value.as_str())
                    || tokens[3].value.ends_with("ly"))));
    is_long_enough && !is_narrative_which_it
}
