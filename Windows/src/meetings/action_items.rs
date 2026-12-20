use crate::meetings::synthesizer::{format_citation, ExtractedActionItem, MeetingTranscriptLine};
use crate::meetings::templates::{MeetingTemplate, SectionKind};
use std::collections::HashSet;

#[derive(Debug, Clone)]
struct CandidateItem {
    item: ExtractedActionItem,
    score: f64,
    order_index: usize,
}

#[derive(Debug, Clone)]
struct ParsedMarkdownCandidate {
    item: ExtractedActionItem,
    order_index: usize,
}

const PLACEHOLDER_TEXTS: &[&str] = &[
    "none",
    "none captured",
    "none noted",
    "none stated",
    "none identified",
    "none detected",
    "none recorded",
    "none mentioned",
    "n/a",
    "na",
    "tbd",
    "nothing committed",
    "nothing to do",
    "no action items",
    "no concrete action items detected",
];

const ACTION_SECTION_TITLES: &[&str] = &[
    "action items",
    "action item",
    "next steps",
    "next step",
    "follow-ups",
    "follow ups",
    "follow-up",
    "follow up",
    "immediate actions",
    "deal next steps",
    "hiring next steps",
    "experiments & owners",
    "to-do",
    "to-dos",
    "todo",
    "todos",
    "tasks",
    "commitments",
    "deliverables",
];

const NON_OWNER_LABELS: &[&str] = &[
    "unassigned",
    "unknown",
    "tbd",
    "none",
    "n/a",
    "na",
    "todo",
    "to-do",
    "to do",
    "action",
    "action item",
    "action items",
    "follow-up",
    "follow up",
    "follow-ups",
    "next step",
    "next steps",
    "task",
    "tasks",
    "note",
    "notes",
    "reminder",
    "urgent",
    "priority",
    "high priority",
    "low priority",
    "blocker",
    "risk",
    "decision",
    "summary",
    "update",
    "status",
    "owner",
    "due",
    "everyone",
    "all",
];

const NON_OWNER_FIRST_WORDS: &[&str] = &[
    "send", "share", "schedule", "book", "create", "draft", "write", "prepare",
    "update", "revise", "review", "fix", "resolve", "investigate", "check",
    "confirm", "verify", "test", "benchmark", "deploy", "ship", "publish",
    "merge", "open", "file", "submit", "email", "ping", "reach", "follow",
    "coordinate", "sync", "align", "document", "summarize", "circulate",
    "upload", "post", "add", "remove", "migrate", "refactor", "clean", "audit",
    "finalize", "sign", "approve", "deliver", "demo", "present", "prototype",
    "spec", "scope", "estimate", "prioritize", "triage", "unblock", "escalate",
    "order", "purchase", "renew", "cancel", "invite", "onboard", "export",
    "import", "configure", "enable", "disable", "integrate", "implement",
    "build", "design", "wire", "track", "measure", "monitor", "look", "take",
    "set", "get", "make", "run", "close", "move", "discuss", "clarify",
    "pricing", "billing", "onboarding", "launch", "security", "timeline",
    "budget", "hiring", "roadmap", "documentation", "docs", "testing",
    "release", "migration", "api", "ui", "ux", "backend", "frontend",
    "mobile", "ios", "windows", "macos",
];

const NON_OWNER_ANY_WORD: &[&str] = &[
    "action", "actions", "item", "items", "step", "steps", "task", "tasks",
    "note", "notes", "follow-up", "followup", "todo", "to-do", "reminder",
    "pricing", "billing", "onboarding", "launch", "security", "timeline",
    "budget", "hiring", "roadmap", "documentation", "docs", "testing",
    "release", "migration", "api", "ui", "ux", "backend", "frontend",
    "mobile", "ios", "windows", "macos", "database", "sharding", "customer",
    "enterprise", "platform", "infrastructure", "checkout", "analytics",
    "architecture", "deployment", "performance", "compliance", "legal",
    "finance", "marketing", "sales", "product", "engineering", "support",
    "design", "server", "client", "oauth", "mcp", "sync", "search",
    "export", "import", "webhook", "calendar", "audio", "video", "transcript",
    "summary", "meeting", "screen", "feature", "project", "sprint",
    "quarter", "checklist", "review", "update", "status", "goal", "goals",
    "plan", "scope", "risk", "risks", "blocker", "blockers", "decision",
    "decisions", "metric", "metrics", "overview", "recap",
];

const ACTION_VERBS_SINGLE: &[&str] = &[
    "send", "share", "schedule", "book", "create", "draft", "write", "prepare",
    "update", "revise", "review", "fix", "resolve", "investigate", "check",
    "confirm", "verify", "test", "benchmark", "deploy", "ship", "publish",
    "merge", "open", "file", "submit", "email", "ping", "coordinate", "sync",
    "align", "document", "summarize", "circulate", "upload", "post", "add",
    "remove", "migrate", "refactor", "audit", "finalize", "approve", "deliver",
    "demo", "present", "prototype", "spec", "scope", "estimate", "prioritize",
    "triage", "unblock", "escalate", "order", "purchase", "renew", "cancel",
    "invite", "onboard", "export", "import", "configure", "enable", "disable",
    "integrate", "implement", "build", "design", "wire", "track", "measure",
    "monitor", "finish", "complete", "clarify", "ask", "call", "text",
    "message", "remind", "notify", "handle", "address",
];

const ACTION_VERBS_MULTI: &[&[&str]] = &[
    &["reach", "out"],
    &["follow", "up"],
    &["clean", "up"],
    &["sign", "off"],
    &["take", "over"],
    &["hand", "off"],
    &["set", "up"],
    &["put", "together"],
    &["look", "into"],
];

const RECIPIENT_PREPOSITIONS: &[&str] = &[
    "to", "with", "for", "from", "about", "cc",
    "email", "ping", "ask", "call", "message", "text", "remind", "tell",
    "notify", "thank", "meet", "invite",
];

const SPOKEN_LEAD_FILLERS: &[&str] = &[
    "sounds good", "all right", "alright", "actually", "basically",
    "um", "uh", "yeah", "yes", "okay", "ok", "so", "well", "right",
    "like", "sure", "great", "cool", "perfect", "hey", "and", "but",
];

const WEEKDAYS: &[&str] = &[
    "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
];

const MONTHS: &[&str] = &[
    "january", "february", "march", "april", "may", "june",
    "july", "august", "september", "october", "november", "december",
    "jan", "feb", "mar", "apr", "jun", "jul", "aug", "sep", "sept", "oct", "nov", "dec",
];

const STOPWORDS: &[&str] = &[
    "the", "and", "for", "that", "this", "with", "from", "are", "was", "were",
    "have", "has", "had", "not", "but", "you", "your", "they", "their", "them",
    "she", "him", "his", "her", "our", "we", "will", "would", "could", "should",
    "can", "just", "like", "what", "when", "where", "which", "who", "how",
    "why", "about", "into", "over", "after", "before", "there", "here", "then",
    "than", "also", "very", "much", "more", "some", "any", "all", "one", "two",
    "yes", "yeah", "okay", "right", "well", "think", "know", "really", "actually",
    "going", "gonna", "want", "said", "says", "been", "being", "make", "made",
];

// ---------------------------------------------------------------------------
// Shared Helpers
// ---------------------------------------------------------------------------

pub fn is_placeholder_action_text(raw: &str) -> bool {
    let cleaned = raw.replace(['*', '_'], "");
    let stripped = cleaned
        .trim()
        .trim_end_matches(['.', '!'])
        .trim()
        .to_ascii_lowercase();
    if stripped.is_empty() || PLACEHOLDER_TEXTS.contains(&stripped.as_str()) {
        return true;
    }
    if stripped == "no" {
        return true;
    }
    for prefix in [
        "no action",
        "no concrete",
        "no follow",
        "no next",
        "no explicit",
        "no item",
        "no task",
        "no commitment",
        "no todo",
        "no to-do",
        "no deliverable",
    ] {
        if stripped.starts_with(prefix) {
            return true;
        }
    }
    false
}

pub fn normalized_heading(raw: &str) -> String {
    raw.trim()
        .trim_start_matches('#')
        .trim_matches(|c: char| c.is_whitespace() || matches!(c, '*' | '_' | '`' | ':'))
        .to_ascii_lowercase()
}

pub fn is_action_section_heading(heading: &str, template: Option<&MeetingTemplate>) -> bool {
    let norm = normalized_heading(heading);
    if norm.is_empty() {
        return false;
    }
    if ACTION_SECTION_TITLES.contains(&norm.as_str()) {
        return true;
    }
    if let Some(tpl) = template {
        return tpl
            .sections
            .iter()
            .any(|s| s.kind == SectionKind::ActionItems && normalized_heading(&s.title) == norm);
    }
    false
}

fn is_generic_speaker_label(lower: &str) -> bool {
    if lower == "them" || lower == "speaker" {
        return true;
    }
    if let Some(rest) = lower.strip_prefix("speaker") {
        let trimmed = rest.trim();
        return !trimmed.is_empty() && trimmed.chars().all(|c| c.is_ascii_digit());
    }
    false
}

pub fn build_known_names(attendees: &[String], lines: &[MeetingTranscriptLine]) -> HashSet<String> {
    let mut names = HashSet::new();
    for src in attendees.iter().chain(lines.iter().map(|l| &l.speaker_label)) {
        let trimmed = src.trim();
        if trimmed.is_empty() {
            continue;
        }
        let lower = trimmed.to_ascii_lowercase();
        names.insert(lower.clone());
        if !is_generic_speaker_label(&lower) {
            if let Some(first) = trimmed.split_whitespace().next() {
                if first.chars().count() >= 2 {
                    names.insert(first.to_ascii_lowercase());
                }
            }
        }
    }
    names
}

pub fn is_plausible_owner_name(raw: &str, known_names: &HashSet<String>) -> bool {
    let cleaned = raw
        .replace("**", "")
        .replace('*', "")
        .trim()
        .trim_end_matches(':')
        .trim()
        .to_string();
    if cleaned.is_empty() || cleaned.chars().count() > 36 || cleaned.ends_with('?') {
        return false;
    }
    let lower = cleaned.to_ascii_lowercase();
    if NON_OWNER_LABELS.contains(&lower.as_str()) {
        return false;
    }
    if known_names.contains(&lower) {
        return true;
    }
    let words: Vec<&str> = cleaned.split_whitespace().collect();
    if words.is_empty() || words.len() > 4 {
        return false;
    }
    let is_speaker_num = is_generic_speaker_label(&lower) && lower != "them";
    if cleaned.chars().any(|c| c.is_ascii_digit()) && !is_speaker_num {
        return false;
    }
    if cleaned.contains('/') || cleaned.contains('[') || cleaned.contains(']') {
        return false;
    }
    let first_lower = words[0].to_ascii_lowercase();
    if NON_OWNER_FIRST_WORDS.contains(&first_lower.as_str()) {
        return false;
    }
    if words
        .iter()
        .any(|w| NON_OWNER_ANY_WORD.contains(&w.to_ascii_lowercase().as_str()))
    {
        return false;
    }
    if lower == "you" || lower == "me" || lower == "team" {
        return lower == "you";
    }
    cleaned
        .chars()
        .next()
        .map(|c| c.is_uppercase())
        .unwrap_or(false)
}

fn capitalize_word(w: &str) -> String {
    let mut chars = w.chars();
    match chars.next() {
        Some(first) => {
            let mut out = first.to_uppercase().to_string();
            out.push_str(&chars.as_str().to_ascii_lowercase());
            out
        }
        None => String::new(),
    }
}

pub fn normalize_due_date(raw: &str) -> Option<String> {
    let mut text = raw
        .trim()
        .trim_matches(|c: char| c.is_whitespace() || matches!(c, '.' | ',' | ';' | ':'))
        .to_string();
    let lower_init = text.to_ascii_lowercase();
    for prefix in ["due ", "by ", "before ", "until ", "on "] {
        if lower_init.starts_with(prefix) {
            text = text[prefix.len()..].trim().to_string();
            break;
        }
    }
    if text.is_empty() {
        return None;
    }
    let lower = text.to_ascii_lowercase();
    if matches!(
        lower.as_str(),
        "not stated" | "none" | "n/a" | "na" | "tbd" | "unknown" | "unstated"
    ) {
        return None;
    }
    match lower.as_str() {
        "eod" | "end of day" | "end of the day" => return Some("EOD".to_string()),
        "eow" | "end of week" | "end of the week" => return Some("end of week".to_string()),
        "end of month" | "end of the month" => return Some("end of month".to_string()),
        "end of quarter" | "end of the quarter" => return Some("end of quarter".to_string()),
        "today" | "tomorrow" | "this week" | "next week" | "noon" | "midnight" => {
            return Some(lower);
        }
        "q1" | "q2" | "q3" | "q4" => return Some(lower.to_ascii_uppercase()),
        _ => {}
    }
    if WEEKDAYS.contains(&lower.as_str()) {
        return Some(capitalize_word(&lower));
    }
    if let Some(rest) = lower.strip_prefix("next ") {
        if WEEKDAYS.contains(&rest) {
            return Some(format!("next {}", capitalize_word(rest)));
        }
    }
    let parts: Vec<&str> = lower.split_whitespace().collect();
    if parts.len() == 2 && MONTHS.contains(&parts[0]) && is_ordinal_day(parts[1]) {
        return Some(format!("{} {}", capitalize_word(parts[0]), parts[1]));
    }
    Some(text)
}

fn is_ordinal_day(tok: &str) -> bool {
    let digits = tok
        .strip_suffix("st")
        .or_else(|| tok.strip_suffix("nd"))
        .or_else(|| tok.strip_suffix("rd"))
        .or_else(|| tok.strip_suffix("th"))
        .unwrap_or(tok);
    if digits.is_empty() || digits.len() > 2 || !digits.chars().all(|c| c.is_ascii_digit()) {
        return false;
    }
    digits.parse::<u32>().map(|d| (1..=31).contains(&d)).unwrap_or(false)
}

fn is_standalone_due_expression(lower: &str) -> bool {
    if matches!(
        lower,
        "today"
            | "tomorrow"
            | "eod"
            | "eow"
            | "this week"
            | "next week"
            | "end of day"
            | "end of the day"
            | "end of week"
            | "end of the week"
            | "end of month"
            | "end of the month"
            | "end of quarter"
            | "end of the quarter"
            | "q1"
            | "q2"
            | "q3"
            | "q4"
            | "noon"
            | "midnight"
    ) || WEEKDAYS.contains(&lower)
    {
        return true;
    }
    if let Some(rest) = lower.strip_prefix("next ") {
        if WEEKDAYS.contains(&rest) {
            return true;
        }
    }
    let parts: Vec<&str> = lower.split_whitespace().collect();
    parts.len() == 2 && MONTHS.contains(&parts[0]) && is_ordinal_day(parts[1])
}

pub fn extract_due_date(text: &str) -> Option<String> {
    let tokens = tokenize_words(text);
    if tokens.is_empty() {
        return None;
    }
    let refs: Vec<&str> = tokens.iter().map(String::as_str).collect();

    // 1. (by|before|until|due|on) [next] <weekday>
    for i in 0..refs.len() {
        if matches!(refs[i], "by" | "before" | "until" | "due" | "on") {
            if i + 2 < refs.len() && refs[i + 1] == "next" && WEEKDAYS.contains(&refs[i + 2]) {
                return Some(format!("next {}", capitalize_word(refs[i + 2])));
            }
            if i + 1 < refs.len() && WEEKDAYS.contains(&refs[i + 1]) {
                return Some(capitalize_word(refs[i + 1]));
            }
        }
    }
    // 2. next <weekday>
    for i in 0..refs.len().saturating_sub(1) {
        if refs[i] == "next" && WEEKDAYS.contains(&refs[i + 1]) {
            return Some(format!("next {}", capitalize_word(refs[i + 1])));
        }
    }
    // 3. (by|before|until|due|on) <month> <day>
    for i in 0..refs.len().saturating_sub(2) {
        if matches!(refs[i], "by" | "before" | "until" | "due" | "on")
            && MONTHS.contains(&refs[i + 1])
            && is_ordinal_day(refs[i + 2])
        {
            return Some(format!("{} {}", capitalize_word(refs[i + 1]), refs[i + 2]));
        }
    }
    // 4. (by|before|until|due) (eod|eow|end of [the] day/week/month/quarter|noon|midnight|q1..q4)
    for i in 0..refs.len().saturating_sub(1) {
        if matches!(refs[i], "by" | "before" | "until" | "due") {
            if let Some(hit) = match_due_tail(&refs[i + 1..]) {
                return Some(hit);
            }
        }
    }
    // 5. Standalone tomorrow, eod, end of [the] day/week/month, next week, this week
    for i in 0..refs.len() {
        match refs[i] {
            "tomorrow" => return Some("tomorrow".to_string()),
            "eod" => return Some("EOD".to_string()),
            _ => {}
        }
        if refs[i..].starts_with(&["end", "of", "the", "day"])
            || refs[i..].starts_with(&["end", "of", "day"])
        {
            return Some("EOD".to_string());
        }
        if refs[i..].starts_with(&["end", "of", "the", "week"])
            || refs[i..].starts_with(&["end", "of", "week"])
        {
            return Some("end of week".to_string());
        }
        if refs[i..].starts_with(&["end", "of", "the", "month"])
            || refs[i..].starts_with(&["end", "of", "month"])
        {
            return Some("end of month".to_string());
        }
        if refs[i..].starts_with(&["next", "week"]) {
            return Some("next week".to_string());
        }
        if refs[i..].starts_with(&["this", "week"]) {
            return Some("this week".to_string());
        }
    }
    // 6. today only with deadline/future cue and no past-tense reporting markers
    if refs.contains(&"today") {
        let has_past = refs.iter().any(|w| {
            matches!(
                *w,
                "earlier"
                    | "discussed"
                    | "met"
                    | "talked"
                    | "mentioned"
                    | "shipped"
                    | "finished"
                    | "completed"
            )
        });
        let has_pair = (0..refs.len()).any(|i| {
            (refs[i] == "today"
                && i > 0
                && matches!(refs[i - 1], "by" | "before" | "due" | "later"))
                || (refs[i] == "today"
                    && i + 1 < refs.len()
                    && matches!(refs[i + 1], "by" | "before" | "at"))
                || matches!(
                    refs[i],
                    "will" | "i'll" | "we'll" | "should" | "must" | "need" | "going"
                )
        });
        if has_pair && !has_past {
            return Some("today".to_string());
        }
    }
    None
}

fn match_due_tail(tail: &[&str]) -> Option<String> {
    if tail.is_empty() {
        return None;
    }
    match tail[0] {
        "eod" => return Some("EOD".to_string()),
        "eow" => return Some("end of week".to_string()),
        "noon" | "midnight" => return Some(tail[0].to_string()),
        "q1" | "q2" | "q3" | "q4" => return Some(tail[0].to_ascii_uppercase()),
        _ => {}
    }
    if tail.starts_with(&["end", "of", "the", "day"]) || tail.starts_with(&["end", "of", "day"]) {
        return Some("EOD".to_string());
    }
    if tail.starts_with(&["end", "of", "the", "week"]) || tail.starts_with(&["end", "of", "week"]) {
        return Some("end of week".to_string());
    }
    if tail.starts_with(&["end", "of", "the", "month"]) || tail.starts_with(&["end", "of", "month"])
    {
        return Some("end of month".to_string());
    }
    if tail.starts_with(&["end", "of", "the", "quarter"])
        || tail.starts_with(&["end", "of", "quarter"])
    {
        return Some("end of quarter".to_string());
    }
    if tail.len() >= 2 && tail[0].chars().all(|c| c.is_ascii_digit()) {
        if matches!(tail[1], "am" | "pm") {
            return Some(format!("{} {}", tail[0], tail[1]));
        }
        if tail.len() >= 3 && matches!((tail[1], tail[2]), ("a", "m") | ("p", "m")) {
            return Some(format!("{} {}{}", tail[0], tail[1], tail[2]));
        }
    }
    None
}

pub fn word_boundary_truncate(text: &str, max_chars: usize) -> String {
    let trimmed = text.trim();
    let total = trimmed.chars().count();
    if total <= max_chars || max_chars <= 4 {
        return trimmed.to_string();
    }
    let byte_limit = trimmed
        .char_indices()
        .nth(max_chars)
        .map(|(i, _)| i)
        .unwrap_or(trimmed.len());
    let slice = &trimmed[..byte_limit];
    let cut_bytes = match slice.rfind(char::is_whitespace) {
        Some(pos) if slice[..pos].chars().count() >= max_chars / 2 => pos,
        _ => byte_limit,
    };
    let clipped = trimmed[..cut_bytes]
        .trim_end_matches(|c: char| c.is_whitespace() || matches!(c, ',' | ';' | ':' | '-'));
    format!("{clipped}…")
}

// ---------------------------------------------------------------------------
// Markdown AI Output Parser
// ---------------------------------------------------------------------------

pub fn extract_markdown_action_items_for_template(
    md: &str,
    template: Option<&MeetingTemplate>,
    lines: &[MeetingTranscriptLine],
) -> Vec<ExtractedActionItem> {
    let known_names = build_known_names(&[], lines);
    let max_ts = if lines.is_empty() {
        None
    } else {
        Some(
            lines
                .iter()
                .map(|l| l.offset_seconds)
                .fold(0.0_f64, f64::max)
                + 15.0,
        )
    };

    let mut in_action_section = false;
    let mut candidates: Vec<ParsedMarkdownCandidate> = Vec::new();
    let mut order = 0_usize;

    for raw in md.lines() {
        let indent = raw
            .chars()
            .take_while(|c| *c == ' ' || *c == '\t')
            .map(|c| if c == '\t' { 2 } else { 1 })
            .sum::<usize>();
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            continue;
        }
        if is_heading_line(trimmed) {
            in_action_section = is_action_section_heading(trimmed, template);
            continue;
        }
        if let Some((done, body)) = parse_explicit_checkbox(trimmed) {
            if let Some(item) = parse_markdown_item_body(body, done, &known_names, max_ts) {
                candidates.push(ParsedMarkdownCandidate {
                    item,
                    order_index: order,
                });
                order += 1;
            }
            continue;
        }
        if in_action_section && indent < 2 {
            if let Some(body) = parse_plain_bullet(trimmed) {
                if let Some(item) = parse_markdown_item_body(body, false, &known_names, max_ts) {
                    candidates.push(ParsedMarkdownCandidate {
                        item,
                        order_index: order,
                    });
                    order += 1;
                }
            }
        }
    }

    dedup_parsed_markdown(candidates)
}

fn parse_markdown_item_body(
    raw_body: &str,
    done: bool,
    known_names: &HashSet<String>,
    max_ts: Option<f64>,
) -> Option<ExtractedActionItem> {
    let mut body = raw_body.trim().to_string();
    if body.is_empty() || is_placeholder_action_text(&body) {
        return None;
    }
    let (stripped_body, extracted_ts) = extract_and_strip_timestamps(&body, max_ts);
    body = stripped_body;

    let mut owner: Option<String> = None;
    let mut due: Option<String> = None;

    // 1. Peel trailing `*(Owner · Due)*`
    let (after_italic, italic_segments) = peel_trailing_italic_metadata(&body);
    body = after_italic;
    for seg in italic_segments {
        if let Some(parsed_due) = normalize_due_or_extract(&seg) {
            if due.is_none() {
                due = Some(parsed_due);
            }
        } else if is_plausible_owner_name(&seg, known_names) && owner.is_none() {
            owner = Some(clean_inline_formatting(&seg));
        }
    }

    // 2. Peel trailing `- Owner: X - Due: Y` or `| Owner: X | Due: Y`
    let (after_kv, kv_owner, kv_due) = peel_trailing_kv_metadata(&body, known_names);
    body = after_kv;
    if owner.is_none() {
        owner = kv_owner;
    }
    if due.is_none() {
        due = kv_due;
    }

    // 3. Peel trailing `(due ...)` / `(by ...)` / `(Owner: ...)`
    let (after_paren, paren_owner, paren_due) = peel_trailing_paren_metadata(&body, known_names);
    body = after_paren;
    if owner.is_none() {
        owner = paren_owner;
    }
    if due.is_none() {
        due = paren_due;
    }

    // 4. Peel leading `**Owner** — `, `**Owner:** `, `Owner — `, `Owner: `
    if owner.is_none() {
        if let (Some(lead_owner), rest) = peel_leading_owner_prefix(&body, known_names) {
            owner = Some(lead_owner);
            body = rest;
        }
    }

    let clean_text = clean_inline_formatting(&body);
    if clean_text.is_empty() || is_placeholder_action_text(&clean_text) {
        return None;
    }
    if due.is_none() {
        due = extract_due_date(&clean_text);
    }

    Some(ExtractedActionItem {
        id: uuid::Uuid::new_v4().to_string(),
        text: clean_text,
        owner,
        due,
        done,
        seconds: extracted_ts,
    })
}

fn dedup_parsed_markdown(candidates: Vec<ParsedMarkdownCandidate>) -> Vec<ExtractedActionItem> {
    let mut accepted: Vec<ParsedMarkdownCandidate> = Vec::new();
    for cand in candidates {
        let stem = normalized_comparison_stem(&cand.item.text);
        if stem.is_empty() {
            continue;
        }
        let cand_tokens = content_token_set(&cand.item.text);
        if let Some(idx) = accepted.iter().position(|existing| {
            let same_owner =
                same_or_unspecified_owner(existing.item.owner.as_deref(), cand.item.owner.as_deref());
            if !same_owner {
                return false;
            }
            if normalized_comparison_stem(&existing.item.text) == stem {
                return true;
            }
            let ex_tokens = content_token_set(&existing.item.text);
            jaccard_similarity(&cand_tokens, &ex_tokens) >= 0.80
        }) {
            if metadata_richness(&cand.item) > metadata_richness(&accepted[idx].item) {
                let mut merged = cand.item;
                if merged.owner.is_none() {
                    merged.owner = accepted[idx].item.owner.clone();
                }
                if merged.due.is_none() {
                    merged.due = accepted[idx].item.due.clone();
                }
                if merged.seconds.is_none() {
                    merged.seconds = accepted[idx].item.seconds;
                }
                if !merged.done && accepted[idx].item.done {
                    merged.done = true;
                }
                accepted[idx].item = merged;
            }
        } else {
            accepted.push(cand);
        }
    }
    accepted.sort_by_key(|c| c.order_index);
    accepted.into_iter().take(15).map(|c| c.item).collect()
}

fn metadata_richness(item: &ExtractedActionItem) -> u8 {
    let mut score = 0;
    if item.owner.is_some() {
        score += 2;
    }
    if item.due.is_some() {
        score += 2;
    }
    if item.seconds.is_some() {
        score += 1;
    }
    score
}

fn same_or_unspecified_owner(a: Option<&str>, b: Option<&str>) -> bool {
    let sa = a.map(str::trim).unwrap_or("").to_ascii_lowercase();
    let sb = b.map(str::trim).unwrap_or("").to_ascii_lowercase();
    sa.is_empty() || sb.is_empty() || sa == sb
}

// ---------------------------------------------------------------------------
// Checklist State Sync & Completion Preservation
// ---------------------------------------------------------------------------

pub fn set_markdown_checklist_state(
    md: &str,
    text: &str,
    owner: Option<&str>,
    done: bool,
) -> Option<String> {
    let target_norm = normalized_comparison_stem(&clean_inline_formatting(text));
    if target_norm.is_empty() {
        return None;
    }
    let target_owner_norm = owner.map(str::trim).unwrap_or("").to_ascii_lowercase();
    let empty_names = HashSet::new();

    let lines: Vec<&str> = md.lines().collect();
    let mut best: Option<(usize, i32, bool)> = None;

    for (idx, raw) in lines.iter().enumerate() {
        let trimmed = raw.trim_start();
        let Some((cur_done, body)) = parse_explicit_checkbox(trimmed) else {
            continue;
        };
        let parsed = parse_markdown_item_body(body, cur_done, &empty_names, None);
        let parsed_norm = parsed
            .as_ref()
            .map(|p| normalized_comparison_stem(&p.text))
            .unwrap_or_else(|| normalized_comparison_stem(&clean_inline_formatting(body)));
        if parsed_norm != target_norm
            && normalized_comparison_stem(&clean_inline_formatting(body)) != target_norm
        {
            continue;
        }
        let parsed_owner_norm = parsed
            .as_ref()
            .and_then(|p| p.owner.as_deref())
            .map(str::trim)
            .unwrap_or("")
            .to_ascii_lowercase();
        let owner_score = if !target_owner_norm.is_empty() && !parsed_owner_norm.is_empty() {
            if target_owner_norm == parsed_owner_norm {
                4
            } else {
                -4
            }
        } else if target_owner_norm != parsed_owner_norm {
            -1
        } else {
            0
        };
        let needs_flip = cur_done != done;
        let replace = match best {
            Some((_, best_score, best_flip)) => {
                owner_score > best_score || (owner_score == best_score && needs_flip && !best_flip)
            }
            None => true,
        };
        if replace {
            best = Some((idx, owner_score, needs_flip));
        }
    }

    let (target_idx, _, _) = best?;
    let mut owned_lines: Vec<String> = lines.into_iter().map(String::from).collect();
    let orig = &owned_lines[target_idx];
    let lead_ws_len = orig.len() - orig.trim_start().len();
    let lead_ws = &orig[..lead_ws_len];
    let rest = &orig[lead_ws_len..];
    let marker = rest.chars().next().unwrap_or('-');
    let (_, body) = parse_explicit_checkbox(rest)?;
    let new_box = if done { "[x]" } else { "[ ]" };
    owned_lines[target_idx] = format!("{lead_ws}{marker} {new_box} {body}");
    Some(owned_lines.join("\n"))
}

pub fn find_matching_action_item_index(
    existing: &[crate::db::ActionItem],
    id: Option<&str>,
    text: &str,
    owner: Option<&str>,
) -> Option<usize> {
    if let Some(in_id) = id.map(str::trim).filter(|s| !s.is_empty()) {
        if let Some(exact_idx) = existing
            .iter()
            .position(|ex| ex.id.as_deref().map(str::trim) == Some(in_id))
        {
            return Some(exact_idx);
        }
    }
    let item_norm = normalized_comparison_stem(text);
    let item_owner = owner.map(str::trim).unwrap_or("").to_ascii_lowercase();
    let stem_matches: Vec<(usize, String)> = existing
        .iter()
        .enumerate()
        .filter(|(_, ex)| normalized_comparison_stem(&ex.text) == item_norm)
        .map(|(idx, ex)| {
            (
                idx,
                ex.owner
                    .as_deref()
                    .map(str::trim)
                    .unwrap_or("")
                    .to_ascii_lowercase(),
            )
        })
        .collect();
    if item_owner.is_empty() {
        return stem_matches
            .iter()
            .find(|(_, ex_owner)| ex_owner.is_empty())
            .or_else(|| stem_matches.first())
            .map(|(idx, _)| *idx);
    }
    stem_matches
        .iter()
        .find(|(_, ex_owner)| *ex_owner == item_owner)
        .or_else(|| stem_matches.iter().find(|(_, ex_owner)| ex_owner.is_empty()))
        .map(|(idx, _)| *idx)
}

pub fn find_matching_existing_action_item<'a>(
    existing: &'a [crate::db::ActionItem],
    id: Option<&str>,
    text: &str,
    owner: Option<&str>,
) -> Option<&'a crate::db::ActionItem> {
    find_matching_action_item_index(existing, id, text, owner).and_then(|idx| existing.get(idx))
}

fn sync_markdown_checklist_states<'a, I>(enhanced_notes: &str, items: I) -> Option<String>
where
    I: IntoIterator<Item = (&'a str, Option<&'a str>, bool)>,
{
    let mut synced = enhanced_notes.to_string();
    let mut changed = false;
    for (text, owner, done) in items {
        if let Some(updated) = set_markdown_checklist_state(&synced, text, owner, done) {
            if updated != synced {
                synced = updated;
                changed = true;
            }
        }
    }
    if changed {
        Some(synced)
    } else {
        None
    }
}

pub fn preserve_action_item_completions_on_records(
    existing: &[crate::db::ActionItem],
    incoming: &mut [crate::db::ActionItem],
    enhanced_notes: Option<&str>,
) -> Option<String> {
    for item in incoming.iter_mut() {
        if let Some(ex) = find_matching_existing_action_item(
            existing,
            item.id.as_deref(),
            &item.text,
            item.owner.as_deref(),
        ) {
            item.done = ex.done;
        }
    }
    let notes = enhanced_notes?;
    sync_markdown_checklist_states(
        notes,
        incoming
            .iter()
            .map(|item| (item.text.as_str(), item.owner.as_deref(), item.done)),
    )
}

pub fn merge_action_items_preserving_completion(
    existing: &[crate::db::ActionItem],
    incoming: Vec<ExtractedActionItem>,
    enhanced_notes: &str,
) -> (Vec<ExtractedActionItem>, String) {
    let merged: Vec<ExtractedActionItem> = incoming
        .into_iter()
        .map(|mut item| {
            if let Some(ex) = find_matching_existing_action_item(
                existing,
                Some(item.id.as_str()),
                &item.text,
                item.owner.as_deref(),
            ) {
                item.done = ex.done;
            }
            item
        })
        .collect();

    let synced_notes = sync_markdown_checklist_states(
        enhanced_notes,
        merged
            .iter()
            .map(|item| (item.text.as_str(), item.owner.as_deref(), item.done)),
    )
    .unwrap_or_else(|| enhanced_notes.to_string());
    (merged, synced_notes)
}

// ---------------------------------------------------------------------------
// Local Deterministic Extractor
// ---------------------------------------------------------------------------

pub fn extract_local_action_items(
    user_notes: &str,
    lines: &[MeetingTranscriptLine],
    attendees: &[String],
) -> Vec<ExtractedActionItem> {
    let all_speakers: Vec<String> = {
        let mut seen = HashSet::new();
        let mut out = Vec::new();
        for l in lines {
            if seen.insert(l.speaker_label.to_ascii_lowercase()) {
                out.push(l.speaker_label.clone());
            }
        }
        out
    };

    let mut human_candidates: Vec<CandidateItem> = Vec::new();
    let mut order = 0_usize;

    for raw_line in user_notes.lines() {
        let trimmed = raw_line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let (is_explicit_box, is_done, mut cleaned) = strip_human_list_prefix(trimmed);
        let mut has_explicit_label = false;
        let lower_clean = cleaned.to_ascii_lowercase();
        for prefix in [
            "action item:",
            "action:",
            "to-do:",
            "todo:",
            "next step:",
            "follow-up:",
            "follow up:",
        ] {
            if lower_clean.starts_with(prefix) {
                has_explicit_label = true;
                cleaned = cleaned[prefix.len()..].trim().to_string();
                break;
            }
        }
        let word_count = cleaned.split_whitespace().count();
        let min_words = if is_explicit_box || has_explicit_label {
            2
        } else {
            3
        };
        if word_count < min_words || is_placeholder_action_text(&cleaned) {
            continue;
        }
        let tokens = tokenize_words(&cleaned);
        let starts_imp = starts_with_action_verb(&tokens);
        let score = score_sentence(&cleaned, 0, lines.len().max(1), attendees, None, &all_speakers);
        if !(is_explicit_box || has_explicit_label || starts_imp || score >= 3.0) {
            continue;
        }
        let owner = infer_owner(&cleaned, None, attendees, &all_speakers);
        let due = extract_due_date(&cleaned);
        human_candidates.push(CandidateItem {
            item: ExtractedActionItem {
                id: uuid::Uuid::new_v4().to_string(),
                text: cleaned,
                owner,
                due,
                done: is_done,
                seconds: None,
            },
            score: 10.0,
            order_index: order,
        });
        order += 1;
    }

    let mut transcript_candidates: Vec<CandidateItem> = Vec::new();
    for (line_idx, line) in lines.iter().enumerate() {
        for raw_sentence in split_sentences_simple(&line.text) {
            let sentence = strip_leading_fillers(&raw_sentence);
            let score = score_sentence(
                &sentence,
                line_idx,
                lines.len(),
                attendees,
                Some(&line.speaker_label),
                &all_speakers,
            );
            if score < 3.0 {
                continue;
            }
            let owner = infer_owner(&sentence, Some(&line.speaker_label), attendees, &all_speakers);
            let due = extract_due_date(&sentence);
            transcript_candidates.push(CandidateItem {
                item: ExtractedActionItem {
                    id: uuid::Uuid::new_v4().to_string(),
                    text: word_boundary_truncate(&sentence, 140),
                    owner,
                    due,
                    done: false,
                    seconds: Some(line.offset_seconds),
                },
                score,
                order_index: order,
            });
            order += 1;
        }
    }

    let mut selected: Vec<CandidateItem> = Vec::new();
    for cand in human_candidates {
        if !is_dup_candidate(&cand.item, &selected) {
            selected.push(cand);
        }
    }
    let mut deduped_transcript: Vec<CandidateItem> = Vec::new();
    for cand in transcript_candidates {
        if is_dup_candidate(&cand.item, &selected) {
            continue;
        }
        if let Some(idx) = find_dup_candidate_index(&cand.item, &deduped_transcript) {
            deduped_transcript[idx].score = deduped_transcript[idx].score.max(cand.score);
            if deduped_transcript[idx].item.owner.is_none() {
                deduped_transcript[idx].item.owner = cand.item.owner;
            }
            if deduped_transcript[idx].item.due.is_none() {
                deduped_transcript[idx].item.due = cand.item.due;
            }
        } else {
            deduped_transcript.push(cand);
        }
    }
    deduped_transcript.sort_by(|a, b| {
        b.score
            .partial_cmp(&a.score)
            .unwrap_or(std::cmp::Ordering::Equal)
            .then_with(|| a.order_index.cmp(&b.order_index))
    });
    let remaining_slots = 10_usize.saturating_sub(selected.len());
    let mut selected_transcript: Vec<CandidateItem> =
        deduped_transcript.into_iter().take(remaining_slots).collect();
    selected_transcript.sort_by_key(|c| c.order_index);
    selected.extend(selected_transcript);
    selected.into_iter().take(10).map(|c| c.item).collect()
}

fn find_dup_candidate_index(cand: &ExtractedActionItem, existing: &[CandidateItem]) -> Option<usize> {
    let cand_norm = normalized_comparison_stem(&cand.text);
    if cand_norm.is_empty() {
        return None;
    }
    let cand_tokens = content_token_set(&cand.text);
    existing.iter().position(|entry| {
        if !same_or_unspecified_owner(entry.item.owner.as_deref(), cand.owner.as_deref()) {
            return false;
        }
        if normalized_comparison_stem(&entry.item.text) == cand_norm {
            return true;
        }
        let ex_tokens = content_token_set(&entry.item.text);
        jaccard_similarity(&cand_tokens, &ex_tokens) >= 0.65
    })
}

fn is_dup_candidate(cand: &ExtractedActionItem, existing: &[CandidateItem]) -> bool {
    normalized_comparison_stem(&cand.text).is_empty()
        || find_dup_candidate_index(cand, existing).is_some()
}

fn score_sentence(
    sentence: &str,
    line_idx: usize,
    total_lines: usize,
    attendees: &[String],
    default_speaker: Option<&str>,
    all_speakers: &[String],
) -> f64 {
    let trimmed = sentence.trim();
    if trimmed.split_whitespace().count() < 4 {
        return 0.0;
    }
    let lower = trimmed.to_ascii_lowercase();
    let tokens = tokenize_words(trimmed);
    let refs: Vec<&str> = tokens.iter().map(String::as_str).collect();

    if is_disqualified_sentence(&lower, &refs) {
        return 0.0;
    }

    let has_tier1 = contains_phrase(&refs, &["action", "item"])
        || contains_phrase(&refs, &["next", "step"])
        || contains_word(&refs, "todo")
        || has_word_bounded_str(&lower, "to-do")
        || contains_phrase(&refs, &["follow", "up", "with"])
        || contains_phrase(&refs, &["follow", "up", "on"])
        || contains_phrase(&refs, &["take", "ownership", "of"])
        || contains_phrase(&refs, &["take", "the", "lead", "on"]);

    let is_question = trimmed.ends_with('?');
    let is_actionable_request = contains_phrase(&refs, &["can", "you"])
        || contains_phrase(&refs, &["could", "you"])
        || contains_phrase(&refs, &["would", "you"])
        || contains_phrase(&refs, &["will", "you"])
        || contains_word(&refs, "mind");
    let has_action_verb = contains_action_verb(&refs);

    if is_question && !(is_actionable_request && has_action_verb) && !has_tier1 {
        return 0.0;
    }

    let mut score = 0.0;
    if has_tier1 {
        score += 4.0;
    }

    let has_commitment_lead = contains_phrase(&refs, &["i", "will"])
        || contains_word(&refs, "i'll")
        || contains_phrase(&refs, &["i", "can"])
        || contains_phrase(&refs, &["i'm", "going", "to"])
        || contains_phrase(&refs, &["i", "am", "going", "to"])
        || contains_phrase(&refs, &["let", "me"])
        || contains_phrase(&refs, &["i", "need", "to"])
        || contains_phrase(&refs, &["we", "will"])
        || contains_word(&refs, "we'll")
        || contains_phrase(&refs, &["we", "need", "to"])
        || contains_phrase(&refs, &["we're", "going", "to"])
        || contains_phrase(&refs, &["we", "are", "going", "to"])
        || contains_phrase(&refs, &["we", "should"])
        || contains_phrase(&refs, &["we", "must"])
        || contains_word(&refs, "let's")
        || contains_phrase(&refs, &["make", "sure", "to"])
        || contains_phrase(&refs, &["make", "sure", "we"])
        || contains_word(&refs, "please")
        || contains_phrase(&refs, &["can", "you"])
        || contains_phrase(&refs, &["could", "you"])
        || contains_phrase(&refs, &["would", "you"])
        || contains_phrase(&refs, &["will", "you"])
        || contains_phrase(&refs, &["need", "to"])
        || contains_phrase(&refs, &["needs", "to"])
        || contains_phrase(&refs, &["has", "to"])
        || contains_phrase(&refs, &["have", "to"])
        || has_named_attendee_commitment(&refs, attendees, all_speakers);

    if has_commitment_lead && has_action_verb {
        score += 3.0;
    }

    if score < 3.0 {
        return 0.0;
    }
    if extract_due_date(trimmed).is_some() {
        score += 1.5;
    }
    if infer_owner(trimmed, default_speaker, attendees, all_speakers).is_some() {
        score += 1.0;
    }
    if total_lines >= 6 && (line_idx * 4) >= (total_lines * 3) {
        score += 0.5;
    }
    score
}

fn is_disqualified_sentence(lower: &str, refs: &[&str]) -> bool {
    let neg_need_to = (0..refs.len().saturating_sub(2)).any(|i| {
        matches!(
            refs[i],
            "don't" | "do" | "doesn't" | "does" | "didn't" | "did" | "won't" | "will" | "no"
        ) && ((refs[i + 1] == "need" && refs[i + 2] == "to")
            || (i + 3 < refs.len()
                && refs[i + 1] == "not"
                && refs[i + 2] == "need"
                && refs[i + 3] == "to"))
    });
    if neg_need_to
        || contains_word(refs, "shouldn't")
        || contains_phrase(refs, &["should", "not"])
        || contains_word(refs, "mustn't")
        || contains_phrase(refs, &["must", "not"])
        || contains_phrase(refs, &["don't", "have", "to"])
        || contains_phrase(refs, &["doesn't", "have", "to"])
        || contains_phrase(refs, &["not", "going", "to"])
        || contains_phrase(refs, &["never", "going", "to"])
        || contains_phrase(refs, &["didn't", "send"])
        || contains_phrase(refs, &["won't", "send"])
    {
        return true;
    }

    // Past / speculative modals
    let past_modal = (0..refs.len().saturating_sub(1)).any(|i| {
        matches!(refs[i], "should" | "would" | "could" | "must")
            && matches!(refs[i + 1], "have" | "'ve")
    });
    let speculative_should = (0..refs.len().saturating_sub(1)).any(|i| {
        refs[i] == "should"
            && ((refs[i + 1] == "be"
                && refs.get(i + 2).copied().is_some_and(|w| {
                    matches!(
                        w,
                        "fine" | "good" | "ok" | "okay" | "ready" | "easy" | "simple" | "fast"
                            | "enough" | "clear" | "helpful" | "able"
                    )
                }))
                || matches!(refs[i + 1], "work" | "help"))
    });
    let already_done = (0..refs.len().saturating_sub(1)).any(|i| {
        refs[i] == "already"
            && matches!(
                refs[i + 1],
                "sent" | "created" | "updated" | "fixed" | "shared" | "done" | "finished"
                    | "shipped" | "scheduled" | "emailed" | "filed"
            )
    });
    if past_modal
        || speculative_should
        || already_done
        || contains_phrase(refs, &["used", "to"])
    {
        return true;
    }

    // Conversational filler / meeting meta-chatter
    if contains_phrase(refs, &["i'll", "be", "honest"])
        || contains_phrase(refs, &["i'll", "say"])
        || contains_phrase(refs, &["i'll", "see"])
        || contains_phrase(refs, &["i'll", "think", "about"])
        || contains_phrase(refs, &["i'll", "let", "you", "know"])
        || contains_phrase(refs, &["i'll", "be", "right", "back"])
        || contains_phrase(refs, &["i'll", "share", "my", "screen"])
        || contains_phrase(refs, &["i'll", "mute"])
        || contains_phrase(refs, &["i'll", "unmute"])
        || contains_phrase(refs, &["i'll", "drop", "off"])
        || contains_phrase(refs, &["i'll", "hop", "off"])
        || contains_phrase(refs, &["we'll", "see"])
        || contains_phrase(refs, &["we'll", "talk"])
        || contains_phrase(refs, &["we'll", "catch", "up"])
        || contains_phrase(refs, &["nothing", "to", "do"])
        || contains_phrase(refs, &["what", "to", "do"])
        || contains_phrase(refs, &["how", "to", "do"])
        || contains_phrase(refs, &["hard", "to", "do"])
        || contains_phrase(refs, &["easy", "to", "do"])
        || contains_phrase(refs, &["let", "me", "share", "my", "screen"])
        || contains_phrase(refs, &["let", "me", "pull", "up"])
        || contains_phrase(refs, &["let", "me", "check", "my", "screen"])
        || contains_phrase(refs, &["let", "me", "know"])
        || contains_phrase(refs, &["can", "you", "hear"])
        || contains_phrase(refs, &["could", "you", "hear"])
        || contains_phrase(refs, &["can", "you", "see", "my", "screen"])
        || contains_phrase(refs, &["could", "you", "see", "my", "screen"])
        || contains_phrase(refs, &["can", "you", "repeat"])
        || contains_phrase(refs, &["could", "you", "repeat"])
        || contains_phrase(refs, &["can", "you", "mute"])
        || contains_phrase(refs, &["could", "you", "mute"])
        || contains_phrase(refs, &["can", "you", "unmute"])
        || contains_phrase(refs, &["could", "you", "unmute"])
        || contains_phrase(refs, &["can", "you", "believe"])
        || contains_phrase(refs, &["could", "you", "believe"])
        || contains_phrase(refs, &["nice", "to", "meet"])
        || contains_phrase(refs, &["good", "to", "see"])
        || contains_phrase(refs, &["hold", "on"])
        || contains_phrase(refs, &["one", "second"])
        || contains_phrase(refs, &["give", "me", "a", "second"])
    {
        return true;
    }

    let is_hypothetical = refs.starts_with(&["if", "we"])
        || refs.starts_with(&["if", "you"])
        || refs.starts_with(&["if", "they"])
        || refs.starts_with(&["if", "someone"])
        || refs.first().copied().is_some_and(|w| {
            matches!(w, "suppose" | "imagine" | "hypothetically")
        })
        || refs.starts_with(&["in", "theory"]);
    let has_explicit = contains_phrase(refs, &["action", "item"])
        || contains_phrase(refs, &["next", "step"])
        || contains_word(refs, "todo")
        || has_word_bounded_str(lower, "to-do");
    is_hypothetical && !has_explicit
}

fn has_named_attendee_commitment(
    refs: &[&str],
    attendees: &[String],
    all_speakers: &[String],
) -> bool {
    for (full, tok) in participant_match_pairs(attendees, all_speakers) {
        let _ = full;
        let parts: Vec<&str> = tok.split_whitespace().collect();
        if parts.is_empty() {
            continue;
        }
        for i in 0..refs.len() {
            if refs[i..].starts_with(&parts) {
                let after = i + parts.len();
                if after < refs.len()
                    && matches!(
                        refs[after],
                        "will" | "can" | "needs" | "has" | "should" | "to" | "owns"
                    )
                {
                    return true;
                }
                if after + 1 < refs.len() && refs[after] == "is" && refs[after + 1] == "going" {
                    return true;
                }
            }
        }
    }
    false
}

fn infer_owner(
    sentence: &str,
    default_speaker: Option<&str>,
    attendees: &[String],
    all_speakers: &[String],
) -> Option<String> {
    let tokens = tokenize_words(sentence);
    let refs: Vec<&str> = tokens.iter().map(String::as_str).collect();

    // 1. First-person speaker ownership takes precedence over recipients ("I will send the deck to Sara").
    if contains_phrase(&refs, &["i", "will"])
        || contains_word(&refs, "i'll")
        || contains_phrase(&refs, &["i'm", "going", "to"])
        || contains_phrase(&refs, &["i", "am", "going", "to"])
        || contains_phrase(&refs, &["i", "can"])
        || contains_phrase(&refs, &["let", "me"])
        || contains_phrase(&refs, &["i", "need", "to"])
    {
        return default_speaker.map(String::from);
    }

    // 2. Direct request ("Alex, can you..." / "Can you send...") assigns addressed person, NEVER asker.
    if contains_phrase(&refs, &["can", "you"])
        || contains_phrase(&refs, &["could", "you"])
        || contains_phrase(&refs, &["would", "you"])
        || contains_phrase(&refs, &["will", "you"])
        || contains_word(&refs, "please")
    {
        if let Some(addressed) = find_addressed_participant(&refs, attendees, all_speakers) {
            return Some(addressed);
        }
        let others = distinct_non_self_participants(default_speaker, attendees, all_speakers);
        if others.len() == 1 {
            return Some(others[0].clone());
        }
        return None;
    }

    // 3. Explicit assignee subject ("Alex will...", "Assigned to Alex") excluding recipients ("to Sara").
    if let Some(assignee) = find_subject_assignee(sentence, &refs, attendees, all_speakers) {
        return Some(assignee);
    }

    // 4. Collective commitment ("We'll...", "Let's...") has no single owner.
    if contains_phrase(&refs, &["we", "will"])
        || contains_word(&refs, "we'll")
        || contains_phrase(&refs, &["we", "need", "to"])
        || contains_phrase(&refs, &["we're", "going", "to"])
        || contains_phrase(&refs, &["we", "are", "going", "to"])
        || contains_phrase(&refs, &["we", "should"])
        || contains_phrase(&refs, &["we", "must"])
        || contains_word(&refs, "let's")
    {
        return None;
    }

    None
}

fn find_addressed_participant(
    refs: &[&str],
    attendees: &[String],
    all_speakers: &[String],
) -> Option<String> {
    for (full, tok) in participant_match_pairs(attendees, all_speakers) {
        let parts: Vec<&str> = tok.split_whitespace().collect();
        if parts.is_empty() {
            continue;
        }
        if refs.starts_with(&parts) || refs.ends_with(&parts) {
            return Some(full);
        }
    }
    None
}

fn find_subject_assignee(
    sentence: &str,
    refs: &[&str],
    attendees: &[String],
    all_speakers: &[String],
) -> Option<String> {
    let lower = sentence.to_ascii_lowercase();
    for (full, tok) in participant_match_pairs(attendees, all_speakers) {
        let parts: Vec<&str> = tok.split_whitespace().collect();
        if parts.is_empty() {
            continue;
        }
        if lower.starts_with(&format!("{tok}:")) {
            return Some(full);
        }
        for i in 0..refs.len() {
            if refs[i..].starts_with(&parts) {
                let preceded_by_recipient =
                    i > 0 && RECIPIENT_PREPOSITIONS.contains(&refs[i - 1]);
                let after = i + parts.len();
                let subject_verb = after < refs.len()
                    && matches!(
                        refs[after],
                        "will" | "can" | "needs" | "has" | "should" | "owns" | "to"
                    );
                let is_going = after + 1 < refs.len()
                    && refs[after] == "is"
                    && refs[after + 1] == "going";
                if !preceded_by_recipient && (subject_verb || is_going) {
                    return Some(full);
                }
                if (i >= 2 && refs[i - 2..i] == ["assigned", "to"])
                    || (i >= 2 && refs[i - 2..i] == ["assign", "to"])
                    || (i >= 1 && refs[i - 1] == "owner")
                {
                    return Some(full);
                }
            }
        }
    }
    None
}

fn distinct_non_self_participants(
    default_speaker: Option<&str>,
    attendees: &[String],
    all_speakers: &[String],
) -> Vec<String> {
    let spk_lower = default_speaker
        .map(str::trim)
        .unwrap_or("")
        .to_ascii_lowercase();
    let mut seen = HashSet::new();
    let mut out = Vec::new();
    for raw in attendees.iter().chain(all_speakers.iter()) {
        let trimmed = raw.trim();
        let lower = trimmed.to_ascii_lowercase();
        if trimmed.is_empty() || lower == spk_lower {
            continue;
        }
        if seen.insert(lower) {
            out.push(trimmed.to_string());
        }
    }
    out
}

fn participant_match_pairs(
    attendees: &[String],
    all_speakers: &[String],
) -> Vec<(String, String)> {
    let mut seen = HashSet::new();
    let mut pairs = Vec::new();
    for raw in attendees.iter().chain(all_speakers.iter()) {
        let trimmed = raw.trim();
        let lower = trimmed.to_ascii_lowercase();
        if trimmed.is_empty() || is_generic_speaker_label(&lower) || lower == "you" {
            continue;
        }
        if seen.insert(lower.clone()) {
            pairs.push((trimmed.to_string(), lower.clone()));
            if let Some(first) = trimmed.split_whitespace().next() {
                if first.chars().count() >= 2 {
                    let fl = first.to_ascii_lowercase();
                    if fl != lower {
                        pairs.push((trimmed.to_string(), fl));
                    }
                }
            }
        }
    }
    pairs
}

// ---------------------------------------------------------------------------
// Low-level Parsing & Token Helpers
// ---------------------------------------------------------------------------

fn is_heading_line(trimmed: &str) -> bool {
    let hashes = trimmed.chars().take_while(|c| *c == '#').count();
    (1..=6).contains(&hashes)
        && trimmed[hashes..]
            .chars()
            .next()
            .is_some_and(|c| c.is_whitespace())
}

fn parse_explicit_checkbox(trimmed: &str) -> Option<(bool, &str)> {
    let after_marker = trimmed
        .strip_prefix("- ")
        .or_else(|| trimmed.strip_prefix("* "))
        .or_else(|| trimmed.strip_prefix("+ "))?;
    let trimmed_box = after_marker.trim_start();
    if let Some(rest) = trimmed_box.strip_prefix("[ ]") {
        let body = rest.trim();
        return (!body.is_empty()).then_some((false, body));
    }
    if let Some(rest) = trimmed_box
        .strip_prefix("[x]")
        .or_else(|| trimmed_box.strip_prefix("[X]"))
    {
        let body = rest.trim();
        return (!body.is_empty()).then_some((true, body));
    }
    None
}

fn parse_plain_bullet(trimmed: &str) -> Option<&str> {
    for prefix in ["- ", "* ", "+ ", "• ", "– "] {
        if let Some(rest) = trimmed.strip_prefix(prefix) {
            let body = rest.trim();
            return (!body.is_empty()).then_some(body);
        }
    }
    let digits = trimmed.chars().take_while(|c| c.is_ascii_digit()).count();
    if digits > 0 {
        let after = &trimmed[digits..];
        if let Some(rest) = after.strip_prefix(". ").or_else(|| after.strip_prefix(") ")) {
            let body = rest.trim();
            return (!body.is_empty()).then_some(body);
        }
    }
    None
}

fn strip_human_list_prefix(trimmed: &str) -> (bool, bool, String) {
    if let Some((done, body)) = parse_explicit_checkbox(trimmed) {
        return (true, done, body.to_string());
    }
    if let Some(rest) = trimmed.strip_prefix("[ ]") {
        return (true, false, rest.trim().to_string());
    }
    if let Some(rest) = trimmed
        .strip_prefix("[x]")
        .or_else(|| trimmed.strip_prefix("[X]"))
    {
        return (true, true, rest.trim().to_string());
    }
    if let Some(body) = parse_plain_bullet(trimmed) {
        return (false, false, body.to_string());
    }
    (false, false, trimmed.to_string())
}

fn parse_timestamp_colon(raw: &str) -> Option<f64> {
    let parts: Vec<u64> = raw.split(':').filter_map(|p| p.parse().ok()).collect();
    match parts.as_slice() {
        [m, s] if *s < 60 => Some((m * 60 + s) as f64),
        [h, m, s] if *m < 60 && *s < 60 => Some((h * 3600 + m * 60 + s) as f64),
        _ => None,
    }
}

fn extract_and_strip_timestamps(text: &str, max_ts: Option<f64>) -> (String, Option<f64>) {
    let mut out = String::with_capacity(text.len());
    let mut picked: Option<f64> = None;
    let chars: Vec<char> = text.chars().collect();
    let mut i = 0;
    while i < chars.len() {
        if chars[i] == '[' {
            if let Some(rel_end) = chars[i + 1..].iter().position(|c| *c == ']') {
                let inner: String = chars[i + 1..i + 1 + rel_end].iter().collect();
                if let Some(sec) = parse_timestamp_colon(&inner) {
                    if picked.is_none() && max_ts.map(|m| sec <= m).unwrap_or(true) {
                        picked = Some(sec);
                    }
                    i += rel_end + 2;
                    continue;
                }
            }
        }
        out.push(chars[i]);
        i += 1;
    }

    let mut clean = out.trim().to_string();
    // Also support trailing `(M:SS)` citation style
    if clean.ends_with(')') {
        if let Some(open) = clean.rfind('(') {
            let inner = clean[open + 1..clean.len() - 1].trim();
            if let Some(sec) = parse_timestamp_colon(inner) {
                if picked.is_none() && max_ts.map(|m| sec <= m).unwrap_or(true) {
                    picked = Some(sec);
                }
                clean = clean[..open].trim().to_string();
            }
        }
    }
    (clean, picked)
}

fn peel_trailing_italic_metadata(text: &str) -> (String, Vec<String>) {
    let mut current = text.to_string();
    let mut segments = Vec::new();
    loop {
        let (meta_start, close_len) = if current.ends_with(")*") {
            match current.rfind("*(") {
                Some(idx) => (idx, 2),
                None => break,
            }
        } else if current.ends_with(')') {
            match current.rfind(" *(") {
                Some(idx) => (idx, 1),
                None => break,
            }
        } else {
            break;
        };
        let prefix = current[..meta_start].trim().to_string();
        if prefix.is_empty() {
            break;
        }
        let open_end = meta_start + if close_len == 2 { 2 } else { 3 };
        let close_start = current.len() - close_len;
        if open_end < close_start {
            let inner = &current[open_end..close_start];
            let mut local_segs: Vec<String> = inner
                .split('·')
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
                .collect();
            local_segs.extend(segments);
            segments = local_segs;
        }
        current = prefix;
    }
    (current, segments)
}

fn peel_trailing_kv_metadata(
    text: &str,
    known_names: &HashSet<String>,
) -> (String, Option<String>, Option<String>) {
    let lower = text.to_ascii_lowercase();
    for sep in [" - owner:", " | owner:"] {
        if let Some(idx) = lower.rfind(sep) {
            let body = text[..idx].trim().to_string();
            if body.is_empty() {
                continue;
            }
            let suffix = &text[idx + sep.len()..];
            let suffix_lower = suffix.to_ascii_lowercase();
            let (raw_owner, raw_due) = if let Some(d_idx) = suffix_lower
                .find(" - due:")
                .map(|p| (p, 7))
                .or_else(|| suffix_lower.find(" | due:").map(|p| (p, 7)))
            {
                (suffix[..d_idx.0].trim(), Some(suffix[d_idx.0 + d_idx.1..].trim()))
            } else {
                (suffix.trim(), None)
            };
            let owner = is_plausible_owner_name(raw_owner, known_names)
                .then(|| clean_inline_formatting(raw_owner));
            let due = raw_due.and_then(normalize_due_date);
            return (body, owner, due);
        }
    }
    (text.to_string(), None, None)
}

fn peel_trailing_paren_metadata(
    text: &str,
    known_names: &HashSet<String>,
) -> (String, Option<String>, Option<String>) {
    if !text.ends_with(')') {
        return (text.to_string(), None, None);
    }
    let Some(open_idx) = text.rfind('(') else {
        return (text.to_string(), None, None);
    };
    let prefix = text[..open_idx].trim().to_string();
    if prefix.is_empty() {
        return (text.to_string(), None, None);
    }
    let inner = text[open_idx + 1..text.len() - 1].trim();
    let inner_lower = inner.to_ascii_lowercase();
    let is_tag = inner_lower.starts_with("due ")
        || inner_lower.starts_with("due:")
        || inner_lower.starts_with("by ")
        || inner_lower.starts_with("before ")
        || inner_lower.starts_with("until ")
        || inner_lower.contains("owner:");
    if is_tag {
        let mut owner = None;
        let mut due = None;
        for part in inner.split(['·', ',', ';']) {
            let piece = part.trim();
            let piece_lower = piece.to_ascii_lowercase();
            if let Some(rest) = piece_lower.strip_prefix("owner:") {
                let raw_owner = piece[piece.len() - rest.len()..].trim();
                if is_plausible_owner_name(raw_owner, known_names) {
                    owner = Some(clean_inline_formatting(raw_owner));
                }
            } else if due.is_none() {
                due = normalize_due_or_extract(piece);
            }
        }
        return (prefix, owner, due);
    }
    if is_standalone_due_expression(&inner_lower) {
        if let Some(d) = normalize_due_date(inner) {
            return (prefix, None, Some(d));
        }
    }
    (text.to_string(), None, None)
}

fn peel_leading_owner_prefix(
    text: &str,
    known_names: &HashSet<String>,
) -> (Option<String>, String) {
    if let Some(after_bold) = text.strip_prefix("**") {
        if let Some(end) = after_bold.find("**") {
            let inner = after_bold[..end].trim();
            let after_close = &after_bold[end + 2..];
            // Case 1: `**Owner:** task`
            if let Some(cand) = inner.strip_suffix(':') {
                let rem = after_close.trim();
                if !rem.is_empty() && is_plausible_owner_name(cand, known_names) {
                    return (Some(cand.trim().to_string()), rem.to_string());
                }
            }
            // Case 2: `**Owner** — task` / `**Owner** – task` / `**Owner**: task` / `**Owner** - task`
            let trimmed_after = after_close.trim_start();
            for sep in ["—", "–", ":", "-"] {
                if let Some(rem) = trimmed_after.strip_prefix(sep) {
                    let clean_rem = rem.trim();
                    if !clean_rem.is_empty() && is_plausible_owner_name(inner, known_names) {
                        return (Some(inner.to_string()), clean_rem.to_string());
                    }
                }
            }
        }
    }
    // Case 3: `Owner — task` / `Owner – task`
    for sep in [" — ", " – "] {
        if let Some((left, right)) = text.split_once(sep) {
            let cand = left.trim();
            let rem = right.trim();
            if !rem.is_empty() && cand.chars().count() <= 36 && is_plausible_owner_name(cand, known_names) {
                return (Some(cand.to_string()), rem.to_string());
            }
        }
    }
    // Case 4: `Owner: task`
    if let Some((left, right)) = text.split_once(": ") {
        let cand = left.trim();
        let rem = right.trim();
        if !rem.is_empty() && cand.chars().count() <= 36 && is_plausible_owner_name(cand, known_names) {
            return (Some(cand.to_string()), rem.to_string());
        }
    }
    (None, text.to_string())
}

fn normalize_due_or_extract(segment: &str) -> Option<String> {
    let trimmed = segment.trim();
    let lower = trimmed.to_ascii_lowercase();
    if lower.starts_with("due ")
        || lower.starts_with("due:")
        || lower.starts_with("by ")
        || lower.starts_with("before ")
        || lower.starts_with("until ")
    {
        return normalize_due_date(trimmed);
    }
    if is_standalone_due_expression(&lower) {
        return normalize_due_date(trimmed);
    }
    if trimmed.split_whitespace().count() <= 3 {
        return extract_due_date(trimmed);
    }
    None
}

fn clean_inline_formatting(raw: &str) -> String {
    raw.replace("**", "")
        .replace("__", "")
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
}

fn strip_leading_fillers(sentence: &str) -> String {
    let mut current = sentence.trim().to_string();
    loop {
        let lower = current.to_ascii_lowercase();
        let mut stripped = false;
        for filler in SPOKEN_LEAD_FILLERS {
            if lower.starts_with(filler) && current.len() > filler.len() {
                let next_ch = current[filler.len()..].chars().next();
                if matches!(next_ch, Some(',' | '.')) || next_ch.is_some_and(char::is_whitespace) {
                    current = current[filler.len()..]
                        .trim_start_matches(|c: char| c.is_whitespace() || c == ',' || c == '.')
                        .to_string();
                    stripped = true;
                    break;
                }
            }
        }
        if !stripped {
            break;
        }
    }
    current
}

fn split_sentences_simple(text: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut start = 0_usize;
    let bytes = text.as_bytes();
    for (idx, ch) in text.char_indices() {
        if matches!(ch, '.' | '!' | '?') {
            let next_is_boundary = idx + 1 >= bytes.len() || bytes[idx + 1].is_ascii_whitespace();
            let before = text[start..=idx].trim().to_ascii_lowercase();
            let is_abbrev = before.ends_with("a.m.")
                || before.ends_with("p.m.")
                || before.ends_with("e.g.")
                || before.ends_with("i.e.")
                || before.ends_with("mr.")
                || before.ends_with("ms.")
                || before.ends_with("dr.");
            if next_is_boundary && !is_abbrev {
                let piece = text[start..=idx].trim();
                if !piece.is_empty() {
                    out.push(piece.to_string());
                }
                start = idx + 1;
            }
        }
    }
    if start < text.len() {
        let tail = text[start..].trim();
        if !tail.is_empty() {
            out.push(tail.to_string());
        }
    }
    if out.is_empty() && !text.trim().is_empty() {
        out.push(text.trim().to_string());
    }
    out
}

fn tokenize_words(text: &str) -> Vec<String> {
    text.split(|c: char| !c.is_alphanumeric() && c != '\'')
        .map(|w| w.trim_matches('\'').to_ascii_lowercase())
        .filter(|w| !w.is_empty())
        .collect()
}

fn content_token_set(text: &str) -> HashSet<String> {
    tokenize_words(text)
        .into_iter()
        .filter(|w| w.chars().count() >= 3 && !STOPWORDS.contains(&w.as_str()))
        .collect()
}

fn jaccard_similarity(a: &HashSet<String>, b: &HashSet<String>) -> f64 {
    if a.is_empty() || b.is_empty() {
        return 0.0;
    }
    let inter = a.intersection(b).count();
    let uni = a.union(b).count();
    if uni == 0 {
        0.0
    } else {
        inter as f64 / uni as f64
    }
}

fn contains_word(refs: &[&str], word: &str) -> bool {
    refs.contains(&word)
}

fn contains_phrase(refs: &[&str], phrase: &[&str]) -> bool {
    if phrase.is_empty() || refs.len() < phrase.len() {
        return false;
    }
    refs.windows(phrase.len()).any(|w| w == phrase)
}

fn has_word_bounded_str(lower: &str, needle: &str) -> bool {
    let mut start = 0;
    while let Some(pos) = lower[start..].find(needle) {
        let abs = start + pos;
        let before_ok = abs == 0
            || !lower[..abs]
                .chars()
                .next_back()
                .is_some_and(char::is_alphanumeric);
        let after_idx = abs + needle.len();
        let after_ok = after_idx >= lower.len()
            || !lower[after_idx..]
                .chars()
                .next()
                .is_some_and(char::is_alphanumeric);
        if before_ok && after_ok {
            return true;
        }
        start = abs + needle.len();
    }
    false
}

fn starts_with_action_verb(tokens: &[String]) -> bool {
    let Some(first) = tokens.first() else {
        return false;
    };
    if ACTION_VERBS_SINGLE.contains(&first.as_str()) {
        return true;
    }
    let refs: Vec<&str> = tokens.iter().map(String::as_str).collect();
    ACTION_VERBS_MULTI.iter().any(|p| refs.starts_with(p))
}

fn contains_action_verb(refs: &[&str]) -> bool {
    if ACTION_VERBS_MULTI.iter().any(|p| contains_phrase(refs, p)) {
        return true;
    }
    refs.iter().any(|w| {
        ACTION_VERBS_SINGLE.iter().any(|verb| {
            *w == *verb
                || (*w == format!("{verb}s"))
                || (*w == format!("{verb}ed"))
                || (*w == format!("{verb}ing"))
        })
    })
}

fn normalized_comparison_stem(text: &str) -> String {
    text.split_whitespace()
        .collect::<Vec<_>>()
        .join(" ")
        .to_ascii_lowercase()
}

pub fn format_action_item_bullet(item: &ExtractedActionItem) -> String {
    let box_str = if item.done { "[x]" } else { "[ ]" };
    let mut line = format!("- {box_str} ");
    if let Some(ref owner) = item.owner {
        let clean = owner.trim();
        if !clean.is_empty() {
            line.push_str(&format!("**{clean}** — "));
        }
    }
    line.push_str(item.text.trim());
    if let Some(ref due) = item.due {
        let clean = due.trim();
        if !clean.is_empty() {
            line.push_str(&format!(" (due {clean})"));
        }
    }
    if let Some(sec) = item.seconds {
        line.push_str(&format!(" [{}]", format_citation(sec)));
    }
    line
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn exact_id_match_beats_earlier_text_match_and_syncs_bidirectional_checkboxes() {
        let existing = vec![
            crate::db::ActionItem {
                id: Some("earlier-text".to_string()),
                text: "Send proposal".to_string(),
                owner: Some("Alice".to_string()),
                due: None,
                done: true,
                seconds: None,
            },
            crate::db::ActionItem {
                id: Some("target-id".to_string()),
                text: "Follow up on contract".to_string(),
                owner: Some("Bob".to_string()),
                due: None,
                done: false,
                seconds: None,
            },
        ];

        // Exact ID `target-id` appears AFTER `earlier-text` which shares incoming text `"Send proposal"`;
        // exact ID must still win over the earlier text-only candidate.
        let matched = find_matching_existing_action_item(
            &existing,
            Some("target-id"),
            "Send proposal",
            Some("Alice"),
        )
        .unwrap();
        assert_eq!(matched.id.as_deref(), Some("target-id"));
        assert!(!matched.done);

        let mut incoming_records = vec![
            crate::db::ActionItem {
                id: Some("target-id".to_string()),
                text: "Send proposal".to_string(),
                owner: Some("Alice".to_string()),
                due: None,
                done: true,
                seconds: None,
            },
            crate::db::ActionItem {
                id: Some("earlier-text".to_string()),
                text: "Review budget".to_string(),
                owner: Some("Carol".to_string()),
                due: None,
                done: false,
                seconds: None,
            },
        ];
        let generated_md = "- [x] Send proposal *(Alice)*\n- [ ] Review budget *(Carol)*";
        let synced_record_md = preserve_action_item_completions_on_records(
            &existing,
            &mut incoming_records,
            Some(generated_md),
        )
        .unwrap();
        assert!(!incoming_records[0].done);
        assert!(incoming_records[1].done);
        assert!(synced_record_md.contains("- [ ] Send proposal *(Alice)*"));
        assert!(synced_record_md.contains("- [x] Review budget *(Carol)*"));

        let extracted = vec![
            ExtractedActionItem {
                id: "target-id".to_string(),
                text: "Send proposal".to_string(),
                owner: Some("Alice".to_string()),
                due: None,
                done: true,
                seconds: None,
            },
            ExtractedActionItem {
                id: "earlier-text".to_string(),
                text: "Review budget".to_string(),
                owner: Some("Carol".to_string()),
                due: None,
                done: false,
                seconds: None,
            },
        ];
        let (merged_extracted, synced_extracted_md) =
            merge_action_items_preserving_completion(&existing, extracted, generated_md);
        assert!(!merged_extracted[0].done);
        assert!(merged_extracted[1].done);
        assert!(synced_extracted_md.contains("- [ ] Send proposal *(Alice)*"));
        assert!(synced_extracted_md.contains("- [x] Review budget *(Carol)*"));
    }

    #[test]
    fn owner_aware_index_matching_distinguishes_duplicate_text_after_id_replacement() {
        let items = vec![
            crate::db::ActionItem {
                id: Some("old-alice".to_string()),
                text: "Send proposal".to_string(),
                owner: Some("Alice".to_string()),
                due: None,
                done: false,
                seconds: None,
            },
            crate::db::ActionItem {
                id: Some("old-bob".to_string()),
                text: "Send proposal".to_string(),
                owner: Some("Bob".to_string()),
                due: None,
                done: false,
                seconds: None,
            },
        ];

        assert_eq!(
            find_matching_action_item_index(&items, Some("new-bob"), "Send proposal", Some("Bob")),
            Some(1)
        );
        assert_eq!(
            find_matching_action_item_index(&items, Some("new-carol"), "Send proposal", Some("Carol")),
            None
        );

        let with_unowned = vec![
            crate::db::ActionItem {
                id: Some("old-alice".to_string()),
                text: "Send proposal".to_string(),
                owner: Some("Alice".to_string()),
                due: None,
                done: false,
                seconds: None,
            },
            crate::db::ActionItem {
                id: Some("old-unowned".to_string()),
                text: "Send proposal".to_string(),
                owner: None,
                due: None,
                done: false,
                seconds: None,
            },
        ];
        assert_eq!(
            find_matching_action_item_index(
                &with_unowned,
                Some("new-carol"),
                "Send proposal",
                Some("Carol"),
            ),
            Some(1)
        );
    }
}
