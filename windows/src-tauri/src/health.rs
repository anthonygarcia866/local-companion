// Settings → Health and the tray tooltip: the problems this PC's health checks
// found (owner 2026-12-31: a 3-day Claude-key outage went unnoticed because
// the only sign was an hourly island card). The checks themselves run outside
// Glim, every 15 minutes, and keep %LOCALAPPDATA%\Glim\alerts\alerts.json:
// one entry per problem, keyed by a short id, with a fixed description (never
// captured text). Glim only reads the file: it lists the open ones and counts
// them in the tray's tooltip. The same entries are told to the owner through
// Claude Code sessions, so Glim shows them, it doesn't send them anywhere.

use serde::Serialize;
use serde_json::Value;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

/// One open problem.
#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct Alert {
    pub key: String,
    /// Which check found it ("Claude API", "keep-alive", "Muse watch"…).
    pub source: String,
    pub text: String,
    /// When it was first and last seen (epoch seconds).
    pub first: u64,
    pub last: u64,
}

/// What Settings → Health shows.
#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct Health {
    pub alerts: Vec<Alert>,
    /// When the checks last ran (epoch seconds), 0 if never seen.
    pub checked_at: u64,
    /// True when the checks ran in the last hour.
    pub checks_running: bool,
}

/// %LOCALAPPDATA%\Glim\alerts
pub fn dir() -> PathBuf {
    crate::platform::local_dir().join("alerts")
}

/// The open entries of an alerts.json, oldest first. Anything that isn't an
/// open entry with a text (notes, resolved ones, junk) is left out; a file
/// that doesn't parse has none. Texts are cut at 600 characters.
pub fn parse(bytes: &[u8]) -> Vec<Alert> {
    let Ok(Value::Object(map)) = serde_json::from_slice::<Value>(bytes) else { return Vec::new() };
    let mut out: Vec<Alert> = map
        .iter()
        .filter_map(|(key, v)| {
            if v.get("state")?.as_str()? != "open" {
                return None;
            }
            let text = v.get("text")?.as_str()?.trim();
            if text.is_empty() {
                return None;
            }
            let num = |k: &str| v.get(k).and_then(Value::as_u64).unwrap_or(0);
            Some(Alert {
                key: key.chars().take(64).collect(),
                source: v.get("source").and_then(Value::as_str).unwrap_or("").chars().take(40).collect(),
                text: text.chars().take(600).collect(),
                first: num("first"),
                last: num("last"),
            })
        })
        .collect();
    out.sort_by_key(|a| (a.first, a.key.clone()));
    out
}

fn mtime_s(path: &Path) -> u64 {
    std::fs::metadata(path)
        .and_then(|m| m.modified())
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map_or(0, |d| d.as_secs())
}

fn now_s() -> u64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_secs())
}

/// Reads the folder `dir` (alerts.json + health.log, the checks' own log).
pub fn read_in(dir: &Path, now: u64) -> Health {
    let alerts = std::fs::read(dir.join("alerts.json")).map(|b| parse(&b)).unwrap_or_default();
    let checked_at = mtime_s(&dir.join("health.log"));
    Health { alerts, checked_at, checks_running: checked_at > 0 && now.saturating_sub(checked_at) < 3600 }
}

pub fn read() -> Health {
    read_in(&dir(), now_s())
}

/// Every minute: the tray tooltip follows the number of open problems.
pub fn watch_tray(app: tauri::AppHandle) {
    std::thread::Builder::new()
        .name("health-tray".into())
        .spawn(move || loop {
            crate::tray::show_problems(&app, read().alerts.len());
            std::thread::sleep(std::time::Duration::from_secs(60));
        })
        .ok();
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_open_alerts_with_a_text_are_listed_oldest_first() {
        let json = br#"{
          "b": {"state":"open","source":"Claude API","text":"Key refused","first":20,"last":30},
          "a": {"state":"open","source":"keep-alive","text":"Server down","first":10,"last":40},
          "n": {"state":"note","source":"auto-resume","text":"Scheduled","first":5},
          "r": {"state":"resolved","source":"x","text":"Fixed","first":1},
          "e": {"state":"open","source":"x","text":"  "},
          "j": "junk"
        }"#;
        let got = parse(json);
        assert_eq!(got.iter().map(|a| a.key.as_str()).collect::<Vec<_>>(), ["a", "b"]);
        assert_eq!(got[1], Alert { key: "b".into(), source: "Claude API".into(), text: "Key refused".into(), first: 20, last: 30 });
    }

    #[test]
    fn a_file_that_does_not_parse_has_no_alerts_and_long_texts_are_cut() {
        assert!(parse(b"not json").is_empty());
        assert!(parse(b"[1,2]").is_empty());
        let long = format!(r#"{{"k":{{"state":"open","text":"{}"}}}}"#, "x".repeat(900));
        assert_eq!(parse(long.as_bytes())[0].text.chars().count(), 600);
    }

    #[test]
    fn the_folder_read_says_whether_the_checks_still_run() {
        let dir = std::env::temp_dir().join(format!("glim-health-test-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let _ = std::fs::remove_file(dir.join("health.log"));
        let _ = std::fs::remove_file(dir.join("alerts.json"));
        let none = read_in(&dir, now_s());
        assert_eq!((none.alerts.len(), none.checked_at, none.checks_running), (0, 0, false));
        std::fs::write(dir.join("health.log"), "ran\n").unwrap();
        std::fs::write(dir.join("alerts.json"), br#"{"k":{"state":"open","source":"s","text":"t"}}"#).unwrap();
        let now = now_s();
        let h = read_in(&dir, now);
        assert_eq!(h.alerts.len(), 1);
        assert!(h.checks_running);
        assert!(!read_in(&dir, now + 7200).checks_running);
        let _ = std::fs::remove_dir_all(&dir);
    }
}
