//! Markdown archive vault writer for Resonant on Windows.
//!
//! Layout under `<data_root>\archive\`:
//! - `dictations\<id>.md`
//! - `memos\<id>.md`
//! - `meetings\<id>.md` (current / refined markdown)
//! - `meetings\<id>.original.md` (write-once immutable original meeting snapshot, locked read-only)
//!
//! Every write is atomic (temp file + rename via `crate::paths::atomic_write`).

use std::fs;
use std::io;
use std::path::{Path, PathBuf};

use anyhow::{Context, Result};
use chrono::Utc;

use crate::db::{DictationRecord, MeetingRecord, MemoRecord};
use crate::paths::{AppPaths, atomic_write};

/// Paths produced when archiving a meeting.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MeetingArchivePaths {
    /// Active meeting markdown (`archive/meetings/<id>.md`).
    pub markdown_path: PathBuf,
    /// Immutable original snapshot (`archive/meetings/<id>.original.md`).
    pub original_path: PathBuf,
}

/// Manages Resonant's local markdown archive vault.
#[derive(Debug, Clone)]
pub struct ArchiveWriter {
    paths: AppPaths,
}

impl ArchiveWriter {
    pub fn new(paths: AppPaths) -> Self {
        Self { paths }
    }

    /// Ensures the archive subdirectories exist on disk.
    pub fn ensure_dirs(&self) -> io::Result<()> {
        fs::create_dir_all(&self.paths.archive_dictations_dir)?;
        fs::create_dir_all(&self.paths.archive_memos_dir)?;
        fs::create_dir_all(&self.paths.archive_meetings_dir)?;
        Ok(())
    }

    /// Writes `archive/dictations/<id>.md` atomically.
    pub fn write_dictation(&self, dictation: &DictationRecord) -> Result<PathBuf> {
        self.ensure_dirs()?;
        let target = self.paths.dictation_archive_file(&dictation.id)?;
        let markdown = render_dictation_markdown(dictation);
        atomic_write(&target, markdown.as_bytes())
            .with_context(|| format!("write dictation archive {}", target.display()))?;
        Ok(target)
    }

    /// Writes `archive/memos/<id>.md` atomically.
    pub fn write_memo(&self, memo: &MemoRecord) -> Result<PathBuf> {
        self.ensure_dirs()?;
        let target = self.paths.memo_archive_file(&memo.id)?;
        let markdown = render_memo_markdown(memo);
        atomic_write(&target, markdown.as_bytes())
            .with_context(|| format!("write memo archive {}", target.display()))?;
        Ok(target)
    }

    /// Writes `archive/meetings/<id>.md` atomically and guarantees that
    /// `archive/meetings/<id>.original.md` exists as a write-once read-only snapshot.
    ///
    /// If `<id>.original.md` already exists, it is NEVER overwritten.
    pub fn write_meeting(&self, meeting: &MeetingRecord) -> Result<MeetingArchivePaths> {
        self.ensure_dirs()?;
        let md_path = self.paths.meeting_archive_file(&meeting.id)?;
        let orig_path = self.paths.meeting_original_archive_file(&meeting.id)?;

        let original_md = render_meeting_markdown(meeting, None, None);
        let has_transcript = meeting
            .transcript_md
            .as_deref()
            .is_some_and(|t| !t.trim().is_empty());
        if meeting.active_jsonl_path.is_none() && has_transcript {
            ensure_immutable_original(&orig_path, &original_md)?;
        }

        let active_md = if let Some(ref refined) = meeting.refined_transcript_md {
            if !refined.trim().is_empty() {
                render_meeting_markdown(meeting, Some(refined), Some("Local AI"))
            } else {
                original_md
            }
        } else {
            original_md
        };

        atomic_write(&md_path, active_md.as_bytes())
            .with_context(|| format!("write meeting archive {}", md_path.display()))?;

        Ok(MeetingArchivePaths {
            markdown_path: md_path,
            original_path: orig_path,
        })
    }

    /// Writes a refined meeting markdown file to `archive/meetings/<id>.md` while
    /// preserving `archive/meetings/<id>.original.md` immutably.
    ///
    /// If `<id>.original.md` does not yet exist, it is created from the existing
    /// `<id>.md` on disk (or from `meeting`'s unrefined transcript) and locked read-only
    /// before `<id>.md` is replaced.
    pub fn write_refined_meeting(
        &self,
        meeting: &MeetingRecord,
        refined_transcript_md: &str,
        model_label: &str,
    ) -> Result<MeetingArchivePaths> {
        self.ensure_dirs()?;
        let md_path = self.paths.meeting_archive_file(&meeting.id)?;
        let orig_path = self.paths.meeting_original_archive_file(&meeting.id)?;

        // Seed immutable original from existing `<id>.md` if present, else from `meeting`.
        if !orig_path.exists() {
            let baseline = if md_path.exists() {
                fs::read_to_string(&md_path)
                    .unwrap_or_else(|_| render_meeting_markdown(meeting, None, None))
            } else {
                render_meeting_markdown(meeting, None, None)
            };
            ensure_immutable_original(&orig_path, &baseline)?;
        } else {
            lock_read_only(&orig_path)?;
        }

        let effective_model = {
            let trimmed = model_label.trim();
            if trimmed.is_empty() {
                "Local AI"
            } else {
                trimmed
            }
        };
        let refined_md = render_meeting_markdown(
            meeting,
            Some(refined_transcript_md),
            Some(effective_model),
        );
        atomic_write(&md_path, refined_md.as_bytes())
            .with_context(|| format!("write refined meeting archive {}", md_path.display()))?;

        Ok(MeetingArchivePaths {
            markdown_path: md_path,
            original_path: orig_path,
        })
    }

    /// Reverts `archive/meetings/<id>.md` back to the immutable `<id>.original.md` snapshot.
    /// Returns `Ok(true)` if reverted, `Ok(false)` if no original snapshot exists.
    pub fn revert_meeting_to_original(&self, meeting_id: &str) -> Result<bool> {
        let orig_path = self.paths.meeting_original_archive_file(meeting_id)?;
        if !orig_path.exists() {
            return Ok(false);
        }
        let original = fs::read_to_string(&orig_path)
            .with_context(|| format!("read original meeting snapshot {}", orig_path.display()))?;
        let md_path = self.paths.meeting_archive_file(meeting_id)?;
        atomic_write(&md_path, original.as_bytes())
            .with_context(|| format!("restore meeting markdown {}", md_path.display()))?;
        Ok(true)
    }

    /// Reads the active meeting markdown (`<id>.md`), if present.
    pub fn read_meeting_markdown(&self, meeting_id: &str) -> Result<Option<String>> {
        let md_path = self.paths.meeting_archive_file(meeting_id)?;
        read_optional_string(&md_path)
    }

    /// Reads the immutable original meeting markdown (`<id>.original.md`), if present.
    pub fn read_meeting_original(&self, meeting_id: &str) -> Result<Option<String>> {
        let orig_path = self.paths.meeting_original_archive_file(meeting_id)?;
        read_optional_string(&orig_path)
    }

    /// Deletes a dictation's archive markdown file if it exists.
    pub fn delete_dictation(&self, id: &str) -> Result<()> {
        let path = self.paths.dictation_archive_file(id)?;
        remove_file_if_present(&path)
    }

    /// Deletes a memo's archive markdown file if it exists.
    pub fn delete_memo(&self, id: &str) -> Result<()> {
        let path = self.paths.memo_archive_file(id)?;
        remove_file_if_present(&path)
    }

    /// Deletes both `<id>.md` and `<id>.original.md` for a deleted meeting.
    pub fn delete_meeting(&self, id: &str) -> Result<()> {
        let md_path = self.paths.meeting_archive_file(id)?;
        let orig_path = self.paths.meeting_original_archive_file(id)?;
        remove_file_if_present(&md_path)?;
        if orig_path.exists() {
            unlock_read_only(&orig_path)?;
            remove_file_if_present(&orig_path)?;
        }
        Ok(())
    }

    /// Removes all archived markdown files (unlocking read-only `.original.md` files first)
    /// and recreates empty archive subdirectories.
    pub fn clear_all(&self) -> Result<()> {
        if self.paths.archive_dir.exists() {
            unlock_tree(&self.paths.archive_dir)?;
            fs::remove_dir_all(&self.paths.archive_dir).with_context(|| {
                format!("remove archive dir {}", self.paths.archive_dir.display())
            })?;
        }
        self.ensure_dirs()?;
        Ok(())
    }
}

// ---------------------------------------------------------------------------
// Markdown renderers
// ---------------------------------------------------------------------------

pub fn render_dictation_markdown(d: &DictationRecord) -> String {
    let mut out = String::new();
    out.push_str("---\n");
    out.push_str(&format!("id: \"{}\"\n", yaml_escape(&d.id)));
    out.push_str("type: dictation\n");
    out.push_str(&format!("date: \"{}\"\n", yaml_escape(&d.created_at)));
    if let Some(ref app) = d.app_name {
        if !app.trim().is_empty() {
            out.push_str(&format!("app: \"{}\"\n", yaml_escape(app)));
        }
    }
    if let Some(ref bundle) = d.bundle_id {
        if !bundle.trim().is_empty() {
            out.push_str(&format!("bundle_id: \"{}\"\n", yaml_escape(bundle)));
        }
    }
    if let Some(ref url) = d.url {
        if !url.trim().is_empty() {
            out.push_str(&format!("url: \"{}\"\n", yaml_escape(url)));
        }
    }
    out.push_str(&format!("duration_seconds: {:.2}\n", d.duration_seconds));
    out.push_str(&format!("word_count: {}\n", d.word_count));
    if let Some(ref audio) = d.audio_path {
        out.push_str(&format!("audio: \"{}\"\n", yaml_escape(audio)));
    }
    if !d.tags.is_empty() {
        let tags: Vec<String> = d
            .tags
            .iter()
            .map(|t| format!("\"{}\"", yaml_escape(t)))
            .collect();
        out.push_str(&format!("tags: [{}]\n", tags.join(", ")));
    }
    out.push_str("---\n\n");

    let heading = if d.title.trim().is_empty() {
        "Dictation"
    } else {
        d.title.trim()
    };
    out.push_str(&format!("# {heading}\n\n"));
    out.push_str(d.text.trim());
    out.push('\n');

    if let Some(ref raw) = d.raw_text {
        let trimmed_raw = raw.trim();
        if !trimmed_raw.is_empty() && trimmed_raw != d.text.trim() {
            out.push_str("\n## Raw Transcript\n\n");
            out.push_str(trimmed_raw);
            out.push('\n');
        }
    }
    out
}

pub fn render_memo_markdown(m: &MemoRecord) -> String {
    let mut out = String::new();
    out.push_str("---\n");
    out.push_str(&format!("id: \"{}\"\n", yaml_escape(&m.id)));
    out.push_str("type: memo\n");
    out.push_str(&format!("date: \"{}\"\n", yaml_escape(&m.created_at)));
    out.push_str(&format!("duration_seconds: {:.2}\n", m.duration_seconds));
    out.push_str(&format!("word_count: {}\n", m.word_count));
    if let Some(ref audio) = m.audio_path {
        out.push_str(&format!("audio: \"{}\"\n", yaml_escape(audio)));
    }
    if !m.tags.is_empty() {
        let tags: Vec<String> = m
            .tags
            .iter()
            .map(|t| format!("\"{}\"", yaml_escape(t)))
            .collect();
        out.push_str(&format!("tags: [{}]\n", tags.join(", ")));
    }
    out.push_str("---\n\n");

    let heading = if m.title.trim().is_empty() {
        "Voice Memo"
    } else {
        m.title.trim()
    };
    out.push_str(&format!("# {heading}\n\n"));
    out.push_str(m.text.trim());
    out.push('\n');
    out
}

pub fn render_meeting_markdown(
    m: &MeetingRecord,
    refined_transcript_override: Option<&str>,
    refined_by: Option<&str>,
) -> String {
    let mut out = String::new();
    out.push_str("---\n");
    out.push_str(&format!("id: \"{}\"\n", yaml_escape(&m.id)));
    out.push_str("type: meeting\n");
    out.push_str(&format!("title: \"{}\"\n", yaml_escape(&m.title)));
    out.push_str(&format!("date: \"{}\"\n", yaml_escape(&m.started_at)));
    if let Some(ref ended) = m.ended_at {
        out.push_str(&format!("ended_at: \"{}\"\n", yaml_escape(ended)));
    }
    if let Some(ref app) = m.app_name {
        if !app.trim().is_empty() {
            out.push_str(&format!("app: \"{}\"\n", yaml_escape(app)));
        }
    }
    if let Some(ref organizer) = m.organizer {
        if !organizer.trim().is_empty() {
            out.push_str(&format!("organizer: \"{}\"\n", yaml_escape(organizer)));
        }
    }
    if let Some(ref folder) = m.folder_id {
        if !folder.trim().is_empty() {
            out.push_str(&format!("folder_id: \"{}\"\n", yaml_escape(folder)));
        }
    }
    out.push_str(&format!("duration_seconds: {:.2}\n", m.duration_seconds));
    out.push_str(&format!("word_count: {}\n", m.word_count));
    if let Some(model) = refined_by {
        out.push_str(&format!("refined_by: \"{}\"\n", yaml_escape(model)));
        out.push_str(&format!("refined_at: \"{}\"\n", Utc::now().to_rfc3339()));
    }
    if !m.tags.is_empty() {
        let tags: Vec<String> = m
            .tags
            .iter()
            .map(|t| format!("\"{}\"", yaml_escape(t)))
            .collect();
        out.push_str(&format!("tags: [{}]\n", tags.join(", ")));
    }
    out.push_str("---\n\n");

    let heading = if m.title.trim().is_empty() {
        "Meeting"
    } else {
        m.title.trim()
    };
    out.push_str(&format!("# {heading}\n\n"));

    if let Some(summary) = crate::meetings::summary_gist::cleaned_non_empty(m.summary.as_deref()) {
        let normalized = normalized_summary_markdown(&summary);
        if !normalized.is_empty() {
            out.push_str("## Summary\n\n");
            out.push_str(&normalized);
            out.push_str("\n\n");
        }
    }
    if let Some(ref notes) = m.enhanced_notes {
        if !notes.trim().is_empty() {
            out.push_str("## Enhanced Notes\n\n");
            out.push_str(notes.trim());
            out.push_str("\n\n");
        }
    }
    if let Some(ref notes) = m.user_notes {
        if !notes.trim().is_empty() {
            out.push_str("## Notes\n\n");
            out.push_str(notes.trim());
            out.push_str("\n\n");
        }
    }
    if let Some(ref notes) = m.post_meeting_notes {
        if !notes.trim().is_empty() {
            out.push_str("## Post-Meeting Notes\n\n");
            out.push_str(notes.trim());
            out.push_str("\n\n");
        }
    }
    if !m.action_items.is_empty() && !markdown_contains_checklist_items(m.enhanced_notes.as_deref()) {
        out.push_str("## Action Items\n\n");
        for item in &m.action_items {
            let check = if item.done { "x" } else { " " };
            let mut line = format!("- [{check}] {}", item.text.trim());
            if let Some(ref owner) = item.owner {
                if !owner.trim().is_empty() {
                    line.push_str(&format!(" — {}", owner.trim()));
                }
            }
            if let Some(ref due) = item.due {
                if !due.trim().is_empty() {
                    line.push_str(&format!(" (due {})", due.trim()));
                }
            }
            out.push_str(&line);
            out.push('\n');
        }
        out.push('\n');
    }
    if !m.bookmarks.is_empty() {
        out.push_str("## Bookmarks\n\n");
        for b in &m.bookmarks {
            let total = b.seconds.max(0.0) as u64;
            out.push_str(&format!(
                "- ({}:{:02}) {}\n",
                total / 60,
                total % 60,
                b.label.trim()
            ));
        }
        out.push('\n');
    }

    if !m.screen_scenes.is_empty() {
        out.push_str("## Shared Screens\n\n");
        for scene in &m.screen_scenes {
            let total = scene.started_at_seconds.max(0.0) as u64;
            let presenter_tag = scene
                .presenter
                .as_deref()
                .filter(|p| !p.trim().is_empty())
                .map(|p| format!(" · {p}"))
                .unwrap_or_default();
            let dwell = scene.dwell_seconds.max(0.0).round() as u64;
            out.push_str(&format!(
                "### ({}:{:02}) {} [{} · {}s{}]\n\n",
                total / 60,
                total % 60,
                scene.title,
                scene.kind.display_label(),
                dwell,
                presenter_tag
            ));
            if let Some(ref vs) = scene.visual_summary {
                if !vs.trim().is_empty() {
                    out.push_str(&format!("{}\n\n", vs.trim()));
                }
            }
            for kp in &scene.key_points {
                out.push_str(&format!("- {}\n", kp.trim()));
            }
            if !scene.key_points.is_empty() {
                out.push('\n');
            }
            if !scene.entities.urls.is_empty()
                || !scene.entities.files_and_tickets.is_empty()
                || !scene.entities.metrics.is_empty()
            {
                let mut chips = Vec::new();
                chips.extend(scene.entities.urls.iter().cloned());
                chips.extend(scene.entities.files_and_tickets.iter().cloned());
                chips.extend(scene.entities.metrics.iter().cloned());
                out.push_str(&format!("**Entities:** {}\n\n", chips.join(", ")));
            }
            if !scene.ocr_text.trim().is_empty() {
                let preview: String = scene.ocr_text.trim().chars().take(600).collect();
                out.push_str(&format!("```text\n{preview}\n```\n\n"));
            }
        }
    }

    let transcript_body = refined_transcript_override
        .map(normalize_transcript_body)
        .or_else(|| m.transcript_md.as_deref().map(normalize_transcript_body))
        .unwrap_or_default();

    out.push_str("## Transcript\n\n");
    if transcript_body.is_empty() {
        out.push_str("*No transcript.*\n");
    } else {
        out.push_str(&transcript_body);
        out.push('\n');
    }
    out
}

fn markdown_contains_checklist_items(md: Option<&str>) -> bool {
    let Some(text) = md else {
        return false;
    };
    text.lines().any(|line| {
        let trimmed = line.trim_start();
        let after = if let Some(r) = trimmed.strip_prefix("- [") {
            r
        } else if let Some(r) = trimmed.strip_prefix("* [") {
            r
        } else if let Some(r) = trimmed.strip_prefix("+ [") {
            r
        } else {
            return false;
        };
        let mut chars = after.chars();
        matches!(
            (chars.next(), chars.next(), chars.next(), chars.next()),
            (Some(' ' | 'x' | 'X'), Some(']'), Some(ws), Some(c))
                if ws.is_ascii_whitespace() && !c.is_whitespace()
        )
    })
}

fn normalize_transcript_body(body: &str) -> String {
    let trimmed = body.trim();
    if let Some(rest) = trimmed.strip_prefix("## Transcript") {
        rest.trim().to_string()
    } else {
        trimmed.to_string()
    }
}

fn normalized_summary_markdown(summary: &str) -> String {
    summary
        .trim()
        .lines()
        .map(|line| {
            if let Some(rest) = line.strip_prefix("## ") {
                format!("### {rest}")
            } else {
                line.to_string()
            }
        })
        .collect::<Vec<_>>()
        .join("\n")
}

fn yaml_escape(s: &str) -> String {
    s.replace('\\', "\\\\")
        .replace('"', "\\\"")
        .replace('\n', "\\n")
        .replace('\r', "")
}

// ---------------------------------------------------------------------------
// Immutable file helpers
// ---------------------------------------------------------------------------

fn ensure_immutable_original(orig_path: &Path, content: &str) -> Result<()> {
    let _created = crate::paths::atomic_write_new_only(orig_path, content.as_bytes())
        .with_context(|| format!("write immutable original {}", orig_path.display()))?;
    lock_read_only(orig_path)?;
    Ok(())
}

fn lock_read_only(path: &Path) -> Result<()> {
    let mut perms = fs::metadata(path)
        .with_context(|| format!("stat {}", path.display()))?
        .permissions();
    if !perms.readonly() {
        perms.set_readonly(true);
        fs::set_permissions(path, perms)
            .with_context(|| format!("set read-only on {}", path.display()))?;
    }
    Ok(())
}

fn unlock_read_only(path: &Path) -> Result<()> {
    let mut perms = fs::metadata(path)
        .with_context(|| format!("stat {}", path.display()))?
        .permissions();
    if perms.readonly() {
        perms.set_readonly(false);
        fs::set_permissions(path, perms)
            .with_context(|| format!("clear read-only on {}", path.display()))?;
    }
    Ok(())
}

fn unlock_tree(dir: &Path) -> Result<()> {
    for entry in fs::read_dir(dir)? {
        let entry = entry?;
        let path = entry.path();
        if path.is_dir() {
            unlock_tree(&path)?;
        } else {
            let _ = unlock_read_only(&path);
        }
    }
    Ok(())
}

fn read_optional_string(path: &Path) -> Result<Option<String>> {
    match fs::read_to_string(path) {
        Ok(s) => Ok(Some(s)),
        Err(err) if err.kind() == io::ErrorKind::NotFound => Ok(None),
        Err(err) => Err(err.into()),
    }
}

fn remove_file_if_present(path: &Path) -> Result<()> {
    match fs::remove_file(path) {
        Ok(()) => Ok(()),
        Err(err) if err.kind() == io::ErrorKind::NotFound => Ok(()),
        Err(err) => Err(err.into()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashMap;
    use tempfile::TempDir;

    fn make_meeting(id: &str, transcript: &str) -> MeetingRecord {
        MeetingRecord {
            id: id.to_string(),
            title: "Weekly Sync".to_string(),
            started_at: "2026-12-01T10:00:00Z".to_string(),
            ended_at: Some("2026-12-01T10:30:00Z".to_string()),
            scheduled_start: None,
            scheduled_end: None,
            duration_seconds: 1800.0,
            word_count: 10,
            app_name: Some("Teams".to_string()),
            conferencing_url: None,
            organizer: Some("Alice".to_string()),
            calendar_name: None,
            location: None,
            calendar_account: None,
            is_recurring: false,
            summary: Some("Aligned on Windows release.".to_string()),
            enhanced_notes: None,
            user_notes: None,
            post_meeting_notes: None,
            action_items: vec![],
            bookmarks: vec![],
            people: vec![],
            transcript_md: Some(transcript.to_string()),
            refined_transcript_md: None,
            speaker_aliases: HashMap::new(),
            has_audio: false,
            audio_path: None,
            folder_id: None,
            pinned: false,
            template_id: None,
            active_jsonl_path: None,
            tags: vec!["standup".to_string()],
            enhanced_notes_engine: None,
            calendar_event_id: None,
            screen_scenes: Vec::new(),
        }
    }

    #[test]
    fn dictation_and_memo_archive_writes() {
        let tmp = TempDir::new().unwrap();
        let writer = ArchiveWriter::new(AppPaths::from_root(tmp.path()));

        let d_path = writer
            .write_dictation(&DictationRecord {
                id: "dict-1".to_string(),
                title: "Quick Note".to_string(),
                text: "Ship Windows build.".to_string(),
                raw_text: Some("uh ship windows build".to_string()),
                created_at: "2026-12-01T09:00:00Z".to_string(),
                app_name: Some("Notepad".to_string()),
                bundle_id: Some("notepad.exe".to_string()),
                url: None,
                duration_seconds: 2.2,
                word_count: 3,
                folder_path: None,
                audio_path: None,
                tags: vec!["release".to_string()],
                context_json: None,
                mode: "dictation".to_string(),
                external_id: None,
            })
            .unwrap();
        let d_md = fs::read_to_string(&d_path).unwrap();
        assert!(d_md.contains("type: dictation"));
        assert!(d_md.contains("Ship Windows build."));
        assert!(d_md.contains("## Raw Transcript"));

        let m_path = writer
            .write_memo(&MemoRecord {
                id: "memo-1".to_string(),
                title: "Idea".to_string(),
                text: "Build local voice search.".to_string(),
                created_at: "2026-12-01T09:30:00Z".to_string(),
                duration_seconds: 4.0,
                word_count: 4,
                audio_path: None,
                tags: vec![],
            })
            .unwrap();
        let m_md = fs::read_to_string(&m_path).unwrap();
        assert!(m_md.contains("type: memo"));
        assert!(m_md.contains("Build local voice search."));
    }

    #[test]
    fn meeting_original_is_immutable_across_refinements_and_revert_works() {
        let tmp = TempDir::new().unwrap();
        let writer = ArchiveWriter::new(AppPaths::from_root(tmp.path()));

        let meeting = make_meeting("meet-42", "**Alice** (0:05)\nraw transcript words");
        let archived = writer.write_meeting(&meeting).unwrap();

        assert!(archived.markdown_path.exists());
        assert!(archived.original_path.exists());
        assert!(fs::metadata(&archived.original_path).unwrap().permissions().readonly());

        let original_before = fs::read_to_string(&archived.original_path).unwrap();
        assert!(original_before.contains("raw transcript words"));

        // Refine the meeting — `<id>.md` gets refined text, `<id>.original.md` stays untouched!
        let refined = writer
            .write_refined_meeting(
                &meeting,
                "**Alice** (0:05)\nPolished transcript words.",
                "Ollama · llama3.2",
            )
            .unwrap();
        let active_after = fs::read_to_string(&refined.markdown_path).unwrap();
        let original_after = fs::read_to_string(&refined.original_path).unwrap();
        assert!(active_after.contains("Polished transcript words."));
        assert!(active_after.contains("refined_by: \"Ollama · llama3.2\""));
        assert_eq!(original_before, original_after);

        // Revert restores original markdown to `<id>.md`.
        assert!(writer.revert_meeting_to_original("meet-42").unwrap());
        let reverted = writer.read_meeting_markdown("meet-42").unwrap().unwrap();
        assert_eq!(reverted, original_before);

        // Clear all unlocks and wipes cleanly.
        writer.clear_all().unwrap();
        assert!(!archived.original_path.exists());
        assert!(!archived.markdown_path.exists());
    }

    #[test]
    fn archive_skips_duplicate_action_items_when_enhanced_notes_has_checklists() {
        let tmp = TempDir::new().unwrap();
        let writer = ArchiveWriter::new(AppPaths::from_root(tmp.path()));

        let mut with_checks = make_meeting("meet-dup", "**Alice** (0:05)\nhello");
        with_checks.enhanced_notes = Some("## Next Steps\n\n- [ ] **Alice** — Send summary".to_string());
        with_checks.action_items = vec![crate::db::ActionItem {
            id: Some("a1".into()),
            text: "Send summary".into(),
            owner: Some("Alice".into()),
            due: None,
            done: false,
            seconds: Some(5.0),
        }];
        let path_with = writer.write_meeting(&with_checks).unwrap().markdown_path;
        let md_with = fs::read_to_string(path_with).unwrap();
        assert!(!md_with.contains("## Action Items"));
        assert!(md_with.contains("## Next Steps"));

        let mut without_checks = make_meeting("meet-nodup", "**Alice** (0:05)\nhello");
        without_checks.enhanced_notes = Some("## Overview\n\nBrief sync.".to_string());
        without_checks.action_items = with_checks.action_items.clone();
        let path_without = writer.write_meeting(&without_checks).unwrap().markdown_path;
        let md_without = fs::read_to_string(path_without).unwrap();
        assert!(md_without.contains("## Action Items"));
        assert!(md_without.contains("- [ ] Send summary — Alice"));
    }

    #[test]
    fn active_provisional_write_defers_immutable_original_until_finalized() {
        let tmp = TempDir::new().unwrap();
        let writer = ArchiveWriter::new(AppPaths::from_root(tmp.path()));

        let mut active = make_meeting("meet-live", "");
        active.active_jsonl_path = Some("live".to_string());
        active.transcript_md = None;
        let provisional_paths = writer.write_meeting(&active).unwrap();
        assert!(!provisional_paths.original_path.exists());

        let mut errored_empty = make_meeting("meet-live", "");
        errored_empty.active_jsonl_path = None;
        errored_empty.transcript_md = Some("   ".to_string());
        let empty_final_paths = writer.write_meeting(&errored_empty).unwrap();
        assert!(!empty_final_paths.original_path.exists());

        let finalized = make_meeting("meet-live", "**Alice** (0:05)\nFinal transcript words.");
        let final_paths = writer.write_meeting(&finalized).unwrap();
        assert!(final_paths.original_path.exists());
        let orig = fs::read_to_string(&final_paths.original_path).unwrap();
        assert!(orig.contains("Final transcript words."));
    }
}
