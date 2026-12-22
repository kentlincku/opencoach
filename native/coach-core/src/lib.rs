//! Host owns the opaque session. All pointers must obey coach.h, and all
//! strings must remain NUL-terminated and alive for the duration of the call.
use std::ffi::{c_char, CStr};

#[derive(Default)]
pub struct CoachSession {
    sequence: u64,
    pending: Option<u64>,
}

#[no_mangle]
pub extern "C" fn coach_v1_create() -> *mut CoachSession {
    Box::into_raw(Box::new(CoachSession::default()))
}

/// # Safety
/// Pass a live pointer returned by create exactly once, after all calls end.
#[no_mangle]
pub unsafe extern "C" fn coach_v1_destroy(s: *mut CoachSession) {
    drop(Box::from_raw(s));
}

#[no_mangle]
pub extern "C" fn coach_v1_begin(s: &mut CoachSession) -> u64 {
    s.sequence = s.sequence.wrapping_add(1).max(1);
    s.pending = Some(s.sequence);
    s.sequence
}

#[no_mangle]
pub extern "C" fn coach_v1_cancel(s: &mut CoachSession) {
    s.pending = None;
}

#[no_mangle]
pub extern "C" fn coach_v1_finish(s: &mut CoachSession, ticket: u64) -> bool {
    if s.pending != Some(ticket) {
        return false;
    }
    s.pending = None;
    true
}

fn english(text: &str) -> bool {
    !text.trim().is_empty()
        && !text.chars().any(|c| {
            matches!(c as u32,
        0x3400..=0x4dbf | 0x4e00..=0x9fff | 0xf900..=0xfaff |
        0x3040..=0x30ff | 0x31f0..=0x31ff | 0xac00..=0xd7af)
        })
}

// Preserve the Web coach's word-presence score, including repeated targets.
fn words(s: &str) -> impl Iterator<Item = String> + '_ {
    s.split_whitespace()
        .map(|w| {
            w.chars()
                .filter(|c| c.is_ascii_alphanumeric() || *c == '\'')
                .map(|c| c.to_ascii_lowercase())
                .collect::<String>()
        })
        .filter(|w| !w.is_empty())
}

fn score(target: &str, spoken: &str) -> i32 {
    let heard: std::collections::HashSet<_> = words(spoken).collect();
    let (mut hits, mut total) = (0i64, 0i64);
    for word in words(target) {
        hits += i64::from(heard.contains(&word));
        total += 1;
    }
    if total == 0 {
        return 0;
    }
    ((100 * hits + total / 2) / total) as i32
}

/// # Safety
/// The argument must be a live NUL-terminated string.
#[no_mangle]
pub unsafe extern "C" fn coach_v1_english(reply: *const c_char) -> bool {
    CStr::from_ptr(reply).to_str().is_ok_and(english)
}

/// # Safety
/// Both arguments must be live NUL-terminated strings.
#[no_mangle]
pub unsafe extern "C" fn coach_v1_score(target: *const c_char, spoken: *const c_char) -> i32 {
    match (
        CStr::from_ptr(target).to_str(),
        CStr::from_ptr(spoken).to_str(),
    ) {
        (Ok(t), Ok(s)) => score(t, s),
        _ => 0,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn stale_duplicate_and_cancelled_turns() {
        let mut s = CoachSession::default();
        let a = coach_v1_begin(&mut s);
        let b = coach_v1_begin(&mut s);
        assert!(!coach_v1_finish(&mut s, a));
        assert!(coach_v1_finish(&mut s, b));
        assert!(!coach_v1_finish(&mut s, b));
        let c = coach_v1_begin(&mut s);
        coach_v1_cancel(&mut s);
        assert!(!coach_v1_finish(&mut s, c));
    }
    #[test]
    fn matches_web_scoring() {
        assert_eq!(score("Hi, hi there!", "HI"), 67);
        assert_eq!(score("I'm here.", "here I'm"), 100);
        assert_eq!(score("...", "hi"), 0);
        assert_eq!(score("hi", ""), 0);
    }
    #[test]
    fn matches_web_language_filter() {
        assert!(english("Hi there!"));
        for invalid in ["", "  ", "Hi 早", "かな", "한"] {
            assert!(!english(invalid));
        }
    }
}
