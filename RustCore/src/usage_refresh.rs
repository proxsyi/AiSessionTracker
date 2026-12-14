//! Shared CLI usage refresh state for the combined app.
//!
//! The host turns a valid ticket into one short-lived provider read. This
//! module has no process, web, credential, or inference capability.

use crate::{Provenance, Provider, Quota, Reading, Window};

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum CliProvider {
    Codex,
    Claude,
}

impl CliProvider {
    fn quota_provider(self) -> Provider {
        match self {
            Self::Codex => Provider::Codex,
            Self::Claude => Provider::Claude,
        }
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Connection {
    NotInstalled,
    SignedOut,
    Ready,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum RefreshTrigger {
    Timer,
    Manual,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum RefreshError {
    CliMissing,
    SignInRequired,
    TimedOut,
    Malformed,
    Unavailable,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub struct RefreshTicket {
    sequence: u64,
    provider: CliProvider,
    pub trigger: RefreshTrigger,
}

impl RefreshTicket {
    pub fn provider(self) -> CliProvider {
        self.provider
    }
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum StartRefresh {
    Read(RefreshTicket),
    InProgress,
    NotReady(Connection),
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub struct UsageDisplay {
    pub last_reported: Option<Quota>,
    pub reading: Reading,
}

#[derive(Debug)]
struct ProviderState {
    connection: Connection,
    pending: Option<RefreshTicket>,
    session: Option<Quota>,
    weekly: Option<Quota>,
    session_current: bool,
    weekly_current: bool,
    last_error: Option<RefreshError>,
}

impl Default for ProviderState {
    fn default() -> Self {
        Self {
            connection: Connection::SignedOut,
            pending: None,
            session: None,
            weekly: None,
            session_current: false,
            weekly_current: false,
            last_error: None,
        }
    }
}

#[derive(Debug, Default)]
pub struct UsageRefresh {
    next_sequence: u64,
    codex: ProviderState,
    claude: ProviderState,
}

impl UsageRefresh {
    fn state(&self, provider: CliProvider) -> &ProviderState {
        match provider {
            CliProvider::Codex => &self.codex,
            CliProvider::Claude => &self.claude,
        }
    }

    fn state_mut(&mut self, provider: CliProvider) -> &mut ProviderState {
        match provider {
            CliProvider::Codex => &mut self.codex,
            CliProvider::Claude => &mut self.claude,
        }
    }

    /// Call whenever a provider account changes or is disconnected, including
    /// a change from Ready to Ready. Old account samples and replies are dropped.
    pub fn replace_connection(&mut self, provider: CliProvider, connection: Connection) {
        *self.state_mut(provider) = ProviderState {
            connection,
            ..ProviderState::default()
        };
    }

    pub fn start(&mut self, provider: CliProvider, trigger: RefreshTrigger) -> StartRefresh {
        let state = self.state(provider);
        if state.connection != Connection::Ready {
            return StartRefresh::NotReady(state.connection);
        }
        if state.pending.is_some() {
            return StartRefresh::InProgress;
        }
        self.next_sequence = self
            .next_sequence
            .checked_add(1)
            .expect("refresh ticket exhausted");
        let ticket = RefreshTicket {
            provider,
            sequence: self.next_sequence,
            trigger,
        };
        self.state_mut(provider).pending = Some(ticket);
        StartRefresh::Read(ticket)
    }

    /// Adapters must bind the read to the selected account and report its
    /// actual observation time. An obsolete ticket can't write new state.
    pub fn finish(
        &mut self,
        ticket: RefreshTicket,
        result: Result<&[Quota], RefreshError>,
        now: i64,
    ) -> bool {
        let state = self.state_mut(ticket.provider);
        if state.pending != Some(ticket) {
            return false;
        }
        state.pending = None;
        state.session_current = false;
        state.weekly_current = false;
        let (session, weekly) = match result.and_then(|rows| validate(ticket.provider, rows, now)) {
            Ok(windows) => windows,
            Err(error) => {
                if let Some(connection) = match error {
                    RefreshError::CliMissing => Some(Connection::NotInstalled),
                    RefreshError::SignInRequired => Some(Connection::SignedOut),
                    _ => None,
                } {
                    *state = ProviderState {
                        connection,
                        last_error: Some(error),
                        ..ProviderState::default()
                    };
                } else {
                    state.last_error = Some(error);
                }
                return true;
            }
        };
        if let Some(quota) = session {
            state.session = Some(quota);
            state.session_current = true;
        }
        if let Some(quota) = weekly {
            state.weekly = Some(quota);
            state.weekly_current = true;
        }
        state.last_error = None;
        true
    }

    pub fn error(&self, provider: CliProvider) -> Option<RefreshError> {
        self.state(provider).last_error
    }

    pub fn display(
        &self,
        provider: CliProvider,
        window: Window,
        now: i64,
        max_age: u64,
    ) -> UsageDisplay {
        let state = self.state(provider);
        let (last_reported, current) = match window {
            Window::Session => (state.session, state.session_current),
            Window::Weekly => (state.weekly, state.weekly_current),
            _ => (None, false),
        };
        let reading = match last_reported {
            Some(quota) if current => quota.remaining_at(now, max_age),
            Some(_) => Reading::Stale,
            None => Reading::Unknown,
        };
        UsageDisplay {
            last_reported,
            reading,
        }
    }
}

fn validate(
    provider: CliProvider,
    rows: &[Quota],
    now: i64,
) -> Result<(Option<Quota>, Option<Quota>), RefreshError> {
    let mut session = None;
    let mut weekly = None;
    for &row in rows {
        if row.provider != provider.quota_provider()
            || row.provenance != Provenance::Reported
            || row.observed_at_unix > now
            || !row
                .remaining_percent
                .is_some_and(|v| (0.0..=100.0).contains(&v))
        {
            return Err(RefreshError::Malformed);
        }
        let target = match row.window {
            Window::Session => &mut session,
            Window::Weekly => &mut weekly,
            _ => return Err(RefreshError::Malformed),
        };
        if target.replace(row).is_some() {
            return Err(RefreshError::Malformed);
        }
    }
    if session.is_none() && weekly.is_none() {
        return Err(RefreshError::Unavailable);
    }
    Ok((session, weekly))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn quota(provider: CliProvider, window: Window, percent: f64) -> Quota {
        Quota {
            provider: provider.quota_provider(),
            window,
            remaining_percent: Some(percent),
            observed_at_unix: 100,
            resets_at_unix: Some(150),
            provenance: Provenance::Reported,
        }
    }

    fn start(
        state: &mut UsageRefresh,
        provider: CliProvider,
        trigger: RefreshTrigger,
    ) -> RefreshTicket {
        let StartRefresh::Read(ticket) = state.start(provider, trigger) else {
            panic!("expected new read")
        };
        ticket
    }

    #[test]
    fn manual_and_timer_share_a_single_read_per_provider() {
        let (a, b) = (CliProvider::Codex, CliProvider::Claude);
        let mut state = UsageRefresh::default();
        state.replace_connection(a, Connection::Ready);
        state.replace_connection(b, Connection::Ready);
        let timer = start(&mut state, a, RefreshTrigger::Timer);
        assert_eq!(
            state.start(a, RefreshTrigger::Manual),
            StartRefresh::InProgress
        );
        assert_eq!(start(&mut state, b, RefreshTrigger::Manual).provider(), b);
        assert!(state.finish(timer, Ok(&[quota(a, Window::Session, 0.0)]), 100));
        assert_eq!(
            state.display(a, Window::Session, 100, 300).reading,
            Reading::Known(0.0)
        );
        assert_eq!(
            state.display(a, Window::Session, 150, 300).reading,
            Reading::Stale
        );
        assert_eq!(
            state.display(a, Window::Weekly, 100, 300).reading,
            Reading::Unknown
        );
    }

    #[test]
    fn a_partial_or_failed_read_makes_unverified_windows_stale() {
        let p = CliProvider::Claude;
        let mut state = UsageRefresh::default();
        state.replace_connection(p, Connection::Ready);
        let both = start(&mut state, p, RefreshTrigger::Manual);
        let rows = [
            quota(p, Window::Session, 65.0),
            quota(p, Window::Weekly, 37.0),
        ];
        assert!(state.finish(both, Ok(&rows), 100));
        let part = start(&mut state, p, RefreshTrigger::Timer);
        assert!(state.finish(part, Ok(&rows[..1]), 110));
        assert_eq!(
            state.display(p, Window::Weekly, 110, 300).reading,
            Reading::Stale
        );
        let fail = start(&mut state, p, RefreshTrigger::Manual);
        assert!(state.finish(fail, Err(RefreshError::TimedOut), 120));
        let display = state.display(p, Window::Session, 120, 300);
        assert_eq!(display.reading, Reading::Stale);
        assert_eq!(display.last_reported.unwrap().observed_at_unix, 100);
        assert_eq!(state.error(p), Some(RefreshError::TimedOut));
    }

    #[test]
    fn account_changes_drop_pending_replies_and_cached_data() {
        let p = CliProvider::Codex;
        let mut state = UsageRefresh::default();
        state.replace_connection(p, Connection::Ready);
        let old = start(&mut state, p, RefreshTrigger::Manual);
        state.replace_connection(p, Connection::Ready);
        let new = start(&mut state, p, RefreshTrigger::Manual);
        assert!(!state.finish(old, Ok(&[quota(p, Window::Session, 42.0)]), 100));
        assert_eq!(
            state.display(p, Window::Session, 100, 300).reading,
            Reading::Unknown
        );
        assert!(state.finish(new, Err(RefreshError::SignInRequired), 100));
        assert_eq!(
            state.start(p, RefreshTrigger::Manual),
            StartRefresh::NotReady(Connection::SignedOut)
        );
    }

    #[test]
    fn mislabeled_duplicate_and_invalid_quotas_are_rejected() {
        let p = CliProvider::Codex;
        let mut state = UsageRefresh::default();
        state.replace_connection(p, Connection::Ready);
        let q = quota(p, Window::Session, 42.0);
        for rows in [
            vec![q, q],
            vec![quota(p, Window::Session, f64::NAN)],
            vec![quota(CliProvider::Claude, Window::Session, 42.0)],
        ] {
            let ticket = start(&mut state, p, RefreshTrigger::Timer);
            assert!(state.finish(ticket, Ok(&rows), 100));
            assert_eq!(state.error(p), Some(RefreshError::Malformed));
            assert_eq!(
                state.display(p, Window::Session, 100, 300).reading,
                Reading::Unknown
            );
        }
    }
}
