//! Replaces trigger phrases with Markdown links.
//!
//! Example: `"open github"` -> `"[github](https://github.com)"` if configured.
//! Mirrors `Sources/Resonant/TextProcessing/SmartLinkProcessor.swift`.

use serde::{Deserialize, Serialize};
use std::ops::Range;

/// A user-configured smart link rule.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SmartLink {
    pub trigger: String,
    pub url: String,
    #[serde(default)]
    pub label: Option<String>,
    #[serde(default = "default_enabled")]
    pub is_enabled: bool,
}

fn default_enabled() -> bool {
    true
}

impl SmartLink {
    pub fn new(trigger: impl Into<String>, url: impl Into<String>) -> Self {
        Self {
            trigger: trigger.into(),
            url: url.into(),
            label: None,
            is_enabled: true,
        }
    }

    pub fn with_label(mut self, label: impl Into<String>) -> Self {
        self.label = Some(label.into());
        self
    }

    pub fn with_enabled(mut self, enabled: bool) -> Self {
        self.is_enabled = enabled;
        self
    }
}

/// Output of [`SmartLinkProcessor::process`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SmartLinkResult {
    pub text: String,
    pub match_count: usize,
}

/// Replaces configured trigger phrases with Markdown links on whole-word boundaries.
#[derive(Debug, Default, Clone, Copy)]
pub struct SmartLinkProcessor;

impl SmartLinkProcessor {
    pub fn new() -> Self {
        Self
    }

    pub fn process(&self, text: &str, links: &[SmartLink]) -> SmartLinkResult {
        if text.is_empty() || links.is_empty() {
            return SmartLinkResult {
                text: text.to_string(),
                match_count: 0,
            };
        }

        let mut prioritized: Vec<&SmartLink> = links
            .iter()
            .filter(|l| l.is_enabled && !l.trigger.trim().is_empty())
            .collect();

        prioritized.sort_by(|a, b| {
            b.trigger
                .chars()
                .count()
                .cmp(&a.trigger.chars().count())
                .then_with(|| a.trigger.to_lowercase().cmp(&b.trigger.to_lowercase()))
        });

        let mut replacements: Vec<(Range<usize>, String)> = Vec::new();

        for link in prioritized {
            let label = link.label.as_deref().unwrap_or(&link.trigger);
            let replacement = format!("[{label}]({})", link.url);

            for range in find_whole_word_case_insensitive_matches(text, &link.trigger) {
                let overlaps = replacements
                    .iter()
                    .any(|(existing, _)| existing.start < range.end && range.start < existing.end);
                if !overlaps {
                    replacements.push((range, replacement.clone()));
                }
            }
        }

        if replacements.is_empty() {
            return SmartLinkResult {
                text: text.to_string(),
                match_count: 0,
            };
        }

        replacements.sort_by_key(|(range, _)| range.start);
        let match_count = replacements.len();

        let mut out = String::with_capacity(text.len());
        let mut cursor = 0;
        for (range, replacement) in replacements {
            out.push_str(&text[cursor..range.start]);
            out.push_str(&replacement);
            cursor = range.end;
        }
        out.push_str(&text[cursor..]);

        SmartLinkResult {
            text: out,
            match_count,
        }
    }
}

/// Convenience helper for applying smart links.
pub fn apply(text: &str, links: &[SmartLink]) -> SmartLinkResult {
    SmartLinkProcessor.process(text, links)
}

fn is_word_char(c: char) -> bool {
    c.is_alphanumeric() || c == '_'
}

/// Finds non-overlapping whole-word case-insensitive occurrences of `needle` in `haystack`.
pub(crate) fn find_whole_word_case_insensitive_matches(
    haystack: &str,
    needle: &str,
) -> Vec<Range<usize>> {
    let needle_chars: Vec<char> = needle.chars().flat_map(|c| c.to_lowercase()).collect();
    if needle_chars.is_empty() {
        return Vec::new();
    }

    let hay_chars: Vec<(usize, char)> = haystack.char_indices().collect();
    let starts_with_word = needle.chars().next().is_some_and(is_word_char);
    let ends_with_word = needle.chars().next_back().is_some_and(is_word_char);

    let mut matches = Vec::new();
    let mut i = 0;

    while i < hay_chars.len() {
        // Check leading word boundary
        if starts_with_word && i > 0 && is_word_char(hay_chars[i - 1].1) {
            i += 1;
            continue;
        }

        // Match needle characters case-insensitively
        let mut h_idx = i;
        let mut n_idx = 0;
        let mut matched = true;

        while n_idx < needle_chars.len() {
            if h_idx >= hay_chars.len() {
                matched = false;
                break;
            }
            let lower: Vec<char> = hay_chars[h_idx].1.to_lowercase().collect();
            if n_idx + lower.len() > needle_chars.len()
                || lower
                    .iter()
                    .enumerate()
                    .any(|(k, &c)| needle_chars[n_idx + k] != c)
            {
                matched = false;
                break;
            }
            n_idx += lower.len();
            h_idx += 1;
        }

        if matched {
            let end_ok = !ends_with_word
                || h_idx >= hay_chars.len()
                || !is_word_char(hay_chars[h_idx].1);
            if end_ok {
                let start_byte = hay_chars[i].0;
                let end_byte = if h_idx < hay_chars.len() {
                    hay_chars[h_idx].0
                } else {
                    haystack.len()
                };
                matches.push(start_byte..end_byte);
                i = h_idx;
                continue;
            }
        }

        i += 1;
    }

    matches
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn replaces_trigger_with_markdown_link() {
        let links = vec![
            SmartLink::new("github", "https://github.com"),
            SmartLink::new("open github", "https://github.com/resonant").with_label("GitHub"),
        ];
        let res = SmartLinkProcessor::new().process("Please open github and check github.", &links);
        assert_eq!(
            res.text,
            "Please [GitHub](https://github.com/resonant) and check [github](https://github.com)."
        );
        assert_eq!(res.match_count, 2);
    }

    #[test]
    fn respects_word_boundaries_and_enabled_flag() {
        let links = vec![
            SmartLink::new("hub", "https://hub.example.com"),
            SmartLink::new("docs", "https://docs.example.com").with_enabled(false),
        ];
        let res = SmartLinkProcessor::new().process("github docs hub", &links);
        assert_eq!(res.text, "github docs [hub](https://hub.example.com)");
        assert_eq!(res.match_count, 1);
    }
}
