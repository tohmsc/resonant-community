use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum SectionKind {
    Overview,
    KeyPoints,
    Decisions,
    ActionItems,
    Blockers,
    Questions,
    Custom,
    Topics,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SectionSpec {
    pub id: String,
    pub title: String,
    pub guidance: String,
    pub kind: SectionKind,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MeetingTemplate {
    pub id: String,
    pub name: String,
    pub summary: String,
    pub icon_name: String,
    pub is_built_in: bool,
    #[serde(default)]
    pub auto_match_keywords: Vec<String>,
    pub sections: Vec<SectionSpec>,
}

impl MeetingTemplate {
    pub const TOPICS_TEMPLATE_ID: &'static str = "topics";

    pub fn built_in_templates() -> Vec<MeetingTemplate> {
        vec![
            MeetingTemplate {
                id: "topics".to_string(),
                name: "Topics".to_string(),
                summary: "A heading for each topic discussed, bold-led bullets, then next steps.".to_string(),
                icon_name: "list.bullet.indent".to_string(),
                is_built_in: true,
                auto_match_keywords: vec![],
                sections: vec![
                    SectionSpec { id: "topics".into(), title: "Discussion".into(), guidance: "One heading per topic, named after the topic. Bullets open with a bold lead-in; nest the detail; cite [MM:SS].".into(), kind: SectionKind::Topics },
                    SectionSpec { id: "next_steps".into(), title: "Next Steps".into(), guidance: "Action items as - [ ] with owner and timing.".into(), kind: SectionKind::ActionItems },
                ],
            },
            MeetingTemplate {
                id: "default".to_string(),
                name: "General Summary".to_string(),
                summary: "Balanced summary merging your notes with key takeaways, decisions, and next steps.".to_string(),
                icon_name: "doc.text.fill".to_string(),
                is_built_in: true,
                auto_match_keywords: vec![],
                sections: vec![
                    SectionSpec { id: "overview".into(), title: "Overview".into(), guidance: "Concise high-level summary of why this meeting happened and the core outcome.".into(), kind: SectionKind::Overview },
                    SectionSpec { id: "key_points".into(), title: "Key Discussion Points".into(), guidance: "Main topics, trade-offs, metrics, and context discussed.".into(), kind: SectionKind::KeyPoints },
                    SectionSpec { id: "decisions".into(), title: "Decisions".into(), guidance: "Agreements, approvals, and final choices made.".into(), kind: SectionKind::Decisions },
                    SectionSpec { id: "next_steps".into(), title: "Next Steps".into(), guidance: "Concrete action items with owners and timing.".into(), kind: SectionKind::ActionItems },
                ],
            },
            MeetingTemplate {
                id: "one_on_one".to_string(),
                name: "1:1 Check-In".to_string(),
                summary: "People-focused notes highlighting progress, blockers, feedback, and follow-ups.".to_string(),
                icon_name: "person.2.fill".to_string(),
                is_built_in: true,
                auto_match_keywords: vec!["1:1", "1-1", "one on one", "check-in", "checkin", "catch up"].into_iter().map(String::from).collect(),
                sections: vec![
                    SectionSpec { id: "top_of_mind".into(), title: "Top of Mind".into(), guidance: "What felt most urgent or important to either person.".into(), kind: SectionKind::Overview },
                    SectionSpec { id: "progress".into(), title: "Progress & Wins".into(), guidance: "Projects moving forward and recent accomplishments.".into(), kind: SectionKind::KeyPoints },
                    SectionSpec { id: "blockers".into(), title: "Blockers & Support Needed".into(), guidance: "Obstacles, bandwidth concerns, or help requested.".into(), kind: SectionKind::Blockers },
                    SectionSpec { id: "next_steps".into(), title: "Follow-Ups".into(), guidance: "Commitments and next check-in topics.".into(), kind: SectionKind::ActionItems },
                ],
            },
            MeetingTemplate {
                id: "standup".to_string(),
                name: "Daily Standup".to_string(),
                summary: "Fast tactical snapshot covering updates, blockers, and immediate handoffs.".to_string(),
                icon_name: "bolt.fill".to_string(),
                is_built_in: true,
                auto_match_keywords: vec!["standup", "stand-up", "daily", "scrum"].into_iter().map(String::from).collect(),
                sections: vec![
                    SectionSpec { id: "updates".into(), title: "Status & Updates".into(), guidance: "Work completed and current focus across participants.".into(), kind: SectionKind::KeyPoints },
                    SectionSpec { id: "blockers".into(), title: "Blockers & Risks".into(), guidance: "Dependencies, delays, or failing checks needing attention.".into(), kind: SectionKind::Blockers },
                    SectionSpec { id: "next_steps".into(), title: "Immediate Actions".into(), guidance: "Unblocking tasks and owners for today.".into(), kind: SectionKind::ActionItems },
                ],
            },
            MeetingTemplate {
                id: "customer_discovery".to_string(),
                name: "Customer Discovery".to_string(),
                summary: "Captures customer pain points, quotes, feature requests, and deal next steps.".to_string(),
                icon_name: "bubble.left.and.text.bubble.right.fill".to_string(),
                is_built_in: true,
                auto_match_keywords: vec!["discovery", "customer", "sales", "demo", "user interview", "prospect"].into_iter().map(String::from).collect(),
                sections: vec![
                    SectionSpec { id: "context".into(), title: "Customer Context & Goals".into(), guidance: "Workflow, stack, team size, and business objectives.".into(), kind: SectionKind::Overview },
                    SectionSpec { id: "pain_points".into(), title: "Pain Points & Requests".into(), guidance: "Friction, feature gaps, pricing reactions, and verbatim quotes.".into(), kind: SectionKind::KeyPoints },
                    SectionSpec { id: "questions".into(), title: "Open Questions & Objections".into(), guidance: "Procurement, security, or technical blockers raised.".into(), kind: SectionKind::Questions },
                    SectionSpec { id: "next_steps".into(), title: "Deal Next Steps".into(), guidance: "Follow-up materials, trials, or next call commitments.".into(), kind: SectionKind::ActionItems },
                ],
            },
            MeetingTemplate {
                id: "interview".to_string(),
                name: "Candidate Interview".to_string(),
                summary: "Structured debrief capturing signal, strengths, open questions, and next steps.".to_string(),
                icon_name: "person.badge.shield.checkmark.fill".to_string(),
                is_built_in: true,
                auto_match_keywords: vec!["interview", "candidate", "debrief", "hiring", "screen"].into_iter().map(String::from).collect(),
                sections: vec![
                    SectionSpec { id: "signal".into(), title: "Overall Signal".into(), guidance: "Core role alignment and overall impression.".into(), kind: SectionKind::Overview },
                    SectionSpec { id: "strengths".into(), title: "Experience & Deep-Dive Highlights".into(), guidance: "Concrete projects, technical depth, and problem-solving evidence.".into(), kind: SectionKind::KeyPoints },
                    SectionSpec { id: "concerns".into(), title: "Areas to Probe / Questions".into(), guidance: "Gaps or follow-ups for subsequent interview rounds.".into(), kind: SectionKind::Questions },
                    SectionSpec { id: "next_steps".into(), title: "Hiring Next Steps".into(), guidance: "Recommended stage or debrief actions.".into(), kind: SectionKind::ActionItems },
                ],
            },
            MeetingTemplate {
                id: "weekly_team_sync".to_string(),
                name: "Team Sync".to_string(),
                summary: "Cross-functional status alignment, decisions reached, and assigned action owners.".to_string(),
                icon_name: "rectangle.3.group.fill".to_string(),
                is_built_in: true,
                auto_match_keywords: vec!["weekly", "team sync", "all hands", "staff meeting", "sync"].into_iter().map(String::from).collect(),
                sections: vec![
                    SectionSpec { id: "highlights".into(), title: "Metrics & Highlights".into(), guidance: "Progress across streams, launches, and numbers shared.".into(), kind: SectionKind::KeyPoints },
                    SectionSpec { id: "decisions".into(), title: "Decisions Made".into(), guidance: "Prioritization calls, scope changes, and trade-offs resolved.".into(), kind: SectionKind::Decisions },
                    SectionSpec { id: "questions".into(), title: "Open Questions".into(), guidance: "Items needing async input or follow-up.".into(), kind: SectionKind::Questions },
                    SectionSpec { id: "next_steps".into(), title: "Action Items".into(), guidance: "Assigned follow-ups with owners.".into(), kind: SectionKind::ActionItems },
                ],
            },
            MeetingTemplate {
                id: "design_review".to_string(),
                name: "Product & Design Review".to_string(),
                summary: "Captures critique, user-experience trade-offs, and agreed UI/spec revisions.".to_string(),
                icon_name: "paintbrush.pointed.fill".to_string(),
                is_built_in: true,
                auto_match_keywords: vec!["design", "critique", "ux", "product review", "architecture"].into_iter().map(String::from).collect(),
                sections: vec![
                    SectionSpec { id: "scope".into(), title: "Problem & Scope".into(), guidance: "What flow or proposal is being reviewed and why.".into(), kind: SectionKind::Overview },
                    SectionSpec { id: "feedback".into(), title: "Critique & Feedback".into(), guidance: "Edge cases, UX friction, and engineering constraints discussed.".into(), kind: SectionKind::KeyPoints },
                    SectionSpec { id: "decisions".into(), title: "Agreed Changes".into(), guidance: "Final design or technical directions chosen.".into(), kind: SectionKind::Decisions },
                    SectionSpec { id: "next_steps".into(), title: "Follow-Ups".into(), guidance: "Prototypes, tickets, or reviews to complete next.".into(), kind: SectionKind::ActionItems },
                ],
            },
            MeetingTemplate {
                id: "retrospective".to_string(),
                name: "Retrospective".to_string(),
                summary: "Separates wins, friction points, and concrete process experiments.".to_string(),
                icon_name: "arrow.triangle.2.circlepath".to_string(),
                is_built_in: true,
                auto_match_keywords: vec!["retro", "retrospective", "postmortem", "post-mortem"].into_iter().map(String::from).collect(),
                sections: vec![
                    SectionSpec { id: "went_well".into(), title: "What Went Well".into(), guidance: "Practices, collaboration wins, and launches to repeat.".into(), kind: SectionKind::KeyPoints },
                    SectionSpec { id: "slowed_down".into(), title: "What Slowed Us Down".into(), guidance: "Bottlenecks, surprises, and recurring friction.".into(), kind: SectionKind::Blockers },
                    SectionSpec { id: "decisions".into(), title: "Root Causes & Agreements".into(), guidance: "Shared conclusions about what needs to change.".into(), kind: SectionKind::Decisions },
                    SectionSpec { id: "experiments".into(), title: "Experiments & Owners".into(), guidance: "Actionable changes for next sprint.".into(), kind: SectionKind::ActionItems },
                ],
            },
        ]
    }

    pub fn prompt_section_list(&self) -> String {
        self.sections
            .iter()
            .map(|s| format!("- {}: {}", s.title, s.guidance))
            .collect::<Vec<_>>()
            .join("\n")
    }

    pub fn uses_topic_headings(&self) -> bool {
        self.sections.iter().any(|s| s.kind == SectionKind::Topics)
    }

    pub fn prompt_heading_rule(&self) -> String {
        if self.uses_topic_headings() {
            let fixed: Vec<String> = self
                .sections
                .iter()
                .filter(|s| s.kind != SectionKind::Topics)
                .map(|s| format!("\"{}\"", s.title))
                .collect();
            format!(
                "- Start with one '## ' heading per main topic discussed (usually 3 to 6), each named after the topic itself, never generic (\"Discussion\", \"Overview\"). Under each, write bullets that open with a **bold lead-in**, with nested bullets for detail. Then end with these headings exactly: {}. Do not repeat an action item outside its action-items section.",
                fixed.join(", ")
            )
        } else {
            "- Output ONLY the listed template section headings; do not invent extra sections (such as \"Additional Notes\") or repeat an action item outside its action-items section.".to_string()
        }
    }
}

pub struct MeetingTemplateStore {
    storage_path: PathBuf,
    custom_templates: Vec<MeetingTemplate>,
}

impl MeetingTemplateStore {
    pub fn load_from(storage_path: PathBuf) -> Self {
        let custom_templates = std::fs::read_to_string(&storage_path)
            .ok()
            .and_then(|raw| serde_json::from_str::<Vec<MeetingTemplate>>(&raw).ok())
            .unwrap_or_default();
        Self {
            storage_path,
            custom_templates,
        }
    }

    pub fn storage_path(&self) -> &Path {
        &self.storage_path
    }

    pub fn all_templates(&self) -> Vec<MeetingTemplate> {
        let mut all = MeetingTemplate::built_in_templates();
        all.extend(self.custom_templates.iter().cloned());
        all
    }

    pub fn template_for(&self, id: Option<&str>) -> MeetingTemplate {
        if let Some(id) = id.filter(|s| !s.is_empty()) {
            if let Some(hit) = self.all_templates().into_iter().find(|t| t.id == id) {
                return hit;
            }
        }
        MeetingTemplate::built_in_templates().remove(0)
    }

    pub fn suggested_template(
        &self,
        title: Option<&str>,
        default_template_id: Option<&str>,
    ) -> MeetingTemplate {
        if let Some(t) = title {
            let lower = t.to_ascii_lowercase();
            for tpl in self.all_templates() {
                if tpl
                    .auto_match_keywords
                    .iter()
                    .any(|kw| lower.contains(&kw.to_ascii_lowercase()))
                {
                    return tpl;
                }
            }
        }
        self.template_for(default_template_id)
    }

    pub fn save_custom_template(
        &mut self,
        id: Option<String>,
        name: String,
        summary: String,
        sections: Vec<SectionSpec>,
    ) -> anyhow::Result<MeetingTemplate> {
        let clean_name = name.trim().to_string();
        anyhow::ensure!(!clean_name.is_empty(), "Template name cannot be empty.");
        anyhow::ensure!(!sections.is_empty(), "Add at least one section.");

        let tid = id
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| format!("custom_{}", uuid::Uuid::new_v4().simple()));
        let tpl = MeetingTemplate {
            id: tid.clone(),
            name: clean_name,
            summary: summary.trim().to_string(),
            icon_name: "doc.text.fill".to_string(),
            is_built_in: false,
            auto_match_keywords: vec![],
            sections,
        };
        if let Some(pos) = self.custom_templates.iter().position(|t| t.id == tid) {
            self.custom_templates[pos] = tpl.clone();
        } else {
            self.custom_templates.push(tpl.clone());
        }
        self.persist()?;
        Ok(tpl)
    }

    pub fn delete_custom_template(&mut self, id: &str) -> anyhow::Result<bool> {
        let before = self.custom_templates.len();
        self.custom_templates.retain(|t| t.id != id);
        if self.custom_templates.len() != before {
            self.persist()?;
            return Ok(true);
        }
        Ok(false)
    }

    fn persist(&self) -> anyhow::Result<()> {
        if let Some(parent) = self.storage_path.parent() {
            std::fs::create_dir_all(parent)?;
        }
        let json = serde_json::to_string_pretty(&self.custom_templates)?;
        std::fs::write(&self.storage_path, json)?;
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn has_all_nine_built_in_templates_and_custom_roundtrip() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("templates.json");
        let mut store = MeetingTemplateStore::load_from(path.clone());
        assert_eq!(store.all_templates().len(), 9);
        assert_eq!(
            store.suggested_template(Some("Weekly 1:1 with Sam"), None).id,
            "one_on_one"
        );
        let saved = store
            .save_custom_template(
                None,
                "Architecture Review".into(),
                "RFC review".into(),
                vec![SectionSpec {
                    id: "rfc".into(),
                    title: "RFC".into(),
                    guidance: "Key design choices".into(),
                    kind: SectionKind::KeyPoints,
                }],
            )
            .unwrap();
        assert_eq!(store.all_templates().len(), 10);
        let reloaded = MeetingTemplateStore::load_from(path);
        assert_eq!(reloaded.template_for(Some(&saved.id)).name, "Architecture Review");
    }
}
