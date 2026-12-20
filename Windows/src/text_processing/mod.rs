//! Resonant Windows text-processing pipeline.
//!
//! Mirrors `Sources/Resonant/TextProcessing/PostProcessor.swift` and its supporting
//! stages (`NumberListSegmenter`, `PauseSegmenter`, `CollapsedRunRepair`,
//! `FragmentedWordRepair`, `SeamCaseRepair`, `FillerRemover`, `ITNProcessor`,
//! `SpokenCommandProcessor`, `DictionaryCorrectionApplier`, `LearnedCasingApplier`,
//! `ContextualEntityRepair`, `TextFormatter`, `QuestionInference`, `WordBoundaryGuard`,
//! `SmartLinkProcessor`, and `SelectionTransformSupport`).

pub mod dictionary;
pub mod fillers;
pub mod formatter;
pub mod itn;
pub(crate) mod question_guard;
pub mod selection_transform;
pub mod smart_links;
pub mod spoken_commands;
pub mod writing_style;

pub use dictionary::{
    post_paste_diff_learn, restore_canonical_casings, CorrectionCandidate,
    CorrectionClassification, CorrectionDiffEngine, DictionaryCorrectionApplier,
    DictionaryCorrectionSnapshot, DiffExtractionResult, LearnedCasingApplier,
};
pub use fillers::FillerRemover;
pub use formatter::{
    ListMarkersPolicy, OpeningCasePolicy, OrdinaryTrailingPeriodState, QuestionInference,
    StylePolicy, TextFormatter, TrailingPeriodPolicy,
};
pub use itn::{
    CurrencyStyler, ITNProcessor, NumberContext, NumericFragmentRepair, PhoneNumberRecomposer,
    PhoneStyle, SpokenCardinal, SpokenCardinalMatch,
};
pub use selection_transform::{
    FastPathResult, SelectionRange, SelectionTransformSupport, SurroundingContext,
};
pub use smart_links::{SmartLink, SmartLinkProcessor, SmartLinkResult};
pub use spoken_commands::SpokenCommandProcessor;
pub use writing_style::{
    apply_opening_case_policy, apply_post_ai_style_policy, apply_post_ai_style_policy_checked,
    apply_post_ai_style_policy_checked_for_sender, apply_trailing_period_policy,
    classify_surface_scope, effective_polish_level, has_valid_target_context,
    introduced_bullet_list, normalize_writing_style_rules, resolve_writing_style_rule,
    should_skip_sentence_case_opening, WritingAutoBullets, WritingOpeningCase, WritingStyleRule,
    WritingStyleScope, WritingTrailingPeriod,
};

use crate::text_processing::dictionary::is_known_common_word;
use crate::text_processing::formatter::capitalized_leading_letter;
use crate::text_processing::itn::{cardinal_word_value, single_digit_word_value};
use crate::text_processing::selection_transform::strip_special_tokens;
use crate::text_processing::smart_links::find_whole_word_case_insensitive_matches;
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::ops::Range;

// ---------------------------------------------------------------------------
// Core Pipeline Configuration & Result Types
// ---------------------------------------------------------------------------

/// Configuration controlling every stage of [`PostProcessor::run`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PostProcessingConfiguration {
    pub remove_fillers_enabled: bool,
    pub remove_false_starts_enabled: bool,
    pub itn_enabled: bool,
    pub auto_punctuation_enabled: bool,
    pub bullet_points_enabled: bool,
    #[serde(default)]
    pub suppress_trailing_punctuation: bool,
    #[serde(default)]
    pub flatten_line_breaks: bool,
    #[serde(default)]
    pub chat_short_message_defaults: bool,
    #[serde(default)]
    pub suppressed_domain_expansion_hosts: HashSet<String>,
    #[serde(default)]
    pub preferred_phone_style: Option<String>,
    #[serde(default)]
    pub learned_word_casings: HashMap<String, String>,
    #[serde(default)]
    pub suppress_leading_capitalization: bool,
    #[serde(default)]
    pub learned_style_policy: StylePolicy,
    #[serde(default)]
    pub smart_links: Vec<SmartLink>,
    #[serde(default)]
    pub email_signoff_name: Option<String>,
}

impl Default for PostProcessingConfiguration {
    fn default() -> Self {
        Self {
            remove_fillers_enabled: true,
            remove_false_starts_enabled: true,
            itn_enabled: true,
            auto_punctuation_enabled: true,
            bullet_points_enabled: false,
            suppress_trailing_punctuation: false,
            flatten_line_breaks: false,
            chat_short_message_defaults: false,
            suppressed_domain_expansion_hosts: HashSet::new(),
            preferred_phone_style: None,
            learned_word_casings: HashMap::new(),
            suppress_leading_capitalization: false,
            learned_style_policy: StylePolicy::INHERIT,
            smart_links: Vec::new(),
            email_signoff_name: None,
        }
    }
}

/// Decoder token timing used by pause-driven segmentation and repair stages.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct TranscriptTokenTiming {
    pub text: String,
    pub start: f64,
    pub end: f64,
}

impl TranscriptTokenTiming {
    pub fn new(text: impl Into<String>, start: f64, end: f64) -> Self {
        Self {
            text: text.into(),
            start,
            end,
        }
    }
}

/// Classification of an entity visible on screen or in the active application context.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ContextEntityKind {
    PersonName,
    PersonHandle,
    ChatChannel,
    FileName,
    FilePath,
    CodeSymbol,
    TicketId,
    SiteDomain,
    AppTerm,
    Other,
}

/// A contextual entity visible in the target window.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ContextEntity {
    pub value: String,
    pub kind: ContextEntityKind,
    #[serde(default)]
    pub spoken_forms: Vec<String>,
}

impl ContextEntity {
    pub fn new(value: impl Into<String>, kind: ContextEntityKind) -> Self {
        Self {
            value: value.into(),
            kind,
            spoken_forms: Vec::new(),
        }
    }

    pub fn with_spoken_forms(mut self, spoken_forms: Vec<String>) -> Self {
        self.spoken_forms = spoken_forms;
        self
    }
}

/// Active application context supplied to post-processing.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
pub struct ContextPacket {
    pub app_name: Option<String>,
    pub window_title: Option<String>,
    #[serde(default)]
    pub entities: Vec<ContextEntity>,
}

/// Per-stage telemetry record (names and length buckets only — never user text).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StageChange {
    pub stage: String,
    pub changed: bool,
    pub before_length_bucket: String,
    pub after_length_bucket: String,
}

/// Text-free trace of what every stage in [`PostProcessor::run`] did.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PostProcessingTrace {
    pub raw_character_count: usize,
    pub final_character_count: usize,
    pub raw_length_bucket: String,
    pub final_length_bucket: String,
    pub changed: bool,
    pub stage_changes: Vec<StageChange>,
    pub word_boundary_guard_stages: Vec<String>,
    pub word_boundary_restored_span_count: usize,
    pub word_boundary_reverted_span_count: usize,
    pub word_boundary_shredded_span_count: usize,
}

impl PostProcessingTrace {
    pub fn length_bucket(count: usize) -> &'static str {
        match count {
            0 => "0",
            1..=24 => "1-24",
            25..=79 => "25-79",
            80..=199 => "80-199",
            200..=499 => "200-499",
            _ => "500+",
        }
    }

    pub fn changed_stage_count(&self) -> usize {
        self.stage_changes.iter().filter(|s| s.changed).count()
    }

    pub fn changed_stage_names(&self) -> Vec<&str> {
        self.stage_changes
            .iter()
            .filter(|s| s.changed)
            .map(|s| s.stage.as_str())
            .collect()
    }
}

/// Output of [`PostProcessor::run`].
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PostProcessingResult {
    pub text: String,
    pub trace: PostProcessingTrace,
    pub context_entity_repair_applied_count: usize,
}

// ---------------------------------------------------------------------------
// PostProcessor (Exact Stages 0 .. 7)
// ---------------------------------------------------------------------------

/// Runs the full synchronous, side-effect-free post-processing pipeline on raw ASR text.
pub struct PostProcessor;

impl PostProcessor {
    pub fn run(
        raw: &str,
        configuration: &PostProcessingConfiguration,
        corrections: &[DictionaryCorrectionSnapshot],
        context_packet: Option<&ContextPacket>,
        token_timings: &[TranscriptTokenTiming],
        language: Option<&str>,
    ) -> PostProcessingResult {
        if raw.is_empty() {
            let bucket = PostProcessingTrace::length_bucket(0).to_string();
            return PostProcessingResult {
                text: String::new(),
                trace: PostProcessingTrace {
                    raw_character_count: 0,
                    final_character_count: 0,
                    raw_length_bucket: bucket.clone(),
                    final_length_bucket: bucket,
                    changed: false,
                    stage_changes: Vec::new(),
                    word_boundary_guard_stages: Vec::new(),
                    word_boundary_restored_span_count: 0,
                    word_boundary_reverted_span_count: 0,
                    word_boundary_shredded_span_count: 0,
                },
                context_entity_repair_applied_count: 0,
            };
        }

        let mut text = raw.to_string();
        let mut known_terms: Vec<String> = corrections.iter().map(|c| c.written.clone()).collect();
        if let Some(pkt) = context_packet {
            known_terms.extend(pkt.entities.iter().map(|e| e.value.clone()));
        }

        let mut log = StageLog::new(WordBoundaryPolicy::stage(language, &known_terms));

        // Stage 0: Strip leaked special tokens (`<|...|>`).
        apply_stage("special_tokens", &mut text, &mut log, false, strip_special_tokens);

        // Stage 0.15: Pause-delimited number lists (when ITN enabled & timings present).
        if configuration.itn_enabled && !token_timings.is_empty() {
            apply_stage("number_list_delimiting", &mut text, &mut log, false, |s| {
                NumberListSegmenter::delimit(s, token_timings)
            });
        } else {
            record_unchanged_stage("number_list_delimiting", &text, &mut log);
        }

        // Stage 0.2: Pause-driven sentence/paragraph segmentation.
        if configuration.auto_punctuation_enabled && !token_timings.is_empty() {
            apply_stage("pause_segmentation", &mut text, &mut log, false, |s| {
                PauseSegmenter::segment(s, token_timings)
            });
        } else {
            record_unchanged_stage("pause_segmentation", &text, &mut log);
        }

        // Stage 0.5: Repair lost SentencePiece boundaries before downstream cleanup.
        apply_stage("collapsed_run_repair", &mut text, &mut log, false, |s| {
            CollapsedRunRepair::repair(s, language, &known_terms, token_timings)
        });

        // Stage 0.6: Repair suspicious intra-word spacing (`t rans format i on` -> `transformation`).
        apply_stage("fragmented_word_repair", &mut text, &mut log, false, |s| {
            FragmentedWordRepair::repair(
                s,
                token_timings,
                language,
                configuration.remove_false_starts_enabled,
            )
        });

        // Stage 0.7: Decode-window seam case repair.
        if configuration.auto_punctuation_enabled {
            apply_stage("seam_case_repair", &mut text, &mut log, false, |s| {
                SeamCaseRepair::repair(s, language)
            });
        } else {
            record_unchanged_stage("seam_case_repair", &text, &mut log);
        }

        // Stage 1: Fillers / false starts.
        apply_stage("filler_removal", &mut text, &mut log, false, |s| {
            FillerRemover::new().process(
                s,
                configuration.remove_fillers_enabled,
                configuration.remove_false_starts_enabled,
            )
        });

        // Stage 2: ITN.
        if configuration.itn_enabled {
            let phone_style = PhoneStyle::from_name(configuration.preferred_phone_style.as_deref());
            apply_stage("itn", &mut text, &mut log, false, |s| {
                ITNProcessor::new().process(
                    s,
                    configuration.auto_punctuation_enabled,
                    phone_style,
                    language,
                )
            });
        } else {
            record_unchanged_stage("itn", &text, &mut log);
        }

        // Stage 2.5: Spoken structural commands ("new line", "new paragraph", "bullet point").
        if configuration.auto_punctuation_enabled {
            apply_stage("spoken_commands", &mut text, &mut log, false, |s| {
                SpokenCommandProcessor::process(s)
            });
        } else {
            record_unchanged_stage("spoken_commands", &text, &mut log);
        }

        // Stage 3: Dictionary corrections (and configured smart links).
        apply_stage("dictionary_correction", &mut text, &mut log, true, |s| {
            DictionaryCorrectionApplier::apply_with_smart_links(
                corrections,
                &configuration.smart_links,
                s,
            )
        });

        // Stage 3.5: Learned casing.
        apply_stage("learned_casing", &mut text, &mut log, false, |s| {
            LearnedCasingApplier::apply(&configuration.learned_word_casings, s)
        });

        // Stage 4: Contextual entity repair.
        let mut context_entity_repair_applied_count = 0usize;
        let dict_written: Vec<&str> = corrections.iter().map(|c| c.written.as_str()).collect();
        apply_stage("contextual_entity_repair", &mut text, &mut log, true, |s| {
            let (repaired, count) = ContextualEntityRepair::repair(
                s,
                context_packet,
                &configuration.suppressed_domain_expansion_hosts,
                &dict_written,
            );
            context_entity_repair_applied_count = count;
            repaired
        });

        // Stage 5: Final formatting.
        apply_stage("final_formatting", &mut text, &mut log, false, |input| {
            let chat_short_message =
                configuration.chat_short_message_defaults && is_short_chat_message(input);
            let capitalize_leading_letters = match configuration.learned_style_policy.opening_case {
                OpeningCasePolicy::Lowercase => false,
                OpeningCasePolicy::SentenceCase => true,
                OpeningCasePolicy::Inherit => !configuration.suppress_leading_capitalization,
            };
            let ensure_trailing_punctuation =
                match configuration.learned_style_policy.trailing_period {
                    TrailingPeriodPolicy::Omit => false,
                    TrailingPeriodPolicy::Require => configuration.auto_punctuation_enabled,
                    TrailingPeriodPolicy::Inherit => {
                        configuration.auto_punctuation_enabled
                            && !configuration.suppress_trailing_punctuation
                            && !chat_short_message
                    }
                };
            let mut styled_input = input.to_string();
            if configuration.learned_style_policy.opening_case == OpeningCasePolicy::Lowercase {
                styled_input = apply_opening_case_policy(&styled_input, OpeningCasePolicy::Lowercase);
            }
            if configuration.auto_punctuation_enabled
                && configuration.learned_style_policy.trailing_period == TrailingPeriodPolicy::Omit
            {
                styled_input = apply_trailing_period_policy(&styled_input, TrailingPeriodPolicy::Omit);
            }
            let finalized = TextFormatter::finalize_for_sender(
                &styled_input,
                configuration.bullet_points_enabled
                    && configuration.learned_style_policy.list_markers != ListMarkersPolicy::Omit,
                ensure_trailing_punctuation,
                capitalize_leading_letters,
                language,
                configuration.email_signoff_name.as_deref(),
            );
            if configuration.learned_style_policy.opening_case == OpeningCasePolicy::Lowercase {
                let written_forms: Vec<String> =
                    corrections.iter().map(|c| c.written.clone()).collect();
                restore_canonical_casings(&written_forms, &configuration.learned_word_casings, &finalized)
            } else {
                finalized
            }
        });

        // Stage 6: Question inference.
        if configuration.auto_punctuation_enabled {
            let append_when_unterminated = configuration.chat_short_message_defaults
                || configuration.learned_style_policy.trailing_period == TrailingPeriodPolicy::Omit;
            apply_stage("question_inference", &mut text, &mut log, false, |s| {
                QuestionInference::apply(s, append_when_unterminated)
            });
        } else {
            record_unchanged_stage("question_inference", &text, &mut log);
        }

        // Stage 7: Line-break flattening.
        if configuration.flatten_line_breaks {
            apply_stage("line_break_flattening", &mut text, &mut log, false, |s| {
                TextFormatter::flattened_line_breaks(s)
            });
        } else {
            record_unchanged_stage("line_break_flattening", &text, &mut log);
        }

        let raw_count = raw.chars().count();
        let final_count = text.chars().count();
        let changed = text != raw;

        PostProcessingResult {
            text,
            trace: PostProcessingTrace {
                raw_character_count: raw_count,
                final_character_count: final_count,
                raw_length_bucket: PostProcessingTrace::length_bucket(raw_count).to_string(),
                final_length_bucket: PostProcessingTrace::length_bucket(final_count).to_string(),
                changed,
                stage_changes: log.stage_changes,
                word_boundary_guard_stages: log.word_boundary_guard_stages,
                word_boundary_restored_span_count: log.word_boundary_restored_span_count,
                word_boundary_reverted_span_count: log.word_boundary_reverted_span_count,
                word_boundary_shredded_span_count: log.word_boundary_shredded_span_count,
            },
            context_entity_repair_applied_count,
        }
    }
}

struct StageLog {
    policy: WordBoundaryPolicy,
    stage_changes: Vec<StageChange>,
    word_boundary_guard_stages: Vec<String>,
    word_boundary_restored_span_count: usize,
    word_boundary_reverted_span_count: usize,
    word_boundary_shredded_span_count: usize,
}

impl StageLog {
    fn new(policy: WordBoundaryPolicy) -> Self {
        Self {
            policy,
            stage_changes: Vec::new(),
            word_boundary_guard_stages: Vec::new(),
            word_boundary_restored_span_count: 0,
            word_boundary_reverted_span_count: 0,
            word_boundary_shredded_span_count: 0,
        }
    }
}

fn apply_stage<F>(
    stage: &str,
    text: &mut String,
    log: &mut StageLog,
    allows_word_joins: bool,
    transform: F,
) where
    F: FnOnce(&str) -> String,
{
    let before = text.clone();
    let mut after = transform(&before);

    let policy = if allows_word_joins {
        log.policy.allowing_word_joins()
    } else {
        log.policy.clone()
    };
    let guarded = WordBoundaryGuard::restore(&before, &after, &policy);
    if guarded.changed_text() {
        after = guarded.text;
        log.word_boundary_guard_stages.push(stage.to_string());
        log.word_boundary_restored_span_count += guarded.restored_span_count;
        log.word_boundary_reverted_span_count += guarded.reverted_span_count;
        log.word_boundary_shredded_span_count += guarded.shredded_span_count;
    }

    log.stage_changes.push(StageChange {
        stage: stage.to_string(),
        changed: after != before,
        before_length_bucket: PostProcessingTrace::length_bucket(before.chars().count()).to_string(),
        after_length_bucket: PostProcessingTrace::length_bucket(after.chars().count()).to_string(),
    });
    *text = after;
}

fn record_unchanged_stage(stage: &str, text: &str, log: &mut StageLog) {
    let bucket = PostProcessingTrace::length_bucket(text.chars().count()).to_string();
    log.stage_changes.push(StageChange {
        stage: stage.to_string(),
        changed: false,
        before_length_bucket: bucket.clone(),
        after_length_bucket: bucket,
    });
}

fn is_short_chat_message(text: &str) -> bool {
    !text.contains('\n') && text.split_whitespace().count() <= 12
}

// ---------------------------------------------------------------------------
// Stage 0.15: NumberListSegmenter
// ---------------------------------------------------------------------------

pub struct NumberListSegmenter;

impl NumberListSegmenter {
    pub const LIST_GAP_SECONDS: f64 = 0.3;
    pub const MAX_LIST_GAP_SECONDS: f64 = PauseSegmenter::PARAGRAPH_GAP_SECONDS;

    pub fn delimit(text: &str, timings: &[TranscriptTokenTiming]) -> String {
        if timings.len() < 2 {
            return text.to_string();
        }
        let words: Vec<&str> = text.split(' ').filter(|w| !w.is_empty()).collect();
        if words.len() < 3 {
            return text.to_string();
        }
        let Some(word_timings) = PauseSegmenter::align(&words, timings) else {
            return text.to_string();
        };

        let values: Vec<Option<u64>> = words.iter().map(|w| number_list_value(w)).collect();
        let mut delimited: Vec<String> = words.iter().map(|w| (*w).to_string()).collect();
        let mut changed = false;
        let mut index = 0;

        while index < words.len() {
            if values[index].is_none() {
                index += 1;
                continue;
            }
            let mut end = index;
            while end + 1 < words.len() && values[end + 1].is_some() {
                end += 1;
            }
            if end - index >= 2 {
                for pair in index..end {
                    let (Some(lead), Some(trail)) = (values[pair], values[pair + 1]) else {
                        continue;
                    };
                    if lead.max(trail) < 10 {
                        continue;
                    }
                    let gap = word_timings[pair + 1].0 - word_timings[pair].1;
                    if gap >= Self::LIST_GAP_SECONDS && gap < Self::MAX_LIST_GAP_SECONDS {
                        delimited[pair].push(',');
                        changed = true;
                    }
                }
            }
            index = end + 1;
        }

        if changed {
            delimited.join(" ")
        } else {
            text.to_string()
        }
    }
}

fn number_list_value(word: &str) -> Option<u64> {
    let lower = word.to_lowercase();
    if lower == "zero" {
        return Some(0);
    }
    if let Some(val) = cardinal_word_value(&lower) {
        return Some(val);
    }
    if !word.is_empty() && word.len() <= 4 && word.bytes().all(|b| b.is_ascii_digit()) {
        return word.parse::<u64>().ok();
    }
    None
}

// ---------------------------------------------------------------------------
// Stage 0.2: PauseSegmenter
// ---------------------------------------------------------------------------

const PAUSE_CONTINUATION_OPENERS: &[&str] = &[
    "and", "but", "or", "so", "because", "which", "that", "then", "with", "for", "to", "of", "in",
    "on", "at", "like", "as", "if", "when", "while", "though", "although", "unless",
];

const PAUSE_CORRECTION_CUES: &[(&str, &str)] = &[
    ("no", "wait"),
    ("no", "actually"),
    ("wait", "no"),
    ("wait", "actually"),
    ("sorry", "no"),
    ("actually", "no"),
    ("actually", "wait"),
    ("scratch", "that"),
    ("scratch", "this"),
    ("strike", "that"),
    ("scrap", "that"),
    ("never", "mind"),
    ("cancel", "that"),
    ("forget", "that"),
    ("i", "mean"),
    ("i", "meant"),
    ("or", "rather"),
];

const PAUSE_UNFINISHED_TRAILING: &[&str] = &[
    "a", "an", "the", "this", "that", "these", "those", "my", "your", "his", "her", "its", "our",
    "their", "some", "any", "no", "every", "is", "are", "was", "were", "be", "been", "being", "am",
    "have", "has", "had", "do", "does", "did", "will", "would", "shall", "should", "can", "could",
    "may", "might", "must", "and", "but", "or", "nor", "so", "yet", "because", "since", "while",
    "to", "for", "in", "on", "at", "by", "with", "from", "of", "about", "into", "over", "under",
    "between", "through", "during", "before", "after", "without", "within", "very", "really",
    "quite", "not",
];

const PAUSE_HESITATION_FILLERS: &[&str] = &["um", "uh", "er", "ah", "hmm", "hm", "mhm"];

pub struct PauseSegmenter;

impl PauseSegmenter {
    pub const SENTENCE_GAP_SECONDS: f64 = 0.6;
    pub const PARAGRAPH_GAP_SECONDS: f64 = 1.6;
    pub const ANNOTATION_GAP_SECONDS: f64 = 0.35;
    pub const PAUSE_MARKER: &'static str = "<pause>";

    pub fn align(words: &[&str], timings: &[TranscriptTokenTiming]) -> Option<Vec<(f64, f64)>> {
        let mut result = Vec::with_capacity(words.len());
        let mut token_idx = 0usize;

        for &word in words {
            let target = normalize_alnum(word);
            if target.is_empty() {
                return None;
            }
            let mut acc = String::new();
            let mut start: Option<f64> = None;
            let mut end = 0.0;

            while token_idx < timings.len() && acc.len() < target.len() {
                let timing = &timings[token_idx];
                token_idx += 1;
                let piece = normalize_alnum(&timing.text);
                if piece.is_empty() {
                    continue;
                }
                if start.is_none() {
                    start = Some(timing.start);
                }
                acc.push_str(&piece);
                end = timing.end;
            }

            if acc != target {
                return None;
            }
            result.push((start?, end));
        }

        Some(result)
    }

    pub fn segment(text: &str, timings: &[TranscriptTokenTiming]) -> String {
        if timings.len() < 2 {
            return text.to_string();
        }
        let words: Vec<&str> = text.split(' ').filter(|w| !w.is_empty()).collect();
        if words.len() < 3 {
            return text.to_string();
        }
        let Some(word_timings) = Self::align(&words, timings) else {
            return text.to_string();
        };

        let model_punctuated = text
            .chars()
            .any(|c| matches!(c, ',' | ';' | ':' | '.' | '!' | '?' | '…'));

        let mut output = String::with_capacity(text.len() + 16);
        let mut capitalize_next = false;

        for idx in 0..words.len() {
            let mut word = words[idx].to_string();
            if capitalize_next {
                word = capitalized_leading_letter(&word);
                capitalize_next = false;
            }
            if idx + 1 >= words.len() {
                output.push_str(&word);
                break;
            }

            let gap = word_timings[idx + 1].0 - word_timings[idx].1;
            let next_starts_cue = starts_pause_correction_cue(&words, idx + 1);

            if model_punctuated {
                if gap >= Self::SENTENCE_GAP_SECONDS
                    && ends_with_terminal_punct(&word)
                    && !next_starts_cue
                {
                    output.push_str(&word);
                    output.push_str(if gap >= Self::PARAGRAPH_GAP_SECONDS {
                        "\n\n"
                    } else {
                        " "
                    });
                    capitalize_next = true;
                } else {
                    output.push_str(&word);
                    output.push(' ');
                }
                continue;
            }

            let cur_norm = normalize_alnum(&word);
            let next_norm = normalize_alnum(words[idx + 1]);
            if PAUSE_HESITATION_FILLERS.contains(&cur_norm.as_str())
                || PAUSE_HESITATION_FILLERS.contains(&next_norm.as_str())
            {
                output.push_str(&word);
                output.push(' ');
            } else if gap >= Self::PARAGRAPH_GAP_SECONDS
                && !PAUSE_UNFINISHED_TRAILING.contains(&cur_norm.as_str())
                && !next_starts_cue
            {
                output.push_str(&word);
                output.push_str(".\n\n");
                capitalize_next = true;
            } else if gap >= Self::SENTENCE_GAP_SECONDS
                && !PAUSE_UNFINISHED_TRAILING.contains(&cur_norm.as_str())
                && !PAUSE_CONTINUATION_OPENERS.contains(&next_norm.as_str())
                && !next_starts_cue
            {
                output.push_str(&word);
                output.push_str(". ");
                capitalize_next = true;
            } else {
                output.push_str(&word);
                output.push(' ');
            }
        }

        output
    }
}

fn starts_pause_correction_cue(words: &[&str], idx: usize) -> bool {
    if idx + 1 >= words.len() {
        return false;
    }
    let a = normalize_alnum(words[idx]);
    let b = normalize_alnum(words[idx + 1]);
    PAUSE_CORRECTION_CUES
        .iter()
        .any(|&(c0, c1)| c0 == a && c1 == b)
}

fn ends_with_terminal_punct(word: &str) -> bool {
    word.chars()
        .last()
        .is_some_and(|c| matches!(c, '.' | '!' | '?' | '…'))
}

fn normalize_alnum(s: &str) -> String {
    s.to_lowercase()
        .chars()
        .filter(|c| c.is_alphanumeric())
        .collect()
}

// ---------------------------------------------------------------------------
// Stage 0.5: CollapsedRunRepair
// ---------------------------------------------------------------------------

const ENGLISH_FUNCTION_WORDS: &[&str] = &[
    "a", "an", "the", "i", "you", "we", "they", "he", "she", "it", "me", "us", "them", "him",
    "her", "my", "your", "our", "their", "his", "its", "this", "that", "these", "those", "and",
    "or", "but", "so", "if", "when", "while", "because", "as", "to", "of", "in", "on", "at", "for",
    "with", "from", "by", "about", "into", "is", "are", "was", "were", "be", "been", "being", "am",
    "have", "has", "had", "do", "does", "did", "will", "would", "can", "could", "should", "may",
    "might", "must", "not", "no", "yes", "want", "need", "use", "like", "just",
];

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum TokenShape {
    Text,
    Address,
    EmailWithLeadingLetters,
}

pub struct CollapsedRunRepair;

impl CollapsedRunRepair {
    const MIN_RUN_LENGTH: usize = 10;
    const MIN_FRAGMENT_LENGTH: usize = 6;

    pub fn repair(
        text: &str,
        language: Option<&str>,
        known_terms: &[String],
        _timings: &[TranscriptTokenTiming],
    ) -> String {
        let mut result = text.to_string();

        // Only segment English/unspecified collapsed runs where our lexicon is valid.
        let english_ok = language.is_none_or(|l| l.to_lowercase().starts_with("en"));
        if english_ok && result.chars().count() >= Self::MIN_RUN_LENGTH {
            let term_keys = WordBoundaryGuard::term_keys(known_terms);
            let mut edits: Vec<(Range<usize>, String)> = Vec::new();
            let mut cursor = 0usize;

            while cursor < result.len() {
                while cursor < result.len()
                    && result[cursor..].chars().next().unwrap().is_whitespace()
                {
                    cursor += result[cursor..].chars().next().unwrap().len_utf8();
                }
                let start = cursor;
                while cursor < result.len()
                    && !result[cursor..].chars().next().unwrap().is_whitespace()
                {
                    cursor += result[cursor..].chars().next().unwrap().len_utf8();
                }
                if start < cursor {
                    let token = &result[start..cursor];
                    if token.chars().count() >= Self::MIN_RUN_LENGTH {
                        if let Some(fixed) = segment_collapsed_token(token, &term_keys) {
                            edits.push((start..cursor, fixed));
                        }
                    }
                }
            }

            for (range, repl) in edits.into_iter().rev() {
                result.replace_range(range, &repl);
            }
        }

        repair_email_address_whitespace(&result)
    }
}

fn classify_token_shape(token: &str) -> TokenShape {
    let chars: Vec<char> = token.chars().collect();
    let Some(first) = chars.iter().position(|c| c.is_alphanumeric()) else {
        return TokenShape::Text;
    };
    let last = chars.iter().rposition(|c| c.is_alphanumeric()).unwrap();
    if chars[..first].iter().any(|&c| c == '#' || c == '@') {
        return TokenShape::Address;
    }
    let core = &chars[first..=last];
    if let Some(at) = core.iter().position(|&c| c == '@') {
        let local = &core[..at];
        return if !local.is_empty() && local.iter().all(|c| c.is_alphabetic()) {
            TokenShape::EmailWithLeadingLetters
        } else {
            TokenShape::Address
        };
    }
    if core
        .iter()
        .any(|&c| matches!(c, '/' | '\\' | '_' | '#'))
    {
        return TokenShape::Address;
    }
    if core.len() >= 3 {
        for i in 1..core.len() - 1 {
            if core[i] == '.' && core[i - 1].is_alphanumeric() && core[i + 1].is_alphanumeric() {
                return TokenShape::Address;
            }
        }
    }
    TokenShape::Text
}

fn segment_collapsed_token(token: &str, term_keys: &HashSet<String>) -> Option<String> {
    if contains_unspaced_script(token) {
        return None;
    }
    let shape = classify_token_shape(token);
    if shape == TokenShape::Address {
        return None;
    }
    if shape == TokenShape::EmailWithLeadingLetters {
        let at_pos = token.find('@')?;
        let local = &token[..at_pos];
        let rest = &token[at_pos..];
        if local.chars().count() < CollapsedRunRepair::MIN_FRAGMENT_LENGTH
            || is_known_lexicon_word(&local.to_lowercase(), term_keys)
        {
            return None;
        }
        let words = dp_segment_words(local, term_keys)?;
        if words.len() >= 3 && has_prose_function_words(&words) {
            let prose = words[..words.len() - 1].join(" ");
            let handle = &words[words.len() - 1];
            return Some(format!("{prose} {handle}{rest}"));
        }
        return None;
    }

    // Plain letter-only core (preserve leading/trailing punctuation)
    let first_alnum = token.find(|c: char| c.is_alphabetic())?;
    let last_alnum_start = token.rfind(|c: char| c.is_alphabetic())?;
    let last_ch = token[last_alnum_start..].chars().next()?;
    let last_alnum_end = last_alnum_start + last_ch.len_utf8();
    let core = &token[first_alnum..last_alnum_end];
    if !core.chars().all(|c| c.is_alphabetic())
        || core.chars().count() < CollapsedRunRepair::MIN_RUN_LENGTH
        || is_known_lexicon_word(&core.to_lowercase(), term_keys)
    {
        return None;
    }
    // CamelCase identifiers are intentional, not collapsed prose.
    if looks_like_camel_case(core) {
        return None;
    }
    let words = dp_segment_words(core, term_keys)?;
    let min_words = if core.chars().count() > 20 { 4 } else { 3 };
    if words.len() >= min_words && has_prose_function_words(&words) {
        return Some(format!(
            "{}{}{}",
            &token[..first_alnum],
            words.join(" "),
            &token[last_alnum_end..]
        ));
    }
    None
}

fn looks_like_camel_case(s: &str) -> bool {
    let chars: Vec<char> = s.chars().collect();
    if chars.len() < 4 {
        return false;
    }
    chars
        .windows(2)
        .any(|w| w[0].is_lowercase() && w[1].is_uppercase())
}

fn is_known_lexicon_word(lower: &str, term_keys: &HashSet<String>) -> bool {
    term_keys.contains(lower) || is_known_common_word(lower)
}

fn has_prose_function_words(words: &[String]) -> bool {
    let fn_count = words
        .iter()
        .filter(|w| ENGLISH_FUNCTION_WORDS.contains(&w.to_lowercase().as_str()))
        .count();
    fn_count >= 1
}

/// Dynamic programming word segmentation maximizing average word length (fewest words).
fn dp_segment_words(fragment: &str, term_keys: &HashSet<String>) -> Option<Vec<String>> {
    if !fragment.is_ascii() {
        return None;
    }
    let lower = fragment.to_lowercase();
    let n = lower.len();
    // dp[i] = Some((word_count, single_letter_count, prev_index))
    let mut dp: Vec<Option<(usize, usize, usize)>> = vec![None; n + 1];
    dp[0] = Some((0, 0, 0));

    for i in 1..=n {
        let start_min = i.saturating_sub(24);
        for j in start_min..i {
            let Some((prev_words, prev_singles, _)) = dp[j] else {
                continue;
            };
            let piece = &lower[j..i];
            let valid = if piece.len() == 1 {
                matches!(piece, "a" | "i")
            } else {
                is_known_lexicon_word(piece, term_keys)
            };
            if !valid {
                continue;
            }
            let cand_words = prev_words + 1;
            let cand_singles = prev_singles + usize::from(piece.len() == 1);
            let better = match dp[i] {
                None => true,
                Some((bw, bs, _)) => (cand_words, cand_singles) < (bw, bs),
            };
            if better {
                dp[i] = Some((cand_words, cand_singles, j));
            }
        }
    }

    dp[n]?;
    let mut pieces = Vec::new();
    let mut cur = n;
    while cur > 0 {
        let (_, _, prev) = dp[cur]?;
        pieces.push(fragment[prev..cur].to_string());
        cur = prev;
    }
    pieces.reverse();
    Some(pieces)
}

/// Repairs emails that lost/gained whitespace around `@` or `.`, e.g. `mail@example. com` -> `mail@example.com`.
fn repair_email_address_whitespace(text: &str) -> String {
    if !text.contains('@') {
        return text.to_string();
    }
    let mut out = text.to_string();
    let bytes = out.as_bytes();
    let mut edits: Vec<(Range<usize>, String)> = Vec::new();
    let mut idx = 0;

    while idx < bytes.len() {
        if bytes[idx] == b'@' {
            // Walk left over local part (allowing spaces before '@')
            let mut left = idx;
            while left > 0 && bytes[left - 1] == b' ' {
                left -= 1;
            }
            let local_end = left;
            while left > 0
                && (bytes[left - 1].is_ascii_alphanumeric()
                    || matches!(bytes[left - 1], b'.' | b'_' | b'%' | b'+' | b'-'))
            {
                left -= 1;
            }
            // Walk right over domain allowing spaces around '@' and '.'
            let mut right = idx + 1;
            while right < bytes.len() && bytes[right] == b' ' {
                right += 1;
            }
            let dom_start = right;
            let mut saw_dot = false;
            let mut last_label_end = dom_start;
            while right < bytes.len() {
                let lbl_start = right;
                while right < bytes.len()
                    && (bytes[right].is_ascii_alphanumeric() || bytes[right] == b'-')
                {
                    right += 1;
                }
                if right == lbl_start {
                    break;
                }
                last_label_end = right;
                // Check for optional spaces + '.' + optional spaces + label
                let mut probe = right;
                while probe < bytes.len() && bytes[probe] == b' ' {
                    probe += 1;
                }
                if probe < bytes.len() && bytes[probe] == b'.' {
                    probe += 1;
                    while probe < bytes.len() && bytes[probe] == b' ' {
                        probe += 1;
                    }
                    if probe < bytes.len() && bytes[probe].is_ascii_alphanumeric() {
                        saw_dot = true;
                        right = probe;
                        continue;
                    }
                }
                break;
            }

            if left < local_end && saw_dot && last_label_end > dom_start {
                let raw_span = &out[left..last_label_end];
                if raw_span.contains(' ') {
                    let compact: String = raw_span.chars().filter(|c| !c.is_whitespace()).collect();
                    edits.push((left..last_label_end, compact));
                }
                idx = last_label_end;
                continue;
            }
        }
        idx += 1;
    }

    for (range, repl) in edits.into_iter().rev() {
        out.replace_range(range, &repl);
    }
    out
}

// ---------------------------------------------------------------------------
// Stage 0.6: FragmentedWordRepair
// ---------------------------------------------------------------------------

const EXTRA_KNOWN_WHOLE_WORDS: &[&str] = &[
    "diarisation",
    "diarization",
    "reprompt",
    "reprompted",
    "reprompting",
    "reprompts",
    "transformation",
    "configuration",
    "implementation",
    "transcription",
    "documentation",
    "authentication",
    "authorization",
    "infrastructure",
    "international",
    "communication",
    "recommendation",
    "understanding",
    "automatically",
    "significantly",
    "approximately",
    "accessibility",
    "compatibility",
    "responsibility",
    "underneath",
];

pub struct FragmentedWordRepair;

impl FragmentedWordRepair {
    const MAX_WINDOW_WORD_COUNT: usize = WordBoundaryGuard::MAXIMUM_LEGITIMATE_FRAGMENT_COUNT;
    const MAX_MERGED_LETTER_COUNT: usize = WordBoundaryGuard::MAXIMUM_LEGITIMATE_MERGED_LENGTH;
    const MIN_JOINED_LENGTH: usize = 8;

    pub fn repair(
        text: &str,
        timings: &[TranscriptTokenTiming],
        language: Option<&str>,
        remove_false_starts: bool,
    ) -> String {
        let mut result = repair_known_compound_splits(text);
        let english_ok = language.is_none_or(|l| l.to_lowercase().starts_with("en"));

        if english_ok {
            result = repair_multi_fragment_words(&result);
        }
        if remove_false_starts {
            result = repair_clipped_prefix_restart(&result, timings);
        }
        result
    }
}

fn repair_known_compound_splits(text: &str) -> String {
    let mut result = text.to_string();
    for (phrase, replacement) in [("every thing", "everything"), ("under neath", "underneath")] {
        let matches = find_whole_word_case_insensitive_matches(&result, phrase);
        for range in matches.into_iter().rev() {
            let matched = &result[range.clone()];
            let repl = if matched.chars().next().is_some_and(|c| c.is_uppercase()) {
                capitalized_leading_letter(replacement)
            } else {
                replacement.to_string()
            };
            result.replace_range(range, &repl);
        }
    }
    result
}

fn is_fragment_target_word(lower: &str) -> bool {
    is_known_common_word(lower) || EXTRA_KNOWN_WHOLE_WORDS.contains(&lower)
}

fn repair_multi_fragment_words(text: &str) -> String {
    // Collect letter-only whitespace-separated tokens with their byte spans.
    let mut tokens: Vec<(Range<usize>, &str)> = Vec::new();
    let mut start: Option<usize> = None;
    for (idx, ch) in text.char_indices() {
        if !ch.is_whitespace() {
            if start.is_none() {
                start = Some(idx);
            }
        } else if let Some(s) = start.take() {
            tokens.push((s..idx, &text[s..idx]));
        }
    }
    if let Some(s) = start {
        tokens.push((s..text.len(), &text[s..]));
    }
    if tokens.len() < 3 {
        return text.to_string();
    }

    let mut edits: Vec<(Range<usize>, String)> = Vec::new();
    let mut i = 0;

    while i + 2 < tokens.len() {
        let max_k = (tokens.len() - i).min(FragmentedWordRepair::MAX_WINDOW_WORD_COUNT);
        let mut matched_span: Option<(usize, String)> = None;

        for k in (3..=max_k).rev() {
            let slice = &tokens[i..i + k];
            // Must be strictly lowercase ASCII letters separated only by horizontal spaces,
            // with at least 2 fragments that are NOT standalone common words (or single letters).
            let all_letters = slice
                .iter()
                .all(|(_, t)| !t.is_empty() && t.chars().all(|c| c.is_ascii_alphabetic()));
            if !all_letters {
                continue;
            }
            let all_spaces = slice.windows(2).all(|w| {
                let gap = &text[w[0].0.end..w[1].0.start];
                !gap.is_empty() && gap.chars().all(|c| c == ' ' || c == '\t')
            });
            if !all_spaces {
                continue;
            }
            let non_word_fragments = slice
                .iter()
                .filter(|(_, t)| {
                    let l = t.to_lowercase();
                    l.len() == 1 || !is_known_common_word(&l)
                })
                .count();
            if non_word_fragments < 2 {
                continue;
            }

            let joined: String = slice.iter().map(|(_, t)| *t).collect();
            let joined_len = joined.chars().count();
            if joined_len < FragmentedWordRepair::MIN_JOINED_LENGTH
                || joined_len > FragmentedWordRepair::MAX_MERGED_LETTER_COUNT
            {
                continue;
            }
            if is_fragment_target_word(&joined.to_lowercase()) {
                matched_span = Some((k, joined));
                break;
            }
        }

        if let Some((k, joined)) = matched_span {
            edits.push((tokens[i].0.start..tokens[i + k - 1].0.end, joined));
            i += k;
        } else {
            i += 1;
        }
    }

    let mut out = text.to_string();
    for (range, repl) in edits.into_iter().rev() {
        out.replace_range(range, &repl);
    }
    out
}

/// Removes clipped single-letter false-start restarts like `"send it to s Sarah"` -> `"send it to Sarah"`.
fn repair_clipped_prefix_restart(text: &str, _timings: &[TranscriptTokenTiming]) -> String {
    let mut tokens: Vec<(Range<usize>, &str)> = Vec::new();
    let mut start: Option<usize> = None;
    for (idx, ch) in text.char_indices() {
        if !ch.is_whitespace() {
            if start.is_none() {
                start = Some(idx);
            }
        } else if let Some(s) = start.take() {
            tokens.push((s..idx, &text[s..idx]));
        }
    }
    if let Some(s) = start {
        tokens.push((s..text.len(), &text[s..]));
    }
    if tokens.len() < 2 {
        return text.to_string();
    }

    let mut deletions: Vec<Range<usize>> = Vec::new();
    for i in 0..tokens.len() - 1 {
        let cur = tokens[i].1;
        let next = tokens[i + 1].1;
        if cur.len() == 1
            && cur.bytes().all(|b| b.is_ascii_lowercase())
            && !matches!(cur, "a" | "i")
            && next.len() >= 3
            && next
                .chars()
                .next()
                .is_some_and(|c| c.to_ascii_lowercase() == cur.chars().next().unwrap())
        {
            let gap = &text[tokens[i].0.end..tokens[i + 1].0.start];
            if !gap.is_empty() && gap.chars().all(|c| c == ' ' || c == '\t') {
                deletions.push(tokens[i].0.start..tokens[i + 1].0.start);
            }
        }
    }

    let mut out = text.to_string();
    for range in deletions.into_iter().rev() {
        out.replace_range(range, "");
    }
    out
}

// ---------------------------------------------------------------------------
// Stage 0.7: SeamCaseRepair
// ---------------------------------------------------------------------------

const SEAM_SENTENCE_OPENERS: &[&str] = &[
    "i", "i'm", "i've", "i'll", "i'd", "you", "we", "they", "he", "she", "it", "it's", "this",
    "these", "those", "there's", "let's", "please", "add", "remove", "use", "change", "put",
    "move", "delete", "send", "create", "update", "include", "keep", "try", "check", "take",
    "give", "show", "write", "tell", "ask", "look", "find", "fix", "yeah", "yes", "okay",
];

const SEAM_COMMON_WORDS: &[&str] = &[
    "a", "an", "the", "and", "or", "but", "so", "also", "like", "from", "can", "could", "would",
    "should", "do", "on", "in", "at", "to", "of", "for", "with", "about", "into", "by", "as", "if",
    "then", "than", "that", "which", "who", "whom", "whose", "is", "was", "are", "were", "be",
    "been", "being", "am", "has", "have", "had", "does", "did", "very", "really", "just",
    "usually", "actually", "maybe", "probably", "always", "never", "still", "already", "even",
    "only", "too", "yeah", "yes", "okay", "oh", "not", "all", "some", "any", "more", "most",
    "much", "many", "our", "your", "their", "my", "his", "her", "its", "now", "here", "there",
    "where", "when", "why", "how", "what", "because", "since", "while", "though", "although",
    "know", "think", "mean", "need", "want", "number",
];

const SEAM_ALWAYS_CAPITALIZED: &[&str] = &["i", "i'm", "i've", "i'll", "i'd"];

const SEAM_UNFINISHED_WORDS: &[&str] = &[
    "a", "an", "the", "this", "that", "these", "those", "my", "your", "his", "her", "its", "our",
    "their", "some", "any", "no", "every", "is", "are", "was", "were", "be", "been", "being", "am",
    "have", "has", "had", "do", "does", "did", "will", "would", "shall", "should", "can", "could",
    "may", "might", "must", "and", "but", "or", "nor", "so", "yet", "because", "since", "while",
    "to", "for", "in", "on", "at", "by", "with", "from", "of", "about", "into", "over", "under",
    "between", "through", "during", "before", "after", "without", "within", "very", "really",
    "quite", "not", "how", "what", "where", "when", "why", "which", "who", "if", "than", "as",
    "like", "then", "normally", "gonna", "get", "realized", "looks", "um", "uh", "er", "ah", "hmm",
    "prove", "know", "think", "say", "said", "mean", "want", "need",
];

const GERMAN_FUNCTION_WORDS: &[&str] = &[
    "der", "das", "und", "ist", "nicht", "ich", "wir", "für", "mit", "ein", "eine", "einen",
    "dass", "auch", "sind", "haben", "wie", "dem", "den", "sehr", "aber", "oder", "bitte", "danke",
    "vielen", "habe",
];

pub struct SeamCaseRepair;

impl SeamCaseRepair {
    pub fn repair(text: &str, language: Option<&str>) -> String {
        if let Some(lang) = language {
            if !lang.to_lowercase().starts_with("en") {
                return text.to_string();
            }
        }
        let step1 = remove_capitalized_repeats(text);
        repair_stray_capitals(&step1)
    }
}

fn is_seam_common(lower: &str) -> bool {
    SEAM_SENTENCE_OPENERS.contains(&lower) || SEAM_COMMON_WORDS.contains(&lower)
}

fn seam_word_tokens(text: &str) -> Vec<(Range<usize>, &str)> {
    let mut out = Vec::new();
    let mut start: Option<usize> = None;
    for (idx, ch) in text.char_indices() {
        if ch.is_alphabetic() || matches!(ch, '\'' | '’') {
            if start.is_none() {
                start = Some(idx);
            }
        } else if let Some(s) = start.take() {
            out.push((s..idx, &text[s..idx]));
        }
    }
    if let Some(s) = start {
        out.push((s..text.len(), &text[s..]));
    }
    out
}

fn remove_capitalized_repeats(text: &str) -> String {
    let tokens = seam_word_tokens(text);
    if tokens.len() < 2 {
        return text.to_string();
    }
    let mut deletions: Vec<Range<usize>> = Vec::new();
    let mut i = 0;

    while i < tokens.len() {
        let mut removed = false;
        for len in (1..=3).rev() {
            if i + 2 * len > tokens.len() {
                continue;
            }
            let first = &tokens[i..i + len];
            let second = &tokens[i + len..i + 2 * len];
            // Single space between every adjacent pair
            let single_spaces = (0..2 * len - 1)
                .all(|k| &text[tokens[i + k].0.end..tokens[i + k + 1].0.start] == " ");
            if !single_spaces {
                continue;
            }
            let f_str = &text[first[0].0.start..first[len - 1].0.end];
            let s_str = &text[second[0].0.start..second[len - 1].0.end];
            if f_str != s_str
                && f_str.to_lowercase() == s_str.to_lowercase()
                && f_str.chars().next().is_some_and(|c| c.is_lowercase())
                && s_str.chars().next().is_some_and(|c| c.is_uppercase())
                && is_seam_common(&first[0].1.to_lowercase())
            {
                deletions.push(first[len - 1].0.end..second[len - 1].0.end);
                i += 2 * len;
                removed = true;
                break;
            }
        }
        if !removed {
            i += 1;
        }
    }

    let mut out = text.to_string();
    for range in deletions.into_iter().rev() {
        out.replace_range(range, "");
    }
    out
}

fn repair_stray_capitals(text: &str) -> String {
    let tokens = seam_word_tokens(text);
    if tokens.len() < 2 {
        return text.to_string();
    }

    let mut edits: Vec<(Range<usize>, String)> = Vec::new();

    for i in 0..tokens.len() - 1 {
        let (ref prev_r, prev_s) = tokens[i];
        let (ref cap_r, cap_s) = tokens[i + 1];

        if &text[prev_r.end..cap_r.start] != " " {
            continue;
        }
        // Previous word must start lowercase and not follow '.' or '-'
        if !prev_s.chars().next().is_some_and(|c| c.is_lowercase()) {
            continue;
        }
        if prev_r.start > 0
            && text[..prev_r.start]
                .chars()
                .next_back()
                .is_some_and(|c| c == '.' || c == '-')
        {
            continue;
        }
        // Capitalized word: uppercase first char, rest lowercase/apostrophe
        let mut cap_chars = cap_s.chars();
        let Some(first_c) = cap_chars.next() else {
            continue;
        };
        if !first_c.is_uppercase()
            || !cap_chars.all(|c| c.is_lowercase() || matches!(c, '\'' | '’'))
        {
            continue;
        }

        let lowered = cap_s.to_lowercase().replace('’', "'");
        if !is_seam_common(&lowered)
            || SEAM_ALWAYS_CAPITALIZED.contains(&lowered.as_str())
            || lowered == "a"
            || sentence_looks_german(cap_r, text)
        {
            continue;
        }

        // Capitalized follower vetoes (title/name like "the Do More section")
        if i + 2 < tokens.len()
            && &text[cap_r.end..tokens[i + 2].0.start] == " "
            && tokens[i + 2]
                .1
                .chars()
                .next()
                .is_some_and(|c| c.is_uppercase())
        {
            continue;
        }

        let prev_lower = prev_s.to_lowercase();
        if !SEAM_UNFINISHED_WORDS.contains(&prev_lower.as_str())
            && SEAM_SENTENCE_OPENERS.contains(&lowered.as_str())
        {
            edits.push((prev_r.end..prev_r.end, ".".to_string()));
        } else {
            edits.push((cap_r.clone(), lowered));
        }
    }

    let mut out = text.to_string();
    for (range, repl) in edits.into_iter().rev() {
        out.replace_range(range, &repl);
    }
    out
}

fn sentence_looks_german(range: &Range<usize>, text: &str) -> bool {
    let start = text[..range.start]
        .rfind(|c: char| matches!(c, '.' | '!' | '?' | '\n'))
        .map(|pos| pos + 1)
        .unwrap_or(0);
    let end = text[range.end..]
        .find(|c: char| matches!(c, '.' | '!' | '?' | '\n'))
        .map(|rel| range.end + rel)
        .unwrap_or(text.len());

    text[start..end]
        .split(|c: char| !c.is_alphabetic())
        .any(|w| GERMAN_FUNCTION_WORDS.contains(&w.to_lowercase().as_str()))
}

// ---------------------------------------------------------------------------
// Stage 4: ContextualEntityRepair
// ---------------------------------------------------------------------------

pub struct ContextualEntityRepair;

impl ContextualEntityRepair {
    const MAX_ENTITIES: usize = 16;
    const MAX_REPLACEMENTS: usize = 12;

    pub fn repair(
        text: &str,
        packet: Option<&ContextPacket>,
        suppressed_domain_hosts: &HashSet<String>,
        dictionary_written_forms: &[&str],
    ) -> (String, usize) {
        let Some(packet) = packet else {
            return (text.to_string(), 0);
        };
        if text.is_empty() || packet.entities.is_empty() {
            return (text.to_string(), 0);
        }

        let mut result = text.to_string();
        let mut applied_count = 0usize;
        let protected_lower: HashSet<String> = dictionary_written_forms
            .iter()
            .map(|w| w.to_lowercase())
            .collect();

        for entity in packet.entities.iter().take(Self::MAX_ENTITIES) {
            if applied_count >= Self::MAX_REPLACEMENTS {
                break;
            }
            let val_len = entity.value.chars().count();
            if !(3..=80).contains(&val_len) {
                continue;
            }
            if entity.kind == ContextEntityKind::SiteDomain
                && is_suppressed_domain(&entity.value, suppressed_domain_hosts)
            {
                continue;
            }
            if result.contains(&entity.value) {
                continue;
            }

            // 1. Explicit or derived spoken forms
            let forms = if !entity.spoken_forms.is_empty() {
                entity.spoken_forms.clone()
            } else {
                derived_spoken_forms(entity)
            };

            let mut matched_entity = false;
            for form in &forms {
                if applied_count >= Self::MAX_REPLACEMENTS {
                    break;
                }
                let trimmed = form.trim();
                if trimmed.chars().count() < 3 {
                    continue;
                }
                if entity.kind == ContextEntityKind::SiteDomain
                    && !trimmed.contains(' ')
                    && !trimmed.contains('.')
                {
                    continue;
                }
                let matches = find_whole_word_case_insensitive_matches(&result, trimmed);
                if !matches.is_empty() {
                    let mut updated = result.clone();
                    let mut c = 0usize;
                    for range in matches.into_iter().rev() {
                        if updated[range.clone()] != entity.value {
                            updated.replace_range(range, &entity.value);
                            c += 1;
                        }
                    }
                    if c > 0 {
                        result = updated;
                        applied_count += c;
                        matched_entity = true;
                        break;
                    }
                }
            }

            // 2. Phonetic near-match spelling repair for single-word person names ("Nick" -> "Nik")
            if !matched_entity
                && entity.kind == ContextEntityKind::PersonName
                && !entity.value.contains(char::is_whitespace)
                && !protected_lower.contains(&entity.value.to_lowercase())
            {
                let (updated, c) = repair_sound_alike_name(&result, &entity.value, &protected_lower);
                if c > 0 {
                    result = updated;
                    applied_count += c;
                }
            }
        }

        (result, applied_count)
    }
}

fn is_suppressed_domain(domain: &str, hosts: &HashSet<String>) -> bool {
    let norm = domain
        .trim()
        .to_lowercase()
        .trim_start_matches("www.")
        .to_string();
    hosts.iter().any(|h| {
        let nh = h.trim().to_lowercase().trim_start_matches("www.").to_string();
        norm == nh || norm.ends_with(&format!(".{nh}"))
    })
}

fn derived_spoken_forms(entity: &ContextEntity) -> Vec<String> {
    let mut forms = Vec::new();
    match entity.kind {
        ContextEntityKind::SiteDomain => {
            forms.push(entity.value.to_lowercase());
            forms.push(entity.value.to_lowercase().replace('.', " dot "));
        }
        ContextEntityKind::PersonHandle | ContextEntityKind::ChatChannel => {
            let bare = entity.value.trim_start_matches(['@', '#']);
            if bare.chars().count() >= 3 {
                forms.push(bare.to_lowercase());
            }
        }
        ContextEntityKind::TicketId => {
            forms.push(entity.value.to_lowercase());
            forms.push(entity.value.to_lowercase().replace('-', " "));
        }
        ContextEntityKind::FileName => {
            forms.push(entity.value.to_lowercase());
            forms.push(entity.value.to_lowercase().replace('.', " dot "));
        }
        ContextEntityKind::CodeSymbol | ContextEntityKind::AppTerm | ContextEntityKind::PersonName => {
            forms.push(entity.value.to_lowercase());
        }
        _ => {}
    }
    forms
}

fn repair_sound_alike_name(
    text: &str,
    target_name: &str,
    protected_lower: &HashSet<String>,
) -> (String, usize) {
    let target_lower = target_name.to_lowercase();
    let tokens = seam_word_tokens(text);
    let mut edits = Vec::new();

    for (range, tok) in tokens {
        let lower = tok.to_lowercase();
        if lower == target_lower
            || protected_lower.contains(&lower)
            || is_known_common_word(&lower)
            || tok.chars().next().is_none_or(|c| !c.is_uppercase())
        {
            continue;
        }
        if CorrectionDiffEngine::levenshtein(&lower, &target_lower) == 1
            && CorrectionDiffEngine::phonetically_similar(&lower, &target_lower)
        {
            edits.push((range, target_name.to_string()));
        }
    }

    let count = edits.len();
    let mut out = text.to_string();
    for (range, repl) in edits.into_iter().rev() {
        out.replace_range(range, &repl);
    }
    (out, count)
}

// ---------------------------------------------------------------------------
// WordBoundaryGuard (mirrors WordBoundaryGuard.swift)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WordBoundaryJoins {
    Bounded,
    RealWordsOnly,
    None,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WordBoundaryPolicy {
    pub joins: WordBoundaryJoins,
    pub language: Option<String>,
    pub known_term_keys: HashSet<String>,
    pub maximum_words_per_label: usize,
}

impl WordBoundaryPolicy {
    pub fn bounded() -> Self {
        Self {
            joins: WordBoundaryJoins::Bounded,
            language: None,
            known_term_keys: HashSet::new(),
            maximum_words_per_label: WordBoundaryGuard::MAXIMUM_WORDS_PER_LABEL,
        }
    }

    pub fn nemo() -> Self {
        Self {
            joins: WordBoundaryJoins::None,
            language: None,
            known_term_keys: HashSet::new(),
            maximum_words_per_label: 1,
        }
    }

    pub fn stage(language: Option<&str>, known_terms: &[String]) -> Self {
        Self {
            joins: WordBoundaryJoins::RealWordsOnly,
            language: language.map(str::to_string),
            known_term_keys: WordBoundaryGuard::term_keys(known_terms),
            maximum_words_per_label: WordBoundaryGuard::MAXIMUM_WORDS_PER_LABEL,
        }
    }

    pub fn allowing_word_joins(&self) -> Self {
        let mut p = self.clone();
        p.joins = WordBoundaryJoins::Bounded;
        p
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WordBoundaryOutcome {
    pub text: String,
    pub restored_span_count: usize,
    pub reverted_span_count: usize,
    pub shredded_span_count: usize,
}

impl WordBoundaryOutcome {
    pub fn changed_text(&self) -> bool {
        self.restored_span_count + self.shredded_span_count > 0
    }
}

#[derive(Debug, Clone)]
struct GuardToken {
    range: Range<usize>,
    key: Vec<char>,
    key_string: String,
    uppercase: Vec<bool>,
    label: Vec<usize>,
    letters_only_core: bool,
    core: String,
    is_unspaced: bool,
}

#[derive(Debug)]
struct GuardExplanation {
    span: Range<usize>,
    letter_matches: Vec<(usize, Range<usize>)>,
    converted_word_count: usize,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum GuardVerdict {
    Allowed,
    RestoreWords,
    RevertStretch,
}

const GUARD_CONVERTED_SYMBOL_WORDS: &[&str] = &[
    "dot",
    "at",
    "slash",
    "backslash",
    "dash",
    "hyphen",
    "underscore",
    "plus",
    "colon",
    "point",
    "period",
    "comma",
    "hash",
    "hashtag",
    "ampersand",
    "tilde",
    "percent",
    "dollar",
    "dollars",
    "euro",
    "euros",
    "cent",
    "cents",
    "pound",
    "pounds",
    "punkt",
    "punto",
    "ponto",
    "arobase",
    "arroba",
    "chiocciola",
    "apenstaartje",
    "klammeraffe",
    "strich",
    "tiret",
    "guion",
    "trattino",
    "barra",
    "schrägstrich",
    "unterstrich",
];

const GUARD_NUMBER_WORDS: &[&str] = &[
    "zero", "oh", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten",
    "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen",
    "nineteen", "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety",
    "hundred", "thousand", "million", "billion", "trillion", "double", "triple", "first", "second",
    "third", "fourth", "fifth", "sixth", "seventh", "eighth", "ninth", "tenth", "eleventh",
    "twelfth", "thirteenth", "fourteenth", "fifteenth", "sixteenth", "seventeenth", "eighteenth",
    "nineteenth", "twentieth", "thirtieth",
];

/// Keeps word boundaries that a text transform lost or invented.
pub struct WordBoundaryGuard;

impl WordBoundaryGuard {
    pub const MAXIMUM_LEGITIMATE_FRAGMENT_COUNT: usize = 8;
    pub const MAXIMUM_LEGITIMATE_MERGED_LENGTH: usize = 40;
    pub const MINIMUM_FUSED_TOKEN_COUNT: usize = 3;
    pub const MAXIMUM_ABSORBED_WORD_COUNT: usize = 12;
    pub const MAXIMUM_WORDS_PER_LABEL: usize = 3;
    pub const MINIMUM_SHREDDED_WORD_LENGTH: usize = 4;
    pub const MINIMUM_SHRED_PIECE_COUNT: usize = 3;

    pub fn term_keys(terms: &[String]) -> HashSet<String> {
        let mut keys = HashSet::new();
        for term in terms {
            for word in term.split_whitespace() {
                let key: String = word
                    .chars()
                    .filter(|c| c.is_alphanumeric())
                    .flat_map(|c| c.to_lowercase())
                    .collect();
                if key.chars().count() >= 2 {
                    keys.insert(key);
                }
            }
        }
        keys
    }

    pub fn longest_spaced_script_letter_token(text: &str) -> usize {
        let mut longest = 0usize;
        for token in text.split_whitespace() {
            let Some(first) = token.find(|c: char| c.is_alphabetic()) else {
                continue;
            };
            let last_start = token.rfind(|c: char| c.is_alphabetic()).unwrap();
            let last_ch = token[last_start..].chars().next().unwrap();
            let core = &token[first..last_start + last_ch.len_utf8()];
            if core.chars().all(|c| c.is_alphabetic()) && !contains_unspaced_script(core) {
                longest = longest.max(core.chars().count());
            }
        }
        longest
    }

    pub fn restore(before: &str, after: &str, policy: &WordBoundaryPolicy) -> WordBoundaryOutcome {
        if before == after {
            return WordBoundaryOutcome {
                text: after.to_string(),
                restored_span_count: 0,
                reverted_span_count: 0,
                shredded_span_count: 0,
            };
        }

        let before_tokens = tokenize_guard(before);
        let after_tokens = tokenize_guard(after);

        if before_tokens.len() == after_tokens.len()
            && before_tokens
                .iter()
                .zip(after_tokens.iter())
                .all(|(a, b)| a.key_string == b.key_string)
        {
            return WordBoundaryOutcome {
                text: after.to_string(),
                restored_span_count: 0,
                reverted_span_count: 0,
                shredded_span_count: 0,
            };
        }

        let hunks = changed_hunks(&before_tokens, &after_tokens);
        let mut edits: Vec<(Range<usize>, String)> = Vec::new();
        let mut restored = 0usize;
        let mut reverted = 0usize;
        let mut shredded = 0usize;

        for (b_range, a_range) in hunks {
            if b_range.is_empty() || a_range.is_empty() {
                continue;
            }
            let mut revert_hunk = false;
            let mut hunk_edits: Vec<(Range<usize>, String)> = Vec::new();
            let mut edited_after_indices: HashSet<usize> = HashSet::new();

            let mut starts_by_key: HashMap<&str, Vec<usize>> = HashMap::new();
            let mut number_starts: Vec<usize> = Vec::new();
            let mut longest_key = 0usize;
            for idx in b_range.clone() {
                let k = before_tokens[idx].key_string.as_str();
                if !k.is_empty() {
                    starts_by_key.entry(k).or_default().push(idx);
                    longest_key = longest_key.max(before_tokens[idx].key.len());
                    if is_guard_number_word(k) {
                        number_starts.push(idx);
                    }
                }
            }

            // 1. Detect forbidden fusions
            for after_idx in a_range.clone() {
                let token = &after_tokens[after_idx];
                if token.key.len() < 2 || token.is_unspaced {
                    continue;
                }
                if starts_by_key.contains_key(token.key_string.as_str()) {
                    continue;
                }
                let Some(exp) = explain_token(
                    token,
                    &before_tokens,
                    &starts_by_key,
                    &number_starts,
                    longest_key,
                ) else {
                    continue;
                };

                match judge_fusion(token, &exp, &before_tokens, policy) {
                    GuardVerdict::Allowed => {}
                    GuardVerdict::RestoreWords => {
                        let repl = restore_span_text(
                            &token.range,
                            after,
                            &before_tokens[exp.span],
                            before,
                        );
                        hunk_edits.push((token.range.clone(), repl));
                        restored += 1;
                        edited_after_indices.insert(after_idx);
                    }
                    GuardVerdict::RevertStretch => {
                        revert_hunk = true;
                        break;
                    }
                }
            }

            if revert_hunk {
                let after_span =
                    after_tokens[a_range.start].range.start..after_tokens[a_range.end - 1].range.end;
                let before_span = before_tokens[b_range.start].range.start
                    ..before_tokens[b_range.end - 1].range.end;
                edits.push((after_span, before[before_span].to_string()));
                restored += 1;
                reverted += 1;
                continue;
            }

            // 2. Detect forbidden word shreds (one word split into >= 3 pieces)
            let mut after_starts_by_key: HashMap<&str, Vec<usize>> = HashMap::new();
            let mut longest_after_key = 0usize;
            for idx in a_range.clone() {
                let k = after_tokens[idx].key_string.as_str();
                if !k.is_empty() {
                    after_starts_by_key.entry(k).or_default().push(idx);
                    longest_after_key = longest_after_key.max(after_tokens[idx].key.len());
                }
            }

            for before_idx in b_range.clone() {
                let word = &before_tokens[before_idx];
                let word_text = &before[word.range.clone()];
                if word.key.len() < Self::MINIMUM_SHREDDED_WORD_LENGTH
                    || word.is_unspaced
                    || !(word.letters_only_core || has_address_punct(word_text))
                    || after_starts_by_key.contains_key(word.key_string.as_str())
                {
                    continue;
                }
                let Some(pieces) = find_shred_pieces(
                    word,
                    &after_tokens,
                    &after_starts_by_key,
                    longest_after_key,
                ) else {
                    continue;
                };
                if (pieces.start..pieces.end).any(|idx| edited_after_indices.contains(&idx)) {
                    continue;
                }
                let piece_words: Vec<String> = (pieces.start..pieces.end)
                    .map(|idx| after_tokens[idx].core.clone())
                    .collect();
                if is_allowed_split(word, word_text, &piece_words, policy) {
                    continue;
                }
                let range = after_tokens[pieces.start].range.start
                    ..after_tokens[pieces.end - 1].range.end;
                let repl = restore_span_text(
                    &range,
                    after,
                    &before_tokens[before_idx..=before_idx],
                    before,
                );
                hunk_edits.push((range, repl));
                shredded += 1;
                for idx in pieces {
                    edited_after_indices.insert(idx);
                }
            }

            edits.extend(hunk_edits);
        }

        if edits.is_empty() {
            return WordBoundaryOutcome {
                text: after.to_string(),
                restored_span_count: 0,
                reverted_span_count: 0,
                shredded_span_count: 0,
            };
        }

        edits.sort_by_key(|(r, _)| r.start);
        let mut accepted: Vec<(Range<usize>, String)> = Vec::new();
        for edit in edits {
            if !accepted
                .iter()
                .any(|(existing, _)| existing.start < edit.0.end && edit.0.start < existing.end)
            {
                accepted.push(edit);
            }
        }

        let mut out = after.to_string();
        for (range, repl) in accepted.into_iter().rev() {
            out.replace_range(range, &repl);
        }

        WordBoundaryOutcome {
            text: out,
            restored_span_count: restored,
            reverted_span_count: reverted,
            shredded_span_count: shredded,
        }
    }
}

fn contains_unspaced_script(s: &str) -> bool {
    s.chars().any(|c| {
        let v = c as u32;
        matches!(
            v,
            0x0E00..=0x0EFF
                | 0x0F00..=0x0FFF
                | 0x1000..=0x109F
                | 0x1780..=0x17FF
                | 0x3040..=0x30FF
                | 0x3400..=0x4DBF
                | 0x4E00..=0x9FFF
                | 0xF900..=0xFAFF
                | 0xFF66..=0xFF9F
                | 0x20000..=0x3134F
        )
    })
}

fn tokenize_guard(text: &str) -> Vec<GuardToken> {
    let mut out = Vec::new();
    let mut start: Option<usize> = None;
    for (idx, ch) in text.char_indices() {
        if !ch.is_whitespace() {
            if start.is_none() {
                start = Some(idx);
            }
        } else if let Some(s) = start.take() {
            out.push(make_guard_token(s..idx, &text[s..idx]));
        }
    }
    if let Some(s) = start {
        out.push(make_guard_token(s..text.len(), &text[s..]));
    }
    out
}

fn make_guard_token(range: Range<usize>, slice: &str) -> GuardToken {
    let mut key = Vec::new();
    let mut uppercase = Vec::new();
    let mut label = Vec::new();
    let mut core = String::new();
    let mut current_label = 0usize;
    let mut sep_pending = false;
    let mut letters_only = true;

    for ch in slice.chars() {
        if !ch.is_alphanumeric() {
            if !key.is_empty() {
                sep_pending = true;
            }
            continue;
        }
        if sep_pending {
            current_label += 1;
            sep_pending = false;
            letters_only = false;
        }
        if ch.is_numeric() {
            letters_only = false;
        }
        core.push(ch);
        for lc in ch.to_lowercase() {
            key.push(lc);
            uppercase.push(ch.is_uppercase());
            label.push(current_label);
        }
    }
    let key_string: String = key.iter().collect();
    GuardToken {
        range,
        key,
        key_string,
        uppercase,
        label,
        letters_only_core: letters_only && !core.is_empty(),
        core,
        is_unspaced: contains_unspaced_script(slice),
    }
}

fn changed_hunks(before: &[GuardToken], after: &[GuardToken]) -> Vec<(Range<usize>, Range<usize>)> {
    let mut low = 0;
    while low < before.len() && low < after.len() && before[low].key_string == after[low].key_string
    {
        low += 1;
    }
    let mut b_high = before.len();
    let mut a_high = after.len();
    while b_high > low
        && a_high > low
        && before[b_high - 1].key_string == after[a_high - 1].key_string
    {
        b_high -= 1;
        a_high -= 1;
    }
    if low == b_high && low == a_high {
        return Vec::new();
    }

    let b_slice: Vec<String> = before[low..b_high]
        .iter()
        .map(|t| t.key_string.clone())
        .collect();
    let a_slice: Vec<String> = after[low..a_high]
        .iter()
        .map(|t| t.key_string.clone())
        .collect();

    if b_slice.len() * a_slice.len() > 25_000 {
        return vec![(low..b_high, low..a_high)];
    }

    // LCS alignment to isolate changed hunks cleanly
    let lcs = CorrectionDiffEngine::longest_common_subsequence(&b_slice, &a_slice);
    let mut hunks = Vec::new();
    let (mut i, mut j, mut l) = (0usize, 0usize, 0usize);

    while l <= lcs.len() {
        let anchor = lcs.get(l).map(String::as_str);
        let b_start = i;
        let a_start = j;
        while i < b_slice.len() && anchor.is_none_or(|a| b_slice[i] != a) {
            i += 1;
        }
        while j < a_slice.len() && anchor.is_none_or(|a| a_slice[j] != a) {
            j += 1;
        }
        if b_start < i || a_start < j {
            hunks.push((low + b_start..low + i, low + a_start..low + j));
        }
        if anchor.is_some() {
            i += 1;
            j += 1;
        }
        l += 1;
    }
    hunks
}

fn is_guard_number_word(key: &str) -> bool {
    (!key.is_empty() && key.bytes().all(|b| b.is_ascii_digit()))
        || GUARD_NUMBER_WORDS.contains(&key)
}

fn explain_token(
    token: &GuardToken,
    before: &[GuardToken],
    starts_by_key: &HashMap<&str, Vec<usize>>,
    number_starts: &[usize],
    longest_key: usize,
) -> Option<GuardExplanation> {
    let mut candidate_starts = Vec::new();
    if longest_key > 0 {
        for prefix_len in 1..=token.key.len().min(longest_key) {
            let prefix: String = token.key[..prefix_len].iter().collect();
            if let Some(indices) = starts_by_key.get(prefix.as_str()) {
                candidate_starts.extend_from_slice(indices);
            }
        }
    }
    if token.key.first().is_some_and(|c| c.is_numeric()) {
        candidate_starts.extend_from_slice(number_starts);
    }

    let mut best: Option<GuardExplanation> = None;
    for start in candidate_starts {
        let Some(exp) = explain_from(&token.key, start, before) else {
            continue;
        };
        let absorbed = exp.letter_matches.len() + exp.converted_word_count;
        let best_absorbed = best
            .as_ref()
            .map_or(0, |b| b.letter_matches.len() + b.converted_word_count);
        if absorbed > best_absorbed {
            best = Some(exp);
        }
    }
    best
}

fn explain_from(key: &[char], start: usize, before: &[GuardToken]) -> Option<GuardExplanation> {
    let mut pos = 0usize;
    let mut idx = start;
    let mut matches: Vec<(usize, Range<usize>)> = Vec::new();
    let mut converted = 0usize;

    while pos < key.len() && idx < before.len() {
        let piece = &before[idx];
        if piece.key.is_empty() {
            idx += 1;
            continue;
        }
        let end = pos + piece.key.len();
        if end <= key.len() && key[pos..end] == piece.key[..] {
            matches.push((idx, pos..end));
            pos = end;
            idx += 1;
            continue;
        }
        if is_guard_number_word(&piece.key_string) {
            let mut cur = pos;
            while cur < key.len() && key[cur].is_numeric() {
                cur += 1;
            }
            if cur > pos && cur + 2 <= key.len() {
                let suf = [key[cur], key[cur + 1]];
                if matches!(suf, ['s', 't'] | ['n', 'd'] | ['r', 'd'] | ['t', 'h']) {
                    cur += 2;
                }
            }
            pos = cur;
            converted += 1;
            idx += 1;
            continue;
        }
        if GUARD_CONVERTED_SYMBOL_WORDS.contains(&piece.key_string.as_str()) {
            converted += 1;
            idx += 1;
            continue;
        }
        break;
    }

    if pos == key.len() && matches.len() + converted >= 2 {
        Some(GuardExplanation {
            span: start..idx,
            letter_matches: matches,
            converted_word_count: converted,
        })
    } else {
        None
    }
}

fn judge_fusion(
    token: &GuardToken,
    exp: &GuardExplanation,
    before: &[GuardToken],
    policy: &WordBoundaryPolicy,
) -> GuardVerdict {
    let matches = &exp.letter_matches;
    let (total_units, per_label) = count_word_units(matches, token, before);
    let is_pure_concat = exp.converted_word_count == 0;

    if token.letters_only_core {
        let violation = if matches.len() >= WordBoundaryGuard::MINIMUM_FUSED_TOKEN_COUNT
            && (matches.len() > WordBoundaryGuard::MAXIMUM_LEGITIMATE_FRAGMENT_COUNT
                || token.key.len() > WordBoundaryGuard::MAXIMUM_LEGITIMATE_MERGED_LENGTH)
        {
            true
        } else {
            match policy.joins {
                WordBoundaryJoins::Bounded => false,
                WordBoundaryJoins::None => total_units >= 2,
                WordBoundaryJoins::RealWordsOnly => {
                    matches.len() >= 2 && !is_allowed_join(token, matches, before, policy)
                }
            }
        };
        if !violation {
            return GuardVerdict::Allowed;
        }
        return if is_pure_concat {
            GuardVerdict::RestoreWords
        } else {
            GuardVerdict::RevertStretch
        };
    }

    if matches.len() < 2 {
        return GuardVerdict::Allowed;
    }
    if total_units > WordBoundaryGuard::MAXIMUM_ABSORBED_WORD_COUNT {
        return GuardVerdict::RevertStretch;
    }
    for (label_id, count) in per_label {
        if count > policy.maximum_words_per_label && !is_identifier_cased(token, label_id, matches) {
            return GuardVerdict::RevertStretch;
        }
    }
    GuardVerdict::Allowed
}

fn count_word_units(
    matches: &[(usize, Range<usize>)],
    token: &GuardToken,
    before: &[GuardToken],
) -> (usize, HashMap<usize, usize>) {
    let mut total = 0usize;
    let mut per_label: HashMap<usize, usize> = HashMap::new();
    let mut prev_single = false;
    let mut prev_labels: HashSet<usize> = HashSet::new();

    for (idx, positions) in matches {
        let piece = &before[*idx];
        if !piece.key.iter().any(|c| c.is_alphabetic()) {
            prev_single = false;
            prev_labels.clear();
            continue;
        }
        let labels: HashSet<usize> = positions.clone().map(|p| token.label[p]).collect();
        let is_single = piece.key.len() == 1;
        let continues = is_single && prev_single;
        if !continues {
            total += 1;
        }
        for &lbl in &labels {
            if !(continues && prev_labels.contains(&lbl)) {
                *per_label.entry(lbl).or_default() += 1;
            }
        }
        prev_single = is_single;
        prev_labels = labels;
    }
    (total, per_label)
}

fn is_identifier_cased(
    token: &GuardToken,
    label_id: usize,
    matches: &[(usize, Range<usize>)],
) -> bool {
    let starts: Vec<usize> = matches
        .iter()
        .map(|(_, r)| r.start)
        .filter(|&p| token.label[p] == label_id)
        .collect();
    if starts.len() < 2 {
        return false;
    }
    starts[1..].iter().all(|&p| token.uppercase[p])
}

fn is_allowed_join(
    token: &GuardToken,
    matches: &[(usize, Range<usize>)],
    before: &[GuardToken],
    policy: &WordBoundaryPolicy,
) -> bool {
    // Spelled-out acronym ("A P I" -> "API")
    if matches.iter().all(|(idx, _)| before[*idx].key.len() == 1) {
        return true;
    }
    // CamelCase identifier
    if is_identifier_cased(token, 0, matches) {
        return true;
    }
    // User dictionary / screen entity term or known English word
    let lower = token.core.to_lowercase();
    if policy.known_term_keys.contains(&lower) || is_fragment_target_word(&lower) {
        return true;
    }
    false
}

fn find_shred_pieces(
    word: &GuardToken,
    after: &[GuardToken],
    after_starts_by_key: &HashMap<&str, Vec<usize>>,
    longest_key: usize,
) -> Option<Range<usize>> {
    if longest_key == 0 || word.key.len() < 2 {
        return None;
    }
    for prefix_len in 1..=word.key.len().saturating_sub(1).min(longest_key) {
        let prefix: String = word.key[..prefix_len].iter().collect();
        let Some(starts) = after_starts_by_key.get(prefix.as_str()) else {
            continue;
        };
        for &start in starts {
            let mut consumed = 0usize;
            let mut idx = start;
            while consumed < word.key.len() && idx < after.len() {
                let piece = &after[idx].key;
                if piece.is_empty() {
                    break;
                }
                let end = consumed + piece.len();
                if end > word.key.len() || word.key[consumed..end] != piece[..] {
                    break;
                }
                consumed = end;
                idx += 1;
            }
            if consumed == word.key.len()
                && idx - start >= WordBoundaryGuard::MINIMUM_SHRED_PIECE_COUNT
            {
                return Some(start..idx);
            }
        }
    }
    None
}

fn is_allowed_split(
    word: &GuardToken,
    word_text: &str,
    pieces: &[String],
    policy: &WordBoundaryPolicy,
) -> bool {
    if has_address_punct(word_text) {
        return false;
    }
    let lower = word.core.to_lowercase();
    if policy.known_term_keys.contains(&lower) || is_fragment_target_word(&lower) {
        return false;
    }
    let all_valid = pieces.iter().all(|p| {
        let lp = p.to_lowercase();
        if lp.len() == 1 {
            matches!(lp.as_str(), "a" | "i")
        } else {
            policy.known_term_keys.contains(&lp) || is_known_common_word(&lp)
        }
    });
    all_valid && has_prose_function_words(pieces)
}

fn has_address_punct(token: &str) -> bool {
    if token.contains('@') || token.contains('#') {
        return true;
    }
    let Some(first) = token.find(|c: char| c.is_alphanumeric()) else {
        return false;
    };
    let last_start = token.rfind(|c: char| c.is_alphanumeric()).unwrap();
    let last_ch = token[last_start..].chars().next().unwrap();
    token[first..last_start + last_ch.len_utf8()]
        .chars()
        .any(|c| matches!(c, '.' | '/' | '_' | '-' | '\\'))
}

fn restore_span_text(
    changed: &Range<usize>,
    after: &str,
    span: &[GuardToken],
    before: &str,
) -> String {
    let fused = &after[changed.clone()];
    let leading_end = fused
        .find(|c: char| c.is_alphanumeric())
        .unwrap_or(fused.len());
    let trailing_start = fused
        .rfind(|c: char| c.is_alphanumeric())
        .map(|pos| pos + fused[pos..].chars().next().unwrap().len_utf8())
        .unwrap_or(0);
    let leading = &fused[..leading_end];
    let trailing = if trailing_start <= fused.len() && trailing_start >= leading_end {
        &fused[trailing_start..]
    } else {
        ""
    };

    let mut words: Vec<String> = span.iter().map(|t| before[t.range.clone()].to_string()).collect();
    if let Some(first) = words.first_mut() {
        let s = first.find(|c: char| c.is_alphanumeric()).unwrap_or(0);
        *first = first[s..].to_string();
    }
    if let Some(last) = words.last_mut() {
        if let Some(p) = last.rfind(|c: char| c.is_alphanumeric()) {
            let end = p + last[p..].chars().next().unwrap().len_utf8();
            *last = last[..end].to_string();
        }
    }
    let mut restored = words
        .into_iter()
        .filter(|w| !w.is_empty())
        .collect::<Vec<_>>()
        .join(" ");

    if fused
        .chars()
        .find(|c| c.is_alphanumeric())
        .is_some_and(|c| c.is_uppercase())
    {
        if let Some(pos) = restored.find(|c: char| c.is_alphanumeric()) {
            let ch = restored[pos..].chars().next().unwrap();
            if ch.is_lowercase() {
                let upper: String = ch.to_uppercase().collect();
                restored.replace_range(pos..pos + ch.len_utf8(), &upper);
            }
        }
    }

    format!("{leading}{restored}{trailing}")
}

// Keep unused-import-free reference for single_digit_word_value if needed by downstream helpers
#[allow(dead_code)]
fn _keep_itn_helper_linked() -> Option<u64> {
    single_digit_word_value("one")
}

// ---------------------------------------------------------------------------
// Pipeline Integration & Guard Unit Tests
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn full_pipeline_executes_all_stages_in_order() {
        let mut config = PostProcessingConfiguration::default();
        config
            .learned_word_casings
            .insert("figma".to_string(), "Figma".to_string());
        let corrections = vec![DictionaryCorrectionSnapshot::new("parakeet", "Parakeet")];
        let ctx = ContextPacket {
            app_name: Some("Slack".to_string()),
            window_title: Some("#engineering".to_string()),
            entities: vec![ContextEntity::new("ResonantApp", ContextEntityKind::CodeSymbol)],
        };

        let result = PostProcessor::run(
            "<|en|> um, we paid five thousand dollars for figma and parakeet",
            &config,
            &corrections,
            Some(&ctx),
            &[],
            Some("en"),
        );

        assert_eq!(result.text, "We paid $5,000 for Figma and Parakeet.");
        assert!(result.trace.changed);
        assert_eq!(result.trace.stage_changes.len(), 15);
        assert_eq!(result.trace.stage_changes[0].stage, "special_tokens");
        assert_eq!(
            result.trace.stage_changes.last().unwrap().stage,
            "line_break_flattening"
        );
    }

    #[test]
    fn pipeline_handles_questions_spoken_commands_and_flattening() {
        let mut config = PostProcessingConfiguration::default();
        config.auto_punctuation_enabled = true;

        let q = PostProcessor::run("can you send fifty euros and twenty cents", &config, &[], None, &[], Some("en"));
        assert_eq!(q.text, "Can you send €50.20?");

        let layout = PostProcessor::run(
            "agenda: bullet point check tests bullet point ship release",
            &config,
            &[],
            None,
            &[],
            Some("en"),
        );
        assert_eq!(layout.text, "Agenda:\n- Check tests\n- Ship release");

        config.flatten_line_breaks = true;
        let flat = PostProcessor::run(
            "agenda: bullet point check tests bullet point ship release",
            &config,
            &[],
            None,
            &[],
            Some("en"),
        );
        assert_eq!(flat.text, "Agenda: Check tests; Ship release");
    }

    #[test]
    fn pipeline_pause_and_number_list_segmentation_with_timings() {
        let config = PostProcessingConfiguration::default();
        let timings = vec![
            TranscriptTokenTiming::new("seven", 0.0, 0.3),
            TranscriptTokenTiming::new("eleven", 0.8, 1.1),
            TranscriptTokenTiming::new("twenty", 1.6, 1.9),
            TranscriptTokenTiming::new("three", 1.92, 2.1),
        ];
        let delimited = NumberListSegmenter::delimit("seven eleven twenty three", &timings);
        assert_eq!(delimited, "seven, eleven, twenty three");

        let pause_timings = vec![
            TranscriptTokenTiming::new("hello", 0.0, 0.3),
            TranscriptTokenTiming::new("world", 0.35, 0.6),
            TranscriptTokenTiming::new("next", 2.5, 2.8),
            TranscriptTokenTiming::new("paragraph", 2.85, 3.2),
        ];
        let segmented = PauseSegmenter::segment("hello world next paragraph", &pause_timings);
        assert_eq!(segmented, "hello world.\n\nNext paragraph");

        let _ = config;
    }

    #[test]
    fn word_boundary_guard_restores_runaway_fusion_and_shred() {
        let before = "I want to check the server status now";
        let fused = "Iwanttochecktheserverstatusnow";
        let outcome = WordBoundaryGuard::restore(before, fused, &WordBoundaryPolicy::stage(Some("en"), &[]));
        assert!(outcome.changed_text());
        assert_eq!(outcome.text, before);
        assert_eq!(outcome.restored_span_count, 1);

        // Shredded single word put back
        let before_shred = "Open ResonantApp now";
        let after_shred = "Open Res on ant App now";
        let terms = vec!["ResonantApp".to_string()];
        let shred_out = WordBoundaryGuard::restore(
            before_shred,
            after_shred,
            &WordBoundaryPolicy::stage(Some("en"), &terms),
        );
        assert!(shred_out.changed_text());
        assert_eq!(shred_out.text, "Open ResonantApp now");
        assert_eq!(shred_out.shredded_span_count, 1);
    }

    #[test]
    fn fragmented_word_and_seam_case_repair() {
        assert_eq!(
            FragmentedWordRepair::repair("t rans format i on", &[], Some("en"), false),
            "transformation"
        );
        assert_eq!(
            FragmentedWordRepair::repair("every thing works", &[], Some("en"), false),
            "everything works"
        );
        assert_eq!(
            SeamCaseRepair::repair("from From two companies", Some("en")),
            "from two companies"
        );
        assert_eq!(
            SeamCaseRepair::repair("clients Usually has", Some("en")),
            "clients usually has"
        );
    }

    #[test]
    fn collapsed_run_repair_fixes_email_spacing_and_fused_prose() {
        assert_eq!(
            CollapsedRunRepair::repair("send to mail@example. com please", Some("en"), &[], &[]),
            "send to mail@example.com please"
        );
        assert_eq!(
            CollapsedRunRepair::repair("Iwanttousemyemail@example.com", Some("en"), &[], &[]),
            "I want to use my email@example.com"
        );
    }

    #[test]
    fn contextual_entity_repair_fixes_handles_tickets_and_sound_alike_names() {
        let ctx = ContextPacket {
            app_name: Some("Linear".to_string()),
            window_title: Some("ENG-42".to_string()),
            entities: vec![
                ContextEntity::new("ENG-42", ContextEntityKind::TicketId),
                ContextEntity::new("Nik", ContextEntityKind::PersonName),
            ],
        };
        let (repaired, count) =
            ContextualEntityRepair::repair("Ask Nick to check eng 42 today.", Some(&ctx), &HashSet::new(), &[]);
        assert_eq!(repaired, "Ask Nik to check ENG-42 today.");
        assert_eq!(count, 2);
    }

    #[test]
    fn pipeline_respects_style_policy_and_chat_short_message_defaults() {
        let mut config = PostProcessingConfiguration::default();
        config.chat_short_message_defaults = true;
        // Short chat message drops trailing period on statements, keeps question mark on questions
        let stmt = PostProcessor::run("sounds good to me", &config, &[], None, &[], Some("en"));
        assert_eq!(stmt.text, "Sounds good to me");
        let question = PostProcessor::run("are you free tomorrow", &config, &[], None, &[], Some("en"));
        assert_eq!(question.text, "Are you free tomorrow?");

        // Learned lowercase opening + omit trailing period
        config.chat_short_message_defaults = false;
        config.learned_style_policy = StylePolicy {
            opening_case: OpeningCasePolicy::Lowercase,
            list_markers: ListMarkersPolicy::Inherit,
            trailing_period: TrailingPeriodPolicy::Omit,
        };
        let casual = PostProcessor::run("We shipped the build.", &config, &[], None, &[], Some("en"));
        assert_eq!(casual.text, "we shipped the build");

        let nasa = PostProcessor::run("NASA launched e.g.", &config, &[], None, &[], Some("en"));
        assert_eq!(nasa.text, "NASA launched e.g.");

        let i_ll = PostProcessor::run("I'll check Figma today.", &config, &[DictionaryCorrectionSnapshot::new("figma", "Figma")], None, &[], Some("en"));
        assert_eq!(i_ll.text, "I'll check Figma today");

        let figma_start = PostProcessor::run("Figma works well.", &config, &[DictionaryCorrectionSnapshot::new("figma", "Figma")], None, &[], Some("en"));
        assert_eq!(figma_start.text, "Figma works well");
    }

    #[test]
    fn pipeline_applies_smart_links_in_stage_3() {
        let mut config = PostProcessingConfiguration::default();
        config.smart_links = vec![
            SmartLink::new("open github", "https://github.com/resonant").with_label("GitHub"),
        ];
        let res = PostProcessor::run("please open github now", &config, &[], None, &[], Some("en"));
        assert_eq!(res.text, "Please [GitHub](https://github.com/resonant) now.");

        let mut styled_config = PostProcessingConfiguration::default();
        styled_config.learned_style_policy = StylePolicy {
            opening_case: OpeningCasePolicy::Lowercase,
            list_markers: ListMarkersPolicy::Inherit,
            trailing_period: TrailingPeriodPolicy::Omit,
        };
        styled_config.smart_links = vec![
            SmartLink::new("docs", "https://example.com/acme").with_label("Docs"),
        ];
        let dict = [DictionaryCorrectionSnapshot::new("acme", "Acme")];
        let styled_res =
            PostProcessor::run("Open docs for acme today.", &styled_config, &dict, None, &[], Some("en"));
        assert_eq!(
            styled_res.text,
            "open [Docs](https://example.com/acme) for Acme today"
        );
    }

    #[test]
    fn pipeline_protects_mixed_case_brand_openings_under_default_policy() {
        let mut config = PostProcessingConfiguration::default();
        config.learned_style_policy = StylePolicy::default();
        config.learned_word_casings =
            std::collections::HashMap::from([("iphone".to_string(), "iPhone".to_string())]);
        let dict = [DictionaryCorrectionSnapshot::new("iphone", "iPhone")];

        let single = PostProcessor::run("iphone works well", &config, &dict, None, &[], Some("en"));
        assert_eq!(single.text, "iPhone works well.");

        let second_line = PostProcessor::run(
            "hello there\niphone works well",
            &config,
            &dict,
            None,
            &[],
            Some("en"),
        );
        assert_eq!(second_line.text, "Hello there\niPhone works well.");

        let first_line = PostProcessor::run(
            "iphone works well\nhello there",
            &config,
            &dict,
            None,
            &[],
            Some("en"),
        );
        assert_eq!(first_line.text, "iPhone works well\nHello there.");
    }

    #[test]
    fn pipeline_smart_bullet_list_respects_opening_case_policy() {
        let mut default_config = PostProcessingConfiguration::default();
        default_config.bullet_points_enabled = true;
        default_config.learned_style_policy = StylePolicy::default();
        let default_list = PostProcessor::run(
            "plan: first check tests, second review diff, third ship it",
            &default_config,
            &[],
            None,
            &[],
            Some("en"),
        );
        assert_eq!(
            default_list.text,
            "Plan:\n1. Check tests,\n2. Review diff,\n3. Ship it"
        );

        let mut lowercase_config = PostProcessingConfiguration::default();
        lowercase_config.bullet_points_enabled = true;
        lowercase_config.learned_style_policy = StylePolicy {
            opening_case: OpeningCasePolicy::Lowercase,
            list_markers: ListMarkersPolicy::Inherit,
            trailing_period: TrailingPeriodPolicy::Inherit,
        };
        let lowercase_list = PostProcessor::run(
            "Plan: first check tests, second review diff, third ship it",
            &lowercase_config,
            &[],
            None,
            &[],
            Some("en"),
        );
        assert_eq!(
            lowercase_list.text,
            "plan:\n1. check tests,\n2. review diff,\n3. ship it"
        );
    }

    #[test]
    fn pipeline_preserves_email_closing_signatures_under_always_period_policy() {
        let mut config = PostProcessingConfiguration::default();
        config.auto_punctuation_enabled = true;
        config.learned_style_policy = StylePolicy {
            opening_case: OpeningCasePolicy::Inherit,
            list_markers: ListMarkersPolicy::Inherit,
            trailing_period: TrailingPeriodPolicy::Require,
        };

        let best = PostProcessor::run("Best,\nAlex", &config, &[], None, &[], Some("en"));
        assert_eq!(best.text, "Best,\nAlex");

        let thanks = PostProcessor::run("Thanks,\nAlex", &config, &[], None, &[], Some("en"));
        assert_eq!(thanks.text, "Thanks,\nAlex");
    }
}
