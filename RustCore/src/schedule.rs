//! Schedule timing policy fragments, mirroring the shipped
//! `TrackerSessionTiming` (Sources/TrackerDesignSystem/TrackerSessionTiming.swift).
//! One instance per provider in the shipped app: calculations are shared,
//! saved schedules/timers/state never are. This module is pure calculation
//! over caller-supplied unix seconds; timers and wake delivery stay with
//! the caller.
//!
//! # Production slot selection stays in Swift Calendar
//!
//! Choosing when a wall-clock slot fires is production behavior that
//! remains with the existing Swift `Calendar` code. DST gaps (a slot
//! time that never occurs) and repeated hours (a slot time that occurs
//! twice) are calendar semantics this dependency-free crate does not
//! reproduce. [`next_scheduled_date_fixed_offset`] exists only for
//! offline/test calculation with a caller-supplied fixed offset; it is
//! NOT a production replacement and production callers must not choose
//! firing times with it.
//!
//! # The last-success + 5h value is a display estimate only
//!
//! [`NextPossible::DisplayEstimate`] mirrors the shipped countdown's
//! last-success-plus-five-hours fallback. It is an unverified display
//! estimate: not a provider-reported reset, and never an input to
//! send/skip decisions. Send/skip gating uses provider-reported quotas
//! ([`crate::QuotaGate`]) instead.

pub const AUTOMATIC_PING_COOLDOWN_SECS: i64 = 60;
pub const SESSION_WINDOW_SECS: i64 = 5 * 60 * 60;

/// A daily schedule slot, as saved by the user. Validity (hour 0..=23,
/// minute 0..=59) is enforced at use, exactly as shipped errors filter.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct ScheduleTime {
    pub hour: i64,
    pub minute: i64,
}

impl ScheduleTime {
    pub fn is_valid(&self) -> bool {
        (0..=23).contains(&self.hour) && (0..=59).contains(&self.minute)
    }
}

/// Shipped `allowsAutomaticPing`: with no prior success always allowed;
/// otherwise at least 60 seconds must have elapsed. A `last_success` in
/// the future (clock skew) is not >= 60s ago, so it blocks — mirroring
/// `now.timeIntervalSince(lastSuccess) >= 60`. Checked subtraction keeps
/// extreme timestamps from overflowing: an unrepresentable positive gap
/// satisfies the cooldown, an unrepresentable negative gap does not.
pub fn allows_automatic_ping(now_unix: i64, last_success_unix: Option<i64>) -> bool {
    match last_success_unix {
        None => true,
        Some(last) => match now_unix.checked_sub(last) {
            Some(elapsed) => elapsed >= AUTOMATIC_PING_COOLDOWN_SECS,
            None => now_unix >= last,
        },
    }
}

/// Earliest valid slot strictly after `after_unix` at `hour:minute:00`
/// under a caller-supplied fixed UTC offset (seconds east of UTC),
/// today or tomorrow; `None` when no valid slots exist.
///
/// NOT production slot selection: with a fixed offset this cannot model
/// DST gaps or repeated hours. Production firing times stay with the
/// existing Swift `Calendar` implementation; use this only for offline
/// calculation/tests where the offset is known correct for the day in
/// question. Returns None when the next instant cannot be represented.
pub fn next_scheduled_date_fixed_offset(
    after_unix: i64,
    offset_secs: i64,
    slots: &[ScheduleTime],
) -> Option<i64> {
    let offset = i128::from(offset_secs);
    let local_now = i128::from(after_unix) + offset;
    let day_start = local_now.div_euclid(86_400) * 86_400;
    slots
        .iter()
        .filter(|slot| slot.is_valid())
        .filter_map(|slot| {
            let today = day_start + i128::from(slot.hour) * 3600 + i128::from(slot.minute) * 60;
            let candidate = if today > local_now {
                today
            } else {
                today + 86_400
            };
            i64::try_from(candidate - offset).ok()
        })
        .min()
}

/// When the next session could start, with the evidence level preserved
/// in the type. Mirrors shipped `nextPossibleDate` branches:
///
/// - [`NextPossible::ReportedReset`] — a provider-reported reset remains
///   authoritative after it passes (`max(now, reset)`), so a later ping
///   in that window never invents a fresh five-hour countdown.
/// - [`NextPossible::AvailableNow`] — only a *valid* reported session
///   percent in `0..100` means a new session could start now.
///   Out-of-range percents are unknown evidence and never mean
///   available.
/// - [`NextPossible::DisplayEstimate`] — the shipped last-success + 5h
///   fallback. UNVERIFIED DISPLAY ESTIMATE ONLY: not a provider reset,
///   and not a send/skip gate input.
/// - [`NextPossible::NoEstimate`] — no usable evidence (the shipped code
///   returns `now` here; the type keeps it distinct from availability).
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum NextPossible {
    /// Provider-reported reset time, clamped to at least now.
    ReportedReset(i64),
    /// Valid reported session usage below 100%: could start now.
    AvailableNow,
    /// Unverified display estimate: last successful ping + 5 hours,
    /// clamped to at least now. Display only.
    DisplayEstimate(i64),
    /// No usable evidence for a next-possible time.
    NoEstimate,
}

impl NextPossible {
    /// The timestamp a countdown display should count to. Display use
    /// only; `AvailableNow`/`NoEstimate` count to `now` (zero), matching
    /// the shipped behavior without claiming availability.
    pub fn display_target_unix(self, now_unix: i64) -> i64 {
        match self {
            Self::ReportedReset(at) | Self::DisplayEstimate(at) => at,
            Self::AvailableNow | Self::NoEstimate => now_unix,
        }
    }
}

/// Classify the next-possible session time from reported evidence.
/// `session_used_percent` is the provider-reported integer percent used
/// for the session window, where the provider reports one (for example
/// Codex `usedPercent`); it is a reported value, never derived here, and
/// values outside `0..=100` are treated as unknown.
pub fn next_possible_date(
    now_unix: i64,
    reset_unix: Option<i64>,
    session_used_percent: Option<i64>,
    last_success_unix: Option<i64>,
) -> NextPossible {
    if let Some(reset) = reset_unix {
        return NextPossible::ReportedReset(now_unix.max(reset));
    }
    if let Some(percent) = session_used_percent {
        if (0..100).contains(&percent) {
            return NextPossible::AvailableNow;
        }
        // 100% = exhausted, out-of-range = unknown: neither is available.
    }
    if let Some(last) = last_success_unix {
        return NextPossible::DisplayEstimate(
            now_unix.max(last.saturating_add(SESSION_WINDOW_SECS)),
        );
    }
    NextPossible::NoEstimate
}

#[cfg(test)]
mod tests {
    use super::*;

    // 2026-01-01T00:00:00Z
    const DAY: i64 = 1_767_225_600;

    fn slot(hour: i64, minute: i64) -> ScheduleTime {
        ScheduleTime { hour, minute }
    }

    #[test]
    fn automatic_ping_cooldown_is_sixty_seconds() {
        assert!(allows_automatic_ping(1000, None));
        assert!(!allows_automatic_ping(1000, Some(1000)));
        assert!(!allows_automatic_ping(1059, Some(1000)));
        assert!(allows_automatic_ping(1060, Some(1000)));
        assert!(allows_automatic_ping(5000, Some(1000)));
        // Future last success (clock skew) blocks, as shipped.
        assert!(!allows_automatic_ping(1000, Some(2000)));
    }

    #[test]
    fn automatic_ping_cooldown_boundary_timestamps_do_not_overflow() {
        // Earliest now vs latest last success: negative gap blocks.
        assert!(!allows_automatic_ping(i64::MIN, Some(i64::MAX)));
        // Latest now vs earliest last success: huge positive gap allows.
        assert!(allows_automatic_ping(i64::MAX, Some(i64::MIN)));
        assert!(!allows_automatic_ping(i64::MIN, Some(i64::MIN)));
        assert!(allows_automatic_ping(i64::MAX, Some(i64::MAX - 60)));
        assert!(!allows_automatic_ping(i64::MAX, Some(i64::MAX - 59)));
    }

    #[test]
    fn fixed_offset_next_scheduled_before_today_slot_returns_today() {
        // 08:00 -> 09:30 today.
        let now = DAY + 8 * 3600;
        assert_eq!(
            next_scheduled_date_fixed_offset(now, 0, &[slot(9, 30)]),
            Some(DAY + 9 * 3600 + 30 * 60)
        );
    }

    #[test]
    fn fixed_offset_next_scheduled_after_all_slots_returns_tomorrows_earliest() {
        let now = DAY + 20 * 3600;
        assert_eq!(
            next_scheduled_date_fixed_offset(now, 0, &[slot(9, 30), slot(7, 0), slot(17, 15)]),
            Some(DAY + 86_400 + 7 * 3600)
        );
    }

    #[test]
    fn fixed_offset_next_scheduled_is_strictly_after_now() {
        // Exactly at the slot:00 counts as past (matchingPolicy .nextTime).
        let at_slot = DAY + 9 * 3600 + 30 * 60;
        assert_eq!(
            next_scheduled_date_fixed_offset(at_slot, 0, &[slot(9, 30)]),
            Some(at_slot + 86_400)
        );
        // One second before still returns today.
        assert_eq!(
            next_scheduled_date_fixed_offset(at_slot - 1, 0, &[slot(9, 30)]),
            Some(at_slot)
        );
        // Inside the slot minute (:30) is past the :00 match.
        assert_eq!(
            next_scheduled_date_fixed_offset(at_slot + 30, 0, &[slot(9, 30)]),
            Some(at_slot + 86_400)
        );
    }

    #[test]
    fn fixed_offset_next_scheduled_filters_invalid_slots_and_handles_empty() {
        let now = DAY;
        assert_eq!(next_scheduled_date_fixed_offset(now, 0, &[]), None);
        assert_eq!(
            next_scheduled_date_fixed_offset(
                now,
                0,
                &[slot(24, 0), slot(-1, 0), slot(23, 60), slot(0, -1)]
            ),
            None
        );
        // Valid remainder still works.
        assert_eq!(
            next_scheduled_date_fixed_offset(now, 0, &[slot(24, 0), slot(0, 30)]),
            Some(DAY + 30 * 60)
        );
    }

    #[test]
    fn fixed_offset_next_scheduled_honors_offset() {
        // UTC+1: 08:30 UTC is 09:30 local; a 10:00 local slot is 09:00 UTC.
        let now = DAY + 8 * 3600 + 30 * 60;
        assert_eq!(
            next_scheduled_date_fixed_offset(now, 3600, &[slot(10, 0)]),
            Some(DAY + 9 * 3600)
        );
        // UTC-5: 14:00 UTC is 09:00 local; 09:30 local slot is 14:30 UTC.
        let now = DAY + 14 * 3600;
        assert_eq!(
            next_scheduled_date_fixed_offset(now, -5 * 3600, &[slot(9, 30)]),
            Some(DAY + 14 * 3600 + 30 * 60)
        );
    }

    #[test]
    fn fixed_offset_next_scheduled_boundary_timestamps_do_not_overflow() {
        // Unrepresentable results are absent, never an early/stale fabricated slot.
        assert_eq!(
            next_scheduled_date_fixed_offset(i64::MAX, 3600, &[slot(9, 30)]),
            None
        );
        let early = i64::MIN + 10;
        let next = next_scheduled_date_fixed_offset(early, -3600, &[slot(9, 30)]).unwrap();
        assert!(next > early && next - early <= 86_400);
    }

    #[test]
    fn next_possible_reset_is_authoritative() {
        // Future reset wins even when percent suggests availability.
        assert_eq!(
            next_possible_date(1000, Some(5000), Some(50), Some(0)),
            NextPossible::ReportedReset(5000)
        );
        // Past reset clamps to now; no fresh five-hour countdown invented.
        assert_eq!(
            next_possible_date(6000, Some(5000), None, Some(5500)),
            NextPossible::ReportedReset(6000)
        );
    }

    #[test]
    fn next_possible_valid_percent_below_100_means_available_now() {
        assert_eq!(
            next_possible_date(1000, None, Some(0), Some(0)),
            NextPossible::AvailableNow
        );
        assert_eq!(
            next_possible_date(1000, None, Some(99), None),
            NextPossible::AvailableNow
        );
    }

    #[test]
    fn next_possible_out_of_range_percent_never_means_available() {
        // Negative or >100 percents are unknown evidence, as shipped
        // percent<100 alone would have wrongly admitted negatives.
        for percent in [-1, -100, 101, 1000, i64::MIN, i64::MAX] {
            assert_eq!(
                next_possible_date(1000, None, Some(percent), None),
                NextPossible::NoEstimate,
                "percent {percent} must not mean available"
            );
            // With a last success it falls through to the display
            // estimate, never to availability.
            assert_eq!(
                next_possible_date(1000, None, Some(percent), Some(0)),
                NextPossible::DisplayEstimate(5 * 3600),
                "percent {percent} must not mean available"
            );
        }
    }

    #[test]
    fn next_possible_full_or_unknown_percent_is_a_display_estimate_only() {
        // 100% used, last success 1h ago -> unverified estimate last+5h.
        assert_eq!(
            next_possible_date(1000 + 3600, None, Some(100), Some(1000)),
            NextPossible::DisplayEstimate(1000 + 5 * 3600)
        );
        // Unknown percent behaves the same.
        assert_eq!(
            next_possible_date(1000 + 3600, None, None, Some(1000)),
            NextPossible::DisplayEstimate(1000 + 5 * 3600)
        );
        // Last success already >5h ago -> estimate clamps to now.
        assert_eq!(
            next_possible_date(1000 + 6 * 3600, None, Some(100), Some(1000)),
            NextPossible::DisplayEstimate(1000 + 6 * 3600)
        );
    }

    #[test]
    fn next_possible_with_no_data_is_no_estimate() {
        assert_eq!(
            next_possible_date(4242, None, None, None),
            NextPossible::NoEstimate
        );
        // 100% used but never pinged successfully: no estimate, and
        // crucially not AvailableNow.
        assert_eq!(
            next_possible_date(4242, None, Some(100), None),
            NextPossible::NoEstimate
        );
    }

    #[test]
    fn next_possible_display_target_matches_shipped_countdown() {
        assert_eq!(
            NextPossible::ReportedReset(5000).display_target_unix(1000),
            5000
        );
        assert_eq!(
            NextPossible::DisplayEstimate(9000).display_target_unix(1000),
            9000
        );
        assert_eq!(NextPossible::AvailableNow.display_target_unix(1000), 1000);
        assert_eq!(NextPossible::NoEstimate.display_target_unix(1000), 1000);
    }

    #[test]
    fn next_possible_estimate_saturates_at_timestamp_boundaries() {
        // Last success near i64::MAX: +5h saturates instead of wrapping.
        assert_eq!(
            next_possible_date(i64::MAX - 5, None, Some(100), Some(i64::MAX - 100)),
            NextPossible::DisplayEstimate(i64::MAX)
        );
        // Reset near bounds passes through the max() clamp unchanged.
        assert_eq!(
            next_possible_date(i64::MIN, Some(i64::MAX), None, None),
            NextPossible::ReportedReset(i64::MAX)
        );
    }
}
