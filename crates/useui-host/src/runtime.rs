//! Lazy native runtime lifecycle, session-lease ownership, and idle hibernation.
//!
//! Idle MCP connections (which only run `initialize` / `tools/list`) keep zero
//! `useui-runtime` processes and hold zero `SessionLease` slots. On the first
//! tool call that needs native execution or visual telemetry, `RuntimeManager`
//! acquires a `SessionLease` and spawns `useui-runtime` exactly once across
//! concurrent callers.
//!
//! Safety invariant: an unexpected helper crash (`helper_exit.is_some()` or
//! transport failure) transitions the runtime to `Dead` and is NEVER
//! automatically restarted. Only clean idle hibernation (healthy helper, zero
//! in-flight calls, past idle timeout) returns the manager to `Idle`.

use crate::{
    sessions::{SessionIdentity, SessionLease, default_cache_dir, next_generation},
    telemetry::{TelemetryClient, telemetry_socket_path_for_generation},
};
use serde_json::json;
use std::{
    path::PathBuf,
    sync::{
        Arc, Mutex, OnceLock,
        atomic::{AtomicBool, AtomicU64, AtomicUsize, Ordering},
    },
    time::{Duration, Instant},
};
use tokio::{
    sync::{Mutex as AsyncMutex, Notify},
    task::JoinHandle,
};
use tokio_util::sync::CancellationToken;
use useui_client::{Client, ClientError, ClientErrorKind, Config};
use useui_protocol::{Authority, ExecutionMode};

pub const DEFAULT_IDLE_TIMEOUT: Duration = Duration::from_secs(300);
pub const DEFAULT_COMPLETED_IDLE_TIMEOUT: Duration = Duration::from_secs(30);

fn monotonic_ms() -> u64 {
    static START: OnceLock<Instant> = OnceLock::new();
    START.get_or_init(Instant::now).elapsed().as_millis() as u64
}

#[derive(Clone)]
pub struct RuntimeLaunchConfig {
    pub helper: PathBuf,
    pub authority: Authority,
    pub visual_enabled: bool,
    pub set_visual_env: bool,
    pub custom_session_label: Option<String>,
    pub idle_timeout: Option<Duration>,
    pub completed_idle_timeout: Option<Duration>,
    pub shutdown_grace: Duration,
    pub registry_dir: Option<PathBuf>,
}

pub struct ActiveRuntime {
    pub client: Arc<Client>,
    pub telemetry: TelemetryClient,
    pub session: SessionIdentity,
    _lease: Option<SessionLease>,
    in_flight: AtomicUsize,
    last_activity_ms: AtomicU64,
    completed: AtomicBool,
    unhealthy: AtomicBool,
    reaper_notify: Arc<Notify>,
}

impl ActiveRuntime {
    fn new(
        client: Arc<Client>,
        telemetry: TelemetryClient,
        session: SessionIdentity,
        lease: Option<SessionLease>,
        reaper_notify: Arc<Notify>,
    ) -> Self {
        Self {
            client,
            telemetry,
            session,
            _lease: lease,
            in_flight: AtomicUsize::new(0),
            last_activity_ms: AtomicU64::new(monotonic_ms()),
            completed: AtomicBool::new(false),
            unhealthy: AtomicBool::new(false),
            reaper_notify,
        }
    }

    pub fn begin_call(self: &Arc<Self>) -> ActiveCallGuard {
        self.in_flight.fetch_add(1, Ordering::SeqCst);
        self.completed.store(false, Ordering::Release);
        self.touch();
        ActiveCallGuard {
            runtime: Arc::clone(self),
        }
    }

    pub fn touch(&self) {
        self.last_activity_ms
            .store(monotonic_ms(), Ordering::Release);
    }

    pub fn mark_completed(&self) {
        self.completed.store(true, Ordering::Release);
        self.touch();
        self.reaper_notify.notify_one();
    }

    pub fn mark_unhealthy(&self) {
        self.unhealthy.store(true, Ordering::Release);
        self.reaper_notify.notify_one();
    }

    pub fn is_healthy(&self) -> bool {
        !self.unhealthy.load(Ordering::Acquire) && self.client.diagnostics().helper_exit.is_none()
    }

    fn in_flight(&self) -> usize {
        self.in_flight.load(Ordering::SeqCst)
    }

    fn is_completed(&self) -> bool {
        self.completed.load(Ordering::Acquire)
    }

    fn idle_elapsed(&self) -> Duration {
        let now = monotonic_ms();
        let last = self.last_activity_ms.load(Ordering::Acquire);
        Duration::from_millis(now.saturating_sub(last))
    }
}

pub struct ActiveCallGuard {
    runtime: Arc<ActiveRuntime>,
}

impl Drop for ActiveCallGuard {
    fn drop(&mut self) {
        self.runtime.touch();
        if self.runtime.in_flight.fetch_sub(1, Ordering::SeqCst) == 1 {
            self.runtime.reaper_notify.notify_one();
        }
    }
}

enum RuntimeMode {
    Lazy(RuntimeLaunchConfig),
    Fixed,
}

enum RuntimeState {
    Idle,
    Active(Arc<ActiveRuntime>),
    /// Helper exited unexpectedly — keep returning its failure and never auto-restart.
    Dead(Arc<ActiveRuntime>),
    Shutdown,
}

pub struct RuntimeManager {
    mode: RuntimeMode,
    execution_mode: ExecutionMode,
    custom_session_label: Option<String>,
    state: AsyncMutex<RuntimeState>,
    headless_lease: Mutex<Option<SessionLease>>,
    disconnected: CancellationToken,
    reaper_notify: Arc<Notify>,
    reaper: Mutex<Option<JoinHandle<()>>>,
}

impl RuntimeManager {
    pub fn new_lazy(config: RuntimeLaunchConfig, disconnected: CancellationToken) -> Arc<Self> {
        let execution_mode = config.authority.mode;
        let custom_session_label = config.custom_session_label.clone();
        let idle_timeout = config.idle_timeout;
        let completed_idle_timeout = config.completed_idle_timeout;
        let manager = Arc::new(Self {
            mode: RuntimeMode::Lazy(config),
            execution_mode,
            custom_session_label,
            state: AsyncMutex::new(RuntimeState::Idle),
            headless_lease: Mutex::new(None),
            disconnected,
            reaper_notify: Arc::new(Notify::new()),
            reaper: Mutex::new(None),
        });
        if idle_timeout.is_some() || completed_idle_timeout.is_some() {
            let handle =
                Self::spawn_reaper(Arc::clone(&manager), idle_timeout, completed_idle_timeout);
            *manager.reaper.lock().expect("reaper mutex") = Some(handle);
        }
        manager
    }

    pub fn from_active(
        client: Arc<Client>,
        telemetry: TelemetryClient,
        session: SessionIdentity,
        disconnected: CancellationToken,
    ) -> Arc<Self> {
        let execution_mode = client.execution_mode();
        let custom_session_label = Some(session.label.clone());
        let reaper_notify = Arc::new(Notify::new());
        let active = Arc::new(ActiveRuntime::new(
            client,
            telemetry,
            session,
            None,
            Arc::clone(&reaper_notify),
        ));
        Arc::new(Self {
            mode: RuntimeMode::Fixed,
            execution_mode,
            custom_session_label,
            state: AsyncMutex::new(RuntimeState::Active(active)),
            headless_lease: Mutex::new(None),
            disconnected,
            reaper_notify,
            reaper: Mutex::new(None),
        })
    }

    pub fn execution_mode(&self) -> ExecutionMode {
        self.execution_mode
    }

    pub fn visual_enabled(&self) -> bool {
        match &self.mode {
            RuntimeMode::Lazy(cfg) => cfg.visual_enabled,
            RuntimeMode::Fixed => true,
        }
    }

    pub fn idle_session_identity(&self) -> SessionIdentity {
        if let Some(lease) = self
            .headless_lease
            .lock()
            .expect("headless lease mutex")
            .as_ref()
        {
            return lease.identity().clone();
        }
        SessionIdentity::for_slot(
            format!("sess-{}", std::process::id()),
            0,
            self.custom_session_label.clone(),
        )
    }

    /// Acquires a lightweight `SessionLease` (without spawning `useui-runtime`) so concurrent
    /// headless hosts running active browser calls still receive distinct Chrome slots and colors.
    pub fn ensure_browser_session_identity(&self) -> SessionIdentity {
        let mut guard = self.headless_lease.lock().expect("headless lease mutex");
        if let Some(lease) = guard.as_ref() {
            return lease.identity().clone();
        }
        let cache_dir = match &self.mode {
            RuntimeMode::Lazy(cfg) => cfg.registry_dir.clone().unwrap_or_else(default_cache_dir),
            RuntimeMode::Fixed => default_cache_dir(),
        };
        let lease = SessionLease::acquire_in(
            cache_dir,
            std::process::id(),
            self.custom_session_label.clone(),
            None,
        );
        let identity = lease.identity().clone();
        *guard = Some(lease);
        identity
    }

    pub async fn current_active(&self) -> Option<Arc<ActiveRuntime>> {
        let state = self.state.lock().await;
        match &*state {
            RuntimeState::Active(rt) | RuntimeState::Dead(rt) => Some(Arc::clone(rt)),
            RuntimeState::Idle | RuntimeState::Shutdown => None,
        }
    }

    pub async fn ensure_active_call(
        &self,
        cancel: CancellationToken,
        budget: Option<Duration>,
    ) -> Result<(Arc<ActiveRuntime>, ActiveCallGuard), ClientError> {
        let started = Instant::now();
        let mut state = match budget {
            Some(limit) => tokio::select! {
                biased;
                _ = self.disconnected.cancelled() => {
                    return Err(ClientError::new(
                        ClientErrorKind::Closed,
                        "native connection closed",
                    ));
                }
                _ = cancel.cancelled() => {
                    return Err(ClientError::new(
                        ClientErrorKind::Cancelled,
                        "native startup cancelled",
                    ));
                }
                _ = tokio::time::sleep(limit) => {
                    return Err(ClientError::new(
                        ClientErrorKind::DeadlineExceeded,
                        "native startup exceeded budget",
                    ));
                }
                guard = self.state.lock() => guard,
            },
            None => tokio::select! {
                biased;
                _ = self.disconnected.cancelled() => {
                    return Err(ClientError::new(
                        ClientErrorKind::Closed,
                        "native connection closed",
                    ));
                }
                _ = cancel.cancelled() => {
                    return Err(ClientError::new(
                        ClientErrorKind::Cancelled,
                        "native startup cancelled",
                    ));
                }
                guard = self.state.lock() => guard,
            },
        };
        match &*state {
            RuntimeState::Shutdown => {
                return Err(ClientError::new(
                    ClientErrorKind::Closed,
                    "native connection closed",
                ));
            }
            RuntimeState::Dead(rt) => {
                let guard = rt.begin_call();
                return Ok((Arc::clone(rt), guard));
            }
            RuntimeState::Active(rt) => {
                if !rt.is_healthy() {
                    let dead = Arc::clone(rt);
                    *state = RuntimeState::Dead(Arc::clone(&dead));
                    let guard = dead.begin_call();
                    return Ok((dead, guard));
                }
                let guard = rt.begin_call();
                return Ok((Arc::clone(rt), guard));
            }
            RuntimeState::Idle => {}
        }

        let RuntimeMode::Lazy(cfg) = &self.mode else {
            return Err(ClientError::new(
                ClientErrorKind::Closed,
                "native connection closed",
            ));
        };

        if self.disconnected.is_cancelled() || cancel.is_cancelled() {
            return Err(ClientError::new(
                ClientErrorKind::Cancelled,
                "native startup cancelled",
            ));
        }

        let remaining_handshake = match budget {
            Some(limit) => {
                let Some(rem) = limit
                    .checked_sub(started.elapsed())
                    .filter(|d| *d >= Duration::from_millis(1))
                else {
                    return Err(ClientError::new(
                        ClientErrorKind::DeadlineExceeded,
                        "native startup exceeded budget",
                    ));
                };
                Some(rem)
            }
            None => None,
        };

        // Release any headless browser lease before allocating the runtime lease so slot
        // ownership transfers cleanly without leaving a duplicate lease behind.
        drop(
            self.headless_lease
                .lock()
                .expect("headless lease mutex")
                .take(),
        );

        let cache_dir = cfg.registry_dir.clone().unwrap_or_else(default_cache_dir);
        let generation = next_generation();
        let sock_path = if cfg.visual_enabled {
            Some(telemetry_socket_path_for_generation(&cache_dir, generation))
        } else {
            None
        };
        let lease = SessionLease::acquire_with_generation_in(
            cache_dir.clone(),
            std::process::id(),
            cfg.custom_session_label.clone(),
            sock_path.clone(),
            generation,
        );
        let session_id = lease.identity().clone();

        let mut client_cfg = Config::new(cfg.helper.clone(), cfg.authority.clone());
        if let Some(rem) = remaining_handshake {
            client_cfg.handshake_budget = client_cfg.handshake_budget.min(rem);
        }
        client_cfg.shutdown_grace = cfg.shutdown_grace;
        client_cfg.env.push((
            "USEUI_HOST_PID".into(),
            std::process::id().to_string().into(),
        ));
        client_cfg
            .env
            .push(("USEUI_SESSION_ID".into(), session_id.id.clone().into()));
        client_cfg.env.push((
            "USEUI_SESSION_SLOT".into(),
            session_id.slot.to_string().into(),
        ));
        client_cfg.env.push((
            "USEUI_SESSION_LABEL".into(),
            session_id.label.clone().into(),
        ));
        if cfg.registry_dir.is_some() {
            client_cfg.env.push((
                "USEUI_CACHE_DIR".into(),
                cache_dir.as_os_str().to_os_string(),
            ));
        }
        if cfg.visual_enabled && cfg.set_visual_env {
            client_cfg
                .env
                .push(("USEUI_VISUAL_FEEDBACK".into(), "1".into()));
        }
        let telemetry = if let Some(sock) = sock_path {
            client_cfg.env.push((
                "USEUI_TELEMETRY_SOCK".into(),
                sock.as_os_str().to_os_string(),
            ));
            TelemetryClient::new(sock)
        } else {
            TelemetryClient::disabled()
        };

        let spawn_cancel = self.disconnected.child_token();
        let forward_cancel = spawn_cancel.clone();
        let forwarder = tokio::spawn(async move {
            cancel.cancelled().await;
            forward_cancel.cancel();
        });
        let spawned = Client::spawn_with_cancellation(client_cfg, spawn_cancel).await;
        forwarder.abort();

        let client = match spawned {
            Ok(client) => Arc::new(client),
            Err(error) => {
                drop(lease);
                return Err(error);
            }
        };

        eprintln!(
            "{}",
            json!({
                "event": "runtime_started",
                "helperPid": client.helper_pid(),
                "epoch": client.epoch(),
                "mode": cfg.authority.mode,
                "sessionSlot": session_id.slot,
                "sessionLabel": session_id.label,
            })
        );

        let active = Arc::new(ActiveRuntime::new(
            client,
            telemetry,
            session_id,
            Some(lease),
            Arc::clone(&self.reaper_notify),
        ));
        let guard = active.begin_call();
        *state = RuntimeState::Active(Arc::clone(&active));
        self.reaper_notify.notify_one();
        Ok((active, guard))
    }

    pub async fn shutdown(&self) {
        self.disconnected.cancel();
        self.reaper_notify.notify_waiters();
        // Acquire `state` BEFORE joining the reaper so any in-progress hibernation finishes
        // shutting down and reaping its helper cleanly rather than being aborted mid-flight.
        let prev = {
            let mut state = self.state.lock().await;
            std::mem::replace(&mut *state, RuntimeState::Shutdown)
        };
        let handle = self.reaper.lock().expect("reaper mutex").take();
        if let Some(handle) = handle {
            let _ = handle.await;
        }
        if let RuntimeState::Active(rt) | RuntimeState::Dead(rt) = prev {
            rt.client.shutdown().await;
            drop(rt);
        }
        drop(
            self.headless_lease
                .lock()
                .expect("headless lease mutex")
                .take(),
        );
    }

    fn spawn_reaper(
        manager: Arc<Self>,
        idle_timeout: Option<Duration>,
        completed_idle_timeout: Option<Duration>,
    ) -> JoinHandle<()> {
        tokio::spawn(async move {
            loop {
                if manager.disconnected.is_cancelled() {
                    break;
                }
                // Arm notification BEFORE reading state so no wake-up between lock release and
                // await can be missed.
                let notified = manager.reaper_notify.notified();
                tokio::pin!(notified);
                notified.as_mut().enable();

                let sleep_for: Option<Duration> = {
                    let mut state = manager.state.lock().await;
                    match &*state {
                        RuntimeState::Shutdown => break,
                        RuntimeState::Idle | RuntimeState::Dead(_) => None,
                        RuntimeState::Active(rt) => {
                            if !rt.is_healthy() {
                                let dead = Arc::clone(rt);
                                *state = RuntimeState::Dead(dead);
                                None
                            } else if rt.in_flight() > 0 {
                                None
                            } else {
                                let (threshold, reason) = if rt.is_completed() {
                                    (
                                        completed_idle_timeout.or(idle_timeout),
                                        "session_completed_idle",
                                    )
                                } else {
                                    (idle_timeout, "idle_timeout")
                                };
                                match threshold {
                                    Some(limit) => {
                                        let elapsed = rt.idle_elapsed();
                                        if elapsed >= limit {
                                            // Keep `state` locked across shutdown + lease drop so
                                            // neither a concurrent wake nor host shutdown can
                                            // overlap with the dying runtime's socket/lease cleanup.
                                            let old =
                                                std::mem::replace(&mut *state, RuntimeState::Idle);
                                            if let RuntimeState::Active(rt) = old {
                                                let pid = rt.client.helper_pid();
                                                rt.client.shutdown().await;
                                                drop(rt);
                                                eprintln!(
                                                    "{}",
                                                    json!({
                                                        "event": "runtime_hibernated",
                                                        "helperPid": pid,
                                                        "reason": reason,
                                                    })
                                                );
                                            }
                                            continue;
                                        }
                                        Some(limit - elapsed)
                                    }
                                    None => None,
                                }
                            }
                        }
                    }
                };

                match sleep_for {
                    Some(delay) => {
                        tokio::select! {
                            biased;
                            _ = manager.disconnected.cancelled() => break,
                            _ = notified => {}
                            _ = tokio::time::sleep(delay) => {}
                        }
                    }
                    None => {
                        tokio::select! {
                            biased;
                            _ = manager.disconnected.cancelled() => break,
                            _ = notified => {}
                        }
                    }
                }
            }
        })
    }
}

pub fn parse_idle_timeouts() -> (Option<Duration>, Option<Duration>) {
    // Sub-second overrides for deterministic tests.
    let ms_idle = std::env::var("USEUI_IDLE_TIMEOUT_MS")
        .ok()
        .and_then(|v| v.trim().parse::<u64>().ok());
    let ms_completed = std::env::var("USEUI_COMPLETED_IDLE_TIMEOUT_MS")
        .ok()
        .and_then(|v| v.trim().parse::<u64>().ok());
    if ms_idle.is_some() || ms_completed.is_some() {
        let idle = match ms_idle {
            Some(0) => None,
            Some(ms) => Some(Duration::from_millis(ms)),
            None => Some(DEFAULT_IDLE_TIMEOUT),
        };
        let completed = match ms_completed {
            Some(0) => None,
            Some(ms) => Some(Duration::from_millis(ms)),
            None => idle.map(|d| d.min(DEFAULT_COMPLETED_IDLE_TIMEOUT)),
        };
        return (idle, completed);
    }
    let idle = match std::env::var("USEUI_IDLE_TIMEOUT_SECS")
        .ok()
        .and_then(|v| v.trim().parse::<u64>().ok())
    {
        Some(0) => None,
        Some(secs) => Some(Duration::from_secs(secs)),
        None => Some(DEFAULT_IDLE_TIMEOUT),
    };
    let completed = match std::env::var("USEUI_COMPLETED_IDLE_TIMEOUT_SECS")
        .ok()
        .and_then(|v| v.trim().parse::<u64>().ok())
    {
        Some(0) => None,
        Some(secs) => Some(Duration::from_secs(secs)),
        None => idle.map(|idle_d| DEFAULT_COMPLETED_IDLE_TIMEOUT.min(idle_d)),
    };
    (idle, completed)
}
