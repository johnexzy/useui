//! Non-blocking Unix domain socket telemetry channel from `useui` host to its child `useui-runtime`.
//!
//! Streams lightweight browser activity events (tab opens, parallel batch reads, DOM steps)
//! to the native macOS Menu Bar Live Island without altering the strict v1 AX wire protocol
//! or adding latency to MCP tool execution.

use serde_json::{Value, json};
use std::{
    path::PathBuf,
    time::{Duration, SystemTime, UNIX_EPOCH},
};
use tokio::{io::AsyncWriteExt, net::UnixStream, sync::mpsc};

#[derive(Clone, Default)]
pub struct TelemetryClient {
    tx: Option<mpsc::Sender<Vec<u8>>>,
}

impl TelemetryClient {
    pub fn disabled() -> Self {
        Self { tx: None }
    }

    pub fn new(socket_path: PathBuf) -> Self {
        let (tx, mut rx) = mpsc::channel::<Vec<u8>>(64);
        tokio::spawn(async move {
            while let Some(frame) = rx.recv().await {
                if let Ok(Ok(mut stream)) = tokio::time::timeout(
                    Duration::from_millis(200),
                    UnixStream::connect(&socket_path),
                )
                .await
                {
                    let _ = tokio::time::timeout(Duration::from_millis(500), async {
                        let _ = stream.write_all(&frame).await;
                        let _ = stream.flush().await;
                    })
                    .await;
                }
            }
        });
        Self { tx: Some(tx) }
    }

    pub fn emit_browser(&self, phase: &str, label: &str, detail: Option<&str>) {
        self.emit_browser_rich(BrowserTelemetry {
            phase,
            label,
            detail,
            ..Default::default()
        });
    }

    pub fn emit_session(&self, phase: &str, label: &str, detail: Option<&str>, action_kind: &str) {
        let Some(tx) = &self.tx else {
            return;
        };
        let ts_ms = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_millis() as u64)
            .unwrap_or(0);
        let payload = json!({
            "source": "session",
            "phase": phase,
            "label": label,
            "detail": detail,
            "actionKind": action_kind,
            "tsUnixMs": ts_ms,
        });
        if let Ok(mut bytes) = serde_json::to_vec(&payload) {
            bytes.push(b'\n');
            let _ = tx.try_send(bytes);
        }
    }

    pub fn emit_native_intent(&self, pid: u32, window_id: u32, action_kind: &str, label: &str) {
        let Some(tx) = &self.tx else {
            return;
        };
        let ts_ms = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_millis() as u64)
            .unwrap_or(0);
        let payload = json!({
            "source": "native",
            "phase": "intent",
            "label": label,
            "actionKind": action_kind,
            "targetPid": pid,
            "targetWindowId": window_id,
            "tsUnixMs": ts_ms,
        });
        if let Ok(mut bytes) = serde_json::to_vec(&payload) {
            bytes.push(b'\n');
            let _ = tx.try_send(bytes);
        }
    }

    pub fn emit_browser_rich(&self, event: BrowserTelemetry<'_>) {
        let Some(tx) = &self.tx else {
            return;
        };
        let ts_ms = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_millis() as u64)
            .unwrap_or(0);
        let payload = json!({
            "source": "browser",
            "phase": event.phase,
            "label": event.label,
            "detail": event.detail,
            "url": event.url,
            "tabId": event.tab_id,
            "tabTitle": event.tab_title,
            "tabActive": event.tab_active,
            "dedicatedWindow": event.dedicated_window,
            "actionKind": event.action_kind,
            "scrollDirection": event.scroll_direction,
            "windowBounds": event.window_bounds,
            "snippet": event.snippet,
            "pages": event.pages,
            "nx": event.nx,
            "ny": event.ny,
            "frameBase64": event.frame_base64,
            "tsUnixMs": ts_ms,
        });
        if let Ok(mut bytes) = serde_json::to_vec(&payload) {
            bytes.push(b'\n');
            // Non-blocking: drop if UI queue is saturated; never stall tool calls.
            let _ = tx.try_send(bytes);
        }
    }
}

#[derive(Default)]
pub struct BrowserTelemetry<'a> {
    pub phase: &'a str,
    pub label: &'a str,
    pub detail: Option<&'a str>,
    pub url: Option<&'a str>,
    pub tab_id: Option<i64>,
    pub tab_title: Option<&'a str>,
    pub tab_active: Option<bool>,
    pub dedicated_window: Option<bool>,
    pub action_kind: Option<&'a str>,
    pub scroll_direction: Option<&'a str>,
    pub window_bounds: Option<Value>,
    pub snippet: Option<&'a str>,
    pub pages: Option<Value>,
    pub nx: Option<f64>,
    pub ny: Option<f64>,
    pub frame_base64: Option<&'a str>,
}

pub fn telemetry_socket_path() -> PathBuf {
    telemetry_socket_path_in(&crate::sessions::default_cache_dir())
}

pub fn telemetry_socket_path_in(cache_dir: &std::path::Path) -> PathBuf {
    cache_dir.join(format!("telemetry-{}.sock", std::process::id()))
}

pub fn telemetry_socket_path_for_generation(
    cache_dir: &std::path::Path,
    generation: u64,
) -> PathBuf {
    cache_dir.join(format!(
        "telemetry-{}-{generation}.sock",
        std::process::id()
    ))
}

pub fn describe_browser_call(action: &str, params: &serde_json::Map<String, Value>) -> String {
    if let Some(intent) = params
        .get("intent")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        return intent.to_string();
    }
    match action {
        "openTab" => {
            if let Some(url) = params.get("url").and_then(Value::as_str) {
                format!("Opening {}", short_host(url))
            } else {
                "Opening browser tab".into()
            }
        }
        "navigate" => {
            if let Some(hist) = params.get("history").and_then(Value::as_str) {
                format!("Navigating {hist}")
            } else if let Some(url) = params.get("url").and_then(Value::as_str) {
                format!("Navigating to {}", short_host(url))
            } else {
                "Navigating tab".into()
            }
        }
        "snapshot" => "Reading page…".into(),
        "batchRead" => {
            let n = params
                .get("urls")
                .and_then(Value::as_array)
                .map(|a| a.len())
                .unwrap_or(0);
            format!(
                "Reading {n} page{} in parallel",
                if n == 1 { "" } else { "s" }
            )
        }
        "act" => {
            let steps = params.get("steps").and_then(Value::as_array);
            if let Some(steps) = steps {
                if let Some(first) = steps.first() {
                    if let Some(step_intent) = first
                        .get("intent")
                        .and_then(Value::as_str)
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                    {
                        return step_intent.to_string();
                    }
                    let kind = first
                        .get("kind")
                        .and_then(Value::as_str)
                        .unwrap_or("action");
                    if steps.len() == 1 {
                        return match kind {
                            "click" => {
                                if let Some(text) = first
                                    .get("text")
                                    .and_then(Value::as_str)
                                    .map(str::trim)
                                    .filter(|s| !s.is_empty())
                                {
                                    format!("Clicking {text}")
                                } else {
                                    "Clicking element".into()
                                }
                            }
                            "type" => "Typing in field".into(),
                            "scroll" => {
                                let dir = first
                                    .get("direction")
                                    .and_then(Value::as_str)
                                    .unwrap_or("down");
                                format!("Scrolling {dir}")
                            }
                            "select" => "Selecting option".into(),
                            "pressKey" => "Pressing key".into(),
                            "waitFor" => "Waiting on page…".into(),
                            _ => format!("Browser {kind}"),
                        };
                    }
                }
                format!("Running {} browser steps", steps.len())
            } else {
                "Acting in browser".into()
            }
        }
        "closeTab" => "Closing browser tab".into(),
        "listTabs" => "Listing browser tabs".into(),
        _ => format!("Browser {action}"),
    }
}

fn short_host(url: &str) -> String {
    let trimmed = url
        .strip_prefix("https://")
        .or_else(|| url.strip_prefix("http://"))
        .unwrap_or(url);
    let host = trimmed.split('/').next().unwrap_or(trimmed);
    host.strip_prefix("www.").unwrap_or(host).to_string()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn describes_browser_actions_cleanly() {
        let mut p = serde_json::Map::new();
        p.insert(
            "url".into(),
            json!("https://www.startuplist.africa/startups"),
        );
        assert_eq!(
            describe_browser_call("openTab", &p),
            "Opening startuplist.africa"
        );

        let mut b = serde_json::Map::new();
        b.insert(
            "urls".into(),
            json!(["https://a.com", "https://b.com", "https://c.com"]),
        );
        assert_eq!(
            describe_browser_call("batchRead", &b),
            "Reading 3 pages in parallel"
        );

        let mut explicit = serde_json::Map::new();
        explicit.insert("intent".into(), json!("Closing the modal"));
        assert_eq!(describe_browser_call("act", &explicit), "Closing the modal");

        let mut step_intent = serde_json::Map::new();
        step_intent.insert(
            "steps".into(),
            json!([{ "kind": "click", "ref": "b1.2", "intent": "Clicking the checkout button" }]),
        );
        assert_eq!(
            describe_browser_call("act", &step_intent),
            "Clicking the checkout button"
        );

        let mut scroll_step = serde_json::Map::new();
        scroll_step.insert(
            "steps".into(),
            json!([{ "kind": "scroll", "direction": "up" }]),
        );
        assert_eq!(describe_browser_call("act", &scroll_step), "Scrolling up");
    }
}
