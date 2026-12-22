//! Disk-backed reservations shared by provider adapters. A reservation is
//! consumed before a model request, never after: a crash or ambiguous delivery
//! must not replay the same scheduled ping or create a second conversation.
use crate::cli_ping::LocalSessionId;
use sha2::{Digest, Sha256};
use std::{
    fs::{File, OpenOptions},
    io::{self, Read, Write},
    os::unix::fs::{OpenOptionsExt, PermissionsExt},
    path::{Path, PathBuf},
};

#[derive(Debug, Clone, Copy)]
pub enum PingProvider {
    Codex,
    Claude,
}

#[derive(Debug)]
pub enum PingReservation {
    Begin,
    Resume(LocalSessionId),
    AlreadyAttempted,
    NeedsSessionRecovery,
}

pub struct PingLedger(PathBuf);

impl PingLedger {
    /// The app passes its private storage folder. Do not accept a symlink or a
    /// directory that is writable by unrelated users.
    pub fn open(directory: &Path) -> io::Result<Self> {
        directory.symlink_metadata().and_then(|m| {
            if m.file_type().is_dir() && m.permissions().mode() & 0o077 == 0 {
                Ok(Self(directory.to_owned()))
            } else {
                Err(io::ErrorKind::PermissionDenied.into())
            }
        })
    }

    /// A scope is a local opaque UUID allocated by the app for a verified
    /// provider account, not a login, token, provider ID, or filesystem path.
    fn prefix(provider: PingProvider, account_scope: &LocalSessionId) -> String {
        let provider = match provider {
            PingProvider::Codex => "codex",
            PingProvider::Claude => "claude",
        };
        format!("{provider}-{}", account_scope.as_str())
    }

    // Legacy clients retain their existing account-only chat. The preview opts
    // into model-specific chats; old receipts cannot establish which model ran.
    fn conversation_prefix(account_prefix: &str, model: Option<&str>) -> String {
        match model {
            Some(model) => format!(
                "{account_prefix}-model-{:x}",
                Sha256::digest(model.as_bytes())
            ),
            None => account_prefix.to_owned(),
        }
    }

    pub fn reserve(
        &self,
        provider: PingProvider,
        account_scope: &LocalSessionId,
        scheduled_at: i64,
        model: Option<&str>,
    ) -> io::Result<PingReservation> {
        if scheduled_at <= 0 {
            return Err(io::ErrorKind::InvalidInput.into());
        }
        let prefix = Self::prefix(provider, account_scope);
        let slot = self.0.join(format!("{prefix}-slot-{scheduled_at}"));
        if !self.create_durable(&slot, b"reserved\n")? {
            return Ok(PingReservation::AlreadyAttempted);
        }

        let prefix = Self::conversation_prefix(&prefix, model);
        if let Some(session) = self.load_session(&prefix)? {
            return Ok(PingReservation::Resume(session));
        }
        let first = self.0.join(format!("{prefix}-started"));
        if self.create_durable(&first, b"initial conversation reserved\n")? {
            return Ok(PingReservation::Begin);
        }
        // A concurrent caller might have just finished creating the session.
        Ok(match self.load_session(&prefix)? {
            Some(id) => PingReservation::Resume(id),
            None => PingReservation::NeedsSessionRecovery,
        })
    }

    pub fn bind_first_session(
        &self,
        provider: PingProvider,
        account_scope: &LocalSessionId,
        session: &LocalSessionId,
        model: Option<&str>,
    ) -> io::Result<()> {
        let prefix = Self::conversation_prefix(&Self::prefix(provider, account_scope), model);
        if !self.0.join(format!("{prefix}-started")).is_file() {
            return Err(io::ErrorKind::InvalidInput.into());
        }
        let path = self.0.join(format!("{prefix}-session"));
        if self.create_durable(&path, session.as_str().as_bytes())? {
            return Ok(());
        }
        if self.load_session(&prefix)?.as_ref() == Some(session) {
            return Ok(());
        }
        Err(io::ErrorKind::AlreadyExists.into())
    }

    fn load_session(&self, prefix: &str) -> io::Result<Option<LocalSessionId>> {
        let path = self.0.join(format!("{prefix}-session"));
        match path.symlink_metadata() {
            Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(None),
            Err(e) => return Err(e),
            Ok(m) if !m.file_type().is_file() => return Err(io::ErrorKind::InvalidData.into()),
            Ok(_) => {}
        }
        let mut text = String::new();
        File::open(path)?.take(37).read_to_string(&mut text)?;
        LocalSessionId::parse(&text)
            .map(Some)
            .ok_or_else(|| io::ErrorKind::InvalidData.into())
    }

    fn create_durable(&self, path: &Path, bytes: &[u8]) -> io::Result<bool> {
        match OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(path)
        {
            Ok(mut file) => {
                file.write_all(bytes)?;
                file.sync_all()?;
                File::open(&self.0)?.sync_all()?;
                Ok(true)
            }
            Err(e) if e.kind() == io::ErrorKind::AlreadyExists => Ok(false),
            Err(e) => Err(e),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    fn id(tail: u32) -> LocalSessionId {
        LocalSessionId::parse(&format!("7b6e8e23-b5a8-4d86-9cc0-{tail:012}")).unwrap()
    }

    #[test]
    fn restart_cannot_repeat_slot_or_fork_dedicated_chat() {
        let directory =
            std::env::temp_dir().join(format!("tracker-ledger-test-{}", std::process::id()));
        let mut builder = fs::DirBuilder::new();
        use std::os::unix::fs::DirBuilderExt;
        builder.mode(0o700).create(&directory).unwrap();
        struct Cleanup(PathBuf);
        impl Drop for Cleanup {
            fn drop(&mut self) {
                let _ = fs::remove_dir_all(&self.0);
            }
        }
        let _cleanup = Cleanup(directory.clone());
        let ledger = PingLedger::open(&directory).unwrap();
        let scope = id(1);
        assert!(matches!(
            ledger
                .reserve(PingProvider::Codex, &scope, 1, Some("model-a"))
                .unwrap(),
            PingReservation::Begin
        ));
        let ledger = PingLedger::open(&directory).unwrap();
        assert!(matches!(
            ledger
                .reserve(PingProvider::Codex, &scope, 1, Some("model-b"))
                .unwrap(),
            PingReservation::AlreadyAttempted
        ));
        assert!(matches!(
            ledger
                .reserve(PingProvider::Codex, &scope, 2, Some("model-a"))
                .unwrap(),
            PingReservation::NeedsSessionRecovery
        ));
        assert!(matches!(
            ledger
                .reserve(PingProvider::Claude, &scope, 1, Some("model-a"))
                .unwrap(),
            PingReservation::Begin
        ));
        assert!(matches!(
            ledger
                .reserve(PingProvider::Codex, &id(2), 1, Some("model-a"))
                .unwrap(),
            PingReservation::Begin
        ));
        assert!(matches!(
            ledger
                .reserve(PingProvider::Codex, &scope, 4, Some("model-b"))
                .unwrap(),
            PingReservation::Begin
        ));
        ledger
            .bind_first_session(PingProvider::Codex, &scope, &id(5), Some("model-b"))
            .unwrap();
        let session = id(3);
        ledger
            .bind_first_session(PingProvider::Codex, &scope, &session, Some("model-a"))
            .unwrap();
        assert!(
            ledger
                .bind_first_session(PingProvider::Codex, &scope, &id(4), Some("model-a"))
                .is_err()
        );
        assert!(
            matches!(ledger.reserve(PingProvider::Codex, &scope, 3, Some("model-a")).unwrap(), PingReservation::Resume(x) if x == session)
        );
        assert!(
            matches!(ledger.reserve(PingProvider::Codex, &scope, 5, Some("model-b")).unwrap(), PingReservation::Resume(x) if x == id(5))
        );
    }
}
