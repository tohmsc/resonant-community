use chrono::{DateTime, Local, NaiveDate, NaiveDateTime, NaiveTime, TimeZone, Utc};
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::SystemTime;
#[cfg(test)]
use std::sync::atomic::{AtomicUsize, Ordering};

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct CalendarAccountInfo {
    pub title: String,
    pub kind: String, // "google" | "icloud" | "exchange" | "local" | "other"
    pub calendars: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct CalendarEvent {
    pub id: String,
    pub title: String,
    pub start: String,
    pub end: String,
    pub url: Option<String>,
    pub organizer: Option<String>,
    pub location: Option<String>,
    pub calendar_name: Option<String>,
    pub attendees: usize,
    pub attendee_names: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct CalendarState {
    pub status: String, // "authorized" | "notDetermined" | "denied"
    pub accounts: Vec<CalendarAccountInfo>,
    pub events_today: usize,
}

#[derive(Debug, Clone, PartialEq, Eq, Hash)]
struct IcsFileCacheKey {
    path: PathBuf,
    modified: Option<SystemTime>,
    size: u64,
    date: NaiveDate,
}

pub struct CalendarProvider {
    calendars_dir: PathBuf,
    cache: Mutex<HashMap<IcsFileCacheKey, Vec<CalendarEvent>>>,
    #[cfg(test)]
    parse_count: AtomicUsize,
}

impl CalendarProvider {
    pub fn new(calendars_dir: PathBuf) -> Self {
        Self {
            calendars_dir,
            cache: Mutex::new(HashMap::new()),
            #[cfg(test)]
            parse_count: AtomicUsize::new(0),
        }
    }

    pub fn load_state(&self, use_calendar_hints: bool) -> CalendarState {
        self.load_state_excluding(use_calendar_hints, &[])
    }

    pub fn load_state_excluding(
        &self,
        use_calendar_hints: bool,
        hidden_event_ids: &[String],
    ) -> CalendarState {
        let events_today = if use_calendar_hints {
            self.todays_events()
                .into_iter()
                .filter(|ev| !hidden_event_ids.iter().any(|id| id == &ev.id))
                .count()
        } else {
            0
        };
        let accounts = self.discover_accounts();
        CalendarState {
            status: if use_calendar_hints {
                "authorized".to_string()
            } else {
                "notDetermined".to_string()
            },
            accounts,
            events_today,
        }
    }

    pub fn discover_accounts(&self) -> Vec<CalendarAccountInfo> {
        let mut count = 0usize;
        if let Ok(entries) = std::fs::read_dir(&self.calendars_dir) {
            count = entries
                .flatten()
                .filter(|e| e.path().extension().is_some_and(|x| x.eq_ignore_ascii_case("ics")))
                .count();
        }
        if count == 0 {
            return vec![];
        }
        vec![CalendarAccountInfo {
            title: "Local ICS Calendars".to_string(),
            kind: "local".to_string(),
            calendars: count,
        }]
    }

    pub fn todays_events(&self) -> Vec<CalendarEvent> {
        let today = Local::now().date_naive();
        self.events_on_date(today)
    }

    pub fn events_on_date(&self, date: NaiveDate) -> Vec<CalendarEvent> {
        let Ok(entries) = std::fs::read_dir(&self.calendars_dir) else {
            return Vec::new();
        };
        let mut seen_paths = HashSet::new();
        let mut out = Vec::new();
        for entry in entries.flatten() {
            let path = entry.path();
            if !path.extension().is_some_and(|x| x.eq_ignore_ascii_case("ics")) {
                continue;
            }
            seen_paths.insert(path.clone());
            let meta = std::fs::metadata(&path).ok();
            let modified = meta.as_ref().and_then(|m| m.modified().ok());
            let size = meta.as_ref().map(|m| m.len()).unwrap_or(0);
            let cache_key = modified.map(|_| IcsFileCacheKey {
                path: path.clone(),
                modified,
                size,
                date,
            });
            if let Some(ref key) = cache_key {
                if let Ok(cache) = self.cache.lock() {
                    if let Some(cached) = cache.get(key) {
                        out.extend(cached.iter().cloned());
                        continue;
                    }
                }
            }
            if let Ok(raw) = std::fs::read_to_string(&path) {
                let cal_name = path
                    .file_stem()
                    .and_then(|s| s.to_str())
                    .map(String::from);
                #[cfg(test)]
                self.parse_count.fetch_add(1, Ordering::SeqCst);
                let parsed = parse_ics_events_for_date(&raw, date, cal_name.as_deref());
                if let Some(key) = cache_key {
                    if let Ok(mut cache) = self.cache.lock() {
                        cache.retain(|k, _| !(k.path == path && k.date == date));
                        cache.insert(key, parsed.clone());
                    }
                }
                out.extend(parsed);
            }
        }
        if let Ok(mut cache) = self.cache.lock() {
            cache.retain(|k, _| seen_paths.contains(&k.path));
            if cache.len() > 256 {
                cache.retain(|k, _| k.date == date);
            }
        }
        out.sort_by(|a, b| a.start.cmp(&b.start));
        out
    }

    pub fn ensure_dir(&self) -> std::io::Result<()> {
        std::fs::create_dir_all(&self.calendars_dir)
    }

    pub fn calendars_dir(&self) -> &Path {
        &self.calendars_dir
    }
}

/// Unfolds RFC 5545 folded lines and extracts VEVENT entries occurring on `target_date`.
pub fn parse_ics_events_for_date(
    raw: &str,
    target_date: NaiveDate,
    calendar_name: Option<&str>,
) -> Vec<CalendarEvent> {
    let unfolded = raw.replace("\r\n ", "").replace("\n ", "").replace("\r\n\t", "").replace("\n\t", "");
    let mut events = Vec::new();
    let mut in_event = false;
    let mut uid = String::new();
    let mut summary = String::new();
    let mut dtstart = String::new();
    let mut dtend = String::new();
    let mut location = String::new();
    let mut description = String::new();
    let mut organizer = String::new();
    let mut url_prop = String::new();
    let mut attendees = Vec::new();

    for line in unfolded.lines() {
        let trimmed = line.trim();
        if trimmed == "BEGIN:VEVENT" {
            in_event = true;
            uid.clear();
            summary.clear();
            dtstart.clear();
            dtend.clear();
            location.clear();
            description.clear();
            organizer.clear();
            url_prop.clear();
            attendees.clear();
            continue;
        }
        if trimmed == "END:VEVENT" && in_event {
            in_event = false;
            if let Some((start_dt, end_dt)) = parse_event_range(&dtstart, &dtend) {
                if start_dt.with_timezone(&Local).date_naive() == target_date {
                    let join_url = extract_conferencing_url(&[&url_prop, &location, &description]);
                    let clean_title = if summary.trim().is_empty() {
                        "Meeting".to_string()
                    } else {
                        summary.trim().to_string()
                    };
                    let id = if uid.is_empty() {
                        format!("ics_{}_{}", clean_title, start_dt.timestamp())
                    } else {
                        format!("{}@{}", uid.trim(), start_dt.timestamp())
                    };
                    events.push(CalendarEvent {
                        id,
                        title: clean_title,
                        start: start_dt.to_rfc3339(),
                        end: end_dt.to_rfc3339(),
                        url: join_url,
                        organizer: non_empty(&organizer),
                        location: non_empty(&location),
                        calendar_name: calendar_name.map(String::from),
                        attendees: attendees.len(),
                        attendee_names: attendees.clone(),
                    });
                }
            }
            continue;
        }
        if !in_event {
            continue;
        }
        if let Some((key_full, val)) = trimmed.split_once(':') {
            let key = key_full.split(';').next().unwrap_or(key_full).to_ascii_uppercase();
            match key.as_str() {
                "UID" => uid = val.to_string(),
                "SUMMARY" => summary = unescape_ics(val),
                "DTSTART" => dtstart = val.to_string(),
                "DTEND" => dtend = val.to_string(),
                "LOCATION" => location = unescape_ics(val),
                "DESCRIPTION" => description = unescape_ics(val),
                "URL" => url_prop = val.trim().to_string(),
                "ORGANIZER" => organizer = extract_cn_or_email(key_full, val),
                "ATTENDEE" => {
                    let name = extract_cn_or_email(key_full, val);
                    if !name.is_empty() {
                        attendees.push(name);
                    }
                }
                _ => {}
            }
        }
    }
    events
}

fn non_empty(s: &str) -> Option<String> {
    let t = s.trim();
    if t.is_empty() { None } else { Some(t.to_string()) }
}

fn unescape_ics(s: &str) -> String {
    s.replace("\\n", "\n")
        .replace("\\,", ",")
        .replace("\\;", ";")
        .replace("\\\\", "\\")
}

fn extract_cn_or_email(key_full: &str, val: &str) -> String {
    for param in key_full.split(';').skip(1) {
        if let Some(cn) = param.strip_prefix("CN=").or_else(|| param.strip_prefix("cn=")) {
            let trimmed = cn.trim().trim_matches('"');
            if !trimmed.is_empty() {
                return trimmed.to_string();
            }
        }
    }
    val.trim().trim_start_matches("mailto:").trim_start_matches("MAILTO:").to_string()
}

fn parse_event_range(start_raw: &str, end_raw: &str) -> Option<(DateTime<Utc>, DateTime<Utc>)> {
    let start = parse_ics_datetime(start_raw)?;
    let end = parse_ics_datetime(end_raw).unwrap_or_else(|| start + chrono::Duration::minutes(30));
    Some((start, end))
}

fn parse_ics_datetime(raw: &str) -> Option<DateTime<Utc>> {
    let s = raw.trim();
    if s.ends_with('Z') {
        let naive = NaiveDateTime::parse_from_str(s, "%Y%m%dT%H%M%SZ").ok()?;
        return Some(DateTime::<Utc>::from_naive_utc_and_offset(naive, Utc));
    }
    if let Ok(naive) = NaiveDateTime::parse_from_str(s, "%Y%m%dT%H%M%S") {
        let local_dt = Local.from_local_datetime(&naive).earliest()?;
        return Some(local_dt.with_timezone(&Utc));
    }
    if let Ok(d) = NaiveDate::parse_from_str(s, "%Y%m%d") {
        let naive = d.and_time(NaiveTime::from_hms_opt(9, 0, 0)?);
        let local_dt = Local.from_local_datetime(&naive).earliest()?;
        return Some(local_dt.with_timezone(&Utc));
    }
    None
}

fn extract_conferencing_url(fields: &[&str]) -> Option<String> {
    let domains = ["zoom.us", "meet.google.com", "teams.microsoft.com", "webex.com", "whereby.com"];
    for f in fields {
        for tok in f.split_whitespace() {
            let clean = tok.trim_matches(|c: char| matches!(c, '<' | '>' | '(' | ')' | '[' | ']' | ',' | ';'));
            if clean.starts_with("https://") {
                if domains.iter().any(|d| clean.contains(d)) || f == &fields[0] {
                    return Some(clean.to_string());
                }
            }
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_ics_event_with_meet_url_and_attendees() {
        let today = Local::now().date_naive();
        let dstr = today.format("%Y%m%d").to_string();
        let ics = format!(
            "BEGIN:VCALENDAR\r\nBEGIN:VEVENT\r\nUID:abc-1\r\nSUMMARY:Design Sync\r\nDTSTART:{dstr}T140000\r\nDTEND:{dstr}T143000\r\nLOCATION:https://meet.google.com/aaa-bbbb-ccc\r\nATTENDEE;CN=Maya Patel:mailto:maya@example.com\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n"
        );
        let events = parse_ics_events_for_date(&ics, today, Some("Work"));
        assert_eq!(events.len(), 1);
        assert_eq!(events[0].title, "Design Sync");
        assert_eq!(events[0].url.as_deref(), Some("https://meet.google.com/aaa-bbbb-ccc"));
        assert_eq!(events[0].attendee_names, vec!["Maya Patel".to_string()]);
    }

    #[test]
    fn caches_unchanged_ics_files_and_invalidates_on_change_or_delete() {
        let tmp = tempfile::tempdir().unwrap();
        let cal_dir = tmp.path().join("calendars");
        std::fs::create_dir_all(&cal_dir).unwrap();
        let provider = CalendarProvider::new(cal_dir.clone());

        let today = Local::now().date_naive();
        let tomorrow = today.succ_opt().unwrap();
        let dstr = today.format("%Y%m%d").to_string();
        let ics_path = cal_dir.join("Work.ics");

        let ics_v1 = format!(
            "BEGIN:VCALENDAR\r\nBEGIN:VEVENT\r\nUID:evt-1\r\nSUMMARY:Design Sync\r\nDTSTART:{dstr}T140000\r\nDTEND:{dstr}T143000\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n"
        );
        std::fs::write(&ics_path, &ics_v1).unwrap();

        let first = provider.events_on_date(today);
        let second = provider.events_on_date(today);
        assert_eq!(first, second);
        assert_eq!(first.len(), 1);
        assert_eq!(first[0].title, "Design Sync");
        assert_eq!(provider.parse_count.load(Ordering::SeqCst), 1);

        // A different date parses for that date without evicting today's cached entry.
        let other_day = provider.events_on_date(tomorrow);
        assert!(other_day.is_empty());
        assert_eq!(provider.parse_count.load(Ordering::SeqCst), 2);
        let third = provider.events_on_date(today);
        assert_eq!(third, first);
        assert_eq!(provider.parse_count.load(Ordering::SeqCst), 2);

        // Changing content (length/mtime) invalidates the cached entry.
        let ics_v2 = format!(
            "BEGIN:VCALENDAR\r\nBEGIN:VEVENT\r\nUID:evt-1\r\nSUMMARY:Updated Design Sync Meeting\r\nDTSTART:{dstr}T140000\r\nDTEND:{dstr}T143000\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n"
        );
        std::fs::write(&ics_path, &ics_v2).unwrap();
        let updated = provider.events_on_date(today);
        assert_eq!(updated.len(), 1);
        assert_eq!(updated[0].title, "Updated Design Sync Meeting");
        assert_eq!(provider.parse_count.load(Ordering::SeqCst), 3);

        // Deleting the file clears stale cached events.
        std::fs::remove_file(&ics_path).unwrap();
        let after_delete = provider.events_on_date(today);
        assert!(after_delete.is_empty());
        assert!(provider.cache.lock().unwrap().is_empty());
    }
}
