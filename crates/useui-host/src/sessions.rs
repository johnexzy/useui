//! Multi-agent session slot coordination across concurrent `useui` host processes.
//!
//! Uses a user-private advisory POSIX `flock` over `~/Library/Caches/com.johnoba.useui/sessions.lock`
//! to assign each concurrent agent a unique visual slot (`0..5` -> distinct accent color, Chrome
//! tab-group color, dedicated Chrome window, and non-overlapping Live View screen tile).
//! Dead PIDs are pruned via `kill(pid, 0)` on every acquisition, and `SessionLease::drop`
//! releases the slot cleanly on normal shutdown.

use serde::{Deserialize, Serialize};
use std::{
    fs::{self, File, OpenOptions},
    io::{Read, Seek, SeekFrom, Write},
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
};

pub const MAX_SLOTS: usize = 6;

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct SessionRecord {
    pid: u32,
    session_id: String,
    slot: usize,
    label: String,
}

#[derive(Debug, Clone)]
pub struct SessionIdentity {
    pub id: String,
    pub slot: usize,
    pub label: String,
    pub chrome_color: &'static str,
    pub accent_hex: &'static str,
}

impl SessionIdentity {
    pub fn for_slot(id: String, slot: usize, custom_label: Option<String>) -> Self {
        let palette = slot_palette(slot);
        let label = custom_label
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| {
                if slot == 0 {
                    "UseUI".to_string()
                } else {
                    format!("UseUI · {}", slot + 1)
                }
            });
        Self {
            id,
            slot,
            label,
            chrome_color: palette.chrome_color,
            accent_hex: palette.accent_hex,
        }
    }
}

pub struct SlotPalette {
    pub chrome_color: &'static str,
    pub accent_hex: &'static str,
}

pub fn slot_palette(slot: usize) -> SlotPalette {
    match slot % MAX_SLOTS {
        0 => SlotPalette {
            chrome_color: "cyan",
            accent_hex: "#66E9BC",
        },
        1 => SlotPalette {
            chrome_color: "blue",
            accent_hex: "#5CC8FF",
        },
        2 => SlotPalette {
            chrome_color: "purple",
            accent_hex: "#A78BFA",
        },
        3 => SlotPalette {
            chrome_color: "orange",
            accent_hex: "#FF9666",
        },
        4 => SlotPalette {
            chrome_color: "yellow",
            accent_hex: "#F6C85F",
        },
        _ => SlotPalette {
            chrome_color: "pink",
            accent_hex: "#F472B6",
        },
    }
}

pub struct SessionLease {
    identity: SessionIdentity,
    registry_dir: PathBuf,
    pid: u32,
}

impl SessionLease {
    pub fn acquire(custom_label: Option<String>) -> Self {
        let dir = default_registry_dir();
        Self::acquire_in(dir, std::process::id(), custom_label)
    }

    pub fn acquire_in(registry_dir: PathBuf, pid: u32, custom_label: Option<String>) -> Self {
        let session_id = format!("sess-{pid}");
        let slot = match allocate_slot(&registry_dir, pid, &session_id, custom_label.as_deref()) {
            Ok(slot) => slot,
            Err(_) => 0,
        };
        let identity = SessionIdentity::for_slot(session_id, slot, custom_label);
        Self {
            identity,
            registry_dir,
            pid,
        }
    }

    pub fn identity(&self) -> &SessionIdentity {
        &self.identity
    }
}

impl Drop for SessionLease {
    fn drop(&mut self) {
        let _ = release_slot(&self.registry_dir, self.pid, &self.identity.id);
    }
}

fn default_registry_dir() -> PathBuf {
    let home = std::env::var_os("HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("/tmp"));
    home.join("Library")
        .join("Caches")
        .join("com.johnoba.useui")
}

fn allocate_slot(
    dir: &Path,
    pid: u32,
    session_id: &str,
    custom_label: Option<&str>,
) -> std::io::Result<usize> {
    fs::create_dir_all(dir)?;
    let _ = fs::set_permissions(dir, fs::Permissions::from_mode(0o700));

    let lock_file = open_locked(&dir.join("sessions.lock"))?;
    let data_path = dir.join("sessions.json");
    let mut records = read_records(&data_path);
    records.retain(|r| r.pid != pid && process_alive(r.pid));

    let slot = (0..MAX_SLOTS)
        .find(|candidate| !records.iter().any(|r| r.slot == *candidate))
        .unwrap_or(records.len() % MAX_SLOTS);

    let label = custom_label
        .filter(|s| !s.trim().is_empty())
        .map(str::to_owned)
        .unwrap_or_else(|| {
            if slot == 0 {
                "UseUI".to_string()
            } else {
                format!("UseUI · {}", slot + 1)
            }
        });
    records.push(SessionRecord {
        pid,
        session_id: session_id.to_string(),
        slot,
        label,
    });
    write_records(&data_path, &records)?;
    drop(lock_file);
    Ok(slot)
}

fn release_slot(dir: &Path, pid: u32, session_id: &str) -> std::io::Result<()> {
    let lock_path = dir.join("sessions.lock");
    if !lock_path.exists() {
        return Ok(());
    }
    let lock_file = open_locked(&lock_path)?;
    let data_path = dir.join("sessions.json");
    let mut records = read_records(&data_path);
    records.retain(|r| !(r.pid == pid && r.session_id == session_id) && process_alive(r.pid));
    write_records(&data_path, &records)?;
    drop(lock_file);
    Ok(())
}

fn open_locked(path: &Path) -> std::io::Result<File> {
    let file = OpenOptions::new()
        .create(true)
        .read(true)
        .write(true)
        .truncate(false)
        .open(path)?;
    let _ = fs::set_permissions(path, fs::Permissions::from_mode(0o600));
    use std::os::unix::io::AsRawFd;
    unsafe extern "C" {
        fn flock(fd: i32, operation: i32) -> i32;
    }
    const LOCK_EX: i32 = 2;
    if unsafe { flock(file.as_raw_fd(), LOCK_EX) } != 0 {
        return Err(std::io::Error::last_os_error());
    }
    Ok(file)
}

fn process_alive(pid: u32) -> bool {
    if pid == 0 {
        return false;
    }
    unsafe extern "C" {
        fn kill(pid: i32, sig: i32) -> i32;
    }
    let rc = unsafe { kill(pid as i32, 0) };
    if rc == 0 {
        return true;
    }
    // EPERM (1) means the process exists under another UID; ESRCH (3) means exited.
    std::io::Error::last_os_error().raw_os_error() == Some(1)
}

fn read_records(path: &Path) -> Vec<SessionRecord> {
    let Ok(mut file) = File::open(path) else {
        return Vec::new();
    };
    let mut text = String::new();
    if file.read_to_string(&mut text).is_err() {
        return Vec::new();
    }
    serde_json::from_str(&text).unwrap_or_default()
}

fn write_records(path: &Path, records: &[SessionRecord]) -> std::io::Result<()> {
    let mut file = OpenOptions::new()
        .create(true)
        .write(true)
        .truncate(true)
        .open(path)?;
    let _ = fs::set_permissions(path, fs::Permissions::from_mode(0o600));
    file.seek(SeekFrom::Start(0))?;
    let bytes = serde_json::to_vec(records).map_err(std::io::Error::other)?;
    file.write_all(&bytes)?;
    file.flush()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn allocates_distinct_slots_and_reuses_released_slots() {
        let dir = std::env::temp_dir().join(format!("useui-sessions-test-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        let pid = std::process::id();

        // Simulate an already-live session occupying slot 0 under our own live PID?
        // Use a live parent PID + current PID so process_alive() is genuinely true for both.
        let lease_a = SessionLease::acquire_in(dir.clone(), pid, Some("Agent A".into()));
        assert_eq!(lease_a.identity().slot, 0);
        assert_eq!(lease_a.identity().chrome_color, "cyan");

        // Re-acquiring with the same PID replaces its slot cleanly.
        // Using PID 1 (launchd, always alive on macOS) simulates a second concurrent process!
        let lease_b = SessionLease::acquire_in(dir.clone(), 1, Some("Agent B".into()));
        assert_eq!(lease_b.identity().slot, 1);
        assert_eq!(lease_b.identity().chrome_color, "blue");

        drop(lease_a);

        // Next process reclaims freed slot 0 cleanly.
        let lease_c = SessionLease::acquire_in(dir.clone(), pid, None);
        assert_eq!(lease_c.identity().slot, 0);
        assert_eq!(lease_c.identity().label, "UseUI");

        drop(lease_b);
        drop(lease_c);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn prunes_dead_pids_automatically() {
        let dir = std::env::temp_dir().join(format!("useui-sessions-prune-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        let stale = vec![SessionRecord {
            pid: 999_999,
            session_id: "sess-999999".into(),
            slot: 0,
            label: "Stale".into(),
        }];
        write_records(&dir.join("sessions.json"), &stale).unwrap();

        let lease = SessionLease::acquire_in(dir.clone(), std::process::id(), None);
        assert_eq!(lease.identity().slot, 0);
        drop(lease);
        let _ = fs::remove_dir_all(&dir);
    }
}
