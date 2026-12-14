use crate::meetings::action_items::{extract_local_action_items, format_action_item_bullet};
use crate::meetings::templates::{MeetingTemplate, SectionKind};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum MeetingSummaryStyle {
    DetailedNotes,
    BriefBullets,
    ExecutiveSummary,
}

impl MeetingSummaryStyle {
    pub fn from_wire(raw: &str) -> Self {
        match raw {
            "briefBullets" => Self::BriefBullets,
            "executiveSummary" => Self::ExecutiveSummary,
            _ => Self::DetailedNotes,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MeetingTranscriptLine {
    pub speaker_label: String,
    pub text: String,
    pub offset_seconds: f64,
}

impl PartialOrd for MeetingTranscriptLine {
    fn partial_cmp(&self, other: &Self) -> Option<std::cmp::Ordering> {
        self.offset_seconds.partial_cmp(&other.offset_seconds)
    }
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct ExtractedActionItem {
    pub id: String,
    pub text: String,
    pub owner: Option<String>,
    pub due: Option<String>,
    pub done: bool,
    pub seconds: Option<f64>,
}

#[derive(Debug, Clone)]
pub struct SynthesizedNotes {
    pub summary: String,
    pub enhanced_notes: String,
    pub action_items: Vec<ExtractedActionItem>,
    pub engine_name: Option<String>,
}

pub fn format_citation(offset_seconds: f64) -> String {
    let total = offset_seconds.max(0.0).round() as u64;
    let mins = total / 60;
    let secs = total % 60;
    format!("{mins}:{secs:02}")
}

/// Parses markdown transcript blocks `"**Speaker** (m:ss)\nUtterance"` (matching Swift format).
pub fn parse_transcript_markdown(
    markdown: &str,
    aliases: &HashMap<String, String>,
) -> Vec<MeetingTranscriptLine> {
    let mut results = Vec::new();
    let mut current_speaker = String::from("Speaker");
    let mut current_offset = 0.0;
    let mut has_header = false;
    let mut body_lines: Vec<String> = Vec::new();

    let flush = |has_hdr: bool,
                 spk: &str,
                 off: f64,
                 body: &mut Vec<String>,
                 out: &mut Vec<MeetingTranscriptLine>| {
        let joined = body.join(" ").trim().to_string();
        if has_hdr && !joined.is_empty() {
            let resolved = aliases.get(spk).cloned().unwrap_or_else(|| spk.to_string());
            out.push(MeetingTranscriptLine {
                speaker_label: resolved,
                text: joined,
                offset_seconds: off,
            });
        }
        body.clear();
    };

    for raw in markdown.lines() {
        let line = raw.trim();
        if line.is_empty() {
            if has_header && !body_lines.is_empty() {
                flush(
                    has_header,
                    &current_speaker,
                    current_offset,
                    &mut body_lines,
                    &mut results,
                );
                has_header = false;
            }
            continue;
        }
        if let Some((spk, off)) = parse_header(line) {
            flush(
                has_header,
                &current_speaker,
                current_offset,
                &mut body_lines,
                &mut results,
            );
            current_speaker = spk;
            current_offset = off;
            has_header = true;
        } else if has_header {
            body_lines.push(line.to_string());
        } else if let Some((spk, text)) = line.split_once(": ") {
            if !spk.trim().is_empty() && !text.trim().is_empty() {
                let resolved = aliases
                    .get(spk.trim())
                    .cloned()
                    .unwrap_or_else(|| spk.trim().to_string());
                results.push(MeetingTranscriptLine {
                    speaker_label: resolved,
                    text: text.trim().to_string(),
                    offset_seconds: 0.0,
                });
            }
        }
    }
    flush(
        has_header,
        &current_speaker,
        current_offset,
        &mut body_lines,
        &mut results,
    );
    results
}

fn parse_header(line: &str) -> Option<(String, f64)> {
    let rest = line.strip_prefix("**")?;
    let end_bold = rest.find("**")?;
    let speaker = rest[..end_bold].trim();
    let after = &rest[end_bold + 2..];
    let open = after.find('(')?;
    let close = after[open + 1..].find(')')?;
    let ts = after[open + 1..open + 1 + close].trim();
    let secs = parse_timestamp_secs(ts)?;
    if speaker.is_empty() {
        return None;
    }
    Some((speaker.to_string(), secs))
}

fn parse_timestamp_secs(ts: &str) -> Option<f64> {
    let parts: Vec<u64> = ts.split(':').filter_map(|p| p.parse().ok()).collect();
    match parts.as_slice() {
        [m, s] => Some((m * 60 + s) as f64),
        [h, m, s] => Some((h * 3600 + m * 60 + s) as f64),
        _ => None,
    }
}

pub enum LocalMeetingNoteSynthesizer {}

impl LocalMeetingNoteSynthesizer {
    pub fn synthesize(
        title: &str,
        lines: &[MeetingTranscriptLine],
        user_notes: &str,
        template: &MeetingTemplate,
        style: MeetingSummaryStyle,
    ) -> SynthesizedNotes {
        Self::synthesize_with_screens(title, lines, user_notes, template, style, &[])
    }

    pub fn synthesize_with_screens(
        title: &str,
        lines: &[MeetingTranscriptLine],
        user_notes: &str,
        template: &MeetingTemplate,
        style: MeetingSummaryStyle,
        screen_scenes: &[crate::meetings::screen_context::MeetingScreenScene],
    ) -> SynthesizedNotes {
        let mut decisions = Vec::new();
        let mut blockers = Vec::new();
        let mut questions = Vec::new();
        let mut key_points = Vec::new();

        for l in lines {
            let lower = l.text.to_ascii_lowercase();
            let cited = format!("[{}] **{}**: {}", format_citation(l.offset_seconds), l.speaker_label, l.text);

            if lower.contains("decid") || lower.contains("agreed") || lower.contains("approved") || lower.contains("let's go with") {
                decisions.push(cited.clone());
            }
            if lower.contains("blocker") || lower.contains("blocked") || lower.contains("risk") || lower.contains("issue") {
                blockers.push(cited.clone());
            }
            if l.text.trim_end().ends_with('?') || lower.starts_with("open question") {
                questions.push(cited.clone());
            }
            if key_points.len() < 8 {
                key_points.push(cited);
            }
        }

        let max_items = match style {
            MeetingSummaryStyle::BriefBullets => 3,
            MeetingSummaryStyle::ExecutiveSummary => 4,
            MeetingSummaryStyle::DetailedNotes => 8,
        };
        let mut action_items = extract_local_action_items(user_notes, lines, &[]);
        action_items.truncate(max_items.max(8));

        let summary = if !user_notes.trim().is_empty() {
            format!(
                "{} ({} utterances transcribed). {}",
                title,
                lines.len(),
                user_notes.lines().next().unwrap_or("")
            )
        } else if let Some(first) = lines.first() {
            format!("{}: {}", title, first.text)
        } else if !screen_scenes.is_empty() {
            let count = screen_scenes.len();
            format!(
                "{title}: {count} shared screen{} captured.",
                if count == 1 { "" } else { "s" }
            )
        } else {
            format!("{title}: No speech captured.")
        };

        let mut sections_md = Vec::new();
        for spec in &template.sections {
            let mut body = Vec::new();
            match spec.kind {
                SectionKind::Overview => {
                    body.push(format!("- {summary}"));
                    if !user_notes.trim().is_empty() {
                        body.push(format!("- **Your Notes**: {}", user_notes.trim().replace('\n', " ")));
                    }
                }
                SectionKind::Topics | SectionKind::KeyPoints | SectionKind::Custom => {
                    for p in key_points.iter().take(max_items) {
                        body.push(format!("- {p}"));
                    }
                }
                SectionKind::Decisions => {
                    for d in decisions.iter().take(max_items) {
                        body.push(format!("- {d}"));
                    }
                }
                SectionKind::Blockers => {
                    for b in blockers.iter().take(max_items) {
                        body.push(format!("- {b}"));
                    }
                }
                SectionKind::Questions => {
                    for q in questions.iter().take(max_items) {
                        body.push(format!("- {q}"));
                    }
                }
                SectionKind::ActionItems => {
                    if action_items.is_empty() {
                        body.push("*No action items.*".to_string());
                    } else {
                        for a in &action_items {
                            body.push(format_action_item_bullet(a));
                        }
                    }
                }
            }
            if body.is_empty() {
                body.push("- None captured.".to_string());
            }
            sections_md.push(format!("## {}\n{}", spec.title, body.join("\n")));
        }

        if !screen_scenes.is_empty() {
            let screen_bullets: Vec<String> = screen_scenes
                .iter()
                .take(max_items.max(6))
                .map(format_screen_scene_bullet)
                .collect();
            sections_md.push(format!("## Shared Screens\n{}", screen_bullets.join("\n")));
        }

        SynthesizedNotes {
            summary,
            enhanced_notes: sections_md.join("\n\n"),
            action_items,
            engine_name: Some("Built-in Local Engine".to_string()),
        }
    }
}

fn format_screen_scene_bullet(
    scene: &crate::meetings::screen_context::MeetingScreenScene,
) -> String {
    let ts = format_citation(scene.started_at_seconds);
    let who = scene
        .presenter
        .as_deref()
        .filter(|p| !p.trim().is_empty())
        .map(|p| format!(" · {p}"))
        .unwrap_or_default();
    let detail = scene
        .visual_summary
        .as_deref()
        .filter(|s| !s.trim().is_empty())
        .map(|s| s.trim().to_string())
        .or_else(|| scene.key_points.first().cloned())
        .unwrap_or_else(|| scene.ocr_text.lines().next().unwrap_or("").trim().to_string());
    let mut extras = Vec::new();
    if !scene.entities.files_and_tickets.is_empty() {
        extras.push(scene.entities.files_and_tickets.iter().take(3).cloned().collect::<Vec<_>>().join(", "));
    }
    if !scene.entities.metrics.is_empty() {
        extras.push(scene.entities.metrics.iter().take(3).cloned().collect::<Vec<_>>().join(", "));
    }
    if !scene.entities.urls.is_empty() {
        extras.push(scene.entities.urls[0].clone());
    }
    let extra_suffix = if extras.is_empty() {
        String::new()
    } else {
        format!(" ({})", extras.join(" · "))
    };
    if detail.is_empty() || detail == scene.title {
        format!("- [{ts}] **{}** [{}]{who}{extra_suffix}", scene.title, scene.kind.display_label())
    } else {
        format!(
            "- [{ts}] **{}** [{}]{who}: {detail}{extra_suffix}",
            scene.title,
            scene.kind.display_label()
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_transcript_markdown_with_speaker_aliases() {
        let md = "**Speaker 1** (1:05)\nWe decided to launch next Friday.\n\n**Speaker 2** (2:10)\nI will verify the MSIX package tomorrow.";
        let mut aliases = HashMap::new();
        aliases.insert("Speaker 1".into(), "Dana".into());
        let lines = parse_transcript_markdown(md, &aliases);
        assert_eq!(lines.len(), 2);
        assert_eq!(lines[0].speaker_label, "Dana");
        assert_eq!(lines[0].offset_seconds, 65.0);

        let tpl = MeetingTemplate::built_in_templates().remove(1);
        let synth = LocalMeetingNoteSynthesizer::synthesize(
            "Launch Sync",
            &lines,
            "",
            &tpl,
            MeetingSummaryStyle::DetailedNotes,
        );
        assert!(synth.enhanced_notes.contains("## Decisions"));
        assert_eq!(synth.action_items.len(), 1);
        assert_eq!(synth.action_items[0].due.as_deref(), Some("tomorrow"));

        let scene = crate::meetings::screen_context::MeetingScreenScene {
            id: "sc-1".into(),
            started_at_seconds: 75.0,
            ended_at_seconds: 90.0,
            dwell_seconds: 15.0,
            presenter: Some("Dana".into()),
            capture_source: crate::meetings::screen_context::ScreenCaptureSource::RemoteShare,
            app_name: Some("Zoom".into()),
            kind: crate::meetings::screen_context::ScreenSceneKind::Diagram,
            title: "Sync Pipeline Architecture".into(),
            ocr_text: "Pipeline ENG-90".into(),
            visual_summary: Some("Shows audio to OCR flow.".into()),
            key_points: vec![],
            entities: crate::meetings::screen_context::ScreenSceneEntities {
                urls: vec![],
                files_and_tickets: vec!["ENG-90".into()],
                metrics: vec!["99.9%".into()],
                terms: vec![],
            },
            change_score: 0.42,
            frame_count: 1,
            has_thumbnail: false,
        };
        let with_screen = LocalMeetingNoteSynthesizer::synthesize_with_screens(
            "Launch Sync",
            &lines,
            "",
            &tpl,
            MeetingSummaryStyle::DetailedNotes,
            &[scene],
        );
        assert!(with_screen.enhanced_notes.contains("## Shared Screens"));
        assert!(with_screen.enhanced_notes.contains("Sync Pipeline Architecture"));
        assert!(with_screen.enhanced_notes.contains("ENG-90"));
    }

    #[test]
    fn local_action_item_extractor_rejects_noise_and_disambiguates_owners_and_due_dates() {
        let attendees = vec!["You".to_string(), "Alex".to_string(), "Sara".to_string()];
        let lines = vec![
            MeetingTranscriptLine {
                speaker_label: "You".into(),
                text: "That should be fine. We don't need to change it right now. This won't go down the road until Q4.".into(),
                offset_seconds: 10.0,
            },
            MeetingTranscriptLine {
                speaker_label: "You".into(),
                text: "I'll be honest, I'll be on my own today. We'll see how it goes. Can you hear me? Could you repeat that?".into(),
                offset_seconds: 25.0,
            },
            MeetingTranscriptLine {
                speaker_label: "Alex".into(),
                text: "We already sent the contract yesterday. We discussed it today.".into(),
                offset_seconds: 40.0,
            },
            MeetingTranscriptLine {
                speaker_label: "You".into(),
                text: "I will send the deck to Sara by Friday.".into(),
                offset_seconds: 65.0,
            },
            MeetingTranscriptLine {
                speaker_label: "You".into(),
                text: "Alex, can you review the spec by EOD?".into(),
                offset_seconds: 95.0,
            },
            MeetingTranscriptLine {
                speaker_label: "You".into(),
                text: "I'll send the deck to Sara by Friday.".into(),
                offset_seconds: 110.0,
            },
        ];

        let items = crate::meetings::action_items::extract_local_action_items(
            "- [ ] Email Alex\n- Note: Random background note",
            &lines,
            &attendees,
        );

        assert_eq!(items.len(), 3, "got items: {:?}", items);
        assert_eq!(items[0].text, "Email Alex");
        assert_eq!(items[0].owner, None);

        assert!(items[1].text.contains("send the deck to Sara"));
        assert_eq!(items[1].owner.as_deref(), Some("You"));
        assert_eq!(items[1].due.as_deref(), Some("Friday"));

        assert!(items[2].text.contains("review the spec"));
        assert_eq!(items[2].owner.as_deref(), Some("Alex"));
        assert_eq!(items[2].due.as_deref(), Some("EOD"));

        // Empty action items render clean placeholder instead of "- None captured."
        let topics_tpl = MeetingTemplate::built_in_templates().remove(0);
        let empty_synth = LocalMeetingNoteSynthesizer::synthesize(
            "Chat",
            &lines[..3],
            "",
            &topics_tpl,
            MeetingSummaryStyle::DetailedNotes,
        );
        assert!(empty_synth.action_items.is_empty());
        assert!(empty_synth.enhanced_notes.contains("*No action items.*"));
    }
}
