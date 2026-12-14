//! Level progression, daily streaks, and Insights metrics calculation.
//!
//! Mirrors `LevelSystem.swift`, `StatsTracker.swift`, `InsightsMetricsSnapshot.swift`,
//! and `WebUIBridge+Insights.swift` so WebUI receives exact field names and numbers.

use std::collections::{BTreeSet, HashMap};

use anyhow::Result;
use chrono::{DateTime, Datelike, Duration, NaiveDate, TimeZone, Utc};
use serde::{Deserialize, Serialize};

use crate::db::{DataStore, DictationRecord, MeetingRecord, MemoRecord};

// ---------------------------------------------------------------------------
// LevelSystem (exact 11 levels & word thresholds from LevelSystem.swift)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Level {
    pub name: &'static str,
    pub abbreviation: &'static str,
    pub min_words: u64,
    pub color: &'static str,
}

impl Level {
    /// HSB hue (0.0..=1.0) derived from the level's hex color, matching `LevelSystem.Level.hue`.
    pub fn hue(&self) -> f64 {
        hex_to_hue(self.color)
    }
}

/// WebUI `LevelColorOption` DTO matching `WebUI/src/bridge.ts:229-237`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LevelColorOption {
    pub index: usize,
    pub name: String,
    pub abbreviation: String,
    pub min_words: u64,
    pub hue: f64,
    pub hex: String,
    pub unlocked: bool,
}

/// 11 progression levels from Rookie (0 words) to Transcendent (1,000,000 words).
pub const LEVELS: [Level; 11] = [
    Level {
        name: "Rookie",
        abbreviation: "RK",
        min_words: 0,
        color: "#6B7280",
    },
    Level {
        name: "Talker",
        abbreviation: "TK",
        min_words: 100,
        color: "#3B82F6",
    },
    Level {
        name: "Chatterbox",
        abbreviation: "CB",
        min_words: 500,
        color: "#06B6D4",
    },
    Level {
        name: "Wordsmith",
        abbreviation: "WS",
        min_words: 1_000,
        color: "#10B981",
    },
    Level {
        name: "Narrator",
        abbreviation: "NR",
        min_words: 5_000,
        color: "#84CC16",
    },
    Level {
        name: "Orator",
        abbreviation: "OR",
        min_words: 10_000,
        color: "#EAB308",
    },
    Level {
        name: "Scribe",
        abbreviation: "SC",
        min_words: 25_000,
        color: "#F97316",
    },
    Level {
        name: "Voice Master",
        abbreviation: "VM",
        min_words: 50_000,
        color: "#EF4444",
    },
    Level {
        name: "Legend",
        abbreviation: "LG",
        min_words: 100_000,
        color: "#EC4899",
    },
    Level {
        name: "Mythic",
        abbreviation: "MT",
        min_words: 500_000,
        color: "#8B5CF6",
    },
    Level {
        name: "Transcendent",
        abbreviation: "TR",
        min_words: 1_000_000,
        color: "#F59E0B",
    },
];

/// Stateless level lookup matching `LevelSystem.swift`.
#[derive(Debug, Default, Clone, Copy)]
pub struct LevelSystem;

impl LevelSystem {
    pub fn levels(&self) -> &'static [Level] {
        &LEVELS
    }

    pub fn level_index_for(&self, total_words: u64) -> usize {
        LEVELS
            .iter()
            .rposition(|lvl| total_words >= lvl.min_words)
            .unwrap_or(0)
    }

    pub fn level_for(&self, total_words: u64) -> Level {
        LEVELS[self.level_index_for(total_words)]
    }

    pub fn next_level_for(&self, total_words: u64) -> Option<Level> {
        LEVELS
            .iter()
            .copied()
            .find(|lvl| total_words < lvl.min_words)
    }

    pub fn progress_for(&self, total_words: u64) -> f64 {
        let current = self.level_for(total_words);
        let Some(next) = self.next_level_for(total_words) else {
            return 1.0;
        };
        let range = next.min_words.saturating_sub(current.min_words);
        if range == 0 {
            return 1.0;
        }
        let earned = total_words.saturating_sub(current.min_words);
        (earned as f64 / range as f64).clamp(0.0, 1.0)
    }

    pub fn words_to_next_level(&self, total_words: u64) -> Option<u64> {
        self.next_level_for(total_words)
            .map(|next| next.min_words.saturating_sub(total_words))
    }

    pub fn did_level_up(&self, before: u64, after: u64) -> Option<Level> {
        let lvl_before = self.level_for(before);
        let lvl_after = self.level_for(after);
        if lvl_before == lvl_after {
            None
        } else {
            Some(lvl_after)
        }
    }

    pub fn level_colors(&self, total_words: u64) -> Vec<LevelColorOption> {
        let current_idx = self.level_index_for(total_words);
        LEVELS
            .iter()
            .enumerate()
            .map(|(idx, lvl)| LevelColorOption {
                index: idx,
                name: lvl.name.to_string(),
                abbreviation: lvl.abbreviation.to_string(),
                min_words: lvl.min_words,
                hue: lvl.hue(),
                hex: lvl.color.to_string(),
                unlocked: idx <= current_idx,
            })
            .collect()
    }
}

/// Converts a `#RRGGBB` hex color to HSB hue in `0.0..1.0` (matches `LevelSystem.swift:52-78`).
pub fn hex_to_hue(hex: &str) -> f64 {
    let cleaned = hex.trim().trim_start_matches('#');
    if cleaned.len() != 6 {
        return 0.6;
    }
    let Ok(value) = u32::from_str_radix(cleaned, 16) else {
        return 0.6;
    };
    let r = ((value >> 16) & 0xFF) as f64 / 255.0;
    let g = ((value >> 8) & 0xFF) as f64 / 255.0;
    let b = (value & 0xFF) as f64 / 255.0;

    let max_c = r.max(g).max(b);
    let min_c = r.min(g).min(b);
    let delta = max_c - min_c;
    if delta <= 0.0 {
        return 0.6;
    }

    let segment = if (max_c - r).abs() < f64::EPSILON {
        ((g - b) / delta) % 6.0
    } else if (max_c - g).abs() < f64::EPSILON {
        (b - r) / delta + 2.0
    } else {
        (r - g) / delta + 4.0
    };

    let mut degrees = segment * 60.0;
    if degrees < 0.0 {
        degrees += 360.0;
    }
    degrees / 360.0
}

// ---------------------------------------------------------------------------
// Daily streaks
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct StreakStats {
    pub streak_days: u64,
    pub longest_streak_days: u64,
}

/// Computes current active streak and longest historical streak from active calendar dates.
pub fn compute_streaks(active_dates: &BTreeSet<NaiveDate>, today: NaiveDate) -> StreakStats {
    if active_dates.is_empty() {
        return StreakStats::default();
    }

    let mut longest: u64 = 0;
    let mut current_run: u64 = 0;
    let mut prev: Option<NaiveDate> = None;

    for &day in active_dates {
        if let Some(p) = prev {
            if day == p + Duration::days(1) {
                current_run += 1;
            } else {
                current_run = 1;
            }
        } else {
            current_run = 1;
        }
        if current_run > longest {
            longest = current_run;
        }
        prev = Some(day);
    }

    // Current streak is alive if the user spoke today or yesterday.
    let anchor = if active_dates.contains(&today) {
        Some(today)
    } else if let Some(yesterday) = today.pred_opt() {
        if active_dates.contains(&yesterday) {
            Some(yesterday)
        } else {
            None
        }
    } else {
        None
    };

    let mut streak: u64 = 0;
    if let Some(mut cursor) = anchor {
        while active_dates.contains(&cursor) {
            streak += 1;
            match cursor.pred_opt() {
                Some(p) => cursor = p,
                None => break,
            }
        }
    }

    StreakStats {
        streak_days: streak,
        longest_streak_days: longest,
    }
}

// ---------------------------------------------------------------------------
// InsightsTimeRange & InsightsSnapshot DTOs (WebUI/src/bridge.ts:353-380)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum InsightsTimeRange {
    Today,
    Week,
    Month,
    #[default]
    AllTime,
}

impl InsightsTimeRange {
    /// Parses both WebUI bridge keys (`"Today"`, `"7D"`, `"30D"`, `"All"`)
    /// and canonical names (`"today"`, `"week"`, `"month"`, `"allTime"`).
    pub fn parse(raw: Option<&str>) -> Self {
        match raw.map(|s| s.trim().to_lowercase()).as_deref() {
            Some("today") => Self::Today,
            Some("7d") | Some("week") | Some("last7days") => Self::Week,
            Some("30d") | Some("month") | Some("last30days") => Self::Month,
            Some("all") | Some("alltime") | Some("all_time") | None => Self::AllTime,
            _ => Self::AllTime,
        }
    }

    /// Canonical string returned in `InsightsSnapshot.range` (matches `WebUI/src/bridge.ts:353`).
    pub fn as_bridge_str(&self) -> &'static str {
        match self {
            Self::Today => "Today",
            Self::Week => "7D",
            Self::Month => "30D",
            Self::AllTime => "All",
        }
    }

    /// Inclusive UTC start-of-day cutoff relative to `now`, or `None` for `AllTime`.
    pub fn start_date(&self, now: DateTime<Utc>) -> Option<DateTime<Utc>> {
        let start_of_today = start_of_utc_day(now);
        match self {
            Self::Today => Some(start_of_today),
            Self::Week => Some(start_of_today - Duration::days(6)),
            Self::Month => Some(start_of_today - Duration::days(29)),
            Self::AllTime => None,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct InsightsAppUsageDTO {
    pub id: String,
    pub app_name: String,
    pub bundle_id: String,
    pub dictation_count: usize,
    pub word_count: u64,
    pub duration_seconds: f64,
    pub share_of_speaking_time: f64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct InsightsMeetingAppUsageDTO {
    pub id: String,
    pub app_name: String,
    pub meeting_count: usize,
    pub duration_seconds: f64,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct InsightsDailyActivityDTO {
    pub day: String,
    pub label: String,
    pub speaking_seconds: f64,
    pub words: u64,
    pub dictations: usize,
    pub meetings: usize,
}

/// WebUI `InsightsSnapshot` DTO matching `WebUI/src/bridge.ts:355-380`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct InsightsSnapshot {
    pub range: String,
    pub total_dictations: usize,
    pub total_dictation_words: u64,
    pub total_dictation_seconds: f64,
    pub total_memos: usize,
    pub total_memo_words: u64,
    pub total_memo_seconds: f64,
    pub total_talking_seconds: f64,
    pub total_captured_words: u64,
    pub total_meetings: usize,
    pub total_meeting_words: u64,
    pub total_meeting_seconds: f64,
    pub average_words_per_minute: u64,
    pub estimated_minutes_saved: f64,
    pub streak_days: u64,
    pub longest_streak_days: u64,
    pub current_level_name: String,
    pub current_level_number: usize,
    pub level_progress: f64,
    pub words_to_next_level: Option<u64>,
    pub next_level_name: Option<String>,
    pub top_apps: Vec<InsightsAppUsageDTO>,
    pub meeting_apps: Vec<InsightsMeetingAppUsageDTO>,
    pub daily_activity: Vec<InsightsDailyActivityDTO>,
}

/// Builds an `InsightsSnapshot` directly from the SQLite `DataStore`.
pub fn build_insights_from_store(
    store: &DataStore,
    range: InsightsTimeRange,
) -> Result<InsightsSnapshot> {
    let dictations = store.list_dictations(None)?;
    let memos = store.list_memos(None)?;
    let meetings = store.list_meetings(None)?;
    Ok(build_insights_snapshot(
        &dictations,
        &memos,
        &meetings,
        range,
        Utc::now(),
    ))
}

/// Pure, deterministic `InsightsSnapshot` calculation matching `InsightsMetricsSnapshot.swift`
/// and `WebUIBridge+Insights.swift`.
pub fn build_insights_snapshot(
    dictations: &[DictationRecord],
    memos: &[MemoRecord],
    meetings: &[MeetingRecord],
    range: InsightsTimeRange,
    now: DateTime<Utc>,
) -> InsightsSnapshot {
    let cutoff = range.start_date(now);

    // Parse timestamps once and collect lifetime stats & active days for streaks/levels.
    let mut active_dates = BTreeSet::new();
    let mut lifetime_dictation_words: u64 = 0;

    let parsed_dictations: Vec<(&DictationRecord, Option<DateTime<Utc>>)> = dictations
        .iter()
        .map(|d| {
            let dt = parse_timestamp(&d.created_at);
            let words = d.word_count.max(0) as u64;
            lifetime_dictation_words += words;
            if let Some(t) = dt {
                if words > 0 {
                    active_dates.insert(t.date_naive());
                }
            }
            (d, dt)
        })
        .collect();

    let parsed_memos: Vec<(&MemoRecord, Option<DateTime<Utc>>)> = memos
        .iter()
        .map(|m| {
            let dt = parse_timestamp(&m.created_at);
            let words = memo_word_count(m);
            if let Some(t) = dt {
                if words > 0 {
                    active_dates.insert(t.date_naive());
                }
            }
            (m, dt)
        })
        .collect();

    let parsed_meetings: Vec<(&MeetingRecord, Option<DateTime<Utc>>)> = meetings
        .iter()
        .map(|m| {
            let dt = parse_timestamp(&m.started_at);
            if m.active_jsonl_path.is_none() {
                if let Some(t) = dt {
                    if m.word_count > 0 {
                        active_dates.insert(t.date_naive());
                    }
                }
            }
            (m, dt)
        })
        .collect();

    let filtered_dictations: Vec<&DictationRecord> = parsed_dictations
        .iter()
        .filter(|(_, dt)| match (cutoff, dt) {
            (None, _) => true,
            (Some(c), Some(t)) => *t >= c,
            (Some(_), None) => false,
        })
        .map(|(d, _)| *d)
        .collect();

    let filtered_memos: Vec<&MemoRecord> = parsed_memos
        .iter()
        .filter(|(_, dt)| match (cutoff, dt) {
            (None, _) => true,
            (Some(c), Some(t)) => *t >= c,
            (Some(_), None) => false,
        })
        .map(|(m, _)| *m)
        .collect();

    let completed_meetings: Vec<&MeetingRecord> = parsed_meetings
        .iter()
        .filter(|(m, dt)| {
            if m.active_jsonl_path.is_some() {
                return false;
            }
            match (cutoff, dt) {
                (None, _) => true,
                (Some(c), Some(t)) => *t >= c,
                (Some(_), None) => false,
            }
        })
        .map(|(m, _)| *m)
        .collect();

    let total_dictations = filtered_dictations.len();
    let total_dictation_words: u64 = filtered_dictations
        .iter()
        .map(|d| d.word_count.max(0) as u64)
        .sum();
    let total_dictation_seconds: f64 = filtered_dictations
        .iter()
        .map(|d| d.duration_seconds.max(0.0))
        .sum();

    let total_memos = filtered_memos.len();
    let total_memo_words: u64 = filtered_memos.iter().map(|m| memo_word_count(m)).sum();
    let total_memo_seconds: f64 = filtered_memos
        .iter()
        .map(|m| m.duration_seconds.max(0.0))
        .sum();

    let total_meetings = completed_meetings.len();
    let total_meeting_words: u64 = completed_meetings
        .iter()
        .map(|m| m.word_count.max(0) as u64)
        .sum();
    let total_meeting_seconds: f64 = completed_meetings
        .iter()
        .map(|m| m.duration_seconds.max(0.0))
        .sum();

    let total_talking_seconds = total_dictation_seconds + total_memo_seconds;
    let total_captured_words = total_dictation_words + total_memo_words + total_meeting_words;

    let spoken_words = total_dictation_words + total_memo_words;
    let average_words_per_minute = if total_talking_seconds > 0.0 && spoken_words > 0 {
        ((spoken_words as f64 / total_talking_seconds) * 60.0).round() as u64
    } else {
        0
    };

    // Standard 40 WPM typing baseline vs time spent speaking.
    let typing_minutes = spoken_words as f64 / 40.0;
    let speaking_minutes = total_talking_seconds / 60.0;
    let estimated_minutes_saved = (typing_minutes - speaking_minutes).max(0.0);

    // Per-app breakdown for dictations.
    struct AppBucket {
        app_name: String,
        bundle_id: String,
        count: usize,
        words: u64,
        duration: f64,
    }
    let mut app_buckets: HashMap<String, AppBucket> = HashMap::new();
    for entry in &filtered_dictations {
        let trimmed_name = entry.app_name.as_deref().unwrap_or("").trim();
        let trimmed_bundle = entry.bundle_id.as_deref().unwrap_or("").trim();
        let resolved_name = if trimmed_name.is_empty() {
            "Unknown App"
        } else {
            trimmed_name
        };
        let key = if trimmed_bundle.is_empty() {
            resolved_name.to_lowercase()
        } else {
            trimmed_bundle.to_lowercase()
        };
        let bucket = app_buckets.entry(key).or_insert_with(|| AppBucket {
            app_name: resolved_name.to_string(),
            bundle_id: trimmed_bundle.to_string(),
            count: 0,
            words: 0,
            duration: 0.0,
        });
        if bucket.app_name == "Unknown App" && resolved_name != "Unknown App" {
            bucket.app_name = resolved_name.to_string();
        }
        bucket.count += 1;
        bucket.words += entry.word_count.max(0) as u64;
        bucket.duration += entry.duration_seconds.max(0.0);
    }

    let total_tracked_duration: f64 = app_buckets.values().map(|b| b.duration).sum();
    let total_tracked_count = filtered_dictations.len().max(1);
    let mut top_apps: Vec<InsightsAppUsageDTO> = app_buckets
        .into_iter()
        .map(|(key, b)| {
            let share = if total_tracked_duration > 0.0 {
                b.duration / total_tracked_duration
            } else {
                b.count as f64 / total_tracked_count as f64
            };
            InsightsAppUsageDTO {
                id: key,
                app_name: b.app_name,
                bundle_id: b.bundle_id,
                dictation_count: b.count,
                word_count: b.words,
                duration_seconds: b.duration,
                share_of_speaking_time: share.clamp(0.0, 1.0),
            }
        })
        .collect();
    top_apps.sort_by(|a, b| {
        b.duration_seconds
            .total_cmp(&a.duration_seconds)
            .then_with(|| b.dictation_count.cmp(&a.dictation_count))
            .then_with(|| a.app_name.to_lowercase().cmp(&b.app_name.to_lowercase()))
    });

    // Meeting app breakdown.
    struct MeetingBucket {
        app_name: String,
        count: usize,
        duration: f64,
    }
    let mut meeting_buckets: HashMap<String, MeetingBucket> = HashMap::new();
    for m in &completed_meetings {
        let trimmed = m.app_name.as_deref().unwrap_or("").trim();
        let resolved_name = if trimmed.is_empty() {
            "In-person / Other"
        } else {
            trimmed
        };
        let key = resolved_name.to_lowercase();
        let bucket = meeting_buckets.entry(key).or_insert_with(|| MeetingBucket {
            app_name: resolved_name.to_string(),
            count: 0,
            duration: 0.0,
        });
        bucket.count += 1;
        bucket.duration += m.duration_seconds.max(0.0);
    }
    let mut meeting_apps: Vec<InsightsMeetingAppUsageDTO> = meeting_buckets
        .into_iter()
        .map(|(key, b)| InsightsMeetingAppUsageDTO {
            id: key,
            app_name: b.app_name,
            meeting_count: b.count,
            duration_seconds: b.duration,
        })
        .collect();
    meeting_apps.sort_by(|a, b| {
        b.duration_seconds
            .total_cmp(&a.duration_seconds)
            .then_with(|| b.meeting_count.cmp(&a.meeting_count))
            .then_with(|| a.app_name.to_lowercase().cmp(&b.app_name.to_lowercase()))
    });

    // Trailing 7 days daily talking activity.
    let start_of_today = start_of_utc_day(now);
    let mut daily_activity = Vec::with_capacity(7);
    for day_offset in -6..=0 {
        let day_start = start_of_today + Duration::days(day_offset);
        let day_end = day_start + Duration::days(1);

        let mut day_speaking_seconds = 0.0;
        let mut day_words = 0u64;
        let mut day_dictations = 0usize;
        for (d, dt) in &parsed_dictations {
            if let Some(t) = dt {
                if *t >= day_start && *t < day_end {
                    day_speaking_seconds += d.duration_seconds.max(0.0);
                    day_words += d.word_count.max(0) as u64;
                    day_dictations += 1;
                }
            }
        }
        for (m, dt) in &parsed_memos {
            if let Some(t) = dt {
                if *t >= day_start && *t < day_end {
                    day_speaking_seconds += m.duration_seconds.max(0.0);
                    day_words += memo_word_count(m);
                }
            }
        }
        let mut day_meetings = 0usize;
        for (m, dt) in &parsed_meetings {
            if m.active_jsonl_path.is_none() {
                if let Some(t) = dt {
                    if *t >= day_start && *t < day_end {
                        day_meetings += 1;
                    }
                }
            }
        }

        daily_activity.push(InsightsDailyActivityDTO {
            day: day_start.to_rfc3339(),
            label: day_start.weekday().to_string(),
            speaking_seconds: day_speaking_seconds,
            words: day_words,
            dictations: day_dictations,
            meetings: day_meetings,
        });
    }

    let streaks = compute_streaks(&active_dates, now.date_naive());
    let level_system = LevelSystem;
    let current_level = level_system.level_for(lifetime_dictation_words);
    let current_idx = level_system.level_index_for(lifetime_dictation_words);

    InsightsSnapshot {
        range: range.as_bridge_str().to_string(),
        total_dictations,
        total_dictation_words,
        total_dictation_seconds,
        total_memos,
        total_memo_words,
        total_memo_seconds,
        total_talking_seconds,
        total_captured_words,
        total_meetings,
        total_meeting_words,
        total_meeting_seconds,
        average_words_per_minute,
        estimated_minutes_saved,
        streak_days: streaks.streak_days,
        longest_streak_days: streaks.longest_streak_days,
        current_level_name: current_level.name.to_string(),
        current_level_number: current_idx + 1,
        level_progress: level_system.progress_for(lifetime_dictation_words),
        words_to_next_level: level_system.words_to_next_level(lifetime_dictation_words),
        next_level_name: level_system
            .next_level_for(lifetime_dictation_words)
            .map(|l| l.name.to_string()),
        top_apps,
        meeting_apps,
        daily_activity,
    }
}

fn memo_word_count(m: &MemoRecord) -> u64 {
    if m.word_count > 0 {
        m.word_count as u64
    } else {
        m.text.split_whitespace().count() as u64
    }
}

fn parse_timestamp(raw: &str) -> Option<DateTime<Utc>> {
    DateTime::parse_from_rfc3339(raw)
        .ok()
        .map(|dt| dt.with_timezone(&Utc))
}

fn start_of_utc_day(dt: DateTime<Utc>) -> DateTime<Utc> {
    Utc.with_ymd_and_hms(dt.year(), dt.month(), dt.day(), 0, 0, 0)
        .single()
        .unwrap_or(dt)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashMap;

    #[test]
    fn level_system_thresholds_progress_and_level_up() {
        let sys = LevelSystem;
        assert_eq!(sys.level_for(0).name, "Rookie");
        assert_eq!(sys.level_for(99).name, "Rookie");
        assert_eq!(sys.level_for(100).name, "Talker");
        assert_eq!(sys.level_for(500).name, "Chatterbox");
        assert_eq!(sys.level_for(1_000).name, "Wordsmith");
        assert_eq!(sys.level_for(5_000).name, "Narrator");
        assert_eq!(sys.level_for(10_000).name, "Orator");
        assert_eq!(sys.level_for(25_000).name, "Scribe");
        assert_eq!(sys.level_for(50_000).name, "Voice Master");
        assert_eq!(sys.level_for(100_000).name, "Legend");
        assert_eq!(sys.level_for(500_000).name, "Mythic");
        assert_eq!(sys.level_for(1_000_000).name, "Transcendent");
        assert_eq!(sys.level_for(2_500_000).name, "Transcendent");

        assert!((sys.progress_for(50) - 0.5).abs() < 1e-9);
        assert_eq!(sys.words_to_next_level(50), Some(50));
        assert_eq!(sys.words_to_next_level(1_000_000), None);
        assert!((sys.progress_for(1_000_000) - 1.0).abs() < 1e-9);
        assert_eq!(sys.did_level_up(90, 110).map(|l| l.name), Some("Talker"));
        assert_eq!(sys.did_level_up(110, 150), None);

        let colors = sys.level_colors(600);
        assert_eq!(colors.len(), 11);
        assert!(colors[0].unlocked && colors[1].unlocked && colors[2].unlocked);
        assert!(!colors[3].unlocked);
        assert!(colors[1].hue >= 0.0 && colors[1].hue <= 1.0);
    }

    #[test]
    fn streaks_handle_active_yesterday_and_longest_historical() {
        let today = NaiveDate::from_ymd_opt(2026, 12, 1).unwrap();
        let dates = BTreeSet::from([
            NaiveDate::from_ymd_opt(2026, 11, 10).unwrap(),
            NaiveDate::from_ymd_opt(2026, 11, 11).unwrap(),
            NaiveDate::from_ymd_opt(2026, 11, 12).unwrap(),
            NaiveDate::from_ymd_opt(2026, 11, 13).unwrap(),
            NaiveDate::from_ymd_opt(2026, 11, 29).unwrap(),
            NaiveDate::from_ymd_opt(2026, 11, 30).unwrap(),
        ]);
        let stats = compute_streaks(&dates, today);
        assert_eq!(stats.streak_days, 2);
        assert_eq!(stats.longest_streak_days, 4);
    }

    #[test]
    fn insights_snapshot_filters_across_today_week_month_all_time() {
        let now = Utc.with_ymd_and_hms(2026, 12, 1, 15, 0, 0).unwrap();
        let make_dict = |id: &str, days_ago: i64, words: i64, secs: f64, app: &str| {
            DictationRecord {
                id: id.to_string(),
                title: String::new(),
                text: "sample".to_string(),
                raw_text: None,
                created_at: (now - Duration::days(days_ago)).to_rfc3339(),
                app_name: Some(app.to_string()),
                bundle_id: Some(format!("{}.exe", app.to_lowercase())),
                url: None,
                duration_seconds: secs,
                word_count: words,
                folder_path: None,
                audio_path: None,
                tags: vec![],
                context_json: None,
                mode: "dictation".to_string(),
                external_id: None,
            }
        };

        let dictations = vec![
            make_dict("d1", 0, 120, 60.0, "Slack"),
            make_dict("d2", 3, 200, 120.0, "VS Code"),
            make_dict("d3", 15, 300, 150.0, "Slack"),
            make_dict("d4", 45, 500, 240.0, "Outlook"),
        ];
        let memos = vec![MemoRecord {
            id: "m1".to_string(),
            title: "Note".to_string(),
            text: "one two three four".to_string(),
            created_at: now.to_rfc3339(),
            duration_seconds: 10.0,
            word_count: 4,
            audio_path: None,
            tags: vec![],
        }];
        let meetings = vec![MeetingRecord {
            id: "mt1".to_string(),
            title: "Sync".to_string(),
            started_at: now.to_rfc3339(),
            ended_at: None,
            scheduled_start: None,
            scheduled_end: None,
            duration_seconds: 900.0,
            word_count: 800,
            app_name: Some("Zoom".to_string()),
            conferencing_url: None,
            organizer: None,
            calendar_name: None,
            location: None,
            calendar_account: None,
            is_recurring: false,
            summary: None,
            enhanced_notes: None,
            user_notes: None,
            post_meeting_notes: None,
            action_items: vec![],
            bookmarks: vec![],
            people: vec![],
            transcript_md: None,
            refined_transcript_md: None,
            speaker_aliases: HashMap::new(),
            has_audio: false,
            audio_path: None,
            folder_id: None,
            pinned: false,
            template_id: None,
            active_jsonl_path: None,
            tags: vec![],
            enhanced_notes_engine: None,
            calendar_event_id: None,
            screen_scenes: Vec::new(),
        }];

        let today = build_insights_snapshot(&dictations, &memos, &meetings, InsightsTimeRange::Today, now);
        assert_eq!(today.range, "Today");
        assert_eq!(today.total_dictations, 1);
        assert_eq!(today.total_dictation_words, 120);
        assert_eq!(today.total_memos, 1);
        assert_eq!(today.total_meetings, 1);
        assert_eq!(today.daily_activity.len(), 7);
        // Lifetime dictation words = 1120 -> Wordsmith (level 4)
        assert_eq!(today.current_level_name, "Wordsmith");
        assert_eq!(today.current_level_number, 4);

        let week = build_insights_snapshot(&dictations, &memos, &meetings, InsightsTimeRange::Week, now);
        assert_eq!(week.range, "7D");
        assert_eq!(week.total_dictations, 2);

        let month = build_insights_snapshot(&dictations, &memos, &meetings, InsightsTimeRange::Month, now);
        assert_eq!(month.range, "30D");
        assert_eq!(month.total_dictations, 3);

        let all = build_insights_snapshot(&dictations, &memos, &meetings, InsightsTimeRange::AllTime, now);
        assert_eq!(all.range, "All");
        assert_eq!(all.total_dictations, 4);
        assert_eq!(all.top_apps[0].app_name, "Outlook");
        assert_eq!(all.meeting_apps[0].app_name, "Zoom");
    }
}
