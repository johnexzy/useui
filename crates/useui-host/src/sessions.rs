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
    io::{Read, Write},
    os::unix::fs::{OpenOptionsExt, PermissionsExt},
    path::{Path, PathBuf},
    sync::atomic::{AtomicU64, Ordering},
};

pub const MAX_SLOTS: usize = 6;
static NEXT_LEASE_GENERATION: AtomicU64 = AtomicU64::new(1);

pub fn next_generation() -> u64 {
    NEXT_LEASE_GENERATION.fetch_add(1, Ordering::Relaxed)
}

fn is_zero(v: &u64) -> bool {
    *v == 0
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct SessionRecord {
    pid: u32,
    session_id: String,
    slot: usize,
    label: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    telemetry_sock: Option<String>,
    #[serde(default, skip_serializing_if = "is_zero")]
    generation: u64,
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
    generation: u64,
}

impl SessionLease {
    pub fn acquire(custom_label: Option<String>, telemetry_sock: Option<PathBuf>) -> Self {
        let dir = default_cache_dir();
        Self::acquire_in(dir, std::process::id(), custom_label, telemetry_sock)
    }

    pub fn acquire_in(
        registry_dir: PathBuf,
        pid: u32,
        custom_label: Option<String>,
        telemetry_sock: Option<PathBuf>,
    ) -> Self {
        Self::acquire_with_generation_in(
            registry_dir,
            pid,
            custom_label,
            telemetry_sock,
            next_generation(),
        )
    }

    pub fn acquire_with_generation_in(
        registry_dir: PathBuf,
        pid: u32,
        custom_label: Option<String>,
        telemetry_sock: Option<PathBuf>,
        generation: u64,
    ) -> Self {
        let session_id = format!("sess-{pid}");
        let sock_str = telemetry_sock.map(|p| p.to_string_lossy().into_owned());
        let slot = allocate_slot(
            &registry_dir,
            pid,
            &session_id,
            custom_label.as_deref(),
            sock_str,
            generation,
        )
        .unwrap_or_default();
        let identity = SessionIdentity::for_slot(session_id, slot, custom_label);
        Self {
            identity,
            registry_dir,
            pid,
            generation,
        }
    }

    pub fn identity(&self) -> &SessionIdentity {
        &self.identity
    }

    pub fn generation(&self) -> u64 {
        self.generation
    }
}

impl Drop for SessionLease {
    fn drop(&mut self) {
        let _ = release_slot(
            &self.registry_dir,
            self.pid,
            &self.identity.id,
            self.generation,
        );
    }
}

pub fn default_cache_dir() -> PathBuf {
    if let Some(custom) = std::env::var_os("USEUI_CACHE_DIR").filter(|v| !v.is_empty()) {
        return PathBuf::from(custom);
    }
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
    telemetry_sock: Option<String>,
    generation: u64,
) -> std::io::Result<usize> {
    fs::create_dir_all(dir)?;
    let _ = fs::set_permissions(dir, fs::Permissions::from_mode(0o700));

    let lock_file = open_locked(&dir.join("sessions.lock"))?;
    let data_path = dir.join("sessions.json");
    let mut records = read_records(&data_path);
    records.retain(|r| r.pid != pid && process_alive(r.pid));

    let slot = (0..)
        .find(|candidate| !records.iter().any(|r| r.slot == *candidate))
        .unwrap_or(0);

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
        telemetry_sock,
        generation,
    });
    write_records(&data_path, &records)?;
    drop(lock_file);
    Ok(slot)
}

fn release_slot(dir: &Path, pid: u32, session_id: &str, generation: u64) -> std::io::Result<()> {
    let lock_path = dir.join("sessions.lock");
    if !lock_path.exists() {
        return Ok(());
    }
    let lock_file = open_locked(&lock_path)?;
    let data_path = dir.join("sessions.json");
    let mut records = read_records(&data_path);
    records.retain(|r| {
        !(r.pid == pid && r.session_id == session_id && r.generation == generation)
            && process_alive(r.pid)
    });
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
        .mode(0o600)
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
    static TMP_SEQ: AtomicU64 = AtomicU64::new(1);
    let bytes = serde_json::to_vec(records).map_err(std::io::Error::other)?;
    let seq = TMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let tmp_name = format!("sessions.json.tmp.{}.{seq}", std::process::id());
    let tmp_path = path.with_file_name(tmp_name);
    let write_res = (|| -> std::io::Result<()> {
        let mut file = OpenOptions::new()
            .create_new(true)
            .write(true)
            .mode(0o600)
            .open(&tmp_path)?;
        file.write_all(&bytes)?;
        file.flush()?;
        Ok(())
    })();
    if let Err(err) = write_res {
        let _ = fs::remove_file(&tmp_path);
        return Err(err);
    }
    if let Err(err) = fs::rename(&tmp_path, path) {
        let _ = fs::remove_file(&tmp_path);
        return Err(err);
    }
    Ok(())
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
        let lease_a = SessionLease::acquire_in(dir.clone(), pid, Some("Agent A".into()), None);
        assert_eq!(lease_a.identity().slot, 0);
        assert_eq!(lease_a.identity().chrome_color, "cyan");

        // Re-acquiring with the same PID replaces its slot cleanly.
        // Using PID 1 (launchd, always alive on macOS) simulates a second concurrent process!
        let lease_b = SessionLease::acquire_in(dir.clone(), 1, Some("Agent B".into()), None);
        assert_eq!(lease_b.identity().slot, 1);
        assert_eq!(lease_b.identity().chrome_color, "blue");

        drop(lease_a);

        // Next process reclaims freed slot 0 cleanly.
        let lease_c = SessionLease::acquire_in(dir.clone(), pid, None, None);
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
            telemetry_sock: None,
            generation: 0,
        }];
        write_records(&dir.join("sessions.json"), &stale).unwrap();

        let lease = SessionLease::acquire_in(dir.clone(), std::process::id(), None, None);
        assert_eq!(lease.identity().slot, 0);
        drop(lease);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn allocates_unique_slots_beyond_palette_size() {
        let dir =
            std::env::temp_dir().join(format!("useui-sessions-overflow-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        // Seed 6 occupied slots (0..5) using PID 1 so process_alive() treats them as live.
        let seeded: Vec<SessionRecord> = (0..MAX_SLOTS)
            .map(|slot| SessionRecord {
                pid: 1,
                session_id: format!("sess-seed-{slot}"),
                slot,
                label: format!("Seed {slot}"),
                telemetry_sock: None,
                generation: 0,
            })
            .collect();
        write_records(&dir.join("sessions.json"), &seeded).unwrap();

        let lease = SessionLease::acquire_in(dir.clone(), std::process::id(), None, None);
        assert_eq!(lease.identity().slot, MAX_SLOTS);
        assert_eq!(lease.identity().label, format!("UseUI · {}", MAX_SLOTS + 1));
        assert_eq!(lease.identity().chrome_color, "cyan");
        drop(lease);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn stale_lease_drop_does_not_remove_newer_generation_record() {
        let dir = std::env::temp_dir().join(format!("useui-sessions-gen-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        let pid = std::process::id();

        let lease_old = SessionLease::acquire_with_generation_in(
            dir.clone(),
            pid,
            None,
            Some(dir.join("telemetry-old.sock")),
            10,
        );
        let lease_new = SessionLease::acquire_with_generation_in(
            dir.clone(),
            pid,
            None,
            Some(dir.join("telemetry-new.sock")),
            11,
        );

        // Dropping the superseded generation must leave the newer record intact.
        drop(lease_old);
        let records = read_records(&dir.join("sessions.json"));
        assert_eq!(records.len(), 1);
        assert_eq!(records[0].generation, 11);
        assert_eq!(
            records[0].telemetry_sock.as_deref(),
            Some(dir.join("telemetry-new.sock").to_string_lossy().as_ref())
        );

        // Verify atomic write left no temp files and preserved 0600 permissions.
        let mode = fs::metadata(dir.join("sessions.json"))
            .unwrap()
            .permissions()
            .mode()
            & 0o777;
        assert_eq!(mode, 0o600);
        let leftover_tmps: Vec<_> = fs::read_dir(&dir)
            .unwrap()
            .filter_map(|e| e.ok())
            .filter(|e| e.file_name().to_string_lossy().contains(".tmp."))
            .collect();
        assert!(leftover_tmps.is_empty());

        drop(lease_new);
        let records_after = read_records(&dir.join("sessions.json"));
        assert!(records_after.is_empty());
        let _ = fs::remove_dir_all(&dir);
    }
}
