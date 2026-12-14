//! Parse the limited output of Claude Code's read-only usage bridge.
//!
//! Reset labels are kept in the CLI's original timezone. Do not use a
//! display label as a machine scheduling deadline.

use serde::{Deserialize, Serialize};

#[derive(Debug, PartialEq, Serialize)]
pub struct CliUsage {
    pub session: Option<Window>,
    pub weekly: Option<Window>,
}

#[derive(Debug, PartialEq, Serialize)]
pub struct Window {
    pub used_percent: u8,
    pub reset_label: Option<String>,
}

#[derive(Debug, PartialEq, Eq)]
pub enum ParseError {
    Envelope,
    Window,
    Duplicate,
}

pub const MAX_BYTES: usize = 2048;

#[derive(Serialize)]
pub struct PingReadiness {
    #[serde(serialize_with = "serialize_scope")]
    pub account_scope: crate::cli_ping::LocalSessionId,
    pub usage: CliUsage,
}

fn serialize_scope<S: serde::Serializer>(
    value: &crate::cli_ping::LocalSessionId,
    serializer: S,
) -> Result<S::Ok, S::Error> {
    serializer.serialize_str(value.as_str())
}

/// Private sanitized output of the no-inference ping readiness probe. The
/// result proves auth/tool isolation and quotas, but does not authorize a send.
pub fn parse_ping_readiness(input: &[u8]) -> Result<PingReadiness, ParseError> {
    #[derive(Deserialize)]
    #[serde(deny_unknown_fields, rename_all = "camelCase")]
    struct Output {
        schema: u8,
        account_scope: String,
        windows: Vec<String>,
        tool_free: bool,
    }
    if input.len() > MAX_BYTES {
        return Err(ParseError::Envelope);
    }
    let out: Output = serde_json::from_slice(input).map_err(|_| ParseError::Envelope)?;
    if out.schema != 1 || !out.tool_free {
        return Err(ParseError::Envelope);
    }
    let account =
        crate::cli_ping::LocalSessionId::parse(&out.account_scope).ok_or(ParseError::Envelope)?;
    let usage = parse_windows(out.windows)?;
    Ok(PingReadiness {
        account_scope: account,
        usage,
    })
}

pub fn parse(input: &[u8]) -> Result<CliUsage, ParseError> {
    #[derive(Deserialize)]
    #[serde(deny_unknown_fields)]
    struct Output {
        schema: u8,
        windows: Vec<String>,
    }
    if input.len() > MAX_BYTES {
        return Err(ParseError::Envelope);
    }
    let out: Output = serde_json::from_slice(input).map_err(|_| ParseError::Envelope)?;
    if out.schema != 1 {
        return Err(ParseError::Envelope);
    }
    parse_windows(out.windows)
}

fn parse_windows(windows: Vec<String>) -> Result<CliUsage, ParseError> {
    if !(1..=2).contains(&windows.len()) {
        return Err(ParseError::Envelope);
    }
    let mut result = CliUsage {
        session: None,
        weekly: None,
    };
    for line in windows {
        let (target, rest) = if let Some(rest) = line.strip_prefix("Current session: ") {
            (&mut result.session, rest)
        } else if let Some(rest) = line.strip_prefix("Current week (all models): ") {
            (&mut result.weekly, rest)
        } else {
            return Err(ParseError::Window);
        };
        if target.is_some() {
            return Err(ParseError::Duplicate);
        }
        *target = Some(parse_window(rest)?);
    }
    Ok(result)
}

fn parse_window(line: &str) -> Result<Window, ParseError> {
    let mut parts = line.split(" · ");
    let usage = parts.next().unwrap_or_default();
    let used = usage.strip_suffix("% used").ok_or(ParseError::Window)?;
    if !(1..=3).contains(&used.len()) || !used.bytes().all(|c| c.is_ascii_digit()) {
        return Err(ParseError::Window);
    }
    let used_percent = used
        .parse::<u8>()
        .ok()
        .filter(|p| *p <= 100)
        .ok_or(ParseError::Window)?;
    let mut reset_label = None;
    let mut saw_day = false;
    for part in parts {
        if let Some(label) = part.strip_prefix("resets ") {
            if reset_label.is_some() || !valid_reset_label(label) {
                return Err(ParseError::Window);
            }
            reset_label = Some(label.to_owned());
        } else if let Some(day) = part
            .strip_prefix("day ")
            .and_then(|p| p.strip_suffix(" of 7"))
        {
            if saw_day || !matches!(day.parse::<u8>(), Ok(1..=7)) {
                return Err(ParseError::Window);
            }
            saw_day = true;
        } else {
            return Err(ParseError::Window);
        }
    }
    Ok(Window {
        used_percent,
        reset_label,
    })
}

fn valid_reset_label(label: &str) -> bool {
    let Some((time, zone)) = label.strip_suffix(')').and_then(|s| s.rsplit_once(" (")) else {
        return false;
    };
    if !(2..=70).contains(&time.len()) || !(2..=64).contains(&zone.len()) {
        return false;
    }
    if !time
        .bytes()
        .all(|b| b.is_ascii_alphanumeric() || b" :,/-".contains(&b))
        || !zone
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"/_+-".contains(&b))
    {
        return false;
    }
    let clock = time.split_ascii_whitespace().last().unwrap_or_default();
    let Some(digits) = clock
        .strip_suffix("am")
        .or_else(|| clock.strip_suffix("pm"))
    else {
        return false;
    };
    let (hour, minute) = digits
        .split_once(':')
        .map_or((digits, "00"), |(h, m)| (h, m));
    (1..=2).contains(&hour.len())
        && hour.bytes().all(|c| c.is_ascii_digit())
        && matches!(hour.parse::<u8>(), Ok(1..=12))
        && minute.len() == 2
        && minute.bytes().all(|c| c.is_ascii_digit())
        && matches!(minute.parse::<u8>(), Ok(0..=59))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn raw(windows: &[&str]) -> Vec<u8> {
        serde_json::to_vec(&serde_json::json!({"schema":1,"windows":windows})).unwrap()
    }

    #[test]
    fn parses_verified_snapshot_and_does_not_invent_missing_reset() {
        let actual = parse(&raw(&[
            "Current session: 0% used",
            "Current week (all models): 100% used · day 7 of 7 · resets Dec 14 at 4pm (America/New_York)",
        ])).unwrap();
        assert_eq!(
            actual.session.unwrap(),
            Window {
                used_percent: 0,
                reset_label: None
            }
        );
        let w = actual.weekly.unwrap();
        assert_eq!(w.used_percent, 100);
        assert_eq!(
            w.reset_label.as_deref(),
            Some("Dec 14 at 4pm (America/New_York)")
        );
    }

    #[test]
    fn partial_read_is_partial_not_zero() {
        let actual = parse(&raw(&["Current session: 17% used · resets 11:45am (UTC)"])).unwrap();
        assert_eq!(actual.session.unwrap().used_percent, 17);
        assert!(actual.weekly.is_none());
    }

    #[test]
    fn rejects_out_of_range_drift_and_duplicate_windows() {
        for malformed in [
            "Current session: 101% used",
            "Current session: +1% used",
            "Current session: 5% remaining",
            "Current session: 5% used · costs $12",
            "Current session: 5% used · resets 17pm (UTC)",
            "Current session: 5% used · resets 11:80am (UTC)",
            "Current session: 5% used · resets soon",
        ] {
            assert_eq!(
                parse(&raw(&[malformed])),
                Err(ParseError::Window),
                "{malformed}"
            );
        }
        let a = "Current session: 1% used";
        assert_eq!(parse(&raw(&[a, a])), Err(ParseError::Duplicate));
        assert_eq!(parse(&raw(&[])), Err(ParseError::Envelope));
    }
}

#[cfg(test)]
mod readiness_tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn ping_readiness_keeps_scope_and_requires_tool_proof() {
        let mut fixture = json!({
            "schema": 1,
            "accountScope": "8e3177ba-d45d-4ced-8ffe-37183fb4e574",
            "toolFree": true,
            "windows": ["Current session: 0% used","Current week (all models): 100% used"]
        });
        let decode = |input: &serde_json::Value| parse_ping_readiness(input.to_string().as_bytes());
        assert_eq!(
            decode(&fixture).unwrap().usage.weekly.unwrap().used_percent,
            100
        );
        fixture["toolFree"] = json!(false);
        assert!(decode(&fixture).is_err());
        fixture["toolFree"] = json!(true);
        fixture["accountScope"] = json!("personal@example.com");
        assert!(decode(&fixture).is_err());
    }
}
