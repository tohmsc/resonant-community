//! Pure selection-replacement safety checks for targets whose accessibility
//! tree/document range drifts from the live caret (Microsoft Office desktop
//! apps and Word on the Web).
//!
//! Port of macOS `SelectionReplacementSafety.swift` and Office classification
//! rules from `TextInputTargetProfile.swift`.

use url::Url;

const OFFICE_BUNDLE_IDS: &[&str] = &[
    "win.winword.exe",
    "win.excel.exe",
    "win.powerpnt.exe",
    "win.onenote.exe",
    "winword.exe",
    "excel.exe",
    "powerpnt.exe",
    "onenote.exe",
];

const BROWSER_BUNDLE_IDS: &[&str] = &[
    "win.msedge.exe",
    "win.chrome.exe",
    "win.firefox.exe",
    "win.brave.exe",
    "win.opera.exe",
    "win.vivaldi.exe",
    "win.arc.exe",
    "win.zen.exe",
    "msedge.exe",
    "chrome.exe",
    "firefox.exe",
    "brave.exe",
];

const MICROSOFT_WORD_WEB_HOSTS: &[&str] = &[
    "word.cloud.microsoft",
    "word-edit.officeapps.live.com",
    "word-view.officeapps.live.com",
];

const TRAILING_BROWSER_NAMES: &[&str] = &[
    "microsoft edge",
    "google chrome",
    "mozilla firefox",
    "zen browser",
    "brave browser",
    "brave",
    "opera",
    "vivaldi",
    "chrome",
    "firefox",
    "arc",
];

fn normalize(value: Option<&str>) -> Option<String> {
    value
        .map(|v| v.trim().to_ascii_lowercase())
        .filter(|v| !v.is_empty())
}

fn is_host(host: &str, apex: &str) -> bool {
    host == apex || host.ends_with(&format!(".{apex}"))
}

fn is_search_result_url(parsed: Option<&Url>) -> bool {
    let Some(url) = parsed else {
        return false;
    };
    let Some(host) = url.host_str().map(str::to_ascii_lowercase) else {
        return false;
    };
    let path = url.path().to_ascii_lowercase();
    ((host.starts_with("google.") || host.contains(".google.")) && path.starts_with("/search"))
        || ((is_host(&host, "bing.com") || is_host(&host, "kagi.com"))
            && path.starts_with("/search"))
        || is_host(&host, "duckduckgo.com")
        || is_host(&host, "search.yahoo.com")
        || is_host(&host, "search.brave.com")
        || is_host(&host, "perplexity.ai")
}

fn strip_trailing_browser_name(title: &str) -> String {
    let separators = [" - ", " \u{2014} ", " \u{2013} ", " | "];
    for name in TRAILING_BROWSER_NAMES {
        for sep in separators {
            let suffix = format!("{sep}{name}");
            if let Some(stripped) = title.strip_suffix(&suffix) {
                return stripped.trim().to_string();
            }
        }
    }
    title.to_string()
}

fn is_microsoft_word_window_title(title: &str, parsed_url: Option<&Url>) -> bool {
    if is_search_result_url(parsed_url) {
        return false;
    }
    let page_title = strip_trailing_browser_name(title);
    let token = "microsoft word";
    page_title == token
        || page_title.ends_with(&format!(" - {token}"))
        || page_title.ends_with(&format!(" \u{2014} {token}"))
        || page_title.ends_with(&format!(" \u{2013} {token}"))
        || page_title.ends_with(&format!(" | {token}"))
}

/// Returns `true` when the active target is Microsoft Word, Excel, PowerPoint,
/// OneNote, or Word on the Web inside a browser tab.
pub fn is_microsoft_office_target(
    bundle_id: &str,
    window_title: &str,
    url_hint: Option<&str>,
) -> bool {
    let norm_bundle = bundle_id.trim().to_ascii_lowercase();
    if OFFICE_BUNDLE_IDS.contains(&norm_bundle.as_str()) {
        return true;
    }
    let parsed_url = normalize(url_hint).and_then(|u| Url::parse(&u).ok());
    if let Some(host) = parsed_url.as_ref().and_then(|u| u.host_str()) {
        let host_lower = host.to_ascii_lowercase();
        if MICROSOFT_WORD_WEB_HOSTS
            .iter()
            .any(|apex| is_host(&host_lower, apex))
        {
            return true;
        }
    }
    if BROWSER_BUNDLE_IDS.contains(&norm_bundle.as_str()) {
        if let Some(title) = normalize(Some(window_title)) {
            return is_microsoft_word_window_title(&title, parsed_url.as_ref());
        }
    }
    false
}

/// Returns `true` when an Office selection transform must re-read the live UIA
/// selection immediately before dispatching Ctrl+V so it cannot overwrite the wrong range.
pub fn requires_live_selection_check(
    bundle_id: &str,
    window_title: &str,
    url_hint: Option<&str>,
    is_selection_transform: bool,
    expected_selected_text: Option<&str>,
) -> bool {
    is_selection_transform
        && expected_selected_text.is_some_and(|s| !s.is_empty())
        && is_microsoft_office_target(bundle_id, window_title, url_hint)
}

/// Checks whether the foreground focus/window still owns `expected_selected_text`.
pub fn live_selection_matches(
    target_window_matches: bool,
    live_selected_text: Option<&str>,
    expected_selected_text: &str,
) -> bool {
    target_window_matches
        && live_selected_text.is_some_and(|live| live == expected_selected_text)
}

/// Returns `true` when post-paste correction readback (`DocumentRange().GetText(2048)`)
/// is unreliable because Office returns text from document start rather than the caret.
pub fn bypasses_correction_readback(
    bundle_id: &str,
    window_title: &str,
    url_hint: Option<&str>,
) -> bool {
    is_microsoft_office_target(bundle_id, window_title, url_hint)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn detects_office_desktop_and_word_web_targets() {
        assert!(is_microsoft_office_target("win.winword.exe", "Doc1 - Word", None));
        assert!(is_microsoft_office_target("win.excel.exe", "Budget.xlsx - Excel", None));
        assert!(is_microsoft_office_target(
            "win.powerpnt.exe",
            "Deck.pptx - PowerPoint",
            None
        ));
        assert!(is_microsoft_office_target("win.onenote.exe", "Notes - OneNote", None));

        assert!(is_microsoft_office_target(
            "win.msedge.exe",
            "Document.docx - Microsoft Word",
            None
        ));
        assert!(is_microsoft_office_target(
            "win.chrome.exe",
            "Proposal - Microsoft Word - Google Chrome",
            None
        ));
        assert!(is_microsoft_office_target(
            "win.firefox.exe",
            "Untitled",
            Some("https://word.cloud.microsoft/open/doc")
        ));
        assert!(is_microsoft_office_target(
            "win.msedge.exe",
            "Word Online",
            Some("https://word-edit.officeapps.live.com/we/wordeditorframe.aspx")
        ));

        // Search results mentioning Microsoft Word must not trigger Office bypass.
        assert!(!is_microsoft_office_target(
            "win.chrome.exe",
            "Microsoft Word - Google Chrome",
            Some("https://www.google.com/search?q=microsoft+word")
        ));
        assert!(!is_microsoft_office_target("win.notepad.exe", "notes.txt - Notepad", None));
    }

    #[test]
    fn live_selection_safety_gates_office_rewrites() {
        assert!(requires_live_selection_check(
            "win.winword.exe",
            "Contract.docx - Word",
            None,
            true,
            Some("fix spelling")
        ));
        assert!(!requires_live_selection_check(
            "win.winword.exe",
            "Contract.docx - Word",
            None,
            false,
            Some("fix spelling")
        ));
        assert!(!requires_live_selection_check(
            "win.winword.exe",
            "Contract.docx - Word",
            None,
            true,
            Some("")
        ));
        assert!(!requires_live_selection_check(
            "win.notepad.exe",
            "Untitled - Notepad",
            None,
            true,
            Some("fix spelling")
        ));

        assert!(live_selection_matches(true, Some("exact text"), "exact text"));
        assert!(!live_selection_matches(false, Some("exact text"), "exact text"));
        assert!(!live_selection_matches(true, None, "exact text"));
        assert!(!live_selection_matches(true, Some("changed text"), "exact text"));
        assert!(bypasses_correction_readback(
            "win.winword.exe",
            "Report.docx",
            None
        ));
    }
}
