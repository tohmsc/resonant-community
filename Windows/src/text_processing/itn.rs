//! Inverse Text Normalization (ITN) wrapping `text-processing-rs` with Resonant's
//! conservative house style from `ITNProcessor.swift` and `Tests/ResonantTests/ITNNumberFormattingTests.swift`.
//!
//! Policy highlights:
//! - Conservative by default: ambiguous phrases stay prose.
//! - Anchor precedence: currency > time > bare number (explicit a.m./p.m. always wins).
//! - House style for money: symbol-prefixed, comma-grouped, cents merged
//!   (`"$5,000"`, `"€50.20"`, `"$250"`, `"$5k"`).
//! - Casual & vague phrases stay prose (`"fifty bucks"`, `"a couple hundred"`,
//!   `"a few dozen"`, `"dozens of"`, `"a few thousand"`).
//! - Qualified currencies stay prose (`"fifty Australian dollars"`, `"20 Canadian dollars"`).
//! - `"percent"` is a unit, not punctuation (`"twenty five percent"` -> `"25%"`,
//!   `"half a percent"` -> `"0.5%"`) regardless of `auto_punctuation_enabled`.
//! - Fractions require plurality agreement + plausibility (`"three quarters"` -> `"3/4"`,
//!   `"two quarters"` stays prose, `"the last three quarters"` stays prose).
//! - Guards phone numbers & bare `"second"` (`disable_bare_second`).

use crate::text_processing::{WordBoundaryGuard, WordBoundaryPolicy};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::ops::Range;
use text_processing_rs::{
    normalize_sentence_lang_with_options, normalize_sentence_with_options, normalize_with_options,
    NormalizeOptions,
};

// ---------------------------------------------------------------------------
// NumberWords & NumberContext
// ---------------------------------------------------------------------------

pub fn zero_word_value(word: &str) -> Option<u64> {
    match word {
        "zero" | "oh" | "o" => Some(0),
        _ => None,
    }
}

pub fn ones_word_value(word: &str) -> Option<u64> {
    match word {
        "one" => Some(1),
        "two" => Some(2),
        "three" => Some(3),
        "four" => Some(4),
        "five" => Some(5),
        "six" => Some(6),
        "seven" => Some(7),
        "eight" => Some(8),
        "nine" => Some(9),
        _ => None,
    }
}

pub fn teens_word_value(word: &str) -> Option<u64> {
    match word {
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
        _ => None,
    }
}

pub fn tens_word_value(word: &str) -> Option<u64> {
    match word {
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

pub fn cardinal_word_value(word: &str) -> Option<u64> {
    ones_word_value(word)
        .or_else(|| teens_word_value(word))
        .or_else(|| tens_word_value(word))
}

pub fn single_digit_word_value(word: &str) -> Option<u64> {
    zero_word_value(word).or_else(|| ones_word_value(word))
}

pub fn scale_word_value(word: &str) -> Option<u64> {
    match word {
        "thousand" => Some(1_000),
        "million" => Some(1_000_000),
        "billion" => Some(1_000_000_000),
        _ => None,
    }
}

const CURRENCY_ANCHORS: &[&str] = &[
    "dollar", "dollars", "buck", "bucks", "euro", "euros", "cent", "cents", "quid", "usd", "eur",
    "grand", "pound", "pounds", "yen", "pesos", "rupees",
];

const RATE_ANCHORS: &[&str] = &["each", "apiece", "per"];

const RATE_PERIODS: &[&str] = &[
    "month", "week", "year", "day", "night", "hour", "person", "head", "unit",
];

const PAYMENT_VERBS: &[&str] = &[
    "pay", "pays", "paid", "paying", "cost", "costs", "costing", "charge", "charges", "charged",
    "spend", "spends", "spent", "worth", "price", "priced", "owe", "owes", "owed", "quoted",
];

const CURRENCY_QUALIFIERS: &[&str] = &[
    "australian",
    "canadian",
    "singapore",
    "taiwan",
    "taiwanese",
    "zimbabwe",
    "zimbabwean",
    "jamaican",
    "namibian",
    "fijian",
    "caribbean",
    "barbadian",
    "bermudian",
    "belize",
    "brunei",
    "bahamian",
    "guyanese",
    "liberian",
    "british",
    "egyptian",
    "lebanese",
    "sudanese",
    "syrian",
    "mexican",
    "argentine",
    "colombian",
    "chilean",
    "cuban",
    "dominican",
    "philippine",
    "uruguayan",
    "swiss",
    "indian",
    "pakistani",
    "nepalese",
    "mauritian",
    "japanese",
    "chinese",
    "korean",
    "us",
    "u.s.",
    "american",
    "nz",
    "hk",
    "aud",
    "cad",
    "nzd",
    "hkd",
    "sgd",
];

const TWO_WORD_CURRENCY_QUALIFIERS: &[(&str, &str)] = &[
    ("new", "zealand"),
    ("hong", "kong"),
    ("east", "caribbean"),
    ("trinidad", "tobago"),
    ("united", "states"),
];

const QUALIFIED_CURRENCY_UNITS: &[&str] = &[
    "dollar", "dollars", "pound", "pounds", "peso", "pesos", "franc", "francs", "rupee", "rupees",
    "yen", "won", "yuan", "euro", "euros",
];

/// Context guards for disambiguating spoken numbers.
pub struct NumberContext;

impl NumberContext {
    pub fn currency_or_rate_follows(byte_index: usize, text: &str) -> bool {
        let following = following_words(byte_index, text, 2);
        let Some(first) = following.first().map(String::as_str) else {
            return false;
        };
        if CURRENCY_ANCHORS.contains(&first) || RATE_ANCHORS.contains(&first) {
            return true;
        }
        if matches!(first, "a" | "an" | "per") {
            if let Some(second) = following.get(1).map(String::as_str) {
                if RATE_PERIODS.contains(&second) {
                    return true;
                }
            }
        }
        false
    }

    pub fn payment_verb_precedes(byte_index: usize, text: &str) -> bool {
        word_before(byte_index, text)
            .is_some_and(|w| PAYMENT_VERBS.contains(&w.as_str()))
    }
}

fn word_before(byte_index: usize, text: &str) -> Option<String> {
    let prefix = &text[..byte_index];
    prefix
        .split(|c: char| !c.is_alphabetic())
        .rev()
        .find(|s| !s.is_empty())
        .map(str::to_lowercase)
}

fn following_words(byte_index: usize, text: &str, count: usize) -> Vec<String> {
    text[byte_index..]
        .split(|c: char| !c.is_alphabetic())
        .filter(|s| !s.is_empty())
        .take(count)
        .map(str::to_lowercase)
        .collect()
}

// ---------------------------------------------------------------------------
// SpokenCardinal
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SpokenCardinalMatch {
    pub value: u64,
    pub token_count: usize,
    pub has_scale: bool,
    pub has_hundreds_remainder: bool,
}

struct CardinalGroup {
    value: u64,
    end: usize,
    needs_scale: bool,
    has_hundreds_remainder: bool,
}

pub struct SpokenCardinal;

impl SpokenCardinal {
    pub fn parse(words: &[&str], start: usize, allows_and: bool) -> Option<SpokenCardinalMatch> {
        let mut index = start;
        let mut total: u64 = 0;
        let mut last_scale = u64::MAX;
        let mut has_scale = false;
        let mut has_hundreds_remainder = false;
        let mut end = start;

        loop {
            let is_span_start = index == start;
            let Some(group) = parse_cardinal_group(words, index, allows_and, is_span_start) else {
                break;
            };

            if group.end < words.len() {
                if let Some(scale) = scale_word_value(words[group.end]) {
                    if scale >= last_scale {
                        break;
                    }
                    total = total.checked_add(group.value.checked_mul(scale)?)?;
                    last_scale = scale;
                    has_scale = true;
                    has_hundreds_remainder |= group.has_hundreds_remainder;
                    index = group.end + 1;
                    end = index;
                    continue;
                }
            }

            if group.needs_scale {
                break;
            }
            total = total.checked_add(group.value)?;
            has_hundreds_remainder |= group.has_hundreds_remainder;
            end = group.end;
            break;
        }

        if end > start {
            Some(SpokenCardinalMatch {
                value: total,
                token_count: end - start,
                has_scale,
                has_hundreds_remainder,
            })
        } else {
            None
        }
    }
}

fn parse_cardinal_group(
    words: &[&str],
    start: usize,
    allows_and: bool,
    is_span_start: bool,
) -> Option<CardinalGroup> {
    if start >= words.len() {
        return None;
    }
    let mut index = start;
    let mut value: u64 = 0;
    let mut has_hundreds = false;

    let first = words[index];
    let next = words.get(index + 1).copied();

    if first.bytes().all(|b| b.is_ascii_digit()) {
        if let Ok(digits) = first.parse::<u64>() {
            if (1..=999).contains(&digits) {
                return Some(CardinalGroup {
                    value: digits,
                    end: index + 1,
                    needs_scale: true,
                    has_hundreds_remainder: false,
                });
            }
        }
    }
    if is_span_start && first == "a" && next.is_some_and(|w| scale_word_value(w).is_some()) {
        return Some(CardinalGroup {
            value: 1,
            end: index + 1,
            needs_scale: true,
            has_hundreds_remainder: false,
        });
    }

    if next == Some("hundred") {
        if let Some(ones) = ones_word_value(first) {
            value = ones * 100;
        } else if is_span_start && first == "a" {
            value = 100;
        } else {
            return None;
        }
        has_hundreds = true;
        index += 2;
        if allows_and
            && index + 1 < words.len()
            && words[index] == "and"
            && cardinal_word_value(words[index + 1]).is_some()
        {
            index += 1;
        }
    }

    if index < words.len() {
        let word = words[index];
        if let Some(tens) = tens_word_value(word) {
            value += tens;
            index += 1;
            if index < words.len() {
                if let Some(ones) = ones_word_value(words[index]) {
                    value += ones;
                    index += 1;
                }
            }
        } else if let Some(small) = teens_word_value(word).or_else(|| ones_word_value(word)) {
            value += small;
            index += 1;
        }
    }

    if index > start {
        Some(CardinalGroup {
            value,
            end: index,
            needs_scale: false,
            has_hundreds_remainder: has_hundreds && value % 100 != 0,
        })
    } else {
        None
    }
}

pub fn format_with_commas(n: u64) -> String {
    let s = n.to_string();
    format_digits_with_commas(&s)
}

fn format_digits_with_commas(digits: &str) -> String {
    if digits.len() <= 3 {
        return digits.to_string();
    }
    let mut out = String::with_capacity(digits.len() + digits.len() / 3);
    for (idx, ch) in digits.chars().rev().enumerate() {
        if idx > 0 && idx % 3 == 0 {
            out.push(',');
        }
        out.push(ch);
    }
    out.chars().rev().collect()
}

// ---------------------------------------------------------------------------
// NumericFragmentRepair
// ---------------------------------------------------------------------------

const FRAGMENT_UNITS: &[&str] = &[
    "dollar", "dollars", "euro", "euros", "cent", "cents", "buck", "bucks", "pound", "pounds",
    "quid", "percent",
];

pub struct NumericFragmentRepair;

impl NumericFragmentRepair {
    /// Repairs unit-anchored ASR numeric fragments like `"120 5 dollars"` -> `"$125"`.
    pub fn repair(input: &str) -> String {
        if input.is_empty() {
            return String::new();
        }
        let tokens = scan_alnum_comma_tokens(input);
        if tokens.len() < 3 {
            return input.to_string();
        }

        let mut edits: Vec<(Range<usize>, String)> = Vec::new();
        let mut i = 0;
        while i + 2 < tokens.len() {
            let t0 = &tokens[i];
            let t1 = &tokens[i + 1];
            let t2 = &tokens[i + 2];

            let gap01 = &input[t0.range.end..t1.range.start];
            let gap12 = &input[t1.range.end..t2.range.start];
            if is_plain_spaces(gap01)
                && is_plain_spaces(gap12)
                && FRAGMENT_UNITS.contains(&t2.lower.as_str())
                && is_digit_group(&input[t0.range.clone()])
                && (1..=2).contains(&t1.lower.len())
                && t1.lower.bytes().all(|b| b.is_ascii_digit())
            {
                if let Some(amount) = merged_fragment_amount(&input[t0.range.clone()], &t1.lower) {
                    let unit = &input[t2.range.clone()];
                    let repl = if t2.lower.starts_with("dollar") {
                        format!("${amount}")
                    } else {
                        format!("{amount} {unit}")
                    };
                    edits.push((t0.range.start..t2.range.end, repl));
                    i += 3;
                    continue;
                }
            }
            i += 1;
        }

        apply_byte_edits(input, edits)
    }
}

fn is_digit_group(s: &str) -> bool {
    if s.len() < 2 {
        return false;
    }
    if s.bytes().all(|b| b.is_ascii_digit()) {
        return true;
    }
    let parts: Vec<&str> = s.split(',').collect();
    parts.len() >= 2
        && (1..=3).contains(&parts[0].len())
        && parts[0].bytes().all(|b| b.is_ascii_digit())
        && parts[1..]
            .iter()
            .all(|p| p.len() == 3 && p.bytes().all(|b| b.is_ascii_digit()))
}

fn merged_fragment_amount(raw_leading: &str, trailing: &str) -> Option<String> {
    let leading = raw_leading.replace(',', "");
    if leading.is_empty()
        || trailing.is_empty()
        || !leading.bytes().all(|b| b.is_ascii_digit())
        || !trailing.bytes().all(|b| b.is_ascii_digit())
    {
        return None;
    }
    if let Ok(val) = leading.parse::<u64>() {
        if (1900..=2099).contains(&val) {
            return None;
        }
    }
    let zero_suffix_count = leading.bytes().rev().take_while(|&b| b == b'0').count();
    if zero_suffix_count >= trailing.len() {
        return Some(format!(
            "{}{}",
            &leading[..leading.len() - trailing.len()],
            trailing
        ));
    }
    if leading.len() == 2 && trailing.len() == 1 {
        return Some(format!("{leading}{trailing}"));
    }
    None
}

// ---------------------------------------------------------------------------
// CurrencyStyler
// ---------------------------------------------------------------------------

/// Final money-styling pass converging currency on Resonant house style:
/// symbol-prefixed, comma-grouped, cents merged (`"$5,000"`, `"€50.20"`).
pub struct CurrencyStyler;

impl CurrencyStyler {
    pub fn style(input: &str) -> String {
        if input.is_empty() {
            return String::new();
        }
        let mut text = attaching_dollar_symbol(input);
        text = merging_trailing_cents(&text);
        text = grouping_symbol_amounts(&text);
        text
    }
}

/// `"5,000 dollars"` -> `"$5,000"`. Adjacency required, so qualified currencies
/// (`"20 Canadian dollars"`) are untouched.
fn attaching_dollar_symbol(text: &str) -> String {
    let bytes = text.as_bytes();
    let mut edits: Vec<(Range<usize>, String)> = Vec::new();
    let mut i = 0;

    while i < bytes.len() {
        if bytes[i].is_ascii_digit() {
            let prev_ok = i == 0 || {
                let prev = text[..i].chars().next_back().unwrap();
                !(prev.is_alphanumeric() || matches!(prev, '_' | '$' | '€' | '.'))
            };
            if !prev_ok {
                i += 1;
                continue;
            }
            let num_start = i;
            while i < bytes.len() && (bytes[i].is_ascii_digit() || bytes[i] == b',') {
                i += 1;
            }
            if i < bytes.len() && bytes[i] == b'.' {
                let after_dot = i + 1;
                if after_dot < bytes.len() && bytes[after_dot].is_ascii_digit() {
                    i = after_dot;
                    while i < bytes.len() && bytes[i].is_ascii_digit() {
                        i += 1;
                    }
                }
            }
            let num_end = i;
            let num_str = &text[num_start..num_end];
            if num_str.ends_with(',') {
                continue;
            }

            // Skip whitespace
            let mut ws_end = num_end;
            while ws_end < bytes.len() && bytes[ws_end].is_ascii_whitespace() {
                ws_end += 1;
            }
            if ws_end == num_end {
                continue;
            }

            // Check for "dollar" or "dollars" with word boundary
            let rest = &text[ws_end..];
            let matched_len = if starts_with_word_ci(rest, "dollars") {
                Some(7)
            } else if starts_with_word_ci(rest, "dollar") {
                Some(6)
            } else {
                None
            };
            if let Some(len) = matched_len {
                edits.push((num_start..ws_end + len, format!("${num_str}")));
                i = ws_end + len;
                continue;
            }
        } else {
            let ch = text[i..].chars().next().unwrap();
            i += ch.len_utf8();
        }
    }

    apply_byte_edits(text, edits)
}

/// `"€50 $0.20"` / `"€50 and $0.20"` / `"€50 and 20 cents"` / `"$5 and 50 cents"` -> `"€50.20"` / `"$5.50"`.
fn merging_trailing_cents(text: &str) -> String {
    let mut result = merge_nemo_cents(text);
    result = merge_word_cents(&result);
    result
}

fn scan_symbol_integer_amount(text: &str, start: usize) -> Option<(usize, &str)> {
    let rest = &text[start..];
    let sym_len = if rest.starts_with('$') {
        1
    } else if rest.starts_with('€') {
        '€'.len_utf8()
    } else {
        return None;
    };
    let after_sym = start + sym_len;
    let bytes = text.as_bytes();
    if after_sym >= bytes.len() || !bytes[after_sym].is_ascii_digit() {
        return None;
    }
    let mut end = after_sym;
    while end < bytes.len() && (bytes[end].is_ascii_digit() || bytes[end] == b',') {
        end += 1;
    }
    if text[after_sym..end].ends_with(',') {
        return None;
    }
    // Must not already have a decimal point
    if end < bytes.len() && bytes[end] == b'.' {
        return None;
    }
    Some((end, &text[start..end]))
}

fn merge_nemo_cents(text: &str) -> String {
    let mut edits: Vec<(Range<usize>, String)> = Vec::new();
    let mut idx = 0;

    while idx < text.len() {
        if let Some((amt_end, amt_str)) = scan_symbol_integer_amount(text, idx) {
            let mut cursor = amt_end;
            let ws1 = skip_ascii_ws(text, cursor);
            if ws1 > cursor {
                cursor = ws1;
                if starts_with_word_ci(&text[cursor..], "and") {
                    cursor += 3;
                    let ws2 = skip_ascii_ws(text, cursor);
                    if ws2 == cursor {
                        idx = amt_end;
                        continue;
                    }
                    cursor = ws2;
                }
                if let Some(after_zero) = text[cursor..].strip_prefix("$0.") {
                    let b = after_zero.as_bytes();
                    if b.len() >= 2
                        && b[0].is_ascii_digit()
                        && b[1].is_ascii_digit()
                        && (b.len() == 2 || !b[2].is_ascii_alphanumeric())
                    {
                        let cents = &after_zero[..2];
                        let full_end = cursor + 3 + 2;
                        edits.push((idx..full_end, format!("{amt_str}.{cents}")));
                        idx = full_end;
                        continue;
                    }
                }
            }
            idx = amt_end;
        } else {
            let ch = text[idx..].chars().next().unwrap();
            idx += ch.len_utf8();
        }
    }

    apply_byte_edits(text, edits)
}

fn merge_word_cents(text: &str) -> String {
    let mut edits: Vec<(Range<usize>, String)> = Vec::new();
    let mut idx = 0;

    while idx < text.len() {
        if let Some((amt_end, amt_str)) = scan_symbol_integer_amount(text, idx) {
            let ws1 = skip_ascii_ws(text, amt_end);
            if ws1 > amt_end && starts_with_word_ci(&text[ws1..], "and") {
                let after_and = ws1 + 3;
                let ws2 = skip_ascii_ws(text, after_and);
                if ws2 > after_and {
                    let digits_end = text[ws2..]
                        .bytes()
                        .take_while(|b| b.is_ascii_digit())
                        .count();
                    if (1..=2).contains(&digits_end) {
                        let cents_str = &text[ws2..ws2 + digits_end];
                        let ws3 = skip_ascii_ws(text, ws2 + digits_end);
                        if ws3 > ws2 + digits_end {
                            let rest = &text[ws3..];
                            let unit_len = if starts_with_word_ci(rest, "cents") {
                                Some(5)
                            } else if starts_with_word_ci(rest, "cent") {
                                Some(4)
                            } else {
                                None
                            };
                            if let (Some(ulen), Ok(cents)) = (unit_len, cents_str.parse::<u64>()) {
                                let full_end = ws3 + ulen;
                                edits.push((idx..full_end, format!("{amt_str}.{cents:02}")));
                                idx = full_end;
                                continue;
                            }
                        }
                    }
                }
            }
            idx = amt_end;
        } else {
            let ch = text[idx..].chars().next().unwrap();
            idx += ch.len_utf8();
        }
    }

    apply_byte_edits(text, edits)
}

/// `"$1000000"` -> `"$1,000,000"`, `"$2500"` -> `"$2,500"`.
fn grouping_symbol_amounts(text: &str) -> String {
    let mut edits: Vec<(Range<usize>, String)> = Vec::new();
    let mut idx = 0;

    while idx < text.len() {
        let rest = &text[idx..];
        let sym_len = if rest.starts_with('$') {
            1
        } else if rest.starts_with('€') {
            '€'.len_utf8()
        } else {
            let ch = rest.chars().next().unwrap();
            idx += ch.len_utf8();
            continue;
        };

        let d_start = idx + sym_len;
        let d_len = text[d_start..]
            .bytes()
            .take_while(|b| b.is_ascii_digit())
            .count();
        let d_end = d_start + d_len;
        let next_is_comma = text.as_bytes().get(d_end) == Some(&b',');

        if d_len >= 4 && !next_is_comma {
            let grouped = format_digits_with_commas(&text[d_start..d_end]);
            edits.push((d_start..d_end, grouped));
        }
        idx = d_end.max(idx + sym_len);
    }

    apply_byte_edits(text, edits)
}

// ---------------------------------------------------------------------------
// PhoneNumberRecomposer
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PhoneStyle {
    #[default]
    Hyphenated,
    Parenthesized,
    Dotted,
    Spaced,
    Plain,
}

impl PhoneStyle {
    pub fn from_name(name: Option<&str>) -> Self {
        match name {
            Some("parenthesized") => Self::Parenthesized,
            Some("dotted") => Self::Dotted,
            Some("spaced") => Self::Spaced,
            Some("plain") => Self::Plain,
            _ => Self::Hyphenated,
        }
    }
}

const PHONE_CUES: &[&str] = &[
    "call", "called", "phone", "number", "text", "reach", "dial", "cell", "mobile", "fax",
    "contact", "whatsapp", "line",
];

const PHONE_ANTI_CUES: &[&str] = &[
    "invoice",
    "order",
    "account",
    "id",
    "confirmation",
    "reference",
    "ticket",
    "sku",
    "serial",
    "tracking",
    "case",
    "pin",
    "code",
];

pub struct PhoneNumberRecomposer;

impl PhoneNumberRecomposer {
    pub fn recompose(text: &str, style: PhoneStyle) -> String {
        if text.is_empty() {
            return String::new();
        }
        let candidates = find_phone_candidates(text);
        if candidates.is_empty() {
            return text.to_string();
        }

        let mut edits: Vec<(Range<usize>, String)> = Vec::new();
        for range in candidates {
            let span = &text[range.clone()];
            let preceding = &text[..range.start];
            let following = &text[range.end..];
            if let Some(recomposed) = recompose_candidate(span, preceding, following, style) {
                if recomposed != span {
                    edits.push((range, recomposed));
                }
            }
        }
        apply_byte_edits(text, edits)
    }
}

fn find_phone_candidates(text: &str) -> Vec<Range<usize>> {
    let mut ranges = Vec::new();
    let bytes = text.as_bytes();
    let mut i = 0;

    while i < bytes.len() {
        let prev_ok = i == 0 || {
            let prev = text[..i].chars().next_back().unwrap();
            !(prev.is_alphanumeric() || prev == '.' || prev == '_')
        };
        if !prev_ok {
            let ch = text[i..].chars().next().unwrap();
            i += ch.len_utf8();
            continue;
        }

        if let Some(end) = scan_phone_candidate_at(text, i) {
            ranges.push(i..end);
            i = end;
            continue;
        }
        let ch = text[i..].chars().next().unwrap();
        i += ch.len_utf8();
    }

    ranges
}

fn scan_phone_candidate_at(text: &str, start: usize) -> Option<usize> {
    let bytes = text.as_bytes();
    let mut cur = start;

    // Optional '+' or "plus"
    if bytes[cur] == b'+' {
        cur += 1;
        if cur < bytes.len() && bytes[cur] == b' ' {
            cur += 1;
        }
    } else if starts_with_word_ci(&text[cur..], "plus") {
        cur += 4;
        if cur < bytes.len() && bytes[cur] == b' ' {
            cur += 1;
        }
    }

    // Optional leading country digit '1' followed by separator
    let saved_before_cc = cur;
    if cur < bytes.len() && bytes[cur] == b'1' {
        let next = cur + 1;
        if next < bytes.len() && matches!(bytes[next], b' ' | b'-' | b'.' | b'(') {
            cur = next;
            if matches!(bytes[cur], b' ' | b'-' | b'.') {
                cur += 1;
            }
        }
    }

    // First digit group: optional '(' + 3..=10 digits + optional ')'
    let parse_first_group = |mut p: usize| -> Option<(usize, usize)> {
        let has_open = p < bytes.len() && bytes[p] == b'(';
        if has_open {
            p += 1;
        }
        let d_start = p;
        while p < bytes.len() && bytes[p].is_ascii_digit() {
            p += 1;
        }
        let d_len = p - d_start;
        if !(3..=10).contains(&d_len) {
            return None;
        }
        if has_open {
            if p >= bytes.len() || bytes[p] != b')' {
                return None;
            }
            p += 1;
        }
        Some((p, d_len))
    };

    let (mut p, _) = match parse_first_group(cur) {
        Some(v) => v,
        None => {
            cur = saved_before_cc;
            parse_first_group(cur)?
        }
    };

    // Up to 3 additional separator + 2..=4 digit groups
    for _ in 0..3 {
        if p >= bytes.len() || !matches!(bytes[p], b' ' | b'-' | b'.') {
            break;
        }
        let sep_pos = p;
        let next = sep_pos + 1;
        let mut d_end = next;
        while d_end < bytes.len() && bytes[d_end].is_ascii_digit() {
            d_end += 1;
        }
        let d_len = d_end - next;
        if (2..=4).contains(&d_len) {
            p = d_end;
        } else {
            break;
        }
    }

    // Optional extension: `\s*(?:ext\.?|extension|x)\s*\d{1,6}`
    let ext_ws = skip_ascii_ws(text, p);
    let rest = &text[ext_ws..];
    let ext_kw_len = if starts_with_word_ci(rest, "extension") {
        Some(9)
    } else if rest.len() >= 4
        && rest[..4].eq_ignore_ascii_case("ext.")
        && rest[4..].bytes().next().is_none_or(|b| !b.is_ascii_alphabetic())
    {
        Some(4)
    } else if starts_with_word_ci(rest, "ext") {
        Some(3)
    } else if starts_with_word_ci(rest, "x") {
        Some(1)
    } else {
        None
    };

    if let Some(kw_len) = ext_kw_len {
        let after_kw = skip_ascii_ws(text, ext_ws + kw_len);
        let d_len = text[after_kw..]
            .bytes()
            .take_while(|b| b.is_ascii_digit())
            .count();
        if (1..=6).contains(&d_len) {
            p = after_kw + d_len;
        }
    }

    // Must not end right before another digit
    if p < bytes.len() && bytes[p].is_ascii_digit() {
        return None;
    }

    Some(p)
}

fn recompose_candidate(
    span: &str,
    preceding: &str,
    following: &str,
    style: PhoneStyle,
) -> Option<String> {
    let trimmed_span = span.trim();
    let has_plus = trimmed_span.contains('+') || starts_with_word_ci(trimmed_span, "plus");

    let mut body = span.to_string();
    let mut extension_suffix = String::new();

    if let Some((body_end, ext_digits)) = split_extension(&body) {
        extension_suffix = format!(" ext. {ext_digits}");
        body.truncate(body_end);
    }

    let digits: String = body.chars().filter(|c| c.is_ascii_digit()).collect();
    let (country_prefix, national_digits) = if has_plus && digits.starts_with('1') && digits.len() == 11 {
        ("+1 ", &digits[1..])
    } else if digits.len() == 11 && digits.starts_with('1') {
        ("1-", &digits[1..])
    } else {
        ("", digits.as_str())
    };

    if national_digits.len() != 10 && national_digits.len() != 7 {
        return None;
    }

    // Exclusions: currency or percent touching the number
    if touches_currency_or_percent(preceding, following) {
        return None;
    }

    let already_grouped = is_already_phone_grouped(body.trim());
    let has_cue = phone_cue_precedes(preceding);

    if national_digits.len() == 7 && !has_cue {
        return None;
    }
    if !(has_cue || already_grouped || !country_prefix.is_empty()) {
        return None;
    }

    let grouped = format_phone_digits(national_digits, style);
    Some(format!("{country_prefix}{grouped}{extension_suffix}"))
}

fn split_extension(body: &str) -> Option<(usize, String)> {
    let lower = body.to_lowercase();
    for kw in ["extension", "ext.", "ext", "x"] {
        if let Some(pos) = lower.rfind(kw) {
            let before_ok = pos == 0
                || body[..pos]
                    .chars()
                    .next_back()
                    .is_some_and(|c| c.is_whitespace() || c.is_ascii_digit());
            if !before_ok {
                continue;
            }
            let after = body[pos + kw.len()..].trim();
            if (1..=6).contains(&after.len()) && after.bytes().all(|b| b.is_ascii_digit()) {
                return Some((pos, after.to_string()));
            }
        }
    }
    None
}

fn format_phone_digits(digits: &str, style: PhoneStyle) -> String {
    if digits.len() == 10 {
        let area = &digits[0..3];
        let prefix = &digits[3..6];
        let line = &digits[6..10];
        match style {
            PhoneStyle::Hyphenated => format!("{area}-{prefix}-{line}"),
            PhoneStyle::Parenthesized => format!("({area}) {prefix}-{line}"),
            PhoneStyle::Dotted => format!("{area}.{prefix}.{line}"),
            PhoneStyle::Spaced => format!("{area} {prefix} {line}"),
            PhoneStyle::Plain => format!("{area}{prefix}{line}"),
        }
    } else {
        let prefix = &digits[0..3];
        let line = &digits[3..7];
        match style {
            PhoneStyle::Hyphenated | PhoneStyle::Parenthesized => format!("{prefix}-{line}"),
            PhoneStyle::Dotted => format!("{prefix}.{line}"),
            PhoneStyle::Spaced => format!("{prefix} {line}"),
            PhoneStyle::Plain => format!("{prefix}{line}"),
        }
    }
}

fn phone_cue_precedes(preceding: &str) -> bool {
    let words: Vec<String> = preceding
        .split(|c: char| !c.is_alphanumeric())
        .filter(|s| !s.is_empty())
        .map(str::to_lowercase)
        .collect();
    let tail = if words.len() > 6 {
        &words[words.len() - 6..]
    } else {
        &words[..]
    };
    if tail
        .iter()
        .any(|w| PHONE_ANTI_CUES.contains(&w.as_str()))
    {
        return false;
    }
    tail.iter().any(|w| PHONE_CUES.contains(&w.as_str()))
}

fn is_already_phone_grouped(span: &str) -> bool {
    let s = span.trim();
    // 3-4 shape
    let bytes = s.as_bytes();
    if bytes.len() == 8
        && bytes[0..3].iter().all(|b| b.is_ascii_digit())
        && matches!(bytes[3], b' ' | b'-' | b'.')
        && bytes[4..8].iter().all(|b| b.is_ascii_digit())
    {
        return true;
    }
    // Optional +1 / 1- prefix then (3) 3-4 or 3-3-4
    let mut rest = s;
    if let Some(after) = rest.strip_prefix('+') {
        rest = after.trim_start();
    }
    if let Some(after) = rest.strip_prefix('1') {
        if after.starts_with([' ', '-', '.']) {
            rest = &after[1..];
        }
    }
    let rest_b = rest.as_bytes();
    // (ddd) ddd-dddd
    if rest_b.len() == 14
        && rest_b[0] == b'('
        && rest_b[1..4].iter().all(|b| b.is_ascii_digit())
        && rest_b[4] == b')'
        && matches!(rest_b[5], b' ' | b'-' | b'.')
        && rest_b[6..9].iter().all(|b| b.is_ascii_digit())
        && matches!(rest_b[9], b' ' | b'-' | b'.')
        && rest_b[10..14].iter().all(|b| b.is_ascii_digit())
    {
        return true;
    }
    // ddd-ddd-dddd
    if rest_b.len() == 12
        && rest_b[0..3].iter().all(|b| b.is_ascii_digit())
        && matches!(rest_b[3], b' ' | b'-' | b'.')
        && rest_b[4..7].iter().all(|b| b.is_ascii_digit())
        && matches!(rest_b[7], b' ' | b'-' | b'.')
        && rest_b[8..12].iter().all(|b| b.is_ascii_digit())
    {
        return true;
    }
    false
}

fn touches_currency_or_percent(preceding: &str, following: &str) -> bool {
    if let Some(last) = preceding.chars().rev().find(|c| !c.is_whitespace()) {
        if matches!(last, '$' | '€' | '£' | '¥') {
            return true;
        }
    }
    if let Some(first) = following.chars().find(|c| !c.is_whitespace()) {
        if first == '%' {
            return true;
        }
    }
    false
}

// ---------------------------------------------------------------------------
// ITNProcessor
// ---------------------------------------------------------------------------

/// Inverse Text Normalization processor backed by `text-processing-rs`.
#[derive(Debug, Default, Clone, Copy)]
pub struct ITNProcessor;

impl ITNProcessor {
    pub fn new() -> Self {
        Self
    }

    pub fn process_default(&self, input: &str) -> String {
        self.process(input, true, PhoneStyle::Hyphenated, None)
    }

    pub fn process(
        &self,
        input: &str,
        auto_punctuation_enabled: bool,
        phone_style: PhoneStyle,
        language: Option<&str>,
    ) -> String {
        if input.is_empty() {
            return String::new();
        }

        // For non-English languages directly supported by text-processing-rs,
        // delegate sentence-mode normalization cleanly while keeping English
        // conservative guards for English / default.
        if let Some(lang) = language {
            let short = lang.to_lowercase();
            let code = short.split(['-', '_']).next().unwrap_or("");
            if matches!(code, "fr" | "de" | "es" | "hi" | "ja" | "zh") {
                let opts = NormalizeOptions::new().with_disable_bare_second(true);
                return normalize_sentence_lang_with_options(input, code, opts);
            }
        }

        let mut text = input.to_string();
        let mut replacements: HashMap<String, String> = HashMap::new();

        // 0. Assemble + protect spoken email addresses
        text = protecting_spoken_email_addresses(&text, &mut replacements);

        // 0.1. Spoken web addresses, file names, spoken decimals, prose "dot" and "period"
        if auto_punctuation_enabled {
            text = protecting_spoken_addresses(&text, &mut replacements);
            text = protecting_spoken_decimals(&text, &mut replacements);
            text = protecting_prose_dot(&text, &mut replacements);
            text = protecting_prose_period(&text, &mut replacements);
        }

        // 0.25. Shield remaining bare "at" (excluding "at sign")
        text = protecting_prepositional_at(&text, &mut replacements);

        // 0.5. Protect spoken punctuation when auto-punctuation is disabled
        //      ("percent" is a unit, NOT punctuation — stays convertible!)
        if !auto_punctuation_enabled {
            text = protecting_spoken_punctuation(&text, &mut replacements);
        }

        // 0.6. Unhyphenate compound cardinals ("twenty-five" -> "twenty five"),
        //      fold "per cent" -> "percent", protect "one to one" idioms.
        text = normalizing_hyphenated_cardinals(&text);
        text = protecting_one_idioms(&text, &mut replacements);

        // 0.65. Shield casual currency slang ("fifty bucks") & qualified currencies
        //       ("fifty Australian dollars", "20 Canadian dollars") & vague plural
        //       phrases ("dozens of", "hundreds of", "a couple hundred", "a few dozen")
        //       so conservative ITN leaves them prose.
        text = protecting_casual_and_qualified_phrases(&text, &mut replacements);

        // 0.75. Enumerated number lists ("number seven eleven seventeen nineteen twenty three")
        text = normalizing_enumerated_number_lists(&text);

        // 0.8. Claim whole spoken cardinals ("seven thousand five hundred", "eight hundred and twenty six")
        text = protecting_spoken_cardinals(&text, &mut replacements);

        // 1. Time patterns (anchor precedence: currency > time > bare number; explicit a.m./p.m. wins)
        text = protecting_time_patterns(&text, &mut replacements);

        // 2. Year patterns ("twenty twenty six" -> "2026", "nineteen ninety nine" -> "1999")
        text = protecting_year_patterns(&text, &mut replacements);

        // 2.5. Convert spoken date ordinals into shielded numeral placeholders
        //      before connector or ordinal passes can split them
        //      (e.g. "fifth of january" -> "5th of january",
        //      "January twenty eighth" -> "January 28th").
        text = normalizing_date_ordinals(&text, &mut replacements);

        // 3. Number connectors ("ten and fifteen" -> "10 and 15", "ten to fifteen" -> "10 to 15")
        text = protecting_number_connectors(&text, &mut replacements);

        // 4. "twenty four seven" -> "24/7"
        text = protecting_twenty_four_seven(&text, &mut replacements);

        // 4.5. Vague quantities ("a couple hundred", "a few thousand", "a few dozen", "dozens of")
        text = protecting_vague_quantities(&text, &mut replacements);

        // 5. Colloquial hundreds ("three sixty five" -> "365")
        text = normalizing_colloquial_hundreds(&text);

        // 6. Digit hundreds ("25 hundred" -> "2500", "250 hundred" -> "2500", "2005 hundred" -> "2500")
        text = normalizing_digit_hundreds(&text);

        // 6.5. Digit hundreds + word remainder ("100 forty" -> "140", "200 fifty five" -> "255")
        text = normalizing_digit_hundreds_plus_word_number(&text);

        // 7. Unit-anchored numeric fragments ("120 5 dollars" -> "$125")
        text = NumericFragmentRepair::repair(&text);

        // 7.5. Spoken fractions ("three quarters" -> "3/4", "two quarters" stays prose!),
        //      "two and a half" -> "2.5", "half a percent" -> "0.5 percent"
        text = normalizing_spoken_fractions(&text, &mut replacements);
        text = normalizing_and_a_half(&text);
        text = normalizing_half_a_percent(&text);

        // 8. Magnitude phrases ("75 thousand people" -> "75,000 people")
        text = protecting_magnitude_phrases(&text, &mut replacements);

        // 9. Ordinal adjectives ("first".."twelfth" unless after a month name)
        text = protecting_ordinal_words(&text, &mut replacements);

        // 10. Spoken digit sequences ("one two three" -> "123")
        text = preserving_spoken_digit_sequences(&text);

        // 10.5. Shield prose NeMo would damage: "for example", connectives around numbers,
        //       abbreviated unit words ("hours", "kilometers"), prose "one", and trailing punct.
        text = protecting_for_example(&text, &mut replacements);
        text = protecting_number_connectives(&text, &mut replacements);
        text = protecting_unit_words(&text, &mut replacements);
        text = protecting_prose_one(&text, &mut replacements);
        let (detached, punct_marks) = detaching_number_punctuation(&text);
        text = detached;

        // 11. Run `text-processing-rs` sentence-mode ITN with `disable_bare_second = true`,
        //     guarded by `WordBoundaryGuard` (policy: nemo) line-by-line so newlines survive.
        let nemo_input = text.clone();
        text = run_text_processing_rs_preserving_lines(&text);
        text = WordBoundaryGuard::restore(&nemo_input, &text, &WordBoundaryPolicy::nemo()).text;
        text = reattaching_number_punctuation(&text, &punct_marks);

        // 12. Restore all protected placeholders
        text = restoring_protected(&text, &replacements);

        // 12.5. Recompose dictated phone numbers
        text = PhoneNumberRecomposer::recompose(&text, phone_style);

        // 12.7. Mixed word/digit list uniformity ("seven, eleven, 23" -> "7, 11, 23")
        text = normalizing_numeric_list_uniformity(&text);

        // 13. Area measurements ("16 square meters" -> "16 m²")
        text = normalizing_area_measurements(&text);

        // 14. Dimension "by" ("4 m by 2 m" -> "4 m × 2 m")
        text = normalizing_dimension_by(&text);

        // 15. Spoken percent symbols ("ninety-nine %" -> "99%") & "25 percent" -> "25%"
        text = normalizing_spoken_percent_symbols(&text);
        text = normalizing_digit_percent_word(&text);

        // 16. Collapse space between digits and % ("99 %" -> "99%")
        text = collapsing_percent_spacing(&text);

        // 17. Collapse spoken decimals ("2 point 5" -> "2.5", "3 .6" -> "3.6")
        text = collapsing_decimal_point(&text);

        // 18. Collapse version spacing ("K 2.5" -> "K2.5")
        text = collapsing_version_spacing(&text);

        // 19. Normalize digit magnitudes ("75 k" -> "75k", "$5 k" -> "$5k")
        text = normalizing_digit_magnitudes(&text);

        // 20. Currency phrases over digit output ("5 grand" -> "$5k", "50 euros" -> "€50")
        text = normalizing_grand_amounts(&text);
        text = normalizing_euro_amounts(&text);

        // 21. Final house-style currency pass ("5,000 dollars" -> "$5,000", "€50 $0.20" -> "€50.20")
        text = CurrencyStyler::style(&text);

        text
    }
}

fn run_text_processing_rs_preserving_lines(text: &str) -> String {
    let opts = NormalizeOptions::new().with_disable_bare_second(true);
    if !text.contains('\n') {
        return normalize_sentence_with_options(text, opts);
    }
    text.split('\n')
        .map(|line| {
            if line.trim().is_empty() {
                line.to_string()
            } else {
                normalize_sentence_with_options(line, opts)
            }
        })
        .collect::<Vec<_>>()
        .join("\n")
}

// ---------------------------------------------------------------------------
// Token helpers
// ---------------------------------------------------------------------------

#[derive(Debug, Clone)]
struct SimpleToken {
    range: Range<usize>,
    lower: String,
    is_placeholder: bool,
}

fn scan_word_tokens(text: &str, placeholders: &HashMap<String, String>) -> Vec<SimpleToken> {
    scan_word_tokens_inner(text, placeholders, true)
}

/// Scans word tokens for date-ordinal and prose-ordinal passes without absorbing
/// surrounding quotes/apostrophes (`'twenty first of March'` keeps `'twenty` split).
fn scan_date_ordinal_tokens(text: &str, placeholders: &HashMap<String, String>) -> Vec<SimpleToken> {
    scan_word_tokens_inner(text, placeholders, false)
}

fn scan_word_tokens_inner(
    text: &str,
    placeholders: &HashMap<String, String>,
    include_apostrophes: bool,
) -> Vec<SimpleToken> {
    let mut out = Vec::new();
    let mut start: Option<usize> = None;

    let mut push_tok = |s: usize, e: usize| {
        let raw = &text[s..e];
        let (resolved, is_ph) = match placeholders.get(raw) {
            Some(orig) => (
                orig.split_whitespace().next().unwrap_or(raw).to_lowercase(),
                true,
            ),
            None => (raw.to_lowercase(), false),
        };
        out.push(SimpleToken {
            range: s..e,
            lower: resolved,
            is_placeholder: is_ph,
        });
    };

    for (idx, ch) in text.char_indices() {
        let is_tok = ch.is_alphanumeric()
            || ch == '_'
            || (include_apostrophes && matches!(ch, '\'' | '’'));
        if is_tok {
            if start.is_none() {
                start = Some(idx);
            }
        } else if let Some(s) = start.take() {
            push_tok(s, idx);
        }
    }
    if let Some(s) = start {
        push_tok(s, text.len());
    }
    out
}

fn scan_alnum_comma_tokens(text: &str) -> Vec<SimpleToken> {
    let mut out = Vec::new();
    let mut start: Option<usize> = None;

    for (idx, ch) in text.char_indices() {
        if ch.is_alphanumeric() || ch == ',' || ch == '_' || ch == '\'' || ch == '’' {
            if start.is_none() {
                start = Some(idx);
            }
        } else if let Some(s) = start.take() {
            let trimmed_end = text[s..idx].trim_end_matches(',').len() + s;
            let trimmed_start = s + (text[s..trimmed_end].len() - text[s..trimmed_end].trim_start_matches(',').len());
            if trimmed_start < trimmed_end {
                out.push(SimpleToken {
                    range: trimmed_start..trimmed_end,
                    lower: text[trimmed_start..trimmed_end].to_lowercase(),
                    is_placeholder: false,
                });
            }
        }
    }
    if let Some(s) = start {
        let trimmed_end = text[s..].trim_end_matches(',').len() + s;
        let trimmed_start = s + (text[s..trimmed_end].len() - text[s..trimmed_end].trim_start_matches(',').len());
        if trimmed_start < trimmed_end {
            out.push(SimpleToken {
                range: trimmed_start..trimmed_end,
                lower: text[trimmed_start..trimmed_end].to_lowercase(),
                is_placeholder: false,
            });
        }
    }
    out
}

fn next_placeholder(prefix: &str, replacements: &HashMap<String, String>) -> String {
    let mut n = replacements.len();
    loop {
        let key = format!("__resonant{prefix}{n}__");
        if !replacements.contains_key(&key) {
            return key;
        }
        n += 1;
    }
}

fn apply_byte_edits(text: &str, mut edits: Vec<(Range<usize>, String)>) -> String {
    if edits.is_empty() {
        return text.to_string();
    }
    edits.sort_by(|a, b| b.0.start.cmp(&a.0.start));
    let mut result = text.to_string();
    for (range, repl) in edits {
        result.replace_range(range, &repl);
    }
    result
}

fn is_plain_spaces(s: &str) -> bool {
    !s.is_empty() && s.chars().all(|c| c == ' ' || c == '\t')
}

fn is_whitespace_only(s: &str) -> bool {
    !s.is_empty() && s.chars().all(|c| c.is_whitespace())
}

fn skip_ascii_ws(text: &str, mut idx: usize) -> usize {
    let bytes = text.as_bytes();
    while idx < bytes.len() && bytes[idx].is_ascii_whitespace() {
        idx += 1;
    }
    idx
}

fn starts_with_word_ci(s: &str, word: &str) -> bool {
    if s.len() < word.len() {
        return false;
    }
    if !s.is_char_boundary(word.len()) {
        return false;
    }
    if !s[..word.len()].eq_ignore_ascii_case(word) {
        return false;
    }
    match s[word.len()..].chars().next() {
        None => true,
        Some(c) => !(c.is_alphanumeric() || c == '_'),
    }
}

fn ends_sentence(gap: &str) -> bool {
    gap.chars().any(|c| matches!(c, '.' | '!' | '?' | '\n'))
}

// ---------------------------------------------------------------------------
// Stage 0: Spoken emails, addresses, decimals, prose dot/period, bare "at"
// ---------------------------------------------------------------------------

const EMAIL_TLDS: &[&str] = &[
    "com", "org", "net", "edu", "gov", "mil", "int", "co", "io", "ai", "info", "biz", "xyz",
    "tech", "uk", "ca", "au", "de", "fr", "es", "nl", "se", "no", "fi", "dk", "ie", "ch", "pl",
    "pt", "cz", "eu", "jp", "cn", "br", "mx", "ru", "za", "nz", "kr", "tv", "fm", "gg", "ly",
    "sh", "cc", "ws",
];

const WEB_TLDS: &[&str] = &[
    "com", "org", "net", "edu", "gov", "io", "ai", "app", "dev", "co", "xyz", "ly", "fm", "gg",
    "tv", "uk", "de", "fr", "nl", "ch", "eu", "ca", "au", "es", "se", "dk", "fi", "ie", "pl", "pt",
    "cz", "jp", "nz", "br", "mx", "biz",
];

const SPOKEN_FILE_EXTS: &[&str] = &[
    "js", "ts", "jsx", "tsx", "json", "html", "css", "md", "py", "swift", "txt", "pdf", "png",
    "jpg", "csv", "yml", "yaml", "sh", "env", "rs",
];

const NON_EMAIL_DOMAIN_WORDS: &[&str] = &[
    "this", "that", "these", "those", "here", "there", "the", "it",
];

const NON_ADDRESS_MAIN_LABELS: &[&str] = &[
    "a", "an", "the", "this", "that", "these", "those", "here", "there", "it", "each", "every",
    "my", "your", "our", "their", "his", "her", "its",
];

#[derive(Debug, Clone)]
struct AddrToken {
    range: Range<usize>,
    raw: String,
    lower: String,
}

fn scan_addr_tokens(text: &str) -> Vec<AddrToken> {
    let mut out = Vec::new();
    let mut start: Option<usize> = None;
    for (idx, ch) in text.char_indices() {
        if ch.is_ascii_alphanumeric() || matches!(ch, '-' | '.' | '_' | '+' | '@' | '%') {
            if start.is_none() {
                start = Some(idx);
            }
        } else if let Some(s) = start.take() {
            let trimmed = text[s..idx].trim_end_matches('.');
            if !trimmed.is_empty() {
                let end = s + trimmed.len();
                out.push(AddrToken {
                    range: s..end,
                    raw: trimmed.to_string(),
                    lower: trimmed.to_lowercase(),
                });
            }
        }
    }
    if let Some(s) = start {
        let trimmed = text[s..].trim_end_matches('.');
        if !trimmed.is_empty() {
            let end = s + trimmed.len();
            out.push(AddrToken {
                range: s..end,
                raw: trimmed.to_string(),
                lower: trimmed.to_lowercase(),
            });
        }
    }
    out
}

fn protecting_spoken_email_addresses(
    text: &str,
    replacements: &mut HashMap<String, String>,
) -> String {
    let tokens = scan_addr_tokens(text);
    if tokens.len() < 5 {
        return text.to_string();
    }

    let mut edits: Vec<(Range<usize>, String)> = Vec::new();
    let mut i = 1;

    while i + 3 < tokens.len() {
        if tokens[i].lower != "at" {
            i += 1;
            continue;
        }
        // Check right side: `<label> (dot <label>)+`
        let dom_start = i + 1;
        if !is_plain_spaces(&text[tokens[i].range.end..tokens[dom_start].range.start]) {
            i += 1;
            continue;
        }
        let mut dom_end = dom_start;
        let mut labels = vec![tokens[dom_start].raw.clone()];
        while dom_end + 2 < tokens.len()
            && tokens[dom_end + 1].lower == "dot"
            && is_plain_spaces(&text[tokens[dom_end].range.end..tokens[dom_end + 1].range.start])
            && is_plain_spaces(&text[tokens[dom_end + 1].range.end..tokens[dom_end + 2].range.start])
            && tokens[dom_end + 2].lower != "dot"
        {
            labels.push(tokens[dom_end + 2].raw.clone());
            dom_end += 2;
        }

        if labels.len() < 2 {
            i += 1;
            continue;
        }
        let tld = labels.last().unwrap().to_lowercase();
        let main_label = labels[0].to_lowercase();
        if !EMAIL_TLDS.contains(&tld.as_str())
            || NON_EMAIL_DOMAIN_WORDS.contains(&main_label.as_str())
            || !labels[0].chars().any(|c| c.is_ascii_alphabetic())
        {
            i += 1;
            continue;
        }

        // Walk left from `i - 1` for local part: optional trailing digit words + connected segments
        if !is_plain_spaces(&text[tokens[i - 1].range.end..tokens[i].range.start]) {
            i += 1;
            continue;
        }
        let mut local_start = i - 1;
        let mut trailing_digits = Vec::new();
        while local_start > 0
            && single_digit_word_value(&tokens[local_start].lower).is_some()
            && is_plain_spaces(&text[tokens[local_start - 1].range.end..tokens[local_start].range.start])
        {
            trailing_digits.push(single_digit_word_value(&tokens[local_start].lower).unwrap());
            local_start -= 1;
        }
        trailing_digits.reverse();

        // If the head token itself is only a digit word (and we had trailing digits), bail
        if !trailing_digits.is_empty() && single_digit_word_value(&tokens[local_start].lower).is_some() {
            i += 1;
            continue;
        }

        // Absorb explicit connectors leftwards: `<word> (dot|underscore|dash|hyphen|plus) <word>`
        let mut local_parts: Vec<String> = vec![tokens[local_start].raw.clone()];
        while local_start >= 2
            && matches!(
                tokens[local_start - 1].lower.as_str(),
                "dot" | "underscore" | "dash" | "hyphen" | "plus"
            )
            && is_plain_spaces(&text[tokens[local_start - 2].range.end..tokens[local_start - 1].range.start])
            && is_plain_spaces(&text[tokens[local_start - 1].range.end..tokens[local_start].range.start])
        {
            let sym = match tokens[local_start - 1].lower.as_str() {
                "dot" => ".",
                "underscore" => "_",
                "dash" | "hyphen" => "-",
                "plus" => "+",
                _ => unreachable!(),
            };
            local_parts.push(sym.to_string());
            local_parts.push(tokens[local_start - 2].raw.clone());
            local_start -= 2;
        }
        local_parts.reverse();

        let mut local_str = local_parts.concat();
        for d in trailing_digits {
            local_str.push_str(&d.to_string());
        }
        if !local_str.chars().any(|c| c.is_ascii_alphanumeric()) || local_str.contains('@') {
            i += 1;
            continue;
        }

        let email = format!("{}@{}", local_str, labels.join(".")).to_lowercase();
        let placeholder = next_placeholder("email", replacements);
        replacements.insert(placeholder.clone(), email);
        edits.push((tokens[local_start].range.start..tokens[dom_end].range.end, placeholder));
        i = dom_end + 1;
    }

    apply_byte_edits(text, edits)
}

fn protecting_spoken_addresses(
    text: &str,
    replacements: &mut HashMap<String, String>,
) -> String {
    let tokens = scan_addr_tokens(text);
    if tokens.len() < 3 {
        return text.to_string();
    }

    let mut edits: Vec<(Range<usize>, String)> = Vec::new();
    let mut i = 0;

    while i + 2 < tokens.len() {
        if tokens[i].lower == "dot"
            || tokens[i + 1].lower != "dot"
            || tokens[i + 2].lower == "dot"
            || !is_plain_spaces(&text[tokens[i].range.end..tokens[i + 1].range.start])
            || !is_plain_spaces(&text[tokens[i + 1].range.end..tokens[i + 2].range.start])
        {
            i += 1;
            continue;
        }

        let mut labels = vec![tokens[i].raw.clone(), tokens[i + 2].raw.clone()];
        let mut end_idx = i + 2;

        while end_idx + 2 < tokens.len()
            && tokens[end_idx + 1].lower == "dot"
            && tokens[end_idx + 2].lower != "dot"
            && is_plain_spaces(&text[tokens[end_idx].range.end..tokens[end_idx + 1].range.start])
            && is_plain_spaces(&text[tokens[end_idx + 1].range.end..tokens[end_idx + 2].range.start])
        {
            labels.push(tokens[end_idx + 2].raw.clone());
            end_idx += 2;
        }

        // Optional `slash <segment>` path
        let mut path_segments: Vec<String> = Vec::new();
        while end_idx + 2 < tokens.len()
            && tokens[end_idx + 1].lower == "slash"
            && tokens[end_idx + 2].lower != "dot"
            && is_plain_spaces(&text[tokens[end_idx].range.end..tokens[end_idx + 1].range.start])
            && is_plain_spaces(&text[tokens[end_idx + 1].range.end..tokens[end_idx + 2].range.start])
        {
            let mut seg = tokens[end_idx + 2].raw.clone();
            end_idx += 2;
            if end_idx + 2 < tokens.len()
                && tokens[end_idx + 1].lower == "dot"
                && SPOKEN_FILE_EXTS.contains(&tokens[end_idx + 2].lower.as_str())
                && is_plain_spaces(&text[tokens[end_idx].range.end..tokens[end_idx + 1].range.start])
                && is_plain_spaces(&text[tokens[end_idx + 1].range.end..tokens[end_idx + 2].range.start])
            {
                seg.push('.');
                seg.push_str(&tokens[end_idx + 2].lower);
                end_idx += 2;
            }
            path_segments.push(seg);
        }

        let main_lower = labels[0].to_lowercase();
        let suffix = labels.last().unwrap().to_lowercase();
        let valid_main = !NON_ADDRESS_MAIN_LABELS.contains(&main_lower.as_str())
            && labels[0].chars().any(|c| c.is_ascii_alphabetic());

        let assembled = if !valid_main {
            None
        } else if WEB_TLDS.contains(&suffix.as_str()) {
            let path = if path_segments.is_empty() {
                String::new()
            } else {
                format!("/{}", path_segments.join("/"))
            };
            Some(format!("{}{}", labels.join(".").to_lowercase(), path))
        } else if SPOKEN_FILE_EXTS.contains(&suffix.as_str())
            && labels.len() == 2
            && path_segments.is_empty()
        {
            Some(format!("{}.{}", labels[0], suffix))
        } else {
            None
        };

        if let Some(addr) = assembled {
            let placeholder = next_placeholder("address", replacements);
            replacements.insert(placeholder.clone(), addr);
            edits.push((tokens[i].range.start..tokens[end_idx].range.end, placeholder));
            i = end_idx + 1;
        } else {
            i += 1;
        }
    }

    apply_byte_edits(text, edits)
}

fn protecting_spoken_decimals(
    text: &str,
    replacements: &mut HashMap<String, String>,
) -> String {
    let tokens = scan_word_tokens(text, replacements);
    if tokens.len() < 3 {
        return text.to_string();
    }
    let mut edits: Vec<(Range<usize>, String)> = Vec::new();
    let mut i = 0;

    while i + 2 < tokens.len() {
        if tokens[i + 1].lower != "dot"
            || !is_plain_spaces(&text[tokens[i].range.end..tokens[i + 1].range.start])
            || !is_plain_spaces(&text[tokens[i + 1].range.end..tokens[i + 2].range.start])
        {
            i += 1;
            continue;
        }
        // Skip chained dots or multi-word integers
        if i > 0
            && (tokens[i - 1].lower == "dot" || is_basic_number_token(&tokens[i - 1].lower))
            && is_plain_spaces(&text[tokens[i - 1].range.end..tokens[i].range.start])
        {
            i += 1;
            continue;
        }
        let int_str = if tokens[i].lower.bytes().all(|b| b.is_ascii_digit()) {
            tokens[i].lower.clone()
        } else if let Some(v) =
            cardinal_word_value(&tokens[i].lower).or_else(|| zero_word_value(&tokens[i].lower))
        {
            if v < 100 {
                v.to_string()
            } else {
                i += 1;
                continue;
            }
        } else {
            i += 1;
            continue;
        };

        let mut frac = String::new();
        let mut end_idx = i + 1;
        let mut j = i + 2;
        while j < tokens.len() {
            if j > i + 2 && !is_plain_spaces(&text[tokens[j - 1].range.end..tokens[j].range.start]) {
                break;
            }
            if tokens[j].lower.len() == 1 && tokens[j].lower.bytes().all(|b| b.is_ascii_digit()) {
                frac.push_str(&tokens[j].lower);
                end_idx = j;
                j += 1;
            } else if let Some(d) = single_digit_word_value(&tokens[j].lower) {
                frac.push_str(&d.to_string());
                end_idx = j;
                j += 1;
            } else {
                break;
            }
        }
        if frac.is_empty() {
            i += 1;
            continue;
        }
        if end_idx + 1 < tokens.len() && tokens[end_idx + 1].lower == "dot" {
            i += 1;
            continue;
        }

        let placeholder = next_placeholder("decimal", replacements);
        replacements.insert(placeholder.clone(), format!("{int_str}.{frac}"));
        edits.push((tokens[i].range.start..tokens[end_idx].range.end, placeholder));
        i = end_idx + 1;
    }

    apply_byte_edits(text, edits)
}

fn protecting_prose_dot(text: &str, replacements: &mut HashMap<String, String>) -> String {
    let tokens = scan_word_tokens(text, replacements);
    let mut edits = Vec::new();
    for i in 0..tokens.len() {
        if tokens[i].is_placeholder || tokens[i].lower != "dot" {
            continue;
        }
        let prev = if i > 0 { Some(tokens[i - 1].lower.as_str()) } else { None };
        let next = if i + 1 < tokens.len() {
            Some(tokens[i + 1].lower.as_str())
        } else {
            None
        };
        if prev == Some("dot") || next == Some("dot") {
            continue;
        }
        if prev.is_some_and(is_basic_number_token) && next.is_some_and(is_basic_number_token) {
            continue;
        }
        let placeholder = next_placeholder("dot", replacements);
        replacements.insert(placeholder.clone(), text[tokens[i].range.clone()].to_string());
        edits.push((tokens[i].range.clone(), placeholder));
    }
    apply_byte_edits(text, edits)
}

const PROSE_PERIOD_DETERMINERS: &[&str] = &[
    "a", "an", "the", "this", "that", "each", "every", "any", "some", "no", "another", "my",
    "your", "his", "her", "its", "our", "their", "what", "which", "whose", "per",
];

const PROSE_PERIOD_MODIFIERS: &[&str] = &[
    "first", "second", "third", "fourth", "fifth", "sixth", "seventh", "eighth", "ninth", "tenth",
    "time", "trial", "grace", "waiting", "notice", "billing", "probation", "probationary",
    "lockup", "vesting", "retention", "lookback", "blackout", "incubation", "gestation",
    "warranty", "onboarding", "warmup", "cooling", "exam", "school", "holiday", "winter", "summer",
    "spring", "fall", "autumn", "election", "campaign", "recession", "pandemic", "lockdown",
    "quarantine", "renaissance", "baroque", "victorian", "colonial", "short", "shorter",
    "shortest", "long", "longer", "longest", "brief", "extended", "prolonged", "compressed",
    "limited", "certain", "given", "specific", "fixed", "initial", "final", "current", "previous",
    "past", "recent", "last", "next", "following", "preceding", "early", "late", "modern",
    "ancient", "quiet", "busy", "slow", "hard", "tough", "difficult", "challenging", "entire",
    "whole", "full", "same", "new", "old", "pay", "tax", "fiscal", "lunch", "class", "rest",
    "sleep", "work", "growth", "peak", "study", "training", "testing", "reporting", "accounting",
    "recovery", "holding", "evaluation", "transition", "return", "refund", "cancellation",
    "subscription", "contract", "lease", "rental", "loan", "repayment",
];

const PROSE_PERIOD_FOLLOWERS: &[&str] = &[
    "piece", "pieces", "drama", "dramas", "cramps", "pain", "symptoms", "tracker", "tracking",
    "products",
];

fn protecting_prose_period(text: &str, replacements: &mut HashMap<String, String>) -> String {
    let tokens = scan_word_tokens(text, replacements);
    let mut edits = Vec::new();
    for i in 0..tokens.len() {
        if tokens[i].is_placeholder || tokens[i].lower != "period" {
            continue;
        }
        let range = &tokens[i].range;
        let is_prose = {
            let attached_before = range.start > 0
                && !text[..range.start]
                    .chars()
                    .next_back()
                    .unwrap()
                    .is_whitespace();
            let attached_after = range.end < text.len()
                && !text[range.end..].chars().next().unwrap().is_whitespace();
            let after_sentence_punct = text[..range.start]
                .chars()
                .rev()
                .find(|c| !c.is_whitespace())
                .is_some_and(|c| matches!(c, '.' | '!' | '?'));

            let prev_is_prose_cue = i > 0
                && is_plain_spaces(&text[tokens[i - 1].range.end..range.start])
                && tokens[i - 1].lower != "period"
                && (PROSE_PERIOD_DETERMINERS.contains(&tokens[i - 1].lower.as_str())
                    || (PROSE_PERIOD_MODIFIERS.contains(&tokens[i - 1].lower.as_str())
                        && (1..=3).any(|back| {
                            i > back
                                && PROSE_PERIOD_DETERMINERS
                                    .contains(&tokens[i - 1 - back].lower.as_str())
                        })));

            let next_is_prose_cue = i + 1 < tokens.len()
                && is_plain_spaces(&text[range.end..tokens[i + 1].range.start])
                && text[tokens[i + 1].range.start..]
                    .chars()
                    .next()
                    .is_some_and(|c| c.is_lowercase())
                && ((tokens[i + 1].lower == "of"
                    && tokens.get(i + 2).map(|t| t.lower.as_str()) != Some("course"))
                    || PROSE_PERIOD_FOLLOWERS.contains(&tokens[i + 1].lower.as_str()));

            attached_before
                || attached_after
                || after_sentence_punct
                || prev_is_prose_cue
                || next_is_prose_cue
        };

        if is_prose {
            let placeholder = next_placeholder("period", replacements);
            replacements.insert(placeholder.clone(), text[range.clone()].to_string());
            edits.push((range.clone(), placeholder));
        }
    }
    apply_byte_edits(text, edits)
}

fn protecting_prepositional_at(text: &str, replacements: &mut HashMap<String, String>) -> String {
    let tokens = scan_word_tokens(text, replacements);
    let mut edits = Vec::new();
    for i in 0..tokens.len() {
        if tokens[i].is_placeholder || tokens[i].lower != "at" {
            continue;
        }
        if i + 1 < tokens.len()
            && tokens[i + 1].lower == "sign"
            && is_whitespace_only(&text[tokens[i].range.end..tokens[i + 1].range.start])
        {
            continue;
        }
        let placeholder = next_placeholder("at", replacements);
        replacements.insert(placeholder.clone(), text[tokens[i].range.clone()].to_string());
        edits.push((tokens[i].range.clone(), placeholder));
    }
    apply_byte_edits(text, edits)
}

const SPOKEN_PUNCTUATION_TERMS: &[&str] = &[
    "exclamation point",
    "exclamation mark",
    "question mark",
    "open parenthesis",
    "close parenthesis",
    "left parenthesis",
    "right parenthesis",
    "open bracket",
    "close bracket",
    "left bracket",
    "right bracket",
    "open brace",
    "close brace",
    "left brace",
    "right brace",
    "double quote",
    "single quote",
    "forward slash",
    "back slash",
    "at sign",
    "semicolon",
    "ampersand",
    "asterisk",
    "ellipsis",
    "underscore",
    "period",
    "hyphen",
    "equals",
    "comma",
    "colon",
    "tilde",
    "slash",
    "dash",
    "hash",
    "plus",
    "pipe",
    "dot",
];

fn protecting_spoken_punctuation(text: &str, replacements: &mut HashMap<String, String>) -> String {
    let tokens = scan_word_tokens(text, replacements);
    let mut edits = Vec::new();
    let mut i = 0;

    while i < tokens.len() {
        if tokens[i].is_placeholder {
            i += 1;
            continue;
        }
        let mut matched: Option<usize> = None;
        for &term in SPOKEN_PUNCTUATION_TERMS {
            let parts: Vec<&str> = term.split_whitespace().collect();
            if i + parts.len() > tokens.len() {
                continue;
            }
            let ok = parts.iter().enumerate().all(|(k, &w)| {
                !tokens[i + k].is_placeholder
                    && tokens[i + k].lower == w
                    && (k == 0
                        || is_whitespace_only(
                            &text[tokens[i + k - 1].range.end..tokens[i + k].range.start],
                        ))
            });
            if ok {
                matched = Some(parts.len());
                break;
            }
        }
        if let Some(len) = matched {
            let range = tokens[i].range.start..tokens[i + len - 1].range.end;
            let placeholder = next_placeholder("punct", replacements);
            replacements.insert(placeholder.clone(), text[range.clone()].to_string());
            edits.push((range, placeholder));
            i += len;
        } else {
            i += 1;
        }
    }

    apply_byte_edits(text, edits)
}

// ---------------------------------------------------------------------------
// Stage 0.6 & 0.65: Hyphenated cardinals, "per cent", "one" idioms,
//                   casual/vague phrases, qualified currencies
// ---------------------------------------------------------------------------

fn normalizing_hyphenated_cardinals(text: &str) -> String {
    let mut result = text.to_string();
    // Unhyphenate `<tens>-<ones>` (or digitize if followed by `-<letter>` modifier)
    let mut edits: Vec<(Range<usize>, String)> = Vec::new();
    let bytes = result.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        if let Some(ch) = result[i..].chars().next() {
            if ch.is_alphabetic() {
                let prev_ok = i == 0 || {
                    let prev = result[..i].chars().next_back().unwrap();
                    !prev.is_alphabetic() && prev != '-'
                };
                let word_start = i;
                while i < bytes.len() && result[i..].chars().next().is_some_and(|c| c.is_alphabetic()) {
                    i += result[i..].chars().next().unwrap().len_utf8();
                }
                let word1_end = i;
                if prev_ok && i < bytes.len() && bytes[i] == b'-' {
                    if let Some(tens) = tens_word_value(&result[word_start..word1_end].to_lowercase()) {
                        let w2_start = i + 1;
                        let mut w2_end = w2_start;
                        while w2_end < bytes.len()
                            && result[w2_end..]
                                .chars()
                                .next()
                                .is_some_and(|c| c.is_alphabetic())
                        {
                            w2_end += result[w2_end..].chars().next().unwrap().len_utf8();
                        }
                        if let Some(ones) = ones_word_value(&result[w2_start..w2_end].to_lowercase()) {
                            let continues_modifier = result[w2_end..].starts_with('-')
                                && result[w2_end + 1..]
                                    .chars()
                                    .next()
                                    .is_some_and(|c| c.is_alphabetic());
                            let repl = if continues_modifier {
                                (tens + ones).to_string()
                            } else {
                                format!(
                                    "{} {}",
                                    &result[word_start..word1_end],
                                    &result[w2_start..w2_end]
                                )
                            };
                            edits.push((word_start..w2_end, repl));
                            i = w2_end;
                            continue;
                        }
                    }
                }
            } else {
                i += ch.len_utf8();
            }
        }
    }
    result = apply_byte_edits(&result, edits);

    // Fold `<number> per cent` -> `<number> percent`
    let empty = HashMap::new();
    let tokens = scan_word_tokens(&result, &empty);
    let mut pc_edits = Vec::new();
    for i in 0..tokens.len().saturating_sub(2) {
        if tokens[i + 1].lower == "per"
            && tokens[i + 2].lower == "cent"
            && is_whitespace_only(&result[tokens[i].range.end..tokens[i + 1].range.start])
            && is_whitespace_only(&result[tokens[i + 1].range.end..tokens[i + 2].range.start])
            && (is_basic_number_token(&tokens[i].lower) || tokens[i].lower == "hundred")
        {
            pc_edits.push((tokens[i + 1].range.start..tokens[i + 2].range.end, "percent".to_string()));
        }
    }
    apply_byte_edits(&result, pc_edits)
}

fn protecting_one_idioms(text: &str, replacements: &mut HashMap<String, String>) -> String {
    let tokens = scan_word_tokens(text, replacements);
    let mut edits = Vec::new();
    let mut i = 0;
    while i + 2 < tokens.len() {
        if tokens[i].lower == "one"
            && matches!(tokens[i + 1].lower.as_str(), "to" | "on" | "by")
            && tokens[i + 2].lower == "one"
            && is_whitespace_only(&text[tokens[i].range.end..tokens[i + 1].range.start])
            && is_whitespace_only(&text[tokens[i + 1].range.end..tokens[i + 2].range.start])
        {
            let range = tokens[i].range.start..tokens[i + 2].range.end;
            let prev_hyphen = range.start > 0 && text[..range.start].ends_with('-');
            let next_hyphen = text[range.end..].starts_with('-');
            if !prev_hyphen && !next_hyphen {
                let placeholder = next_placeholder("oneidiom", replacements);
                replacements.insert(placeholder.clone(), text[range.clone()].to_string());
                edits.push((range, placeholder));
                i += 3;
                continue;
            }
        }
        i += 1;
    }
    apply_byte_edits(text, edits)
}

/// Shields casual currency slang (`"fifty bucks"`), vague plural phrases (`"dozens of"`,
/// `"hundreds of"`, `"thousands of"`, `"a couple hundred"`, `"a few dozen"`), and
/// qualified currencies (`"fifty Australian dollars"`, `"20 Canadian dollars"`) so they
/// remain prose per `ITNProcessor.swift` and `Tests/ResonantTests/ITNNumberFormattingTests.swift`.
fn protecting_casual_and_qualified_phrases(
    text: &str,
    replacements: &mut HashMap<String, String>,
) -> String {
    let tokens = scan_word_tokens(text, replacements);
    if tokens.len() < 2 {
        return text.to_string();
    }
    let mut edits: Vec<(Range<usize>, String)> = Vec::new();
    let mut i = 0;

    while i < tokens.len() {
        if tokens[i].is_placeholder {
            i += 1;
            continue;
        }

        // 1. Vague plural phrases: "dozens of", "hundreds of", "thousands of", "millions of"
        if i + 1 < tokens.len()
            && matches!(
                tokens[i].lower.as_str(),
                "dozens" | "hundreds" | "thousands" | "millions" | "billions"
            )
            && tokens[i + 1].lower == "of"
            && is_whitespace_only(&text[tokens[i].range.end..tokens[i + 1].range.start])
        {
            let range = tokens[i].range.start..tokens[i + 1].range.end;
            let ph = next_placeholder("vague", replacements);
            replacements.insert(ph.clone(), text[range.clone()].to_string());
            edits.push((range, ph));
            i += 2;
            continue;
        }

        // 2. Casual/vague prefix: "(a) (couple|few|several) (of)? (hundred|thousand|million|billion|dozen|dollars|bucks)"
        if matches!(tokens[i].lower.as_str(), "couple" | "few" | "several") {
            let mut j = i + 1;
            if j < tokens.len()
                && tokens[j].lower == "of"
                && is_whitespace_only(&text[tokens[j - 1].range.end..tokens[j].range.start])
            {
                j += 1;
            }
            if j < tokens.len()
                && is_whitespace_only(&text[tokens[j - 1].range.end..tokens[j].range.start])
                && matches!(
                    tokens[j].lower.as_str(),
                    "hundred" | "thousand" | "million" | "billion" | "dozen" | "dollars" | "bucks"
                )
            {
                let start_idx = if i > 0
                    && tokens[i - 1].lower == "a"
                    && is_whitespace_only(&text[tokens[i - 1].range.end..tokens[i].range.start])
                {
                    i - 1
                } else {
                    i
                };
                let range = tokens[start_idx].range.start..tokens[j].range.end;
                let ph = next_placeholder("vague", replacements);
                replacements.insert(ph.clone(), text[range.clone()].to_string());
                edits.push((range, ph));
                i = j + 1;
                continue;
            }
        }

        // 3. Number run followed by "buck"/"bucks" (casual slang stays prose: "fifty bucks")
        //    OR followed by `<qualifier> <currency_unit>` ("fifty Australian dollars", "20 Canadian dollars")
        if is_number_phrase_start(&tokens[i].lower) {
            let mut num_end = i;
            while num_end + 1 < tokens.len()
                && is_plain_spaces(&text[tokens[num_end].range.end..tokens[num_end + 1].range.start])
                && is_number_phrase_continuation(&tokens[num_end + 1].lower)
            {
                num_end += 1;
            }

            let next_idx = num_end + 1;
            if next_idx < tokens.len()
                && is_plain_spaces(&text[tokens[num_end].range.end..tokens[next_idx].range.start])
            {
                // Casual "bucks"
                if matches!(tokens[next_idx].lower.as_str(), "buck" | "bucks") {
                    let range = tokens[i].range.start..tokens[next_idx].range.end;
                    let ph = next_placeholder("casual", replacements);
                    replacements.insert(ph.clone(), text[range.clone()].to_string());
                    edits.push((range, ph));
                    i = next_idx + 1;
                    continue;
                }

                // Single-word qualified currency: "<num> Australian dollars" / "20 Canadian dollars"
                if next_idx + 1 < tokens.len()
                    && CURRENCY_QUALIFIERS.contains(&tokens[next_idx].lower.as_str())
                    && QUALIFIED_CURRENCY_UNITS.contains(&tokens[next_idx + 1].lower.as_str())
                    && is_plain_spaces(
                        &text[tokens[next_idx].range.end..tokens[next_idx + 1].range.start],
                    )
                {
                    let range = tokens[i].range.start..tokens[next_idx + 1].range.end;
                    let ph = next_placeholder("qualcur", replacements);
                    replacements.insert(ph.clone(), text[range.clone()].to_string());
                    edits.push((range, ph));
                    i = next_idx + 2;
                    continue;
                }

                // Two-word qualified currency: "<num> New Zealand dollars" / "<num> Hong Kong dollars"
                if next_idx + 2 < tokens.len()
                    && TWO_WORD_CURRENCY_QUALIFIERS.contains(&(
                        tokens[next_idx].lower.as_str(),
                        tokens[next_idx + 1].lower.as_str(),
                    ))
                    && QUALIFIED_CURRENCY_UNITS.contains(&tokens[next_idx + 2].lower.as_str())
                    && is_plain_spaces(
                        &text[tokens[next_idx].range.end..tokens[next_idx + 1].range.start],
                    )
                    && is_plain_spaces(
                        &text[tokens[next_idx + 1].range.end..tokens[next_idx + 2].range.start],
                    )
                {
                    let range = tokens[i].range.start..tokens[next_idx + 2].range.end;
                    let ph = next_placeholder("qualcur", replacements);
                    replacements.insert(ph.clone(), text[range.clone()].to_string());
                    edits.push((range, ph));
                    i = next_idx + 3;
                    continue;
                }
            }
        }

        i += 1;
    }

    apply_byte_edits(text, edits)
}

fn is_number_phrase_start(w: &str) -> bool {
    w.bytes().all(|b| b.is_ascii_digit()) || cardinal_word_value(w).is_some()
}

fn is_number_phrase_continuation(w: &str) -> bool {
    cardinal_word_value(w).is_some()
        || matches!(w, "hundred" | "thousand" | "million" | "billion" | "and")
}

// ---------------------------------------------------------------------------
// Stage 0.75: Enumerated number lists
// ---------------------------------------------------------------------------

const ENUMERATION_CUES: &[&str] = &[
    "number", "numbers", "page", "pages", "item", "items", "chapter", "chapters", "question",
    "questions", "line", "lines", "figure", "figures", "section", "sections", "row", "rows",
    "verse", "verses", "episode", "episodes", "problem", "problems", "exercise", "exercises",
    "track", "tracks", "seat", "seats", "room", "rooms", "gate", "gates", "level", "levels",
    "unit", "units", "size", "sizes", "channel", "channels",
];

struct EnumToken {
    value: u64,
    is_ones_word: bool,
    is_tens_base: bool,
    comma_follows: bool,
}

fn normalizing_enumerated_number_lists(text: &str) -> String {
    let empty = HashMap::new();
    let tokens = scan_word_tokens(text, &empty);
    if tokens.len() < 3 {
        return text.to_string();
    }

    let mut edits: Vec<(Range<usize>, String)> = Vec::new();
    let mut i = 0;

    while i + 2 < tokens.len() {
        if !ENUMERATION_CUES.contains(&tokens[i].lower.as_str()) {
            i += 1;
            continue;
        }
        if !is_plain_spaces(&text[tokens[i].range.end..tokens[i + 1].range.start]) {
            i += 1;
            continue;
        }

        let mut parsed = Vec::new();
        let mut had_commas = false;
        let mut j = i + 1;

        while j < tokens.len() {
            if j > i + 1 {
                let gap = &text[tokens[j - 1].range.end..tokens[j].range.start];
                let ok_gap = is_plain_spaces(gap)
                    || (gap.starts_with(',') && is_plain_spaces(&gap[1..]));
                if !ok_gap {
                    break;
                }
            }
            let w = tokens[j].lower.as_str();
            let comma_follows = text[tokens[j].range.end..].starts_with(',');
            let item = if (1..=4).contains(&w.len()) && w.bytes().all(|b| b.is_ascii_digit()) {
                w.parse::<u64>().ok().map(|v| EnumToken {
                    value: v,
                    is_ones_word: false,
                    is_tens_base: v % 10 == 0 && (20..=90).contains(&v),
                    comma_follows,
                })
            } else if let Some(v) = ones_word_value(w) {
                Some(EnumToken {
                    value: v,
                    is_ones_word: true,
                    is_tens_base: false,
                    comma_follows,
                })
            } else if let Some(v) = teens_word_value(w) {
                Some(EnumToken {
                    value: v,
                    is_ones_word: false,
                    is_tens_base: false,
                    comma_follows,
                })
            } else if let Some(v) = tens_word_value(w) {
                Some(EnumToken {
                    value: v,
                    is_ones_word: false,
                    is_tens_base: true,
                    comma_follows,
                })
            } else if w == "zero" {
                Some(EnumToken {
                    value: 0,
                    is_ones_word: false,
                    is_tens_base: false,
                    comma_follows,
                })
            } else {
                None
            };

            let Some(item) = item else { break };
            if j + 1 < tokens.len()
                && text[tokens[j].range.end..tokens[j + 1].range.start].starts_with(',')
            {
                had_commas = true;
            }
            parsed.push(item);
            j += 1;
        }

        if parsed.len() >= 2 {
            // Maximal-munch tens + ones grouping
            let mut groups = Vec::new();
            let mut k = 0;
            while k < parsed.len() {
                if parsed[k].is_tens_base
                    && !parsed[k].comma_follows
                    && k + 1 < parsed.len()
                    && parsed[k + 1].is_ones_word
                {
                    groups.push(parsed[k].value + parsed[k + 1].value);
                    k += 2;
                } else {
                    groups.push(parsed[k].value);
                    k += 1;
                }
            }

            if groups.len() >= 2 {
                let plural_cue = tokens[i].lower.ends_with('s');
                let list = groups
                    .iter()
                    .map(|g| g.to_string())
                    .collect::<Vec<_>>()
                    .join(", ");
                let replacement = if plural_cue || had_commas {
                    Some(list)
                } else if groups.len() == 2
                    && (1..=99).contains(&groups[0])
                    && (10..=99).contains(&groups[1])
                {
                    Some(format!("{}{}", groups[0], groups[1]))
                } else if groups.len() >= 3 && groups.iter().any(|&g| g >= 10) {
                    Some(list)
                } else {
                    None
                };

                if let Some(repl) = replacement {
                    edits.push((tokens[i + 1].range.start..tokens[j - 1].range.end, repl));
                    i = j;
                    continue;
                }
            }
        }
        i += 1;
    }

    apply_byte_edits(text, edits)
}

// ---------------------------------------------------------------------------
// Stage 0.8: Spoken cardinals
// ---------------------------------------------------------------------------

fn protecting_spoken_cardinals(text: &str, replacements: &mut HashMap<String, String>) -> String {
    let tokens = scan_word_tokens(text, replacements);
    if tokens.is_empty() {
        return text.to_string();
    }

    let words: Vec<&str> = tokens.iter().map(|t| t.lower.as_str()).collect();
    let joins_next: Vec<bool> = (0..tokens.len())
        .map(|idx| {
            idx + 1 < tokens.len()
                && text[tokens[idx].range.end..tokens[idx + 1].range.start]
                    .chars()
                    .all(|c| c.is_whitespace())
        })
        .collect();
    let touches_next: Vec<bool> = (0..tokens.len())
        .map(|idx| {
            joins_next[idx]
                || (idx + 1 < tokens.len()
                    && words[idx].chars().next().is_some_and(|c| c.is_ascii_digit())
                    && words[idx + 1].chars().next().is_some_and(|c| c.is_ascii_digit())
                    && matches!(
                        &text[tokens[idx].range.end..tokens[idx + 1].range.start],
                        "." | ","
                    ))
        })
        .collect();

    let mut edits: Vec<(Range<usize>, String)> = Vec::new();
    let mut index = 0;

    while index < words.len() {
        if tokens[index].is_placeholder
            || !starts_cardinal(words[index])
            || (index > 0 && touches_next[index - 1] && continues_number(words[index - 1]))
        {
            index += 1;
            continue;
        }

        let mut phrase_end = index;
        while phrase_end + 1 < words.len() && phrase_end - index < 32 && joins_next[phrase_end] {
            if tokens[phrase_end + 1].is_placeholder {
                break;
            }
            phrase_end += 1;
        }
        let phrase = &words[index..=phrase_end];
        let allows_and = index == 0 || words[index - 1] != "between";

        let followed_by_number = |m: SpokenCardinalMatch| -> bool {
            let last = index + m.token_count - 1;
            last + 1 < words.len() && touches_next[last] && continues_number(words[last + 1])
        };

        let Some(mut matched) = SpokenCardinal::parse(phrase, 0, allows_and) else {
            index += 1;
            continue;
        };

        if followed_by_number(matched) && allows_and {
            if let Some(split) = SpokenCardinal::parse(phrase, 0, false) {
                if !followed_by_number(split) {
                    matched = split;
                }
            }
        }

        let claimed = if matched.has_scale {
            !(phrase[0] == "a" && matched.token_count == 2)
        } else {
            matched.has_hundreds_remainder
        };
        let is_range_ep = is_cardinal_range_endpoint(index, matched.token_count, &words, &joins_next);

        if !(claimed || is_range_ep) {
            index += 1;
            continue;
        }

        let last = index + matched.token_count - 1;
        if followed_by_number(matched) {
            index = last + 1;
            continue;
        }

        let range = tokens[index].range.start..tokens[last].range.end;
        let is_amount = NumberContext::currency_or_rate_follows(range.end, text);
        let reads_as_year = !is_amount
            && phrase.starts_with(&["two", "thousand"])
            && (2001..=2099).contains(&matched.value);
        let formatted = if matched.value < 1_000 || reads_as_year {
            matched.value.to_string()
        } else {
            format_with_commas(matched.value)
        };

        let ph = next_placeholder("cardinal", replacements);
        replacements.insert(ph.clone(), formatted);
        edits.push((range, ph));
        index = last + 1;
    }

    apply_byte_edits(text, edits)
}

fn starts_cardinal(word: &str) -> bool {
    word == "a" || starts_number(word)
}

fn starts_number(word: &str) -> bool {
    word.chars().next().is_some_and(|c| c.is_ascii_digit()) || cardinal_word_value(word).is_some()
}

fn continues_number(word: &str) -> bool {
    word.chars().next().is_some_and(|c| c.is_ascii_digit())
        || cardinal_word_value(word).is_some()
        || zero_word_value(word).is_some()
        || word == "hundred"
        || scale_word_value(word).is_some()
        || matches!(word, "point" | "double" | "triple")
}

fn is_cardinal_range_endpoint(
    start: usize,
    count: usize,
    words: &[&str],
    joins_next: &[bool],
) -> bool {
    if !words[start..start + count].contains(&"hundred") {
        return false;
    }
    let last = start + count - 1;
    if last + 2 < words.len()
        && joins_next[last]
        && joins_next[last + 1]
        && matches!(words[last + 1], "and" | "to" | "through" | "or")
        && starts_number(words[last + 2])
    {
        return true;
    }
    if start >= 2
        && joins_next[start - 2]
        && joins_next[start - 1]
        && matches!(words[start - 1], "and" | "to" | "through" | "or")
        && continues_number(words[start - 2])
    {
        return true;
    }
    false
}

// ---------------------------------------------------------------------------
// Stage 1: Time patterns (currency > time > bare number; explicit a.m./p.m. wins)
// ---------------------------------------------------------------------------

fn hour_word_value(word: &str) -> Option<u64> {
    match word {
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
        _ => None,
    }
}

fn minute_tens_value(word: &str) -> Option<u64> {
    match word {
        "twenty" => Some(20),
        "thirty" => Some(30),
        "forty" => Some(40),
        "fifty" => Some(50),
        _ => None,
    }
}

fn parse_ampm_after(text: &str, byte_end: usize) -> Option<(usize, &'static str)> {
    let rest = &text[byte_end..];
    let ws = rest.bytes().take_while(|b| b.is_ascii_whitespace()).count();
    if ws == 0 {
        return None;
    }
    let after = &rest[ws..];
    // Match `a.m.`, `a. m.`, `a m`, `am`, `p.m.`, `p. m.`, `p m`, `pm` with word boundary
    let candidates: &[(&str, &'static str)] = &[
        ("a. m.", " a.m."),
        ("p. m.", " p.m."),
        ("a.m.", " a.m."),
        ("p.m.", " p.m."),
        ("a m", " a.m."),
        ("p m", " p.m."),
        ("a.m", " a.m."),
        ("p.m", " p.m."),
        ("am", " a.m."),
        ("pm", " p.m."),
    ];
    for &(pat, formatted) in candidates {
        if after.len() >= pat.len()
            && after.is_char_boundary(pat.len())
            && after[..pat.len()].eq_ignore_ascii_case(pat)
        {
            let boundary_ok = match after[pat.len()..].chars().next() {
                None => true,
                Some(c) => !(c.is_alphanumeric() || c == '_'),
            };
            if boundary_ok {
                return Some((byte_end + ws + pat.len(), formatted));
            }
        }
    }
    None
}

fn protecting_time_patterns(text: &str, replacements: &mut HashMap<String, String>) -> String {
    let tokens = scan_word_tokens(text, replacements);
    if tokens.len() < 2 {
        return text.to_string();
    }

    let mut edits: Vec<(Range<usize>, String)> = Vec::new();
    let mut i = 0;

    while i + 1 < tokens.len() {
        if tokens[i].is_placeholder || tokens[i + 1].is_placeholder {
            i += 1;
            continue;
        }
        let Some(hour) = hour_word_value(&tokens[i].lower) else {
            i += 1;
            continue;
        };
        if !is_plain_spaces(&text[tokens[i].range.end..tokens[i + 1].range.start]) {
            i += 1;
            continue;
        }

        // Parse minute: `oh <ones>` | `<tens 20..50> <ones>` | `<teens>` | `<tens 20..50>`
        let (minute, min_end_idx) = if tokens[i + 1].lower == "oh"
            && i + 2 < tokens.len()
            && !tokens[i + 2].is_placeholder
            && is_plain_spaces(&text[tokens[i + 1].range.end..tokens[i + 2].range.start])
        {
            if let Some(o) = ones_word_value(&tokens[i + 2].lower) {
                (o, i + 2)
            } else {
                i += 1;
                continue;
            }
        } else if let Some(t) = minute_tens_value(&tokens[i + 1].lower) {
            if i + 2 < tokens.len()
                && !tokens[i + 2].is_placeholder
                && is_plain_spaces(&text[tokens[i + 1].range.end..tokens[i + 2].range.start])
            {
                if let Some(o) = ones_word_value(&tokens[i + 2].lower) {
                    (t + o, i + 2)
                } else {
                    (t, i + 1)
                }
            } else {
                (t, i + 1)
            }
        } else if let Some(teen) = teens_word_value(&tokens[i + 1].lower) {
            (teen, i + 1)
        } else {
            i += 1;
            continue;
        };

        let span_start = tokens[i].range.start;
        let base_end = tokens[min_end_idx].range.end;
        let ampm = parse_ampm_after(text, base_end);
        let has_explicit_ampm = ampm.is_some();

        if !has_explicit_ampm {
            if compound_ordinal_follows_tens(
                &text[tokens[i + 1].range.start..base_end],
                base_end,
                text,
            ) {
                i += 1;
                continue;
            }
            if let Some(prev_word) = word_before(span_start, text) {
                if matches!(
                    prev_word.as_str(),
                    "to" | "through" | "between" | "from" | "and"
                ) {
                    i += 1;
                    continue;
                }
            }
            // Anchor precedence: currency/rate/payment beats bare time!
            if NumberContext::currency_or_rate_follows(base_end, text)
                || NumberContext::payment_verb_precedes(span_start, text)
            {
                if hour <= 9 {
                    edits.push((span_start..base_end, format!("{}", hour * 100 + minute)));
                }
                i = min_end_idx + 1;
                continue;
            }
        }

        let (full_end, suffix) = match ampm {
            Some((end, s)) => (end, s),
            None => (base_end, ""),
        };
        let formatted = format!("{hour}:{minute:02}{suffix}");
        let ph = next_placeholder("time", replacements);
        replacements.insert(ph.clone(), formatted);
        edits.push((span_start..full_end, ph));

        // Advance past full_end
        i = min_end_idx + 1;
        while i < tokens.len() && tokens[i].range.start < full_end {
            i += 1;
        }
    }

    apply_byte_edits(text, edits)
}

// ---------------------------------------------------------------------------
// Stage 2: Year patterns
// ---------------------------------------------------------------------------

fn protecting_year_patterns(text: &str, replacements: &mut HashMap<String, String>) -> String {
    let tokens = scan_word_tokens(text, replacements);
    if tokens.len() < 2 {
        return text.to_string();
    }
    let mut edits: Vec<(Range<usize>, String)> = Vec::new();
    let mut i = 0;

    while i + 1 < tokens.len() {
        if tokens[i].is_placeholder {
            i += 1;
            continue;
        }

        // Parse century: `<tens> <ones>` | `<teens>` | `"twenty"`
        let (century, is_classic, cent_end_idx) = if let Some(tens) = tens_word_value(&tokens[i].lower)
        {
            if i + 1 < tokens.len()
                && !tokens[i + 1].is_placeholder
                && is_plain_spaces(&text[tokens[i].range.end..tokens[i + 1].range.start])
            {
                if let Some(ones) = ones_word_value(&tokens[i + 1].lower) {
                    (tens + ones, false, i + 1)
                } else if tokens[i].lower == "twenty" {
                    (20, true, i)
                } else {
                    i += 1;
                    continue;
                }
            } else if tokens[i].lower == "twenty" {
                (20, true, i)
            } else {
                i += 1;
                continue;
            }
        } else if let Some(teen) = teens_word_value(&tokens[i].lower) {
            (teen, tokens[i].lower == "nineteen", i)
        } else {
            i += 1;
            continue;
        };

        let yp_start = cent_end_idx + 1;
        if yp_start >= tokens.len()
            || tokens[yp_start].is_placeholder
            || !is_plain_spaces(&text[tokens[cent_end_idx].range.end..tokens[yp_start].range.start])
        {
            i += 1;
            continue;
        }

        // Parse year part: `oh <ones>` | `<tens> <ones>` | `<teens>` | `<tens>`
        let (year_part, yp_end_idx) = if tokens[yp_start].lower == "oh"
            && yp_start + 1 < tokens.len()
            && !tokens[yp_start + 1].is_placeholder
            && is_plain_spaces(&text[tokens[yp_start].range.end..tokens[yp_start + 1].range.start])
        {
            if let Some(o) = ones_word_value(&tokens[yp_start + 1].lower) {
                (o, yp_start + 1)
            } else {
                i += 1;
                continue;
            }
        } else if let Some(t) = tens_word_value(&tokens[yp_start].lower) {
            if yp_start + 1 < tokens.len()
                && !tokens[yp_start + 1].is_placeholder
                && is_plain_spaces(&text[tokens[yp_start].range.end..tokens[yp_start + 1].range.start])
            {
                if let Some(o) = ones_word_value(&tokens[yp_start + 1].lower) {
                    (t + o, yp_start + 1)
                } else {
                    (t, yp_start)
                }
            } else {
                (t, yp_start)
            }
        } else if let Some(teen) = teens_word_value(&tokens[yp_start].lower) {
            (teen, yp_start)
        } else {
            i += 1;
            continue;
        };

        // Do not match if followed by "hundred" or "thousand"
        if yp_end_idx + 1 < tokens.len()
            && is_plain_spaces(&text[tokens[yp_end_idx].range.end..tokens[yp_end_idx + 1].range.start])
            && matches!(tokens[yp_end_idx + 1].lower.as_str(), "hundred" | "thousand")
        {
            i += 1;
            continue;
        }

        let span_start = tokens[i].range.start;
        let span_end = tokens[yp_end_idx].range.end;

        if compound_ordinal_follows_tens(
            &text[tokens[yp_start].range.start..span_end],
            span_end,
            text,
        ) {
            i += 1;
            continue;
        }

        if !is_classic
            && (NumberContext::currency_or_rate_follows(span_end, text)
                || NumberContext::payment_verb_precedes(span_start, text))
        {
            i += 1;
            continue;
        }

        let year = century * 100 + year_part;
        let ph = next_placeholder("year", replacements);
        replacements.insert(ph.clone(), year.to_string());
        edits.push((span_start..span_end, ph));
        i = yp_end_idx + 1;
    }

    apply_byte_edits(text, edits)
}

// ---------------------------------------------------------------------------
// Stage 3: Number connectors ("ten and fifteen", "ten to fifteen")
// ---------------------------------------------------------------------------

fn parse_connector_number(tokens: &[SimpleToken], start: usize, text: &str) -> Option<(usize, String, bool)> {
    if start >= tokens.len() || tokens[start].is_placeholder {
        return None;
    }
    let w0 = tokens[start].lower.as_str();
    // Pure digits
    if !w0.is_empty() && w0.bytes().all(|b| b.is_ascii_digit()) {
        return Some((start, text[tokens[start].range.clone()].to_string(), true));
    }
    // Colloquial hundred: `<ones> <tens> [<ones>]`
    if let Some(h) = ones_word_value(w0) {
        if start + 1 < tokens.len()
            && !tokens[start + 1].is_placeholder
            && is_plain_spaces(&text[tokens[start].range.end..tokens[start + 1].range.start])
        {
            if let Some(t) = tens_word_value(&tokens[start + 1].lower) {
                if start + 2 < tokens.len()
                    && !tokens[start + 2].is_placeholder
                    && is_plain_spaces(
                        &text[tokens[start + 1].range.end..tokens[start + 2].range.start],
                    )
                {
                    if let Some(o) = ones_word_value(&tokens[start + 2].lower) {
                        return Some((start + 2, (h * 100 + t + o).to_string(), false));
                    }
                }
                return Some((start + 1, (h * 100 + t).to_string(), false));
            }
        }
    }
    // Compound tens+ones: `<tens> <ones>`
    if let Some(t) = tens_word_value(w0) {
        if start + 1 < tokens.len()
            && !tokens[start + 1].is_placeholder
            && is_plain_spaces(&text[tokens[start].range.end..tokens[start + 1].range.start])
        {
            if let Some(o) = ones_word_value(&tokens[start + 1].lower) {
                return Some((start + 1, (t + o).to_string(), false));
            }
        }
        return Some((start, t.to_string(), false));
    }
    if let Some(v) = teens_word_value(w0).or_else(|| ones_word_value(w0)) {
        return Some((start, v.to_string(), false));
    }
    None
}

fn protecting_number_connectors(text: &str, replacements: &mut HashMap<String, String>) -> String {
    let tokens = scan_word_tokens(text, replacements);
    if tokens.len() < 3 {
        return text.to_string();
    }

    let mut edits: Vec<(Range<usize>, String)> = Vec::new();
    let mut i = 0;

    while i + 2 < tokens.len() {
        let Some((end1, val1, is_dig1)) = parse_connector_number(&tokens, i, text) else {
            i += 1;
            continue;
        };
        let conn_idx = end1 + 1;
        if conn_idx + 1 >= tokens.len()
            || tokens[conn_idx].is_placeholder
            || !matches!(tokens[conn_idx].lower.as_str(), "and" | "to")
            || !is_plain_spaces(&text[tokens[end1].range.end..tokens[conn_idx].range.start])
            || !is_plain_spaces(&text[tokens[conn_idx].range.end..tokens[conn_idx + 1].range.start])
        {
            i += 1;
            continue;
        }
        // Skip if preceded by "hundred" or "thousand"
        if i > 0 && matches!(tokens[i - 1].lower.as_str(), "hundred" | "thousand") {
            i += 1;
            continue;
        }

        let Some((end2, val2, is_dig2)) = parse_connector_number(&tokens, conn_idx + 1, text) else {
            i += 1;
            continue;
        };
        if compound_ordinal_follows_tens(
            &text[tokens[conn_idx + 1].range.start..tokens[end2].range.end],
            tokens[end2].range.end,
            text,
        ) {
            i += 1;
            continue;
        }
        if is_dig1 != is_dig2 {
            i += 1;
            continue;
        }

        let connector = &text[tokens[conn_idx].range.clone()];
        let ph = next_placeholder("conn", replacements);
        replacements.insert(ph.clone(), format!("{val1} {connector} {val2}"));
        edits.push((tokens[i].range.start..tokens[end2].range.end, ph));
        i = end2 + 1;
    }

    apply_byte_edits(text, edits)
}

// ---------------------------------------------------------------------------
// Stage 4 & 4.5: "twenty four seven" & vague quantities
// ---------------------------------------------------------------------------

fn protecting_twenty_four_seven(text: &str, replacements: &mut HashMap<String, String>) -> String {
    let tokens = scan_word_tokens(text, replacements);
    let mut edits = Vec::new();
    let mut i = 0;
    while i + 2 < tokens.len() {
        if tokens[i].lower == "twenty"
            && tokens[i + 1].lower == "four"
            && tokens[i + 2].lower == "seven"
        {
            let g1 = &text[tokens[i].range.end..tokens[i + 1].range.start];
            let g2 = &text[tokens[i + 1].range.end..tokens[i + 2].range.start];
            if (is_plain_spaces(g1) || g1 == "-") && is_plain_spaces(g2) {
                let ph = next_placeholder("247", replacements);
                replacements.insert(ph.clone(), "24/7".to_string());
                edits.push((tokens[i].range.start..tokens[i + 2].range.end, ph));
                i += 3;
                continue;
            }
        }
        i += 1;
    }
    apply_byte_edits(text, edits)
}

fn protecting_vague_quantities(text: &str, replacements: &mut HashMap<String, String>) -> String {
    let tokens = scan_word_tokens(text, replacements);
    let mut edits = Vec::new();
    let mut i = 0;
    while i + 1 < tokens.len() {
        if tokens[i].is_placeholder {
            i += 1;
            continue;
        }
        if matches!(tokens[i].lower.as_str(), "couple" | "few" | "several") {
            let mut j = i + 1;
            if j < tokens.len()
                && tokens[j].lower == "of"
                && is_plain_spaces(&text[tokens[j - 1].range.end..tokens[j].range.start])
            {
                j += 1;
            }
            if j < tokens.len()
                && !tokens[j].is_placeholder
                && is_plain_spaces(&text[tokens[j - 1].range.end..tokens[j].range.start])
                && matches!(
                    tokens[j].lower.as_str(),
                    "hundred" | "thousand" | "million" | "billion" | "dozen"
                )
            {
                let range = tokens[i].range.start..tokens[j].range.end;
                let ph = next_placeholder("vague", replacements);
                replacements.insert(ph.clone(), text[range.clone()].to_string());
                edits.push((range, ph));
                i = j + 1;
                continue;
            }
        }
        i += 1;
    }
    apply_byte_edits(text, edits)
}

// ---------------------------------------------------------------------------
// Stage 5, 6, 6.5: Colloquial hundreds & digit hundreds
// ---------------------------------------------------------------------------

fn normalizing_colloquial_hundreds(text: &str) -> String {
    let empty = HashMap::new();
    let tokens = scan_word_tokens(text, &empty);
    let mut edits = Vec::new();
    let mut i = 0;

    while i + 1 < tokens.len() {
        if let Some(hundreds) = ones_word_value(&tokens[i].lower) {
            if is_plain_spaces(&text[tokens[i].range.end..tokens[i + 1].range.start]) {
                let tens = match tokens[i + 1].lower.as_str() {
                    "sixty" => Some(60),
                    "seventy" => Some(70),
                    "eighty" => Some(80),
                    "ninety" => Some(90),
                    _ => None,
                };
                if let Some(t) = tens {
                    let (ones, end_idx, matched_ones) = if i + 2 < tokens.len() {
                        let gap = &text[tokens[i + 1].range.end..tokens[i + 2].range.start];
                        if is_plain_spaces(gap) || gap == "-" {
                            if let Some(o) = single_digit_word_value(&tokens[i + 2].lower) {
                                (o, i + 2, true)
                            } else {
                                (0, i + 1, false)
                            }
                        } else {
                            (0, i + 1, false)
                        }
                    } else {
                        (0, i + 1, false)
                    };
                    if !matched_ones
                        && compound_ordinal_follows_tens(
                            &tokens[i + 1].lower,
                            tokens[end_idx].range.end,
                            text,
                        )
                    {
                        i += 1;
                        continue;
                    }
                    let val = format!("{hundreds}{:02}", t + ones);
                    edits.push((tokens[i].range.start..tokens[end_idx].range.end, val));
                    i = end_idx + 1;
                    continue;
                }
            }
        }
        i += 1;
    }
    apply_byte_edits(text, edits)
}

fn normalizing_digit_hundreds(text: &str) -> String {
    let tokens = scan_alnum_comma_tokens(text);
    let mut edits = Vec::new();
    let mut i = 0;

    while i + 1 < tokens.len() {
        if tokens[i + 1].lower == "hundred"
            && is_plain_spaces(&text[tokens[i].range.end..tokens[i + 1].range.start])
        {
            let clean = text[tokens[i].range.clone()].replace(',', "");
            if !clean.is_empty() && clean.bytes().all(|b| b.is_ascii_digit()) {
                if let Ok(num) = clean.parse::<u64>() {
                    let repl = if (2..=99).contains(&num) {
                        Some((num * 100).to_string())
                    } else if (200..=990).contains(&num) && num % 10 == 0 {
                        Some(((num / 10) * 100).to_string())
                    } else if num > 1000 && (1..=9).contains(&(num % 1000)) {
                        Some((num - num % 1000 + (num % 1000) * 100).to_string())
                    } else {
                        None
                    };
                    if let Some(r) = repl {
                        edits.push((tokens[i].range.start..tokens[i + 1].range.end, r));
                        i += 2;
                        continue;
                    }
                }
            }
        }
        i += 1;
    }
    apply_byte_edits(text, edits)
}

fn normalizing_digit_hundreds_plus_word_number(text: &str) -> String {
    let tokens = scan_alnum_comma_tokens(text);
    let mut edits = Vec::new();
    let mut i = 0;

    while i + 1 < tokens.len() {
        let head_raw = &text[tokens[i].range.clone()];
        let clean = head_raw.replace(',', "");
        if clean.ends_with("00")
            && clean.len() >= 3
            && clean.bytes().all(|b| b.is_ascii_digit())
            && !clean.starts_with('0')
        {
            if let Ok(head) = clean.parse::<u64>() {
                let mut rem_idx = i + 1;
                let mut had_and = false;
                if rem_idx < tokens.len()
                    && tokens[rem_idx].lower == "and"
                    && is_plain_spaces(&text[tokens[i].range.end..tokens[rem_idx].range.start])
                {
                    had_and = true;
                    rem_idx += 1;
                }
                if head >= 1000 && !had_and {
                    i += 1;
                    continue;
                }
                if rem_idx < tokens.len() {
                    let gap = &text[tokens[rem_idx - 1].range.end..tokens[rem_idx].range.start];
                    if is_plain_spaces(gap) || gap == "-" {
                        let rem = if let Some(t) = tens_word_value(&tokens[rem_idx].lower) {
                            if rem_idx + 1 < tokens.len() {
                                let g2 = &text[tokens[rem_idx].range.end..tokens[rem_idx + 1].range.start];
                                if is_plain_spaces(g2) || g2 == "-" {
                                    if let Some(o) = ones_word_value(&tokens[rem_idx + 1].lower) {
                                        Some((t + o, rem_idx + 1))
                                    } else {
                                        Some((t, rem_idx))
                                    }
                                } else {
                                    Some((t, rem_idx))
                                }
                            } else {
                                Some((t, rem_idx))
                            }
                        } else if let Some(teen) = teens_word_value(&tokens[rem_idx].lower) {
                            Some((teen, rem_idx))
                        } else {
                            None
                        };

                        if let Some((r_val, end_idx)) = rem {
                            let end_byte = tokens[end_idx].range.end;
                            let followed_by_hyphen_word = text[end_byte..].starts_with('-')
                                && text[end_byte + 1..]
                                    .chars()
                                    .next()
                                    .is_some_and(|c| c.is_alphanumeric());
                            if !followed_by_hyphen_word {
                                edits.push((
                                    tokens[i].range.start..end_byte,
                                    (head + r_val).to_string(),
                                ));
                                i = end_idx + 1;
                                continue;
                            }
                        }
                    }
                }
            }
        }
        i += 1;
    }

    apply_byte_edits(text, edits)
}

// ---------------------------------------------------------------------------
// Stage 2.5 & 7.5: Date ordinals, fractions, "and a half", "half a percent"
// ---------------------------------------------------------------------------

fn month_max_days(month_lower: &str) -> Option<u64> {
    match month_lower {
        "january" | "march" | "may" | "july" | "august" | "october" | "december" => Some(31),
        "april" | "june" | "september" | "november" => Some(30),
        "february" => Some(29),
        _ => None,
    }
}

fn date_ordinal_value(word: &str) -> Option<u64> {
    match word {
        "first" => Some(1),
        "second" => Some(2),
        "third" => Some(3),
        "fourth" => Some(4),
        "fifth" => Some(5),
        "sixth" => Some(6),
        "seventh" => Some(7),
        "eighth" => Some(8),
        "ninth" => Some(9),
        "tenth" => Some(10),
        "eleventh" => Some(11),
        "twelfth" => Some(12),
        "thirteenth" => Some(13),
        "fourteenth" => Some(14),
        "fifteenth" => Some(15),
        "sixteenth" => Some(16),
        "seventeenth" => Some(17),
        "eighteenth" => Some(18),
        "nineteenth" => Some(19),
        "twentieth" => Some(20),
        "thirtieth" => Some(30),
        _ => None,
    }
}

fn date_ordinal_ones_value(word: &str) -> Option<u64> {
    date_ordinal_value(word).filter(|&v| v <= 9)
}

fn protected_simple_ordinal_value(word: &str) -> Option<u64> {
    date_ordinal_value(word).filter(|&v| v <= 12)
}

const DATE_PREPOSITIONS: &[&str] = &[
    "on", "in", "by", "until", "till", "from", "to", "before", "after", "for", "since",
    "through", "thru", "of", "between", "and",
];

/// Noun heads that commonly pair with an unhyphenated preceding ordinal
/// ("first responders", "second graders", "second clips") so phrases like
/// "In May twenty first responders" aren't misread as "May 21st responders".
const SHARED_ORDINAL_NOUN_HEADS: &[&str] = &[
    "grader", "graders", "grade", "party", "parties", "base", "baseman", "basemen", "cousin",
    "cousins", "class", "place", "edition", "editions", "prize", "prizes",
];

const FIRST_ONLY_ORDINAL_NOUN_HEADS: &[&str] = &[
    "responder", "responders", "lady", "ladies", "aid", "timer", "timers", "draft", "drafts",
    "name", "names", "hand",
];

const SECOND_ONLY_ORDINAL_NOUN_HEADS: &[&str] = &[
    "chance", "chances", "thought", "thoughts", "opinion", "opinions", "hand", "clip", "clips",
    "video", "videos", "ad", "ads", "spot", "spots", "delay", "delays", "pause", "pauses",
    "timeout", "timeouts", "break", "breaks", "interval", "intervals", "burst", "bursts",
    "window", "windows", "timer", "timers", "reel", "reels", "short", "shorts", "segment",
    "segments", "take", "takes", "buffer", "buffers", "script", "scripts", "recording",
    "recordings", "audio", "pitch", "pitches", "intro", "intros", "outro", "outros", "preview",
    "previews", "teaser", "teasers", "rule",
];

fn is_date_boundary_char(c: char) -> bool {
    c.is_alphanumeric() || c == '-'
}

fn has_date_left_boundary(text: &str, start: usize) -> bool {
    start == 0
        || !text[..start]
            .chars()
            .next_back()
            .is_some_and(is_date_boundary_char)
}

fn has_date_right_boundary(text: &str, end: usize) -> bool {
    end >= text.len()
        || !text[end..]
            .chars()
            .next()
            .is_some_and(is_date_boundary_char)
}

fn preceding_horizontal_word(before: usize, text: &str) -> Option<(&str, Range<usize>)> {
    if before > text.len() || !text.is_char_boundary(before) {
        return None;
    }
    let mut end = before;
    for (idx, ch) in text[..before].char_indices().rev() {
        if ch == ' ' || ch == '\t' {
            end = idx;
        } else {
            break;
        }
    }
    if end == before {
        return None;
    }
    let mut start = end;
    for (idx, ch) in text[..end].char_indices().rev() {
        if ch.is_alphanumeric() || ch == '-' {
            start = idx;
        } else {
            break;
        }
    }
    if start < end {
        Some((&text[start..end], start..end))
    } else {
        None
    }
}

fn following_horizontal_word(after: usize, text: &str) -> Option<&str> {
    if after >= text.len() || !text.is_char_boundary(after) {
        return None;
    }
    let mut start = after;
    for (rel, ch) in text[after..].char_indices() {
        if ch == ' ' || ch == '\t' {
            start = after + rel + ch.len_utf8();
        } else {
            break;
        }
    }
    if start == after {
        return None;
    }
    let mut end = start;
    for (rel, ch) in text[start..].char_indices() {
        if ch.is_alphabetic() {
            end = start + rel + ch.len_utf8();
        } else {
            break;
        }
    }
    if end > start {
        Some(&text[start..end])
    } else {
        None
    }
}

fn is_preceded_by_date_month(index: usize, text: &str, allow_lowercase_may: bool) -> bool {
    let Some((prev_word, prev_range)) = preceding_horizontal_word(index, text) else {
        return false;
    };
    let lowered = prev_word.to_lowercase();
    if month_max_days(&lowered).is_none() {
        return false;
    }
    if lowered == "may" {
        if allow_lowercase_may || prev_word.chars().next().is_some_and(|c| c.is_uppercase()) {
            return true;
        }
        let Some((earlier_word, _)) = preceding_horizontal_word(prev_range.start, text) else {
            return false;
        };
        return DATE_PREPOSITIONS.contains(&earlier_word.to_lowercase().as_str());
    }
    true
}

fn is_preceded_by_date_month_or_article(
    index: usize,
    text: &str,
    allow_lowercase_may: bool,
) -> bool {
    if is_preceded_by_date_month(index, text, allow_lowercase_may) {
        return true;
    }
    if let Some((prev_word, prev_range)) = preceding_horizontal_word(index, text) {
        if prev_word.eq_ignore_ascii_case("the")
            && is_preceded_by_date_month(prev_range.start, text, allow_lowercase_may)
        {
            return true;
        }
    }
    false
}

fn preceding_compound_tens_before(index: usize, text: &str) -> Option<(&str, Range<usize>)> {
    if index > text.len() || !text.is_char_boundary(index) {
        return None;
    }
    if text[..index].ends_with('-') {
        let end = index - 1;
        let mut start = end;
        for (idx, ch) in text[..end].char_indices().rev() {
            if ch.is_alphabetic() {
                start = idx;
            } else {
                break;
            }
        }
        if start < end
            && (start == 0
                || text[..start]
                    .chars()
                    .next_back()
                    .is_some_and(|c| c == ' ' || c == '\t'))
        {
            return Some((&text[start..end], start..end));
        }
        return None;
    }
    preceding_horizontal_word(index, text).filter(|(w, _)| !w.contains('-'))
}

fn following_of_month(after: usize, text: &str) -> bool {
    if after >= text.len() || !text.is_char_boundary(after) {
        return false;
    }
    let rest = &text[after..];
    let ws1 = rest.bytes().take_while(|&b| b == b' ' || b == b'\t').count();
    if ws1 == 0 {
        return false;
    }
    let after_ws1 = &rest[ws1..];
    if !after_ws1.get(..2).is_some_and(|s| s.eq_ignore_ascii_case("of")) {
        return false;
    }
    let after_of = &after_ws1[2..];
    let ws2 = after_of
        .bytes()
        .take_while(|&b| b == b' ' || b == b'\t')
        .count();
    if ws2 == 0 {
        return false;
    }
    let after_ws2 = &after_of[ws2..];
    let word_len = after_ws2
        .char_indices()
        .take_while(|(_, c)| c.is_alphabetic())
        .last()
        .map(|(i, c)| i + c.len_utf8())
        .unwrap_or(0);
    if word_len == 0 {
        return false;
    }
    let month_word = after_ws2[..word_len].to_lowercase();
    if month_max_days(&month_word).is_none() {
        return false;
    }
    has_date_right_boundary(text, after + ws1 + 2 + ws2 + word_len)
}

fn is_blocked_ordinal_noun_phrase(trailing_ordinal_lower: &str, after: usize, text: &str) -> bool {
    let Some(next_word) = following_horizontal_word(after, text) else {
        return false;
    };
    let next_lower = next_word.to_lowercase();
    match trailing_ordinal_lower {
        "first" => {
            SHARED_ORDINAL_NOUN_HEADS.contains(&next_lower.as_str())
                || FIRST_ONLY_ORDINAL_NOUN_HEADS.contains(&next_lower.as_str())
        }
        "second" => {
            SHARED_ORDINAL_NOUN_HEADS.contains(&next_lower.as_str())
                || SECOND_ONLY_ORDINAL_NOUN_HEADS.contains(&next_lower.as_str())
        }
        _ => SHARED_ORDINAL_NOUN_HEADS.contains(&next_lower.as_str()),
    }
}

fn date_ordinal_day_compound(tens_lower: &str, ones_lower: &str) -> Option<u64> {
    let ones = date_ordinal_ones_value(ones_lower)?;
    match tens_lower {
        "twenty" => Some(20 + ones),
        "thirty" => (ones == 1).then_some(31),
        _ => None,
    }
}

/// True when `phrase` ends in a tens word (`"twenty"`..`"ninety"`) and the text
/// immediately following `upper_bound` continues into an ones-ordinal (`"first"`..`"ninth"`),
/// as in `"between twenty and twenty first"` or `"Make two twenty second clips"`.
fn compound_ordinal_follows_tens(phrase: &str, upper_bound: usize, text: &str) -> bool {
    let Some(last_word) = phrase
        .split(|c: char| c.is_whitespace() || c == '-')
        .rfind(|s| !s.is_empty())
    else {
        return false;
    };
    if tens_word_value(&last_word.to_lowercase()).is_none() {
        return false;
    }
    if upper_bound >= text.len() || !text.is_char_boundary(upper_bound) {
        return false;
    }
    let tail = &text[upper_bound..];
    let sep_len = if tail.starts_with('-') {
        1
    } else {
        tail.bytes().take_while(|&b| b == b' ' || b == b'\t').count()
    };
    if sep_len == 0 {
        return false;
    }
    let after_sep = &tail[sep_len..];
    let word_len = after_sep
        .char_indices()
        .take_while(|(_, c)| c.is_alphabetic())
        .last()
        .map(|(i, c)| i + c.len_utf8())
        .unwrap_or(0);
    if word_len == 0 {
        return false;
    }
    let candidate = after_sep[..word_len].to_lowercase();
    if date_ordinal_ones_value(&candidate).is_none() {
        return false;
    }
    match after_sep[word_len..].chars().next() {
        None => true,
        Some(c) => !(c.is_alphanumeric() || c == '_'),
    }
}

impl ITNProcessor {
    /// True when an ordinal match in `text` is part of a calendar date
    /// (`"January 24th"`, `"January the 24th"`, `"5th of January"`, or `"January twenty fourth"`
    /// when ITN is off) so automatic list formatting does not split date sentences into numbered items.
    pub fn is_calendar_date_ordinal(range: Range<usize>, text: &str) -> bool {
        if range.start >= range.end
            || range.end > text.len()
            || !text.is_char_boundary(range.start)
            || !text.is_char_boundary(range.end)
        {
            return false;
        }
        let token = &text[range.clone()];
        let is_numeric_ordinal = token.chars().next().is_some_and(|c| c.is_numeric());
        if is_preceded_by_date_month_or_article(range.start, text, is_numeric_ordinal) {
            return true;
        }
        if !is_numeric_ordinal {
            if let Some((tens_word, tens_range)) = preceding_compound_tens_before(range.start, text)
            {
                if date_ordinal_day_compound(&tens_word.to_lowercase(), &token.to_lowercase())
                    .is_some()
                    && is_preceded_by_date_month_or_article(tens_range.start, text, true)
                {
                    return true;
                }
            }
        }
        following_of_month(range.end, text)
    }
}

fn ordinal_numeral(day: u64) -> String {
    let suffix = match day % 100 {
        11..=13 => "th",
        _ => match day % 10 {
            1 => "st",
            2 => "nd",
            3 => "rd",
            _ => "th",
        },
    };
    format!("{day}{suffix}")
}

fn normalizing_date_ordinals(text: &str, replacements: &mut HashMap<String, String>) -> String {
    let after_pass1 = normalizing_date_ordinals_of_month(text, replacements);
    normalizing_month_compound_date_ordinals(&after_pass1, replacements)
}

fn normalizing_date_ordinals_of_month(
    text: &str,
    replacements: &mut HashMap<String, String>,
) -> String {
    let tokens = scan_date_ordinal_tokens(text, replacements);
    if tokens.len() < 3 {
        return text.to_string();
    }
    let mut edits = Vec::new();
    let mut i = 0;

    while i + 2 < tokens.len() {
        // Compound: `<tens>([ \t]+|-) <ones-ordinal> of <month>`
        // Consume the entire compound match even when day is invalid (e.g. "thirty second of march")
        // so the trailing simple ordinal is never re-matched as "second of march".
        if i + 3 < tokens.len()
            && !tokens[i].is_placeholder
            && !tokens[i + 1].is_placeholder
            && !tokens[i + 2].is_placeholder
            && !tokens[i + 3].is_placeholder
            && tens_word_value(&tokens[i].lower).is_some()
            && date_ordinal_ones_value(&tokens[i + 1].lower).is_some()
            && tokens[i + 2].lower == "of"
        {
            if let Some(max_day) = month_max_days(&tokens[i + 3].lower) {
                let g1 = &text[tokens[i].range.end..tokens[i + 1].range.start];
                let g2 = &text[tokens[i + 1].range.end..tokens[i + 2].range.start];
                let g3 = &text[tokens[i + 2].range.end..tokens[i + 3].range.start];
                if (is_plain_spaces(g1) || g1 == "-")
                    && is_plain_spaces(g2)
                    && is_plain_spaces(g3)
                    && has_date_left_boundary(text, tokens[i].range.start)
                    && has_date_right_boundary(text, tokens[i + 3].range.end)
                {
                    if let Some(day) =
                        date_ordinal_day_compound(&tokens[i].lower, &tokens[i + 1].lower)
                    {
                        if day <= max_day {
                            let ph = next_placeholder("dateord", replacements);
                            replacements.insert(ph.clone(), ordinal_numeral(day));
                            edits.push((tokens[i].range.start..tokens[i + 1].range.end, ph));
                        }
                    }
                    i += 4;
                    continue;
                }
            }
        }
        // Simple: `<ordinal> of <month>`
        if !tokens[i].is_placeholder
            && !tokens[i + 1].is_placeholder
            && !tokens[i + 2].is_placeholder
            && tokens[i + 1].lower == "of"
            && is_plain_spaces(&text[tokens[i].range.end..tokens[i + 1].range.start])
            && is_plain_spaces(&text[tokens[i + 1].range.end..tokens[i + 2].range.start])
            && has_date_left_boundary(text, tokens[i].range.start)
            && has_date_right_boundary(text, tokens[i + 2].range.end)
        {
            if let (Some(day), Some(max_day)) = (
                date_ordinal_value(&tokens[i].lower),
                month_max_days(&tokens[i + 2].lower),
            ) {
                if day <= max_day {
                    let ph = next_placeholder("dateord", replacements);
                    replacements.insert(ph.clone(), ordinal_numeral(day));
                    edits.push((tokens[i].range.clone(), ph));
                }
                i += 3;
                continue;
            }
        }
        i += 1;
    }

    apply_byte_edits(text, edits)
}

fn normalizing_month_compound_date_ordinals(
    text: &str,
    replacements: &mut HashMap<String, String>,
) -> String {
    let tokens = scan_date_ordinal_tokens(text, replacements);
    if tokens.len() < 3 {
        return text.to_string();
    }
    let mut edits = Vec::new();
    let mut i = 0;

    while i + 2 < tokens.len() {
        if tokens[i].is_placeholder || !has_date_left_boundary(text, tokens[i].range.start) {
            i += 1;
            continue;
        }
        let Some(max_day) = month_max_days(&tokens[i].lower) else {
            i += 1;
            continue;
        };

        let (has_article, ord_start) = if !tokens[i + 1].is_placeholder
            && tokens[i + 1].lower == "the"
            && is_plain_spaces(&text[tokens[i].range.end..tokens[i + 1].range.start])
        {
            if i + 3 >= tokens.len()
                || !is_plain_spaces(&text[tokens[i + 1].range.end..tokens[i + 2].range.start])
            {
                i += 1;
                continue;
            }
            (true, i + 2)
        } else if is_plain_spaces(&text[tokens[i].range.end..tokens[i + 1].range.start]) {
            (false, i + 1)
        } else {
            i += 1;
            continue;
        };

        if ord_start + 1 >= tokens.len()
            || tokens[ord_start].is_placeholder
            || tokens[ord_start + 1].is_placeholder
        {
            i += 1;
            continue;
        }
        let g_compound = &text[tokens[ord_start].range.end..tokens[ord_start + 1].range.start];
        if !(is_plain_spaces(g_compound) || g_compound == "-")
            || !has_date_right_boundary(text, tokens[ord_start + 1].range.end)
        {
            i += 1;
            continue;
        }

        if let Some(day) =
            date_ordinal_day_compound(&tokens[ord_start].lower, &tokens[ord_start + 1].lower)
        {
            if day <= max_day {
                let blocked = !has_article
                    && g_compound != "-"
                    && is_blocked_ordinal_noun_phrase(
                        &tokens[ord_start + 1].lower,
                        tokens[ord_start + 1].range.end,
                        text,
                    );
                if !blocked {
                    let ph = next_placeholder("dateord", replacements);
                    replacements.insert(ph.clone(), ordinal_numeral(day));
                    edits.push((
                        tokens[ord_start].range.start..tokens[ord_start + 1].range.end,
                        ph,
                    ));
                }
                i = ord_start + 2;
                continue;
            }
        }
        i += 1;
    }

    apply_byte_edits(text, edits)
}

fn fraction_denominator_value(word: &str) -> Option<(u64, bool)> {
    match word {
        "half" => Some((2, false)),
        "third" => Some((3, false)),
        "thirds" => Some((3, true)),
        "quarter" | "fourth" => Some((4, false)),
        "quarters" | "fourths" => Some((4, true)),
        "fifth" => Some((5, false)),
        "fifths" => Some((5, true)),
        "sixth" => Some((6, false)),
        "sixths" => Some((6, true)),
        "seventh" => Some((7, false)),
        "sevenths" => Some((7, true)),
        "eighth" => Some((8, false)),
        "eighths" => Some((8, true)),
        "ninth" => Some((9, false)),
        "ninths" => Some((9, true)),
        "tenth" => Some((10, false)),
        "tenths" => Some((10, true)),
        _ => None,
    }
}

const FRACTION_BLOCKED_PRECEDING: &[&str] = &[
    "last", "past", "next", "first", "final", "previous", "recent", "coming", "few", "several",
];

fn normalizing_spoken_fractions(text: &str, replacements: &mut HashMap<String, String>) -> String {
    let tokens = scan_word_tokens(text, replacements);
    if tokens.len() < 2 {
        return text.to_string();
    }

    let mut edits = Vec::new();
    let mut i = 0;

    while i + 1 < tokens.len() {
        if tokens[i].is_placeholder || tokens[i + 1].is_placeholder {
            i += 1;
            continue;
        }
        let gap = &text[tokens[i].range.end..tokens[i + 1].range.start];
        if !(is_plain_spaces(gap) || gap == "-") {
            i += 1;
            continue;
        }
        let num = ones_word_value(&tokens[i].lower).or_else(|| {
            if tokens[i].lower.len() == 1 && tokens[i].lower.as_bytes()[0].is_ascii_digit() {
                let d = (tokens[i].lower.as_bytes()[0] - b'0') as u64;
                if d >= 1 { Some(d) } else { None }
            } else {
                None
            }
        });
        let Some(numerator) = num else {
            i += 1;
            continue;
        };
        let Some((denominator, denom_plural)) = fraction_denominator_value(&tokens[i + 1].lower)
        else {
            i += 1;
            continue;
        };

        let preceding = if i > 0 { Some(tokens[i - 1].lower.as_str()) } else { None };
        let invalid_plurality = (numerator == 1 && denom_plural) || (numerator > 1 && !denom_plural);
        let invalid_half = tokens[i + 1].lower == "half" && numerator != 1;
        let is_two_quarters = denominator == 4 && numerator == 2;
        let blocked_preceding =
            preceding.is_some_and(|w| FRACTION_BLOCKED_PRECEDING.contains(&w));

        if invalid_plurality || invalid_half || is_two_quarters || blocked_preceding {
            // Shield the whole phrase so "two quarters" and "the last three quarters" stay prose.
            let range = tokens[i].range.start..tokens[i + 1].range.end;
            let ph = next_placeholder("denom", replacements);
            replacements.insert(ph.clone(), text[range.clone()].to_string());
            edits.push((range, ph));
            i += 2;
            continue;
        }

        let range = tokens[i].range.start..tokens[i + 1].range.end;
        let ph = next_placeholder("frac", replacements);
        replacements.insert(ph.clone(), format!("{numerator}/{denominator}"));
        edits.push((range, ph));
        i += 2;
    }

    apply_byte_edits(text, edits)
}

fn normalizing_and_a_half(text: &str) -> String {
    let empty = HashMap::new();
    let tokens = scan_word_tokens(text, &empty);
    if tokens.len() < 4 {
        return text.to_string();
    }
    let mut edits = Vec::new();
    let mut i = 0;

    while i + 3 < tokens.len() {
        if tokens[i + 1].lower == "and"
            && tokens[i + 2].lower == "a"
            && tokens[i + 3].lower == "half"
            && is_plain_spaces(&text[tokens[i].range.end..tokens[i + 1].range.start])
            && is_plain_spaces(&text[tokens[i + 1].range.end..tokens[i + 2].range.start])
            && is_plain_spaces(&text[tokens[i + 2].range.end..tokens[i + 3].range.start])
        {
            let val = hour_word_value(&tokens[i].lower)
                .or_else(|| tokens[i].lower.parse::<u64>().ok());
            if let Some(n) = val {
                edits.push((
                    tokens[i].range.start..tokens[i + 3].range.end,
                    format!("{n}.5"),
                ));
                i += 4;
                continue;
            }
        }
        i += 1;
    }

    apply_byte_edits(text, edits)
}

fn normalizing_half_a_percent(text: &str) -> String {
    let empty = HashMap::new();
    let tokens = scan_word_tokens(text, &empty);
    if tokens.len() < 3 {
        return text.to_string();
    }
    let mut edits = Vec::new();
    let mut i = 0;

    while i + 2 < tokens.len() {
        if tokens[i].lower == "half"
            && tokens[i + 1].lower == "a"
            && tokens[i + 2].lower == "percent"
            && is_plain_spaces(&text[tokens[i].range.end..tokens[i + 1].range.start])
            && is_plain_spaces(&text[tokens[i + 1].range.end..tokens[i + 2].range.start])
        {
            edits.push((
                tokens[i].range.start..tokens[i + 2].range.end,
                "0.5 percent".to_string(),
            ));
            i += 3;
            continue;
        }
        i += 1;
    }

    apply_byte_edits(text, edits)
}

// ---------------------------------------------------------------------------
// Stage 8, 9, 10: Magnitude phrases, ordinal protection, spoken digit sequences
// ---------------------------------------------------------------------------

fn magnitude_base_value(phrase: &str) -> Option<f64> {
    let trimmed = phrase.trim();
    let digit_clean = trimmed.replace(',', "");
    if let Ok(v) = digit_clean.parse::<f64>() {
        if v > 0.0 {
            return Some(v);
        }
    }
    let tokens: Vec<String> = trimmed
        .to_lowercase()
        .split(|c: char| c.is_whitespace() || c == '-')
        .filter(|s| !s.is_empty() && *s != "and")
        .map(str::to_string)
        .collect();
    if tokens.is_empty() {
        return None;
    }
    let mut value: u64 = 0;
    for tok in &tokens {
        if tok == "hundred" {
            value = value.max(1) * 100;
        } else if let Some(v) = cardinal_word_value(tok) {
            value += v;
        } else {
            return None;
        }
    }
    if value > 0 { Some(value as f64) } else { None }
}

fn protecting_magnitude_phrases(text: &str, replacements: &mut HashMap<String, String>) -> String {
    let tokens = scan_alnum_comma_tokens(text);
    if tokens.len() < 2 {
        return text.to_string();
    }
    let mut edits = Vec::new();
    let mut i = 0;

    while i + 1 < tokens.len() {
        let Some(mult) = scale_word_value(&tokens[i + 1].lower) else {
            i += 1;
            continue;
        };
        if !is_plain_spaces(&text[tokens[i].range.end..tokens[i + 1].range.start]) {
            i += 1;
            continue;
        }
        // Walk backwards to capture full number phrase before scale word
        let mut start = i;
        while start > 0
            && is_plain_spaces(&text[tokens[start - 1].range.end..tokens[start].range.start])
            && (cardinal_word_value(&tokens[start - 1].lower).is_some()
                || matches!(tokens[start - 1].lower.as_str(), "hundred" | "and"))
        {
            start -= 1;
        }
        let phrase = &text[tokens[start].range.start..tokens[i].range.end];
        if let Some(base) = magnitude_base_value(phrase) {
            let rounded = (base * mult as f64).round() as u64;
            let ph = next_placeholder("mag", replacements);
            replacements.insert(ph.clone(), format_with_commas(rounded));
            edits.push((tokens[start].range.start..tokens[i + 1].range.end, ph));
            i += 2;
            continue;
        }
        i += 1;
    }

    apply_byte_edits(text, edits)
}

fn protecting_ordinal_words(text: &str, replacements: &mut HashMap<String, String>) -> String {
    let tokens = scan_date_ordinal_tokens(text, replacements);
    let mut edits = Vec::new();
    let mut i = 0;

    while i < tokens.len() {
        if i + 1 < tokens.len()
            && !tokens[i].is_placeholder
            && !tokens[i + 1].is_placeholder
            && tens_word_value(&tokens[i].lower).is_some()
            && date_ordinal_ones_value(&tokens[i + 1].lower).is_some()
        {
            let gap = &text[tokens[i].range.end..tokens[i + 1].range.start];
            if gap == "-" {
                let range = tokens[i].range.start..tokens[i + 1].range.end;
                let ph = next_placeholder("ord", replacements);
                replacements.insert(ph.clone(), text[range.clone()].to_string());
                edits.push((range, ph));
                i += 2;
                continue;
            } else if is_plain_spaces(gap) {
                // Shield each word separately so downstream shields still see
                // the leading tens word after "a"/"and" and the trailing ordinal
                // before prose "one" ("the twenty first one is ready").
                let ph_tens = next_placeholder("ord", replacements);
                replacements.insert(ph_tens.clone(), text[tokens[i].range.clone()].to_string());
                edits.push((tokens[i].range.clone(), ph_tens));

                let ph_ones = next_placeholder("ord", replacements);
                replacements.insert(
                    ph_ones.clone(),
                    text[tokens[i + 1].range.clone()].to_string(),
                );
                edits.push((tokens[i + 1].range.clone(), ph_ones));
                i += 2;
                continue;
            }
        }

        if !tokens[i].is_placeholder
            && protected_simple_ordinal_value(&tokens[i].lower).is_some()
            && !is_preceded_by_date_month(tokens[i].range.start, text, false)
        {
            let ph = next_placeholder("ord", replacements);
            replacements.insert(ph.clone(), text[tokens[i].range.clone()].to_string());
            edits.push((tokens[i].range.clone(), ph));
        }

        i += 1;
    }

    apply_byte_edits(text, edits)
}

fn preserving_spoken_digit_sequences(text: &str) -> String {
    let empty = HashMap::new();
    let tokens = scan_word_tokens(text, &empty);
    if tokens.len() < 2 {
        return text.to_string();
    }
    let mut edits = Vec::new();
    let mut i = 0;

    while i < tokens.len() {
        let mut cur = i;
        let mut elements = 0usize;
        let mut digits = String::new();

        while cur < tokens.len() {
            if cur > i && !is_plain_spaces(&text[tokens[cur - 1].range.end..tokens[cur].range.start]) {
                break;
            }
            let (repeat, digit_idx) = if matches!(tokens[cur].lower.as_str(), "double" | "triple")
                && cur + 1 < tokens.len()
                && is_plain_spaces(&text[tokens[cur].range.end..tokens[cur + 1].range.start])
            {
                let rep = if tokens[cur].lower == "double" { 2 } else { 3 };
                (rep, cur + 1)
            } else {
                (1, cur)
            };

            if let Some(d) = single_digit_word_value(&tokens[digit_idx].lower) {
                for _ in 0..repeat {
                    digits.push_str(&d.to_string());
                }
                elements += 1;
                cur = digit_idx + 1;
            } else {
                break;
            }
        }

        if elements >= 2 && digits.len() >= 2 {
            let range = tokens[i].range.start..tokens[cur - 1].range.end;
            let spoken = &text[range.clone()];
            let opts = NormalizeOptions::new().with_disable_bare_second(true);
            let upstream = normalize_with_options(spoken, opts);
            let upstream_digits: String = upstream.chars().filter(|c| c.is_ascii_digit()).collect();
            let replacement =
                if strip_leading_zeros(&upstream_digits) == strip_leading_zeros(&digits) {
                    upstream
                } else {
                    digits
                };
            edits.push((range, replacement));
            i = cur;
        } else {
            i += 1;
        }
    }

    apply_byte_edits(text, edits)
}

fn strip_leading_zeros(digits: &str) -> &str {
    let trimmed = digits.trim_start_matches('0');
    if trimmed.is_empty() && !digits.is_empty() {
        &digits[digits.len() - 1..]
    } else {
        trimmed
    }
}

// ---------------------------------------------------------------------------
// Stage 10.5: NeMo shields ("for example", connectives, units, prose "one",
//             trailing number punctuation)
// ---------------------------------------------------------------------------

fn protecting_for_example(text: &str, replacements: &mut HashMap<String, String>) -> String {
    let tokens = scan_word_tokens(text, replacements);
    let mut edits = Vec::new();
    let mut i = 0;
    while i + 1 < tokens.len() {
        if !tokens[i].is_placeholder
            && !tokens[i + 1].is_placeholder
            && tokens[i].lower == "for"
            && tokens[i + 1].lower == "example"
            && is_whitespace_only(&text[tokens[i].range.end..tokens[i + 1].range.start])
        {
            let range = tokens[i].range.start..tokens[i + 1].range.end;
            let ph = next_placeholder("forexample", replacements);
            replacements.insert(ph.clone(), text[range.clone()].to_string());
            edits.push((range, ph));
            i += 2;
            continue;
        }
        i += 1;
    }
    apply_byte_edits(text, edits)
}

const MAGNITUDE_WORDS: &[&str] = &["hundred", "thousand", "million", "billion", "trillion"];

const FRACTION_WORDS: &[&str] = &["half", "halves", "third", "thirds", "quarter", "quarters"];

const ABBREVIATED_UNIT_WORDS: &[&str] = &[
    "hour", "hours", "kilometer", "kilometers", "mile", "miles", "meter", "meters", "centimeter",
    "centimeters", "millimeter", "millimeters", "kilogram", "kilograms", "gram", "grams", "foot",
    "feet", "liter", "liters", "milliliter", "milliliters", "byte", "bytes", "kilobyte",
    "kilobytes", "megabyte", "megabytes", "gigabyte", "gigabytes", "hertz", "kilohertz",
    "megahertz", "watt", "watts", "kilowatt", "kilowatts", "volt", "volts", "hectare", "hectares",
    "kelvin",
];

fn is_basic_number_token(w: &str) -> bool {
    if w.is_empty() {
        return false;
    }
    if w.chars().next().is_some_and(|c| c.is_ascii_digit()) {
        return true;
    }
    cardinal_word_value(w).is_some()
        || zero_word_value(w).is_some()
        || MAGNITUDE_WORDS.contains(&w)
}

fn protecting_number_connectives(
    text: &str,
    replacements: &mut HashMap<String, String>,
) -> String {
    let tokens = scan_word_tokens(text, replacements);
    let mut edits = Vec::new();

    for i in 0..tokens.len() {
        let word = tokens[i].lower.as_str();
        if tokens[i].is_placeholder || !matches!(word, "and" | "a" | "an") {
            continue;
        }
        let previous = if i > 0
            && text[tokens[i - 1].range.end..tokens[i].range.start]
                .chars()
                .all(|c| c.is_whitespace())
        {
            Some(tokens[i - 1].lower.as_str())
        } else {
            None
        };
        let next_gap = if i + 1 < tokens.len() {
            Some(&text[tokens[i].range.end..tokens[i + 1].range.start])
        } else {
            None
        };
        let next = next_gap.and_then(|g| {
            if ends_sentence(g) {
                None
            } else {
                Some(tokens[i + 1].lower.as_str())
            }
        });
        let num_before = previous.is_some_and(is_basic_number_token);
        let num_after = next.is_some_and(is_basic_number_token);

        let should_protect = if word == "and" {
            if !(num_before || num_after) {
                false
            } else {
                !(previous.is_some_and(|p| MAGNITUDE_WORDS.contains(&p)) && num_after)
            }
        } else if num_before {
            let is_am = next == Some("m") && next_gap.is_some_and(|g| g.contains('.'));
            let is_frac = next.is_some_and(|n| FRACTION_WORDS.contains(&n));
            !(is_am || is_frac)
        } else {
            next.is_some_and(|n| cardinal_word_value(n).is_some())
        };

        if should_protect {
            let ph = next_placeholder("link", replacements);
            replacements.insert(ph.clone(), text[tokens[i].range.clone()].to_string());
            edits.push((tokens[i].range.clone(), ph));
        }
    }

    apply_byte_edits(text, edits)
}

fn protecting_unit_words(text: &str, replacements: &mut HashMap<String, String>) -> String {
    let tokens = scan_word_tokens(text, replacements);
    let mut edits = Vec::new();
    for i in 1..tokens.len() {
        if tokens[i].is_placeholder || !ABBREVIATED_UNIT_WORDS.contains(&tokens[i].lower.as_str()) {
            continue;
        }
        let gap = &text[tokens[i - 1].range.end..tokens[i].range.start];
        if gap.chars().all(|c| c.is_whitespace()) && is_basic_number_token(&tokens[i - 1].lower) {
            let ph = next_placeholder("unit", replacements);
            replacements.insert(ph.clone(), text[tokens[i].range.clone()].to_string());
            edits.push((tokens[i].range.clone(), ph));
        }
    }
    apply_byte_edits(text, edits)
}

const STRONG_LABELS: &[&str] = &[
    "number", "version", "step", "option", "phase", "part", "chapter", "episode", "season",
    "level", "tier", "round", "stage", "slide", "section", "lesson", "module", "item", "page",
    "question", "exercise", "sprint", "milestone", "batch", "iteration", "generation", "gen",
    "cohort", "scenario", "priority", "figure", "table", "row", "column", "room", "gate", "floor",
    "track", "verse", "problem", "ticket", "issue",
];

const WEAK_LABELS: &[&str] = &[
    "email", "video", "week", "day", "month", "year", "draft", "post", "plan", "team", "group",
    "test", "case", "call", "meeting", "workshop", "session", "unit", "category", "type",
];

const ONE_DETERMINERS: &[&str] = &[
    "the", "this", "that", "which", "whichever", "each", "every", "any", "no", "another", "some",
    "only", "just", "my", "your", "his", "her", "our", "their", "its", "a",
];

const ONE_IDIOM_FOLLOWERS: &[&str] = &[
    "more", "last", "final", "another", "other", "way", "thing", "point", "side", "hand", "day",
    "time", "bit", "moment", "sec", "off", "shot",
];

const ONE_FUNCTION_FOLLOWERS: &[&str] = &[
    "to", "that", "which", "who", "whom", "whose", "also", "too", "if", "is", "was", "isn't",
    "wasn't", "will", "won't", "would", "can", "can't", "could", "should", "might", "must", "has",
    "had", "have", "does", "doesn't", "did", "didn't", "do", "don't", "i", "you", "we", "they",
    "he", "she", "it", "me", "him", "them", "us", "and", "or", "but", "for", "in", "on", "at",
    "with", "from", "here", "there", "again", "yet", "as", "so", "because", "since", "then",
    "than", "now", "instead", "either", "already", "still", "just", "really", "though", "where",
    "when", "while", "like", "about", "into", "over", "after", "before", "up", "out", "back",
    "right", "else", "i'm", "you're", "we're", "they're", "it's", "that's", "there's", "he's",
    "she's", "being", "been", "are", "were", "be", "by",
];

const ONE_NUMERIC_FOLLOWERS: &[&str] = &[
    "dollar", "dollars", "buck", "bucks", "euro", "euros", "cent", "cents", "quid", "usd", "eur",
    "grand", "pound", "pounds", "yen", "pesos", "rupees", "percent", "k", "x", "gb", "mb", "tb",
    "kb", "gig", "gigs", "am", "pm",
];

const ONE_RANGE_WORDS: &[&str] = &[
    "or", "to", "and", "through", "in", "out", "of", "by", "on", "over", "from", "point", "times",
    "plus", "minus",
];

fn protecting_prose_one(text: &str, replacements: &mut HashMap<String, String>) -> String {
    let tokens = scan_word_tokens(text, replacements);
    let mut edits = Vec::new();

    for i in 0..tokens.len() {
        if tokens[i].is_placeholder || tokens[i].lower != "one" {
            continue;
        }
        let range = &tokens[i].range;
        if (range.start > 0 && text[..range.start].ends_with('-'))
            || text[range.end..].starts_with('-')
        {
            continue;
        }

        let leading_gap = if i > 0 {
            &text[tokens[i - 1].range.end..range.start]
        } else {
            &text[..range.start]
        };
        let starts_sentence = i == 0 || ends_sentence(leading_gap);

        let previous = if !starts_sentence && i > 0 {
            Some(tokens[i - 1].lower.as_str())
        } else {
            None
        };
        let before_previous = if !starts_sentence && i > 1 {
            let earlier_gap = &text[tokens[i - 2].range.end..tokens[i - 1].range.start];
            if ends_sentence(earlier_gap) {
                None
            } else {
                Some(tokens[i - 2].lower.as_str())
            }
        } else {
            None
        };

        let (next, after_next, punct_follows) = if i + 1 < tokens.len() {
            let next_gap = &text[range.end..tokens[i + 1].range.start];
            let pf = next_gap.chars().any(|c| !c.is_whitespace());
            let n = if ends_sentence(next_gap) {
                None
            } else {
                Some(tokens[i + 1].lower.as_str())
            };
            let an = if n.is_some() && i + 2 < tokens.len() {
                let later_gap = &text[tokens[i + 1].range.end..tokens[i + 2].range.start];
                if ends_sentence(later_gap) {
                    None
                } else {
                    Some(tokens[i + 2].lower.as_str())
                }
            } else {
                None
            };
            (n, an, pf)
        } else {
            (None, None, true)
        };

        let is_numeric = {
            let prev_num = previous.is_some_and(|p| {
                is_basic_number_token(p)
                    || (matches!(p, "point" | "plus" | "minus" | "times")
                        && (p != "point" || before_previous.is_some_and(is_basic_number_token)))
                    || (p == "and" && before_previous.is_some_and(|bp| MAGNITUDE_WORDS.contains(&bp)))
            });
            let next_num = next.is_some_and(|n| {
                is_basic_number_token(n)
                    || ONE_NUMERIC_FOLLOWERS.contains(&n)
                    || FRACTION_WORDS.contains(&n)
                    || (matches!(n, "a" | "p") && after_next == Some("m"))
                    || (ONE_RANGE_WORDS.contains(&n) && after_next.is_some_and(is_basic_number_token))
            });
            prev_num || next_num
        };
        if is_numeric {
            continue;
        }

        if let Some(prev) = previous {
            if (STRONG_LABELS.contains(&prev) || WEAK_LABELS.contains(&prev))
                && next != Some("of")
                && !next.is_some_and(|n| ONE_IDIOM_FOLLOWERS.contains(&n))
            {
                let repeats = label_repeats(prev, &tokens);
                if repeats {
                    let ph = next_placeholder("label", replacements);
                    replacements.insert(ph.clone(), "1".to_string());
                    edits.push((range.clone(), ph));
                    continue;
                }
                if before_previous.is_some_and(|bp| ONE_DETERMINERS.contains(&bp))
                    && (prev == "number" || WEAK_LABELS.contains(&prev))
                {
                    let ph = next_placeholder("pronoun", replacements);
                    replacements.insert(ph.clone(), text[range.clone()].to_string());
                    edits.push((range.clone(), ph));
                    continue;
                }
                if STRONG_LABELS.contains(&prev) {
                    let ph = next_placeholder("label", replacements);
                    replacements.insert(ph.clone(), "1".to_string());
                    edits.push((range.clone(), ph));
                }
                continue;
            }
        }

        if starts_sentence
            || previous.is_some_and(|p| ONE_DETERMINERS.contains(&p))
            || next == Some("of")
            || next.is_some_and(|n| ONE_IDIOM_FOLLOWERS.contains(&n))
            || next.is_some_and(|n| ONE_FUNCTION_FOLLOWERS.contains(&n))
            || next.is_none()
            || punct_follows
        {
            let ph = next_placeholder("pronoun", replacements);
            replacements.insert(ph.clone(), text[range.clone()].to_string());
            edits.push((range.clone(), ph));
        }
    }

    apply_byte_edits(text, edits)
}

fn label_repeats(label: &str, tokens: &[SimpleToken]) -> bool {
    for i in 0..tokens.len().saturating_sub(1) {
        if tokens[i].lower == label {
            let next = tokens[i + 1].lower.as_str();
            if next != "one"
                && (next.bytes().all(|b| b.is_ascii_digit()) || cardinal_word_value(next).is_some())
            {
                return true;
            }
        }
    }
    false
}

fn detaching_number_punctuation(text: &str) -> (String, HashMap<String, String>) {
    let empty = HashMap::new();
    let tokens = scan_word_tokens(text, &empty);
    let mut marks = HashMap::new();
    let mut edits = Vec::new();

    for i in 0..tokens.len() {
        let w = tokens[i].lower.as_str();
        let is_target = cardinal_word_value(w).is_some()
            || matches!(w, "hundred" | "thousand" | "million" | "billion" | "percent");
        if !is_target {
            continue;
        }
        let end = tokens[i].range.end;
        if end >= text.len() {
            continue;
        }
        let mark = text[end..].chars().next().unwrap();
        if !matches!(mark, '.' | ',' | '!' | '?' | ';' | ':') {
            continue;
        }
        let after_mark = end + mark.len_utf8();
        if after_mark < text.len()
            && !text[after_mark..].chars().next().unwrap().is_whitespace()
        {
            continue;
        }
        if i > 0 && tokens[i - 1].lower == "point" {
            let has_num_before_point = i >= 2 && is_basic_number_token(&tokens[i - 2].lower);
            if !has_num_before_point {
                continue;
            }
        }
        let ph = format!("__resonanttail{}__", marks.len());
        marks.insert(ph.clone(), mark.to_string());
        edits.push((end..after_mark, format!(" {ph}")));
    }

    (apply_byte_edits(text, edits), marks)
}

fn reattaching_number_punctuation(text: &str, marks: &HashMap<String, String>) -> String {
    if marks.is_empty() {
        return text.to_string();
    }
    let mut result = text.to_string();
    for (ph, mark) in marks {
        while let Some(pos) = result.find(ph.as_str()) {
            let mut start = pos;
            while start > 0 && result[..start].ends_with([' ', '\t']) {
                start -= 1;
            }
            result.replace_range(start..pos + ph.len(), mark);
        }
    }
    result
}

fn restoring_protected(text: &str, replacements: &HashMap<String, String>) -> String {
    if replacements.is_empty() {
        return text.to_string();
    }
    let mut restored = text.to_string();
    // Iterate up to 3 rounds in case placeholders were nested
    for _ in 0..3 {
        let mut changed = false;
        for (ph, orig) in replacements {
            if restored.contains(ph.as_str()) {
                restored = restored.replace(ph.as_str(), orig);
                changed = true;
            }
        }
        if !changed {
            break;
        }
    }
    restored
}

// ---------------------------------------------------------------------------
// Post-NeMo passes (12.7 .. 20)
// ---------------------------------------------------------------------------

fn list_word_value(item: &str) -> Option<u64> {
    let parts: Vec<String> = item
        .to_lowercase()
        .split(|c: char| c == ' ' || c == '-')
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .collect();
    if parts.len() == 1 {
        if parts[0] == "zero" {
            return Some(0);
        }
        return cardinal_word_value(&parts[0]);
    }
    if parts.len() == 2 {
        if let (Some(t), Some(o)) = (tens_word_value(&parts[0]), ones_word_value(&parts[1])) {
            return Some(t + o);
        }
    }
    None
}

fn normalizing_numeric_list_uniformity(text: &str) -> String {
    // Only touch comma-separated runs of 3+ bare numbers containing at least one digit and one word.
    let segments: Vec<&str> = text.split(',').collect();
    if segments.len() < 3 {
        return text.to_string();
    }
    // Check if the entire comma-split string is a pure numeric list (common case)
    let mut has_digits = false;
    let mut has_words = false;
    let mut rebuilt = Vec::with_capacity(segments.len());
    for (idx, &seg) in segments.iter().enumerate() {
        let trimmed = seg.trim();
        let (prefix, body) = if idx > 0 {
            if let Some(rest) = trimmed.strip_prefix("and ").or_else(|| trimmed.strip_prefix("And ")) {
                (&trimmed[..4], rest.trim())
            } else {
                ("", trimmed)
            }
        } else {
            ("", trimmed)
        };
        if !body.is_empty() && body.len() <= 4 && body.bytes().all(|b| b.is_ascii_digit()) {
            has_digits = true;
            rebuilt.push(format!("{prefix}{body}"));
        } else if let Some(val) = list_word_value(body) {
            has_words = true;
            rebuilt.push(format!("{prefix}{val}"));
        } else {
            return text.to_string();
        }
    }
    if has_digits && has_words {
        rebuilt.join(", ")
    } else {
        text.to_string()
    }
}

fn normalizing_area_measurements(text: &str) -> String {
    let tokens = scan_alnum_comma_tokens(text);
    let mut edits = Vec::new();
    let mut i = 0;

    while i + 2 < tokens.len() {
        let t0 = &text[tokens[i].range.clone()];
        if t0.chars().next().is_some_and(|c| c.is_ascii_digit())
            && is_plain_spaces(&text[tokens[i].range.end..tokens[i + 1].range.start])
            && is_plain_spaces(&text[tokens[i + 1].range.end..tokens[i + 2].range.start])
        {
            let m1 = tokens[i + 1].lower.as_str();
            let m2 = tokens[i + 2].lower.as_str();
            let is_sq = (m1 == "square"
                && matches!(m2, "m" | "meter" | "meters" | "metre" | "metres"))
                || (matches!(m1, "m" | "meter" | "meters" | "metre" | "metres")
                    && m2 == "squared");
            if is_sq {
                edits.push((
                    tokens[i].range.start..tokens[i + 2].range.end,
                    format!("{t0} m²"),
                ));
                i += 3;
                continue;
            }
        }
        i += 1;
    }

    apply_byte_edits(text, edits)
}

const DIM_UNITS: &[&str] = &[
    "m", "cm", "mm", "km", "ft", "in", "meter", "meters", "metre", "metres", "feet", "inch",
    "inches", "yard", "yards", "yd",
];

fn normalizing_dimension_by(text: &str) -> String {
    let tokens = scan_alnum_comma_tokens(text);
    let mut edits = Vec::new();
    let mut i = 0;

    while i + 3 < tokens.len() {
        let n1 = &text[tokens[i].range.clone()];
        if n1.chars().next().is_some_and(|c| c.is_ascii_digit())
            && DIM_UNITS.contains(&tokens[i + 1].lower.as_str())
            && tokens[i + 2].lower == "by"
            && text[tokens[i + 3].range.clone()]
                .chars()
                .next()
                .is_some_and(|c| c.is_ascii_digit())
            && is_plain_spaces(&text[tokens[i + 1].range.end..tokens[i + 2].range.start])
            && is_plain_spaces(&text[tokens[i + 2].range.end..tokens[i + 3].range.start])
        {
            edits.push((tokens[i + 2].range.clone(), "×".to_string()));
            i += 4;
            continue;
        }
        i += 1;
    }
    apply_byte_edits(text, edits)
}

fn normalizing_spoken_percent_symbols(text: &str) -> String {
    let mut result = text.to_string();
    let mut edits = Vec::new();
    let empty = HashMap::new();
    let tokens = scan_word_tokens(&result, &empty);

    for (idx, tok) in tokens.iter().enumerate() {
        let rest = &result[tok.range.end..];
        let ws = rest.bytes().take_while(|b| b.is_ascii_whitespace()).count();
        if rest[ws..].starts_with('%') {
            let mut start = idx;
            while start > 0 {
                let gap = &result[tokens[start - 1].range.end..tokens[start].range.start];
                if (is_plain_spaces(gap) || gap == "-")
                    && (cardinal_word_value(&tokens[start - 1].lower).is_some()
                        || matches!(tokens[start - 1].lower.as_str(), "hundred" | "and"))
                {
                    start -= 1;
                } else {
                    break;
                }
            }
            if cardinal_word_value(&tok.lower).is_some() || tok.lower == "hundred" {
                let phrase = &result[tokens[start].range.start..tok.range.end];
                if let Some(val) = magnitude_base_value(phrase) {
                    let rounded = val.round() as u64;
                    edits.push((
                        tokens[start].range.start..tok.range.end + ws + 1,
                        format!("{rounded}%"),
                    ));
                }
            }
        }
    }
    result = apply_byte_edits(&result, edits);
    result
}

/// Converts any remaining `<digits> percent` (e.g. `"0.5 percent"`, `"25 percent"`) into `"0.5%"`, `"25%"`.
fn normalizing_digit_percent_word(text: &str) -> String {
    let bytes = text.as_bytes();
    let mut edits = Vec::new();
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i].is_ascii_digit() {
            let num_start = i;
            while i < bytes.len()
                && (bytes[i].is_ascii_digit() || bytes[i] == b'.' || bytes[i] == b',')
            {
                i += 1;
            }
            let num_end = i;
            let ws_end = skip_ascii_ws(text, num_end);
            if ws_end > num_end && starts_with_word_ci(&text[ws_end..], "percent") {
                edits.push((
                    num_start..ws_end + 7,
                    format!("{}%", &text[num_start..num_end]),
                ));
                i = ws_end + 7;
                continue;
            }
        } else {
            let ch = text[i..].chars().next().unwrap();
            i += ch.len_utf8();
        }
    }
    apply_byte_edits(text, edits)
}

fn collapsing_percent_spacing(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    let chars: Vec<char> = text.chars().collect();
    let mut i = 0;
    while i < chars.len() {
        out.push(chars[i]);
        if chars[i].is_ascii_digit() {
            let mut j = i + 1;
            while j < chars.len() && (chars[j] == ' ' || chars[j] == '\t') {
                j += 1;
            }
            if j > i + 1 && j < chars.len() && chars[j] == '%' {
                i = j;
                continue;
            }
        }
        i += 1;
    }
    out
}

fn collapsing_decimal_point(text: &str) -> String {
    let mut edits = Vec::new();
    let bytes = text.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i].is_ascii_digit() {
            let n1_start = i;
            while i < bytes.len() && bytes[i].is_ascii_digit() {
                i += 1;
            }
            let n1_end = i;
            let ws1 = skip_ascii_ws(text, n1_end);
            if ws1 > n1_end {
                if starts_with_word_ci(&text[ws1..], "point") {
                    let ws2 = skip_ascii_ws(text, ws1 + 5);
                    if ws2 > ws1 + 5 {
                        let d2_len = text[ws2..]
                            .bytes()
                            .take_while(|b| b.is_ascii_digit())
                            .count();
                        if d2_len > 0 {
                            edits.push((
                                n1_start..ws2 + d2_len,
                                format!("{}.{}", &text[n1_start..n1_end], &text[ws2..ws2 + d2_len]),
                            ));
                            i = ws2 + d2_len;
                            continue;
                        }
                    }
                } else if text[ws1..].starts_with('.') {
                    let d2_start = ws1 + 1;
                    let d2_len = text[d2_start..]
                        .bytes()
                        .take_while(|b| b.is_ascii_digit())
                        .count();
                    if d2_len > 0 {
                        edits.push((
                            n1_start..d2_start + d2_len,
                            format!(
                                "{}.{}",
                                &text[n1_start..n1_end],
                                &text[d2_start..d2_start + d2_len]
                            ),
                        ));
                        i = d2_start + d2_len;
                        continue;
                    }
                }
            }
        } else {
            let ch = text[i..].chars().next().unwrap();
            i += ch.len_utf8();
        }
    }
    apply_byte_edits(text, edits)
}

fn collapsing_version_spacing(text: &str) -> String {
    let bytes = text.as_bytes();
    let mut edits = Vec::new();
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i].is_ascii_uppercase() {
            let prev_ok = i == 0 || !bytes[i - 1].is_ascii_alphanumeric();
            let ws_end = skip_ascii_ws(text, i + 1);
            if prev_ok && ws_end > i + 1 {
                let d1 = text[ws_end..]
                    .bytes()
                    .take_while(|b| b.is_ascii_digit())
                    .count();
                if d1 > 0 && text.as_bytes().get(ws_end + d1) == Some(&b'.') {
                    let d2 = text[ws_end + d1 + 1..]
                        .bytes()
                        .take_while(|b| b.is_ascii_digit())
                        .count();
                    if d2 > 0 {
                        let end = ws_end + d1 + 1 + d2;
                        edits.push((
                            i..end,
                            format!("{}{}", &text[i..i + 1], &text[ws_end..end]),
                        ));
                        i = end;
                        continue;
                    }
                }
            }
        }
        let ch = text[i..].chars().next().unwrap();
        i += ch.len_utf8();
    }
    apply_byte_edits(text, edits)
}

fn normalizing_digit_magnitudes(text: &str) -> String {
    // 1. Compact k spacing: `75 k` / `75 K` -> `75k`
    let mut edits = Vec::new();
    let bytes = text.as_bytes();
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i].is_ascii_digit() {
            let num_start = i;
            while i < bytes.len()
                && (bytes[i].is_ascii_digit() || bytes[i] == b',' || bytes[i] == b'.')
            {
                i += 1;
            }
            let num_end = i;
            let ws_end = skip_ascii_ws(text, num_end);
            if ws_end > num_end && ws_end < bytes.len() && matches!(bytes[ws_end], b'k' | b'K') {
                let after_k = ws_end + 1;
                if after_k == bytes.len()
                    || !text[after_k..].chars().next().unwrap().is_alphanumeric()
                {
                    edits.push((num_start..after_k, format!("{}k", &text[num_start..num_end])));
                    i = after_k;
                    continue;
                }
            }
        } else {
            let ch = text[i..].chars().next().unwrap();
            i += ch.len_utf8();
        }
    }
    let result = apply_byte_edits(text, edits);

    // 2. Remaining `<digits> (thousand|million|billion)` -> comma-grouped
    let mut edits2 = Vec::new();
    let b2 = result.as_bytes();
    let mut j = 0;
    while j < b2.len() {
        if b2[j].is_ascii_digit() {
            let num_start = j;
            while j < b2.len() && (b2[j].is_ascii_digit() || b2[j] == b',' || b2[j] == b'.') {
                j += 1;
            }
            let num_end = j;
            let ws_end = skip_ascii_ws(&result, num_end);
            if ws_end > num_end {
                let rest = &result[ws_end..];
                let scale = if starts_with_word_ci(rest, "thousand") {
                    Some((8, 1_000u64))
                } else if starts_with_word_ci(rest, "million") {
                    Some((7, 1_000_000u64))
                } else if starts_with_word_ci(rest, "billion") {
                    Some((7, 1_000_000_000u64))
                } else {
                    None
                };
                if let Some((slen, mult)) = scale {
                    let clean = result[num_start..num_end].replace(',', "");
                    if let Ok(val) = clean.parse::<f64>() {
                        let rounded = (val * mult as f64).round() as u64;
                        edits2.push((num_start..ws_end + slen, format_with_commas(rounded)));
                        j = ws_end + slen;
                        continue;
                    }
                }
            }
        } else {
            let ch = result[j..].chars().next().unwrap();
            j += ch.len_utf8();
        }
    }
    apply_byte_edits(&result, edits2)
}

const GRAND_BLOCKED_FOLLOWERS: &[&str] = &[
    "total", "piano", "pianos", "prix", "canyon", "slam", "jury", "jeté", "opening", "finale",
    "theft", "scheme", "tour",
];

/// `"5 grand"` -> `"$5k"`, blocking `"grand total"`, `"grand piano"`, etc.
fn normalizing_grand_amounts(text: &str) -> String {
    let bytes = text.as_bytes();
    let mut edits = Vec::new();
    let mut i = 0;

    while i < bytes.len() {
        if bytes[i].is_ascii_digit() {
            let num_start = i;
            while i < bytes.len()
                && (bytes[i].is_ascii_digit() || bytes[i] == b',' || bytes[i] == b'.')
            {
                i += 1;
            }
            let num_end = i;
            let ws = skip_ascii_ws(text, num_end);
            if ws > num_end && starts_with_word_ci(&text[ws..], "grand") {
                let after_grand = ws + 5;
                let follower = following_words(after_grand, text, 1)
                    .into_iter()
                    .next();
                if !follower
                    .as_deref()
                    .is_some_and(|f| GRAND_BLOCKED_FOLLOWERS.contains(&f))
                {
                    edits.push((
                        num_start..after_grand,
                        format!("${}k", &text[num_start..num_end]),
                    ));
                    i = after_grand;
                    continue;
                }
            }
        } else {
            let ch = text[i..].chars().next().unwrap();
            i += ch.len_utf8();
        }
    }
    apply_byte_edits(text, edits)
}

/// `"50 euros"` -> `"€50"`.
fn normalizing_euro_amounts(text: &str) -> String {
    let bytes = text.as_bytes();
    let mut edits = Vec::new();
    let mut i = 0;

    while i < bytes.len() {
        if bytes[i].is_ascii_digit() {
            let prev_ok = i == 0 || {
                let prev = text[..i].chars().next_back().unwrap();
                !(prev.is_alphanumeric() || matches!(prev, '_' | '$' | '€' | '.'))
            };
            if !prev_ok {
                i += 1;
                continue;
            }
            let num_start = i;
            while i < bytes.len()
                && (bytes[i].is_ascii_digit() || bytes[i] == b',' || bytes[i] == b'.')
            {
                i += 1;
            }
            let num_end = i;
            let ws = skip_ascii_ws(text, num_end);
            if ws > num_end {
                let rest = &text[ws..];
                let unit_len = if starts_with_word_ci(rest, "euros") {
                    Some(5)
                } else if starts_with_word_ci(rest, "euro") {
                    Some(4)
                } else {
                    None
                };
                if let Some(ulen) = unit_len {
                    edits.push((num_start..ws + ulen, format!("€{}", &text[num_start..num_end])));
                    i = ws + ulen;
                    continue;
                }
            }
        } else {
            let ch = text[i..].chars().next().unwrap();
            i += ch.len_utf8();
        }
    }
    apply_byte_edits(text, edits)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn currency_house_style_from_ubiquitous_language() {
        let itn = ITNProcessor::new();
        assert_eq!(itn.process_default("five thousand dollars"), "$5,000");
        assert_eq!(itn.process_default("fifty euros and twenty cents"), "€50.20");
        assert_eq!(itn.process_default("two hundred fifty dollars"), "$250");
        assert_eq!(itn.process_default("five grand"), "$5k");
        assert_eq!(itn.process_default("five k"), "5k");
        assert_eq!(itn.process_default("five dollars and fifty cents"), "$5.50");
        assert_eq!(itn.process_default("120 5 dollars"), "$125");
        assert_eq!(CurrencyStyler::style("$1000000"), "$1,000,000");
        assert_eq!(itn.process_default("16 square meters"), "16 m²");
        assert_eq!(itn.process_default("4 m by 2 m"), "4 m × 2 m");
        assert_eq!(itn.process_default("the fifth of january"), "the 5th of january");
        assert_eq!(itn.process_default("ten and fifteen"), "10 and 15");
        assert_eq!(itn.process_default("ten to fifteen"), "10 to 15");
        assert_eq!(itn.process_default("three sixty five"), "365");
        assert_eq!(itn.process_default("seven thousand five hundred"), "7,500");
        assert_eq!(itn.process_default("eight hundred and twenty six"), "826");
    }

    #[test]
    fn non_english_itn_delegates_to_text_processing_rs() {
        let itn = ITNProcessor::new();
        assert_eq!(
            itn.process("j'ai vingt et un ans", true, PhoneStyle::Hyphenated, Some("fr")),
            "j'ai 21 ans"
        );
    }

    #[test]
    fn anchor_precedence_currency_over_time_and_explicit_ampm_wins() {
        let itn = ITNProcessor::new();
        assert_eq!(itn.process_default("two fifty dollars"), "$250");
        assert_eq!(itn.process_default("paid two fifty"), "paid 250");
        assert_eq!(itn.process_default("three fifty a month"), "350 a month");
        assert_eq!(itn.process_default("two fifty p m"), "2:50 p.m.");
        assert_eq!(itn.process_default("two fifty pm"), "2:50 p.m.");
        assert_eq!(itn.process_default("ten fifteen"), "10:15");
    }

    #[test]
    fn casual_vague_and_qualified_currencies_stay_prose() {
        let itn = ITNProcessor::new();
        assert_eq!(itn.process_default("fifty bucks"), "fifty bucks");
        assert_eq!(itn.process_default("a couple hundred people"), "a couple hundred people");
        assert_eq!(itn.process_default("a few dozen"), "a few dozen");
        assert_eq!(itn.process_default("dozens of ideas"), "dozens of ideas");
        assert_eq!(itn.process_default("a few thousand"), "a few thousand");
        assert_eq!(
            itn.process_default("fifty Australian dollars"),
            "fifty Australian dollars"
        );
        assert_eq!(
            itn.process_default("20 Canadian dollars"),
            "20 Canadian dollars"
        );
    }

    #[test]
    fn percent_is_a_unit_even_without_auto_punctuation() {
        let itn = ITNProcessor::new();
        assert_eq!(
            itn.process("twenty five percent", true, PhoneStyle::Hyphenated, None),
            "25%"
        );
        assert_eq!(
            itn.process("twenty five percent", false, PhoneStyle::Hyphenated, None),
            "25%"
        );
        assert_eq!(
            itn.process("half a percent", false, PhoneStyle::Hyphenated, None),
            "0.5%"
        );
    }

    #[test]
    fn fractions_require_plurality_and_plausibility() {
        let itn = ITNProcessor::new();
        assert_eq!(itn.process_default("three quarters"), "3/4");
        assert_eq!(itn.process_default("two thirds"), "2/3");
        assert_eq!(itn.process_default("two quarters"), "two quarters");
        assert_eq!(
            itn.process_default("over the last three quarters"),
            "over the last three quarters"
        );
        assert_eq!(itn.process_default("two and a half hours"), "2.5 hours");
    }

    #[test]
    fn bare_numbers_years_emails_and_bare_second_guard() {
        let itn = ITNProcessor::new();
        assert_eq!(itn.process_default("twenty one"), "21");
        assert_eq!(itn.process_default("twenty twenty six"), "2026");
        assert_eq!(itn.process_default("give me a second"), "give me a second");
        assert_eq!(
            itn.process_default("send email to asa at growthfarm dot com"),
            "send email to asa@growthfarm.com"
        );
        // English words must not become fake emails (#217).
        assert_eq!(itn.process_default("meet me at home"), "meet me at home");
        assert_eq!(itn.process_default("check in live"), "check in live");
        assert_eq!(itn.process_default("send it to team"), "send it to team");
        assert_eq!(itn.process_default("talk at work dot live"), "talk at work dot live");
        assert_eq!(itn.process_default("look at this"), "look at this");
        assert_eq!(itn.process_default("twenty four seven"), "24/7");
        assert_eq!(itn.process_default("two hours"), "2 hours");
    }

    #[test]
    fn phone_number_recomposer_respects_cues_and_anti_cues() {
        assert_eq!(
            PhoneNumberRecomposer::recompose("Call 415 555 1234", PhoneStyle::Hyphenated),
            "Call 415-555-1234"
        );
        assert_eq!(
            PhoneNumberRecomposer::recompose("Call 415 555 1234", PhoneStyle::Parenthesized),
            "Call (415) 555-1234"
        );
        assert_eq!(
            PhoneNumberRecomposer::recompose("Invoice number 4155551234", PhoneStyle::Hyphenated),
            "Invoice number 4155551234"
        );
        assert_eq!(
            PhoneNumberRecomposer::recompose("Dial +1 415 555 1234 ext 99", PhoneStyle::Hyphenated),
            "Dial +1 415-555-1234 ext. 99"
        );
    }

    #[test]
    fn converts_month_followed_by_compound_date_ordinal() {
        let itn = ITNProcessor::new();
        assert_eq!(
            itn.process_default("Great. On January twenty eighth, I refuse to spend time."),
            "Great. On January 28th, I refuse to spend time."
        );
        assert_eq!(
            itn.process_default("Great. On January twenty-eighth, I refuse to spend time."),
            "Great. On January 28th, I refuse to spend time."
        );
        assert_eq!(
            itn.process_default("On January the twenty eighth, I refuse to spend time."),
            "On January the 28th, I refuse to spend time."
        );
        assert_eq!(
            itn.process_default("On January the twenty-eighth, I refuse to spend time."),
            "On January the 28th, I refuse to spend time."
        );
        assert_eq!(
            itn.process_default("On March thirty first, we ship."),
            "On March 31st, we ship."
        );
        assert_eq!(
            itn.process_default("On March thirty first twenty twenty six, we ship."),
            "On March 31st 2026, we ship."
        );
        assert_eq!(
            itn.process_default("On May twenty second, we launch."),
            "On May 22nd, we launch."
        );
        assert_eq!(
            itn.process_default("from the fifth of January to January twenty eighth"),
            "from the 5th of January to January 28th"
        );
    }

    #[test]
    fn impossible_calendar_date_ordinals_do_not_convert() {
        let itn = ITNProcessor::new();
        assert_eq!(
            itn.process_default("thirty second of march"),
            "thirty second of march"
        );
        assert_eq!(
            itn.process_default("forty second of march"),
            "forty second of march"
        );
        assert_eq!(
            itn.process_default("February thirty first"),
            "February thirty first"
        );
        assert_eq!(
            itn.process_default("April thirty first"),
            "April thirty first"
        );
        assert_eq!(
            itn.process_default("May thirty second"),
            "May thirty second"
        );
    }

    #[test]
    fn standalone_compound_ordinals_are_not_split_by_nemo() {
        let itn = ITNProcessor::new();
        assert_eq!(
            itn.process_default("twenty second remote"),
            "twenty second remote"
        );
        assert_eq!(
            itn.process_default("in the twenty second."),
            "in the twenty second."
        );
        assert_eq!(
            itn.process_default("twenty first century"),
            "twenty first century"
        );
        assert_eq!(
            itn.process_default("forty second street"),
            "forty second street"
        );
        assert_eq!(
            itn.process_default("on the twenty-eighth"),
            "on the twenty-eighth"
        );
        assert_eq!(
            itn.process_default("the twenty first one is ready"),
            "the twenty first one is ready"
        );
        assert_eq!(
            itn.process_default("the twenty-first one is ready"),
            "the twenty-first one is ready"
        );
    }

    #[test]
    fn second_durations_never_become_twenty_second_or_thirty_second_ordinal() {
        let itn = ITNProcessor::new();
        assert_eq!(
            itn.process_default("a twenty second video"),
            "a twenty second video"
        );
        assert_eq!(
            itn.process_default("a thirty second clip"),
            "a thirty second clip"
        );
        assert_eq!(
            itn.process_default("Make two twenty second clips"),
            "Make 2 twenty second clips"
        );
        assert_eq!(
            itn.process_default("Record three thirty-second videos"),
            "Record 3 thirty-second videos"
        );
        assert_eq!(
            itn.process_default("Make two sixty second clips"),
            "Make 2 sixty second clips"
        );
        assert_eq!(
            itn.process_default("Make fifteen twenty second clips"),
            "Make 15 twenty second clips"
        );
        assert_eq!(
            itn.process_default("wait twenty seconds before retrying"),
            "wait 20 seconds before retrying"
        );
    }

    #[test]
    fn month_plus_count_before_ordinal_noun_phrase_does_not_fabricate_date() {
        let itn = ITNProcessor::new();
        assert_eq!(
            itn.process_default("In May twenty first responders received awards"),
            "In May twenty first responders received awards"
        );
        assert_eq!(
            itn.process_default("In January twenty second graders arrived"),
            "In January twenty second graders arrived"
        );
        assert_eq!(
            itn.process_default("In May twenty second clips performed best"),
            "In May twenty second clips performed best"
        );
        // Explicit comma, article, or hyphen still reads as a date.
        assert_eq!(
            itn.process_default("On January twenty first, responders arrived"),
            "On January 21st, responders arrived"
        );
        assert_eq!(
            itn.process_default("On January twenty-first responders arrived"),
            "On January 21st responders arrived"
        );
        assert_eq!(
            itn.process_default("On January the twenty first responders arrived"),
            "On January the 21st responders arrived"
        );
    }

    #[test]
    fn automatic_bullets_do_not_split_calendar_date_ordinals() {
        use crate::text_processing::{PostProcessingConfiguration, PostProcessor, TextFormatter};

        let configuration = PostProcessingConfiguration {
            remove_fillers_enabled: false,
            remove_false_starts_enabled: false,
            itn_enabled: true,
            auto_punctuation_enabled: true,
            bullet_points_enabled: true,
            ..Default::default()
        };

        let mixed = PostProcessor::run(
            "On January twenty fourth we review fourth quarter earnings",
            &configuration,
            &[],
            None,
            &[],
            None,
        )
        .text;
        assert_eq!(mixed, "On January 24th we review fourth quarter earnings.");

        let range = PostProcessor::run(
            "From January twenty fourth to February twenty eighth we ship",
            &configuration,
            &[],
            None,
            &[],
            None,
        )
        .text;
        assert_eq!(range, "From January 24th to February 28th we ship.");

        let of_month = PostProcessor::run(
            "Between the fifth of January and the eighth of February we ship",
            &configuration,
            &[],
            None,
            &[],
            None,
        )
        .text;
        assert_eq!(
            of_month,
            "Between the 5th of January and the 8th of February we ship."
        );

        let lowercase_may_range = PostProcessor::run(
            "Between may twenty fourth and may twenty eighth we ship",
            &configuration,
            &[],
            None,
            &[],
            None,
        )
        .text;
        assert_eq!(
            lowercase_may_range,
            "Between may 24th and may 28th we ship."
        );

        let direct_lowercase_may =
            TextFormatter::finalize("Ship may 24th or may 28th", true, false, true, None);
        assert_eq!(direct_lowercase_may, "Ship may 24th or may 28th");

        // Genuine ordinal lists still format normally.
        assert_eq!(
            TextFormatter::finalize(
                "In May, first buy milk second call john",
                true,
                false,
                true,
                None
            ),
            "In May,\n1. Buy milk\n2. Call john"
        );
    }

    #[test]
    fn number_connectors_do_not_split_trailing_compound_ordinals() {
        let itn = ITNProcessor::new();
        assert_eq!(
            itn.process_default("from January twenty to twenty eighth"),
            "from January 20 to twenty eighth"
        );
        assert_eq!(
            itn.process_default("between twenty and twenty first"),
            "between 20 and twenty first"
        );
        assert_eq!(
            itn.process_default("from twenty to twenty third of march"),
            "from 20 to 23rd of march"
        );
    }

    #[test]
    fn preceding_month_check_requires_word_boundary_and_disambiguates_modal_may() {
        let itn = ITNProcessor::new();
        assert_eq!(itn.process_default("dismay first"), "dismay first");
        assert_eq!(
            itn.process_default("you may first want to check"),
            "you may first want to check"
        );
        assert_eq!(
            itn.process_default("In January, first we test."),
            "In January, first we test."
        );
        assert_eq!(
            itn.process_default("schedule it for may fifth"),
            "schedule it for may 5"
        );
        assert_eq!(
            itn.process_default("Move it to may fifth"),
            "Move it to may 5"
        );
        assert_eq!(
            itn.process_default("from may first to may fifth"),
            "from may 1 to may 5"
        );
        assert_eq!(
            itn.process_default("between may first and may fifth"),
            "between may 1 and may 5"
        );
        assert_eq!(
            itn.process_default("May fifth is the deadline"),
            "May 5 is the deadline"
        );
    }

    #[test]
    fn compound_ordinal_does_not_bridge_newlines_or_spaced_dash() {
        let mut newline_replacements = HashMap::new();
        let newline_protected =
            protecting_ordinal_words("I need twenty\nfirst let's check", &mut newline_replacements);
        assert!(
            newline_protected.contains("twenty\n__resonantord"),
            "unexpected: {newline_protected}"
        );
        let mut newline_vals: Vec<String> = newline_replacements.into_values().collect();
        newline_vals.sort();
        assert_eq!(newline_vals, vec!["first"]);

        let mut dash_replacements = HashMap::new();
        let dash_protected = protecting_ordinal_words(
            "I need twenty - first let's check",
            &mut dash_replacements,
        );
        assert!(
            dash_protected.contains("twenty - __resonantord"),
            "unexpected: {dash_protected}"
        );
        let mut dash_vals: Vec<String> = dash_replacements.into_values().collect();
        dash_vals.sort();
        assert_eq!(dash_vals, vec!["first"]);
    }

    #[test]
    fn handles_utf8_quoted_compounds_and_itn_disabled_date_bullets() {
        use crate::text_processing::{PostProcessingConfiguration, PostProcessor, TextFormatter};

        let itn = ITNProcessor::new();

        // Non-ASCII immediately following an ordinal in bullet detection must never panic.
        assert_eq!(
            TextFormatter::finalize("first 😊", true, false, true, None),
            "First 😊"
        );
        assert_eq!(
            TextFormatter::finalize("second 中文", true, false, true, None),
            "Second 中文"
        );

        // Quoted compound dates convert valid days and reject impossible ones without falling back
        // to the trailing simple ordinal.
        assert_eq!(
            itn.process_default("He said 'twenty first of March is fine'"),
            "He said '21st of March is fine'"
        );
        assert_eq!(
            itn.process_default("He said 'thirty second of March'"),
            "He said 'thirty second of March'"
        );
        assert_eq!(
            itn.process_default("On 'January twenty eighth'"),
            "On 'January 28th'"
        );

        // With ITN disabled and bullets enabled, spoken compound date ordinals stay out of lists.
        let itn_off = PostProcessingConfiguration {
            remove_fillers_enabled: false,
            remove_false_starts_enabled: false,
            itn_enabled: false,
            auto_punctuation_enabled: true,
            bullet_points_enabled: true,
            ..Default::default()
        };
        assert_eq!(
            PostProcessor::run(
                "From January twenty fourth to February twenty eighth we ship",
                &itn_off,
                &[],
                None,
                &[],
                None,
            )
            .text,
            "From January twenty fourth to February twenty eighth we ship."
        );
        assert_eq!(
            PostProcessor::run(
                "From January twenty-fourth to February the twenty-eighth we ship",
                &itn_off,
                &[],
                None,
                &[],
                None,
            )
            .text,
            "From January twenty-fourth to February the twenty-eighth we ship."
        );
    }
}
