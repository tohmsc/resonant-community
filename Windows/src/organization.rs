//! Folders, tags, sidebar ordering, people/company aggregation, and smart suggestions.
//!
//! Mirrors `WebUIBridge+Organization.swift`, `OrganizationSuggester.swift`,
//! `SidebarOrderStore.swift`, `TagStore.swift`, and `MeetingFolder.swift`.

use std::cmp::Ordering;
use std::collections::{HashMap, HashSet};
use std::fmt;

use chrono::Utc;
use rusqlite::Connection;
use serde::{Deserialize, Serialize};
use url::Url;
use uuid::Uuid;

use crate::db::{
    CompanyProfileRecord, DataStore, FilingRuleRecord, FolderRecord, MeetingAutoFileMeta, Person,
    SidebarOrderRow, add_dismissed_person_link_conn, add_dismissed_rule_offer_conn, batch_set_meeting_folders_conn, delete_company_profile_conn,
    delete_folder_full_conn, get_meeting_conn, list_company_profiles_conn,
    list_dismissed_filing_suggestions_conn, list_dismissed_person_links_conn,
    list_dismissed_rule_offers_conn, list_filing_rules_conn, list_folders_conn,
    list_hidden_companies_conn, list_meeting_autofile_meta_conn, list_meetings_conn,
    list_person_profiles_conn, list_removed_built_in_folders_conn, list_sidebar_order_rows_conn,
    list_table_item_tags_conn, remove_dismissed_person_link_conn,
    remove_dismissed_rule_offer_conn, replace_filing_rules_conn, replace_hidden_companies_conn,
    update_table_item_tags_conn, upsert_company_profile_conn, upsert_folder_conn,
    upsert_sidebar_order_row_conn,
};
use crate::person_merges::{PersonAliasIndex, normalized_person_key, person_key_variants};

// ---------------------------------------------------------------------------
// OrganizationError (exact messages from WebUIBridge+Organization.swift:52-72)
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum OrganizationError {
    EmptyName,
    DuplicateName(String),
    UnknownFolder,
    NotAMeeting,
    SaveFailed,
    InvalidSidebarOrder,
    UnknownTag,
    InvalidRule,
}

impl fmt::Display for OrganizationError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::EmptyName => write!(f, "Give the folder a name."),
            Self::DuplicateName(name) => write!(f, "A folder called “{name}” already exists."),
            Self::UnknownFolder => write!(f, "That folder no longer exists."),
            Self::NotAMeeting => {
                write!(f, "Only meetings go in folders. Use tags for memos and dictations.")
            }
            Self::SaveFailed => write!(f, "Couldn’t save that change. Try again."),
            Self::InvalidSidebarOrder => write!(f, "Couldn’t update sidebar order."),
            Self::UnknownTag => write!(f, "That tag is no longer used."),
            Self::InvalidRule => write!(f, "Invalid filing rule."),
        }
    }
}

impl std::error::Error for OrganizationError {}

// ---------------------------------------------------------------------------
// WebUI DTOs matching WebUI/src/bridge.ts:115-178
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum SidebarSection {
    Folders,
    Companies,
    People,
    Tags,
}

impl SidebarSection {
    pub fn as_str(&self) -> &'static str {
        match self {
            Self::Folders => "folders",
            Self::Companies => "companies",
            Self::People => "people",
            Self::Tags => "tags",
        }
    }

    pub fn parse(raw: &str) -> Option<Self> {
        match raw {
            "folders" => Some(Self::Folders),
            "companies" => Some(Self::Companies),
            "people" => Some(Self::People),
            "tags" => Some(Self::Tags),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum SidebarSortMode {
    Az,
    Recent,
    Count,
    Custom,
}

impl SidebarSortMode {
    pub fn as_str(&self) -> &'static str {
        match self {
            Self::Az => "az",
            Self::Recent => "recent",
            Self::Count => "count",
            Self::Custom => "custom",
        }
    }

    pub fn parse(raw: &str) -> Option<Self> {
        match raw {
            "az" => Some(Self::Az),
            "recent" => Some(Self::Recent),
            "count" => Some(Self::Count),
            "custom" => Some(Self::Custom),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SidebarSortModes {
    pub folders: SidebarSortMode,
    pub companies: SidebarSortMode,
    pub people: SidebarSortMode,
    pub tags: SidebarSortMode,
}

impl Default for SidebarSortModes {
    fn default() -> Self {
        Self {
            folders: SidebarSortMode::Az,
            companies: SidebarSortMode::Az,
            people: SidebarSortMode::Count,
            tags: SidebarSortMode::Count,
        }
    }
}

impl SidebarSortModes {
    pub fn get(&self, section: SidebarSection) -> SidebarSortMode {
        match section {
            SidebarSection::Folders => self.folders,
            SidebarSection::Companies => self.companies,
            SidebarSection::People => self.people,
            SidebarSection::Tags => self.tags,
        }
    }

    pub fn set(&mut self, section: SidebarSection, mode: SidebarSortMode) {
        match section {
            SidebarSection::Folders => self.folders = mode,
            SidebarSection::Companies => self.companies = mode,
            SidebarSection::People => self.people = mode,
            SidebarSection::Tags => self.tags = mode,
        }
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SidebarCustomOrders {
    pub folders: Vec<String>,
    pub companies: Vec<String>,
    pub people: Vec<String>,
    pub tags: Vec<String>,
}

impl SidebarCustomOrders {
    pub fn get(&self, section: SidebarSection) -> &[String] {
        match section {
            SidebarSection::Folders => &self.folders,
            SidebarSection::Companies => &self.companies,
            SidebarSection::People => &self.people,
            SidebarSection::Tags => &self.tags,
        }
    }

    pub fn set(&mut self, section: SidebarSection, order: Vec<String>) {
        match section {
            SidebarSection::Folders => self.folders = order,
            SidebarSection::Companies => self.companies = order,
            SidebarSection::People => self.people = order,
            SidebarSection::Tags => self.tags = order,
        }
    }
}

#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SidebarHiddenItems {
    pub companies: Vec<String>,
    pub people: Vec<String>,
}

impl SidebarHiddenItems {
    pub fn get(&self, section: SidebarSection) -> Option<&[String]> {
        match section {
            SidebarSection::Companies => Some(&self.companies),
            SidebarSection::People => Some(&self.people),
            SidebarSection::Folders | SidebarSection::Tags => None,
        }
    }
}

/// WebUI `SidebarOrder` DTO matching `WebUI/src/bridge.ts:128-133`.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SidebarOrderSnapshot {
    pub sort: SidebarSortModes,
    pub custom_order: SidebarCustomOrders,
    pub hidden: SidebarHiddenItems,
}

/// Maximum UTF-8 byte length accepted for a normalized folder emoji (fits 35-byte multi-skin-tone ZWJ sequences).
const MAX_FOLDER_EMOJI_BYTES: usize = 40;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FolderEmojiUpdate {
    Keep,
    Set(Option<String>),
}

fn is_regional_indicator(ch: char) -> bool {
    (0x1F1E6..=0x1F1FF).contains(&(ch as u32))
}

fn is_skin_tone_modifier(ch: char) -> bool {
    (0x1F3FB..=0x1F3FF).contains(&(ch as u32))
}

fn is_unicode_emoji_non_ascii(ch: char) -> bool {
    let cp = ch as u32;
    matches!(
        cp,
        0xA9 | 0xAE
            | 0x203C
            | 0x2049
            | 0x2122
            | 0x2139
            | 0x2194..=0x2199
            | 0x21A9..=0x21AA
            | 0x231A..=0x231B
            | 0x2328
            | 0x23CF
            | 0x23E9..=0x23F3
            | 0x23F8..=0x23FA
            | 0x24C2
            | 0x25AA..=0x25AB
            | 0x25B6
            | 0x25C0
            | 0x25FB..=0x25FE
            | 0x2600..=0x2604
            | 0x260E
            | 0x2611
            | 0x2614..=0x2615
            | 0x2618
            | 0x261D
            | 0x2620
            | 0x2622..=0x2623
            | 0x2626
            | 0x262A
            | 0x262E..=0x262F
            | 0x2638..=0x263A
            | 0x2640
            | 0x2642
            | 0x2648..=0x2653
            | 0x265F..=0x2660
            | 0x2663
            | 0x2665..=0x2666
            | 0x2668
            | 0x267B
            | 0x267E..=0x267F
            | 0x2692..=0x2697
            | 0x2699
            | 0x269B..=0x269C
            | 0x26A0..=0x26A1
            | 0x26A7
            | 0x26AA..=0x26AB
            | 0x26B0..=0x26B1
            | 0x26BD..=0x26BE
            | 0x26C4..=0x26C5
            | 0x26C8
            | 0x26CE..=0x26CF
            | 0x26D1
            | 0x26D3..=0x26D4
            | 0x26E9..=0x26EA
            | 0x26F0..=0x26F5
            | 0x26F7..=0x26FA
            | 0x26FD
            | 0x2702
            | 0x2705
            | 0x2708..=0x270D
            | 0x270F
            | 0x2712
            | 0x2714
            | 0x2716
            | 0x271D
            | 0x2721
            | 0x2728
            | 0x2733..=0x2734
            | 0x2744
            | 0x2747
            | 0x274C
            | 0x274E
            | 0x2753..=0x2755
            | 0x2757
            | 0x2763..=0x2764
            | 0x2795..=0x2797
            | 0x27A1
            | 0x27B0
            | 0x27BF
            | 0x2934..=0x2935
            | 0x2B05..=0x2B07
            | 0x2B1B..=0x2B1C
            | 0x2B50
            | 0x2B55
            | 0x3030
            | 0x303D
            | 0x3297
            | 0x3299
            | 0x1F004
            | 0x1F0CF
            | 0x1F170..=0x1F171
            | 0x1F17E..=0x1F17F
            | 0x1F18E
            | 0x1F191..=0x1F19A
            | 0x1F1E6..=0x1F1FF
            | 0x1F201..=0x1F202
            | 0x1F21A
            | 0x1F22F
            | 0x1F232..=0x1F23A
            | 0x1F250..=0x1F251
            | 0x1F300..=0x1F321
            | 0x1F324..=0x1F393
            | 0x1F396..=0x1F397
            | 0x1F399..=0x1F39B
            | 0x1F39E..=0x1F3F0
            | 0x1F3F3..=0x1F3F5
            | 0x1F3F7..=0x1F4FD
            | 0x1F4FF..=0x1F53D
            | 0x1F549..=0x1F54E
            | 0x1F550..=0x1F567
            | 0x1F56F..=0x1F570
            | 0x1F573..=0x1F57A
            | 0x1F587
            | 0x1F58A..=0x1F58D
            | 0x1F590
            | 0x1F595..=0x1F596
            | 0x1F5A4..=0x1F5A5
            | 0x1F5A8
            | 0x1F5B1..=0x1F5B2
            | 0x1F5BC
            | 0x1F5C2..=0x1F5C4
            | 0x1F5D1..=0x1F5D3
            | 0x1F5DC..=0x1F5DE
            | 0x1F5E1
            | 0x1F5E3
            | 0x1F5E8
            | 0x1F5EF
            | 0x1F5F3
            | 0x1F5FA..=0x1F64F
            | 0x1F680..=0x1F6C5
            | 0x1F6CB..=0x1F6D2
            | 0x1F6D5..=0x1F6D8
            | 0x1F6DC..=0x1F6E5
            | 0x1F6E9
            | 0x1F6EB..=0x1F6EC
            | 0x1F6F0
            | 0x1F6F3..=0x1F6FC
            | 0x1F7E0..=0x1F7EB
            | 0x1F7F0
            | 0x1F90C..=0x1F93A
            | 0x1F93C..=0x1F945
            | 0x1F947..=0x1F9FF
            | 0x1FA70..=0x1FA7C
            | 0x1FA80..=0x1FA8A
            | 0x1FA8E..=0x1FAC6
            | 0x1FAC8
            | 0x1FACD..=0x1FADC
            | 0x1FADF..=0x1FAEA
            | 0x1FAEF..=0x1FAF8
    )
}

fn is_emoji_cluster_extend(ch: char) -> bool {
    let cp = ch as u32;
    matches!(
        cp,
        0xFE00..=0xFE0F
            | 0x20E3
            | 0x1F3FB..=0x1F3FF
            | 0xE0020..=0xE007F
            | 0x0300..=0x036F
            | 0x1AB0..=0x1AFF
            | 0x1DC0..=0x1DFF
            | 0x20D0..=0x20FF
    )
}

fn first_grapheme_cluster(trimmed: &str) -> &str {
    let mut it = trimmed.char_indices().peekable();
    let Some((_, first)) = it.next() else {
        return "";
    };
    let mut end = first.len_utf8();

    // Flag regional indicator pairs (GB12/GB13): pair at most two indicators.
    if is_regional_indicator(first) {
        if let Some(&(idx, next_ch)) = it.peek() {
            if is_regional_indicator(next_ch) {
                end = idx + next_ch.len_utf8();
            }
        }
        return &trimmed[..end];
    }

    while let Some(&(idx, ch)) = it.peek() {
        if ch == '\u{200D}' {
            it.next();
            end = idx + ch.len_utf8();
            if let Some(&(j_idx, joined)) = it.peek() {
                if is_unicode_emoji_non_ascii(joined) {
                    it.next();
                    end = j_idx + joined.len_utf8();
                    continue;
                }
            }
            break;
        }
        if is_emoji_cluster_extend(ch) {
            it.next();
            end = idx + ch.len_utf8();
            continue;
        }
        break;
    }

    &trimmed[..end]
}

/// Normalizes a user-supplied custom folder emoji to a single valid emoji grapheme cluster,
/// matching Swift `MeetingFolder.normalizedEmoji` and WebUI `normalizeFolderEmoji`.
pub fn normalize_folder_emoji(raw: Option<&str>) -> Option<String> {
    let trimmed = raw?.trim();
    if trimmed.is_empty() {
        return None;
    }
    let cluster = first_grapheme_cluster(trimmed);
    if cluster.is_empty() || cluster.len() > MAX_FOLDER_EMOJI_BYTES {
        return None;
    }
    let scalars: Vec<char> = cluster.chars().collect();
    let &first = scalars.first()?;

    if scalars.contains(&'\u{20E3}') {
        let is_keycap_base = matches!(first, '#' | '*' | '0'..='9');
        let is_valid_keycap = (scalars.len() == 2 && scalars[1] == '\u{20E3}')
            || (scalars.len() == 3 && scalars[1] == '\u{FE0F}' && scalars[2] == '\u{20E3}');
        return (is_keycap_base && is_valid_keycap).then(|| cluster.to_string());
    }

    if scalars.iter().copied().all(is_regional_indicator) {
        return (scalars.len() == 2).then(|| cluster.to_string());
    }

    let is_leading_pictographic = !first.is_ascii()
        && is_unicode_emoji_non_ascii(first)
        && !is_regional_indicator(first)
        && !is_skin_tone_modifier(first);
    is_leading_pictographic.then(|| cluster.to_string())
}

/// WebUI `FolderSummary` DTO matching `WebUI/src/bridge.ts:235`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FolderSummary {
    pub id: String,
    pub name: String,
    pub count: usize,
    pub built_in: bool,
    pub origin: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub emoji: Option<String>,
    pub last_at: Option<String>,
}

/// WebUI `RuleOfferDTO` matching `WebUI/src/bridge.ts:283-287`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct RuleOfferDTO {
    pub folder_id: String,
    pub folder_name: String,
    pub unfiled_count: usize,
}

/// `org.setPersonCompany` isn't built on Windows yet, so don't suggest links that can't be made.
const COMPANY_LINKING_AVAILABLE: bool = false;

/// WebUI `CompanyLinkSuggestionDTO` matching `WebUI/src/bridge.ts:289-294`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CompanyLinkSuggestionDTO {
    pub email: String,
    pub name: String,
    pub count: usize,
    pub reason: String,
}

/// WebUI `CompanyMemberSummary` DTO matching `WebUI/src/bridge.ts:312-319`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CompanyMemberSummary {
    pub key: String,
    pub name: String,
    pub email: Option<String>,
    pub domain: Option<String>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub via_link: bool,
    pub count: usize,
}

/// WebUI `PersonSummary` DTO matching `WebUI/src/bridge.ts:296-310`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PersonSummary {
    pub key: String,
    pub name: String,
    pub email: Option<String>,
    pub domain: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub emails: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub alias_keys: Vec<String>,
    pub count: usize,
    pub last_at: String,
}

/// WebUI `CompanySummary` DTO matching `WebUI/src/bridge.ts:322-333`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CompanySummary {
    pub id: String,
    pub domain: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub domains: Vec<String>,
    pub name: String,
    pub count: usize,
    pub people: usize,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub members: Vec<CompanyMemberSummary>,
    pub last_at: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub rule_offer: Option<RuleOfferDTO>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub link_suggestion: Option<CompanyLinkSuggestionDTO>,
}

/// Fast lookup table from company IDs and domains (including merged aliases) to canonical company profiles.
#[derive(Debug, Clone, Default)]
pub struct CompanyAliasIndex {
    profiles: Vec<CompanyProfileRecord>,
    by_key: HashMap<String, usize>,
}

impl CompanyAliasIndex {
    pub fn from_profiles(profiles: Vec<CompanyProfileRecord>) -> Self {
        let mut by_key = HashMap::new();
        for (idx, prof) in profiles.iter().enumerate() {
            Self::insert_variants(&mut by_key, idx, &prof.canonical_id);
            if !prof.primary_domain.trim().is_empty() {
                Self::insert_variants(&mut by_key, idx, &prof.primary_domain);
            }
            for dom in &prof.domains {
                Self::insert_variants(&mut by_key, idx, dom);
            }
            for alias in &prof.alias_ids {
                Self::insert_variants(&mut by_key, idx, alias);
            }
        }
        Self { profiles, by_key }
    }

    fn insert_variants(map: &mut HashMap<String, usize>, idx: usize, raw: &str) {
        let lower = raw.trim().to_ascii_lowercase();
        if lower.is_empty() {
            return;
        }
        map.entry(lower.clone()).or_insert(idx);
        if let Some(bare) = lower.strip_prefix("co_dom_") {
            if !bare.is_empty() {
                map.entry(bare.to_string()).or_insert(idx);
            }
        } else if !lower.starts_with("co_") {
            map.entry(canonical_company_id(&lower)).or_insert(idx);
        }
    }

    pub fn profile_for(&self, id_or_domain: &str) -> Option<&CompanyProfileRecord> {
        let lower = id_or_domain.trim().to_ascii_lowercase();
        if lower.is_empty() {
            return None;
        }
        if let Some(&idx) = self.by_key.get(&lower) {
            return Some(&self.profiles[idx]);
        }
        if let Some(bare) = lower.strip_prefix("co_dom_") {
            if let Some(&idx) = self.by_key.get(bare) {
                return Some(&self.profiles[idx]);
            }
        } else if !lower.starts_with("co_") {
            if let Some(&idx) = self.by_key.get(&canonical_company_id(&lower)) {
                return Some(&self.profiles[idx]);
            }
        }
        None
    }

    pub fn canonical_id_for_domain(&self, domain: &str) -> String {
        if let Some(prof) = self.profile_for(domain) {
            prof.canonical_id.clone()
        } else {
            canonical_company_id(domain)
        }
    }

    pub fn canonical_id(&self, id_or_domain: &str) -> String {
        if let Some(prof) = self.profile_for(id_or_domain) {
            prof.canonical_id.clone()
        } else {
            normalize_or_canonical_company_id(id_or_domain)
        }
    }

    pub fn all_identity_keys(&self, id_or_domain: &str) -> HashSet<String> {
        let mut out = HashSet::new();
        Self::collect_variants(&mut out, id_or_domain);
        if let Some(prof) = self.profile_for(id_or_domain) {
            Self::collect_variants(&mut out, &prof.canonical_id);
            Self::collect_variants(&mut out, &prof.primary_domain);
            for dom in &prof.domains {
                Self::collect_variants(&mut out, dom);
            }
            for alias in &prof.alias_ids {
                Self::collect_variants(&mut out, alias);
            }
        }
        out
    }

    fn collect_variants(out: &mut HashSet<String>, raw: &str) {
        let lower = raw.trim().to_ascii_lowercase();
        if lower.is_empty() {
            return;
        }
        out.insert(lower.clone());
        if let Some(bare) = lower.strip_prefix("co_dom_") {
            if !bare.is_empty() {
                out.insert(bare.to_string());
            }
        } else if !lower.starts_with("co_") {
            out.insert(canonical_company_id(&lower));
        }
    }
}

/// Persisted organization graph context loaded from SQLite for alias-aware sidebar & feed projection.
#[derive(Debug, Clone, Default)]
pub struct OrgGraphContext {
    pub person_index: PersonAliasIndex,
    pub company_index: CompanyAliasIndex,
    pub dismissed_filing_suggestions: HashSet<String>,
    pub dismissed_rule_offers: HashSet<String>,
    pub dismissed_person_links: HashSet<(String, String)>,
}

impl OrgGraphContext {
    pub fn load_from_conn(conn: &Connection) -> Result<Self, OrganizationError> {
        let person_profiles =
            list_person_profiles_conn(conn).map_err(|_| OrganizationError::SaveFailed)?;
        let company_profiles =
            list_company_profiles_conn(conn).map_err(|_| OrganizationError::SaveFailed)?;
        let dismissed_filing_suggestions =
            list_dismissed_filing_suggestions_conn(conn).map_err(|_| OrganizationError::SaveFailed)?;
        let dismissed_rule_offers =
            list_dismissed_rule_offers_conn(conn).map_err(|_| OrganizationError::SaveFailed)?;
        let dismissed_person_links =
            list_dismissed_person_links_conn(conn).map_err(|_| OrganizationError::SaveFailed)?;
        Ok(Self {
            person_index: PersonAliasIndex::from_profiles(person_profiles),
            company_index: CompanyAliasIndex::from_profiles(company_profiles),
            dismissed_filing_suggestions,
            dismissed_rule_offers,
            dismissed_person_links,
        })
    }

    pub fn load_from_store(store: &DataStore) -> Result<Self, OrganizationError> {
        let person_profiles = store
            .list_person_profiles()
            .map_err(|_| OrganizationError::SaveFailed)?;
        let company_profiles = store
            .list_company_profiles()
            .map_err(|_| OrganizationError::SaveFailed)?;
        let dismissed_filing_suggestions = store
            .list_dismissed_filing_suggestions()
            .map_err(|_| OrganizationError::SaveFailed)?;
        let dismissed_rule_offers = store
            .list_dismissed_rule_offers()
            .map_err(|_| OrganizationError::SaveFailed)?;
        let dismissed_person_links = store
            .list_dismissed_person_links()
            .map_err(|_| OrganizationError::SaveFailed)?;
        Ok(Self {
            person_index: PersonAliasIndex::from_profiles(person_profiles),
            company_index: CompanyAliasIndex::from_profiles(company_profiles),
            dismissed_filing_suggestions,
            dismissed_rule_offers,
            dismissed_person_links,
        })
    }
}

/// WebUI `TagSummary` DTO matching `WebUI/src/bridge.ts:139`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct TagSummary {
    pub name: String,
    pub count: usize,
    pub last_at: Option<String>,
}

/// WebUI `Suggestion` DTO matching `WebUI/src/bridge.ts:117-123`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Suggestion {
    pub kind: String,
    #[serde(rename = "folderID")]
    pub folder_id: Option<String>,
    pub name: String,
    pub reason: String,
}

/// WebUI `FeedItem` (`Item`) DTO matching `WebUI/src/bridge.ts:141-159`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Item {
    pub id: String,
    pub kind: String,
    pub title: String,
    pub text: String,
    pub date: String,
    pub app_name: Option<String>,
    pub bundle_id: Option<String>,
    pub url: Option<String>,
    pub duration_seconds: Option<f64>,
    pub word_count: Option<i64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub folder_path: Option<String>,
    #[serde(default)]
    pub people: Vec<Person>,
    #[serde(default)]
    pub company_ids: Vec<String>,
    #[serde(default)]
    pub folder_ids: Vec<String>,
    #[serde(default)]
    pub tags: Vec<String>,
    #[serde(default)]
    pub suggestions: Vec<Suggestion>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub filed_reason: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub notes_preview: Option<String>,
    #[serde(default)]
    pub has_notes: bool,
    #[serde(default)]
    pub has_transcript: bool,
    #[serde(rename = "calendarEventID", skip_serializing_if = "Option::is_none")]
    pub calendar_event_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub can_continue: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reply_text: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub command_steps: Option<Vec<String>>,
}

/// Output of `organize_feed_items`, ready to populate `HomeSnapshot`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OrganizedSidebar {
    pub folders: Vec<FolderSummary>,
    pub rules: Vec<FilingRuleRecord>,
    pub people: Vec<PersonSummary>,
    pub companies: Vec<CompanySummary>,
    pub hidden_people: Vec<PersonSummary>,
    pub hidden_companies: Vec<CompanySummary>,
    pub tags: Vec<TagSummary>,
    pub sidebar_order: SidebarOrderSnapshot,
    pub own_domains: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MovedMeetingUndo {
    pub meeting_id: String,
    #[serde(default)]
    pub previous_folder_id: Option<String>,
    #[serde(default)]
    pub previous_filed_reason: Option<String>,
    #[serde(default)]
    pub was_handled: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PreviousRuleSnapshot {
    pub index: usize,
    pub rule: FilingRuleRecord,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct EntityRuleUndo {
    pub kind: String,
    pub value: String,
    #[serde(default)]
    pub previous_folder_id: Option<String>,
    #[serde(default)]
    pub target_folder_id: Option<String>,
    #[serde(default)]
    pub moved_meetings: Vec<MovedMeetingUndo>,
    #[serde(default)]
    pub skipped_handled_ids: Vec<String>,
    #[serde(default)]
    pub previous_rules: Vec<PreviousRuleSnapshot>,
    #[serde(default)]
    pub expected_revision: Option<u64>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SetEntityRuleOutcome {
    pub changed: bool,
    pub filed_count: usize,
    pub rule_undo: Option<EntityRuleUndo>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub confirmation_required: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub affected_count: Option<usize>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct UndoEntityRuleOutcome {
    pub changed: bool,
    pub restored_count: usize,
}

// ---------------------------------------------------------------------------
// Built-in folders & Folder CRUD (backed by DataStore)
// ---------------------------------------------------------------------------

pub const BUILT_IN_FOLDERS: [(&str, &str); 4] = [
    ("one_on_ones", "1:1s"),
    ("engineering", "Product & Eng"),
    ("customers", "Customers"),
    ("leadership", "Team & Strategy"),
];

/// Seeds built-in folders inside an open SQLite connection unless previously deleted.
fn ensure_built_in_folders_conn(conn: &Connection) -> Result<Vec<FolderRecord>, OrganizationError> {
    let removed =
        list_removed_built_in_folders_conn(conn).map_err(|_| OrganizationError::SaveFailed)?;
    let existing = list_folders_conn(conn).map_err(|_| OrganizationError::SaveFailed)?;
    let existing_ids: HashSet<String> = existing.iter().map(|f| f.id.clone()).collect();
    let now = Utc::now().to_rfc3339();

    for (id, name) in BUILT_IN_FOLDERS {
        if !removed.contains(id) && !existing_ids.contains(id) {
            upsert_folder_conn(
                conn,
                &FolderRecord {
                    id: id.to_string(),
                    name: name.to_string(),
                    emoji: None,
                    built_in: true,
                    created_at: now.clone(),
                },
            )
            .map_err(|_| OrganizationError::SaveFailed)?;
        }
    }

    list_folders_conn(conn).map_err(|_| OrganizationError::SaveFailed)
}

/// Seeds built-in folders into `store` unless the user previously deleted them.
pub fn ensure_built_in_folders(store: &DataStore) -> Result<Vec<FolderRecord>, OrganizationError> {
    store
        .run_org_tx(|_| OrganizationError::SaveFailed, |tx, _| {
            Ok((ensure_built_in_folders_conn(tx)?, false))
        })
        .map(|(folders, _)| folders)
}

fn validate_folder_name(
    raw: &str,
    existing: &[FolderRecord],
    excluding_id: Option<&str>,
) -> Result<String, OrganizationError> {
    let collapsed = collapse_whitespace(raw);
    if collapsed.is_empty() {
        return Err(OrganizationError::EmptyName);
    }
    if let Some(clash) = existing.iter().find(|f| {
        excluding_id != Some(f.id.as_str()) && f.name.eq_ignore_ascii_case(&collapsed)
    }) {
        return Err(OrganizationError::DuplicateName(clash.name.clone()));
    }
    Ok(collapsed)
}

/// Creates a custom folder and optionally assigns `item_id` (must be a meeting).
/// Rolls back folder creation if assigning `item_id` fails (matching Swift).
pub fn create_folder(
    store: &DataStore,
    name: &str,
    item_id: Option<&str>,
) -> Result<FolderRecord, OrganizationError> {
    create_folder_with_emoji(store, name, item_id, None)
}

/// Creates a custom folder with an optional normalized emoji and optionally assigns `item_id`.
pub fn create_folder_with_emoji(
    store: &DataStore,
    name: &str,
    item_id: Option<&str>,
    emoji: Option<&str>,
) -> Result<FolderRecord, OrganizationError> {
    let existing = ensure_built_in_folders(store)?;
    let valid_name = validate_folder_name(name, &existing, None)?;

    let folder = FolderRecord {
        id: format!("custom_{}", Uuid::new_v4().to_string().to_lowercase()),
        name: valid_name,
        emoji: normalize_folder_emoji(emoji),
        built_in: false,
        created_at: Utc::now().to_rfc3339(),
    };
    store
        .insert_folder(&folder)
        .map_err(|_| OrganizationError::SaveFailed)?;

    if let Some(meeting_id) = item_id {
        if let Err(err) = assign_folder_to_meeting(store, meeting_id, Some(&folder.id)) {
            let _ = store.delete_folder(&folder.id);
            return Err(err);
        }
    }

    Ok(folder)
}

/// Renames an existing folder after checking for empty/duplicate names.
pub fn rename_folder(
    store: &DataStore,
    folder_id: &str,
    new_name: &str,
) -> Result<(), OrganizationError> {
    rename_folder_with_emoji(store, folder_id, new_name, FolderEmojiUpdate::Keep)
}

/// Renames an existing folder and optionally updates/clears its custom emoji.
pub fn rename_folder_with_emoji(
    store: &DataStore,
    folder_id: &str,
    new_name: &str,
    emoji: FolderEmojiUpdate,
) -> Result<(), OrganizationError> {
    let existing = ensure_built_in_folders(store)?;
    if !existing.iter().any(|f| f.id == folder_id) {
        return Err(OrganizationError::UnknownFolder);
    }
    let valid_name = validate_folder_name(new_name, &existing, Some(folder_id))?;
    let normalized = match &emoji {
        FolderEmojiUpdate::Keep => None,
        FolderEmojiUpdate::Set(raw) => Some(normalize_folder_emoji(raw.as_deref())),
    };
    let db_emoji = normalized.as_ref().map(|opt| opt.as_deref());
    store
        .update_folder(folder_id, &valid_name, db_emoji)
        .map_err(|_| OrganizationError::SaveFailed)?;
    Ok(())
}

/// Deletes a folder, unfiling all its meetings, deleting its rules, and pruning custom sidebar order atomically.
pub fn delete_folder(store: &DataStore, folder_id: &str) -> Result<(), OrganizationError> {
    store
        .run_org_tx(|_| OrganizationError::SaveFailed, |tx, _| {
            let existing = ensure_built_in_folders_conn(tx)?;
            if !existing.iter().any(|f| f.id == folder_id) {
                return Err(OrganizationError::UnknownFolder);
            }
            let deleted_rules =
                delete_folder_full_conn(tx, folder_id).map_err(|_| OrganizationError::SaveFailed)?;
            Ok(((), deleted_rules > 0))
        })
        .map(|_| ())
}

/// Assigns a meeting to an existing folder (`org.addToFolder`).
pub fn add_to_folder(
    store: &DataStore,
    item_id: &str,
    folder_id: &str,
) -> Result<(), OrganizationError> {
    let existing = ensure_built_in_folders(store)?;
    if !existing.iter().any(|f| f.id == folder_id) {
        return Err(OrganizationError::UnknownFolder);
    }
    assign_folder_to_meeting(store, item_id, Some(folder_id))
}

/// Unfiles a meeting from its folder (`org.removeFromFolder`).
pub fn remove_from_folder(store: &DataStore, item_id: &str) -> Result<(), OrganizationError> {
    assign_folder_to_meeting(store, item_id, None)
}

fn assign_folder_to_meeting(
    store: &DataStore,
    item_id: &str,
    folder_id: Option<&str>,
) -> Result<(), OrganizationError> {
    let meeting = store
        .get_meeting(item_id)
        .map_err(|_| OrganizationError::SaveFailed)?;
    if meeting.is_none() {
        return Err(OrganizationError::NotAMeeting);
    }
    let updated = store
        .set_manual_meeting_folder(item_id, folder_id)
        .map_err(|_| OrganizationError::SaveFailed)?;
    if !updated {
        return Err(OrganizationError::NotAMeeting);
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// Filing rules & auto-filing
// ---------------------------------------------------------------------------

pub fn canonical_company_id(domain: &str) -> String {
    format!("co_dom_{}", domain.trim().to_ascii_lowercase())
}

pub fn normalize_or_canonical_company_id(raw: &str) -> String {
    let trimmed = raw.trim().to_ascii_lowercase();
    if trimmed.is_empty() {
        String::new()
    } else if trimmed.starts_with("co_") {
        trimmed
    } else {
        canonical_company_id(&trimmed)
    }
}

fn normalize_company_rule_key(raw: &str) -> String {
    let lower = raw.trim().to_ascii_lowercase();
    if let Some(rest) = lower.strip_prefix("co_dom_") {
        rest.to_string()
    } else {
        lower
    }
}

pub fn company_matches_rule_value(domain: &str, rule_value: &str) -> bool {
    let d = domain.trim().to_ascii_lowercase();
    let rv = rule_value.trim().to_ascii_lowercase();
    !d.is_empty() && !rv.is_empty() && (rv == d || rv == canonical_company_id(&d))
}

fn rule_matches_entity(rule: &FilingRuleRecord, kind: &str, norm_value: &str) -> bool {
    if rule.kind != kind {
        return false;
    }
    if rule.value.eq_ignore_ascii_case(norm_value) {
        return true;
    }
    if kind == "company" {
        let lhs = normalize_company_rule_key(&rule.value);
        let rhs = normalize_company_rule_key(norm_value);
        return !lhs.is_empty() && lhs == rhs;
    }
    false
}

fn rule_matches_entity_with_graph(
    rule: &FilingRuleRecord,
    kind: &str,
    norm_value: &str,
    person_index: &PersonAliasIndex,
    company_index: &CompanyAliasIndex,
) -> bool {
    if rule.kind != kind {
        return false;
    }
    if rule_matches_entity(rule, kind, norm_value) {
        return true;
    }
    match kind {
        "person" => {
            let target_keys = person_index.all_identity_keys(norm_value);
            let rule_keys = person_index.all_identity_keys(&rule.value);
            (!target_keys.is_empty() && !target_keys.is_disjoint(&rule_keys))
                || person_index.canonical_key(&rule.value) == person_index.canonical_key(norm_value)
        }
        "company" => {
            let target_keys = company_index.all_identity_keys(norm_value);
            let rule_keys = company_index.all_identity_keys(&rule.value);
            !target_keys.is_empty() && !target_keys.is_disjoint(&rule_keys)
        }
        _ => false,
    }
}

fn normalize_rule_input(kind: &str, raw_value: &str) -> Result<String, OrganizationError> {
    if !matches!(kind, "person" | "company" | "series" | "titleContains") {
        return Err(OrganizationError::InvalidRule);
    }
    let trimmed = raw_value.trim();
    if trimmed.is_empty() {
        return Err(OrganizationError::InvalidRule);
    }
    Ok(if kind == "titleContains" {
        trimmed.to_string()
    } else {
        trimmed.to_ascii_lowercase()
    })
}

fn apply_entity_rule_vec(
    rules: &mut Vec<FilingRuleRecord>,
    kind: &str,
    norm_value: &str,
    folder_id: Option<&str>,
) {
    apply_entity_rule_vec_with_graph(
        rules,
        kind,
        norm_value,
        folder_id,
        &PersonAliasIndex::default(),
        &CompanyAliasIndex::default(),
    );
}

fn apply_entity_rule_vec_with_graph(
    rules: &mut Vec<FilingRuleRecord>,
    kind: &str,
    norm_value: &str,
    folder_id: Option<&str>,
    person_index: &PersonAliasIndex,
    company_index: &CompanyAliasIndex,
) {
    let target = folder_id.map(str::trim).filter(|s| !s.is_empty());
    let matching_indices: Vec<usize> = rules
        .iter()
        .enumerate()
        .filter_map(|(idx, r)| {
            rule_matches_entity_with_graph(r, kind, norm_value, person_index, company_index)
                .then_some(idx)
        })
        .collect();
    if let Some(target_folder) = target {
        if let Some(&first_idx) = matching_indices.first() {
            if matching_indices.len() == 1
                && rules[first_idx].folder_id == target_folder
                && rules[first_idx].value == norm_value
            {
                return;
            }
            rules[first_idx].folder_id = target_folder.to_string();
            rules[first_idx].value = norm_value.to_string();
            for &dup_idx in matching_indices.iter().skip(1).rev() {
                rules.remove(dup_idx);
            }
        } else {
            rules.push(FilingRuleRecord {
                id: format!("rule_{}", Uuid::new_v4()),
                folder_id: target_folder.to_string(),
                kind: kind.to_string(),
                value: norm_value.to_string(),
            });
        }
    } else {
        for &idx in matching_indices.iter().rev() {
            rules.remove(idx);
        }
    }
}

pub fn add_rule(
    store: &DataStore,
    folder_id: &str,
    kind: &str,
    value: &str,
) -> Result<FilingRuleRecord, OrganizationError> {
    let norm_value = normalize_rule_input(kind, value)?;
    let (record, _) = store.run_org_tx(|_| OrganizationError::SaveFailed, |tx, _| {
        let existing = ensure_built_in_folders_conn(tx)?;
        if !existing.iter().any(|f| f.id == folder_id) {
            return Err(OrganizationError::UnknownFolder);
        }
        let mut rules =
            list_filing_rules_conn(tx).map_err(|_| OrganizationError::SaveFailed)?;
        if let Some(found) = rules
            .iter()
            .find(|r| r.folder_id == folder_id && rule_matches_entity(r, kind, &norm_value))
        {
            return Ok((found.clone(), false));
        }
        let record = FilingRuleRecord {
            id: format!("rule_{}", Uuid::new_v4()),
            folder_id: folder_id.to_string(),
            kind: kind.to_string(),
            value: norm_value,
        };
        rules.push(record.clone());
        replace_filing_rules_conn(tx, &rules).map_err(|_| OrganizationError::SaveFailed)?;
        Ok((record, true))
    })?;
    Ok(record)
}

pub fn remove_rule(store: &DataStore, rule_id: &str) -> Result<bool, OrganizationError> {
    let (removed, _) = store.run_org_tx(|_| OrganizationError::SaveFailed, |tx, _| {
        let mut rules =
            list_filing_rules_conn(tx).map_err(|_| OrganizationError::SaveFailed)?;
        let before = rules.len();
        rules.retain(|r| r.id != rule_id);
        if rules.len() == before {
            return Ok((false, false));
        }
        replace_filing_rules_conn(tx, &rules).map_err(|_| OrganizationError::SaveFailed)?;
        Ok((true, true))
    })?;
    Ok(removed)
}

pub fn set_entity_rule(
    store: &DataStore,
    kind: &str,
    value: &str,
    folder_id: Option<&str>,
    apply_to_existing: Option<bool>,
    max_affected_count: Option<usize>,
    user_email: Option<&str>,
) -> Result<SetEntityRuleOutcome, OrganizationError> {
    let base_norm = normalize_rule_input(kind, value)?;
    let (mut outcome, final_rev) =
        store.run_org_tx(|_| OrganizationError::SaveFailed, |tx, _| {
            let folders = ensure_built_in_folders_conn(tx)?;
            let live_folder_ids: HashSet<&str> = folders.iter().map(|f| f.id.as_str()).collect();
            let target_folder = folder_id.map(str::trim).filter(|s| !s.is_empty());
            if let Some(target) = target_folder {
                if !live_folder_ids.contains(target) {
                    return Err(OrganizationError::UnknownFolder);
                }
            }

            let person_index = PersonAliasIndex::from_profiles(
                list_person_profiles_conn(tx).map_err(|_| OrganizationError::SaveFailed)?,
            );
            let company_index = CompanyAliasIndex::from_profiles(
                list_company_profiles_conn(tx).map_err(|_| OrganizationError::SaveFailed)?,
            );
            let norm_value = match kind {
                "person" => {
                    let canonical = person_index.canonical_key(&base_norm);
                    if canonical.is_empty() {
                        base_norm.clone()
                    } else {
                        canonical
                    }
                }
                "company" => company_index
                    .profile_for(&base_norm)
                    .map(|p| p.canonical_id.clone())
                    .unwrap_or_else(|| base_norm.clone()),
                _ => base_norm.clone(),
            };

            let rules = list_filing_rules_conn(tx).map_err(|_| OrganizationError::SaveFailed)?;
            let previous_rules: Vec<PreviousRuleSnapshot> = rules
                .iter()
                .enumerate()
                .filter(|(_, r)| {
                    rule_matches_entity_with_graph(
                        r,
                        kind,
                        &norm_value,
                        &person_index,
                        &company_index,
                    )
                })
                .map(|(index, r)| PreviousRuleSnapshot {
                    index,
                    rule: r.clone(),
                })
                .collect();
            let previous_folder_id = previous_rules
                .iter()
                .find(|snap| live_folder_ids.contains(snap.rule.folder_id.as_str()))
                .or_else(|| previous_rules.first())
                .map(|snap| snap.rule.folder_id.clone());

            let mut next_rules = rules.clone();
            apply_entity_rule_vec_with_graph(
                &mut next_rules,
                kind,
                &norm_value,
                target_folder,
                &person_index,
                &company_index,
            );
            let rules_changed = next_rules != rules;

            let Some(apply) = apply_to_existing else {
                if !rules_changed {
                    return Ok((
                        SetEntityRuleOutcome {
                            changed: false,
                            filed_count: 0,
                            rule_undo: None,
                            confirmation_required: None,
                            affected_count: None,
                        },
                        false,
                    ));
                }
                replace_filing_rules_conn(tx, &next_rules)
                    .map_err(|_| OrganizationError::SaveFailed)?;
                return Ok((
                    SetEntityRuleOutcome {
                        changed: true,
                        filed_count: 0,
                        rule_undo: Some(EntityRuleUndo {
                            kind: kind.to_string(),
                            value: norm_value.clone(),
                            previous_folder_id,
                            target_folder_id: target_folder.map(ToString::to_string),
                            moved_meetings: Vec::new(),
                            skipped_handled_ids: Vec::new(),
                            previous_rules,
                            expected_revision: None,
                        }),
                        confirmation_required: None,
                        affected_count: None,
                    },
                    true,
                ));
            };

            let Some(target) = target_folder else {
                if !rules_changed {
                    return Ok((
                        SetEntityRuleOutcome {
                            changed: false,
                            filed_count: 0,
                            rule_undo: None,
                            confirmation_required: None,
                            affected_count: None,
                        },
                        false,
                    ));
                }
                replace_filing_rules_conn(tx, &next_rules)
                    .map_err(|_| OrganizationError::SaveFailed)?;
                return Ok((
                    SetEntityRuleOutcome {
                        changed: true,
                        filed_count: 0,
                        rule_undo: Some(EntityRuleUndo {
                            kind: kind.to_string(),
                            value: norm_value.clone(),
                            previous_folder_id,
                            target_folder_id: None,
                            moved_meetings: Vec::new(),
                            skipped_handled_ids: Vec::new(),
                            previous_rules,
                            expected_revision: None,
                        }),
                        confirmation_required: None,
                        affected_count: None,
                    },
                    true,
                ));
            };

            if kind != "company" && kind != "person" {
                if !rules_changed {
                    return Ok((
                        SetEntityRuleOutcome {
                            changed: false,
                            filed_count: 0,
                            rule_undo: None,
                            confirmation_required: None,
                            affected_count: None,
                        },
                        false,
                    ));
                }
                replace_filing_rules_conn(tx, &next_rules)
                    .map_err(|_| OrganizationError::SaveFailed)?;
                return Ok((
                    SetEntityRuleOutcome {
                        changed: true,
                        filed_count: 0,
                        rule_undo: Some(EntityRuleUndo {
                            kind: kind.to_string(),
                            value: norm_value.clone(),
                            previous_folder_id,
                            target_folder_id: Some(target.to_string()),
                            moved_meetings: Vec::new(),
                            skipped_handled_ids: Vec::new(),
                            previous_rules,
                            expected_revision: None,
                        }),
                        confirmation_required: None,
                        affected_count: None,
                    },
                    true,
                ));
            }

            let meetings = list_meetings_conn(tx, true, None)
                .map_err(|_| OrganizationError::SaveFailed)?;
            let meta_map = list_meeting_autofile_meta_conn(tx)
                .map_err(|_| OrganizationError::SaveFailed)?;
            let people_refs: Vec<&[Person]> =
                meetings.iter().map(|m| m.people.as_slice()).collect();
            let own = own_domains(user_email, &people_refs);

            let conflicting_person_rules: Vec<&FilingRuleRecord> = rules
                .iter()
                .filter(|r| {
                    r.kind == "person"
                        && live_folder_ids.contains(r.folder_id.as_str())
                        && r.folder_id != target
                        && !(kind == "person"
                            && rule_matches_entity_with_graph(
                                r,
                                "person",
                                &norm_value,
                                &person_index,
                                &company_index,
                            ))
                })
                .collect();

            let norm_company_keys = if kind == "company" {
                company_index.all_identity_keys(&norm_value)
            } else {
                HashSet::new()
            };
            let matching: Vec<_> = meetings
                .into_iter()
                .filter(|mtg| {
                    if conflicting_person_rules.iter().any(|r| {
                        mtg.people
                            .iter()
                            .any(|p| person_index.matches_person(&r.value, p))
                    }) {
                        return false;
                    }
                    if kind == "person" {
                        mtg.people
                            .iter()
                            .any(|p| person_index.matches_person(&norm_value, p))
                    } else {
                        company_domains(&mtg.people, &own).iter().any(|dom| {
                            company_matches_rule_value(dom, &norm_value)
                                || !company_index
                                    .all_identity_keys(dom)
                                    .is_disjoint(&norm_company_keys)
                        })
                    }
                })
                .collect();

            if apply {
                let mut eligible = Vec::new();
                for mtg in matching {
                    let current_live = mtg
                        .folder_id
                        .as_deref()
                        .filter(|fid| live_folder_ids.contains(*fid));
                    if current_live == Some(target) {
                        continue;
                    }
                    let is_unfiled = current_live.is_none();
                    let is_prior_rule_moved = previous_folder_id.as_deref().is_some()
                        && current_live == previous_folder_id.as_deref()
                        && meta_map
                            .get(&mtg.id)
                            .and_then(|m| m.filed_reason.as_deref())
                            == Some("rule");
                    if is_unfiled || is_prior_rule_moved {
                        eligible.push(mtg);
                    }
                }
                if max_affected_count.is_some_and(|max| eligible.len() > max) {
                    return Ok((
                        SetEntityRuleOutcome {
                            changed: false,
                            filed_count: 0,
                            rule_undo: None,
                            confirmation_required: Some(true),
                            affected_count: Some(eligible.len()),
                        },
                        false,
                    ));
                }
                if !rules_changed && eligible.is_empty() {
                    return Ok((
                        SetEntityRuleOutcome {
                            changed: false,
                            filed_count: 0,
                            rule_undo: None,
                            confirmation_required: None,
                            affected_count: None,
                        },
                        false,
                    ));
                }
                let mut moved_undo = Vec::with_capacity(eligible.len());
                let mut assignments = Vec::with_capacity(eligible.len());
                let mut meta_updates = Vec::with_capacity(eligible.len());
                for mtg in &eligible {
                    let meta = meta_map.get(&mtg.id);
                    moved_undo.push(MovedMeetingUndo {
                        meeting_id: mtg.id.clone(),
                        previous_folder_id: mtg.folder_id.clone(),
                        previous_filed_reason: meta.and_then(|m| m.filed_reason.clone()),
                        was_handled: meta.is_some_and(|m| m.handled),
                    });
                    assignments.push((mtg.id.clone(), Some(target.to_string())));
                    meta_updates.push(MeetingAutoFileMeta {
                        meeting_id: mtg.id.clone(),
                        handled: true,
                        filed_reason: Some("rule".to_string()),
                    });
                }
                batch_set_meeting_folders_conn(
                    tx,
                    &assignments,
                    &meta_updates,
                    rules_changed.then_some(next_rules.as_slice()),
                )
                .map_err(|_| OrganizationError::SaveFailed)?;
                let filed_count = eligible.len();
                return Ok((
                    SetEntityRuleOutcome {
                        changed: true,
                        filed_count,
                        rule_undo: Some(EntityRuleUndo {
                            kind: kind.to_string(),
                            value: norm_value.clone(),
                            previous_folder_id,
                            target_folder_id: Some(target.to_string()),
                            moved_meetings: moved_undo,
                            skipped_handled_ids: Vec::new(),
                            previous_rules,
                            expected_revision: None,
                        }),
                        confirmation_required: None,
                        affected_count: None,
                    },
                    true,
                ));
            }

            let mut skipped_handled_ids = Vec::new();
            let mut meta_updates = Vec::new();
            for mtg in &matching {
                let current_live = mtg
                    .folder_id
                    .as_deref()
                    .filter(|fid| live_folder_ids.contains(*fid));
                if current_live.is_some() {
                    continue;
                }
                let already_handled = meta_map.get(&mtg.id).is_some_and(|m| m.handled);
                if !already_handled {
                    skipped_handled_ids.push(mtg.id.clone());
                    meta_updates.push(MeetingAutoFileMeta {
                        meeting_id: mtg.id.clone(),
                        handled: true,
                        filed_reason: None,
                    });
                }
            }
            if !rules_changed && skipped_handled_ids.is_empty() {
                return Ok((
                    SetEntityRuleOutcome {
                        changed: false,
                        filed_count: 0,
                        rule_undo: None,
                        confirmation_required: None,
                        affected_count: None,
                    },
                    false,
                ));
            }
            batch_set_meeting_folders_conn(
                tx,
                &[],
                &meta_updates,
                rules_changed.then_some(next_rules.as_slice()),
            )
            .map_err(|_| OrganizationError::SaveFailed)?;
            Ok((
                SetEntityRuleOutcome {
                    changed: true,
                    filed_count: 0,
                    rule_undo: Some(EntityRuleUndo {
                        kind: kind.to_string(),
                        value: norm_value.clone(),
                        previous_folder_id,
                        target_folder_id: Some(target.to_string()),
                        moved_meetings: Vec::new(),
                        skipped_handled_ids,
                        previous_rules,
                        expected_revision: None,
                    }),
                    confirmation_required: None,
                    affected_count: None,
                },
                true,
            ))
        })?;

    if let Some(ref mut rule_undo) = outcome.rule_undo {
        rule_undo.expected_revision = Some(final_rev);
    }
    Ok(outcome)
}

pub fn undo_entity_rule(
    store: &DataStore,
    undo: &EntityRuleUndo,
) -> Result<UndoEntityRuleOutcome, OrganizationError> {
    let norm_value = normalize_rule_input(&undo.kind, &undo.value)?;
    let (outcome, _) = store.run_org_tx(|_| OrganizationError::SaveFailed, |tx, current_rev| {
        let Some(expected_rev) = undo.expected_revision else {
            return Ok((
                UndoEntityRuleOutcome {
                    changed: false,
                    restored_count: 0,
                },
                false,
            ));
        };
        if expected_rev != current_rev {
            return Ok((
                UndoEntityRuleOutcome {
                    changed: false,
                    restored_count: 0,
                },
                false,
            ));
        }

        let folders = ensure_built_in_folders_conn(tx)?;
        let live_folder_ids: HashSet<&str> = folders.iter().map(|f| f.id.as_str()).collect();
        let rules = list_filing_rules_conn(tx).map_err(|_| OrganizationError::SaveFailed)?;
        let current_folder = rules
            .iter()
            .filter(|r| rule_matches_entity(r, &undo.kind, &norm_value))
            .find(|r| live_folder_ids.contains(r.folder_id.as_str()))
            .or_else(|| {
                rules
                    .iter()
                    .find(|r| rule_matches_entity(r, &undo.kind, &norm_value))
            })
            .map(|r| r.folder_id.clone());
        let target_norm = undo
            .target_folder_id
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(ToString::to_string);
        if current_folder != target_norm {
            return Ok((
                UndoEntityRuleOutcome {
                    changed: false,
                    restored_count: 0,
                },
                false,
            ));
        }

        let meta_map =
            list_meeting_autofile_meta_conn(tx).map_err(|_| OrganizationError::SaveFailed)?;

        let mut next_rules: Vec<FilingRuleRecord> = rules
            .iter()
            .filter(|r| !rule_matches_entity(r, &undo.kind, &norm_value))
            .cloned()
            .collect();
        if !undo.previous_rules.is_empty() {
            let mut snapshots: Vec<&PreviousRuleSnapshot> = undo
                .previous_rules
                .iter()
                .filter(|snap| live_folder_ids.contains(snap.rule.folder_id.as_str()))
                .collect();
            snapshots.sort_by_key(|snap| snap.index);
            for snap in snapshots {
                if !next_rules.iter().any(|r| r.id == snap.rule.id) {
                    let pos = snap.index.min(next_rules.len());
                    next_rules.insert(pos, snap.rule.clone());
                }
            }
        } else {
            let prev_rule_folder = undo
                .previous_folder_id
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty() && live_folder_ids.contains(*s));
            apply_entity_rule_vec(&mut next_rules, &undo.kind, &norm_value, prev_rule_folder);
        }
        let rules_changed = next_rules != rules;

        let mut assignments = Vec::new();
        let mut meta_updates = Vec::new();
        let mut touched_ids = HashSet::new();

        for moved in &undo.moved_meetings {
            let Some(mtg) =
                get_meeting_conn(tx, &moved.meeting_id).map_err(|_| OrganizationError::SaveFailed)?
            else {
                continue;
            };
            if mtg.active_jsonl_path.is_some() {
                continue;
            }
            let current_live = mtg
                .folder_id
                .as_deref()
                .filter(|fid| live_folder_ids.contains(*fid))
                .map(ToString::to_string);
            if current_live != target_norm {
                continue;
            }
            if meta_map
                .get(&moved.meeting_id)
                .and_then(|m| m.filed_reason.as_deref())
                != Some("rule")
            {
                continue;
            }
            let target_prev = moved
                .previous_folder_id
                .as_deref()
                .map(str::trim)
                .filter(|s| !s.is_empty() && live_folder_ids.contains(*s))
                .map(ToString::to_string);
            let target_reason = if target_prev.is_some() {
                moved.previous_filed_reason.clone()
            } else {
                None
            };
            touched_ids.insert(moved.meeting_id.clone());
            assignments.push((moved.meeting_id.clone(), target_prev));
            meta_updates.push(MeetingAutoFileMeta {
                meeting_id: moved.meeting_id.clone(),
                handled: moved.was_handled,
                filed_reason: target_reason,
            });
        }

        for skipped_id in &undo.skipped_handled_ids {
            if touched_ids.contains(skipped_id) {
                continue;
            }
            let Some(mtg) =
                get_meeting_conn(tx, skipped_id).map_err(|_| OrganizationError::SaveFailed)?
            else {
                continue;
            };
            if mtg.active_jsonl_path.is_some() {
                continue;
            }
            let current_live = mtg
                .folder_id
                .as_deref()
                .filter(|fid| live_folder_ids.contains(*fid));
            let meta = meta_map.get(skipped_id);
            let is_handled = meta.is_some_and(|m| m.handled);
            let is_rule_filed = meta.and_then(|m| m.filed_reason.as_deref()) == Some("rule");
            if is_handled && current_live.is_none() && !is_rule_filed {
                meta_updates.push(MeetingAutoFileMeta {
                    meeting_id: skipped_id.clone(),
                    handled: false,
                    filed_reason: None,
                });
            }
        }

        if !rules_changed && assignments.is_empty() && meta_updates.is_empty() {
            return Ok((
                UndoEntityRuleOutcome {
                    changed: false,
                    restored_count: 0,
                },
                false,
            ));
        }

        let restored_count = assignments.len();
        batch_set_meeting_folders_conn(
            tx,
            &assignments,
            &meta_updates,
            rules_changed.then_some(next_rules.as_slice()),
        )
        .map_err(|_| OrganizationError::SaveFailed)?;
        Ok((
            UndoEntityRuleOutcome {
                changed: true,
                restored_count,
            },
            true,
        ))
    })?;
    Ok(outcome)
}

pub fn auto_file_meetings(
    store: &DataStore,
    user_email: Option<&str>,
) -> Result<usize, OrganizationError> {
    let (count, _) = store.run_org_tx(|_| OrganizationError::SaveFailed, |tx, _| {
        let folders = ensure_built_in_folders_conn(tx)?;
        if folders.is_empty() {
            return Ok((0, false));
        }
        let live_folder_ids: HashSet<&str> = folders.iter().map(|f| f.id.as_str()).collect();
        let rules = list_filing_rules_conn(tx).map_err(|_| OrganizationError::SaveFailed)?;
        let live_rules: Vec<&FilingRuleRecord> = rules
            .iter()
            .filter(|r| live_folder_ids.contains(r.folder_id.as_str()))
            .collect();
        if live_rules.is_empty() {
            return Ok((0, false));
        }
        let meetings =
            list_meetings_conn(tx, true, None).map_err(|_| OrganizationError::SaveFailed)?;
        let meta_map =
            list_meeting_autofile_meta_conn(tx).map_err(|_| OrganizationError::SaveFailed)?;
        let person_index = PersonAliasIndex::from_profiles(
            list_person_profiles_conn(tx).map_err(|_| OrganizationError::SaveFailed)?,
        );
        let company_index = CompanyAliasIndex::from_profiles(
            list_company_profiles_conn(tx).map_err(|_| OrganizationError::SaveFailed)?,
        );
        let people_refs: Vec<&[Person]> =
            meetings.iter().map(|m| m.people.as_slice()).collect();
        let own = own_domains(user_email, &people_refs);

        let person_rules: Vec<&&FilingRuleRecord> =
            live_rules.iter().filter(|r| r.kind == "person").collect();
        let company_rules: Vec<&&FilingRuleRecord> =
            live_rules.iter().filter(|r| r.kind == "company").collect();
        let title_rules: Vec<&&FilingRuleRecord> = live_rules
            .iter()
            .filter(|r| r.kind == "titleContains")
            .collect();

        let mut assignments = Vec::new();
        let mut meta_updates = Vec::new();
        for mtg in &meetings {
            let has_live_folder = mtg
                .folder_id
                .as_deref()
                .is_some_and(|fid| live_folder_ids.contains(fid));
            if has_live_folder || meta_map.get(&mtg.id).is_some_and(|m| m.handled) {
                continue;
            }
            let mut target = person_rules
                .iter()
                .find(|r| {
                    mtg.people
                        .iter()
                        .any(|p| person_index.matches_person(&r.value, p))
                })
                .map(|r| r.folder_id.clone());
            if target.is_none() {
                let doms = company_domains(&mtg.people, &own);
                target = company_rules
                    .iter()
                    .find(|r| {
                        let rkeys = company_index.all_identity_keys(&r.value);
                        doms.iter().any(|d| {
                            company_matches_rule_value(d, &r.value)
                                || !company_index.all_identity_keys(d).is_disjoint(&rkeys)
                        })
                    })
                    .map(|r| r.folder_id.clone());
            }
            if target.is_none() {
                let title_lower = mtg.title.to_ascii_lowercase();
                target = title_rules
                    .iter()
                    .find(|r| {
                        let needle = r.value.trim().to_ascii_lowercase();
                        !needle.is_empty() && title_lower.contains(&needle)
                    })
                    .map(|r| r.folder_id.clone());
            }
            if let Some(folder_id) = target {
                assignments.push((mtg.id.clone(), Some(folder_id)));
                meta_updates.push(MeetingAutoFileMeta {
                    meeting_id: mtg.id.clone(),
                    handled: true,
                    filed_reason: Some("rule".to_string()),
                });
            }
        }
        if assignments.is_empty() {
            return Ok((0, false));
        }
        let count = assignments.len();
        batch_set_meeting_folders_conn(tx, &assignments, &meta_updates, None)
            .map_err(|_| OrganizationError::SaveFailed)?;
        Ok((count, false))
    })?;
    Ok(count)
}

// ---------------------------------------------------------------------------
// Tag normalization & Tag CRUD
// ---------------------------------------------------------------------------

/// Cleans and deduplicates raw tags (strips leading `#`, collapses whitespace,
/// max 40 chars, preserves canonical casing of `known_tags`).
pub fn normalize_tags(raw_tags: &[String], known_tags: &[String]) -> Vec<String> {
    let mut result: Vec<String> = Vec::new();
    for raw in raw_tags {
        let mut tag = collapse_whitespace(raw);
        while let Some(stripped) = tag.strip_prefix('#') {
            tag = collapse_whitespace(stripped);
        }
        if tag.is_empty() || tag.chars().count() > 40 {
            continue;
        }
        if let Some(existing) = known_tags.iter().find(|k| k.eq_ignore_ascii_case(&tag)) {
            tag = existing.clone();
        }
        if !result.iter().any(|r| r.eq_ignore_ascii_case(&tag)) {
            result.push(tag);
        }
    }
    result
}

/// Collects all tag names currently in use across dictations, memos, and meetings.
pub fn all_used_tags(store: &DataStore) -> Result<Vec<String>, OrganizationError> {
    let mut counts: HashMap<String, usize> = HashMap::new();
    for d in store.list_dictations(None).map_err(|_| OrganizationError::SaveFailed)? {
        for t in d.tags {
            *counts.entry(t).or_default() += 1;
        }
    }
    for m in store.list_memos(None).map_err(|_| OrganizationError::SaveFailed)? {
        for t in m.tags {
            *counts.entry(t).or_default() += 1;
        }
    }
    for m in store.list_meetings(None).map_err(|_| OrganizationError::SaveFailed)? {
        for t in m.tags {
            *counts.entry(t).or_default() += 1;
        }
    }
    let mut pairs: Vec<(String, usize)> = counts.into_iter().collect();
    pairs.sort_by(|a, b| {
        b.1.cmp(&a.1)
            .then_with(|| a.0.to_lowercase().cmp(&b.0.to_lowercase()))
    });
    Ok(pairs.into_iter().map(|(name, _)| name).collect())
}

/// Replaces tags on a dictation, memo, or meeting identified by `item_id`.
pub fn set_item_tags(
    store: &DataStore,
    item_id: &str,
    raw_tags: &[String],
) -> Result<Vec<String>, OrganizationError> {
    let known = all_used_tags(store)?;
    let cleaned = normalize_tags(raw_tags, &known);

    if store
        .update_dictation_tags(item_id, &cleaned)
        .map_err(|_| OrganizationError::SaveFailed)?
    {
        return Ok(cleaned);
    }
    if store
        .update_memo_tags(item_id, &cleaned)
        .map_err(|_| OrganizationError::SaveFailed)?
    {
        return Ok(cleaned);
    }
    if store
        .update_meeting_tags(item_id, &cleaned)
        .map_err(|_| OrganizationError::SaveFailed)?
    {
        return Ok(cleaned);
    }
    Ok(cleaned)
}

/// Removes a tag from every item that has it and prunes it from sidebar custom order.
pub fn delete_tag(store: &DataStore, name: &str) -> Result<(), OrganizationError> {
    let target = collapse_whitespace(name);
    if target.is_empty() {
        return Err(OrganizationError::UnknownTag);
    }
    let mut changed = false;

    for d in store.list_dictations(None).map_err(|_| OrganizationError::SaveFailed)? {
        let kept: Vec<String> = d
            .tags
            .iter()
            .filter(|t| !t.eq_ignore_ascii_case(&target))
            .cloned()
            .collect();
        if kept.len() != d.tags.len() {
            store
                .update_dictation_tags(&d.id, &kept)
                .map_err(|_| OrganizationError::SaveFailed)?;
            changed = true;
        }
    }
    for m in store.list_memos(None).map_err(|_| OrganizationError::SaveFailed)? {
        let kept: Vec<String> = m
            .tags
            .iter()
            .filter(|t| !t.eq_ignore_ascii_case(&target))
            .cloned()
            .collect();
        if kept.len() != m.tags.len() {
            store
                .update_memo_tags(&m.id, &kept)
                .map_err(|_| OrganizationError::SaveFailed)?;
            changed = true;
        }
    }
    for m in store.list_meetings(None).map_err(|_| OrganizationError::SaveFailed)? {
        let kept: Vec<String> = m
            .tags
            .iter()
            .filter(|t| !t.eq_ignore_ascii_case(&target))
            .cloned()
            .collect();
        if kept.len() != m.tags.len() {
            store
                .update_meeting_tags(&m.id, &kept)
                .map_err(|_| OrganizationError::SaveFailed)?;
            changed = true;
        }
    }

    if !changed {
        return Err(OrganizationError::UnknownTag);
    }
    let _ = remove_custom_sidebar_item(store, SidebarSection::Tags, &target);
    Ok(())
}

fn normalize_single_tag(raw: &str) -> String {
    let mut tag = collapse_whitespace(raw);
    while let Some(stripped) = tag.strip_prefix('#') {
        tag = collapse_whitespace(stripped);
    }
    tag
}

/// Renames a tag across dictations, memos, meetings, and `sidebar_order` in one SQLite transaction.
/// Matches Mac `TagStore.renameTagOrThrow`, merging cleanly when the target casing already exists.
pub fn rename_tag(
    store: &DataStore,
    old_name: &str,
    new_name: &str,
) -> Result<(), OrganizationError> {
    let old_clean = normalize_single_tag(old_name);
    let mut target = normalize_single_tag(new_name);
    if old_clean.is_empty() {
        return Err(OrganizationError::UnknownTag);
    }
    if target.is_empty() {
        return Err(OrganizationError::EmptyName);
    }
    if target.chars().count() > 40 {
        return Err(OrganizationError::InvalidSidebarOrder);
    }
    if old_clean == target {
        return Ok(());
    }

    store.run_org_tx(|_| OrganizationError::SaveFailed, |tx, _| {
        let mut tables_rows: [(&str, Vec<(String, Vec<String>)>); 3] = [
            (
                "dictations",
                list_table_item_tags_conn(tx, "dictations")
                    .map_err(|_| OrganizationError::SaveFailed)?,
            ),
            (
                "memos",
                list_table_item_tags_conn(tx, "memos").map_err(|_| OrganizationError::SaveFailed)?,
            ),
            (
                "meetings",
                list_table_item_tags_conn(tx, "meetings")
                    .map_err(|_| OrganizationError::SaveFailed)?,
            ),
        ];

        // Reuse canonical casing of an existing distinct tag when renaming creates a case collision.
        'outer: for (_, rows) in &tables_rows {
            for (_, tags) in rows {
                for existing in tags {
                    if existing.eq_ignore_ascii_case(&target)
                        && !existing.eq_ignore_ascii_case(&old_clean)
                    {
                        target = existing.clone();
                        break 'outer;
                    }
                }
            }
        }

        let mut changed = false;
        for (table, rows) in &mut tables_rows {
            for (id, existing_tags) in rows {
                if !existing_tags
                    .iter()
                    .any(|t| t.eq_ignore_ascii_case(&old_clean))
                {
                    continue;
                }
                let mut rebuilt: Vec<String> = Vec::with_capacity(existing_tags.len());
                for t in existing_tags.iter() {
                    let cand = if t.eq_ignore_ascii_case(&old_clean) {
                        target.clone()
                    } else {
                        t.clone()
                    };
                    if !rebuilt.iter().any(|r| r.eq_ignore_ascii_case(&cand)) {
                        rebuilt.push(cand);
                    }
                }
                if &rebuilt != existing_tags {
                    update_table_item_tags_conn(tx, table, id, &rebuilt)
                        .map_err(|_| OrganizationError::SaveFailed)?;
                    changed = true;
                }
            }
        }

        if let Some(row) = list_sidebar_order_rows_conn(tx)
            .map_err(|_| OrganizationError::SaveFailed)?
            .into_iter()
            .find(|r| r.section == SidebarSection::Tags.as_str())
        {
            if row
                .custom_order
                .iter()
                .any(|t| t.eq_ignore_ascii_case(&old_clean))
            {
                let mut next_order: Vec<String> = Vec::with_capacity(row.custom_order.len());
                for item in &row.custom_order {
                    let cand = if item.eq_ignore_ascii_case(&old_clean) {
                        target.clone()
                    } else {
                        item.clone()
                    };
                    if !next_order.iter().any(|x| x.eq_ignore_ascii_case(&cand)) {
                        next_order.push(cand);
                    }
                }
                if next_order != row.custom_order {
                    upsert_sidebar_order_row_conn(
                        tx,
                        &SidebarOrderRow {
                            section: row.section,
                            sort_mode: row.sort_mode,
                            custom_order: next_order,
                        },
                    )
                    .map_err(|_| OrganizationError::SaveFailed)?;
                    changed = true;
                }
            }
        }

        if !changed {
            return Err(OrganizationError::UnknownTag);
        }
        Ok(((), false))
    })?;
    Ok(())
}

// ---------------------------------------------------------------------------
// SidebarOrder persistence & sorting (SidebarOrderStore.swift)
// ---------------------------------------------------------------------------

/// Loads the complete `SidebarOrderSnapshot` from SQLite (`sidebar_order`, `hidden_people`, `hidden_companies`).
pub fn load_sidebar_order(store: &DataStore) -> Result<SidebarOrderSnapshot, OrganizationError> {
    let mut snap = SidebarOrderSnapshot::default();
    let rows = store
        .list_sidebar_order_rows()
        .map_err(|_| OrganizationError::SaveFailed)?;
    for row in rows {
        if let Some(section) = SidebarSection::parse(&row.section) {
            if let Some(mode) = SidebarSortMode::parse(&row.sort_mode) {
                snap.sort.set(section, mode);
            }
            snap.custom_order.set(section, row.custom_order);
        }
    }
    snap.hidden.people = store
        .list_hidden_people()
        .map_err(|_| OrganizationError::SaveFailed)?;
    snap.hidden.companies = store
        .list_hidden_companies()
        .map_err(|_| OrganizationError::SaveFailed)?;
    Ok(snap)
}

/// Updates a sidebar section's sort mode and/or custom item order (`org.setSidebarOrder`).
pub fn set_sidebar_order(
    store: &DataStore,
    section: SidebarSection,
    sort: Option<SidebarSortMode>,
    order: Option<&[String]>,
) -> Result<SidebarOrderSnapshot, OrganizationError> {
    if sort.is_none() && order.is_none() {
        return Err(OrganizationError::InvalidSidebarOrder);
    }
    let mut snap = load_sidebar_order(store)?;
    if let Some(raw_order) = order {
        let deduped = deduplicated_strings(raw_order);
        let hidden_set: HashSet<String> = snap
            .hidden
            .get(section)
            .unwrap_or(&[])
            .iter()
            .cloned()
            .collect();
        let merged = keeping_hidden(&deduped, snap.custom_order.get(section), &hidden_set);
        snap.custom_order.set(section, merged);
        snap.sort.set(section, sort.unwrap_or(SidebarSortMode::Custom));
    } else if let Some(mode) = sort {
        snap.sort.set(section, mode);
    }

    store
        .upsert_sidebar_order_row(&SidebarOrderRow {
            section: section.as_str().to_string(),
            sort_mode: snap.sort.get(section).as_str().to_string(),
            custom_order: snap.custom_order.get(section).to_vec(),
        })
        .map_err(|_| OrganizationError::SaveFailed)?;

    Ok(snap)
}

/// Hides or unhides companies or people in the sidebar (`org.setHidden`).
/// When unhiding (`hidden == false`), also clears any merged alias keys resolving to the same entity.
pub fn set_hidden(
    store: &DataStore,
    section: SidebarSection,
    keys: &[String],
    hidden: bool,
) -> Result<SidebarOrderSnapshot, OrganizationError> {
    let cleaned = deduplicated_strings(keys);
    if cleaned.is_empty() {
        return Err(OrganizationError::InvalidSidebarOrder);
    }
    if hidden {
        match section {
            SidebarSection::People => store
                .set_hidden_people(&cleaned, true)
                .map_err(|_| OrganizationError::SaveFailed)?,
            SidebarSection::Companies => store
                .set_hidden_companies(&cleaned, true)
                .map_err(|_| OrganizationError::SaveFailed)?,
            SidebarSection::Folders | SidebarSection::Tags => {
                return Err(OrganizationError::InvalidSidebarOrder);
            }
        }
        return load_sidebar_order(store);
    }

    let mut expanded = cleaned.clone();
    match section {
        SidebarSection::People => {
            let profiles = store
                .list_person_profiles()
                .map_err(|_| OrganizationError::SaveFailed)?;
            let idx = PersonAliasIndex::from_profiles(profiles);
            for k in &cleaned {
                for alias in idx.all_identity_keys(k) {
                    if !expanded.iter().any(|x| x.eq_ignore_ascii_case(&alias)) {
                        expanded.push(alias);
                    }
                }
            }
            store
                .set_hidden_people(&expanded, false)
                .map_err(|_| OrganizationError::SaveFailed)?;
        }
        SidebarSection::Companies => {
            let profiles = store
                .list_company_profiles()
                .map_err(|_| OrganizationError::SaveFailed)?;
            let idx = CompanyAliasIndex::from_profiles(profiles);
            for k in &cleaned {
                for alias in idx.all_identity_keys(k) {
                    if !expanded.iter().any(|x| x.eq_ignore_ascii_case(&alias)) {
                        expanded.push(alias);
                    }
                }
            }
            store
                .set_hidden_companies(&expanded, false)
                .map_err(|_| OrganizationError::SaveFailed)?;
        }
        SidebarSection::Folders | SidebarSection::Tags => {
            return Err(OrganizationError::InvalidSidebarOrder);
        }
    }
    load_sidebar_order(store)
}

fn extract_company_domain_candidate(raw: &str) -> Option<String> {
    let trimmed = raw.trim().to_ascii_lowercase();
    let dom = trimmed.strip_prefix("co_dom_").unwrap_or(trimmed.as_str());
    if !dom.is_empty() && !dom.starts_with("co_") && dom.contains('.') {
        Some(dom.to_string())
    } else {
        None
    }
}

/// Merges `from_id` into `into_id` in one SQLite transaction (`org.mergeCompanies`).
/// Persists combined domains/aliases in `company_profiles` and migrates rules,
/// dismissed offers/links, sidebar order, and hidden flags.
pub fn merge_companies(
    store: &DataStore,
    from_id: &str,
    into_id: &str,
) -> Result<(), OrganizationError> {
    let from_key = from_id.trim().to_ascii_lowercase();
    let into_key = into_id.trim().to_ascii_lowercase();
    if from_key.is_empty() || into_key.is_empty() {
        return Err(OrganizationError::InvalidSidebarOrder);
    }
    if from_key == into_key {
        return Ok(());
    }

    store.run_org_tx(|_| OrganizationError::SaveFailed, |tx, _| {
        let profiles =
            list_company_profiles_conn(tx).map_err(|_| OrganizationError::SaveFailed)?;
        let index = CompanyAliasIndex::from_profiles(profiles);
        let into_prof = index.profile_for(&into_key).cloned();
        let from_prof = index.profile_for(&from_key).cloned();

        let into_canonical = into_prof
            .as_ref()
            .map(|p| p.canonical_id.clone())
            .unwrap_or_else(|| normalize_or_canonical_company_id(&into_key));
        let from_canonical = from_prof
            .as_ref()
            .map(|p| p.canonical_id.clone())
            .unwrap_or_else(|| normalize_or_canonical_company_id(&from_key));
        if into_canonical == from_canonical {
            return Ok(((), false));
        }

        let mut domains: Vec<String> = Vec::new();
        let mut push_domain = |d: String| {
            if !d.is_empty() && !domains.contains(&d) {
                domains.push(d);
            }
        };
        if let Some(ref p) = into_prof {
            if let Some(d) = extract_company_domain_candidate(&p.primary_domain) {
                push_domain(d);
            }
            for d in &p.domains {
                if let Some(dom) = extract_company_domain_candidate(d) {
                    push_domain(dom);
                }
            }
        }
        if let Some(d) = extract_company_domain_candidate(&into_canonical) {
            push_domain(d);
        }
        if let Some(d) = extract_company_domain_candidate(&into_key) {
            push_domain(d);
        }
        if let Some(ref p) = from_prof {
            if let Some(d) = extract_company_domain_candidate(&p.primary_domain) {
                push_domain(d);
            }
            for d in &p.domains {
                if let Some(dom) = extract_company_domain_candidate(d) {
                    push_domain(dom);
                }
            }
        }
        if let Some(d) = extract_company_domain_candidate(&from_canonical) {
            push_domain(d);
        }
        if let Some(d) = extract_company_domain_candidate(&from_key) {
            push_domain(d);
        }

        let primary_domain = into_prof
            .as_ref()
            .map(|p| p.primary_domain.trim().to_ascii_lowercase())
            .filter(|d| !d.is_empty())
            .or_else(|| domains.first().cloned())
            .unwrap_or_default();

        let mut alias_ids: Vec<String> = Vec::new();
        let mut push_alias = |raw: String| {
            let norm = raw.trim().to_ascii_lowercase();
            if !norm.is_empty() && norm != into_canonical && !alias_ids.contains(&norm) {
                alias_ids.push(norm);
            }
        };
        if let Some(ref p) = into_prof {
            for a in &p.alias_ids {
                push_alias(a.clone());
            }
        }
        push_alias(from_canonical.clone());
        if from_key != primary_domain && from_key != into_canonical {
            push_alias(from_key.clone());
        }
        if let Some(ref p) = from_prof {
            for a in &p.alias_ids {
                push_alias(a.clone());
            }
            for d in &p.domains {
                push_alias(d.clone());
                push_alias(canonical_company_id(d));
            }
        }
        if let Some(d) = extract_company_domain_candidate(&from_canonical) {
            push_alias(d.clone());
            push_alias(canonical_company_id(&d));
        }
        alias_ids.sort();

        let preferred_name = into_prof
            .as_ref()
            .map(|p| p.preferred_name.trim().to_string())
            .filter(|s| !s.is_empty())
            .unwrap_or_default();

        if from_prof.is_some() {
            delete_company_profile_conn(tx, &from_canonical)
                .map_err(|_| OrganizationError::SaveFailed)?;
        }
        upsert_company_profile_conn(
            tx,
            &CompanyProfileRecord {
                canonical_id: into_canonical.clone(),
                preferred_name,
                primary_domain,
                domains,
                alias_ids,
                updated_at: Utc::now().to_rfc3339(),
            },
        )
        .map_err(|_| OrganizationError::SaveFailed)?;

        // Collect every key belonging solely to the consumed `from` company.
        let mut into_own_keys = index.all_identity_keys(&into_canonical);
        into_own_keys.extend(index.all_identity_keys(&into_key));
        let mut from_keys = index.all_identity_keys(&from_canonical);
        from_keys.extend(index.all_identity_keys(&from_key));
        from_keys.retain(|k| !into_own_keys.contains(k));

        // 1. Migrate `company` filing rules onto `into_canonical`, deduplicating collisions.
        let rules = list_filing_rules_conn(tx).map_err(|_| OrganizationError::SaveFailed)?;
        let mut has_into_rule = rules.iter().any(|r| {
            r.kind == "company"
                && into_own_keys.contains(&r.value.trim().to_ascii_lowercase())
        });
        let mut next_rules = Vec::with_capacity(rules.len());
        for mut r in rules.iter().cloned() {
            if r.kind == "company" {
                let rv = r.value.trim().to_ascii_lowercase();
                if from_keys.contains(&rv) {
                    if has_into_rule {
                        continue;
                    }
                    r.value = into_canonical.clone();
                    has_into_rule = true;
                }
            }
            next_rules.push(r);
        }
        if next_rules != rules {
            replace_filing_rules_conn(tx, &next_rules).map_err(|_| OrganizationError::SaveFailed)?;
        }

        // 2. Migrate dismissed_rule_offers onto `into_canonical`.
        let offers =
            list_dismissed_rule_offers_conn(tx).map_err(|_| OrganizationError::SaveFailed)?;
        let mut migrated_offer = false;
        for offer in offers {
            if from_keys.contains(&offer.to_ascii_lowercase()) {
                remove_dismissed_rule_offer_conn(tx, &offer)
                    .map_err(|_| OrganizationError::SaveFailed)?;
                migrated_offer = true;
            }
        }
        if migrated_offer {
            add_dismissed_rule_offer_conn(tx, &into_canonical)
                .map_err(|_| OrganizationError::SaveFailed)?;
        }

        // 3. Migrate dismissed_person_links onto `into_canonical`.
        let links =
            list_dismissed_person_links_conn(tx).map_err(|_| OrganizationError::SaveFailed)?;
        for (cid, pk) in links {
            if from_keys.contains(&cid.to_ascii_lowercase()) {
                remove_dismissed_person_link_conn(tx, &cid, &pk)
                    .map_err(|_| OrganizationError::SaveFailed)?;
                add_dismissed_person_link_conn(tx, &into_canonical, &pk)
                    .map_err(|_| OrganizationError::SaveFailed)?;
            }
        }

        // 4. Rewrite `sidebar_order` for `companies`, replacing consumed keys with `into_canonical`.
        if let Some(row) = list_sidebar_order_rows_conn(tx)
            .map_err(|_| OrganizationError::SaveFailed)?
            .into_iter()
            .find(|r| r.section == SidebarSection::Companies.as_str())
        {
            let mut next_order = Vec::with_capacity(row.custom_order.len());
            let mut seen_canon = HashSet::new();
            for item in &row.custom_order {
                let norm = item.trim().to_ascii_lowercase();
                let replacement = if from_keys.contains(&norm) || into_own_keys.contains(&norm) {
                    into_canonical.clone()
                } else {
                    item.clone()
                };
                let canon_dedup = normalize_or_canonical_company_id(&replacement);
                if seen_canon.insert(canon_dedup) {
                    next_order.push(replacement);
                }
            }
            if next_order != row.custom_order {
                upsert_sidebar_order_row_conn(
                    tx,
                    &SidebarOrderRow {
                        section: row.section,
                        sort_mode: row.sort_mode,
                        custom_order: next_order,
                    },
                )
                .map_err(|_| OrganizationError::SaveFailed)?;
            }
        }

        // 5. Strip consumed keys from `hidden_companies` while preserving destination's hidden state.
        let hidden_companies =
            list_hidden_companies_conn(tx).map_err(|_| OrganizationError::SaveFailed)?;
        let next_hidden: Vec<String> = hidden_companies
            .iter()
            .filter(|h| !from_keys.contains(&h.trim().to_ascii_lowercase()))
            .cloned()
            .collect();
        if next_hidden != hidden_companies {
            replace_hidden_companies_conn(tx, &next_hidden)
                .map_err(|_| OrganizationError::SaveFailed)?;
        }

        Ok(((), true))
    })?;
    Ok(())
}

/// Persists dismissal of a meeting's smart folder suggestion (`org.dismissFilingSuggestion`).
pub fn dismiss_filing_suggestion(
    store: &DataStore,
    meeting_id: &str,
) -> Result<(), OrganizationError> {
    let trimmed = meeting_id.trim();
    if trimmed.is_empty() {
        return Err(OrganizationError::NotAMeeting);
    }
    store
        .add_dismissed_filing_suggestion(trimmed)
        .map_err(|_| OrganizationError::SaveFailed)
}

/// Persists dismissal of a company rule offer (`org.dismissRuleOffer`).
pub fn dismiss_rule_offer(store: &DataStore, company_id: &str) -> Result<(), OrganizationError> {
    let trimmed = company_id.trim();
    if trimmed.is_empty() {
        return Err(OrganizationError::InvalidRule);
    }
    let idx = CompanyAliasIndex::from_profiles(
        store
            .list_company_profiles()
            .map_err(|_| OrganizationError::SaveFailed)?,
    );
    let canonical = idx.canonical_id(trimmed);
    store
        .add_dismissed_rule_offer(&canonical)
        .map_err(|_| OrganizationError::SaveFailed)
}

/// Persists dismissal of a cross-domain person-company link suggestion (`org.dismissPersonLink`).
pub fn dismiss_person_link(
    store: &DataStore,
    company_id: &str,
    email: &str,
) -> Result<(), OrganizationError> {
    let cid_trimmed = company_id.trim();
    let email_norm = email.trim().to_ascii_lowercase();
    if cid_trimmed.is_empty() || email_norm.is_empty() {
        return Err(OrganizationError::InvalidRule);
    }
    let idx = CompanyAliasIndex::from_profiles(
        store
            .list_company_profiles()
            .map_err(|_| OrganizationError::SaveFailed)?,
    );
    let canonical = idx.canonical_id(cid_trimmed);
    store
        .add_dismissed_person_link(&canonical, &email_norm)
        .map_err(|_| OrganizationError::SaveFailed)
}

fn remove_custom_sidebar_item(
    store: &DataStore,
    section: SidebarSection,
    key: &str,
) -> Result<(), OrganizationError> {
    let snap = load_sidebar_order(store)?;
    let before = snap.custom_order.get(section);
    let after: Vec<String> = before.iter().filter(|k| k.as_str() != key).cloned().collect();
    if after.len() == before.len() {
        return Ok(());
    }
    store
        .upsert_sidebar_order_row(&SidebarOrderRow {
            section: section.as_str().to_string(),
            sort_mode: snap.sort.get(section).as_str().to_string(),
            custom_order: after,
        })
        .map_err(|_| OrganizationError::SaveFailed)?;
    Ok(())
}

/// Preserves hidden item slots when dragging visible rows (matches `SidebarOrderStore.keepingHidden`).
pub fn keeping_hidden(
    order: &[String],
    previous: &[String],
    hidden: &HashSet<String>,
) -> Vec<String> {
    if hidden.is_empty() {
        return order.to_vec();
    }
    let mut result = order.to_vec();
    for (index, key) in previous.iter().enumerate() {
        if hidden.contains(key) && !result.contains(key) {
            let pos = index.min(result.len());
            result.insert(pos, key.clone());
        }
    }
    result
}

/// Exact sidebar sorting & limit behavior matching `WebUIBridge.sortSidebarItems`.
pub fn sort_sidebar_items<T, FK, FN, FC, FL>(
    items: Vec<T>,
    mode: SidebarSortMode,
    custom_order: &[String],
    limit: Option<usize>,
    key: FK,
    name: FN,
    count: FC,
    last_at: FL,
) -> Vec<T>
where
    FK: Fn(&T) -> &str,
    FN: Fn(&T) -> &str,
    FC: Fn(&T) -> usize,
    FL: Fn(&T) -> Option<&str>,
{
    let by_az = |a: &T, b: &T| -> Ordering {
        compare_name(name(a), name(b))
            .then_with(|| compare_recent(last_at(a), last_at(b)))
            .then_with(|| count(b).cmp(&count(a)))
            .then_with(|| key(a).cmp(key(b)))
    };

    let by_recent = |a: &T, b: &T| -> Ordering {
        compare_recent(last_at(a), last_at(b))
            .then_with(|| count(b).cmp(&count(a)))
            .then_with(|| compare_name(name(a), name(b)))
            .then_with(|| key(a).cmp(key(b)))
    };

    let by_count = |a: &T, b: &T| -> Ordering {
        count(b)
            .cmp(&count(a))
            .then_with(|| compare_recent(last_at(a), last_at(b)))
            .then_with(|| compare_name(name(a), name(b)))
            .then_with(|| key(a).cmp(key(b)))
    };

    match mode {
        SidebarSortMode::Count => {
            let mut sorted = items;
            sorted.sort_by(by_count);
            if let Some(lim) = limit {
                sorted.truncate(lim);
            }
            sorted
        }
        SidebarSortMode::Recent => {
            let mut sorted = items;
            sorted.sort_by(by_recent);
            if let Some(lim) = limit {
                sorted.truncate(lim);
            }
            sorted
        }
        SidebarSortMode::Az => {
            let mut candidates = items;
            if let Some(lim) = limit {
                if candidates.len() > lim {
                    candidates.sort_by(by_count);
                    candidates.truncate(lim);
                }
            }
            candidates.sort_by(by_az);
            candidates
        }
        SidebarSortMode::Custom => {
            let mut rank: HashMap<&str, usize> = HashMap::new();
            for (idx, id) in custom_order.iter().enumerate() {
                rank.entry(id.as_str()).or_insert(idx);
            }
            let mut ordered = Vec::new();
            let mut remaining = Vec::new();
            for item in items {
                if rank.contains_key(key(&item)) {
                    ordered.push(item);
                } else {
                    remaining.push(item);
                }
            }
            ordered.sort_by_key(|item| rank[key(item)]);
            if let Some(lim) = limit {
                let budget = lim.saturating_sub(ordered.len());
                if remaining.len() > budget {
                    remaining.sort_by(by_count);
                    remaining.truncate(budget);
                }
                remaining.sort_by(by_az);
                ordered.extend(remaining);
                ordered.truncate(lim);
                ordered
            } else {
                remaining.sort_by(by_az);
                ordered.extend(remaining);
                ordered
            }
        }
    }
}

// ---------------------------------------------------------------------------
// People, Companies, Suggestions & Auto-tagging (OrganizationSuggester.swift)
// ---------------------------------------------------------------------------

const PERSONAL_DOMAINS: &[&str] = &[
    "gmail.com",
    "googlemail.com",
    "outlook.com",
    "hotmail.com",
    "live.com",
    "msn.com",
    "icloud.com",
    "me.com",
    "mac.com",
    "yahoo.com",
    "ymail.com",
    "aol.com",
    "proton.me",
    "protonmail.com",
    "pm.me",
    "gmx.com",
    "gmx.de",
    "gmx.net",
    "web.de",
    "hey.com",
    "fastmail.com",
    "tuta.com",
    "tutanota.com",
    "zoho.com",
    "mail.com",
    "yandex.com",
    "qq.com",
    "163.com",
    "resource.calendar.google.com",
    "group.calendar.google.com",
];

pub fn is_personal_domain(domain: &str) -> bool {
    let lowered = domain.trim().to_lowercase();
    PERSONAL_DOMAINS.contains(&lowered.as_str())
}

/// Determines the user's own company domain(s): their email domain plus any
/// non-personal domain present in >= 5 meetings and >= 70% of meetings.
pub fn own_domains(user_email: Option<&str>, meetings_people: &[&[Person]]) -> HashSet<String> {
    let mut own = HashSet::new();
    if let Some(email) = user_email {
        let me = Person {
            name: None,
            email: Some(email.to_string()),
        };
        if let Some(d) = me.domain() {
            own.insert(d);
        }
    }
    let with_people: Vec<&[Person]> = meetings_people
        .iter()
        .copied()
        .filter(|p| !p.is_empty())
        .collect();
    if with_people.len() < 5 {
        return own;
    }
    let mut seen: HashMap<String, usize> = HashMap::new();
    for people in &with_people {
        let unique: HashSet<String> = people.iter().filter_map(Person::domain).collect();
        for d in unique {
            *seen.entry(d).or_default() += 1;
        }
    }
    for (d, n) in seen {
        if (n as f64 / with_people.len() as f64) >= 0.7 && !is_personal_domain(&d) {
            own.insert(d);
        }
    }
    own
}

/// External company domains present among `people` (excluding personal and own domains).
pub fn company_domains(people: &[Person], own: &HashSet<String>) -> HashSet<String> {
    people
        .iter()
        .filter_map(Person::domain)
        .filter(|d| !is_personal_domain(d) && !own.contains(d))
        .collect()
}

/// `"eng.acme.co.uk"` -> `"Acme"`; `"northwind-traders.com"` -> `"Northwind Traders"`.
pub fn company_name_for_domain(domain: &str) -> String {
    const SECOND_LEVEL: &[&str] = &["co", "com", "org", "net", "ac", "gov", "edu"];
    let lowered = domain.to_lowercase();
    let mut parts: Vec<&str> = lowered.split('.').filter(|s| !s.is_empty()).collect();
    if parts.len() < 2 {
        return capitalize_word(&lowered);
    }
    parts.pop(); // TLD
    if parts.len() >= 2 {
        if let Some(last) = parts.last() {
            if SECOND_LEVEL.contains(last) {
                parts.pop();
            }
        }
    }
    let label = parts.last().copied().unwrap_or(&lowered);
    label
        .split(|c| c == '-' || c == '_')
        .filter(|s| !s.is_empty())
        .map(capitalize_word)
        .collect::<Vec<_>>()
        .join(" ")
}

fn company_bucket_matches_keys(
    canonical_id: &str,
    primary_domain: &str,
    domains: &[String],
    keys: &HashSet<String>,
    company_index: &CompanyAliasIndex,
) -> bool {
    let cid_lower = canonical_id.to_ascii_lowercase();
    if keys.contains(&cid_lower) {
        return true;
    }
    if !primary_domain.is_empty()
        && (keys.contains(&primary_domain.to_ascii_lowercase())
            || keys.contains(&canonical_company_id(primary_domain)))
    {
        return true;
    }
    for dom in domains {
        let d = dom.to_ascii_lowercase();
        if keys.contains(&d) || keys.contains(&canonical_company_id(&d)) {
            return true;
        }
    }
    if let Some(prof) = company_index.profile_for(canonical_id) {
        if prof
            .alias_ids
            .iter()
            .any(|a| keys.contains(&a.trim().to_ascii_lowercase()))
        {
            return true;
        }
    }
    false
}

/// Aggregates external companies across meetings, resolving merged company & person profiles.
pub fn aggregate_companies_with_context(
    items: &[Item],
    own: &HashSet<String>,
    rules: &[FilingRuleRecord],
    folders: &[FolderRecord],
    excluding_email: Option<&str>,
    hidden_people: &HashSet<String>,
    limit: Option<usize>,
    mode: SidebarSortMode,
    custom_order: &[String],
    hidden: &HashSet<String>,
    only: Option<&HashSet<String>>,
    ctx: &OrgGraphContext,
) -> Vec<CompanySummary> {
    let live_folders: HashMap<&str, &str> = folders
        .iter()
        .map(|f| (f.id.as_str(), f.name.as_str()))
        .collect();
    let mut company_rule_keys: HashSet<String> = HashSet::new();
    for r in rules {
        if r.kind == "company" && live_folders.contains_key(r.folder_id.as_str()) {
            company_rule_keys.extend(ctx.company_index.all_identity_keys(&r.value));
        }
    }
    let me = excluding_email
        .map(|e| e.trim().to_ascii_lowercase())
        .filter(|e| !e.is_empty());

    let mut hidden_keys: HashSet<String> = HashSet::new();
    for h in hidden {
        let lower = h.trim().to_ascii_lowercase();
        if !lower.is_empty() {
            hidden_keys.insert(lower);
            hidden_keys.extend(ctx.company_index.all_identity_keys(h));
        }
    }
    let only_keys: Option<HashSet<String>> = only.map(|set| {
        let mut expanded = HashSet::new();
        for k in set {
            let lower = k.trim().to_ascii_lowercase();
            if !lower.is_empty() {
                expanded.insert(lower);
                expanded.extend(ctx.company_index.all_identity_keys(k));
            }
        }
        expanded
    });
    let mut hidden_people_keys: HashSet<String> = HashSet::new();
    for hp in hidden_people {
        hidden_people_keys.extend(ctx.person_index.all_identity_keys(hp));
    }

    struct MemberAcc {
        best_person: Person,
        primary_person: Option<Person>,
        count: usize,
    }
    struct Bucket {
        id: String,
        primary_domain: String,
        domains: HashSet<String>,
        name: String,
        count: usize,
        members: HashMap<String, MemberAcc>,
        last: String,
        folder_counts: HashMap<String, usize>,
        unfiled_count: usize,
    }
    struct LinkStat {
        name: String,
        email: String,
        company_counts: HashMap<String, usize>,
        saw_other_company: bool,
    }

    let mut by_company: HashMap<String, Bucket> = HashMap::new();
    let mut link_stats: HashMap<String, LinkStat> = HashMap::new();

    for item in items.iter().filter(|i| i.kind == "meeting") {
        let ext_domains = company_domains(&item.people, own);
        let mut domains_by_cid: HashMap<String, Vec<String>> = HashMap::new();
        for dom in ext_domains {
            let cid = ctx.company_index.canonical_id_for_domain(&dom);
            domains_by_cid.entry(cid).or_default().push(dom);
        }
        let meeting_company_ids: Vec<String> = domains_by_cid.keys().cloned().collect();

        for (cid, doms) in &domains_by_cid {
            let prof = ctx.company_index.profile_for(cid);
            let mut sorted_doms = doms.clone();
            sorted_doms.sort();
            let primary_domain = prof
                .map(|p| p.primary_domain.trim().to_ascii_lowercase())
                .filter(|d| !d.is_empty())
                .or_else(|| sorted_doms.first().cloned())
                .unwrap_or_default();
            let mut all_doms: Vec<String> = sorted_doms.clone();
            if let Some(p) = prof {
                for pd in &p.domains {
                    let norm = pd.trim().to_ascii_lowercase();
                    if !norm.is_empty() && !all_doms.contains(&norm) {
                        all_doms.push(norm);
                    }
                }
            }
            if company_bucket_matches_keys(
                cid,
                &primary_domain,
                &all_doms,
                &hidden_keys,
                &ctx.company_index,
            ) {
                continue;
            }
            if let Some(ref filter) = only_keys {
                if !company_bucket_matches_keys(
                    cid,
                    &primary_domain,
                    &all_doms,
                    filter,
                    &ctx.company_index,
                ) {
                    continue;
                }
            }

            let entry = by_company.entry(cid.clone()).or_insert_with(|| {
                let name = prof
                    .map(|p| p.preferred_name.trim().to_string())
                    .filter(|s| !s.is_empty())
                    .unwrap_or_else(|| company_name_for_domain(&primary_domain));
                Bucket {
                    id: cid.clone(),
                    primary_domain: primary_domain.clone(),
                    domains: HashSet::new(),
                    name,
                    count: 0,
                    members: HashMap::new(),
                    last: item.date.clone(),
                    folder_counts: HashMap::new(),
                    unfiled_count: 0,
                }
            });
            for d in &all_doms {
                entry.domains.insert(d.clone());
            }
            entry.count += 1;

            let mut seen_members_in_meeting = HashSet::new();
            for p in &item.people {
                let Some(pd) = p.domain() else { continue };
                if ctx.company_index.canonical_id_for_domain(&pd) != *cid {
                    continue;
                }
                let canon_pk = ctx.person_index.canonical_person_key(p);
                if canon_pk.is_empty() || !seen_members_in_meeting.insert(canon_pk.clone()) {
                    continue;
                }
                let raw_pk = p.key();
                let mem = entry.members.entry(canon_pk.clone()).or_insert_with(|| MemberAcc {
                    best_person: p.clone(),
                    primary_person: (raw_pk == canon_pk).then(|| p.clone()),
                    count: 0,
                });
                mem.count += 1;
                if mem.best_person.name.is_none() && p.name.is_some() {
                    mem.best_person = p.clone();
                }
                if mem.primary_person.is_none() && raw_pk == canon_pk {
                    mem.primary_person = Some(p.clone());
                } else if raw_pk == canon_pk
                    && mem.primary_person.as_ref().is_some_and(|x| x.name.is_none())
                    && p.name.is_some()
                {
                    mem.primary_person = Some(p.clone());
                }
            }
            if item.date > entry.last {
                entry.last = item.date.clone();
            }
            if let Some(fid) = item
                .folder_ids
                .first()
                .filter(|fid| live_folders.contains_key(fid.as_str()))
            {
                *entry.folder_counts.entry(fid.clone()).or_default() += 1;
            } else {
                entry.unfiled_count += 1;
            }
        }

        // Cross-domain link stats for generic-domain attendees co-occurring with companies.
        let mut seen_generic_in_meeting = HashSet::new();
        for p in &item.people {
            let Some(ref raw_email) = p.email else {
                continue;
            };
            let email_norm = raw_email.trim().to_ascii_lowercase();
            if email_norm.is_empty() || me.as_deref() == Some(email_norm.as_str()) {
                continue;
            }
            let Some(dom) = p.domain() else { continue };
            if !is_personal_domain(&dom) {
                continue;
            }
            let canon_pk = ctx.person_index.canonical_person_key(p);
            if hidden_people_keys.contains(&canon_pk) || hidden_people_keys.contains(&email_norm) {
                continue;
            }
            if !seen_generic_in_meeting.insert(email_norm.clone()) {
                continue;
            }
            let stat = link_stats.entry(email_norm.clone()).or_insert_with(|| LinkStat {
                name: p.display_name(),
                email: email_norm.clone(),
                company_counts: HashMap::new(),
                saw_other_company: false,
            });
            if stat.name == "Unknown" && p.name.is_some() {
                stat.name = p.display_name();
            }
            if meeting_company_ids.len() > 1 {
                stat.saw_other_company = true;
            } else if meeting_company_ids.len() == 1 {
                *stat
                    .company_counts
                    .entry(meeting_company_ids[0].clone())
                    .or_default() += 1;
            }
        }
    }

    let mut best_link_for_company: HashMap<String, CompanyLinkSuggestionDTO> = HashMap::new();
    for stat in link_stats.into_values().filter(|_| COMPANY_LINKING_AVAILABLE) {
        if stat.saw_other_company || stat.company_counts.len() != 1 {
            continue;
        }
        let Some((cid, cnt)) = stat.company_counts.into_iter().next() else {
            continue;
        };
        if cnt < 2 {
            continue;
        }
        let Some(bucket) = by_company.get(&cid) else {
            continue;
        };
        let is_dismissed = ctx.dismissed_person_links.contains(&(
            cid.to_ascii_lowercase(),
            stat.email.clone(),
        )) || ctx.dismissed_person_links.contains(&(
            canonical_company_id(&bucket.primary_domain),
            stat.email.clone(),
        ));
        if is_dismissed {
            continue;
        }
        let cand = CompanyLinkSuggestionDTO {
            email: stat.email.clone(),
            name: stat.name.clone(),
            count: cnt,
            reason: format!("{} ({}) is in {cnt} meetings with {}", stat.name, stat.email, bucket.name),
        };
        match best_link_for_company.get(&cid) {
            Some(prev) if cand.count <= prev.count => {}
            _ => {
                best_link_for_company.insert(cid, cand);
            }
        }
    }

    let summaries: Vec<CompanySummary> = by_company
        .into_values()
        .map(|b| {
            let mut domains_vec: Vec<String> = b.domains.into_iter().collect();
            domains_vec.sort();
            let offer_dismissed = ctx.dismissed_rule_offers.contains(&b.id.to_ascii_lowercase())
                || ctx
                    .dismissed_rule_offers
                    .contains(&canonical_company_id(&b.primary_domain))
                || ctx
                    .dismissed_rule_offers
                    .contains(&b.primary_domain.to_ascii_lowercase());
            let mut rule_offer = None;
            if !company_rule_keys.contains(&b.id.to_ascii_lowercase())
                && !offer_dismissed
                && b.unfiled_count >= 1
            {
                if let Some((top_fid, _)) = b
                    .folder_counts
                    .iter()
                    .filter(|(_, c)| **c >= 2)
                    .max_by(|(fid_a, cnt_a), (fid_b, cnt_b)| {
                        cnt_a.cmp(cnt_b).then_with(|| fid_b.cmp(fid_a))
                    })
                {
                    if let Some(&fname) = live_folders.get(top_fid.as_str()) {
                        rule_offer = Some(RuleOfferDTO {
                            folder_id: top_fid.clone(),
                            folder_name: fname.to_string(),
                            unfiled_count: b.unfiled_count,
                        });
                    }
                }
            }

            let mut members: Vec<CompanyMemberSummary> = b
                .members
                .into_iter()
                .map(|(canon_key, acc)| {
                    let prof = ctx.person_index.profile_for(&canon_key);
                    let canon_email = prof
                        .and_then(|p| p.emails.iter().find(|e| !e.trim().is_empty()).cloned())
                        .or_else(|| crate::person_merges::is_email_identity(&canon_key).then(|| canon_key.clone()))
                        .or_else(|| acc.best_person.email.clone());
                    let canon_name = prof
                        .map(|p| p.preferred_name.trim().to_string())
                        .filter(|n| !n.is_empty())
                        .or_else(|| acc.primary_person.as_ref().and_then(|p| p.name.clone()))
                        .or_else(|| acc.best_person.name.clone())
                        .unwrap_or_else(|| {
                            Person {
                                name: None,
                                email: canon_email.clone(),
                            }
                            .display_name()
                        });
                    let canon_dom = canon_email
                        .as_deref()
                        .and_then(|e| {
                            Person {
                                name: None,
                                email: Some(e.to_string()),
                            }
                            .domain()
                        })
                        .or_else(|| acc.best_person.domain());
                    let via_link = canon_dom
                        .as_deref()
                        .is_some_and(|d| !domains_vec.iter().any(|cd| cd == d));
                    CompanyMemberSummary {
                        key: canon_key,
                        name: canon_name,
                        email: canon_email,
                        domain: canon_dom,
                        via_link,
                        count: acc.count,
                    }
                })
                .collect();
            members.sort_by(|a, c| {
                c.count
                    .cmp(&a.count)
                    .then_with(|| compare_name(&a.name, &c.name))
                    .then_with(|| a.key.cmp(&c.key))
            });

            let link_suggestion = best_link_for_company.remove(&b.id);
            let people_count = members.len();
            CompanySummary {
                id: b.id,
                domain: b.primary_domain,
                domains: domains_vec,
                name: b.name,
                count: b.count,
                people: people_count,
                members,
                last_at: b.last,
                rule_offer,
                link_suggestion,
            }
        })
        .collect();

    let canonical_custom_order: Vec<String> = custom_order
        .iter()
        .map(|raw| ctx.company_index.canonical_id(raw))
        .collect();

    sort_sidebar_items(
        summaries,
        mode,
        &canonical_custom_order,
        limit,
        |c| c.id.as_str(),
        |c| c.name.as_str(),
        |c| c.count,
        |c| Some(c.last_at.as_str()),
    )
}

/// Aggregates external companies across meetings, respecting `hidden` and `only` filters.
pub fn aggregate_companies(
    items: &[Item],
    own: &HashSet<String>,
    limit: Option<usize>,
    mode: SidebarSortMode,
    custom_order: &[String],
    hidden: &HashSet<String>,
    only: Option<&HashSet<String>>,
) -> Vec<CompanySummary> {
    aggregate_companies_with_context(
        items,
        own,
        &[],
        &[],
        None,
        &HashSet::new(),
        limit,
        mode,
        custom_order,
        hidden,
        only,
        &OrgGraphContext::default(),
    )
}

fn person_matches_key_set(canonical_key: &str, set: &HashSet<String>, index: &PersonAliasIndex) -> bool {
    if set.is_empty() {
        return false;
    }
    let vars = index.all_identity_keys(canonical_key);
    if vars.iter().any(|v| set.contains(v)) {
        return true;
    }
    false
}

/// Aggregates people across meetings with merged profile resolution (`emails`, `aliasKeys`, preferred name).
pub fn aggregate_people_with_context(
    items: &[Item],
    excluding_email: Option<&str>,
    limit: Option<usize>,
    mode: SidebarSortMode,
    custom_order: &[String],
    hidden: &HashSet<String>,
    only: Option<&HashSet<String>>,
    ctx: &OrgGraphContext,
) -> Vec<PersonSummary> {
    let me = excluding_email
        .map(|e| e.trim().to_ascii_lowercase())
        .filter(|e| !e.is_empty());
    let mut expanded_hidden: HashSet<String> = HashSet::new();
    for h in hidden {
        expanded_hidden.extend(ctx.person_index.all_identity_keys(h));
    }
    let expanded_only: Option<HashSet<String>> = only.map(|set| {
        let mut out = HashSet::new();
        for k in set {
            out.extend(ctx.person_index.all_identity_keys(k));
        }
        out
    });

    struct Bucket {
        canonical_key: String,
        best_person: Person,
        primary_person: Option<Person>,
        discovered_emails: HashSet<String>,
        discovered_keys: HashSet<String>,
        count: usize,
        last: String,
    }

    let mut by_key: HashMap<String, Bucket> = HashMap::new();
    for item in items.iter().filter(|i| i.kind == "meeting") {
        let mut seen_in_meeting = HashSet::new();
        for p in &item.people {
            let raw_key = p.key();
            if raw_key.is_empty() {
                continue;
            }
            let canon_key = ctx.person_index.canonical_person_key(p);
            if canon_key.is_empty() || !seen_in_meeting.insert(canon_key.clone()) {
                continue;
            }
            if let Some(ref my_email) = me {
                if p.email
                    .as_deref()
                    .map(|e| e.trim().eq_ignore_ascii_case(my_email))
                    .unwrap_or(false)
                    || ctx.person_index.all_identity_keys(&canon_key).contains(my_email)
                {
                    continue;
                }
            }
            if person_matches_key_set(&canon_key, &expanded_hidden, &ctx.person_index) {
                continue;
            }
            if let Some(ref filter) = expanded_only {
                if !person_matches_key_set(&canon_key, filter, &ctx.person_index) {
                    continue;
                }
            }

            let entry = by_key.entry(canon_key.clone()).or_insert_with(|| Bucket {
                canonical_key: canon_key.clone(),
                best_person: p.clone(),
                primary_person: (raw_key == canon_key).then(|| p.clone()),
                discovered_emails: HashSet::new(),
                discovered_keys: HashSet::new(),
                count: 0,
                last: item.date.clone(),
            });
            entry.count += 1;
            if let Some(ref em) = p.email {
                let norm_em = normalized_person_key(em);
                if !norm_em.is_empty() {
                    entry.discovered_emails.insert(norm_em);
                }
            }
            entry.discovered_keys.insert(raw_key.clone());
            if item.date > entry.last {
                entry.last = item.date.clone();
            }
            if entry.best_person.name.is_none() && p.name.is_some() {
                entry.best_person = p.clone();
            }
            if entry.primary_person.is_none() && raw_key == canon_key {
                entry.primary_person = Some(p.clone());
            } else if raw_key == canon_key
                && entry
                    .primary_person
                    .as_ref()
                    .is_some_and(|x| x.name.is_none())
                && p.name.is_some()
            {
                entry.primary_person = Some(p.clone());
            }
        }
    }

    let summaries: Vec<PersonSummary> = by_key
        .into_values()
        .map(|b| {
            let prof = ctx.person_index.profile_for(&b.canonical_key);
            let primary_variants: HashSet<String> =
                person_key_variants(&b.canonical_key).into_iter().collect();

            let mut primary_email: Option<String> =
                if crate::person_merges::is_email_identity(&b.canonical_key) {
                    Some(b.canonical_key.clone())
                } else {
                    None
                };
            if primary_email.is_none() {
                if let Some(p) = prof {
                    primary_email = p
                        .emails
                        .iter()
                        .map(|e| normalized_person_key(e))
                        .find(|e| crate::person_merges::is_email_identity(e));
                }
            }
            if primary_email.is_none() {
                primary_email = b
                    .primary_person
                    .as_ref()
                    .and_then(|p| p.email.as_deref())
                    .or(b.best_person.email.as_deref())
                    .map(normalized_person_key)
                    .filter(|e| !e.is_empty());
            }

            let mut extra_emails: Vec<String> = Vec::new();
            let mut push_extra_email = |e: String| {
                if !e.is_empty()
                    && primary_email.as_deref() != Some(e.as_str())
                    && !extra_emails.contains(&e)
                {
                    extra_emails.push(e);
                }
            };
            if let Some(p) = prof {
                for e in &p.emails {
                    push_extra_email(normalized_person_key(e));
                }
                for a in &p.alias_keys {
                    let na = normalized_person_key(a);
                    if crate::person_merges::is_email_identity(&na) {
                        push_extra_email(na);
                    }
                }
            }
            for e in &b.discovered_emails {
                push_extra_email(e.clone());
            }
            extra_emails.sort();

            let mut emails = Vec::new();
            if let Some(ref pe) = primary_email {
                emails.push(pe.clone());
            }
            emails.extend(extra_emails);

            let mut alias_keys: Vec<String> = Vec::new();
            let mut push_alias = |raw: String| {
                let norm = normalized_person_key(&raw);
                if !norm.is_empty()
                    && !primary_variants.contains(&norm)
                    && !alias_keys.contains(&norm)
                {
                    alias_keys.push(norm);
                }
            };
            if let Some(p) = prof {
                for a in &p.alias_keys {
                    push_alias(a.clone());
                }
                for e in &p.emails {
                    push_alias(e.clone());
                }
            }
            for k in &b.discovered_keys {
                push_alias(k.clone());
            }
            for e in &b.discovered_emails {
                push_alias(e.clone());
            }
            alias_keys.sort();

            let display_name = prof
                .map(|p| p.preferred_name.trim().to_string())
                .filter(|n| !n.is_empty())
                .or_else(|| {
                    b.primary_person
                        .as_ref()
                        .filter(|p| p.name.is_some())
                        .map(|p| p.display_name())
                })
                .or_else(|| b.best_person.name.clone())
                .unwrap_or_else(|| {
                    Person {
                        name: None,
                        email: primary_email.clone(),
                    }
                    .display_name()
                });
            let domain = primary_email.as_deref().and_then(|e| {
                Person {
                    name: None,
                    email: Some(e.to_string()),
                }
                .domain()
            });

            PersonSummary {
                key: b.canonical_key,
                name: display_name,
                email: primary_email,
                domain,
                emails,
                alias_keys,
                count: b.count,
                last_at: b.last,
            }
        })
        .collect();

    let canonical_custom_order: Vec<String> = custom_order
        .iter()
        .map(|raw| ctx.person_index.canonical_key(raw))
        .collect();

    sort_sidebar_items(
        summaries,
        mode,
        &canonical_custom_order,
        limit,
        |p| p.key.as_str(),
        |p| p.name.as_str(),
        |p| p.count,
        |p| Some(p.last_at.as_str()),
    )
}

/// Aggregates people across meetings, excluding `user_email` and respecting `hidden` / `only`.
pub fn aggregate_people(
    items: &[Item],
    excluding_email: Option<&str>,
    limit: Option<usize>,
    mode: SidebarSortMode,
    custom_order: &[String],
    hidden: &HashSet<String>,
    only: Option<&HashSet<String>>,
) -> Vec<PersonSummary> {
    aggregate_people_with_context(
        items,
        excluding_email,
        limit,
        mode,
        custom_order,
        hidden,
        only,
        &OrgGraphContext::default(),
    )
}

#[derive(Debug, Clone)]
pub struct FolderMembers {
    pub id: String,
    pub name: String,
    pub order: usize,
    pub item_ids: Vec<String>,
}

/// Smart folder suggestions for an unfiled meeting based on shared external attendees/domains.
pub fn suggest_folders_for_meeting(
    item_id: &str,
    people: &[Person],
    folders: &[FolderMembers],
    people_by_item: &HashMap<String, Vec<Person>>,
    own: &HashSet<String>,
    limit: usize,
) -> Vec<Suggestion> {
    suggest_folders_for_meeting_with_index(
        item_id,
        people,
        folders,
        people_by_item,
        own,
        limit,
        &PersonAliasIndex::default(),
        &CompanyAliasIndex::default(),
    )
}

fn suggest_folders_for_meeting_with_index(
    item_id: &str,
    people: &[Person],
    folders: &[FolderMembers],
    people_by_item: &HashMap<String, Vec<Person>>,
    own: &HashSet<String>,
    limit: usize,
    person_index: &PersonAliasIndex,
    company_index: &CompanyAliasIndex,
) -> Vec<Suggestion> {
    let external_person_keys: HashSet<String> = people
        .iter()
        .filter(|p| !p.domain().is_some_and(|d| own.contains(&d)))
        .map(|p| person_index.canonical_person_key(p))
        .filter(|k| !k.is_empty())
        .collect();
    let company_cids: HashMap<String, String> = company_domains(people, own)
        .into_iter()
        .map(|d| (company_index.canonical_id_for_domain(&d), d))
        .collect();
    if external_person_keys.is_empty() && company_cids.is_empty() {
        return Vec::new();
    }

    struct Score<'a> {
        folder: &'a FolderMembers,
        points: usize,
        shared_person: Option<String>,
        domain_hits: HashMap<String, usize>,
    }

    let mut scored: Vec<Score<'_>> = Vec::new();
    for folder in folders {
        if folder.item_ids.iter().any(|id| id == item_id) {
            continue;
        }
        let mut s = Score {
            folder,
            points: 0,
            shared_person: None,
            domain_hits: HashMap::new(),
        };
        for other_id in &folder.item_ids {
            let Some(other_people) = people_by_item.get(other_id) else {
                continue;
            };
            if other_people.is_empty() {
                continue;
            }
            if let Some(shared) = other_people.iter().find(|p| {
                let is_own = p.domain().is_some_and(|d| own.contains(&d));
                let ck = person_index.canonical_person_key(p);
                !is_own && !ck.is_empty() && external_person_keys.contains(&ck)
            }) {
                s.points += 2;
                if s.shared_person.is_none() {
                    let ck = person_index.canonical_person_key(shared);
                    let display = person_index
                        .profile_for(&ck)
                        .map(|pr| pr.preferred_name.trim().to_string())
                        .filter(|n| !n.is_empty())
                        .unwrap_or_else(|| shared.display_name());
                    s.shared_person = Some(display);
                }
            }
            let mut matched_cids = HashSet::new();
            for d in company_domains(other_people, own) {
                let cid = company_index.canonical_id_for_domain(&d);
                if let Some(label_dom) = company_cids.get(&cid) {
                    if matched_cids.insert(cid) {
                        s.points += 1;
                        *s.domain_hits.entry(label_dom.clone()).or_default() += 1;
                    }
                }
            }
        }
        if s.points > 0 {
            scored.push(s);
        }
    }

    scored.sort_by(|a, b| {
        b.points
            .cmp(&a.points)
            .then_with(|| a.folder.order.cmp(&b.folder.order))
    });

    scored
        .into_iter()
        .take(limit)
        .map(|s| {
            let reason = if let Some((domain, n)) = s.domain_hits.iter().max_by_key(|(_, n)| *n) {
                if *n == 1 {
                    format!("1 meeting with {domain} is here")
                } else {
                    format!("{n} meetings with {domain} are here")
                }
            } else {
                format!(
                    "{} is in meetings here",
                    s.shared_person
                        .as_deref()
                        .unwrap_or("Someone from this meeting")
                )
            };
            Suggestion {
                kind: "folder".to_string(),
                folder_id: Some(s.folder.id.clone()),
                name: s.folder.name.clone(),
                reason,
            }
        })
        .collect()
}

/// Deterministic offline-safe auto-tagger suggesting 1–3 lowercase tags from URL, app, and keywords.
pub fn auto_tags(
    title: &str,
    text: &str,
    app_name: Option<&str>,
    bundle_id: Option<&str>,
    url: Option<&str>,
    kind: &str,
) -> Vec<String> {
    let mut result: Vec<String> = Vec::new();
    fn push_tag(result: &mut Vec<String>, tag: &str) {
        if result.len() < 3 && !result.iter().any(|t| t == tag) {
            result.push(tag.to_string());
        }
    }

    // 1. URL domain signals
    let mut matched_url = false;
    if let Some(raw_url) = url.map(str::trim).filter(|s| !s.is_empty()) {
        let host = Url::parse(raw_url)
            .ok()
            .and_then(|u| u.host_str().map(str::to_lowercase))
            .or_else(|| {
                Url::parse(&format!("https://{raw_url}"))
                    .ok()
                    .and_then(|u| u.host_str().map(str::to_lowercase))
            })
            .unwrap_or_else(|| raw_url.to_lowercase());
        if let Some(tag) = domain_auto_tag(&host, kind) {
            push_tag(&mut result, tag);
            matched_url = true;
        }
    }

    // 2. App / process / bundle signals
    if !matched_url {
        if let Some(tag) = app_auto_tag(app_name, bundle_id, kind) {
            push_tag(&mut result, tag);
        }
    }

    // 3. Topic keyword signals
    let combined = format!("{title} {text}").to_lowercase();
    let words: HashSet<&str> = combined
        .split(|c: char| !c.is_alphanumeric() && c != '-')
        .filter(|w| !w.is_empty())
        .collect();

    if !words.is_empty() {
        for (tag, keywords) in TOPIC_AUTO_TAG_RULES {
            if result.len() >= 3 {
                break;
            }
            if keywords.iter().any(|kw| {
                if kw.contains(' ') {
                    combined.contains(kw)
                } else {
                    words.contains(kw)
                }
            }) {
                push_tag(&mut result, tag);
            }
        }
    }

    result
}

fn domain_auto_tag(host: &str, kind: &str) -> Option<&'static str> {
    if host == "teams.microsoft.com" || host.ends_with(".teams.microsoft.com") {
        return if kind == "meeting" { None } else { Some("chat") };
    }
    const RULES: &[(&str, &[&str])] = &[
        (
            "email",
            &[
                "mail.google.com",
                "mail.proton.me",
                "outlook.live.com",
                "outlook.office.com",
                "superhuman.com",
                "fastmail.com",
                "app.hey.com",
                "hey.com",
            ],
        ),
        (
            "chat",
            &[
                "slack.com",
                "discord.com",
                "web.whatsapp.com",
                "web.telegram.org",
                "messages.google.com",
            ],
        ),
        (
            "code",
            &[
                "github.com",
                "gitlab.com",
                "bitbucket.org",
                "stackoverflow.com",
                "vercel.com",
                "replit.com",
                "codesandbox.io",
            ],
        ),
        ("design", &["figma.com", "framer.com", "dribbble.com", "miro.com"]),
        (
            "docs",
            &[
                "docs.google.com",
                "notion.so",
                "notion.site",
                "coda.io",
                "craft.do",
                "confluence",
            ],
        ),
        (
            "tasks",
            &[
                "linear.app",
                "atlassian.net",
                "jira",
                "asana.com",
                "trello.com",
                "shortcut.com",
                "height.app",
            ],
        ),
        ("calendar", &["calendar.google.com", "cal.com", "calendly.com"]),
    ];

    let labels: Vec<&str> = host.split('.').collect();
    for (tag, hosts) in RULES {
        if hosts.iter().any(|rule_host| {
            if rule_host.contains('.') {
                host == *rule_host || host.ends_with(&format!(".{rule_host}"))
            } else {
                labels.contains(rule_host)
            }
        }) {
            return Some(tag);
        }
    }
    if kind != "meeting"
        && (host == "meet.google.com"
            || host.ends_with(".meet.google.com")
            || host == "zoom.us"
            || host.ends_with(".zoom.us"))
    {
        return Some("meeting");
    }
    None
}

fn app_auto_tag(app_name: Option<&str>, bundle_id: Option<&str>, kind: &str) -> Option<&'static str> {
    let name = app_name.unwrap_or("").trim().to_lowercase();
    let bundle = bundle_id.unwrap_or("").trim().to_lowercase();
    if name.is_empty() && bundle.is_empty() {
        return None;
    }

    const CODE_TOKENS: &[&str] = &[
        "xcode",
        "vscode",
        "code",
        "visual studio",
        "visual studio code",
        "cursor",
        "windsurf",
        "zed",
        "jetbrains",
        "intellij",
        "webstorm",
        "pycharm",
        "goland",
        "clion",
        "rider",
        "sublime",
        "nova",
        "neovim",
        "terminal",
        "windowsterminal",
        "powershell",
        "wt",
        "iterm",
        "warp",
        "ghostty",
        "alacritty",
        "kitty",
        "github desktop",
        "tower",
        "fork",
    ];
    if matches_any_app_token(CODE_TOKENS, &name, &bundle) {
        return Some("code");
    }

    if kind != "meeting" && matches_any_app_token(&["teams", "ms-teams"], &name, &bundle) {
        return Some("chat");
    }

    const CHAT_TOKENS: &[&str] = &[
        "slack",
        "discord",
        "whatsapp",
        "telegram",
        "signal",
        "messages",
        "imessage",
        "messenger",
        "beeper",
        "zulip",
        "element",
    ];
    if matches_any_app_token(CHAT_TOKENS, &name, &bundle) {
        return Some("chat");
    }

    const EMAIL_TOKENS: &[&str] = &[
        "apple.mail",
        "superhuman",
        "spark",
        "mimestream",
        "airmail",
        "thunderbird",
        "outlook",
        "olk",
        "canary mail",
        "canarymail",
        "mailmate",
        "postbox",
        "protonmail",
    ];
    if name == "mail" || matches_any_app_token(EMAIL_TOKENS, &name, &bundle) {
        return Some("email");
    }

    const DESIGN_TOKENS: &[&str] = &[
        "figma",
        "sketch",
        "framer",
        "photoshop",
        "illustrator",
        "pixelmator",
        "affinity",
        "blender",
    ];
    if matches_any_app_token(DESIGN_TOKENS, &name, &bundle) {
        return Some("design");
    }

    const DOCS_TOKENS: &[&str] = &[
        "notion",
        "obsidian",
        "apple.notes",
        "onenote",
        "winword",
        "word",
        "bear",
        "craft",
        "ulysses",
        "ia writer",
        "typora",
        "pages",
        "logseq",
        "evernote",
    ];
    if name == "notes" || matches_any_app_token(DOCS_TOKENS, &name, &bundle) {
        return Some("docs");
    }

    const TASKS_TOKENS: &[&str] = &["linear", "jira", "things", "todoist", "asana"];
    if matches_any_app_token(TASKS_TOKENS, &name, &bundle) {
        return Some("tasks");
    }

    const AI_TOKENS: &[&str] = &["claude", "chatgpt", "codex", "perplexity", "conductor"];
    if matches_any_app_token(AI_TOKENS, &name, &bundle) {
        return Some("ai");
    }

    if kind != "meeting"
        && matches_any_app_token(&["zoom", "google meet", "facetime", "webex"], &name, &bundle)
    {
        return Some("meeting");
    }

    None
}

fn matches_any_app_token(tokens: &[&str], name: &str, bundle: &str) -> bool {
    let name_words: HashSet<&str> = name
        .split(|c: char| !c.is_alphanumeric())
        .filter(|s| !s.is_empty())
        .collect();
    let bundle_parts: Vec<&str> = bundle
        .split(|c: char| c == '.' || c == '-' || c == '_')
        .filter(|s| !s.is_empty())
        .collect();
    tokens.iter().any(|token| {
        if token.contains(' ') || token.contains('.') {
            return name.contains(token) || bundle.contains(token);
        }
        if name_words.contains(token) {
            return true;
        }
        bundle_parts.iter().any(|part| {
            *part == *token || (token.len() >= 5 && part.starts_with(token))
        })
    })
}

const TOPIC_AUTO_TAG_RULES: &[(&str, &[&str])] = &[
    (
        "bug",
        &[
            "bug",
            "bugs",
            "crash",
            "crashes",
            "regression",
            "broken",
            "hotfix",
            "stacktrace",
            "exception",
            "rollback",
            "debug",
        ],
    ),
    (
        "pricing",
        &[
            "pricing",
            "price",
            "invoice",
            "billing",
            "subscription",
            "arr",
            "mrr",
            "discount",
            "budget",
            "revenue",
        ],
    ),
    (
        "hiring",
        &[
            "hiring",
            "hire",
            "candidate",
            "interview",
            "recruiting",
            "recruiter",
            "resume",
            "headcount",
            "onboarding",
        ],
    ),
    (
        "design",
        &[
            "design",
            "figma",
            "mockup",
            "wireframe",
            "prototype",
            "typography",
            "layout",
            "ux",
            "ui",
            "brand",
            "canvas",
        ],
    ),
    (
        "standup",
        &[
            "standup",
            "stand-up",
            "daily",
            "blocker",
            "blockers",
            "sprint",
            "retro",
            "retrospective",
            "scrum",
        ],
    ),
    (
        "roadmap",
        &[
            "roadmap",
            "milestone",
            "milestones",
            "quarter",
            "q1",
            "q2",
            "q3",
            "q4",
            "priority",
            "priorities",
            "strategy",
            "okr",
            "okrs",
            "planning",
        ],
    ),
    (
        "legal",
        &[
            "legal",
            "contract",
            "nda",
            "msa",
            "dpa",
            "compliance",
            "gdpr",
            "hipaa",
            "soc2",
            "terms",
            "privacy",
            "attorney",
            "lawyer",
        ],
    ),
    (
        "release",
        &[
            "release",
            "ship",
            "shipping",
            "launch",
            "deploy",
            "deployment",
            "beta",
            "rollout",
            "changelog",
        ],
    ),
    (
        "investor",
        &[
            "investor",
            "investors",
            "fundraise",
            "fundraising",
            "pitch",
            "board",
        ],
    ),
    (
        "customer",
        &[
            "customer",
            "customers",
            "client",
            "clients",
            "prospect",
            "demo",
            "churn",
            "renewal",
            "enterprise",
        ],
    ),
];

/// Organizes feed items in-place (pruning deleted folder IDs, attaching smart folder suggestions)
/// and computes the sorted sidebar summaries (`folders`, `people`, `companies`, `tags`, hidden sets).
fn aggregated_project_meetings_with_context<'a>(
    folder_id: &str,
    items: &'a [Item],
    rules: &[FilingRuleRecord],
    ctx: &OrgGraphContext,
) -> Vec<&'a Item> {
    let mut target_company_keys: HashSet<String> = HashSet::new();
    let mut target_person_keys: HashSet<String> = HashSet::new();
    let mut title_needles: Vec<String> = Vec::new();

    for r in rules {
        if r.folder_id != folder_id {
            continue;
        }
        let trimmed = r.value.trim();
        if trimmed.is_empty() {
            continue;
        }
        match r.kind.as_str() {
            "company" => {
                target_company_keys.extend(ctx.company_index.all_identity_keys(trimmed));
                let key = normalize_company_rule_key(trimmed);
                if !key.is_empty() {
                    target_company_keys.insert(key);
                }
            }
            "person" => {
                target_person_keys.extend(ctx.person_index.all_identity_keys(trimmed));
            }
            "titleContains" => {
                title_needles.push(trimmed.to_lowercase());
            }
            _ => {}
        }
    }

    items
        .iter()
        .filter(|item| {
            if item.kind != "meeting" {
                return false;
            }
            if item.folder_ids.iter().any(|fid| fid == folder_id) {
                return true;
            }
            if !target_company_keys.is_empty()
                && item.company_ids.iter().any(|cid| {
                    !ctx.company_index
                        .all_identity_keys(cid)
                        .is_disjoint(&target_company_keys)
                        || {
                            let key = normalize_company_rule_key(cid);
                            !key.is_empty() && target_company_keys.contains(&key)
                        }
                })
            {
                return true;
            }
            if !target_person_keys.is_empty()
                && item.people.iter().any(|p| {
                    let canon = ctx.person_index.canonical_person_key(p);
                    (!canon.is_empty() && target_person_keys.contains(&canon))
                        || (!p.key().is_empty()
                            && !ctx
                                .person_index
                                .all_identity_keys(&p.key())
                                .is_disjoint(&target_person_keys))
                        || p.email
                            .as_deref()
                            .map(|e| e.trim().to_lowercase())
                            .is_some_and(|e| target_person_keys.contains(&e))
                })
            {
                return true;
            }
            if !title_needles.is_empty() && !item.title.is_empty() {
                let title_lower = item.title.to_lowercase();
                if title_needles.iter().any(|needle| title_lower.contains(needle)) {
                    return true;
                }
            }
            false
        })
        .collect()
}

pub fn organize_feed_items(
    items: &mut [Item],
    folders: &[FolderRecord],
    rules: &[FilingRuleRecord],
    meta_by_meeting: &HashMap<String, MeetingAutoFileMeta>,
    user_email: Option<&str>,
    sidebar_order: SidebarOrderSnapshot,
    people_limit: usize,
    company_limit: Option<usize>,
) -> OrganizedSidebar {
    organize_feed_items_with_context(
        items,
        folders,
        rules,
        meta_by_meeting,
        user_email,
        sidebar_order,
        people_limit,
        company_limit,
        &OrgGraphContext::default(),
    )
}

pub fn organize_feed_items_with_context(
    items: &mut [Item],
    folders: &[FolderRecord],
    rules: &[FilingRuleRecord],
    meta_by_meeting: &HashMap<String, MeetingAutoFileMeta>,
    user_email: Option<&str>,
    sidebar_order: SidebarOrderSnapshot,
    people_limit: usize,
    company_limit: Option<usize>,
    ctx: &OrgGraphContext,
) -> OrganizedSidebar {
    let meeting_people: Vec<&[Person]> = items
        .iter()
        .filter(|i| i.kind == "meeting")
        .map(|i| i.people.as_slice())
        .collect();
    let own = own_domains(user_email, &meeting_people);
    let live_folder_ids: HashSet<&str> = folders.iter().map(|f| f.id.as_str()).collect();

    let mut tag_counts: HashMap<String, (usize, Option<String>)> = HashMap::new();

    for item in items.iter_mut() {
        item.folder_ids
            .retain(|fid| live_folder_ids.contains(fid.as_str()));
        if item.kind == "meeting" {
            let mut by_cid: HashMap<String, (HashSet<String>, String)> = HashMap::new();
            for p in &item.people {
                if let Some(d) = p.domain() {
                    if !is_personal_domain(&d) && !own.contains(&d) {
                        let cid = ctx.company_index.canonical_id_for_domain(&d);
                        let cname = ctx
                            .company_index
                            .profile_for(&cid)
                            .map(|pr| pr.preferred_name.trim().to_string())
                            .filter(|s| !s.is_empty())
                            .unwrap_or_else(|| company_name_for_domain(&d))
                            .to_ascii_lowercase();
                        let canon_pk = ctx.person_index.canonical_person_key(p);
                        let entry = by_cid.entry(cid).or_insert_with(|| (HashSet::new(), cname));
                        if !canon_pk.is_empty() {
                            entry.0.insert(canon_pk);
                        }
                    }
                }
            }
            let mut ranked: Vec<(String, usize, String)> = by_cid
                .into_iter()
                .map(|(cid, (keys, name))| (cid, keys.len(), name))
                .collect();
            ranked.sort_by(|a, b| {
                b.1.cmp(&a.1)
                    .then_with(|| a.2.cmp(&b.2))
                    .then_with(|| a.0.cmp(&b.0))
            });
            item.company_ids = ranked.into_iter().map(|(cid, _, _)| cid).collect();
            if !item.folder_ids.is_empty()
                && meta_by_meeting
                    .get(&item.id)
                    .and_then(|m| m.filed_reason.as_deref())
                    == Some("rule")
            {
                item.filed_reason = Some("rule".to_string());
            } else {
                item.filed_reason = None;
            }
        } else {
            item.company_ids.clear();
            item.filed_reason = None;
        }
        for tag in &item.tags {
            tag_counts
                .entry(tag.clone())
                .and_modify(|(count, last)| {
                    *count += 1;
                    match last {
                        Some(prev) if item.date > *prev => *last = Some(item.date.clone()),
                        None => *last = Some(item.date.clone()),
                        _ => {}
                    }
                })
                .or_insert_with(|| (1, Some(item.date.clone())));
        }
    }

    let people_by_item: HashMap<String, Vec<Person>> = items
        .iter()
        .map(|i| (i.id.clone(), i.people.clone()))
        .collect();

    let members: Vec<FolderMembers> = folders
        .iter()
        .enumerate()
        .map(|(idx, f)| FolderMembers {
            id: f.id.clone(),
            name: f.name.clone(),
            order: idx,
            item_ids: items
                .iter()
                .filter(|i| i.folder_ids.iter().any(|fid| fid == &f.id))
                .map(|i| i.id.clone())
                .collect(),
        })
        .collect();

    for item in items.iter_mut() {
        if item.kind == "meeting"
            && item.folder_ids.is_empty()
            && !ctx.dismissed_filing_suggestions.contains(&item.id)
        {
            item.suggestions = suggest_folders_for_meeting_with_index(
                &item.id,
                &item.people,
                &members,
                &people_by_item,
                &own,
                2,
                &ctx.person_index,
                &ctx.company_index,
            );
        } else {
            item.suggestions.clear();
        }
    }

    let live_rules: Vec<FilingRuleRecord> = rules
        .iter()
        .filter(|r| live_folder_ids.contains(r.folder_id.as_str()))
        .cloned()
        .collect();

    let raw_folders: Vec<FolderSummary> = folders
        .iter()
        .map(|f| {
            let agg = aggregated_project_meetings_with_context(&f.id, items, &live_rules, ctx);
            let last_at = agg.iter().map(|i| i.date.as_str()).max().map(str::to_string);
            FolderSummary {
                id: f.id.clone(),
                name: f.name.clone(),
                count: agg.len(),
                built_in: f.built_in,
                origin: if f.built_in {
                    "template".to_string()
                } else {
                    "user".to_string()
                },
                emoji: normalize_folder_emoji(f.emoji.as_deref()),
                last_at,
            }
        })
        .collect();

    let sorted_folders = sort_sidebar_items(
        raw_folders,
        sidebar_order.sort.folders,
        &sidebar_order.custom_order.folders,
        None,
        |f| f.id.as_str(),
        |f| f.name.as_str(),
        |f| f.count,
        |f| f.last_at.as_deref(),
    );

    let raw_tags: Vec<TagSummary> = tag_counts
        .into_iter()
        .map(|(name, (count, last_at))| TagSummary {
            name,
            count,
            last_at,
        })
        .collect();
    let sorted_tags = sort_sidebar_items(
        raw_tags,
        sidebar_order.sort.tags,
        &sidebar_order.custom_order.tags,
        None,
        |t| t.name.as_str(),
        |t| t.name.as_str(),
        |t| t.count,
        |t| t.last_at.as_deref(),
    );

    let hidden_people_set: HashSet<String> = sidebar_order.hidden.people.iter().cloned().collect();
    let hidden_companies_set: HashSet<String> =
        sidebar_order.hidden.companies.iter().cloned().collect();

    let people = aggregate_people_with_context(
        items,
        user_email,
        Some(people_limit),
        sidebar_order.sort.people,
        &sidebar_order.custom_order.people,
        &hidden_people_set,
        None,
        ctx,
    );
    let companies = aggregate_companies_with_context(
        items,
        &own,
        &live_rules,
        folders,
        user_email,
        &hidden_people_set,
        company_limit,
        sidebar_order.sort.companies,
        &sidebar_order.custom_order.companies,
        &hidden_companies_set,
        None,
        ctx,
    );
    let hidden_people = if hidden_people_set.is_empty() {
        Vec::new()
    } else {
        aggregate_people_with_context(
            items,
            user_email,
            None,
            SidebarSortMode::Az,
            &[],
            &HashSet::new(),
            Some(&hidden_people_set),
            ctx,
        )
    };
    let hidden_companies = if hidden_companies_set.is_empty() {
        Vec::new()
    } else {
        aggregate_companies_with_context(
            items,
            &own,
            &live_rules,
            folders,
            user_email,
            &hidden_people_set,
            None,
            SidebarSortMode::Az,
            &[],
            &HashSet::new(),
            Some(&hidden_companies_set),
            ctx,
        )
    };

    let mut own_domains_list: Vec<String> = own.into_iter().collect();
    own_domains_list.sort();

    OrganizedSidebar {
        folders: sorted_folders,
        rules: live_rules,
        people,
        companies,
        hidden_people,
        hidden_companies,
        tags: sorted_tags,
        sidebar_order,
        own_domains: own_domains_list,
    }
}

// ---------------------------------------------------------------------------
// Internal string / sorting helpers
// ---------------------------------------------------------------------------

fn collapse_whitespace(s: &str) -> String {
    s.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn deduplicated_strings(values: &[String]) -> Vec<String> {
    let mut seen = HashSet::new();
    let mut out = Vec::new();
    for raw in values {
        let trimmed = raw.trim();
        if !trimmed.is_empty() && seen.insert(trimmed.to_string()) {
            out.push(trimmed.to_string());
        }
    }
    out
}

fn capitalize_word(word: &str) -> String {
    let mut chars = word.chars();
    match chars.next() {
        None => String::new(),
        Some(first) => {
            let mut out = first.to_uppercase().to_string();
            out.push_str(chars.as_str());
            out
        }
    }
}

fn compare_name(lhs: &str, rhs: &str) -> Ordering {
    lhs.to_lowercase()
        .cmp(&rhs.to_lowercase())
        .then_with(|| lhs.cmp(rhs))
}

fn compare_recent(lhs: Option<&str>, rhs: Option<&str>) -> Ordering {
    let a = lhs.unwrap_or("");
    let b = rhs.unwrap_or("");
    if a == b {
        return Ordering::Equal;
    }
    if a.is_empty() {
        return Ordering::Greater;
    }
    if b.is_empty() {
        return Ordering::Less;
    }
    b.cmp(a)
}

#[cfg(test)]
pub(crate) fn make_meeting_record(id: &str, folder_id: Option<&str>) -> crate::db::MeetingRecord {
    crate::db::MeetingRecord {
        id: id.to_string(),
        title: "Sync".to_string(),
        started_at: "2026-12-01T10:00:00Z".to_string(),
        ended_at: None,
        scheduled_start: None,
        scheduled_end: None,
        duration_seconds: 600.0,
        word_count: 100,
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
        folder_id: folder_id.map(str::to_string),
        pinned: false,
        template_id: None,
        active_jsonl_path: None,
        tags: vec![],
        enhanced_notes_engine: None,
        screen_scenes: Vec::new(),
        calendar_event_id: None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::TempDir;

    #[test]
    fn folder_crud_and_exact_error_messages() {
        let tmp = TempDir::new().unwrap();
        let store = DataStore::open(tmp.path().join("org.db")).unwrap();

        assert_eq!(
            create_folder(&store, "   ", None).unwrap_err().to_string(),
            "Give the folder a name."
        );
        assert_eq!(
            create_folder(&store, "1:1s", None).unwrap_err().to_string(),
            "A folder called “1:1s” already exists."
        );
        assert_eq!(
            create_folder(&store, "Q4 Planning", Some("not-a-meeting"))
                .unwrap_err()
                .to_string(),
            "Only meetings go in folders. Use tags for memos and dictations."
        );
        // Rollback ensured "Q4 Planning" was not left behind.
        store.insert_meeting(&make_meeting_record("m1", None)).unwrap();
        let folder = create_folder(&store, "Q4   Planning", Some("m1")).unwrap();
        assert_eq!(folder.name, "Q4 Planning");
        assert_eq!(
            store.get_meeting("m1").unwrap().unwrap().folder_id.as_deref(),
            Some(folder.id.as_str())
        );

        rename_folder(&store, &folder.id, "Q4 Roadmap").unwrap();
        assert_eq!(
            store.get_folder(&folder.id).unwrap().unwrap().name,
            "Q4 Roadmap"
        );

        delete_folder(&store, &folder.id).unwrap();
        assert_eq!(store.get_meeting("m1").unwrap().unwrap().folder_id, None);
        assert_eq!(
            delete_folder(&store, &folder.id).unwrap_err().to_string(),
            "That folder no longer exists."
        );
    }

    #[test]
    fn companies_people_hidden_and_smart_suggestions() {
        assert_eq!(company_name_for_domain("eng.acme.co.uk"), "Acme");
        assert_eq!(
            company_name_for_domain("northwind-traders.com"),
            "Northwind Traders"
        );

        let folders = vec![FolderRecord {
            id: "f-acme".to_string(),
            name: "Acme Corp".to_string(),
            emoji: None,
            built_in: false,
            created_at: "2026-11-01T00:00:00Z".to_string(),
        }];

        let mut items = vec![
            Item {
                id: "m1".to_string(),
                kind: "meeting".to_string(),
                title: "Acme Kickoff".to_string(),
                text: String::new(),
                date: "2026-11-28T10:00:00Z".to_string(),
                app_name: Some("Zoom".to_string()),
                bundle_id: None,
                url: None,
                duration_seconds: Some(1800.0),
                word_count: Some(500),
                folder_path: None,
                people: vec![
                    Person {
                        name: Some("Me".to_string()),
                        email: Some("me@resonant.ai".to_string()),
                    },
                    Person {
                        name: Some("Jane".to_string()),
                        email: Some("jane@acme.com".to_string()),
                    },
                    Person {
                        name: Some("Friend".to_string()),
                        email: Some("friend@gmail.com".to_string()),
                    },
                ],
                folder_ids: vec!["f-acme".to_string()],
                company_ids: vec![],
                tags: vec!["customer".to_string()],
                suggestions: vec![],
                filed_reason: None,
                notes_preview: None,
                has_notes: false,
                has_transcript: false,
                calendar_event_id: None,
                can_continue: None,
                reply_text: None,
                command_steps: None,
            },
            Item {
                id: "m2".to_string(),
                kind: "meeting".to_string(),
                title: "Acme Followup".to_string(),
                text: String::new(),
                date: "2026-12-01T10:00:00Z".to_string(),
                app_name: Some("Zoom".to_string()),
                bundle_id: None,
                url: None,
                duration_seconds: Some(900.0),
                word_count: Some(300),
                folder_path: None,
                people: vec![Person {
                    name: Some("Jane".to_string()),
                    email: Some("jane@acme.com".to_string()),
                }],
                folder_ids: vec![],
                company_ids: vec![],
                tags: vec![],
                suggestions: vec![],
                filed_reason: None,
                notes_preview: None,
                has_notes: false,
                has_transcript: false,
                calendar_event_id: None,
                can_continue: None,
                reply_text: None,
                command_steps: None,
            },
        ];

        let mut sidebar = SidebarOrderSnapshot::default();
        sidebar.hidden.people = vec!["friend@gmail.com".to_string()];

        let empty_rules: Vec<FilingRuleRecord> = Vec::new();
        let empty_meta: HashMap<String, MeetingAutoFileMeta> = HashMap::new();
        let organized = organize_feed_items(
            &mut items,
            &folders,
            &empty_rules,
            &empty_meta,
            Some("me@resonant.ai"),
            sidebar,
            8,
            None,
        );

        // Personal domain (gmail) and own domain (resonant.ai) excluded from companies.
        assert_eq!(organized.companies.len(), 1);
        assert_eq!(organized.companies[0].domain, "acme.com");
        assert_eq!(organized.companies[0].name, "Acme");
        assert_eq!(organized.companies[0].count, 2);

        // Self excluded, hidden friend separated into hidden_people.
        assert_eq!(organized.people.len(), 1);
        assert_eq!(organized.people[0].key, "jane@acme.com");
        assert_eq!(organized.hidden_people.len(), 1);
        assert_eq!(organized.hidden_people[0].key, "friend@gmail.com");

        // Unfiled m2 receives smart suggestion for Acme Corp folder!
        assert_eq!(items[1].suggestions.len(), 1);
        assert_eq!(items[1].suggestions[0].folder_id.as_deref(), Some("f-acme"));
        assert_eq!(
            items[1].suggestions[0].reason,
            "1 meeting with acme.com is here"
        );
    }

    #[test]
    fn auto_tags_and_sidebar_order_persistence() {
        let tags = auto_tags(
            "Q4 Roadmap Bug Triage",
            "Fixing a crash before the beta release",
            Some("Visual Studio Code"),
            Some("code.exe"),
            Some("https://github.com/org/repo/issues/1"),
            "dictation",
        );
        assert_eq!(tags, vec!["code", "bug", "roadmap"]);

        let tmp = TempDir::new().unwrap();
        let store = DataStore::open(tmp.path().join("sidebar.db")).unwrap();
        set_hidden(
            &store,
            SidebarSection::Companies,
            &["hidden.io".to_string()],
            true,
        )
        .unwrap();
        let snap = set_sidebar_order(
            &store,
            SidebarSection::Companies,
            None,
            Some(&["acme.com".to_string(), "beta.io".to_string()]),
        )
        .unwrap();
        assert_eq!(snap.sort.companies, SidebarSortMode::Custom);
        assert_eq!(snap.custom_order.companies, vec!["acme.com", "beta.io"]);
        assert_eq!(snap.hidden.companies, vec!["hidden.io"]);
    }

    #[test]
    fn aggregated_project_counts_and_attendee_company_ranking() {
        let vc = FolderRecord {
            id: "f-vc".to_string(),
            name: "VC".to_string(),
            emoji: None,
            built_in: false,
            created_at: "2026-11-01T00:00:00Z".to_string(),
        };
        let rules = vec![
            FilingRuleRecord {
                id: "r-co".to_string(),
                folder_id: "f-vc".to_string(),
                kind: "company".to_string(),
                value: "co_dom_acme.com".to_string(),
            },
            FilingRuleRecord {
                id: "r-per".to_string(),
                folder_id: "f-vc".to_string(),
                kind: "person".to_string(),
                value: "vip@other.org".to_string(),
            },
            FilingRuleRecord {
                id: "r-title".to_string(),
                folder_id: "f-vc".to_string(),
                kind: "titleContains".to_string(),
                value: "Demo Day".to_string(),
            },
        ];
        let make_item = |id: &str, kind: &str, title: &str, date: &str, people: Vec<Person>, folder_ids: Vec<&str>| Item {
            id: id.to_string(),
            kind: kind.to_string(),
            title: title.to_string(),
            text: String::new(),
            date: date.to_string(),
            app_name: Some("Zoom".to_string()),
            bundle_id: None,
            url: None,
            duration_seconds: Some(600.0),
            word_count: Some(100),
            folder_path: None,
            people,
            company_ids: vec![],
            folder_ids: folder_ids.into_iter().map(str::to_string).collect(),
            tags: vec![],
            suggestions: vec![],
            filed_reason: None,
            notes_preview: None,
            has_notes: false,
            has_transcript: false,
            calendar_event_id: None,
            can_continue: None,
            reply_text: None,
            command_steps: None,
        };
        let mut items = vec![
            make_item("d1", "dictation", "Demo Day scratch", "2026-12-03T10:00:00Z", vec![], vec!["f-vc"]),
            make_item(
                "m-direct",
                "meeting",
                "Direct",
                "2026-11-10T10:00:00Z",
                vec![Person { name: Some("Founder".to_string()), email: Some("founder@startup.io".to_string()) }],
                vec!["f-vc"],
            ),
            make_item(
                "m-co",
                "meeting",
                "Co-hosted",
                "2026-12-01T10:00:00Z",
                vec![
                    Person { name: Some("B1".to_string()), email: Some("b1@beta.com".to_string()) },
                    Person { name: Some("B2".to_string()), email: Some("b2@beta.com".to_string()) },
                    Person { name: Some("A1".to_string()), email: Some("a1@acme.com".to_string()) },
                ],
                vec![],
            ),
            make_item(
                "m-person",
                "meeting",
                "VIP 1:1",
                "2026-11-15T10:00:00Z",
                vec![Person { name: Some("VIP".to_string()), email: Some("vip@other.org".to_string()) }],
                vec![],
            ),
            make_item("m-title", "meeting", "Q4 Demo Day Dry Run", "2026-11-20T10:00:00Z", vec![], vec![]),
            make_item(
                "m-tie",
                "meeting",
                "Tie break",
                "2026-11-05T10:00:00Z",
                vec![
                    Person { name: Some("Z".to_string()), email: Some("z@zeta.com".to_string()) },
                    Person { name: Some("A".to_string()), email: Some("a@alpha.com".to_string()) },
                ],
                vec!["f-vc"],
            ),
        ];

        let organized = organize_feed_items(
            &mut items,
            &[vc],
            &rules,
            &HashMap::new(),
            Some("me@resonant.ai"),
            SidebarOrderSnapshot::default(),
            50,
            None,
        );

        assert_eq!(organized.folders.len(), 1);
        assert_eq!(organized.folders[0].count, 5);
        assert_eq!(organized.folders[0].last_at.as_deref(), Some("2026-12-01T10:00:00Z"));
        assert_eq!(items[2].company_ids, vec!["co_dom_beta.com", "co_dom_acme.com"]);
        assert_eq!(items[5].company_ids, vec!["co_dom_alpha.com", "co_dom_zeta.com"]);
        assert_eq!(organized.own_domains, vec!["resonant.ai"]);
    }

    #[test]
    fn rename_tag_updates_all_item_tables_and_sidebar_with_case_collision_merge() {
        let tmp = TempDir::new().unwrap();
        let store = DataStore::open(tmp.path().join("tags.db")).unwrap();

        let dict = crate::db::DictationRecord {
            id: "d-tag".into(),
            title: "Note".into(),
            text: "Test".into(),
            raw_text: None,
            created_at: "2026-12-01T10:00:00Z".into(),
            app_name: None,
            bundle_id: None,
            url: None,
            duration_seconds: 1.0,
            word_count: 1,
            folder_path: None,
            audio_path: None,
            tags: vec!["Alpha".into(), "Beta".into()],
            context_json: None,
            mode: "dictation".into(),
            external_id: None,
        };
        store.insert_dictation(&dict).unwrap();

        let memo = crate::db::MemoRecord {
            id: "mem-tag".into(),
            title: "Memo".into(),
            text: "Memo body".into(),
            created_at: "2026-12-01T11:00:00Z".into(),
            duration_seconds: 2.0,
            word_count: 2,
            audio_path: None,
            tags: vec!["alpha".into()],
        };
        store.insert_memo(&memo).unwrap();

        let mut mtg = make_meeting_record("mtg-tag", None);
        mtg.tags = vec!["Alpha".into(), "ExistingTarget".into()];
        store.insert_meeting(&mtg).unwrap();

        set_sidebar_order(
            &store,
            SidebarSection::Tags,
            Some(SidebarSortMode::Custom),
            Some(&["Alpha".into(), "ExistingTarget".into(), "Beta".into()]),
        )
        .unwrap();

        // Case-only rename without existing distinct tag updates casing across all tables + sidebar.
        rename_tag(&store, "Beta", "beta").unwrap();
        let dicts_mid = store.list_dictations(None).unwrap();
        assert_eq!(dicts_mid[0].tags, vec!["Alpha", "beta"]);

        // Renaming "Alpha" -> "existingtarget" reuses existing canonical spelling "ExistingTarget" and deduplicates.
        rename_tag(&store, "Alpha", "existingtarget").unwrap();

        let dicts = store.list_dictations(None).unwrap();
        assert_eq!(dicts[0].tags, vec!["ExistingTarget", "beta"]);
        let memos = store.list_memos(None).unwrap();
        assert_eq!(memos[0].tags, vec!["ExistingTarget"]);
        let mtgs = store.list_meetings(None).unwrap();
        assert_eq!(mtgs[0].tags, vec!["ExistingTarget"]);

        let sb = load_sidebar_order(&store).unwrap();
        assert_eq!(sb.custom_order.tags, vec!["ExistingTarget", "beta"]);
    }

    #[test]
    fn merge_companies_and_dismissals_persist_and_filter_suggestions() {
        let tmp = TempDir::new().unwrap();
        let store = DataStore::open(tmp.path().join("org.db")).unwrap();

        let folder = FolderRecord {
            id: "f-acme".into(),
            name: "Acme Folder".into(),
            emoji: None,
            built_in: false,
            created_at: "2026-12-01T00:00:00Z".into(),
        };
        store.insert_folder(&folder).unwrap();
        add_rule(&store, "f-acme", "company", "subsidiary.io").unwrap();
        set_sidebar_order(
            &store,
            SidebarSection::Companies,
            Some(SidebarSortMode::Custom),
            Some(&[
                "co_dom_subsidiary.io".into(),
                "co_dom_acme.com".into(),
                "co_dom_other.org".into(),
            ]),
        )
        .unwrap();
        set_hidden(
            &store,
            SidebarSection::Companies,
            &["co_dom_subsidiary.io".into()],
            true,
        )
        .unwrap();
        dismiss_rule_offer(&store, "co_dom_subsidiary.io").unwrap();
        dismiss_person_link(&store, "co_dom_subsidiary.io", "sara@gmail.com").unwrap();

        merge_companies(&store, "co_dom_subsidiary.io", "co_dom_acme.com").unwrap();

        let profiles = store.list_company_profiles().unwrap();
        assert_eq!(profiles.len(), 1);
        assert_eq!(profiles[0].canonical_id, "co_dom_acme.com");
        assert_eq!(profiles[0].domains, vec!["acme.com", "subsidiary.io"]);

        let rules = store.list_filing_rules().unwrap();
        assert_eq!(rules.len(), 1);
        assert_eq!(rules[0].value, "co_dom_acme.com");

        let sb = load_sidebar_order(&store).unwrap();
        assert_eq!(
            sb.custom_order.companies,
            vec!["co_dom_acme.com", "co_dom_other.org"]
        );
        assert!(sb.hidden.companies.is_empty());

        // Dismissed rule offer & person link migrated onto canonical acme company ID!
        assert!(store.list_dismissed_rule_offers().unwrap().contains("co_dom_acme.com"));
        assert!(
            store
                .list_dismissed_person_links()
                .unwrap()
                .contains(&("co_dom_acme.com".into(), "sara@gmail.com".into()))
        );

        // Dismissing a filing suggestion removes smart suggestions on that unfiled meeting.
        dismiss_filing_suggestion(&store, "m-unfiled").unwrap();
        // Build another unlinked company Beta that would have rule_offer + link_suggestion until dismissed.
        store
            .insert_folder(&FolderRecord {
                id: "f-beta".into(),
                name: "Beta Project".into(),
                emoji: None,
                built_in: false,
                created_at: "2026-12-01T00:00:00Z".into(),
            })
            .unwrap();
        let make_m = |id: &str, fids: Vec<&str>, people: Vec<Person>| Item {
            calendar_event_id: None,
            can_continue: None,
            id: id.into(),
            kind: "meeting".into(),
            title: id.into(),
            text: String::new(),
            date: "2026-12-05T10:00:00Z".into(),
            app_name: None,
            bundle_id: None,
            url: None,
            duration_seconds: Some(60.0),
            word_count: Some(10),
            folder_path: None,
            people,
            company_ids: vec![],
            folder_ids: fids.into_iter().map(str::to_string).collect(),
            tags: vec![],
            suggestions: vec![],
            filed_reason: None,
            notes_preview: None,
            has_notes: false,
            has_transcript: false,
            reply_text: None,
            command_steps: None,
        };
        let sara = Person {
            name: Some("Sara".into()),
            email: Some("sara@gmail.com".into()),
        };
        let mut items = vec![
            make_m(
                "m-acme-1",
                vec!["f-acme"],
                vec![
                    Person {
                        name: Some("Sam".into()),
                        email: Some("sam@subsidiary.io".into()),
                    },
                    sara.clone(),
                ],
            ),
            make_m(
                "m-unfiled",
                vec![],
                vec![
                    Person {
                        name: Some("Amy".into()),
                        email: Some("amy@acme.com".into()),
                    },
                    sara.clone(),
                ],
            ),
            make_m(
                "m-beta-1",
                vec!["f-beta"],
                vec![Person {
                    name: Some("Bob".into()),
                    email: Some("bob@beta.io".into()),
                }],
            ),
            make_m(
                "m-beta-2",
                vec!["f-beta"],
                vec![Person {
                    name: Some("Bob".into()),
                    email: Some("bob@beta.io".into()),
                }],
            ),
            make_m(
                "m-beta-unfiled",
                vec![],
                vec![Person {
                    name: Some("Bob".into()),
                    email: Some("bob@beta.io".into()),
                }],
            ),
        ];

        let all_folders = store.list_folders().unwrap();
        let all_rules = store.list_filing_rules().unwrap();
        let ctx1 = OrgGraphContext::load_from_store(&store).unwrap();
        let org1 = organize_feed_items_with_context(
            &mut items,
            &all_folders,
            &all_rules,
            &HashMap::new(),
            Some("me@resonant.ai"),
            sb.clone(),
            20,
            None,
            &ctx1,
        );
        // m-unfiled suggestion was dismissed -> empty.
        assert!(items[1].suggestions.is_empty());
        // Acme merged subsidiary.io + acme.com into one company!
        let acme = org1.companies.iter().find(|c| c.id == "co_dom_acme.com").unwrap();
        assert_eq!(acme.count, 2);
        assert_eq!(acme.domains, vec!["acme.com", "subsidiary.io"]);
        assert!(acme.rule_offer.is_none());
        assert!(acme.link_suggestion.is_none());
        // Beta receives a ruleOffer for f-beta!
        let beta = org1.companies.iter().find(|c| c.id == "co_dom_beta.io").unwrap();
        assert_eq!(
            beta.rule_offer.as_ref().map(|o| (o.folder_id.as_str(), o.unfiled_count)),
            Some(("f-beta", 1))
        );

        dismiss_rule_offer(&store, "co_dom_beta.io").unwrap();
        let ctx2 = OrgGraphContext::load_from_store(&store).unwrap();
        let org2 = organize_feed_items_with_context(
            &mut items,
            &all_folders,
            &all_rules,
            &HashMap::new(),
            Some("me@resonant.ai"),
            sb,
            20,
            None,
            &ctx2,
        );
        let beta_after = org2.companies.iter().find(|c| c.id == "co_dom_beta.io").unwrap();
        assert!(beta_after.rule_offer.is_none());
    }

    #[test]
    fn aggregate_people_keeps_distinct_email_attendee_separate_from_same_name_alias() {
        let tmp = TempDir::new().unwrap();
        let store = DataStore::open(tmp.path().join("org_people.db")).unwrap();
        store
            .run_org_tx(
                |e| e,
                |tx, _| {
                    crate::db::upsert_person_profile_conn(
                        tx,
                        &crate::db::PersonProfileRecord {
                            canonical_key: "alex@acme.com".into(),
                            preferred_name: "Alex Acme".into(),
                            emails: vec!["alex@acme.com".into()],
                            alias_keys: vec!["name:alex".into()],
                            updated_at: "2026-12-10T00:00:00Z".into(),
                        },
                    )?;
                    Ok(((), false))
                },
            )
            .unwrap();

        let make_meeting = |id: &str, person: Person| Item {
            calendar_event_id: None,
            can_continue: None,
            id: id.into(),
            kind: "meeting".into(),
            title: id.into(),
            text: String::new(),
            date: "2026-12-10T10:00:00Z".into(),
            app_name: None,
            bundle_id: None,
            url: None,
            duration_seconds: None,
            word_count: None,
            folder_path: None,
            people: vec![person],
            company_ids: vec![],
            folder_ids: vec![],
            tags: vec![],
            suggestions: vec![],
            filed_reason: None,
            notes_preview: None,
            has_notes: false,
            has_transcript: false,
            reply_text: None,
            command_steps: None,
        };

        let items = vec![
            make_meeting(
                "m-acme",
                Person {
                    name: Some("Alex".into()),
                    email: Some("alex@acme.com".into()),
                },
            ),
            make_meeting(
                "m-name-only",
                Person {
                    name: Some("Alex".into()),
                    email: None,
                },
            ),
            make_meeting(
                "m-other",
                Person {
                    name: Some("Alex".into()),
                    email: Some("alex@other.com".into()),
                },
            ),
        ];

        let ctx = OrgGraphContext::load_from_store(&store).unwrap();
        let sb = SidebarOrderSnapshot::default();
        let hidden = HashSet::new();
        let people = aggregate_people_with_context(
            &items,
            None,
            None,
            sb.sort.people,
            &sb.custom_order.people,
            &hidden,
            None,
            &ctx,
        );
        assert_eq!(people.len(), 2);
        let acme = people.iter().find(|p| p.key == "alex@acme.com").unwrap();
        assert_eq!(acme.count, 2);
        let other = people.iter().find(|p| p.key == "alex@other.com").unwrap();
        assert_eq!(other.count, 1);
    }

    #[test]
    fn normalize_folder_emoji_matches_swift_and_webui_rules() {
        assert_eq!(normalize_folder_emoji(Some("👨‍💻 dev team")).as_deref(), Some("👨‍💻"));
        assert_eq!(normalize_folder_emoji(Some("🇺🇸")).as_deref(), Some("🇺🇸"));
        assert_eq!(normalize_folder_emoji(Some("1️⃣")).as_deref(), Some("1️⃣"));
        assert_eq!(normalize_folder_emoji(Some("#\u{20E3}")).as_deref(), Some("#\u{20E3}"));
        assert_eq!(normalize_folder_emoji(Some("⚙️")).as_deref(), Some("⚙️"));
        assert_eq!(normalize_folder_emoji(Some("  🚀  ")).as_deref(), Some("🚀"));
        assert_eq!(normalize_folder_emoji(Some("🚀\u{200D}A")).as_deref(), Some("🚀\u{200D}"));

        let kiss = "\u{1F469}\u{1F3FB}\u{200D}\u{2764}\u{FE0F}\u{200D}\u{1F48B}\u{200D}\u{1F468}\u{1F3FF}";
        assert_eq!(kiss.len(), 35);
        assert_eq!(normalize_folder_emoji(Some(kiss)).as_deref(), Some(kiss));

        for invalid in [
            "♡",
            "♞",
            "✎",
            "a",
            "1",
            "#",
            "Hi🚀",
            "a\u{FE0F}",
            "\u{FE0F}",
            "a\u{20E3}",
            "1\u{FE0F}",
            "🚀\u{20E3}",
            "a\u{1F3FB}",
            "\u{1F3FB}",
            "🇺",
            "",
            "   ",
        ] {
            assert_eq!(normalize_folder_emoji(Some(invalid)), None, "should reject {invalid:?}");
        }
        assert_eq!(normalize_folder_emoji(None), None);
    }
}
