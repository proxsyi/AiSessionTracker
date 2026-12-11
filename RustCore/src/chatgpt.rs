//! Fixture-driven parser for regular ChatGPT `/conversation/init` usage data.
//!
//! This module performs no HTTP, cookie, credential, or account access. It is
//! intentionally not connected to the shipped Swift refresh path. Reset date
//! strings are not parsed here; Swift additionally accepts ISO-8601 strings.

use serde_json::{Map, Value};

use crate::{Provider, Window};

#[derive(Clone, Debug, Eq, PartialEq)]
pub struct ChatGptTrack {
    pub id: String,
    pub title: String,
    pub provider: Provider,
    pub window: Window,
    pub used_percent: Option<i64>,
    pub remaining: Option<i64>,
    pub limit: Option<i64>,
    pub resets_at_unix: Option<i64>,
    pub window_seconds: Option<i64>,
    pub is_blocked: bool,
    pub model_slug: Option<String>,
}

#[derive(Clone, Debug, Default, Eq, PartialEq)]
pub struct ConversationInitUsage {
    pub tracks: Vec<ChatGptTrack>,
    pub blocked_features: Vec<String>,
    pub observed_at_unix: i64,
}

/// Parse usage-bearing `/conversation/init` fields. This is a pure transform;
/// callers own transport, authentication and account binding. Observation time
/// is supplied by the caller and is never inferred from the payload.
pub fn parse_conversation_init(payload: &Value, observed_at_unix: i64) -> ConversationInitUsage {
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
    observed_at_unix: i64,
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
        Value::String(s) => s.trim().parse::<f64>().ok().filter(|v| v.is_finite()),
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
fn reset_at(object: &Map<String, Value>, observed_at_unix: i64) -> Option<i64> {
    if let Some(value) = object
        .get("reset_at")
        .or_else(|| object.get("resets_at"))
        .or_else(|| object.get("reset_time"))
    {
        return epoch_seconds(value);
    }

    let value = object
        .get("reset_after")
        .or_else(|| object.get("reset_after_seconds"))?;
    if let Some(seconds) = number(value) {
        if (0.0..10_000_000.0).contains(&seconds) {
            let delta = seconds.round();
            if delta >= i64::MIN as f64 && delta < i64::MAX as f64 {
                return observed_at_unix.checked_add(delta as i64);
            }
            return None;
        }
    }
    epoch_seconds(value)
}

fn epoch_seconds(value: &Value) -> Option<i64> {
    let stamp = number(value)?;
    let seconds = if stamp > 10_000_000_000.0 {
        stamp / 1000.0
    } else {
        stamp
    };
    let rounded = seconds.round();
    (rounded >= i64::MIN as f64 && rounded < i64::MAX as f64).then_some(rounded as i64)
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
        _ => raw
            .replace('_', " ")
            .split_whitespace()
            .map(capitalize)
            .collect::<Vec<_>>()
            .join(" "),
    }
}
fn display_model_name(slug: &str) -> String {
    slug.split('-')
        .map(capitalize)
        .collect::<Vec<_>>()
        .join(" ")
}
fn capitalize(word: &str) -> String {
    let mut chars = word.chars();
    chars
        .next()
        .map(|first| first.to_uppercase().collect::<String>() + chars.as_str())
        .unwrap_or_default()
}

#[cfg(test)]
mod tests {
    use super::parse_conversation_init;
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
        assert_eq!(model.remaining, Some(3));
        assert_eq!(model.limit, Some(5));
        assert_eq!(model.used_percent, Some(40));
        assert_eq!(model.resets_at_unix, Some(2_000_000_000));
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
    fn relative_reset_after_seconds_uses_the_supplied_observation_time() {
        let payload = serde_json::json!({
            "limits_progress": [{"feature_name": "deep_research", "remaining": 2, "reset_after_seconds": 3600}]
        });
        let parsed = parse_conversation_init(&payload, 1_900_000_000);
        assert_eq!(parsed.tracks[0].resets_at_unix, Some(1_900_003_600));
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
    fn malformed_counters_do_not_create_percentages_or_drop_blocked_features() {
        let payload = serde_json::json!({"model_limits": {"gpt-5": {"remaining": -1, "limit": 0}}, "limits_progress": "not-an-object", "blocked_features": ["voice", 7, {"feature_name": ""}]});
        let parsed = parse_conversation_init(&payload, 100);
        assert_eq!(parsed.tracks.len(), 1);
        assert_eq!(parsed.tracks[0].remaining, Some(-1));
        assert_eq!(parsed.tracks[0].used_percent, None);
        assert_eq!(parsed.blocked_features, ["voice"]);
    }
}
