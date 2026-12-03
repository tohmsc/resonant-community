//! Converts explicitly spoken structural commands into literal layout:
//!
//! - `"new line"` / `"next line"` / `"newline"` -> `"\n"`
//! - `"new paragraph"` / `"next paragraph"` -> `"\n\n"`
//! - `"bullet point"` / `"new bullet"` / `"next bullet"` / `"new bullet point"` / `"next bullet point"` -> `"\n- "`
//!
//! Guards against prose usage preceded by determiners/possessives ("our new line of clothing",
//! "add a bullet point system") or followed by `"of"`.
//!
//! Mirrors `Sources/Resonant/TextProcessing/SpokenCommandProcessor.swift`.

use std::ops::Range;

/// Determiners/modifiers that mark the phrase as prose about a line, paragraph,
/// or bullet point rather than a dictation command.
const BLOCKED_PRECEDING_WORDS: &[&str] = &[
    "a", "an", "the", "this", "that", "these", "those", "each", "every", "any", "some", "no",
    "one", "single", "my", "your", "his", "her", "its", "our", "their", "whole", "entire",
    "another", "first", "second", "third", "last", "final", "previous", "extra", "per", "blank",
    "empty",
];

const BLOCKED_FOLLOWING_WORDS: &[&str] = &["of"];

#[derive(Debug, Clone)]
struct WordSpan {
    range: Range<usize>,
    lower: String,
}

/// Converts explicitly spoken structural commands into literal layout.
#[derive(Debug, Default, Clone, Copy)]
pub struct SpokenCommandProcessor;

impl SpokenCommandProcessor {
    pub fn process(text: &str) -> String {
        if text.is_empty() {
            return String::new();
        }

        let words = extract_words(text);
        if words.is_empty() {
            return text.to_string();
        }

        let mut replacements: Vec<(Range<usize>, &'static str)> = Vec::new();
        let mut i = 0;

        while i < words.len() {
            if let Some((end_idx, replacement)) = match_command_at(&words, i, text) {
                let match_range = words[i].range.start..words[end_idx].range.end;
                if is_command_usage(text, &match_range) {
                    replacements.push((match_range, replacement));
                    i = end_idx + 1;
                    continue;
                }
            }
            i += 1;
        }

        if replacements.is_empty() {
            return text.to_string();
        }

        let mut result = text.to_string();
        for (range, replacement) in replacements.into_iter().rev() {
            result.replace_range(range, replacement);
        }

        cleaned_up(&result)
    }
}

/// Convenience helper delegating to [`SpokenCommandProcessor::process`].
pub fn process(text: &str) -> String {
    SpokenCommandProcessor::process(text)
}

fn extract_words(text: &str) -> Vec<WordSpan> {
    let mut words = Vec::new();
    let mut start: Option<usize> = None;

    for (idx, ch) in text.char_indices() {
        if ch.is_alphanumeric() || ch == '_' {
            if start.is_none() {
                start = Some(idx);
            }
        } else if let Some(s) = start.take() {
            words.push(WordSpan {
                range: s..idx,
                lower: text[s..idx].to_lowercase(),
            });
        }
    }
    if let Some(s) = start {
        words.push(WordSpan {
            range: s..text.len(),
            lower: text[s..].to_lowercase(),
        });
    }
    words
}

fn only_spaces_between(text: &str, a: &WordSpan, b: &WordSpan) -> bool {
    let gap = &text[a.range.end..b.range.start];
    !gap.is_empty() && gap.chars().all(|c| c.is_whitespace())
}

fn match_command_at(
    words: &[WordSpan],
    i: usize,
    text: &str,
) -> Option<(usize, &'static str)> {
    let w0 = words[i].lower.as_str();

    // Single-word "newline"
    if w0 == "newline" {
        return Some((i, "\n"));
    }

    if i + 1 >= words.len() || !only_spaces_between(text, &words[i], &words[i + 1]) {
        return None;
    }
    let w1 = words[i + 1].lower.as_str();

    // "(new|next) paragraph"
    if matches!(w0, "new" | "next") && w1 == "paragraph" {
        return Some((i + 1, "\n\n"));
    }

    // "(new|next) line"
    if matches!(w0, "new" | "next") && w1 == "line" {
        return Some((i + 1, "\n"));
    }

    // "(new|next) bullet [point]"
    if matches!(w0, "new" | "next") && w1 == "bullet" {
        if i + 2 < words.len()
            && only_spaces_between(text, &words[i + 1], &words[i + 2])
            && words[i + 2].lower == "point"
        {
            return Some((i + 2, "\n- "));
        }
        return Some((i + 1, "\n- "));
    }

    // "bullet point"
    if w0 == "bullet" && w1 == "point" {
        return Some((i + 1, "\n- "));
    }

    None
}

fn is_command_usage(text: &str, range: &Range<usize>) -> bool {
    if let Some(before) = word_ending_at(text, range.start) {
        if BLOCKED_PRECEDING_WORDS.contains(&before.as_str()) {
            return false;
        }
    }
    if let Some(after) = word_starting_at(text, range.end) {
        if BLOCKED_FOLLOWING_WORDS.contains(&after.as_str()) {
            return false;
        }
    }
    true
}

fn word_ending_at(text: &str, location: usize) -> Option<String> {
    let prefix = &text[..location];
    let trimmed = prefix.trim_end_matches(|c: char| c == ' ' || c == '\t');
    let mut start = trimmed.len();
    for (idx, ch) in trimmed.char_indices().rev() {
        if ch.is_alphabetic() {
            start = idx;
        } else {
            break;
        }
    }
    if start < trimmed.len() {
        Some(trimmed[start..].to_lowercase())
    } else {
        None
    }
}

fn word_starting_at(text: &str, location: usize) -> Option<String> {
    let suffix = &text[location..];
    let trimmed = suffix.trim_start_matches(|c: char| c == ' ' || c == '\t');
    let mut end = 0;
    for (idx, ch) in trimmed.char_indices() {
        if ch.is_alphabetic() {
            end = idx + ch.len_utf8();
        } else {
            break;
        }
    }
    if end > 0 {
        Some(trimmed[..end].to_lowercase())
    } else {
        None
    }
}

/// Removes auto-punctuation artifacts stranded around inserted breaks.
fn cleaned_up(text: &str) -> String {
    // Process line-by-line after normalizing line endings and spacing.
    // Rule 1: Strip trailing `[ \t]*[,;][ \t]*` before `\n`.
    // Rule 2: Strip stray punctuation `[,.;:]+` right after `\n- ` or `\n`.
    // Rule 3: Trim horizontal spaces around `\n` and collapse spaces after `- `.
    // Rule 4: Collapse 3+ newlines into `\n\n`.
    // Rule 5: Trim edges and remove empty trailing `-` bullet.
    let raw_lines: Vec<&str> = text.split('\n').collect();
    let mut lines: Vec<String> = Vec::with_capacity(raw_lines.len());

    for (idx, &raw_line) in raw_lines.iter().enumerate() {
        let mut line = raw_line.trim_matches(|c: char| c == ' ' || c == '\t').to_string();

        // Stray punctuation after a line break or bullet marker (only on lines following a break).
        if idx > 0 {
            if let Some(rest) = line.strip_prefix("- ") {
                let cleaned_rest = rest
                    .trim_start_matches(|c: char| c == ' ' || c == '\t')
                    .trim_start_matches(|c: char| matches!(c, ',' | '.' | ';' | ':'))
                    .trim_start_matches(|c: char| c == ' ' || c == '\t');
                line = if cleaned_rest.is_empty() {
                    "-".to_string()
                } else {
                    format!("- {cleaned_rest}")
                };
            } else if line == "-" {
                // Keep empty bullet for now; stripped if trailing.
            } else {
                line = line
                    .trim_start_matches(|c: char| matches!(c, ',' | '.' | ';' | ':'))
                    .trim_start_matches(|c: char| c == ' ' || c == '\t')
                    .to_string();
            }
        }

        // Trailing comma/semicolon before a break is an auto-punct artifact;
        // sentence punctuation (. ! ? :) before a break is kept.
        if idx + 1 < raw_lines.len() {
            let trimmed_end = line.trim_end_matches(|c: char| c == ' ' || c == '\t');
            if let Some(stripped) = trimmed_end.strip_suffix([',', ';']) {
                line = stripped
                    .trim_end_matches(|c: char| c == ' ' || c == '\t')
                    .to_string();
            }
        }

        lines.push(line);
    }

    let joined = lines.join("\n");

    // Collapse 3+ consecutive newlines to `\n\n`.
    let mut collapsed = String::with_capacity(joined.len());
    let mut newline_run = 0usize;
    for ch in joined.chars() {
        if ch == '\n' {
            newline_run += 1;
            if newline_run <= 2 {
                collapsed.push('\n');
            }
        } else {
            newline_run = 0;
            collapsed.push(ch);
        }
    }

    let mut result = collapsed.trim().to_string();

    // Strip a dangling empty bullet at the end (`\n-` or bare `-`).
    loop {
        let trimmed = result.trim_end_matches(|c: char| c == ' ' || c == '\t');
        if trimmed == "-" {
            result.clear();
            break;
        }
        if let Some(prefix) = trimmed.strip_suffix("\n-") {
            result = prefix.trim().to_string();
        } else {
            result = trimmed.to_string();
            break;
        }
    }

    result.trim().to_string()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn converts_new_line_and_new_paragraph() {
        assert_eq!(
            SpokenCommandProcessor::process("Buy milk, new line, buy eggs"),
            "Buy milk\nbuy eggs"
        );
        assert_eq!(
            SpokenCommandProcessor::process("First paragraph. New paragraph Second paragraph."),
            "First paragraph.\n\nSecond paragraph."
        );
        assert_eq!(
            SpokenCommandProcessor::process("Hello world newline second line"),
            "Hello world\nsecond line"
        );
        // Preceded by "one" is prose, not a command
        assert_eq!(
            SpokenCommandProcessor::process("Add one new line here."),
            "Add one new line here."
        );
    }

    #[test]
    fn converts_bullet_point_commands() {
        assert_eq!(
            SpokenCommandProcessor::process(
                "Shopping list: bullet point milk, bullet point eggs, next bullet bread"
            ),
            "Shopping list:\n- milk\n- eggs\n- bread"
        );
    }

    #[test]
    fn preserves_prose_usages() {
        assert_eq!(
            SpokenCommandProcessor::process("Add a bullet point system to our editor."),
            "Add a bullet point system to our editor."
        );
        assert_eq!(
            SpokenCommandProcessor::process("Our new line of clothing launches soon."),
            "Our new line of clothing launches soon."
        );
        assert_eq!(
            SpokenCommandProcessor::process("Launch a new line of products next week."),
            "Launch a new line of products next week."
        );
        assert_eq!(
            SpokenCommandProcessor::process("Read the next paragraph carefully."),
            "Read the next paragraph carefully."
        );
    }

    #[test]
    fn strips_empty_edge_commands() {
        assert_eq!(
            SpokenCommandProcessor::process("Hello world bullet point"),
            "Hello world"
        );
        assert_eq!(
            SpokenCommandProcessor::process("new line Hello world new paragraph"),
            "Hello world"
        );
    }
}
