use rmcp::ServiceExt;
use std::{
    io,
    path::{Path, PathBuf},
    pin::Pin,
    task::{Context, Poll},
    time::{Duration, SystemTime, UNIX_EPOCH},
};
use tokio::io::{AsyncRead, ReadBuf};
use tokio_util::sync::CancellationToken;
use useui_host::{
    Host,
    runtime::{RuntimeLaunchConfig, RuntimeManager, parse_idle_timeouts},
};
use useui_protocol::{Authority, ExecutionMode};

struct ConnectionReader<R> {
    inner: R,
    disconnected: CancellationToken,
    service: CancellationToken,
    line_bytes: usize,
}
impl<R: AsyncRead + Unpin> AsyncRead for ConnectionReader<R> {
    fn poll_read(
        mut self: Pin<&mut Self>,
        cx: &mut Context<'_>,
        buf: &mut ReadBuf<'_>,
    ) -> Poll<io::Result<()>> {
        let before = buf.filled().len();
        let capacity = buf.remaining();
        let result = Pin::new(&mut self.inner).poll_read(cx, buf);
        if matches!(&result, Poll::Ready(Ok(()))) {
            for byte in &buf.filled()[before..] {
                self.line_bytes += 1;
                if self.line_bytes > useui_protocol::MAX_FRAME_BYTES {
                    self.disconnected.cancel();
                    self.service.cancel();
                    return Poll::Ready(Err(io::Error::new(
                        io::ErrorKind::InvalidData,
                        "MCP frame exceeds limit",
                    )));
                }
                if *byte == b'\n' {
                    self.line_bytes = 0;
                }
            }
        }
        if matches!(&result, Poll::Ready(Err(_)))
            || matches!(&result, Poll::Ready(Ok(())) if capacity > 0 && before == buf.filled().len())
        {
            self.disconnected.cancel();
            self.service.cancel();
        }
        result
    }
}

fn main() {
    let runtime = tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .expect("Tokio runtime");
    let result = runtime.block_on(run());
    // macOS stdin uses a blocking Tokio read. Native cleanup has completed before this bound.
    runtime.shutdown_timeout(Duration::from_millis(200));
    if let Err(error) = result {
        eprintln!("{error}");
        std::process::exit(1);
    }
}

fn validate_helper_path(helper: &Path) -> Result<(), Box<dyn std::error::Error>> {
    let meta = std::fs::metadata(helper)
        .map_err(|e| format!("Native helper '{}' is unavailable: {e}", helper.display()))?;
    if !meta.is_file() {
        return Err(format!("Native helper '{}' is not a regular file", helper.display()).into());
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        if meta.permissions().mode() & 0o111 == 0 {
            return Err(format!("Native helper '{}' is not executable", helper.display()).into());
        }
    }
    Ok(())
}

async fn run() -> Result<(), Box<dyn std::error::Error>> {
    let raw_args: Vec<std::ffi::OsString> = std::env::args_os().skip(1).collect();
    // Chrome launches Native Messaging hosts with `chrome-extension://<id>/` as argv[1].
    if raw_args.iter().any(|arg| {
        arg.to_str()
            .is_some_and(|s| s == "--native-messaging-host" || s.starts_with("chrome-extension://"))
    }) {
        return useui_host::browser_bridge::run_native_messaging_host().await;
    }

    // MCP clients may launch a symlink outside the archive. Resolve its real
    // location before selecting the sibling helper, independently of cwd/PATH.
    let self_exe = std::env::current_exe()?.canonicalize()?;
    let mut helper = self_exe.with_file_name("useui-runtime");
    let mut mode = ExecutionMode::BackgroundRequired;
    let mut args = raw_args.into_iter();
    while let Some(arg) = args.next() {
        match arg.to_str() {
            Some("--helper") => {
                helper = PathBuf::from(args.next().ok_or("--helper requires a path")?)
            }
            Some("--allow-foreground") => mode = ExecutionMode::ForegroundAllowed,
            Some("--install-browser-bridge") => {
                let installed =
                    useui_host::browser_bridge::install_native_messaging_manifests(&self_exe)?;
                for path in installed {
                    println!("Installed Native Messaging manifest: {}", path.display());
                }
                if let Some(ext_dir) =
                    useui_host::browser_bridge::install_unpacked_extension(&self_exe)?
                {
                    println!("Installed Unpacked Extension: {}", ext_dir.display());
                }
                println!("Extension ID: {}", useui_host::browser_bridge::EXTENSION_ID);
                return Ok(());
            }
            Some("--version") => {
                println!("useui {}", env!("CARGO_PKG_VERSION"));
                return Ok(());
            }
            Some("--help") => {
                println!(
                    "useui [--helper PATH] [--allow-foreground] [--native-messaging-host] [--install-browser-bridge]\nMCP stdio server; execution mode is installed by the operator."
                );
                return Ok(());
            }
            _ => return Err("Unknown host argument; use --help".into()),
        }
    }
    validate_helper_path(&helper)?;

    let authority = Authority {
        grant_id: format!(
            "host-{}-{}",
            std::process::id(),
            SystemTime::now().duration_since(UNIX_EPOCH)?.as_nanos()
        ),
        mode,
    };
    let disconnected = CancellationToken::new();
    let service_token = CancellationToken::new();
    let signal_disconnect = disconnected.clone();
    let signal_service = service_token.clone();
    #[cfg(unix)]
    let mut terminate = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())?;
    #[cfg(unix)]
    let mut interrupt = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::interrupt())?;
    let signals = tokio::spawn(async move {
        #[cfg(unix)]
        {
            tokio::select! { _ = interrupt.recv() => {}, _ = terminate.recv() => {} }
        }
        #[cfg(not(unix))]
        {
            let _ = tokio::signal::ctrl_c().await;
        }
        signal_disconnect.cancel();
        signal_service.cancel();
    });
    // Monitor stdin before serving. The bounded pipe also preserves input read ahead.
    let (input, mut feed) = tokio::io::duplex(64 * 1024);
    let mut reader = ConnectionReader {
        inner: tokio::io::stdin(),
        disconnected: disconnected.clone(),
        service: service_token.clone(),
        line_bytes: 0,
    };
    let input_disconnect = disconnected.clone();
    let input_service = service_token.clone();
    let input_pump = tokio::spawn(async move {
        let _ = tokio::io::copy(&mut reader, &mut feed).await;
        input_disconnect.cancel();
        input_service.cancel();
    });
    let custom_session_label = std::env::var("USEUI_SESSION_LABEL")
        .ok()
        .filter(|s| !s.trim().is_empty());

    let in_ci = std::env::var_os("CI").is_some() || std::env::var_os("GITHUB_ACTIONS").is_some();
    let explicit_feedback = std::env::var_os("USEUI_VISUAL_FEEDBACK")
        .or_else(|| std::env::var_os("CUA_VISUAL_FEEDBACK"));
    let visual_enabled = match explicit_feedback.as_deref().and_then(|v| v.to_str()) {
        Some("0") | Some("false") | Some("FALSE") | Some("off") => false,
        Some("1") | Some("true") | Some("TRUE") | Some("on") => true,
        _ => !in_ci,
    };
    let (idle_timeout, completed_idle_timeout) = parse_idle_timeouts();
    let launch_config = RuntimeLaunchConfig {
        helper,
        authority,
        visual_enabled,
        set_visual_env: explicit_feedback.is_none(),
        custom_session_label,
        idle_timeout,
        completed_idle_timeout,
        // Allow visible Live View panels to complete their closing tick & wind-down animation on EOF.
        shutdown_grace: if visual_enabled {
            Duration::from_millis(1500)
        } else {
            Duration::from_millis(250)
        },
        registry_dir: None,
    };
    let runtime = RuntimeManager::new_lazy(launch_config, disconnected.clone());
    eprintln!(
        "{}",
        serde_json::json!({"event":"host_ready","mode":mode,"lazy":true})
    );
    let transport = (input, tokio::io::stdout());
    let result = match Host::lazy(runtime.clone(), disconnected.clone())
        .serve_with_ct(transport, service_token)
        .await
    {
        Ok(service) => service
            .waiting()
            .await
            .map(|_| ())
            .map_err(|_| "MCP transport failed"),
        Err(_) => Err("MCP transport failed"),
    };
    disconnected.cancel();
    runtime.shutdown().await;
    signals.abort();
    input_pump.abort();
    result.map_err(Into::into)
}
