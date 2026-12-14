//! Hard rejection guard preventing AI dictation cleanup from swapping currencies,
//! inventing currency symbols on bare numbers, or altering monetary magnitudes/values.
//!
//! Direct port of macOS `CleanupFactGuard+Currency.swift`, paired `introducesNumber`
//! logic in `CleanupFactGuard.swift`, and self-correction helpers in
//! `CloudProcessingSupport.swift`.

use std::collections::{HashMap, HashSet};
use std::ops::Range;
use std::sync::LazyLock;

use regex::{Match, Regex};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
pub enum CurrencyUnit {
    Usd,
    Eur,
    Gbp,
    Chf,
    Cad,
    Aud,
    Nzd,
    Hkd,
    Sgd,
    Jpy,
    Cny,
    YenOrYuan,
    Inr,
    Krw,
    Pln,
    Sek,
    Nok,
    Dkk,
    NokOrDkk,
    Czk,
    Brl,
    Mxn,
    Zar,
    Aed,
    Sar,
    Ils,
    TryLira,
    Rub,
    Uah,
    Thb,
    Php,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
enum CurrencyKind {
    Unit(CurrencyUnit),
    CentSubunit,
    PennySubunit,
}

impl CurrencyKind {
    fn is_cent_currency(unit: CurrencyUnit) -> bool {
        matches!(
            unit,
            CurrencyUnit::Usd
                | CurrencyUnit::Eur
                | CurrencyUnit::Cad
                | CurrencyUnit::Aud
                | CurrencyUnit::Nzd
                | CurrencyUnit::Hkd
                | CurrencyUnit::Sgd
                | CurrencyUnit::Zar
        )
    }

    fn is_unit_compatible(self, result_unit: CurrencyUnit) -> bool {
        match self {
            Self::Unit(orig_unit) => {
                if orig_unit == result_unit {
                    return true;
                }
                if (orig_unit == CurrencyUnit::Jpy || orig_unit == CurrencyUnit::Cny)
                    && result_unit == CurrencyUnit::YenOrYuan
                {
                    return true;
                }
                if orig_unit == CurrencyUnit::YenOrYuan
                    && (result_unit == CurrencyUnit::Jpy || result_unit == CurrencyUnit::Cny)
                {
                    return true;
                }
                if (orig_unit == CurrencyUnit::Nok || orig_unit == CurrencyUnit::Dkk)
                    && result_unit == CurrencyUnit::NokOrDkk
                {
                    return true;
                }
                if orig_unit == CurrencyUnit::NokOrDkk
                    && (result_unit == CurrencyUnit::Nok || result_unit == CurrencyUnit::Dkk)
                {
                    return true;
                }
                false
            }
            Self::CentSubunit => Self::is_cent_currency(result_unit),
            Self::PennySubunit => {
                result_unit == CurrencyUnit::Gbp || result_unit == CurrencyUnit::Usd
            }
        }
    }

    fn is_compatible(self, result_kind: CurrencyKind) -> bool {
        if self == result_kind {
            return true;
        }
        match (self, result_kind) {
            (_, Self::Unit(res_unit)) => self.is_unit_compatible(res_unit),
            (Self::Unit(orig_unit), Self::CentSubunit) => Self::is_cent_currency(orig_unit),
            (Self::Unit(orig_unit), Self::PennySubunit) => {
                orig_unit == CurrencyUnit::Gbp || orig_unit == CurrencyUnit::Usd
            }
            _ => false,
        }
    }
}

/// Exact base-10 fixed-scale value (`mantissa * 10^(-scale)`) matching Foundation `Decimal`
/// equality/comparison semantics for currency drift detection.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct DecimalValue {
    mantissa: i128,
    scale: u32,
}

impl DecimalValue {
    const ZERO: Self = Self {
        mantissa: 0,
        scale: 0,
    };
    const ONE: Self = Self {
        mantissa: 1,
        scale: 0,
    };

    fn new(mantissa: i128, scale: u32) -> Self {
        Self::normalize(mantissa, scale)
    }

    fn normalize(mut mantissa: i128, mut scale: u32) -> Self {
        if mantissa == 0 {
            return Self::ZERO;
        }
        while scale > 0 && mantissa % 10 == 0 {
            mantissa /= 10;
            scale -= 1;
        }
        Self { mantissa, scale }
    }

    fn from_str(raw: &str) -> Option<Self> {
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            return None;
        }
        let (neg, rest) = if let Some(r) = trimmed.strip_prefix('-') {
            (true, r)
        } else if let Some(r) = trimmed.strip_prefix('+') {
            (false, r)
        } else {
            (false, trimmed)
        };
        let (int_part, frac_part) = match rest.split_once('.') {
            Some((a, b)) => (a, b),
            None => (rest, ""),
        };
        if int_part.is_empty() && frac_part.is_empty() {
            return None;
        }
        if !int_part.chars().all(|c| c.is_ascii_digit())
            || !frac_part.chars().all(|c| c.is_ascii_digit())
        {
            return None;
        }
        // Trim trailing zeros in fractional part so long decimal literals don't overflow unnecessarily.
        let frac_trimmed = frac_part.trim_end_matches('0');
        let scale = u32::try_from(frac_trimmed.len()).ok()?;
        let mut mag: i128 = 0;
        for b in int_part.bytes().chain(frac_trimmed.bytes()) {
            mag = mag.checked_mul(10)?.checked_add((b - b'0') as i128)?;
        }
        let mantissa = if neg { mag.checked_neg()? } else { mag };
        Some(Self::normalize(mantissa, scale))
    }

    fn from_i64(v: i64) -> Self {
        Self::normalize(v as i128, 0)
    }

    fn neg(self) -> Option<Self> {
        self.mantissa
            .checked_neg()
            .map(|m| Self::normalize(m, self.scale))
    }

    fn abs(self) -> Option<Self> {
        self.mantissa
            .checked_abs()
            .map(|m| Self::normalize(m, self.scale))
    }

    fn mul_i64(self, rhs: i64) -> Option<Self> {
        self.mantissa
            .checked_mul(rhs as i128)
            .map(|m| Self::normalize(m, self.scale))
    }

    fn mul_hundredth(self) -> Option<Self> {
        if self.mantissa == 0 {
            return Some(Self::ZERO);
        }
        let new_scale = self.scale.checked_add(2)?;
        Some(Self::normalize(self.mantissa, new_scale))
    }

    fn align(self, rhs: Self) -> Option<(i128, i128, u32)> {
        let target_scale = self.scale.max(rhs.scale);
        let a_pow = 10_i128.checked_pow(target_scale - self.scale)?;
        let b_pow = 10_i128.checked_pow(target_scale - rhs.scale)?;
        let a = self.mantissa.checked_mul(a_pow)?;
        let b = rhs.mantissa.checked_mul(b_pow)?;
        Some((a, b, target_scale))
    }

    fn checked_add(self, rhs: Self) -> Option<Self> {
        let (a, b, scale) = self.align(rhs)?;
        a.checked_add(b).map(|m| Self::normalize(m, scale))
    }

    fn checked_sub(self, rhs: Self) -> Option<Self> {
        let (a, b, scale) = self.align(rhs)?;
        a.checked_sub(b).map(|m| Self::normalize(m, scale))
    }

    fn is_zero(self) -> bool {
        self.mantissa == 0
    }

    fn is_negative(self) -> bool {
        self.mantissa < 0
    }

    fn cmp_val(self, rhs: Self) -> Option<std::cmp::Ordering> {
        let (a, b, _) = self.align(rhs)?;
        Some(a.cmp(&b))
    }

    fn lt(self, rhs: Self) -> bool {
        self.cmp_val(rhs) == Some(std::cmp::Ordering::Less)
    }

    fn is_strictly_between_zero_and_one(self) -> bool {
        self.mantissa > 0 && self.lt(Self::ONE)
    }

    fn is_abs_lt_one(self) -> bool {
        self.abs().is_some_and(|a| a.lt(Self::ONE))
    }
}

#[derive(Debug, Clone)]
struct CurrencyMention {
    kind: CurrencyKind,
    value: Option<DecimalValue>,
    raw_number: Option<String>,
    has_quantity: bool,
    is_singular_article: bool,
    is_strict: bool,
    is_range_secondary: bool,
    range: Range<usize>,
    mask_range: Range<usize>,
}

/// Checks whether AI cleanup output may be accepted by validating currency and numeric fidelity.
pub fn accept_cleanup_output(original: &str, cleaned: &str) -> Result<(), &'static str> {
    if let Some(reason) = number_or_currency_rejection_reason(original, cleaned) {
        return Err(reason);
    }
    Ok(())
}

/// Returns a rejection reason (`"currency-changed"` or `"number-changed"`) if `result`
/// swaps currencies, invents currency symbols on bare numbers, or alters numeric values.
pub fn number_or_currency_rejection_reason(original: &str, result: &str) -> Option<&'static str> {
    let effective_original = monetary_effective_original(original, result);
    let allow_duplicate_drops =
        !has_self_correction_cue(original) && is_cueless_restart_cleanup(&effective_original, result);

    let evaluation = evaluate_monetary_drift(&effective_original, result, allow_duplicate_drops);
    if let Some(rejection) = evaluation.rejection_reason {
        return Some(rejection);
    }

    if evaluation.orig_mask_ranges.is_empty() && evaluation.res_mask_ranges.is_empty() {
        return introduces_number(&effective_original, result).then_some("number-changed");
    }

    let original_had_digits = effective_original.chars().any(|c| c.is_ascii_digit());
    let masked_original = mask_ranges(&evaluation.orig_mask_ranges, &effective_original);
    let masked_result = mask_ranges(&evaluation.res_mask_ranges, result);
    // If masking matched monetary spans removed the last source digit (e.g.
    // "Shipping is $50 for two boxes" -> "$50 for 20 boxes"), do not let
    // introduces_number's spelled-number bypass waive newly introduced digits.
    if original_had_digits
        && !masked_original.chars().any(|c| c.is_ascii_digit())
        && masked_result.chars().any(|c| c.is_ascii_digit())
    {
        return Some("number-changed");
    }
    introduces_number(&masked_original, &masked_result).then_some("number-changed")
}

/// Rejects cleanup output that swaps currencies, stamps currency symbols onto bare numbers,
/// moves currencies across payees, alters values/magnitudes/signs, or drops an explicit currency.
pub fn changes_currency(original: &str, result: &str) -> bool {
    let effective_original = monetary_effective_original(original, result);
    let allow_duplicate_drops =
        !has_self_correction_cue(original) && is_cueless_restart_cleanup(&effective_original, result);

    evaluate_monetary_drift(&effective_original, result, allow_duplicate_drops)
        .rejection_reason
        .is_some()
}

/// Scopes self-correction clause stripping per sentence so an abandoned monetary clause
/// ("50 euros, no wait, 60 dollars") is discarded while non-monetary corrections in the same
/// sentence ("Pay €500 on Monday, no wait, Tuesday") keep the €500 mention intact.
fn monetary_effective_original(original: &str, result: &str) -> String {
    if !has_self_correction_cue(original) || has_self_correction_cue(result) {
        return original.to_string();
    }
    let sentences = semantic_sentences(original);
    if sentences.is_empty() {
        return original.to_string();
    }
    let mut kept = Vec::new();
    for sentence in sentences {
        if !has_self_correction_cue(sentence) {
            kept.push(sentence.to_string());
            continue;
        }
        let tail = intended_sentences(sentence, result).join(" ");
        if tail.is_empty() {
            kept.push(sentence.to_string());
            continue;
        }
        let tail_mentions = extract_currency_mentions(&tail, result);
        let sentence_mentions = extract_currency_mentions(sentence, result);
        if tail_mentions.is_empty() && !sentence_mentions.is_empty() {
            kept.push(sentence.to_string());
        } else {
            kept.push(tail);
        }
    }
    let joined = kept.join(" ");
    if joined.is_empty() {
        original.to_string()
    } else {
        joined
    }
}

struct MonetaryEvaluation {
    rejection_reason: Option<&'static str>,
    orig_mask_ranges: Vec<Range<usize>>,
    res_mask_ranges: Vec<Range<usize>>,
}

fn evaluate_monetary_drift(
    original: &str,
    result: &str,
    allow_duplicate_drops: bool,
) -> MonetaryEvaluation {
    let orig_mentions = extract_currency_mentions(original, result);
    let res_mentions = extract_currency_mentions(result, original);
    if orig_mentions.is_empty() && res_mentions.is_empty() {
        return MonetaryEvaluation {
            rejection_reason: None,
            orig_mask_ranges: Vec::new(),
            res_mask_ranges: Vec::new(),
        };
    }

    let mut matched_orig_indices = Vec::new();
    let mut matched_res_indices = Vec::new();
    let mut orig_cursor = 0usize;

    // Match in strictly monotonic document order so currencies cannot move across clauses/payees.
    for (res_idx, res) in res_mentions.iter().enumerate() {
        if let Some(match_idx) = find_monotonic_match(res, &orig_mentions, orig_cursor) {
            matched_orig_indices.push(match_idx);
            matched_res_indices.push(res_idx);
            orig_cursor = match_idx + 1;
            continue;
        }
        let reason =
            classify_unmatched_result(res, &orig_mentions, &res_mentions, orig_cursor);
        return MonetaryEvaluation {
            rejection_reason: Some(reason),
            orig_mask_ranges: Vec::new(),
            res_mask_ranges: Vec::new(),
        };
    }

    let matched_orig_set: HashSet<usize> = matched_orig_indices.iter().copied().collect();
    for (index, orig) in orig_mentions.iter().enumerate() {
        if matched_orig_set.contains(&index) {
            continue;
        }
        if !orig.is_strict || orig.is_range_secondary {
            continue;
        }
        if allow_duplicate_drops
            && matched_orig_indices.iter().any(|&mi| {
                orig_mentions[mi].kind == orig.kind && orig_mentions[mi].value == orig.value
            })
        {
            continue;
        }
        return MonetaryEvaluation {
            rejection_reason: Some("currency-changed"),
            orig_mask_ranges: Vec::new(),
            res_mask_ranges: Vec::new(),
        };
    }

    // Mask matched monetary spans whose numeric token representation changed
    // so unchanged bare/currency digit spans stay visible to `introduces_number`.
    let mut orig_masks = Vec::new();
    let mut res_masks = Vec::new();
    for (&o_idx, &r_idx) in matched_orig_indices.iter().zip(matched_res_indices.iter()) {
        let orig = &orig_mentions[o_idx];
        let res = &res_mentions[r_idx];
        if !(orig.has_quantity && res.has_quantity) {
            continue;
        }
        if orig.is_range_secondary
            || res.is_range_secondary
            || orig.raw_number.is_none()
            || res.raw_number.is_none()
            || orig.raw_number != res.raw_number
        {
            orig_masks.push(orig.mask_range.clone());
            res_masks.push(res.mask_range.clone());
        }
    }

    MonetaryEvaluation {
        rejection_reason: None,
        orig_mask_ranges: orig_masks,
        res_mask_ranges: res_masks,
    }
}

fn find_monotonic_match(
    res: &CurrencyMention,
    originals: &[CurrencyMention],
    start: usize,
) -> Option<usize> {
    if start >= originals.len() {
        return None;
    }
    for (idx, orig) in originals.iter().enumerate().skip(start) {
        if !orig.kind.is_compatible(res.kind) {
            continue;
        }
        if values_match(orig, res) {
            return Some(idx);
        }
    }
    None
}

fn values_match(orig: &CurrencyMention, res: &CurrencyMention) -> bool {
    if let Some(res_val) = res.value {
        return orig.value.is_some_and(|orig_val| orig_val == res_val);
    }
    if res.has_quantity {
        return orig.has_quantity && orig.value.is_none();
    }
    !orig.has_quantity || orig.value.is_none()
}

fn classify_unmatched_result(
    res: &CurrencyMention,
    all_originals: &[CurrencyMention],
    all_results: &[CurrencyMention],
    start: usize,
) -> &'static str {
    let Some(res_val) = res.value else {
        return "currency-changed";
    };
    if start >= all_originals.len() {
        return "currency-changed";
    }
    if all_originals
        .iter()
        .any(|o| o.value == Some(res_val) && !o.kind.is_compatible(res.kind))
    {
        return "currency-changed";
    }
    let orig_compat_count = all_originals
        .iter()
        .filter(|o| o.kind.is_compatible(res.kind))
        .count();
    let res_compat_count = all_results
        .iter()
        .filter(|r| res.kind.is_compatible(r.kind))
        .count();
    if res_compat_count > orig_compat_count {
        return "currency-changed";
    }
    let same_currency_different_value = all_originals[start..].iter().any(|orig| {
        if orig.is_singular_article {
            return false;
        }
        let Some(orig_val) = orig.value else {
            return false;
        };
        if orig_val == res_val {
            return false;
        }
        if matches!(orig.kind, CurrencyKind::Unit(_)) && matches!(res.kind, CurrencyKind::Unit(_)) {
            return orig.kind.is_compatible(res.kind);
        }
        if (orig.kind == CurrencyKind::CentSubunit || orig.kind == CurrencyKind::PennySubunit)
            && matches!(res.kind, CurrencyKind::Unit(u) if orig.kind.is_unit_compatible(u))
            && res_val.is_strictly_between_zero_and_one()
        {
            return true;
        }
        false
    });
    if same_currency_different_value {
        "number-changed"
    } else {
        "currency-changed"
    }
}

fn mask_ranges(ranges: &[Range<usize>], text: &str) -> String {
    if ranges.is_empty() {
        return text.to_string();
    }
    let mut sorted: Vec<Range<usize>> = ranges
        .iter()
        .filter(|r| r.start < r.end && r.end <= text.len() && text.is_char_boundary(r.start) && text.is_char_boundary(r.end))
        .cloned()
        .collect();
    sorted.sort_by(|a, b| b.start.cmp(&a.start).then_with(|| b.end.cmp(&a.end)));

    let mut out = text.to_string();
    let mut prev_start = text.len() + 1;
    for r in sorted {
        let clamped_end = r.end.min(prev_start);
        if r.start < clamped_end {
            // Use U+FFFC so masked span characters neither count as digits/letters nor create
            // fake whitespace before an adjacent hyphen in range expressions like `10-20`.
            let masked = "\u{FFFC}".repeat(out[r.start..clamped_end].chars().count());
            out.replace_range(r.start..clamped_end, &masked);
            prev_start = r.start;
        }
    }
    out
}

// ---------------------------------------------------------------------------
// Boundary helpers & Regex patterns (no lookarounds supported in Rust `regex`)
// ---------------------------------------------------------------------------

fn prev_char(text: &str, byte_pos: usize) -> Option<char> {
    text.get(..byte_pos)?.chars().next_back()
}

fn next_char(text: &str, byte_pos: usize) -> Option<char> {
    text.get(byte_pos..)?.chars().next()
}

fn is_currency_or_word_char(c: char) -> bool {
    c.is_alphabetic()
        || c.is_numeric()
        || matches!(
            c,
            '$' | '€' | '£' | '¥' | '￥' | '₹' | '₩' | '₪' | '₺' | '₽' | '₴' | '฿' | '₱'
        )
}

fn is_word_char(c: char) -> bool {
    c.is_alphabetic() || c.is_numeric()
}

fn is_valid_suffix_currency_end(text: &str, m_end: usize, matched_token: &str) -> bool {
    if matched_token == "$" {
        next_char(text, m_end).is_none_or(|c| !(c.is_alphabetic() || c.is_numeric() || c == '$'))
    } else {
        true
    }
}

fn overlaps_range(consumed: &[Range<usize>], r: &Range<usize>) -> bool {
    consumed.iter().any(|c| c.start < r.end && r.start < c.end)
}

fn next_char_boundary(text: &str, byte_pos: usize) -> usize {
    if byte_pos >= text.len() {
        return text.len();
    }
    byte_pos
        + text[byte_pos..]
            .chars()
            .next()
            .map_or(1, char::len_utf8)
}

const NUMBER_CORE_PATTERN: &str =
    r"(?:[0-9]{1,3}(?:[,.\s\u{00A0}][0-9]{3})+(?:[.,][0-9]+)?|[0-9]+(?:[.,][0-9]+)?|\.[0-9]+)";
const MAGNITUDE_GROUP_PATTERN: &str = r"((?:[kKmMbB]\b|(?i:bn|mm|mn)\b|[ \u{00A0}]+(?i:thousand|million|billion|trillion|hundred|grand|tausend|millionen|milliarden?)\b)?)";
const ISO_CODE_ALTERNATION: &str = "USD|EUR|GBP|CHF|CAD|AUD|NZD|HKD|SGD|JPY|CNY|RMB|INR|KRW|PLN|SEK|NOK|DKK|CZK|BRL|MXN|ZAR|AED|SAR|ILS|TRY|RUB|UAH|THB|PHP";
const STANDALONE_ISO_ALTERNATION: &str =
    "USD|EUR|GBP|CHF|AUD|NZD|HKD|JPY|CNY|RMB|INR|KRW|PLN|SEK|NOK|DKK|CZK|BRL|MXN|AED|ILS|RUB|UAH|THB";

static WORD_CURRENCY_ALTERNATION: LazyLock<String> = LazyLock::new(|| {
    let mut keys: Vec<&'static str> = WORD_CURRENCY_TOKENS.keys().copied().collect();
    keys.sort_by(|a, b| b.chars().count().cmp(&a.chars().count()).then_with(|| a.cmp(b)));
    keys.into_iter()
        .map(|k| regex::escape(k).replace(' ', r"[-\s]+"))
        .collect::<Vec<_>>()
        .join("|")
});

static SUFFIX_CURRENCY_TOKEN_PATTERN: LazyLock<String> = LazyLock::new(|| {
    format!(
        r"(?:\$|€|£|¥|￥|₹|₩|₪|₺|₽|₴|฿|₱|zł\b|Kč\b|(?:{ISO_CODE_ALTERNATION})\b|(?i:(?:{}))\b)",
        *WORD_CURRENCY_ALTERNATION
    )
});

static PREFIX_SYMBOL_AMOUNT_REGEX: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(&format!(
        r"([\-−])?(US\$|CA\$|AU\$|NZ\$|HK\$|SG\$|MX\$|JP¥|CN¥|C\$|A\$|S\$|R\$|\$|€|£|¥|￥|₹|₩|₪|₺|₽|₴|฿|₱)[ \u{{00A0}}]?([\-−])?({NUMBER_CORE_PATTERN}){MAGNITUDE_GROUP_PATTERN}"
    ))
    .expect("valid prefix_symbol regex")
});

static PREFIX_ISO_AMOUNT_REGEX: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(&format!(
        r"([\-−])?({ISO_CODE_ALTERNATION})[ \u{{00A0}}]+([\-−])?({NUMBER_CORE_PATTERN}){MAGNITUDE_GROUP_PATTERN}"
    ))
    .expect("valid prefix_iso regex")
});

static SUFFIX_AMOUNT_REGEX: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(&format!(
        r"([\-−])?({NUMBER_CORE_PATTERN}){MAGNITUDE_GROUP_PATTERN}[ \u{{00A0}}-]*({})",
        *SUFFIX_CURRENCY_TOKEN_PATTERN
    ))
    .expect("valid suffix_amount regex")
});

static TRAILING_QUALIFIER_REGEX: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(&format!(
        r"^[ \u{{00A0}}]+({})",
        *SUFFIX_CURRENCY_TOKEN_PATTERN
    ))
    .expect("valid trailing_qualifier regex")
});

static RANGE_FORWARD_NUMBER_REGEX: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(&format!(
        r"^[ \u{{00A0}}]*(?:to|or|-|–|—)[ \u{{00A0}}]*([\-−])?({NUMBER_CORE_PATTERN}){MAGNITUDE_GROUP_PATTERN}"
    ))
    .expect("valid range_forward regex")
});

static RANGE_BACKWARD_EXPLICIT_REGEX: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(&format!(
        r"([\-−])?({NUMBER_CORE_PATTERN}){MAGNITUDE_GROUP_PATTERN}(?:[ \u{{00A0}}]*(?:to|or|and|-|–|—|/)[ \u{{00A0}}]*|,[ \u{{00A0}}]*(?:or|and)[ \u{{00A0}}]*)$"
    ))
    .expect("valid range_backward_explicit regex")
});

static RANGE_BACKWARD_COMMA_REGEX: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(&format!(
        r"([\-−])?({NUMBER_CORE_PATTERN}){MAGNITUDE_GROUP_PATTERN},[ \u{{00A0}}]*$"
    ))
    .expect("valid range_backward_comma regex")
});

static STANDALONE_CURRENCY_REGEX: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(&format!(
        r"(€|£|¥|￥|₹|₩|₪|₺|₽|₴|฿|₱|zł\b|Kč\b|(?:{STANDALONE_ISO_ALTERNATION})\b|(?i:(?:{}))\b)",
        *WORD_CURRENCY_ALTERNATION
    ))
    .expect("valid standalone_currency regex")
});

static LB_UNIT_REGEX: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"(?i)\b(?:lbs?|kilograms?|kilos?|kg|oz|ounces?|grams?)\b")
        .expect("valid lb_unit regex")
});

static SPELLED_TOKEN_REGEX: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"[\p{L}\p{N}']+").expect("valid spelled_token regex"));

static MINUS_WORD_BEFORE_REGEX: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"(?i)\b(?:minus|negative)[ \u{00A0}]+$").expect("valid minus_word regex")
});

// ---------------------------------------------------------------------------
// Extraction
// ---------------------------------------------------------------------------

fn find_captures_loop<'t>(
    re: &Regex,
    text: &'t str,
    prev_excluded: fn(char) -> bool,
) -> Vec<regex::Captures<'t>> {
    let mut out = Vec::new();
    let mut pos = 0usize;
    while pos < text.len() {
        let Some(caps) = re.captures_at(text, pos) else {
            break;
        };
        let full = caps.get(0).unwrap();
        if prev_char(text, full.start()).is_some_and(prev_excluded) {
            pos = next_char_boundary(text, full.start());
            continue;
        }
        pos = full.end().max(next_char_boundary(text, full.start()));
        out.push(caps);
    }
    out
}

fn first_match_at_end_with_boundary<'t>(
    re: &Regex,
    slice: &'t str,
    prev_excluded: fn(char) -> bool,
) -> Option<regex::Captures<'t>> {
    let mut pos = 0usize;
    while pos < slice.len() {
        let caps = re.captures_at(slice, pos)?;
        let full = caps.get(0)?;
        if prev_char(slice, full.start()).is_some_and(prev_excluded) {
            pos = next_char_boundary(slice, full.start());
            continue;
        }
        if full.end() == slice.len() {
            return Some(caps);
        }
        pos = next_char_boundary(slice, full.start());
    }
    None
}

fn extract_currency_mentions(text: &str, counterpart: &str) -> Vec<CurrencyMention> {
    let mut consumed: Vec<Range<usize>> = Vec::new();
    let mut mentions: Vec<CurrencyMention> = Vec::new();

    // 1. Prefix symbol amounts ("-$500", "$5 million", "€4,000", "CA$50", "$50 CAD").
    for caps in find_captures_loop(&PREFIX_SYMBOL_AMOUNT_REGEX, text, is_currency_or_word_char) {
        let full = caps.get(0).unwrap();
        let mut full_range = full.range();
        if overlaps_range(&consumed, &full_range) {
            continue;
        }
        let raw_symbol = caps.get(2).unwrap().as_str();
        let Some(mut unit) = PREFIX_SYMBOL_UNITS.get(raw_symbol).copied() else {
            continue;
        };
        let is_negative = is_negative_match(caps.get(1), caps.get(3), full.start(), text);
        let raw_number = caps.get(4).unwrap().as_str();
        let raw_mag = caps.get(5).map_or("", |m| m.as_str());

        if full_range.end < text.len() {
            let tail = &text[full_range.end..];
            if let Some(q_caps) = TRAILING_QUALIFIER_REGEX.captures(tail) {
                let q_full = q_caps.get(0).unwrap();
                let q_tok = q_caps.get(1).unwrap().as_str();
                if is_valid_suffix_currency_end(tail, q_full.end(), q_tok) {
                    if let Some(qualified) = resolve_trailing_qualifier(raw_symbol, unit, q_tok) {
                        unit = qualified;
                        full_range.end += q_full.end();
                    }
                }
            }
        }

        let scaled = parse_decimal_amount(raw_number, raw_mag, is_negative);
        consumed.push(full_range.clone());
        mentions.push(CurrencyMention {
            kind: CurrencyKind::Unit(unit),
            value: scaled,
            raw_number: Some(raw_number.to_string()),
            has_quantity: true,
            is_singular_article: false,
            is_strict: true,
            is_range_secondary: false,
            range: full_range.clone(),
            mask_range: full_range.clone(),
        });
        append_forward_range_numbers(
            full_range.end,
            unit,
            text,
            &mut consumed,
            &mut mentions,
        );
    }

    // 2. Prefix ISO amounts ("EUR 190,000", "CHF 500", "CAD 12,000").
    for caps in find_captures_loop(&PREFIX_ISO_AMOUNT_REGEX, text, is_word_char) {
        let full = caps.get(0).unwrap();
        let full_range = full.range();
        if overlaps_range(&consumed, &full_range) {
            continue;
        }
        let raw_iso = caps.get(2).unwrap().as_str();
        let raw_number = caps.get(4).unwrap().as_str();
        if is_ambiguous_tech_version(raw_iso, raw_number, &full_range, text, counterpart) {
            continue;
        }
        let Some((CurrencyKind::Unit(unit), is_strict)) = parse_currency_token(raw_iso) else {
            continue;
        };
        let is_negative = is_negative_match(caps.get(1), caps.get(3), full.start(), text);
        let raw_mag = caps.get(5).map_or("", |m| m.as_str());
        let scaled = parse_decimal_amount(raw_number, raw_mag, is_negative);
        consumed.push(full_range.clone());
        mentions.push(CurrencyMention {
            kind: CurrencyKind::Unit(unit),
            value: scaled,
            raw_number: Some(raw_number.to_string()),
            has_quantity: true,
            is_singular_article: false,
            is_strict,
            is_range_secondary: false,
            range: full_range.clone(),
            mask_range: full_range.clone(),
        });
        append_forward_range_numbers(
            full_range.end,
            unit,
            text,
            &mut consumed,
            &mut mentions,
        );
    }

    // 3. Suffix amounts ("190,000 euro", "50-dollar", "50$", "50 cents", "10 to 20 dollars").
    {
        let mut pos = 0usize;
        while pos < text.len() {
            let Some(caps) = SUFFIX_AMOUNT_REGEX.captures_at(text, pos) else {
                break;
            };
            let full = caps.get(0).unwrap();
            let raw_currency = caps.get(4).unwrap().as_str();
            if prev_char(text, full.start()).is_some_and(is_currency_or_word_char)
                || !is_valid_suffix_currency_end(text, full.end(), raw_currency)
            {
                pos = next_char_boundary(text, full.start());
                continue;
            }
            pos = full.end().max(next_char_boundary(text, full.start()));
            let full_range = full.range();
            if overlaps_range(&consumed, &full_range) {
                continue;
            }
            let raw_number = caps.get(2).unwrap().as_str();
            let raw_mag = caps.get(3).map_or("", |m| m.as_str());
            let Some((kind, base_strict)) = parse_currency_token(raw_currency) else {
                continue;
            };

            let mut is_strict = base_strict;
            if is_pound_weight_word(raw_currency) {
                let pound_class = classify_pound_context(&full_range, text, counterpart);
                if pound_class == PoundClassification::Weight {
                    continue;
                }
                is_strict = pound_class == PoundClassification::StrictCurrency;
            }

            let is_negative = is_negative_match(caps.get(1), None, full.start(), text);
            let base_val = parse_decimal_amount(raw_number, raw_mag, is_negative);
            let scaled = apply_subunit_scale(base_val, kind);
            consumed.push(full_range.clone());
            mentions.push(CurrencyMention {
                kind,
                value: scaled,
                raw_number: Some(raw_number.to_string()),
                has_quantity: true,
                is_singular_article: false,
                is_strict,
                is_range_secondary: false,
                range: full_range.clone(),
                mask_range: full_range.clone(),
            });

            append_backward_range_numbers(
                full_range.start,
                kind,
                is_strict,
                text,
                &mut consumed,
                &mut mentions,
            );
        }
    }

    // 4. Spelled-number and standalone currency words ("fifteen dollars", "fifty kronor", "two cents", "Euro").
    let mut last_standalone: Option<(CurrencyKind, usize)> = None;
    for caps in find_captures_loop(&STANDALONE_CURRENCY_REGEX, text, is_word_char) {
        let full = caps.get(0).unwrap();
        let full_range = full.range();
        if overlaps_range(&consumed, &full_range) {
            continue;
        }
        let raw_token = caps.get(1).unwrap().as_str();
        let Some((kind, base_strict)) = parse_currency_token(raw_token) else {
            continue;
        };
        if is_pound_weight_word(raw_token) {
            let pound_class = classify_pound_context(&full_range, text, counterpart);
            if pound_class == PoundClassification::Weight {
                continue;
            }
        }
        let spelled = extract_spelled_number_before(full_range.start, text);
        if !spelled.has_quantity && NUMBER_REQUIRED_WORDS.contains(&raw_token.to_lowercase().as_str()) {
            continue;
        }

        let is_strict = if is_pound_weight_word(raw_token) {
            classify_pound_context(&full_range, text, counterpart)
                == PoundClassification::StrictCurrency
        } else {
            base_strict
        };

        if !spelled.has_quantity {
            if let Some((prev_kind, prev_end)) = last_standalone {
                if prev_kind == kind && full_range.start >= prev_end {
                    let gap = &text[prev_end..full_range.start];
                    if gap.chars().all(|c| c.is_whitespace() || c == ',') {
                        consumed.push(full_range.clone());
                        last_standalone = Some((kind, full_range.end));
                        continue;
                    }
                }
            }
        }

        consumed.push(full_range.clone());
        if spelled.values.len() > 1 {
            let total_span = spelled.span_start..full_range.end;
            let count = spelled.values.len();
            for (offset, val) in spelled.values.into_iter().enumerate() {
                let scaled = apply_subunit_scale(Some(val), kind);
                mentions.push(CurrencyMention {
                    kind,
                    value: scaled,
                    raw_number: None,
                    has_quantity: true,
                    is_singular_article: false,
                    is_strict,
                    is_range_secondary: offset + 1 < count,
                    range: (spelled.span_start + offset)..(spelled.span_start + offset + 1),
                    mask_range: total_span.clone(),
                });
            }
        } else {
            let val = spelled
                .values
                .first()
                .copied()
                .and_then(|v| apply_subunit_scale(Some(v), kind));
            let mask_span = if spelled.has_quantity {
                spelled.span_start..full_range.end
            } else {
                full_range.clone()
            };
            mentions.push(CurrencyMention {
                kind,
                value: val,
                raw_number: None,
                has_quantity: spelled.has_quantity,
                is_singular_article: spelled.is_singular_article,
                is_strict,
                is_range_secondary: false,
                range: full_range.clone(),
                mask_range: mask_span,
            });
        }
        last_standalone = if spelled.has_quantity {
            None
        } else {
            Some((kind, full_range.end))
        };
    }

    mentions.sort_by_key(|m| m.range.start);
    merge_adjacent_subunit_mentions(mentions, text)
}

fn merge_adjacent_subunit_mentions(
    mentions: Vec<CurrencyMention>,
    text: &str,
) -> Vec<CurrencyMention> {
    if mentions.len() < 2 {
        return mentions;
    }
    let mut merged = Vec::with_capacity(mentions.len());
    let mut idx = 0usize;
    while idx < mentions.len() {
        let current = &mentions[idx];
        if idx + 1 < mentions.len() {
            let next = &mentions[idx + 1];
            if let CurrencyKind::Unit(unit) = current.kind {
                if (next.kind == CurrencyKind::CentSubunit
                    || next.kind == CurrencyKind::PennySubunit)
                    && next.kind.is_unit_compatible(unit)
                {
                    if let (Some(cur_val), Some(next_val)) = (current.value, next.value) {
                        if next_val.is_abs_lt_one() && current.mask_range.end <= next.mask_range.start {
                            let gap = text[current.mask_range.end..next.mask_range.start]
                                .trim()
                                .to_lowercase();
                            if matches!(gap.as_str(), "" | "and" | "," | ", and" | "und") {
                                if let Some(abs_next) = next_val.abs() {
                                    let combined = if cur_val.is_negative() {
                                        cur_val.checked_sub(abs_next)
                                    } else {
                                        cur_val.checked_add(abs_next)
                                    };
                                    merged.push(CurrencyMention {
                                        kind: current.kind,
                                        value: combined,
                                        raw_number: None,
                                        has_quantity: true,
                                        is_singular_article: false,
                                        is_strict: current.is_strict,
                                        is_range_secondary: current.is_range_secondary,
                                        range: current.range.clone(),
                                        mask_range: current.mask_range.start..next.mask_range.end,
                                    });
                                    idx += 2;
                                    continue;
                                }
                            }
                        }
                    }
                }
            }
        }
        merged.push(current.clone());
        idx += 1;
    }
    merged
}

fn append_forward_range_numbers(
    start_pos: usize,
    unit: CurrencyUnit,
    text: &str,
    consumed: &mut Vec<Range<usize>>,
    mentions: &mut Vec<CurrencyMention>,
) {
    if start_pos >= text.len() {
        return;
    }
    let tail = &text[start_pos..];
    let Some(next_caps) = RANGE_FORWARD_NUMBER_REGEX.captures(tail) else {
        return;
    };
    let next_full = next_caps.get(0).unwrap();
    if next_full.end() < tail.len() {
        let after_tail = &tail[next_full.end()..];
        if after_tail.starts_with('%') {
            return;
        }
        if let Some(q_caps) = TRAILING_QUALIFIER_REGEX.captures(after_tail) {
            let q_full = q_caps.get(0).unwrap();
            let q_tok = q_caps.get(1).unwrap().as_str();
            if is_valid_suffix_currency_end(after_tail, q_full.end(), q_tok) {
                return;
            }
        }
    }

    let full_in_orig = (start_pos + next_full.start())..(start_pos + next_full.end());
    let num_cap = next_caps.get(2).unwrap();
    let num_in_orig = (start_pos + num_cap.start())..(start_pos + num_cap.end());
    if overlaps_range(consumed, &num_in_orig) {
        return;
    }

    let is_neg = next_caps.get(1).is_some();
    let raw_num = num_cap.as_str();
    let raw_mag = next_caps.get(3).map_or("", |m| m.as_str());
    consumed.push(num_in_orig.clone());
    mentions.push(CurrencyMention {
        kind: CurrencyKind::Unit(unit),
        value: parse_decimal_amount(raw_num, raw_mag, is_neg),
        raw_number: Some(raw_num.to_string()),
        has_quantity: true,
        is_singular_article: false,
        is_strict: true,
        is_range_secondary: true,
        range: num_in_orig,
        mask_range: full_in_orig,
    });
}

fn append_backward_range_numbers(
    initial_cursor: usize,
    kind: CurrencyKind,
    is_strict: bool,
    text: &str,
    consumed: &mut Vec<Range<usize>>,
    mentions: &mut Vec<CurrencyMention>,
) {
    let mut cursor = initial_cursor;
    let mut saw_serial_list_comma = false;
    for step in 0..4 {
        if cursor == 0 {
            break;
        }
        let prefix_slice = &text[..cursor];
        let prev_caps = if let Some(explicit) = first_match_at_end_with_boundary(
            &RANGE_BACKWARD_EXPLICIT_REGEX,
            prefix_slice,
            is_currency_or_word_char,
        ) {
            let matched = explicit.get(0).unwrap().as_str().to_lowercase();
            if matched.contains(", or") || matched.contains(", and") {
                saw_serial_list_comma = true;
            }
            explicit
        } else if step > 0 && saw_serial_list_comma {
            if let Some(comma) = first_match_at_end_with_boundary(
                &RANGE_BACKWARD_COMMA_REGEX,
                prefix_slice,
                is_currency_or_word_char,
            ) {
                comma
            } else {
                break;
            }
        } else {
            break;
        };

        let prev_num = prev_caps.get(2).unwrap();
        let prev_num_range = prev_num.range();
        if overlaps_range(consumed, &prev_num_range) {
            break;
        }

        let before_num = prefix_slice[..prev_num_range.start].to_lowercase();
        let prev_word = before_num
            .split(|c: char| !(c.is_alphabetic() || c == '#'))
            .filter(|s| !s.is_empty())
            .next_back();
        if prev_word.is_some_and(|w| NON_MONETARY_IDENTIFIER_WORDS.contains(&w)) {
            break;
        }

        let is_neg = prev_caps.get(1).is_some();
        let raw_num = prev_num.as_str();
        let raw_mag_cap = prev_caps.get(3).unwrap();
        let raw_mag = raw_mag_cap.as_str();
        let val = apply_subunit_scale(parse_decimal_amount(raw_num, raw_mag, is_neg), kind);
        let mask_start = prev_caps.get(1).map_or(prev_num_range.start, |s| s.start());
        let mask_end = raw_mag_cap.end().max(prev_num_range.end);
        let mask_span = mask_start..mask_end;

        consumed.push(prev_num_range.clone());
        mentions.push(CurrencyMention {
            kind,
            value: val,
            raw_number: Some(raw_num.to_string()),
            has_quantity: true,
            is_singular_article: false,
            is_strict,
            is_range_secondary: true,
            range: prev_num_range,
            mask_range: mask_span.clone(),
        });
        cursor = mask_span.start;
    }
}

// ---------------------------------------------------------------------------
// Spelled Number Parsing
// ---------------------------------------------------------------------------

struct SpelledNumberResult {
    has_quantity: bool,
    is_singular_article: bool,
    values: Vec<DecimalValue>,
    span_start: usize,
}

fn extract_spelled_number_before(location: usize, text: &str) -> SpelledNumberResult {
    let empty = SpelledNumberResult {
        has_quantity: false,
        is_singular_article: false,
        values: Vec::new(),
        span_start: location,
    };
    if location == 0 {
        return empty;
    }
    let prefix = &text[..location];
    let clause_offset = prefix
        .rfind(|c: char| ".!?\n;:(".contains(c))
        .map_or(0, |idx| next_char_boundary(prefix, idx));
    let clause = &prefix[clause_offset..];

    let token_matches: Vec<Match<'_>> = SPELLED_TOKEN_REGEX.find_iter(clause).collect();
    if token_matches.is_empty() {
        return empty;
    }
    let last_match_end = token_matches.last().unwrap().end();
    let trailing_gap = &clause[last_match_end..];
    if !trailing_gap
        .chars()
        .all(|c| c.is_whitespace() || matches!(c, '-' | '–' | '—'))
    {
        return empty;
    }

    let tokens: Vec<String> = token_matches
        .iter()
        .map(|m| m.as_str().to_lowercase())
        .collect();
    let last_tok = tokens.last().unwrap().as_str();
    if VAGUE_QUANTITY_WORDS.contains(&last_tok) {
        return SpelledNumberResult {
            has_quantity: true,
            is_singular_article: false,
            values: Vec::new(),
            span_start: clause_offset + token_matches.last().unwrap().start(),
        };
    }
    if !(is_spelled_number_word(last_tok) || SINGULAR_ARTICLE_WORDS.contains(&last_tok)) {
        return empty;
    }

    let mut groups: Vec<Vec<String>> = Vec::new();
    let mut idx_opt: Option<usize> = Some(tokens.len() - 1);
    let mut earliest_token_idx = tokens.len() - 1;
    while let Some(mut idx) = idx_opt {
        let mut group: Vec<String> = Vec::new();
        loop {
            let t = tokens[idx].as_str();
            if !(is_spelled_number_word(t)
                || SINGULAR_ARTICLE_WORDS.contains(&t)
                || matches!(t, "minus" | "negative" | "point" | "komma"))
            {
                break;
            }
            group.insert(0, tokens[idx].clone());
            earliest_token_idx = idx;
            if idx == 0 {
                idx_opt = None;
                break;
            }
            idx -= 1;
            idx_opt = Some(idx);
        }
        if group.is_empty() {
            break;
        }

        // Compound cardinal like "two hundred and fifty" -> merge into one value
        // unless preceded by "between".
        while let Some(cur) = idx_opt {
            if cur >= 1 && tokens[cur] == "and" {
                if let Some(&scale) = SCALE_CARDINAL_VALUES.get(tokens[cur - 1].as_str()) {
                    if let Some(right_val) = parse_spelled_cardinal(&group) {
                        let scale_dec = DecimalValue::from_i64(scale);
                        if right_val.lt(scale_dec) && !tokens[..cur].iter().any(|w| w == "between") {
                            let mut pull = cur - 1;
                            loop {
                                let wt = tokens[pull].as_str();
                                if !(is_spelled_number_word(wt)
                                    || SINGULAR_ARTICLE_WORDS.contains(&wt)
                                    || matches!(wt, "minus" | "negative"))
                                {
                                    idx_opt = Some(pull);
                                    break;
                                }
                                group.insert(0, tokens[pull].clone());
                                earliest_token_idx = pull;
                                if pull == 0 {
                                    idx_opt = None;
                                    break;
                                }
                                pull -= 1;
                            }
                            continue;
                        }
                    }
                }
            }
            break;
        }

        groups.insert(0, group);
        let Some(cur) = idx_opt else { break };
        if cur >= 1
            && RANGE_CONNECTORS.contains(&tokens[cur].as_str())
            && (is_spelled_number_word(tokens[cur - 1].as_str())
                || SINGULAR_ARTICLE_WORDS.contains(&tokens[cur - 1].as_str()))
            && groups.len() < 4
        {
            idx_opt = Some(cur - 1);
        } else {
            break;
        }
    }

    let parsed_values: Vec<DecimalValue> = groups
        .iter()
        .filter_map(|g| parse_spelled_cardinal(g))
        .collect();
    if parsed_values.is_empty() {
        return empty;
    }
    let span_start = clause_offset + token_matches[earliest_token_idx].start();
    let is_singular =
        groups.len() == 1 && groups[0].len() == 1 && SINGULAR_ARTICLE_WORDS.contains(&groups[0][0].as_str());
    SpelledNumberResult {
        has_quantity: true,
        is_singular_article: is_singular,
        values: parsed_values,
        span_start,
    }
}

fn is_spelled_number_word(word: &str) -> bool {
    SMALL_CARDINAL_VALUES.contains_key(word)
        || SCALE_CARDINAL_VALUES.contains_key(word)
        || word == "half"
        || word == "quarter"
}

fn parse_spelled_cardinal(raw_tokens: &[String]) -> Option<DecimalValue> {
    let mut tokens = raw_tokens;
    let mut negative = false;
    if let Some(first) = tokens.first() {
        if first == "minus" || first == "negative" {
            negative = true;
            tokens = &tokens[1..];
        }
    }
    if tokens.is_empty() {
        return None;
    }
    if tokens.len() == 1 && SINGULAR_ARTICLE_WORDS.contains(&tokens[0].as_str()) {
        return Some(if negative {
            DecimalValue::from_i64(-1)
        } else {
            DecimalValue::ONE
        });
    }

    // Spoken decimals ("two point five million").
    if let Some(point_idx) = tokens.iter().position(|t| t == "point" || t == "komma") {
        if point_idx + 1 < tokens.len() {
            let int_tokens = &tokens[..point_idx];
            let int_val = if int_tokens.is_empty() {
                DecimalValue::ZERO
            } else {
                parse_spelled_cardinal(int_tokens)?
            };
            let mut frac_slice = &tokens[(point_idx + 1)..];
            let mut trailing_scale: i64 = 1;
            while let Some(last) = frac_slice.last() {
                let Some(&scale) = SCALE_CARDINAL_VALUES.get(last.as_str()) else {
                    break;
                };
                trailing_scale = trailing_scale.checked_mul(scale)?;
                frac_slice = &frac_slice[..frac_slice.len() - 1];
            }
            if frac_slice.is_empty() {
                return None;
            }
            let mut frac_digits = String::new();
            for tok in frac_slice {
                let small = SMALL_CARDINAL_VALUES.get(tok.as_str())?;
                frac_digits.push_str(&small.to_string());
            }
            let dec_part = DecimalValue::from_str(&format!("0.{frac_digits}"))?;
            let combined = int_val
                .checked_add(dec_part)?
                .mul_i64(trailing_scale)?;
            return if negative { combined.neg() } else { Some(combined) };
        }
    }

    let mut total = DecimalValue::ZERO;
    let mut current = DecimalValue::ZERO;
    let mut saw_value = false;
    for tok in tokens {
        let t = tok.as_str();
        if SINGULAR_ARTICLE_WORDS.contains(&t) {
            if current.is_zero() {
                current = DecimalValue::ONE;
            }
            saw_value = true;
        } else if t == "half" {
            current = DecimalValue::new(5, 1);
            saw_value = true;
        } else if t == "quarter" {
            current = DecimalValue::new(25, 2);
            saw_value = true;
        } else if let Some(&small) = SMALL_CARDINAL_VALUES.get(t) {
            current = current.checked_add(DecimalValue::from_i64(small))?;
            saw_value = true;
        } else if let Some(&scale) = SCALE_CARDINAL_VALUES.get(t) {
            let base = if current.is_zero() {
                DecimalValue::ONE
            } else {
                current
            };
            if scale == 100 {
                current = base.mul_i64(scale)?;
            } else {
                let scaled = base.mul_i64(scale)?;
                total = total.checked_add(scaled)?;
                current = DecimalValue::ZERO;
            }
            saw_value = true;
        }
    }
    if !saw_value {
        return None;
    }
    let combined = total.checked_add(current)?;
    if negative {
        combined.neg()
    } else {
        Some(combined)
    }
}

// ---------------------------------------------------------------------------
// Context Disambiguation (Pounds & Tech ISO Codes)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum PoundClassification {
    Weight,
    StrictCurrency,
    AmbiguousCurrency,
}

fn is_pound_weight_word(token: &str) -> bool {
    matches!(
        token.to_lowercase().as_str(),
        "pound" | "pounds" | "pfund"
    )
}

fn classify_pound_context(
    range: &Range<usize>,
    text: &str,
    counterpart: &str,
) -> PoundClassification {
    let local_words = local_subclause_words(range, text);
    let has_weight = local_words
        .iter()
        .any(|w| WEIGHT_CONTEXT_WORDS.contains(&w.as_str()));
    let has_money = local_words
        .iter()
        .any(|w| MONEY_CONTEXT_WORDS.contains(&w.as_str()));
    if has_weight && !has_money {
        return PoundClassification::Weight;
    }
    if has_money && !has_weight {
        return PoundClassification::StrictCurrency;
    }
    if has_weight && has_money {
        return nearest_pound_cue(range, text);
    }
    if LB_UNIT_REGEX.is_match(counterpart) {
        return PoundClassification::AmbiguousCurrency;
    }
    PoundClassification::StrictCurrency
}

fn is_ambiguous_tech_version(
    code: &str,
    number: &str,
    match_range: &Range<usize>,
    text: &str,
    counterpart: &str,
) -> bool {
    if !TECH_AMBIGUOUS_ISO_CODES.contains(&code) {
        return false;
    }
    let version_pat = format!(
        r"(?i)\b{}\s+(?:version|v\.?)\s*{}\b",
        regex::escape(code),
        regex::escape(number)
    );
    if Regex::new(&version_pat).is_ok_and(|re| re.is_match(counterpart)) {
        return true;
    }
    let local_words = local_subclause_words(match_range, text);
    let has_version_cue = local_words
        .iter()
        .any(|w| EXPLICIT_VERSION_WORDS.contains(&w.as_str()));
    let has_money_cue = local_words
        .iter()
        .any(|w| MONEY_CONTEXT_WORDS.contains(&w.as_str()));
    has_version_cue && !has_money_cue
}

fn local_subclause_words(range: &Range<usize>, text: &str) -> HashSet<String> {
    let prefix = &text[..range.start.min(text.len())];
    let suffix = &text[range.end.min(text.len())..];
    let left_start = prefix
        .rfind(|c: char| ".!?\n;,".contains(c))
        .map_or(0, |i| next_char_boundary(prefix, i));
    let right_end = suffix
        .find(|c: char| ".!?\n;,".contains(c))
        .unwrap_or(suffix.len());
    let left_words: Vec<String> = prefix[left_start..]
        .to_lowercase()
        .split(|c: char| !c.is_alphabetic())
        .filter(|s| !s.is_empty())
        .map(String::from)
        .collect();
    let right_words: Vec<String> = suffix[..right_end]
        .to_lowercase()
        .split(|c: char| !c.is_alphabetic())
        .filter(|s| !s.is_empty())
        .map(String::from)
        .collect();

    let trimmed_left = match left_words
        .iter()
        .rposition(|w| SUBCLAUSE_CONJUNCTIONS.contains(&w.as_str()))
    {
        Some(idx) => &left_words[(idx + 1)..],
        None => &left_words[..],
    };
    let trimmed_right = match right_words
        .iter()
        .position(|w| SUBCLAUSE_CONJUNCTIONS.contains(&w.as_str()))
    {
        Some(idx) => &right_words[..idx],
        None => &right_words[..],
    };

    trimmed_left
        .iter()
        .chain(trimmed_right.iter())
        .cloned()
        .collect()
}

fn nearest_pound_cue(range: &Range<usize>, text: &str) -> PoundClassification {
    let prefix = &text[..range.start.min(text.len())];
    let suffix = &text[range.end.min(text.len())..];
    let all_left: Vec<String> = prefix
        .to_lowercase()
        .split(|c: char| !c.is_alphabetic())
        .filter(|s| !s.is_empty())
        .map(String::from)
        .collect();
    let left_words: Vec<&str> = all_left.iter().rev().take(4).map(String::as_str).collect();
    let right_words: Vec<String> = suffix
        .to_lowercase()
        .split(|c: char| !c.is_alphabetic())
        .filter(|s| !s.is_empty())
        .take(4)
        .map(String::from)
        .collect();

    for distance in 0..4 {
        if let Some(&lw) = left_words.get(distance) {
            if WEIGHT_CONTEXT_WORDS.contains(&lw) {
                return PoundClassification::Weight;
            }
            if MONEY_CONTEXT_WORDS.contains(&lw) {
                return PoundClassification::StrictCurrency;
            }
        }
        if let Some(rw) = right_words.get(distance) {
            if WEIGHT_CONTEXT_WORDS.contains(&rw.as_str()) {
                return PoundClassification::Weight;
            }
            if MONEY_CONTEXT_WORDS.contains(&rw.as_str()) {
                return PoundClassification::StrictCurrency;
            }
        }
    }
    PoundClassification::StrictCurrency
}

// ---------------------------------------------------------------------------
// Numeric Parsing Helpers
// ---------------------------------------------------------------------------

fn is_negative_match(
    leading_sign: Option<Match<'_>>,
    inner_sign: Option<Match<'_>>,
    match_location: usize,
    text: &str,
) -> bool {
    if leading_sign.is_some() || inner_sign.is_some() {
        return true;
    }
    if match_location == 0 {
        return false;
    }
    MINUS_WORD_BEFORE_REGEX.is_match(&text[..match_location])
}

fn parse_decimal_amount(raw: &str, magnitude: &str, is_negative: bool) -> Option<DecimalValue> {
    let normalized = normalize_currency_amount(raw);
    let mut decimal = DecimalValue::from_str(&normalized)?;
    let mag_key = magnitude.trim().to_lowercase();
    if let Some(&factor) = MAGNITUDE_MULTIPLIERS.get(mag_key.as_str()) {
        decimal = decimal.mul_i64(factor)?;
    }
    if is_negative {
        decimal.neg()
    } else {
        Some(decimal)
    }
}

fn apply_subunit_scale(value: Option<DecimalValue>, kind: CurrencyKind) -> Option<DecimalValue> {
    let v = value?;
    if kind == CurrencyKind::CentSubunit || kind == CurrencyKind::PennySubunit {
        v.mul_hundredth()
    } else {
        Some(v)
    }
}

fn resolve_trailing_qualifier(
    base_symbol: &str,
    base_unit: CurrencyUnit,
    qualifier: &str,
) -> Option<CurrencyUnit> {
    let (CurrencyKind::Unit(q_unit), _) = parse_currency_token(qualifier)? else {
        return None;
    };
    if q_unit == base_unit {
        return Some(base_unit);
    }
    if base_symbol == "$" && DOLLAR_QUALIFIED_UNITS.contains(&q_unit) {
        return Some(q_unit);
    }
    if (base_symbol == "¥" || base_symbol == "￥")
        && (q_unit == CurrencyUnit::Jpy || q_unit == CurrencyUnit::Cny)
    {
        return Some(q_unit);
    }
    None
}

fn parse_currency_token(token: &str) -> Option<(CurrencyKind, bool)> {
    if let Some(&exact) = EXACT_CURRENCY_TOKENS.get(token) {
        return Some(exact);
    }
    let normalized = token
        .to_lowercase()
        .replace('-', " ")
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ");
    WORD_CURRENCY_TOKENS.get(normalized.as_str()).copied()
}

// Every thousands shape starts at 1-9, so "0,125 euros" stays an eighth of a euro.
static US_THOUSANDS_RE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"^[1-9][0-9]{0,2}(?:,[0-9]{3})+(?:\.[0-9]+)?$").unwrap()
});
static EU_DECIMAL_THOUSANDS_RE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"^[1-9][0-9]{0,2}(?:\.[0-9]{3})+,[0-9]+$").unwrap()
});
static EU_MULTI_THOUSANDS_RE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"^[1-9][0-9]{0,2}(?:\.[0-9]{3}){2,}$").unwrap()
});
static SPACE_THOUSANDS_RE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"^[1-9][0-9]{0,2}(?:[ \u{00A0}][0-9]{3})+(?:[.,][0-9]+)?$").unwrap()
});

fn normalize_currency_amount(raw: &str) -> String {
    let owned: String;
    let value = if raw.starts_with('.') {
        owned = format!("0{raw}");
        owned.as_str()
    } else {
        raw
    };
    if US_THOUSANDS_RE.is_match(value) {
        return value.replace(',', "");
    }
    if EU_DECIMAL_THOUSANDS_RE.is_match(value) || EU_MULTI_THOUSANDS_RE.is_match(value) {
        return value.replace('.', "").replace(',', ".");
    }
    if SPACE_THOUSANDS_RE.is_match(value) {
        return value
            .replace([' ', '\u{00A0}'], "")
            .replace(',', ".");
    }
    value.replace(',', ".")
}

// ---------------------------------------------------------------------------
// Paired `introduces_number` & self-correction clause helpers
// ---------------------------------------------------------------------------

static SPACE_PHONE_GROUPS_RE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"^(?:[0-9]{1,3}(?:[ \u{00A0}][0-9]{3})+|[0-9]{3,4}(?:[ -][0-9]{3,4})+)$").unwrap()
});

fn introduces_number(original: &str, result: &str) -> bool {
    let mut input_values = numeric_values(original);
    let mut output_values = numeric_values(result);
    if input_values.is_empty() {
        let orig_words = lowercase_words(original);
        if orig_words.iter().any(|w| NUMBER_WORDS.contains(&w.as_str())) {
            return false;
        }
    }
    input_values.sort();
    output_values.sort();
    input_values != output_values
}

fn has_unary_minus_before(text: &str, digit_start: usize) -> bool {
    let prefix = &text[..digit_start];
    let minus_bytes = if prefix.ends_with('-') {
        1
    } else if prefix.ends_with('\u{2212}') {
        '\u{2212}'.len_utf8()
    } else {
        return false;
    };
    let before_minus = &text[..digit_start - minus_bytes];
    match before_minus.chars().next_back() {
        None => true,
        Some(c) => {
            c.is_whitespace()
                || matches!(
                    c,
                    '(' | '[' | '{' | ',' | ';' | ':' | '=' | '<' | '>' | '/' | '"' | '\''
                )
        }
    }
}

fn numeric_values(text: &str) -> Vec<String> {
    let bytes = text.as_bytes();
    let mut i = 0usize;
    let mut out = Vec::new();
    while i < bytes.len() {
        if !bytes[i].is_ascii_digit() {
            i += 1;
            continue;
        }
        let start = i;
        while i < bytes.len() && bytes[i].is_ascii_digit() {
            i += 1;
        }
        loop {
            if i + 1 < bytes.len()
                && matches!(bytes[i], b'.' | b',' | b':' | b'/' | b'-')
                && bytes[i + 1].is_ascii_digit()
            {
                i += 1;
                while i < bytes.len() && bytes[i].is_ascii_digit() {
                    i += 1;
                }
                continue;
            }
            // Match `[ \u{00A0}][0-9]{3,4}(?![0-9])`
            let sep_len = if bytes[i..].starts_with(b" ") {
                Some(1usize)
            } else if bytes[i..].starts_with("\u{00A0}".as_bytes()) {
                Some(2usize)
            } else {
                None
            };
            if let Some(slen) = sep_len {
                let digits_start = i + slen;
                let mut d_end = digits_start;
                while d_end < bytes.len() && bytes[d_end].is_ascii_digit() && d_end - digits_start <= 5 {
                    d_end += 1;
                }
                let digit_count = d_end - digits_start;
                if (3..=4).contains(&digit_count)
                    && !bytes.get(d_end).is_some_and(u8::is_ascii_digit)
                {
                    i = d_end;
                    continue;
                }
            }
            break;
        }

        let token = &text[start..i];
        let mut normalized = if US_THOUSANDS_RE.is_match(token) {
            token.replace(',', "")
        } else if SPACE_PHONE_GROUPS_RE.is_match(token) {
            token.chars().filter(|c| c.is_ascii_digit()).collect()
        } else {
            token.to_string()
        };
        if has_unary_minus_before(text, start) {
            normalized.insert(0, '-');
        }
        out.push(normalized);
    }
    out
}

fn lowercase_words(text: &str) -> Vec<String> {
    text.to_lowercase()
        .replace('’', "'")
        .split(|c: char| !(c.is_alphabetic() || c == '\''))
        .filter(|s| !s.is_empty())
        .map(String::from)
        .collect()
}

static SELF_CORRECTION_CUE_REGEX: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(
        r"(?i)\b(?:no,?\s+(?:wait|actually)|wait,?\s+no|sorry,?\s+no|(?:wait\s+)?but\s+actually|i\s+mean(?:t)?|sorry[,\s]+(?:i\s+)?(?:mean(?:t)?)|actually,?\s+(?:no|wait)|or\s+rather|scratch\s+(?:that|this)|strike\s+that|scrap\s+that|never\s*mind|cancel\s+that|forget\s+(?:that|what\s+i\s+said))\b",
    )
    .expect("valid self_correction regex")
});

static LEADING_CROSS_SENTENCE_CUE_REGEX: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(
        r"(?i)^(?:no,?\s+(?:wait|actually)|wait,?\s+no|sorry,?\s+no|(?:wait\s+)?but\s+actually|sorry[,\s]+(?:i\s+)?(?:mean(?:t)?)|actually,?\s+(?:no|wait)|or\s+rather|scratch\s+(?:that|this)|strike\s+that|scrap\s+that|never\s*mind|cancel\s+that|forget\s+(?:that|what\s+i\s+said))\b",
    )
    .expect("valid leading_cross_sentence regex")
});

static I_MEAN_REGEX: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?i)\bi\s+mean(?:t)?\b").expect("valid i_mean regex"));

static NORMALIZE_TOKEN_REGEX: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"[\p{Han}\p{Hiragana}\p{Katakana}]|[\p{L}\p{N}&&[^\p{Han}\p{Hiragana}\p{Katakana}]]+(?:[._-][\p{L}\p{N}&&[^\p{Han}\p{Hiragana}\p{Katakana}]]+)*")
        .expect("valid normalize_token regex")
});

fn has_self_correction_cue(text: &str) -> bool {
    SELF_CORRECTION_CUE_REGEX.is_match(text)
}

fn fold_diacritic_char(c: char) -> char {
    match c {
        'à' | 'á' | 'â' | 'ã' | 'ä' | 'å' => 'a',
        'ç' => 'c',
        'è' | 'é' | 'ê' | 'ë' => 'e',
        'ì' | 'í' | 'î' | 'ï' => 'i',
        'ñ' => 'n',
        'ò' | 'ó' | 'ô' | 'õ' | 'ö' | 'ø' => 'o',
        'ù' | 'ú' | 'û' | 'ü' => 'u',
        'ý' | 'ÿ' => 'y',
        'ł' => 'l',
        _ => c,
    }
}

fn normalize_tokens(text: &str) -> Vec<String> {
    let lower: String = text.to_lowercase().chars().map(fold_diacritic_char).collect();
    NORMALIZE_TOKEN_REGEX
        .find_iter(&lower)
        .map(|m| m.as_str().to_string())
        .collect()
}

fn is_cueless_restart_cleanup(original: &str, result: &str) -> bool {
    let input_tokens = normalize_tokens(original);
    let output_tokens = normalize_tokens(result);
    if output_tokens.len() < 2 || input_tokens.len() <= output_tokens.len() {
        return false;
    }
    let suffix_start = input_tokens.len() - output_tokens.len();
    if input_tokens[suffix_start..] != output_tokens[..] {
        return false;
    }
    let head = &input_tokens[..suffix_start];
    head.len() >= 2 && head[..2] == output_tokens[..2]
}

fn semantic_sentences(text: &str) -> Vec<&str> {
    if text.is_empty() {
        return Vec::new();
    }
    let mut out = Vec::new();
    let mut seg_start: Option<usize> = None;
    let mut iter = text.char_indices().peekable();
    while let Some((idx, ch)) = iter.next() {
        let next = idx + ch.len_utf8();
        if seg_start.is_none() && !ch.is_whitespace() && ch != ';' {
            seg_start = Some(idx);
        }
        let is_term_boundary = next == text.len()
            || text[next..].chars().next().is_some_and(|n| n.is_whitespace() || n == ';');
        let is_decimal_period = ch == '.'
            && idx > 0
            && text[..idx].chars().next_back().is_some_and(|p| p.is_numeric())
            && text[next..].chars().next().is_some_and(|n| n.is_numeric());
        let is_abbrev = ch == '.'
            && !is_decimal_period
            && {
                let prefix = &text[..idx];
                let word_start = prefix
                    .rfind(|c: char| !(c.is_alphabetic() || c == '.'))
                    .map_or(0, |p| p + text[p..].chars().next().map_or(1, char::len_utf8));
                let tok = prefix[word_start..].to_lowercase();
                matches!(
                    tok.as_str(),
                    "dr" | "jr" | "mr" | "mrs" | "ms" | "prof" | "sr" | "st" | "co" | "dept" | "e.g" | "etc" | "fig" | "i.e" | "inc" | "ltd" | "vs" | "no"
                )
            };
        if ch == '\n' || ch == ';' || (ch == ':' && is_term_boundary) {
            if let Some(start) = seg_start.take() {
                let s = text[start..idx].trim();
                if !s.is_empty() {
                    out.push(s);
                }
            }
        } else if (matches!(ch, '…' | '.' | '!' | '?'))
            && is_term_boundary
            && !(ch == '.' && (is_decimal_period || is_abbrev))
        {
            if let Some(start) = seg_start.take() {
                let s = text[start..next].trim();
                if !s.is_empty() {
                    out.push(s);
                }
            }
        }
    }
    if let Some(start) = seg_start {
        let s = text[start..].trim();
        if !s.is_empty() {
            out.push(s);
        }
    }
    out
}

fn is_content_token(token: &str) -> bool {
    if token.contains(['.', '_', '-'])
        || token.chars().any(|c| c.is_ascii_digit())
        || token.chars().count() >= 4
    {
        return true;
    }
    if token.chars().count() == 1 {
        if let Some(ch) = token.chars().next() {
            let v = ch as u32;
            return (0x4E00..=0x9FFF).contains(&v)
                || (0x3400..=0x4DBF).contains(&v)
                || (0x3040..=0x30FF).contains(&v);
        }
    }
    false
}

fn intended_sentences(text: &str, result: &str) -> Vec<String> {
    let raw = semantic_sentences(text);
    let res_sentence_token_sets: Vec<HashSet<String>> = semantic_sentences(result)
        .into_iter()
        .map(|s| normalize_tokens(s).into_iter().collect())
        .collect();
    let res_lower = result.replace('’', "'").to_lowercase();
    let mut kept: Vec<String> = Vec::new();
    for sentence in raw {
        let trimmed = sentence.replace('’', "'");
        let trimmed = trimmed.trim();
        if LEADING_CROSS_SENTENCE_CUE_REGEX.is_match(trimmed) && !kept.is_empty() {
            kept.pop();
        }
        let tail = post_self_correction_tail(trimmed, &res_sentence_token_sets, &res_lower);
        if !tail.is_empty() {
            kept.push(tail);
        }
    }
    kept
}

fn post_self_correction_tail(
    working: &str,
    res_sentence_token_sets: &[HashSet<String>],
    res_lower: &str,
) -> String {
    let Some(last_cue) = SELF_CORRECTION_CUE_REGEX.find_iter(working).last() else {
        return working.to_string();
    };
    let cue_text = last_cue.as_str().to_lowercase();
    let post_cue = working[last_cue.end()..]
        .trim_matches(|c: char| c.is_whitespace() || matches!(c, ',' | ';' | ':' | '-'));
    if cue_text == "i mean" || cue_text == "i meant" {
        let pre_cue = &working[..last_cue.start()];
        let pre_tokens = normalize_tokens(pre_cue);
        let post_tokens = normalize_tokens(post_cue);
        let pre_content: HashSet<String> = pre_tokens
            .iter()
            .filter(|t| is_content_token(t))
            .cloned()
            .collect();
        let post_content: HashSet<String> = post_tokens
            .iter()
            .filter(|t| is_content_token(t))
            .cloned()
            .collect();
        let pre_only: HashSet<String> = pre_content.difference(&post_content).cloned().collect();
        let post_only: HashSet<String> = post_content.difference(&pre_content).cloned().collect();
        let is_parallel_replacement = (pre_tokens.len() >= 2
            && post_tokens.len() >= 2
            && pre_tokens[..2] == post_tokens[..2])
            || pre_content.intersection(&post_content).count() >= 2;
        if !is_parallel_replacement {
            if I_MEAN_REGEX.is_match(res_lower) {
                return working.to_string();
            }
            if !pre_only.is_empty() {
                for (idx, sent_set) in res_sentence_token_sets.iter().enumerate() {
                    let pre_hit = pre_only.intersection(sent_set).count();
                    if pre_hit < pre_only.len().min(2) {
                        continue;
                    }
                    if post_only.is_empty() {
                        return working.to_string();
                    }
                    let same_post = post_only.intersection(sent_set).next().is_some();
                    let next_post = res_sentence_token_sets
                        .get(idx + 1)
                        .is_some_and(|next_set| post_only.intersection(next_set).next().is_some());
                    if same_post || next_post {
                        return working.to_string();
                    }
                }
            }
        }
    }
    post_cue.to_string()
}

// ---------------------------------------------------------------------------
// Lookup Tables
// ---------------------------------------------------------------------------

static PREFIX_SYMBOL_UNITS: LazyLock<HashMap<&'static str, CurrencyUnit>> = LazyLock::new(|| {
    HashMap::from([
        ("$", CurrencyUnit::Usd),
        ("US$", CurrencyUnit::Usd),
        ("CA$", CurrencyUnit::Cad),
        ("C$", CurrencyUnit::Cad),
        ("AU$", CurrencyUnit::Aud),
        ("A$", CurrencyUnit::Aud),
        ("NZ$", CurrencyUnit::Nzd),
        ("HK$", CurrencyUnit::Hkd),
        ("SG$", CurrencyUnit::Sgd),
        ("S$", CurrencyUnit::Sgd),
        ("MX$", CurrencyUnit::Mxn),
        ("R$", CurrencyUnit::Brl),
        ("€", CurrencyUnit::Eur),
        ("£", CurrencyUnit::Gbp),
        ("JP¥", CurrencyUnit::Jpy),
        ("CN¥", CurrencyUnit::Cny),
        ("¥", CurrencyUnit::YenOrYuan),
        ("￥", CurrencyUnit::YenOrYuan),
        ("₹", CurrencyUnit::Inr),
        ("₩", CurrencyUnit::Krw),
        ("₪", CurrencyUnit::Ils),
        ("₺", CurrencyUnit::TryLira),
        ("₽", CurrencyUnit::Rub),
        ("₴", CurrencyUnit::Uah),
        ("฿", CurrencyUnit::Thb),
        ("₱", CurrencyUnit::Php),
    ])
});

static EXACT_CURRENCY_TOKENS: LazyLock<HashMap<&'static str, (CurrencyKind, bool)>> =
    LazyLock::new(|| {
        HashMap::from([
            ("$", (CurrencyKind::Unit(CurrencyUnit::Usd), true)),
            ("€", (CurrencyKind::Unit(CurrencyUnit::Eur), true)),
            ("£", (CurrencyKind::Unit(CurrencyUnit::Gbp), true)),
            ("¥", (CurrencyKind::Unit(CurrencyUnit::YenOrYuan), true)),
            ("￥", (CurrencyKind::Unit(CurrencyUnit::YenOrYuan), true)),
            ("₹", (CurrencyKind::Unit(CurrencyUnit::Inr), true)),
            ("₩", (CurrencyKind::Unit(CurrencyUnit::Krw), true)),
            ("₪", (CurrencyKind::Unit(CurrencyUnit::Ils), true)),
            ("₺", (CurrencyKind::Unit(CurrencyUnit::TryLira), true)),
            ("₽", (CurrencyKind::Unit(CurrencyUnit::Rub), true)),
            ("₴", (CurrencyKind::Unit(CurrencyUnit::Uah), true)),
            ("฿", (CurrencyKind::Unit(CurrencyUnit::Thb), true)),
            ("₱", (CurrencyKind::Unit(CurrencyUnit::Php), true)),
            ("zł", (CurrencyKind::Unit(CurrencyUnit::Pln), true)),
            ("Kč", (CurrencyKind::Unit(CurrencyUnit::Czk), true)),
            ("USD", (CurrencyKind::Unit(CurrencyUnit::Usd), true)),
            ("EUR", (CurrencyKind::Unit(CurrencyUnit::Eur), true)),
            ("GBP", (CurrencyKind::Unit(CurrencyUnit::Gbp), true)),
            ("CHF", (CurrencyKind::Unit(CurrencyUnit::Chf), true)),
            ("CAD", (CurrencyKind::Unit(CurrencyUnit::Cad), true)),
            ("AUD", (CurrencyKind::Unit(CurrencyUnit::Aud), true)),
            ("NZD", (CurrencyKind::Unit(CurrencyUnit::Nzd), true)),
            ("HKD", (CurrencyKind::Unit(CurrencyUnit::Hkd), true)),
            ("SGD", (CurrencyKind::Unit(CurrencyUnit::Sgd), true)),
            ("JPY", (CurrencyKind::Unit(CurrencyUnit::Jpy), true)),
            ("CNY", (CurrencyKind::Unit(CurrencyUnit::Cny), true)),
            ("RMB", (CurrencyKind::Unit(CurrencyUnit::Cny), true)),
            ("INR", (CurrencyKind::Unit(CurrencyUnit::Inr), true)),
            ("KRW", (CurrencyKind::Unit(CurrencyUnit::Krw), true)),
            ("PLN", (CurrencyKind::Unit(CurrencyUnit::Pln), true)),
            ("SEK", (CurrencyKind::Unit(CurrencyUnit::Sek), true)),
            ("NOK", (CurrencyKind::Unit(CurrencyUnit::Nok), true)),
            ("DKK", (CurrencyKind::Unit(CurrencyUnit::Dkk), true)),
            ("CZK", (CurrencyKind::Unit(CurrencyUnit::Czk), true)),
            ("BRL", (CurrencyKind::Unit(CurrencyUnit::Brl), true)),
            ("MXN", (CurrencyKind::Unit(CurrencyUnit::Mxn), true)),
            ("ZAR", (CurrencyKind::Unit(CurrencyUnit::Zar), true)),
            ("AED", (CurrencyKind::Unit(CurrencyUnit::Aed), true)),
            ("SAR", (CurrencyKind::Unit(CurrencyUnit::Sar), true)),
            ("ILS", (CurrencyKind::Unit(CurrencyUnit::Ils), true)),
            ("TRY", (CurrencyKind::Unit(CurrencyUnit::TryLira), true)),
            ("RUB", (CurrencyKind::Unit(CurrencyUnit::Rub), true)),
            ("UAH", (CurrencyKind::Unit(CurrencyUnit::Uah), true)),
            ("THB", (CurrencyKind::Unit(CurrencyUnit::Thb), true)),
            ("PHP", (CurrencyKind::Unit(CurrencyUnit::Php), true)),
        ])
    });

static WORD_CURRENCY_TOKENS: LazyLock<HashMap<&'static str, (CurrencyKind, bool)>> =
    LazyLock::new(|| {
        HashMap::from([
            ("dollar", (CurrencyKind::Unit(CurrencyUnit::Usd), true)),
            ("dollars", (CurrencyKind::Unit(CurrencyUnit::Usd), true)),
            ("us dollar", (CurrencyKind::Unit(CurrencyUnit::Usd), true)),
            ("us dollars", (CurrencyKind::Unit(CurrencyUnit::Usd), true)),
            ("u.s. dollar", (CurrencyKind::Unit(CurrencyUnit::Usd), true)),
            ("u.s. dollars", (CurrencyKind::Unit(CurrencyUnit::Usd), true)),
            ("united states dollar", (CurrencyKind::Unit(CurrencyUnit::Usd), true)),
            ("united states dollars", (CurrencyKind::Unit(CurrencyUnit::Usd), true)),
            ("american dollar", (CurrencyKind::Unit(CurrencyUnit::Usd), true)),
            ("american dollars", (CurrencyKind::Unit(CurrencyUnit::Usd), true)),
            ("buck", (CurrencyKind::Unit(CurrencyUnit::Usd), true)),
            ("bucks", (CurrencyKind::Unit(CurrencyUnit::Usd), true)),
            ("canadian dollar", (CurrencyKind::Unit(CurrencyUnit::Cad), true)),
            ("canadian dollars", (CurrencyKind::Unit(CurrencyUnit::Cad), true)),
            ("australian dollar", (CurrencyKind::Unit(CurrencyUnit::Aud), true)),
            ("australian dollars", (CurrencyKind::Unit(CurrencyUnit::Aud), true)),
            ("new zealand dollar", (CurrencyKind::Unit(CurrencyUnit::Nzd), true)),
            ("new zealand dollars", (CurrencyKind::Unit(CurrencyUnit::Nzd), true)),
            ("hong kong dollar", (CurrencyKind::Unit(CurrencyUnit::Hkd), true)),
            ("hong kong dollars", (CurrencyKind::Unit(CurrencyUnit::Hkd), true)),
            ("singapore dollar", (CurrencyKind::Unit(CurrencyUnit::Sgd), true)),
            ("singapore dollars", (CurrencyKind::Unit(CurrencyUnit::Sgd), true)),
            ("euro", (CurrencyKind::Unit(CurrencyUnit::Eur), true)),
            ("euros", (CurrencyKind::Unit(CurrencyUnit::Eur), true)),
            ("british pound", (CurrencyKind::Unit(CurrencyUnit::Gbp), true)),
            ("british pounds", (CurrencyKind::Unit(CurrencyUnit::Gbp), true)),
            ("british pound sterling", (CurrencyKind::Unit(CurrencyUnit::Gbp), true)),
            ("british pounds sterling", (CurrencyKind::Unit(CurrencyUnit::Gbp), true)),
            ("pound sterling", (CurrencyKind::Unit(CurrencyUnit::Gbp), true)),
            ("pounds sterling", (CurrencyKind::Unit(CurrencyUnit::Gbp), true)),
            ("quid", (CurrencyKind::Unit(CurrencyUnit::Gbp), true)),
            ("pound", (CurrencyKind::Unit(CurrencyUnit::Gbp), false)),
            ("pounds", (CurrencyKind::Unit(CurrencyUnit::Gbp), false)),
            ("pfund", (CurrencyKind::Unit(CurrencyUnit::Gbp), false)),
            ("swiss franc", (CurrencyKind::Unit(CurrencyUnit::Chf), true)),
            ("swiss francs", (CurrencyKind::Unit(CurrencyUnit::Chf), true)),
            ("schweizer franken", (CurrencyKind::Unit(CurrencyUnit::Chf), true)),
            ("franc", (CurrencyKind::Unit(CurrencyUnit::Chf), true)),
            ("francs", (CurrencyKind::Unit(CurrencyUnit::Chf), true)),
            ("franken", (CurrencyKind::Unit(CurrencyUnit::Chf), true)),
            ("yen", (CurrencyKind::Unit(CurrencyUnit::Jpy), true)),
            ("yuan", (CurrencyKind::Unit(CurrencyUnit::Cny), true)),
            ("renminbi", (CurrencyKind::Unit(CurrencyUnit::Cny), true)),
            ("rupee", (CurrencyKind::Unit(CurrencyUnit::Inr), true)),
            ("rupees", (CurrencyKind::Unit(CurrencyUnit::Inr), true)),
            ("zloty", (CurrencyKind::Unit(CurrencyUnit::Pln), true)),
            ("złoty", (CurrencyKind::Unit(CurrencyUnit::Pln), true)),
            ("mexican peso", (CurrencyKind::Unit(CurrencyUnit::Mxn), true)),
            ("mexican pesos", (CurrencyKind::Unit(CurrencyUnit::Mxn), true)),
            ("philippine peso", (CurrencyKind::Unit(CurrencyUnit::Php), true)),
            ("philippine pesos", (CurrencyKind::Unit(CurrencyUnit::Php), true)),
            ("turkish lira", (CurrencyKind::Unit(CurrencyUnit::TryLira), true)),
            ("turkish liras", (CurrencyKind::Unit(CurrencyUnit::TryLira), true)),
            ("shekel", (CurrencyKind::Unit(CurrencyUnit::Ils), true)),
            ("shekels", (CurrencyKind::Unit(CurrencyUnit::Ils), true)),
            ("dirham", (CurrencyKind::Unit(CurrencyUnit::Aed), true)),
            ("dirhams", (CurrencyKind::Unit(CurrencyUnit::Aed), true)),
            ("riyal", (CurrencyKind::Unit(CurrencyUnit::Sar), true)),
            ("riyals", (CurrencyKind::Unit(CurrencyUnit::Sar), true)),
            ("ruble", (CurrencyKind::Unit(CurrencyUnit::Rub), true)),
            ("rubles", (CurrencyKind::Unit(CurrencyUnit::Rub), true)),
            ("rouble", (CurrencyKind::Unit(CurrencyUnit::Rub), true)),
            ("roubles", (CurrencyKind::Unit(CurrencyUnit::Rub), true)),
            ("baht", (CurrencyKind::Unit(CurrencyUnit::Thb), true)),
            ("krona", (CurrencyKind::Unit(CurrencyUnit::Sek), true)),
            ("kronor", (CurrencyKind::Unit(CurrencyUnit::Sek), true)),
            ("krone", (CurrencyKind::Unit(CurrencyUnit::NokOrDkk), false)),
            ("kroner", (CurrencyKind::Unit(CurrencyUnit::NokOrDkk), false)),
            ("cent", (CurrencyKind::CentSubunit, false)),
            ("cents", (CurrencyKind::CentSubunit, false)),
            ("penny", (CurrencyKind::PennySubunit, false)),
            ("pennies", (CurrencyKind::PennySubunit, false)),
            ("pence", (CurrencyKind::PennySubunit, false)),
        ])
    });

static MAGNITUDE_MULTIPLIERS: LazyLock<HashMap<&'static str, i64>> = LazyLock::new(|| {
    HashMap::from([
        ("k", 1_000),
        ("thousand", 1_000),
        ("tausend", 1_000),
        ("grand", 1_000),
        ("hundred", 100),
        ("hundert", 100),
        ("m", 1_000_000),
        ("mm", 1_000_000),
        ("mn", 1_000_000),
        ("million", 1_000_000),
        ("millionen", 1_000_000),
        ("b", 1_000_000_000),
        ("bn", 1_000_000_000),
        ("billion", 1_000_000_000),
        ("milliarde", 1_000_000_000),
        ("milliarden", 1_000_000_000),
        ("trillion", 1_000_000_000_000),
    ])
});

static SMALL_CARDINAL_VALUES: LazyLock<HashMap<&'static str, i64>> = LazyLock::new(|| {
    HashMap::from([
        ("zero", 0),
        ("one", 1),
        ("two", 2),
        ("three", 3),
        ("four", 4),
        ("five", 5),
        ("six", 6),
        ("seven", 7),
        ("eight", 8),
        ("nine", 9),
        ("ten", 10),
        ("eleven", 11),
        ("twelve", 12),
        ("thirteen", 13),
        ("fourteen", 14),
        ("fifteen", 15),
        ("sixteen", 16),
        ("seventeen", 17),
        ("eighteen", 18),
        ("nineteen", 19),
        ("twenty", 20),
        ("thirty", 30),
        ("forty", 40),
        ("fifty", 50),
        ("sixty", 60),
        ("seventy", 70),
        ("eighty", 80),
        ("ninety", 90),
        ("dozen", 12),
        ("couple", 2),
        ("zwei", 2),
        ("drei", 3),
        ("vier", 4),
        ("fünf", 5),
        ("sechs", 6),
        ("sieben", 7),
        ("acht", 8),
        ("neun", 9),
        ("zehn", 10),
        ("elf", 11),
        ("zwölf", 12),
        ("zwanzig", 20),
        ("dreißig", 30),
        ("vierzig", 40),
        ("fünfzig", 50),
        ("sechzig", 60),
        ("siebzig", 70),
        ("achtzig", 80),
        ("neunzig", 90),
    ])
});

static SCALE_CARDINAL_VALUES: LazyLock<HashMap<&'static str, i64>> = LazyLock::new(|| {
    HashMap::from([
        ("hundred", 100),
        ("hundert", 100),
        ("thousand", 1_000),
        ("tausend", 1_000),
        ("grand", 1_000),
        ("million", 1_000_000),
        ("millionen", 1_000_000),
        ("billion", 1_000_000_000),
        ("milliarde", 1_000_000_000),
        ("milliarden", 1_000_000_000),
        ("trillion", 1_000_000_000_000),
    ])
});

const NUMBER_REQUIRED_WORDS: &[&str] = &[
    "pound", "pounds", "pfund", "buck", "bucks", "franc", "francs", "franken",
];

const DOLLAR_QUALIFIED_UNITS: &[CurrencyUnit] = &[
    CurrencyUnit::Usd,
    CurrencyUnit::Cad,
    CurrencyUnit::Aud,
    CurrencyUnit::Nzd,
    CurrencyUnit::Hkd,
    CurrencyUnit::Sgd,
    CurrencyUnit::Mxn,
];

const RANGE_CONNECTORS: &[&str] = &["to", "or", "and"];
const VAGUE_QUANTITY_WORDS: &[&str] = &["few", "several"];
const SINGULAR_ARTICLE_WORDS: &[&str] = &["a", "an", "ein", "eine", "einen", "einem"];
const TECH_AMBIGUOUS_ISO_CODES: &[&str] = &["PHP", "CAD", "SGD", "TRY", "SAR", "ZAR"];
const EXPLICIT_VERSION_WORDS: &[&str] = &["version", "v", "release", "runtime", "compiler"];
const SUBCLAUSE_CONJUNCTIONS: &[&str] = &[
    "and", "but", "while", "whereas", "which", "that", "because", "although", "though",
];
const NON_MONETARY_IDENTIFIER_WORDS: &[&str] = &[
    "invoice", "order", "number", "no", "num", "id", "ticket", "item", "step",
    "page", "room", "box", "part", "track", "line", "case", "ref", "reference",
    "po", "receipt", "account", "contract", "unit", "batch", "lot", "#",
];
const WEIGHT_CONTEXT_WORDS: &[&str] = &[
    "weigh", "weighs", "weighed", "weighing", "weight", "heavy", "heavier", "heaviest",
    "light", "lighter", "mass", "lift", "lifted", "lifting", "bench", "squat", "deadlift",
    "carry", "carrying", "package", "parcel", "luggage", "baggage", "suitcase", "cargo",
    "freight", "lbs", "lb", "kg", "kilo", "kilos", "kilogram", "kilograms", "ounce", "ounces",
    "oz", "gram", "grams", "stone", "ton", "tons", "lost", "gained", "shed", "muscle", "body",
    "flour", "sugar", "rice", "meat", "chicken", "beef", "apples", "potatoes", "coffee",
    "wiegt", "gewicht", "mehl", "zucker",
];
const MONEY_CONTEXT_WORDS: &[&str] = &[
    "cost", "costs", "costing", "charge", "charges", "charged", "charging", "pay", "pays",
    "paid", "paying", "payment", "payments", "price", "priced", "pricing", "fee", "fees",
    "rate", "rates", "budget", "invoice", "bill", "billed", "quote", "quoted", "salary",
    "wage", "rent", "deposit", "refund", "tip", "fine", "tax", "spend", "spent", "spending",
    "save", "saved", "saving", "worth", "owe", "owes", "owed", "earn", "earns", "earned",
    "profit", "revenue", "sales", "cheap", "expensive", "afford", "buy", "bought", "sell",
    "sold", "discount", "total", "per", "contractor", "client", "vendor",
    "kostet", "kosten", "zahlen", "bezahlen", "preis", "gebühr",
];
const NUMBER_WORDS: &[&str] = &[
    "zero", "oh", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine",
    "ten", "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen",
    "eighteen", "nineteen", "twenty", "thirty", "forty", "fifty", "sixty", "seventy",
    "eighty", "ninety", "hundred", "thousand", "million", "billion", "half", "quarter",
    "first", "second", "third", "fourth", "fifth", "sixth", "seventh", "eighth", "ninth",
    "tenth", "dozen", "couple", "double", "triple",
];

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn amounts_below_one_never_read_as_thousands() {
        for (raw, want) in [
            ("0,125", "0.125"),
            ("0.125", "0.125"),
            ("0 125", "0 125"),
            ("1,250", "1250"),
            ("1 250", "1250"),
            ("1.500,50", "1500.50"),
        ] {
            assert_eq!(normalize_currency_amount(raw), want, "{raw}");
        }
    }

    #[test]
    fn rejects_currency_swaps_and_invented_currency_symbols() {
        let cases = [
            (
                "Let's do some quick planning. Client A, €190,000. 15,000 of which is paid, 15,000 due in 2 weeks. Vendor B, 6,000 US dollar. Vendor C, 2,000 US dollar. Client D, €4,000.",
                "Let's do some quick planning. Client A, $190,000. $15,000 of which is paid, $15,000 due in 2 weeks. Vendor B, $6,000. Vendor C, $2,000. Client D, €4,000.",
            ),
            (
                "Remove 15% from the total and 2,000 for assistance in part 1. Everything should be converted back to Euro.",
                "Remove 15% from the total and $2,000 for assistance in part 1. Everything should be converted back to Euro.",
            ),
            (
                "Remove 15% from the total and 2,000 for assistance. Everything should be converted back to Euro.",
                "Remove 15% from the total and €2,000 for assistance. Everything should be converted back to Euro.",
            ),
            (
                "Client A is €100,000 and Vendor B is $6,000.",
                "Client A is $100,000 and Vendor B is €6,000.",
            ),
            ("It costs €50.", "It costs $50."),
            ("It costs £20.", "It costs $20."),
            ("It costs CHF 500.", "It costs €500."),
            ("It costs 500 yen.", "It costs 500 CNY."),
            ("It costs 50 pounds.", "It costs $50."),
            ("The invoice is 50 Canadian dollars.", "The invoice is $50."),
            ("The invoice is 50 Australian dollars.", "The invoice is $50."),
            ("It costs €50.", "It costs 50."),
            ("Send $1,000 tomorrow.", "Send 1,000 tomorrow."),
            ("Pricing is two cents per task.", "Pricing is $2 per task."),
            ("Pay two thousand into a euro account.", "Pay €2,000 into an account."),
            ("Discount is $10 - 20% off.", "Discount is $10 - $20 off."),
            ("Shipping is 50 dollars per shipment.", "Shipping is 50 cents per shipment."),
            (
                "Paris office owes €500 and London office owes £500.",
                "Paris office owes £500 and London office owes €500.",
            ),
            (
                "Charge the client fifty euros and budget twenty dollars for delivery.",
                "Charge the client $50 and budget €20 for delivery.",
            ),
            (
                "Please look at invoice 123, 50 dollars for delivery on Monday.",
                "Please look at invoice $123, $50 for delivery on Monday.",
            ),
            (
                "Please look at invoice 123, 40 or 50 dollars for delivery on Monday.",
                "Please look at invoice $123, $40 or $50 for delivery on Monday.",
            ),
            ("The package weighs 180 pounds.", "The package weighs £180."),
            (
                "The package weighs 50 pounds and costs extra to ship.",
                "The package weighs £50 and costs extra to ship.",
            ),
            (
                "The contractor charges 50 pounds for each hour.",
                "The contractor charges 50 for each hour.",
            ),
            (
                "The upgrade is CAD 500 for the server.",
                "The upgrade is 500 for the server.",
            ),
            ("Pay 50 before Friday.", "Pay 50$ before Friday."),
            ("Pay 50 before Friday.", "Pay 50 $ before Friday."),
        ];

        for (orig, res) in cases {
            assert_eq!(
                number_or_currency_rejection_reason(orig, res),
                Some("currency-changed"),
                "Expected currency-changed for: {res}"
            );
        }

        let value_drift_cases = [
            ("Two cents per request.", "$0.99 per request."),
            ("The construction budget is $5 million.", "The construction budget is $5."),
            ("The budget is EUR 5 Millionen.", "The budget is EUR 5."),
            ("The account balance is -$500.", "The account balance is $500."),
            (
                "Pricing is between ten and twenty euros.",
                "Pricing is between €10 and €99.",
            ),
            ("API cost is $0.125 per request.", "API cost is $125 per request."),
            ("Shipping is $50 for two boxes.", "Shipping is $50 for 20 boxes."),
            (
                "We raised two point five million dollars.",
                "We raised $5,000,000.",
            ),
        ];

        for (orig, res) in value_drift_cases {
            assert_eq!(
                number_or_currency_rejection_reason(orig, res),
                Some("number-changed"),
                "Expected number-changed for: {res}"
            );
        }
    }

    #[test]
    fn allows_legitimate_currency_normalization_and_non_currency_terms() {
        let cases = [
            (
                "Client A, 190,000 euro. Vendor B, 6,000 US dollar.",
                "Client A, €190,000. Vendor B, $6,000.",
            ),
            ("Client A, 190,000 euro.", "Client A, 190,000 €."),
            ("Client A, 190,000 euro.", "Client A, EUR 190,000."),
            ("Vendor B, 6,000 US dollar.", "Vendor B, $6,000 USD."),
            ("The invoice is 50 Canadian dollars.", "The invoice is CA$50."),
            ("The invoice is 50 Canadian dollars.", "The invoice is $50 CAD."),
            ("The invoice is 50 Australian dollars.", "The invoice is $50 AUD."),
            ("We spend fifteen dollars a day.", "We spend $15 a day."),
            ("Revenue hit five million euros.", "Revenue hit €5,000,000."),
            ("The construction budget is $5 million.", "The construction budget is $5M."),
            (
                "The construction budget is $5 million.",
                "The construction budget is $5,000,000.",
            ),
            ("The account balance is -$500.", "The account balance is $-500."),
            ("The account balance is minus 500 dollars.", "The account balance is -$500."),
            ("Budget is 100k euros.", "Budget is €100k."),
            ("Pricing is 10 to 20 dollars.", "Pricing is $10 to $20."),
            ("Pricing is 10-20 dollars.", "Pricing is $10-$20."),
            ("Pricing is 10, 20, or 30 euros.", "Pricing is €10, €20, or €30."),
            ("Pricing is $10 to 20.", "Pricing is $10 to $20."),
            (
                "Pricing is between ten and twenty euros.",
                "Pricing is between €10 and €20.",
            ),
            ("We quoted two hundred and fifty dollars.", "We quoted $250."),
            (
                "We raised two point five million dollars.",
                "We raised $2,500,000.",
            ),
            ("Performance at two cents per task.", "Performance at $0.02 per task."),
            ("API cost is $0.125 per request.", "API cost is $0.125 per request."),
            ("Fee is 50 cents.", "Fee is $0.50."),
            ("Total is five dollars and fifty cents.", "Total is $5.50."),
            ("Total is 1.500,50 euros.", "Total is €1,500.50."),
            ("There is a 50-dollar fee.", "There is a $50 fee."),
            ("It costs 50 dollars.", "It costs 50 $."),
            ("It costs 50 dollars.", "It costs 50$."),
            ("It costs fifty kronor.", "It costs SEK 50."),
            ("It costs 50 pounds.", "It costs £50."),
            (
                "The contractor charges 50 pounds for each hour.",
                "The contractor charges £50 for each hour.",
            ),
            ("The package weighs 180 pounds.", "The package weighs 180 lbs."),
            (
                "The package weighs 50 pounds and costs extra to ship.",
                "The package weighs 50 lbs and costs extra to ship.",
            ),
            ("I weigh 180 pounds.", "I weigh 180 lbs."),
            ("It costs 500 yen.", "It costs ¥500."),
            ("It costs 500 yuan.", "It costs ¥500."),
            ("Pay in euros euros tomorrow.", "Pay in euros tomorrow."),
            ("One dollar a day.", "$1 a day."),
            (
                "The 12,000 tax is Canadian. The 3,000 is Euro.",
                "The 12,000 tax is Canadian. The 3,000 is Euro.",
            ),
            (
                "Please upgrade the production server to PHP version 8 before shipping the module.",
                "Please upgrade the production server to PHP 8 before shipping the module.",
            ),
            (
                "Check $PATH and $HOME in PHP or CAD with SGD and TRY AGAIN.",
                "Check $PATH and $HOME in PHP or CAD with SGD and TRY AGAIN.",
            ),
            (
                "Don't pound the table or buck the trend.",
                "Do not pound the table or buck the trend.",
            ),
        ];

        for (orig, res) in cases {
            assert_eq!(
                number_or_currency_rejection_reason(orig, res),
                None,
                "Unexpected rejection for: {res}"
            );
        }
        assert!(!changes_currency("A dollar a day.", "$1 a day."));
    }

    #[test]
    fn currency_self_correction_scopes_abandoned_clauses_only() {
        assert_eq!(
            number_or_currency_rejection_reason(
                "Charge them fifty euros, no wait, sixty dollars for the workshop.",
                "Charge them $60 for the workshop."
            ),
            None
        );
        assert_eq!(
            number_or_currency_rejection_reason(
                "Charge them 50 euros, no wait, 60 dollars for the workshop.",
                "Charge them $60 for the workshop."
            ),
            None
        );
        assert_eq!(
            number_or_currency_rejection_reason(
                "Pay €500 on Monday, no wait, Tuesday.",
                "Pay €500 on Tuesday."
            ),
            None
        );
        assert_eq!(
            number_or_currency_rejection_reason(
                "Charge them fifty euros, no wait, sixty dollars for the workshop.",
                "Charge them €60 for the workshop."
            ),
            Some("currency-changed")
        );
        assert_eq!(
            number_or_currency_rejection_reason(
                "The venue deposit is €500. Let's book Monday, no wait, Tuesday.",
                "The venue deposit is 500. Let's book Tuesday."
            ),
            Some("currency-changed")
        );
        assert_eq!(
            number_or_currency_rejection_reason(
                "Charge them fifty euros, no wait, sixty euros for the workshop.",
                "Charge them $60 for the workshop."
            ),
            Some("currency-changed")
        );
    }

    #[test]
    fn direct_ai_cases_reject_currency_swap_and_invented_dollar_sign() {
        let mixed_raw = "Oldendorf, 190,000 euro. 15,000 of which is paid. Navan, 6,000 US dollar.";
        let mixed_swapped = "Oldendorf, $190,000. $15,000 of which is paid. Navan, $6,000.";
        assert_eq!(
            accept_cleanup_output(mixed_raw, mixed_swapped),
            Err("currency-changed")
        );

        let bare_raw =
            "And two thousand for her assistance in part one. Everything should be converted back to Euro.";
        let bare_stamped =
            "And $2,000 for her assistance in part 1. Everything should be converted back to Euro.";
        assert_eq!(
            accept_cleanup_output(bare_raw, bare_stamped),
            Err("currency-changed")
        );
    }

    #[test]
    fn signed_numbers_reject_sign_flip_while_preserving_dates_and_ranges() {
        assert_eq!(
            number_or_currency_rejection_reason(
                "The temperature is -5 degrees.",
                "The temperature is 5 degrees."
            ),
            Some("number-changed")
        );
        assert_eq!(
            number_or_currency_rejection_reason(
                "The temperature is -5 degrees.",
                "The temperature is \u{2212}5 degrees."
            ),
            None
        );
        assert_eq!(
            number_or_currency_rejection_reason(
                "Net delta is (-1,200) this quarter.",
                "Net delta is (-1200) this quarter."
            ),
            None
        );
        assert_eq!(
            number_or_currency_rejection_reason(
                "Net delta is -1,200 this quarter.",
                "Net delta is 1,200 this quarter."
            ),
            Some("number-changed")
        );
        assert_eq!(
            number_or_currency_rejection_reason(
                "The delta is -1/2.",
                "The delta is 1/2."
            ),
            Some("number-changed")
        );
        assert_eq!(
            number_or_currency_rejection_reason(
                "The delta is -1/2.",
                "The delta is \u{2212}1/2."
            ),
            None
        );
        assert_eq!(
            numeric_values("2026-12-12 10-20 COVID-19 (-5) -1/2"),
            vec!["2026-12-12", "10-20", "19", "-5", "-1/2"]
        );
    }
}
