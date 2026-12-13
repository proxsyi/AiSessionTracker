//! Fixture-driven parser for regular ChatGPT `/conversation/init` usage data.
//!
//! This module performs no HTTP, cookie, credential, or account access. It is
//! intentionally not connected to the shipped Swift refresh path. Reset fields
//! accept numeric epoch values, numeric relative durations anchored to the
//! supplied observation time, and RFC 3339-style date-times with explicit
//! offsets. Numeric subsecond precision is preserved; ISO date-time fractions
//! retain the source formatter's tested millisecond precision. Use
//! `parse_conversation_init_at` when the observation anchor itself is fractional.
//! The tested date/time separator must be uppercase `T`; the source fallback
//! also accepts lowercase `z` as the UTC suffix. Invalid calendar dates and
//! out-of-range offsets are intentionally rejected as malformed input even
//! though Foundation normalizes selected such values. Other ISO-8601 variants
//! remain unverified.

use serde_json::{Map, Value};
use unicode_segmentation::UnicodeSegmentation;

use crate::{Provider, Window};

#[derive(Clone, Debug, PartialEq)]
pub struct ChatGptTrack {
    pub id: String,
    pub title: String,
    pub provider: Provider,
    pub window: Window,
    pub used_percent: Option<i64>,
    pub remaining: Option<i64>,
    pub limit: Option<i64>,
    pub resets_at_unix: Option<f64>,
    pub window_seconds: Option<i64>,
    pub is_blocked: bool,
    pub model_slug: Option<String>,
}

#[derive(Clone, Debug, Default, PartialEq)]
pub struct ConversationInitUsage {
    pub tracks: Vec<ChatGptTrack>,
    pub blocked_features: Vec<String>,
    pub observed_at_unix: f64,
}

/// Parse usage-bearing `/conversation/init` fields with an integral Unix-second
/// observation anchor. Callers that have a subsecond observation instant should
/// use [`parse_conversation_init_at`].
pub fn parse_conversation_init(payload: &Value, observed_at_unix: i64) -> ConversationInitUsage {
    parse_conversation_init_at(payload, observed_at_unix as f64)
}

/// Parse usage-bearing `/conversation/init` fields with a precise observation
/// instant. This is a pure transform; callers own transport, authentication and
/// account binding. The observation time is never inferred from the payload.
/// Relative reset results outside `[i64::MIN, 2^63)` Unix seconds are rejected.
pub fn parse_conversation_init_at(payload: &Value, observed_at_unix: f64) -> ConversationInitUsage {
    let Some(object) = payload.as_object() else {
        return ConversationInitUsage {
            observed_at_unix,
            ..Default::default()
        };
    };
    let mut tracks = Vec::new();
    for (key, item) in entries(object.get("limits_progress")) {
        let Some(feature) = first_string(item, &["feature_name", "name", "feature"])
            .or_else(|| key.map(str::to_owned))
        else {
            continue;
        };
        let remaining = first_integer(item, &["remaining", "remaining_count"]);
        let limit = first_integer(item, &["limit", "total", "max"]);
        tracks.push(ChatGptTrack {
            id: format!("feature-{}", normalized_feature_id(&feature)),
            title: feature_title(&feature),
            provider: Provider::ChatGpt,
            window: Window::Feature,
            used_percent: used_percent(remaining, limit, item),
            remaining,
            limit,
            resets_at_unix: reset_at(item, observed_at_unix),
            window_seconds: first_integer(item, &["limit_window_seconds", "window_seconds"]),
            is_blocked: bool_field(item, "blocked") || remaining == Some(0),
            model_slug: None,
        });
    }
    if let Some(track) = global_message_track(object, observed_at_unix) {
        tracks.push(track);
    }
    for (key, item) in entries(object.get("model_limits")) {
        let Some(slug) =
            first_string(item, &["model_slug", "slug", "model"]).or_else(|| key.map(str::to_owned))
        else {
            continue;
        };
        let remaining = first_integer(
            item,
            &["remaining", "remaining_messages", "messages_remaining"],
        );
        let limit = first_integer(item, &["limit", "message_limit", "max_messages"]);
        tracks.push(ChatGptTrack {
            id: format!("model-{}", slug.to_lowercase()),
            title: format!("{} messages", display_model_name(&slug)),
            provider: Provider::ChatGpt,
            window: Window::Model,
            used_percent: used_percent(remaining, limit, item),
            remaining,
            limit,
            resets_at_unix: reset_at(item, observed_at_unix),
            window_seconds: first_integer(item, &["limit_window_seconds", "window_seconds"]),
            is_blocked: bool_field(item, "blocked")
                || bool_field(item, "limit_reached")
                || remaining == Some(0),
            model_slug: Some(slug),
        });
    }
    let blocked_features = object
        .get("blocked_features")
        .and_then(Value::as_array)
        .into_iter()
        .flatten()
        .filter_map(|value| {
            value
                .as_str()
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_owned)
                .or_else(|| {
                    value
                        .get("feature_name")
                        .and_then(Value::as_str)
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .map(str::to_owned)
                })
        })
        .collect();
    let mut seen = std::collections::HashSet::new();
    tracks.retain(|track| seen.insert(track.id.clone()));
    ConversationInitUsage {
        tracks,
        blocked_features,
        observed_at_unix,
    }
}

fn global_message_track(
    object: &Map<String, Value>,
    observed_at_unix: f64,
) -> Option<ChatGptTrack> {
    let keys = [
        "message_usage",
        "messages_usage",
        "message_limit",
        "message_limits",
    ];
    let mut candidates: Vec<&Map<String, Value>> = keys
        .iter()
        .filter_map(|key| object.get(*key).and_then(Value::as_object))
        .collect();
    if [
        "messages_remaining",
        "remaining_messages",
        "message_limit",
        "max_messages",
        "message_usage_percent",
    ]
    .iter()
    .any(|key| object.contains_key(*key))
    {
        candidates.push(object);
    }
    for item in candidates {
        let remaining = first_integer(
            item,
            &["remaining", "remaining_messages", "messages_remaining"],
        );
        let limit = first_integer(item, &["limit", "message_limit", "max_messages", "total"]);
        let explicit = first_number(
            item,
            &[
                "message_usage_percent",
                "used_percent",
                "usage_percentage",
                "percent",
            ],
        )
        .map(clamp_percent);
        let percent = explicit.or_else(|| used_percent(remaining, limit, item));
        if percent.is_none() && remaining.is_none() {
            continue;
        }
        return Some(ChatGptTrack {
            id: "chatgpt-message-usage".into(),
            title: "All ChatGPT messages".into(),
            provider: Provider::ChatGpt,
            window: Window::Model,
            used_percent: percent,
            remaining,
            limit,
            resets_at_unix: reset_at(item, observed_at_unix),
            window_seconds: first_integer(item, &["limit_window_seconds", "window_seconds"]),
            is_blocked: bool_field(item, "blocked")
                || bool_field(item, "limit_reached")
                || remaining == Some(0),
            model_slug: None,
        });
    }
    None
}

fn entries(value: Option<&Value>) -> Vec<(Option<&str>, &Map<String, Value>)> {
    match value {
        Some(Value::Array(rows)) => rows
            .iter()
            .filter_map(|v| v.as_object().map(|o| (None, o)))
            .collect(),
        Some(Value::Object(map)) => {
            let nested: Vec<_> = map
                .iter()
                .filter_map(|(key, value)| {
                    value.as_object().map(|object| (Some(key.as_str()), object))
                })
                .collect();
            if nested.is_empty() {
                vec![(None, map)]
            } else {
                nested
            }
        }
        _ => Vec::new(),
    }
}
fn first_string(object: &Map<String, Value>, keys: &[&str]) -> Option<String> {
    keys.iter().find_map(|key| {
        object
            .get(*key)
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_owned)
    })
}
fn number(value: &Value) -> Option<f64> {
    match value {
        Value::Number(n) => n.as_f64().filter(|v| v.is_finite()),
        Value::Bool(value) => Some(if *value { 1.0 } else { 0.0 }),
        Value::String(s) => s.parse::<f64>().ok().filter(|v| v.is_finite()),
        _ => None,
    }
}
fn first_number(object: &Map<String, Value>, keys: &[&str]) -> Option<f64> {
    keys.iter()
        .find_map(|key| object.get(*key).and_then(number))
}
fn integer(value: Option<&Value>) -> Option<i64> {
    let rounded = number(value?).map(f64::round)?;
    (rounded >= i64::MIN as f64 && rounded < i64::MAX as f64).then_some(rounded as i64)
}
fn first_integer(object: &Map<String, Value>, keys: &[&str]) -> Option<i64> {
    keys.iter().find_map(|key| integer(object.get(*key)))
}
fn used_percent(
    remaining: Option<i64>,
    limit: Option<i64>,
    object: &Map<String, Value>,
) -> Option<i64> {
    if let Some(value) = first_number(object, &["used_percent", "usage_percentage", "percent"]) {
        return Some(clamp_percent(value));
    }
    let (remaining, limit) = (remaining?, limit?);
    if limit <= 0 {
        return None;
    }
    Some(clamp_percent(
        (limit as f64 - remaining as f64) / limit as f64 * 100.0,
    ))
}
fn clamp_percent(value: f64) -> i64 {
    value.round().clamp(0.0, 100.0) as i64
}
fn bool_field(object: &Map<String, Value>, key: &str) -> bool {
    object.get(key).and_then(Value::as_bool) == Some(true)
}
fn reset_at(object: &Map<String, Value>, observed_at_unix: f64) -> Option<f64> {
    if let Some(value) = object
        .get("reset_at")
        .or_else(|| object.get("resets_at"))
        .or_else(|| object.get("reset_time"))
    {
        return timestamp(value);
    }

    let value = object
        .get("reset_after")
        .or_else(|| object.get("reset_after_seconds"))?;
    if let Some(seconds) = number(value) {
        if (0.0..10_000_000.0).contains(&seconds) {
            let reset = observed_at_unix + seconds;
            return supported_epoch_seconds(reset).then_some(reset);
        }
    }
    timestamp(value)
}

fn timestamp(value: &Value) -> Option<f64> {
    epoch_seconds(value).or_else(|| value.as_str().and_then(parse_iso8601))
}

const MIN_SUPPORTED_UNIX_SECONDS: f64 = i64::MIN as f64;
// `i64::MAX as f64` rounds up to 2^63, the exclusive upper bound.
const MAX_SUPPORTED_UNIX_SECONDS_EXCLUSIVE: f64 = 9_223_372_036_854_775_808.0;

fn supported_epoch_seconds(seconds: f64) -> bool {
    seconds.is_finite()
        && (MIN_SUPPORTED_UNIX_SECONDS..MAX_SUPPORTED_UNIX_SECONDS_EXCLUSIVE).contains(&seconds)
}

fn epoch_seconds(value: &Value) -> Option<f64> {
    let stamp = number(value)?;
    let seconds = if stamp > 10_000_000_000.0 {
        stamp / 1000.0
    } else {
        stamp
    };
    supported_epoch_seconds(seconds).then_some(seconds)
}

/// Parse an RFC 3339-style ISO-8601 date-time with an explicit UTC offset.
/// Match the source formatter's millisecond precision for fractional seconds.
fn parse_iso8601(raw: &str) -> Option<f64> {
    let value = raw.trim();
    let separator = value.find('T')?;
    let (date, time_zone) = value.split_at(separator);
    let date_bytes = date.as_bytes();
    if date_bytes.len() != 10
        || date_bytes[4] != b'-'
        || date_bytes[7] != b'-'
        || date_bytes
            .iter()
            .enumerate()
            .any(|(index, byte)| !matches!(index, 4 | 7) && !byte.is_ascii_digit())
    {
        return None;
    }
    let time_zone = &time_zone[1..];
    let mut date_parts = date.split('-');
    let year = date_parts.next()?.parse::<i64>().ok()?;
    let month = date_parts.next()?.parse::<i64>().ok()?;
    let day = date_parts.next()?.parse::<i64>().ok()?;
    if date_parts.next().is_some() || !(1..=9999).contains(&year) || !(1..=12).contains(&month) {
        return None;
    }
    let leap = year % 4 == 0 && (year % 100 != 0 || year % 400 == 0);
    let month_days = match month {
        2 if leap => 29,
        2 => 28,
        4 | 6 | 9 | 11 => 30,
        _ => 31,
    };
    if !(1..=month_days).contains(&day) {
        return None;
    }

    let (clock, offset_seconds) = if let Some(clock) = time_zone
        .strip_suffix('Z')
        .or_else(|| time_zone.strip_suffix('z'))
    {
        (clock, 0_i64)
    } else {
        let offset_index = time_zone
            .char_indices()
            .rev()
            .find(|(_, ch)| *ch == '+' || *ch == '-')
            .map(|(index, _)| index)?;
        let (clock, offset) = time_zone.split_at(offset_index);
        let sign = if offset.starts_with('-') {
            -1_i64
        } else {
            1_i64
        };
        let digits = offset.get(1..)?.replace(':', "");
        if digits.len() != 4 || !digits.bytes().all(|byte| byte.is_ascii_digit()) {
            return None;
        }
        let hours = digits[..2].parse::<i64>().ok()?;
        let minutes = digits[2..].parse::<i64>().ok()?;
        if hours > 23 || minutes > 59 {
            return None;
        }
        (clock, sign * (hours * 3600 + minutes * 60))
    };

    let mut clock_parts = clock.split(':');
    let hour_text = clock_parts.next()?;
    let minute_text = clock_parts.next()?;
    if hour_text.len() != 2 || minute_text.len() != 2 {
        return None;
    }
    let hour = hour_text.parse::<i64>().ok()?;
    let minute = minute_text.parse::<i64>().ok()?;
    let second_part = clock_parts.next()?;
    if clock_parts.next().is_some() {
        return None;
    }
    let second_text = second_part.split('.').next()?;
    if second_text.len() != 2 || second_part.matches('.').count() > 1 {
        return None;
    }
    let second = second_text.parse::<i64>().ok()?;
    let fractional_seconds = if let Some((_, fraction)) = second_part.split_once('.') {
        if fraction.is_empty() || !fraction.bytes().all(|byte| byte.is_ascii_digit()) {
            return None;
        }
        fraction
            .bytes()
            .take(3)
            .enumerate()
            .map(|(index, digit)| f64::from(digit - b'0') * 10_f64.powi(-((index as i32) + 1)))
            .sum::<f64>()
    } else {
        0.0
    };
    if !(0..=23).contains(&hour) || !(0..=59).contains(&minute) || !(0..=59).contains(&second) {
        return None;
    }

    let adjusted_year = year - i64::from(month <= 2);
    let era = adjusted_year.div_euclid(400);
    let year_of_era = adjusted_year - era * 400;
    let adjusted_month = month + if month > 2 { -3 } else { 9 };
    let day_of_year = (153 * adjusted_month + 2) / 5 + day - 1;
    let day_of_era = year_of_era * 365 + year_of_era / 4 - year_of_era / 100 + day_of_year;
    let days_since_epoch = era * 146_097 + day_of_era - 719_468;
    let whole_seconds = days_since_epoch
        .checked_mul(86_400)?
        .checked_add(hour * 3_600 + minute * 60 + second)?
        .checked_sub(offset_seconds)?;
    let timestamp = whole_seconds as f64 + fractional_seconds;
    timestamp.is_finite().then_some(timestamp)
}
fn normalized_feature_id(raw: &str) -> String {
    let normalized = raw.to_lowercase().replace('_', "-");
    match normalized.as_str() {
        "image-gen" | "image-generation" => "image-generation".into(),
        "file-upload" | "file-uploads" => "file-uploads".into(),
        "paste-text-to-file" | "paste-to-file" => "paste-to-file".into(),
        "video" | "screenshare" | "screen-share" => "video-screenshare".into(),
        "tasks" | "scheduled-tasks" => "scheduled-tasks".into(),
        _ => normalized,
    }
}
fn feature_title(raw: &str) -> String {
    match raw.to_lowercase().as_str() {
        "deep_research" => "Deep research".into(),
        "image_gen" => "Image generation".into(),
        "file_upload" => "File uploads".into(),
        "paste_text_to_file" => "Paste to file".into(),
        "odyssey" => "Agent mode".into(),
        "voice" => "Voice".into(),
        _ => capitalize(&raw.replace('_', " ")),
    }
}
fn display_model_name(slug: &str) -> String {
    slug.replace('-', " ").to_uppercase()
}
fn capitalize(word: &str) -> String {
    let mut title = String::with_capacity(word.len());
    let mut starts_word = true;
    for grapheme in word.graphemes(true) {
        let Some(first) = grapheme.chars().next() else {
            continue;
        };
        if first.is_numeric() {
            title.push_str(grapheme);
            starts_word = true;
        } else if first.is_alphanumeric() {
            if starts_word {
                title.push_str(&grapheme.to_uppercase());
            } else {
                title.push_str(&grapheme.to_lowercase());
            }
            starts_word = false;
        } else {
            title.push_str(grapheme);
            starts_word = grapheme != "'" && grapheme != "’";
        }
    }
    title
}

#[cfg(test)]
mod tests {
    use super::{parse_conversation_init, parse_conversation_init_at};
    use crate::{Provider, Window};

    #[test]
    fn parses_model_feature_global_usage_and_blocked_features() {
        let payload = serde_json::json!({
            "model_limits": {"gpt-5-4-t-mini": {"remaining": 3, "limit": 5, "reset_at": 2_000_000_000}},
            "limits_progress": [{"feature_name": "image_gen", "remaining": 20, "limit": 80, "blocked": false, "window_seconds": 86400}],
            "message_usage": {"remaining_messages": 30, "message_limit": 120},
            "blocked_features": ["voice", {"feature_name": "deep_research"}]
        });
        let parsed = parse_conversation_init(&payload, 1_900_000_000);
        assert_eq!(parsed.blocked_features, ["voice", "deep_research"]);
        assert_eq!(parsed.tracks.len(), 3);
        let model = parsed
            .tracks
            .iter()
            .find(|t| t.id == "model-gpt-5-4-t-mini")
            .unwrap();
        assert_eq!(model.provider, Provider::ChatGpt);
        assert_eq!(model.window, Window::Model);
        assert_eq!(model.title, "GPT 5 4 T MINI messages");
        assert_eq!(model.remaining, Some(3));
        assert_eq!(model.limit, Some(5));
        assert_eq!(model.used_percent, Some(40));
        assert_eq!(model.resets_at_unix, Some(2_000_000_000.0));
        let feature = parsed
            .tracks
            .iter()
            .find(|t| t.id == "feature-image-generation")
            .unwrap();
        assert_eq!(feature.window, Window::Feature);
        assert_eq!(feature.used_percent, Some(75));
        assert_eq!(feature.window_seconds, Some(86_400));
        let global = parsed
            .tracks
            .iter()
            .find(|t| t.id == "chatgpt-message-usage")
            .unwrap();
        assert_eq!(global.used_percent, Some(75));
        assert_eq!(global.remaining, Some(30));
        assert_eq!(global.limit, Some(120));
    }

    #[test]
    fn numeric_relative_resets_use_the_same_observation_time_for_models_and_features() {
        let payload = serde_json::json!({
            "model_limits": {
                "gpt-5": {"remaining": 1, "limit": 4, "reset_after": 30}
            },
            "limits_progress": [{
                "feature_name": "deep_research",
                "remaining": 1,
                "reset_after_seconds": 90
            }],
            "message_usage": {
                "remaining_messages": 1,
                "message_limit": 4,
                "reset_after": 120
            }
        });
        let parsed = parse_conversation_init(&payload, 1_800_000_000);
        let model = parsed
            .tracks
            .iter()
            .find(|track| track.id == "model-gpt-5")
            .unwrap();
        let feature = parsed
            .tracks
            .iter()
            .find(|track| track.id == "feature-deep-research")
            .unwrap();
        let global = parsed
            .tracks
            .iter()
            .find(|track| track.id == "chatgpt-message-usage")
            .unwrap();

        assert_eq!(model.resets_at_unix, Some(1_800_000_030.0));
        assert_eq!(feature.resets_at_unix, Some(1_800_000_090.0));
        assert_eq!(global.resets_at_unix, Some(1_800_000_120.0));
    }

    #[test]
    fn boolean_relative_reset_aliases_share_observation_anchor_across_track_families() {
        let observed_at = 1_800_000_000;
        let fixtures = [
            serde_json::json!({
                "model_limits": {"gpt-5": {"remaining": 1, "limit": 4, "reset_after": true}},
                "limits_progress": [{"feature_name": "deep_research", "remaining": 1, "reset_after_seconds": false}],
                "message_usage": {"remaining_messages": 1, "message_limit": 4, "reset_after": true}
            }),
            serde_json::json!({
                "model_limits": {"gpt-5-mini": {"remaining": 1, "limit": 4, "reset_after_seconds": false}},
                "limits_progress": [{"feature_name": "image_gen", "remaining": 1, "reset_after": true}],
                "messages_usage": {"remaining_messages": 1, "message_limit": 4, "reset_after_seconds": false}
            }),
        ];
        let tracks: Vec<_> = fixtures
            .iter()
            .flat_map(|payload| parse_conversation_init(payload, observed_at).tracks)
            .collect();
        let expected = [
            ("model-gpt-5", observed_at + 1),
            ("feature-deep-research", observed_at),
            ("chatgpt-message-usage", observed_at + 1),
            ("model-gpt-5-mini", observed_at),
            ("feature-image-generation", observed_at + 1),
            ("chatgpt-message-usage", observed_at),
        ];

        assert_eq!(tracks.len(), expected.len());
        for (id, reset) in expected {
            assert_eq!(
                tracks
                    .iter()
                    .filter(|track| track.id == id && track.resets_at_unix == Some(reset as f64))
                    .count(),
                1,
                "expected exactly one anchored reset for {id} at {reset}"
            );
        }
    }

    #[test]
    fn relative_reset_after_seconds_uses_the_supplied_observation_time() {
        let payload = serde_json::json!({
            "limits_progress": [{"feature_name": "deep_research", "remaining": 2, "reset_after_seconds": 3600}]
        });
        let parsed = parse_conversation_init(&payload, 1_900_000_000);
        assert_eq!(parsed.tracks[0].resets_at_unix, Some(1_900_003_600.0));
    }

    #[test]
    fn fractional_observation_time_is_preserved_for_relative_resets() {
        let payload = serde_json::json!({
            "model_limits": {
                "gpt-5": {"remaining": 1, "reset_after": 0.2}
            },
            "limits_progress": [{
                "feature_name": "deep_research",
                "remaining": 1,
                "reset_after": 0.4
            }],
            "message_usage": {
                "remaining_messages": 1,
                "message_limit": 4,
                "reset_after": 0.6
            }
        });
        let parsed = parse_conversation_init_at(&payload, 1_000.125);
        for (id, expected) in [
            ("model-gpt-5", 1_000.325),
            ("feature-deep-research", 1_000.525),
            ("chatgpt-message-usage", 1_000.725),
        ] {
            let track = parsed.tracks.iter().find(|track| track.id == id).unwrap();
            assert!(
                (track.resets_at_unix.unwrap() - expected).abs() < 0.000_001,
                "{id}"
            );
        }
    }

    #[test]
    fn relative_resets_outside_supported_unix_range_are_rejected() {
        let payload = serde_json::json!({
            "model_limits": {
                "gpt-5": {"remaining": 1, "reset_after": 1.0}
            }
        });

        let integer_anchor = parse_conversation_init(&payload, i64::MAX);
        assert_eq!(integer_anchor.tracks[0].resets_at_unix, None);

        for anchor in [f64::MAX, f64::MIN] {
            let parsed = parse_conversation_init_at(&payload, anchor);
            assert_eq!(parsed.tracks[0].resets_at_unix, None, "anchor={anchor}");
        }
    }

    #[test]
    fn numeric_millisecond_epoch_rejects_the_exclusive_i64_upper_bound() {
        let payload = serde_json::json!({
            "model_limits": {
                "gpt-5": {
                    "remaining": 1,
                    "reset_at": 9_223_372_036_854_775_808_000.0
                }
            }
        });
        let parsed = parse_conversation_init(&payload, 1_000);
        let model = parsed
            .tracks
            .iter()
            .find(|track| track.id == "model-gpt-5")
            .unwrap();

        assert_eq!(model.resets_at_unix, None);
    }

    #[test]
    fn fractional_reset_timestamps_preserve_subsecond_precision() {
        let payload = serde_json::json!({
            "model_limits": {
                "gpt-5": {"remaining": 1, "reset_at": 2_000_000_000.6}
            },
            "limits_progress": [{
                "feature_name": "deep_research",
                "remaining": 1,
                "reset_after": 3600.6
            }],
            "message_usage": {
                "remaining_messages": 1,
                "message_limit": 4,
                "reset_after": 0.25
            }
        });
        let parsed = parse_conversation_init(&payload, 1_000);
        let model = parsed
            .tracks
            .iter()
            .find(|track| track.window == Window::Model && track.model_slug.is_some())
            .unwrap();
        let feature = parsed
            .tracks
            .iter()
            .find(|track| track.window == Window::Feature)
            .unwrap();
        let global = parsed
            .tracks
            .iter()
            .find(|track| track.id == "chatgpt-message-usage")
            .unwrap();
        assert!((model.resets_at_unix.unwrap() - 2_000_000_000.6).abs() < 0.000_001);
        assert!((feature.resets_at_unix.unwrap() - 4_600.6).abs() < 0.000_001);
        assert!((global.resets_at_unix.unwrap() - 1_000.25).abs() < 0.000_001);
    }

    #[test]
    fn negative_fractional_reset_values_preserve_subsecond_precision() {
        let payload = serde_json::json!({
            "model_limits": {
                "gpt-5": {"remaining": 1, "reset_at": -0.6}
            },
            "limits_progress": [{
                "feature_name": "deep_research",
                "remaining": 1,
                "reset_after": -0.6
            }]
        });
        let parsed = parse_conversation_init(&payload, 1_000);
        let model = parsed
            .tracks
            .iter()
            .find(|track| track.window == Window::Model)
            .unwrap();
        let feature = parsed
            .tracks
            .iter()
            .find(|track| track.window == Window::Feature)
            .unwrap();
        assert!((model.resets_at_unix.unwrap() + 0.6).abs() < 0.000_001);
        assert!((feature.resets_at_unix.unwrap() + 0.6).abs() < 0.000_001);
    }

    #[test]
    fn iso8601_reset_after_preserves_fractional_millisecond_precision() {
        let payload = serde_json::json!({
            "limits_progress": [{
                "feature_name": "deep_research",
                "remaining": 2,
                "reset_after": "2026-08-30T12:34:56.123456+00:00"
            }]
        });
        let parsed = parse_conversation_init(&payload, 1_900_000_000);
        assert!((parsed.tracks[0].resets_at_unix.unwrap() - 1_788_093_296.123).abs() < 0.000_001);
    }

    #[test]
    fn iso8601_reset_at_preserves_source_millisecond_precision_for_variable_digit_counts() {
        for (fraction, expected_fraction) in
            [("1", 0.1), ("12", 0.12), ("123", 0.123), ("1234", 0.123)]
        {
            let payload = serde_json::json!({
                "model_limits": {
                    "gpt-5": {
                        "remaining": 1,
                        "reset_at": format!("2026-08-30T12:34:56.{fraction}+00:00")
                    }
                }
            });
            let parsed = parse_conversation_init(&payload, 1_900_000_000);
            let model = parsed
                .tracks
                .iter()
                .find(|track| track.window == Window::Model)
                .unwrap();

            assert!(
                (model.resets_at_unix.unwrap() - (1_788_093_296.0 + expected_fraction)).abs()
                    < 0.000_001,
                "fraction={fraction}"
            );
        }
    }

    #[test]
    fn iso8601_rejects_invalid_calendar_and_offset_values() {
        for value in [
            "2026-02-30T12:34:56Z",
            "2026-08-30T12:34:56+24:00",
            "2026-08-30T12:34:56+00:60",
            "2026-08-30T12:34:56.badZ",
        ] {
            let payload = serde_json::json!({
                "model_limits": {"gpt-5": {"remaining": 1, "reset_at": value}}
            });
            let parsed = parse_conversation_init(&payload, 1_900_000_000);
            let model = parsed
                .tracks
                .iter()
                .find(|track| track.window == Window::Model)
                .unwrap();

            assert_eq!(model.resets_at_unix, None, "{value}");
        }
    }

    #[test]
    fn reset_after_iso8601_fallback_rejects_invalid_calendar_date() {
        let payload = serde_json::json!({
            "model_limits": {
                "gpt-5": {
                    "remaining": 1,
                    "reset_after": "2026-02-30T12:34:56Z"
                }
            }
        });
        let parsed = parse_conversation_init(&payload, 1_900_000_000);
        let model = parsed
            .tracks
            .iter()
            .find(|track| track.window == Window::Model)
            .unwrap();

        assert_eq!(model.resets_at_unix, None);
    }

    #[test]
    fn iso8601_numeric_offsets_are_normalized_to_utc() {
        for value in [
            "2026-08-30T14:34:56+02:00",
            "2026-08-30T07:34:56-05:00",
            "2026-08-30T12:34:56+0000",
        ] {
            let payload = serde_json::json!({
                "model_limits": {"gpt-5": {"remaining": 1, "reset_at": value}}
            });
            let parsed = parse_conversation_init(&payload, 1_900_000_000);
            assert_eq!(parsed.tracks[0].resets_at_unix, Some(1_788_093_296.0));
        }
    }

    #[test]
    fn iso8601_lowercase_z_matches_swift_fallback_formatter() {
        let payload = serde_json::json!({
            "model_limits": {
                "gpt-5": {"remaining": 1, "reset_at": "2026-08-30T12:34:56z"}
            }
        });
        let parsed = parse_conversation_init(&payload, 1_900_000_000);
        let model = parsed
            .tracks
            .iter()
            .find(|track| track.window == Window::Model)
            .unwrap();
        assert_eq!(model.resets_at_unix, Some(1_788_093_296.0));
    }

    #[test]
    fn iso8601_reset_accepts_whitespace_padding_like_swift() {
        let payload = serde_json::json!({
            "model_limits": {
                "gpt-5": {"remaining": 1, "reset_at": " 2026-08-30T12:34:56Z "}
            }
        });
        let parsed = parse_conversation_init(&payload, 1_900_000_000);
        let model = parsed
            .tracks
            .iter()
            .find(|track| track.window == Window::Model)
            .unwrap();

        assert_eq!(model.resets_at_unix, Some(1_788_093_296.0));
    }

    #[test]
    fn boolean_model_counters_match_swift_nsnumber_bridge() {
        let payload = serde_json::json!({
            "model_limits": {
                "gpt-5": {"remaining": true, "limit": 4},
                "gpt-5-mini": {"remaining": false, "limit": 4}
            }
        });
        let parsed = parse_conversation_init(&payload, 100);
        let true_model = parsed
            .tracks
            .iter()
            .find(|track| track.id == "model-gpt-5")
            .unwrap();
        let false_model = parsed
            .tracks
            .iter()
            .find(|track| track.id == "model-gpt-5-mini")
            .unwrap();

        assert_eq!(true_model.remaining, Some(1));
        assert_eq!(true_model.used_percent, Some(75));
        assert_eq!(false_model.remaining, Some(0));
        assert_eq!(false_model.used_percent, Some(100));
    }

    #[test]
    fn non_finite_numeric_strings_are_ignored_like_swift() {
        let payload = serde_json::json!({
            "model_limits": {
                "gpt-5": {"remaining": "NaN", "limit": 4, "reset_at": "Infinity"},
                "gpt-5-mini": {"remaining": 1, "limit": 4, "used_percent": "Infinity", "reset_after": "NaN"}
            }
        });
        let parsed = parse_conversation_init(&payload, 100);
        let nan_remaining = parsed
            .tracks
            .iter()
            .find(|track| track.id == "model-gpt-5")
            .unwrap();
        let infinite_percent = parsed
            .tracks
            .iter()
            .find(|track| track.id == "model-gpt-5-mini")
            .unwrap();

        assert_eq!(nan_remaining.remaining, None);
        assert_eq!(nan_remaining.used_percent, None);
        assert_eq!(nan_remaining.resets_at_unix, None);
        assert_eq!(infinite_percent.remaining, Some(1));
        assert_eq!(infinite_percent.used_percent, Some(75));
        assert_eq!(infinite_percent.resets_at_unix, None);
    }

    #[test]
    fn out_of_range_finite_numbers_are_ignored_or_clamped_without_trapping() {
        let payload = serde_json::json!({
            "model_limits": {
                "gpt-5": {"remaining": "1e300", "limit": 4},
                "gpt-5-mini": {"remaining": 1, "limit": 4, "used_percent": "1e300"},
                "gpt-4o": {"remaining": -9e18, "limit": 9e18}
            },
            "limits_progress": [{
                "feature_name": "deep_research",
                "remaining": 1,
                "limit": 4,
                "used_percent": 1e300,
                "window_seconds": "1e300"
            }]
        });
        let parsed = parse_conversation_init(&payload, 100);
        let huge_remaining = parsed
            .tracks
            .iter()
            .find(|track| track.id == "model-gpt-5")
            .unwrap();
        let huge_percent = parsed
            .tracks
            .iter()
            .find(|track| track.id == "model-gpt-5-mini")
            .unwrap();
        let overflowing_difference = parsed
            .tracks
            .iter()
            .find(|track| track.id == "model-gpt-4o")
            .unwrap();
        let huge_window = parsed
            .tracks
            .iter()
            .find(|track| track.id == "feature-deep-research")
            .unwrap();

        assert_eq!(huge_remaining.remaining, None);
        assert_eq!(huge_remaining.used_percent, None);
        assert_eq!(huge_percent.used_percent, Some(100));
        assert_eq!(overflowing_difference.used_percent, Some(100));
        assert_eq!(huge_window.used_percent, Some(100));
        assert_eq!(huge_window.window_seconds, None);
    }

    #[test]
    fn boolean_reset_values_match_swift_nsnumber_bridge() {
        let payload = serde_json::json!({
            "model_limits": {
                "gpt-5": {"remaining": 1, "limit": 4, "reset_at": true},
                "gpt-5-mini": {"remaining": 1, "limit": 4, "reset_at": false},
                "gpt-4.1": {"remaining": 1, "limit": 4, "reset_after": true},
                "gpt-4.1-mini": {"remaining": 1, "limit": 4, "reset_after": false},
                "gpt-4o": {"remaining": 1, "limit": 4, "resets_at": true},
                "gpt-4o-mini": {"remaining": 1, "limit": 4, "reset_time": false},
                "gpt-4.1-nano": {"remaining": 1, "limit": 4, "reset_after_seconds": true}
            }
        });
        let parsed = parse_conversation_init(&payload, 100);
        let reset_at_true = parsed
            .tracks
            .iter()
            .find(|track| track.id == "model-gpt-5")
            .unwrap();
        let reset_at_false = parsed
            .tracks
            .iter()
            .find(|track| track.id == "model-gpt-5-mini")
            .unwrap();
        let reset_after_true = parsed
            .tracks
            .iter()
            .find(|track| track.id == "model-gpt-4.1")
            .unwrap();
        let reset_after_false = parsed
            .tracks
            .iter()
            .find(|track| track.id == "model-gpt-4.1-mini")
            .unwrap();
        let resets_at_alias = parsed
            .tracks
            .iter()
            .find(|track| track.id == "model-gpt-4o")
            .unwrap();
        let reset_time_alias = parsed
            .tracks
            .iter()
            .find(|track| track.id == "model-gpt-4o-mini")
            .unwrap();
        let reset_after_seconds_alias = parsed
            .tracks
            .iter()
            .find(|track| track.id == "model-gpt-4.1-nano")
            .unwrap();

        assert_eq!(reset_at_true.resets_at_unix, Some(1.0));
        assert_eq!(reset_at_false.resets_at_unix, Some(0.0));
        assert_eq!(reset_after_true.resets_at_unix, Some(101.0));
        assert_eq!(reset_after_false.resets_at_unix, Some(100.0));
        assert_eq!(resets_at_alias.resets_at_unix, Some(1.0));
        assert_eq!(reset_time_alias.resets_at_unix, Some(0.0));
        assert_eq!(reset_after_seconds_alias.resets_at_unix, Some(101.0));
    }

    #[test]
    fn whitespace_numeric_strings_are_rejected_like_swift() {
        let payload = serde_json::json!({
            "model_limits": {
                "gpt-5": {"remaining": " 1", "limit": "2 "}
            }
        });
        let parsed = parse_conversation_init(&payload, 100);
        let model = parsed
            .tracks
            .iter()
            .find(|track| track.window == Window::Model)
            .unwrap();
        assert_eq!(model.remaining, None);
        assert_eq!(model.limit, None);
        assert_eq!(model.used_percent, None);
    }

    #[test]
    fn invalid_iso8601_reset_values_fail_closed() {
        for value in [
            "2026-02-30T12:00:00Z",
            "2026-08-30T12:00:00+25:00",
            "2026-08-30T12:00:00",
            "2026-8-30T12:00:00Z",
            "2026-08-30t12:34:56Z",
        ] {
            let payload = serde_json::json!({
                "limits_progress": [{"feature_name": "deep_research", "reset_at": value}]
            });
            let parsed = parse_conversation_init(&payload, 1_900_000_000);
            assert_eq!(parsed.tracks[0].resets_at_unix, None, "{value}");
        }
    }

    #[test]
    fn does_not_invent_percent_or_global_track_without_a_counter() {
        let payload = serde_json::json!({"limits_progress": [{"feature_name": "deep_research", "remaining": 17}], "model": "gpt-5", "message_limit": 120});
        let parsed = parse_conversation_init(&payload, 100);
        assert_eq!(parsed.tracks.len(), 1);
        assert_eq!(parsed.tracks[0].remaining, Some(17));
        assert_eq!(parsed.tracks[0].used_percent, None);
    }

    #[test]
    fn fallback_feature_titles_match_swift_capitalized_casing() {
        let payload = serde_json::json!({
            "limits_progress": [{"feature_name": "WEB_SEARCH", "remaining": 1, "limit": 2}]
        });
        let parsed = parse_conversation_init(&payload, 100);
        assert_eq!(parsed.tracks[0].title, "Web Search");
    }

    #[test]
    fn fallback_feature_titles_capitalize_after_punctuation() {
        for (feature, expected) in [
            ("WEB-SEARCH", "Web-Search"),
            ("MIXED.case", "Mixed.Case"),
            ("O'REILLY", "O'reilly"),
            ("GPT-5-4-T-MINI", "Gpt-5-4-T-Mini"),
        ] {
            let payload = serde_json::json!({
                "limits_progress": [{"feature_name": feature, "remaining": 1, "limit": 2}]
            });
            let parsed = parse_conversation_init(&payload, 100);
            assert_eq!(parsed.tracks[0].title, expected, "{feature}");
        }
    }

    #[test]
    fn fallback_feature_titles_preserve_repeated_whitespace() {
        let payload = serde_json::json!({
            "limits_progress": [
                {"feature_name": "MIXED  CASE", "remaining": 1, "limit": 2},
                {"feature_name": "MIXED\tCASE", "remaining": 1, "limit": 2}
            ]
        });
        let parsed = parse_conversation_init(&payload, 100);
        assert_eq!(parsed.tracks[0].title, "Mixed  Case");
        assert_eq!(parsed.tracks[1].title, "Mixed\tCase");
    }

    #[test]
    fn decomposed_combining_mark_does_not_start_a_new_word() {
        let payload = serde_json::json!({
            "limits_progress": [{"feature_name": "MIXED\u{301}CASE", "remaining": 1, "limit": 2}]
        });
        let parsed = parse_conversation_init(&payload, 100);
        assert_eq!(parsed.tracks[0].title, "Mixed\u{301}case");
    }

    #[test]
    fn precomposed_accent_stays_with_the_same_word() {
        let payload = serde_json::json!({
            "limits_progress": [{"feature_name": "MIXÉDCASE", "remaining": 1, "limit": 2}]
        });
        let parsed = parse_conversation_init(&payload, 100);
        assert_eq!(parsed.tracks[0].title, "Mixédcase");
    }

    #[test]
    fn digits_start_a_new_title_word_like_swift_capitalized() {
        let payload = serde_json::json!({
            "limits_progress": [{"feature_name": "GPT5MINI", "remaining": 1, "limit": 2}]
        });
        let parsed = parse_conversation_init(&payload, 100);
        assert_eq!(parsed.tracks[0].title, "Gpt5Mini");
    }

    #[test]
    fn normalized_duplicate_feature_ids_keep_the_first_source_track() {
        let payload = serde_json::json!({
            "limits_progress": [
                {"feature_name": "image_gen", "remaining": 8, "limit": 10},
                {"feature_name": "image-generation", "remaining": 2, "limit": 10}
            ]
        });
        let parsed = parse_conversation_init(&payload, 100);
        let matching: Vec<_> = parsed
            .tracks
            .iter()
            .filter(|track| track.id == "feature-image-generation")
            .collect();
        assert_eq!(matching.len(), 1);
        assert_eq!(matching[0].remaining, Some(8));
    }

    #[test]
    fn malformed_counters_do_not_create_percentages_or_drop_blocked_features() {
        let payload = serde_json::json!({"model_limits": {"gpt-5": {"remaining": -1, "limit": 0}}, "limits_progress": "not-an-object", "blocked_features": ["voice", 7, {"feature_name": ""}]});
        let parsed = parse_conversation_init(&payload, 100);
        assert_eq!(parsed.tracks.len(), 1);
        assert_eq!(parsed.tracks[0].remaining, Some(-1));
        assert_eq!(parsed.tracks[0].used_percent, None);
        assert_eq!(parsed.blocked_features, ["voice"]);
    }
}
