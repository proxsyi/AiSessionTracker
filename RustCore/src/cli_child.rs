//! Bounded I/O for short-lived, host-owned CLI helpers.

use std::{
    io::{Read, Write},
    path::Path,
    process::{Child, Command, Stdio},
    thread,
    time::{Duration, Instant, SystemTime, UNIX_EPOCH},
};

const MAX_INPUT_BYTES: usize = 4096;
const MAX_OUTPUT_BYTES: usize = 262_144;

struct ChildGuard(Child);

impl Drop for ChildGuard {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

pub fn epoch_seconds() -> Option<i64> {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .ok()?
        .as_secs()
        .try_into()
        .ok()
}

/// Start with only fixed executable lookup paths. The caller explicitly
/// adds any provider-specific home or isolated profile.
pub fn restricted_command(executable: &Path) -> Command {
    let mut command = Command::new(executable);
    command
        .env_clear()
        .env("PATH", "/usr/bin:/bin:/opt/homebrew/bin");
    command
}

/// Collect bounded stdout, discard stderr and never wait indefinitely.
/// Even a child that holds its stdin open without reading is timed out.
pub fn run_bounded(
    mut command: Command,
    input: Option<&[u8]>,
    timeout: Duration,
    max_output: usize,
) -> Option<(bool, Vec<u8>)> {
    if input.is_some_and(|bytes| bytes.len() > MAX_INPUT_BYTES)
        || !(1..=MAX_OUTPUT_BYTES).contains(&max_output)
    {
        return None;
    }
    let deadline = Instant::now().checked_add(timeout)?;
    let mut child = ChildGuard(
        command
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .stdin(if input.is_some() {
                Stdio::piped()
            } else {
                Stdio::null()
            })
            .spawn()
            .ok()?,
    );
    let mut stream = child.0.stdout.take()?.take((max_output + 1) as u64);
    let (writes, reads) = std::sync::mpsc::sync_channel(1);
    thread::spawn(move || {
        let mut bytes = Vec::new();
        let output = stream.read_to_end(&mut bytes).ok().map(|_| bytes);
        let _ = writes.send(output);
    });

    let stdin_receipt = if let Some(input) = input {
        let mut stream = child.0.stdin.take()?;
        let bytes = input.to_vec();
        let (done, receipt) = std::sync::mpsc::sync_channel(1);
        thread::spawn(move || {
            let result = stream.write_all(&bytes);
            drop(stream);
            let _ = done.send(result);
        });
        Some(receipt)
    } else {
        None
    };

    let bytes = reads
        .recv_timeout(deadline.saturating_duration_since(Instant::now()))
        .ok()??;
    if bytes.len() > max_output {
        return None;
    }
    if let Some(receipt) = stdin_receipt {
        receipt
            .recv_timeout(deadline.saturating_duration_since(Instant::now()))
            .ok()?
            .ok()?;
    }
    loop {
        if let Some(status) = child.0.try_wait().ok()? {
            return Some((status.success(), bytes));
        }
        let remaining = deadline.saturating_duration_since(Instant::now());
        if remaining.is_zero() {
            return None;
        }
        thread::sleep(remaining.min(Duration::from_millis(10)));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn forwards_stdin_closes_pipe_and_collects_stdout() {
        let command = restricted_command(Path::new("/bin/cat"));
        assert_eq!(
            run_bounded(command, Some(b"fixture"), Duration::from_secs(1), 20),
            Some((true, b"fixture".to_vec()))
        );
    }

    #[test]
    fn rejects_oversize_input_or_output_and_expires_a_stuck_child() {
        let command = restricted_command(Path::new("/bin/cat"));
        assert!(run_bounded(command, Some(&[0; 4097]), Duration::from_secs(1), 20).is_none());
        let command = restricted_command(Path::new("/bin/cat"));
        assert!(run_bounded(command, Some(b"too large"), Duration::from_secs(1), 3).is_none());
        let mut command = restricted_command(Path::new("/bin/sleep"));
        command.arg("10");
        assert!(run_bounded(command, None, Duration::from_millis(50), 20).is_none());
    }
}
