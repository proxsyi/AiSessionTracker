//! Codex's rate-limit accountId identifies a workspace; a verified user email
//! distinguishes independently signed-in seats. No raw email enters scope keys.
use sha2::{Digest, Sha256};

pub const PREFIX: &str = "codex-seat-v1:";
pub fn email_hash(email: &str) -> Option<String> {
    let normalized = email.trim().to_lowercase();
    if normalized.is_empty() || normalized.len() > 320 || normalized.chars().any(char::is_control) {
        return None;
    }
    Some(format!("{:x}", Sha256::digest(normalized.as_bytes())))
}
pub fn valid_hash(hash: &str) -> bool {
    hash.len() == 64
        && hash
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}
pub fn parts(binding: &str) -> Option<(&str, Option<&str>)> {
    let value = binding.trim();
    if value.is_empty() || value.len() > 1024 || value.chars().any(char::is_control) {
        return None;
    }
    if let Some(rest) = value.strip_prefix(PREFIX) {
        let (workspace, hash) = rest.rsplit_once(':')?;
        if workspace.is_empty() || !valid_hash(hash) {
            return None;
        }
        Some((workspace, Some(hash)))
    } else {
        Some((value, None))
    }
}
pub fn binding(workspace: &str, hash: &str) -> Option<String> {
    if parts(workspace)?.1.is_some() || !valid_hash(hash) {
        return None;
    }
    let scope = format!("{PREFIX}{}:{hash}", workspace.trim());
    parts(&scope)?;
    Some(scope)
}
