// Small append-only log at %LOCALAPPDATA%\Glim\glim.log (Windows) or
// ~/.local/share/coucou/glim.log (Linux) — the equivalent of nbLog() in
// HookServer.swift. Nothing leaves the machine.

use std::io::Write;

use crate::{platform, settings};

/// Past this size the log moves to glim.log.1 (the one before goes) and a
/// fresh one starts: a day or two of history is always kept. It used to be
/// deleted outright, which wiped the days a "live revisions stopped" report
/// needed (2026-11-07).
pub const MAX_BYTES: u64 = 1_000_000;

/// How many old glim.logs are kept (`.1` newest .. `.5` oldest), ~5 MB in all.
/// One (~3 days) was too few to date the 2026-12-28 dead-key outage (2026-12-31).
pub const KEPT: u32 = 5;

/// Moves `path` to `<path>.1` once it is over `max` bytes.
pub fn rotate(path: &std::path::Path, max: u64) {
    rotate_keep(path, max, 1);
}

fn numbered(path: &std::path::Path, n: u32) -> std::path::PathBuf {
    let mut p = path.as_os_str().to_owned();
    p.push(format!(".{n}"));
    std::path::PathBuf::from(p)
}

/// Once `path` is over `max` bytes: `.{keep}` goes, each older file moves up
/// one (`.1` -> `.2` ...), and `path` becomes `.1`.
pub fn rotate_keep(path: &std::path::Path, max: u64, keep: u32) {
    if keep == 0 || !std::fs::metadata(path).map(|m| m.len() > max).unwrap_or(false) {
        return;
    }
    let _ = std::fs::remove_file(numbered(path, keep));
    for n in (1..keep).rev() {
        let _ = std::fs::rename(numbered(path, n), numbered(path, n + 1));
    }
    let old = numbered(path, 1);
    let _ = std::fs::remove_file(&old);
    if std::fs::rename(path, &old).is_err() {
        let _ = std::fs::remove_file(path);
    }
}

pub fn line(message: impl AsRef<str>) {
    let t = platform::local_time();
    let stamp = format!(
        "{:04}-{:02}-{:02} {:02}:{:02}:{:02}",
        t.year, t.month, t.day, t.hour, t.minute, t.second
    );
    let dir = settings::local_dir();
    if platform::ensure_private_dir(&dir).is_err() {
        return;
    }
    let path = dir.join("glim.log");
    rotate_keep(&path, MAX_BYTES, KEPT);
    let mut options = std::fs::OpenOptions::new();
    options.create(true).append(true);
    // Readable by us only, like the macOS log.
    #[cfg(unix)]
    std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
    if let Ok(mut file) = options.open(path) {
        let _ = writeln!(file, "{stamp} {}", message.as_ref());
    }
}

#[cfg(test)]
mod tests {
    use super::rotate;

    #[test]
    fn a_full_log_moves_to_dot_one_and_the_one_before_goes() {
        let dir = std::env::temp_dir().join(format!("glim-log-rotate-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let log = dir.join("glim.log");
        let old = dir.join("glim.log.1");
        std::fs::write(&old, "oldest").unwrap();
        std::fs::write(&log, "0123456789").unwrap();
        rotate(&log, 100);
        assert!(log.exists() && std::fs::read_to_string(&old).unwrap() == "oldest", "under the size: nothing moves");
        rotate(&log, 5);
        assert!(!log.exists());
        assert_eq!(std::fs::read_to_string(&old).unwrap(), "0123456789", "kept, not deleted");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn glim_log_keeps_five_old_files_the_oldest_goes() {
        use super::{rotate_keep, KEPT};
        assert_eq!(KEPT, 5);
        let dir = std::env::temp_dir().join(format!("glim-log-keep-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let log = dir.join("glim.log");
        let n = |i: u32| dir.join(format!("glim.log.{i}"));
        for round in 1..=7 {
            std::fs::write(&log, format!("round {round} ....")).unwrap();
            rotate_keep(&log, 5, KEPT);
            assert!(!log.exists());
        }
        // Rounds 3..7 kept, newest in .1; rounds 1 and 2 gone; never a .6.
        for i in 1..=5 {
            assert_eq!(std::fs::read_to_string(n(i)).unwrap(), format!("round {} ....", 8 - i));
        }
        assert!(!n(6).exists());
        // Under the size nothing moves.
        std::fs::write(&log, "tiny").unwrap();
        rotate_keep(&log, 100, KEPT);
        assert_eq!(std::fs::read_to_string(&log).unwrap(), "tiny");
        let _ = std::fs::remove_dir_all(&dir);
    }
}
