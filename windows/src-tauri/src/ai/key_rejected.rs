// "Glim's Claude key was rejected" (owner 2026-11-14): when the Claude API
// answers 401, one clear card on the island instead of a line in the log
// only, at most once an hour. Every request goes through claude::send, which
// calls `on_401` there; the app sets the notifier at launch (an event to the
// island). The log gets the fact, never the key or the request.

use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

/// At most one card per this long.
pub const QUIET: Duration = Duration::from_secs(60 * 60);

/// The island's event.
pub const EVENT: &str = "api-key-rejected";

static LAST: Mutex<Option<Instant>> = Mutex::new(None);
type Notify = Box<dyn Fn() + Send + Sync>;
static NOTIFY: OnceLock<Notify> = OnceLock::new();

/// Whether a 401 at `now` shows the card, given when it last did.
pub fn shows(last: Option<Instant>, now: Instant) -> bool {
    last.is_none_or(|t| now.duration_since(t) >= QUIET)
}

/// The app's notifier (lib.rs setup); later calls are ignored.
pub fn set_notifier(f: impl Fn() + Send + Sync + 'static) {
    let _ = NOTIFY.set(Box::new(f));
}

/// The API refused the key (401). Shows the card unless it did within the hour.
pub fn on_401() {
    let now = Instant::now();
    let show = {
        let mut last = LAST.lock().unwrap_or_else(|e| e.into_inner());
        let show = shows(*last, now);
        if show {
            *last = Some(now);
        }
        show
    };
    if show {
        crate::log::line("api: key rejected (401): card shown");
        if let Some(f) = NOTIFY.get() {
            f();
        }
    } else {
        crate::log::line("api: key rejected (401): card already shown this hour");
    }
}

// A key the API refused isn't used again for an hour (owner 2026-12-31): from
// 2026-12-28 on, a dead key sent ~500 paragraphs to the API that could only be
// refused. The refused key is kept as a SHA-256 of (API address, key), in memory
// only, never the key itself. A request with that same key and address within
// the hour fails at once without leaving the PC; after the hour, one real request
// checks again. Saving a different key in Settings is a different fingerprint,
// so it is tried at once.
type Refused = Option<([u8; 32], Instant)>;

#[cfg(not(test))]
static REFUSED: Mutex<Refused> = Mutex::new(None);
#[cfg(test)]
thread_local! {
    // Each test runs on its own thread: one test's refused key never leaks into another's.
    static REFUSED: std::cell::RefCell<Refused> = const { std::cell::RefCell::new(None) };
}

fn fingerprint(base: &str, key: &str) -> [u8; 32] {
    use sha2::{Digest, Sha256};
    let mut h = Sha256::new();
    h.update(base.as_bytes());
    h.update([0u8]);
    h.update(key.as_bytes());
    h.finalize().into()
}

fn with_refused<T>(f: impl FnOnce(&mut Refused) -> T) -> T {
    #[cfg(not(test))]
    {
        f(&mut REFUSED.lock().unwrap_or_else(|e| e.into_inner()))
    }
    #[cfg(test)]
    {
        REFUSED.with(|r| f(&mut r.borrow_mut()))
    }
}

/// Whether `fp` at `now` is still refused, given the last refusal.
pub fn still_refused(last: Refused, fp: [u8; 32], now: Instant) -> bool {
    last.is_some_and(|(f, t)| f == fp && now.duration_since(t) < QUIET)
}

/// The API refused this key at this address (a real 401).
pub fn remember(base: &str, key: &str) {
    let fp = fingerprint(base, key);
    with_refused(|r| *r = Some((fp, Instant::now())));
}

/// This key at this address was refused within the hour: don't send.
pub fn refused_recently(base: &str, key: &str) -> bool {
    let fp = fingerprint(base, key);
    with_refused(|r| still_refused(*r, fp, Instant::now()))
}

/// When the card last showed (tests).
#[cfg(test)]
pub fn last_shown() -> Option<Instant> {
    *LAST.lock().unwrap_or_else(|e| e.into_inner())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_card_shows_once_an_hour_at_most() {
        let t0 = Instant::now();
        assert!(shows(None, t0), "the first 401");
        assert!(!shows(Some(t0), t0 + Duration::from_secs(1)));
        assert!(!shows(Some(t0), t0 + QUIET - Duration::from_secs(1)));
        assert!(shows(Some(t0), t0 + QUIET));
        assert_eq!(QUIET, Duration::from_secs(3600));
    }

    #[test]
    fn a_refused_key_waits_an_hour_and_another_key_does_not() {
        let t0 = Instant::now();
        let bad = fingerprint("https://api.anthropic.com/", "sk-old");
        let new = fingerprint("https://api.anthropic.com/", "sk-new");
        assert!(!still_refused(None, bad, t0), "nothing refused yet");
        assert!(still_refused(Some((bad, t0)), bad, t0 + Duration::from_secs(60)));
        assert!(still_refused(Some((bad, t0)), bad, t0 + QUIET - Duration::from_secs(1)));
        assert!(!still_refused(Some((bad, t0)), bad, t0 + QUIET), "after the hour, one real request checks again");
        assert!(!still_refused(Some((bad, t0)), new, t0 + Duration::from_secs(1)), "a newly saved key is tried at once");
        assert_ne!(fingerprint("http://127.0.0.1:1/", "sk-old"), bad, "the address is part of it");
        // Only a fingerprint is kept, never the key.
        remember("https://api.anthropic.com/", "sk-old");
        let kept = with_refused(|r| *r).unwrap().0;
        assert_eq!(kept, bad);
        assert!(refused_recently("https://api.anthropic.com/", "sk-old"));
        assert!(!refused_recently("https://api.anthropic.com/", "sk-new"));
    }

    /// claude::send checks the latch before anything is built or sent, and
    /// remembers a real 401 before the card.
    #[test]
    fn claude_send_checks_the_latch_first() {
        let code = include_str!("claude.rs").replace("\r\n", "\n");
        let send = &code[code.find("pub(super) async fn send(").unwrap()..];
        let send = &send[..send.find("\n}\n").unwrap()];
        let check = send.find("super::key_rejected::refused_recently(").expect("send checks the latch");
        assert!(check < send.find("net::request(").unwrap(), "before any request is made");
        let remember = send.find("super::key_rejected::remember(").expect("a 401 is remembered");
        assert!(remember < send.find("super::key_rejected::on_401();").unwrap());
    }

    /// Every Claude request goes through claude::send, and its 401 reaches
    /// on_401 before the failure is returned.
    #[test]
    fn claude_send_reports_a_401() {
        let code = include_str!("claude.rs").replace("\r\n", "\n");
        let send = &code[code.find("pub(super) async fn send(").unwrap()..];
        let send = &send[..send.find("\n}\n").unwrap()];
        let hook = send.find("super::key_rejected::on_401();").expect("send calls on_401");
        assert!(send[..hook].contains("if status == 401 {"));
        assert!(hook < send.find("return Err(Failure::Api { status, kind, retry_after });").unwrap());
        let lib = include_str!("../lib.rs");
        assert!(lib.contains("ai::key_rejected::set_notifier("), "the app wires the card");
    }
}
