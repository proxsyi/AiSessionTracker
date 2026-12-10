//! In-memory weekly-history adapter mirroring the shipped
//! `TrackerWeeklyHistoryStore` semantics.
//!
//! This module is purely in-memory: it owns no file format and performs no
//! IO. The existing JSON persistence (`usage-history.json`, including reset
//! dates) stays with the shipped store until migration fixtures prove exact
//! parity; this adapter is driven from that compatible storage/reading flow
//! rather than replacing it. No new persistence format is introduced here.
//!
//! Semantics matched to the shipped store:
//!
//! - Only real reported readings are recorded: weekly windows for this
//!   provider whose reading is [`Reading::Known`] **and** whose provenance
//!   is [`Provenance::Reported`]. [`Provenance::Derived`] readings are
//!   rejected explicitly — `remaining_at` alone would call them known.
//! - Dedupe: a sample identical in percent to the latest sample and less
//!   than 60 seconds after it is skipped (shipped
//!   `minimumSampleInterval`).
//! - Retention: samples older than 60 days relative to the newest recorded
//!   sample are dropped (shipped `retentionInterval`), not a record count.
//! - Reset metadata is carried on every sample (`resets_at_unix`), never
//!   dropped.
//! - Chart grouping ([`History::chart_points`]) mirrors the shipped
//!   `points(for:since:)`: series is `reset-<epoch>` when a reset date is
//!   known, otherwise `legacy-<n>` with the window index inferred whenever
//!   the percent decreases.

use crate::{Provenance, Provider, Quota, Reading, Window};

/// Minimum interval between identical-percent samples, in seconds
/// (shipped `minimumSampleInterval`).
const MIN_SAMPLE_INTERVAL_SECS: i64 = 60;
/// Retention window in seconds: 60 days (shipped `retentionInterval`).
const RETENTION_SECS: i64 = 60 * 60 * 24 * 60;

/// One recorded weekly reading, with its reset metadata.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct WeeklySample {
    pub observed_at_unix: i64,
    pub remaining_percent: f64,
    /// Server-reported reset time identifying the weekly window, if known.
    pub resets_at_unix: Option<i64>,
}

/// One chart point: a sample plus its series key, mirroring the shipped
/// `TrackerUsageHistoryPoint` grouping.
#[derive(Clone, Debug, PartialEq)]
pub struct ChartPoint {
    pub sample: WeeklySample,
    /// `reset-<epoch>` when the reset date is known, else `legacy-<index>`.
    pub series: String,
}

/// In-memory weekly history for a single provider/track, driven by the
/// caller from reported quota readings.
#[derive(Clone, Debug, PartialEq)]
pub struct History {
    provider: Provider,
    samples: Vec<WeeklySample>,
}

impl History {
    pub fn new(provider: Provider) -> Self {
        Self {
            provider,
            samples: Vec::new(),
        }
    }

    pub fn provider(&self) -> Provider {
        self.provider
    }

    /// Record a quota reading if it belongs to this provider, is a weekly
    /// window, is [`Provenance::Reported`], and reads [`Reading::Known`] at
    /// `now_unix`. Returns whether a sample was recorded, applying the
    /// shipped 60-second identical-percent dedupe and 60-day retention.
    /// Samples must arrive in time order; an out-of-order sample is dropped.
    pub fn record(&mut self, quota: Quota, now_unix: i64, max_age_secs: u64) -> bool {
        if quota.provider != self.provider
            || quota.window != Window::Weekly
            || quota.provenance != Provenance::Reported
        {
            return false;
        }
        let Reading::Known(percent) = quota.remaining_at(now_unix, max_age_secs) else {
            return false;
        };
        let sample = WeeklySample {
            observed_at_unix: quota.observed_at_unix,
            remaining_percent: percent,
            resets_at_unix: quota.resets_at_unix,
        };
        if let Some(last) = self.samples.last() {
            if sample.observed_at_unix < last.observed_at_unix {
                return false;
            }
            if sample
                .observed_at_unix
                .saturating_sub(last.observed_at_unix)
                < MIN_SAMPLE_INTERVAL_SECS
                && sample.remaining_percent == last.remaining_percent
            {
                return false;
            }
        }
        self.samples.push(sample);
        let cutoff = sample.observed_at_unix.saturating_sub(RETENTION_SECS);
        self.samples.retain(|s| s.observed_at_unix >= cutoff);
        true
    }

    /// Samples in recording (time) order.
    pub fn samples(&self) -> impl Iterator<Item = WeeklySample> + '_ {
        self.samples.iter().copied()
    }

    pub fn len(&self) -> usize {
        self.samples.len()
    }

    pub fn is_empty(&self) -> bool {
        self.samples.is_empty()
    }

    pub fn latest(&self) -> Option<WeeklySample> {
        self.samples.last().copied()
    }

    /// Chart points since `since_unix` (inclusive), grouped exactly like the
    /// shipped store: by reset epoch when a reset date is known, otherwise
    /// by an inferred legacy window that advances when the percent drops.
    pub fn chart_points(&self, since_unix: i64) -> Vec<ChartPoint> {
        let mut inferred_window: u32 = 0;
        let mut previous_percent: Option<f64> = None;
        let mut points = Vec::new();
        for sample in &self.samples {
            if sample.observed_at_unix < since_unix {
                continue;
            }
            if let Some(previous) = previous_percent {
                if sample.remaining_percent < previous {
                    inferred_window += 1;
                }
            }
            previous_percent = Some(sample.remaining_percent);
            let series = match sample.resets_at_unix {
                Some(reset) => format!("reset-{reset}"),
                None => format!("legacy-{inferred_window}"),
            };
            points.push(ChartPoint {
                sample: *sample,
                series,
            });
        }
        points
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::Quota;

    fn quota(
        provider: Provider,
        window: Window,
        remaining_percent: Option<f64>,
        observed_at_unix: i64,
        resets_at_unix: Option<i64>,
        provenance: Provenance,
    ) -> Quota {
        Quota {
            provider,
            window,
            remaining_percent,
            observed_at_unix,
            resets_at_unix,
            provenance,
        }
    }

    fn weekly(percent: f64, observed_at_unix: i64) -> Quota {
        quota(
            Provider::Codex,
            Window::Weekly,
            Some(percent),
            observed_at_unix,
            Some(observed_at_unix + 100_000),
            Provenance::Reported,
        )
    }

    #[test]
    fn derived_provenance_is_rejected_even_when_known() {
        // remaining_at calls this Known(75.0); history must still refuse it.
        let derived = quota(
            Provider::Codex,
            Window::Weekly,
            Some(75.0),
            100,
            Some(9000),
            Provenance::Derived,
        );
        assert_eq!(derived.remaining_at(110, 60), Reading::Known(75.0));

        let mut history = History::new(Provider::Codex);
        assert!(!history.record(derived, 110, 60));
        assert!(history.is_empty());

        // The same reading as Reported is accepted.
        let reported = quota(
            Provider::Codex,
            Window::Weekly,
            Some(75.0),
            100,
            Some(9000),
            Provenance::Reported,
        );
        assert!(history.record(reported, 110, 60));
        assert_eq!(history.len(), 1);
    }

    #[test]
    fn extreme_timestamps_cannot_overflow_history_bookkeeping() {
        let mut history = History::new(Provider::Codex);
        for now in [i64::MIN, i64::MAX] {
            let reading = quota(
                Provider::Codex,
                Window::Weekly,
                Some(50.0),
                now,
                None,
                Provenance::Reported,
            );
            assert!(history.record(reading, now, 0));
        }
        assert_eq!(history.len(), 1);
        assert_eq!(history.latest().unwrap().observed_at_unix, i64::MAX);
    }

    #[test]
    fn records_known_reported_weekly_with_reset_metadata() {
        let mut history = History::new(Provider::Codex);
        assert!(history.record(weekly(80.0, 100), 110, 60));
        assert!(history.record(weekly(70.0, 1000), 1010, 60));
        assert_eq!(history.len(), 2);
        let latest = history.latest().expect("sample");
        assert_eq!(latest.observed_at_unix, 1000);
        assert_eq!(latest.remaining_percent, 70.0);
        assert_eq!(latest.resets_at_unix, Some(101_000));
    }

    #[test]
    fn ignores_session_windows_and_other_providers() {
        let mut history = History::new(Provider::Codex);
        let session = quota(
            Provider::Codex,
            Window::Session,
            Some(50.0),
            100,
            Some(2000),
            Provenance::Reported,
        );
        let foreign = quota(
            Provider::Claude,
            Window::Weekly,
            Some(50.0),
            100,
            Some(9000),
            Provenance::Reported,
        );
        assert!(!history.record(session, 110, 60));
        assert!(!history.record(foreign, 110, 60));
        assert!(history.is_empty());
        assert_eq!(history.provider(), Provider::Codex);
    }

    #[test]
    fn ignores_stale_unknown_and_invalid_readings() {
        let mut history = History::new(Provider::Codex);
        assert!(!history.record(weekly(0.0, 100), 500, 60)); // stale by age
        let reset_passed = quota(
            Provider::Codex,
            Window::Weekly,
            Some(0.0),
            100,
            Some(140),
            Provenance::Reported,
        );
        assert!(!history.record(reset_passed, 150, 60)); // reset passed
        let unknown = quota(
            Provider::Codex,
            Window::Weekly,
            None,
            100,
            Some(9000),
            Provenance::Reported,
        );
        assert!(!history.record(unknown, 110, 60));
        assert!(!history.record(weekly(250.0, 100), 110, 60));
        assert!(!history.record(weekly(f64::NAN, 100), 110, 60));
        assert!(history.is_empty());
    }

    #[test]
    fn identical_percent_within_60s_is_deduped_like_shipped_store() {
        let mut history = History::new(Provider::Codex);
        assert!(history.record(weekly(80.0, 100), 110, 60));
        // Same percent 30s later: skipped (shipped minimumSampleInterval).
        assert!(!history.record(weekly(80.0, 130), 140, 60));
        // Same percent exactly 60s after the recorded sample: recorded,
        // matching the shipped strict `< 60` comparison against latest.
        assert!(history.record(weekly(80.0, 160), 170, 60));
        // Different percent within 60s: recorded.
        assert!(history.record(weekly(79.0, 180), 190, 60));
        assert_eq!(history.len(), 3);
        let stamps: Vec<i64> = history.samples().map(|s| s.observed_at_unix).collect();
        assert_eq!(stamps, vec![100, 160, 180]);
    }

    #[test]
    fn retention_is_60_days_not_a_record_count() {
        let mut history = History::new(Provider::Codex);
        let t0 = 1_000_000;
        assert!(history.record(weekly(90.0, t0), t0 + 10, 60));
        // Exactly 60 days later: not older than the cutoff, kept.
        let t1 = t0 + RETENTION_SECS;
        assert!(history.record(weekly(80.0, t1), t1 + 10, 60));
        assert_eq!(history.len(), 2);
        // One second past: the first sample falls out of the 60-day window.
        assert!(history.record(weekly(70.0, t1 + 1), t1 + 11, 60));
        assert_eq!(history.len(), 2);
        assert_eq!(
            history.samples().next().expect("first").observed_at_unix,
            t1
        );
    }

    #[test]
    fn out_of_order_samples_are_dropped() {
        let mut history = History::new(Provider::Codex);
        assert!(history.record(weekly(80.0, 200), 210, 60));
        assert!(!history.record(weekly(90.0, 100), 210, 60));
        assert_eq!(history.len(), 1);
    }

    #[test]
    fn chart_points_group_by_reset_epoch_when_known() {
        let mut history = History::new(Provider::Codex);
        let at = |pct: f64, ts: i64, reset: i64| {
            quota(
                Provider::Codex,
                Window::Weekly,
                Some(pct),
                ts,
                Some(reset),
                Provenance::Reported,
            )
        };
        assert!(history.record(at(80.0, 100, 9000), 110, 60));
        assert!(history.record(at(60.0, 1000, 9000), 1010, 60));
        assert!(history.record(at(95.0, 2000, 20_000), 2010, 60));

        let points = history.chart_points(0);
        let series: Vec<&str> = points.iter().map(|p| p.series.as_str()).collect();
        assert_eq!(series, vec!["reset-9000", "reset-9000", "reset-20000"]);
        assert_eq!(points[2].sample.resets_at_unix, Some(20_000));
    }

    #[test]
    fn chart_points_infer_legacy_windows_on_percent_drop_without_resets() {
        let mut history = History::new(Provider::Claude);
        let at = |pct: f64, ts: i64| {
            quota(
                Provider::Claude,
                Window::Weekly,
                Some(pct),
                ts,
                None,
                Provenance::Reported,
            )
        };
        assert!(history.record(at(80.0, 100), 110, 60));
        assert!(history.record(at(70.0, 1000), 1010, 60));
        assert!(history.record(at(75.0, 2000), 2010, 60));
        assert!(history.record(at(40.0, 3000), 3010, 60));

        let points = history.chart_points(0);
        let series: Vec<&str> = points.iter().map(|p| p.series.as_str()).collect();
        assert_eq!(series, vec!["legacy-0", "legacy-1", "legacy-1", "legacy-2"]);
    }

    #[test]
    fn chart_points_respect_since_bound() {
        let mut history = History::new(Provider::Codex);
        assert!(history.record(weekly(80.0, 100), 110, 60));
        assert!(history.record(weekly(70.0, 1000), 1010, 60));
        let points = history.chart_points(1000);
        assert_eq!(points.len(), 1);
        assert_eq!(points[0].sample.observed_at_unix, 1000);
        assert!(history.chart_points(1001).is_empty());
    }

    #[test]
    fn separate_providers_keep_separate_histories() {
        let mut codex = History::new(Provider::Codex);
        let mut claude = History::new(Provider::Claude);
        assert!(codex.record(weekly(80.0, 100), 110, 60));
        let claude_q = quota(
            Provider::Claude,
            Window::Weekly,
            Some(40.0),
            100,
            Some(9000),
            Provenance::Reported,
        );
        assert!(claude.record(claude_q, 110, 60));
        assert_eq!(codex.latest().expect("codex").remaining_percent, 80.0);
        assert_eq!(claude.latest().expect("claude").remaining_percent, 40.0);
    }
}
