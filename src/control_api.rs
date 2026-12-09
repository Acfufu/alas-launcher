//! Minimal HTTP/1.1 client for the ALAS control API (patch-injected).
//! Deliberately dependency-free: one-shot TcpStream per call, JSON bodies,
//! localhost only (no TLS — password/SSL degrades client-side via
//! deploy_config::ws_control_available, and the server also 401s).
//!
//! Cross-platform (not macOS-gated): `update_restart.rs` also consumes the
//! protocol handshake on every platform.

use std::io::{self, Read, Write};
use std::net::{Ipv4Addr, SocketAddr, TcpStream};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

use serde::Deserialize;
use tracing::{info, warn};

/// Protocol version the launcher expects from the patched-in control API.
/// MUST match `PROTOCOL_VERSION` in assets/patches/control_api.py — both ship
/// inside this binary, so in production they cannot drift; the handshake
/// exists to catch a payload-side file that survived from a different
/// launcher version (git reset timing, hand-edited trees, future direct
/// commits in the payload repo).
pub const EXPECTED_PROTOCOL_VERSION: u32 = 3;

/// Last confirmed protocol result. Handshakes run under the shared operation
/// permit so an old backend's response cannot overwrite a newer session.
/// Transport errors preserve the last confirmed result.
static PROTOCOL_MISMATCH: AtomicBool = AtomicBool::new(false);

pub fn protocol_mismatch() -> bool {
    PROTOCOL_MISMATCH.load(Ordering::Relaxed)
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct InstanceState {
    pub name: String,
    pub state: u8,
}

#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
pub struct ProtocolState {
    pub version: u32,
}

/// Scheduler control direction (moved here from the deleted pywebio.rs).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SchedulerAction {
    Start,
    Stop,
}

#[derive(Debug)]
pub enum ApiError {
    Locked,
    Http(u16),
    Io(std::io::Error),
    Protocol(String),
}

impl std::fmt::Display for ApiError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            ApiError::Locked => write!(f, "control API locked (password/SSL)"),
            ApiError::Http(code) => write!(f, "control API HTTP {code}"),
            ApiError::Io(e) => write!(f, "control API io: {e}"),
            ApiError::Protocol(m) => write!(f, "control API protocol: {m}"),
        }
    }
}

impl std::error::Error for ApiError {}

const TIMEOUT: Duration = Duration::from_secs(5);
// Header limit includes the terminating CRLFCRLF; body limit counts raw bytes.
const MAX_HEADER_BYTES: usize = 16 * 1024;
const MAX_BODY_BYTES: usize = 1024 * 1024;

fn request(port: u16, method: &str, path: &str) -> Result<Vec<u8>, ApiError> {
    request_with_body(port, method, path, "")
}

/// Same one-shot call, with a JSON request body; Content-Type/Content-Length
/// are always set (an empty body sends Content-Length: 0 — more correct than
/// the historical headerless form, and uvicorn accepts both).
fn request_with_body(
    port: u16,
    method: &str,
    path: &str,
    body: &str,
) -> Result<Vec<u8>, ApiError> {
    request_with_body_timeout(port, method, path, body, TIMEOUT)
}

fn request_with_body_timeout(
    port: u16,
    method: &str,
    path: &str,
    body: &str,
    timeout: Duration,
) -> Result<Vec<u8>, ApiError> {
    // Connect, every partial write, headers and body share one absolute budget.
    let deadline = Instant::now() + timeout;
    let addr = SocketAddr::new(Ipv4Addr::LOCALHOST.into(), port);
    let mut stream = TcpStream::connect_timeout(&addr, remaining_budget(deadline)?)
        .map_err(ApiError::Io)?;
    let req = format!(
        "{method} {path} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
        body.len()
    );
    let mut pending = req.as_bytes();
    while !pending.is_empty() {
        stream.set_write_timeout(Some(remaining_budget(deadline)?)).map_err(ApiError::Io)?;
        match stream.write(pending) {
            Ok(0) => return Err(ApiError::Io(io::Error::new(
                io::ErrorKind::WriteZero, "could not write control API request",
            ))),
            Ok(n) => pending = &pending[n..],
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(e) => return Err(ApiError::Io(e)),
        }
    }

    let mut buf = Vec::new();
    let mut chunk = [0; 4096];
    let header_end = loop {
        if buf.len() == MAX_HEADER_BYTES {
            return Err(ApiError::Protocol("response headers exceed 16 KiB".into()));
        }
        let previous_len = buf.len();
        let read_len = chunk.len().min(MAX_HEADER_BYTES - previous_len);
        let n = read_before_deadline(&mut stream, &mut chunk[..read_len], deadline)?;
        if n == 0 {
            return Err(ApiError::Protocol("no header/body separator".into()));
        }
        buf.extend_from_slice(&chunk[..n]);
        // Include the last three old bytes so a split separator is found,
        // without rescanning the entire header on every one-byte drip.
        let search_from = previous_len.saturating_sub(3);
        if let Some(pos) = buf[search_from..].windows(4).position(|w| w == b"\r\n\r\n") {
            break search_from + pos + 4;
        }
    };
    let content_length = response_content_length(&buf[..header_end - 4])?;
    // Keep any prefetched body in the same allocation. Only headers are UTF-8;
    // serde_json must see the unmodified body bytes, including invalid UTF-8.
    buf.drain(..header_end);
    loop {
        remaining_budget(deadline)?;
        if let Some(length) = content_length {
            if buf.len() >= length {
                buf.truncate(length);
                return Ok(buf);
            }
        }
        // Without a length we need EOF. Probe at most one byte beyond the cap
        // to distinguish an exactly-full body from overflow; never append it.
        let read_len = chunk.len().min(content_length.unwrap_or(MAX_BODY_BYTES + 1) - buf.len());
        let n = read_before_deadline(&mut stream, &mut chunk[..read_len], deadline)?;
        if n == 0 {
            return if content_length.is_some() {
                Err(ApiError::Protocol("truncated Content-Length body".into()))
            } else {
                Ok(buf)
            };
        }
        if buf.len() + n > MAX_BODY_BYTES {
            return Err(ApiError::Protocol("response body exceeds 1 MiB".into()));
        }
        buf.extend_from_slice(&chunk[..n]);
    }
}

fn remaining_budget(deadline: Instant) -> Result<Duration, ApiError> {
    deadline.checked_duration_since(Instant::now())
        .filter(|remaining| !remaining.is_zero())
        .ok_or_else(|| ApiError::Io(io::Error::new(
            io::ErrorKind::TimedOut, "control API request deadline exceeded",
        )))
}

fn read_before_deadline(
    stream: &mut TcpStream,
    buf: &mut [u8],
    deadline: Instant,
) -> Result<usize, ApiError> {
    loop {
        stream.set_read_timeout(Some(remaining_budget(deadline)?)).map_err(ApiError::Io)?;
        match stream.read(buf) {
            Ok(n) => {
                // OS timeout granularity can overshoot; late data is not success.
                remaining_budget(deadline)?;
                return Ok(n);
            }
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(e) => return Err(ApiError::Io(e)),
        }
    }
}

fn response_content_length(header: &[u8]) -> Result<Option<usize>, ApiError> {
    let text = std::str::from_utf8(header)
        .map_err(|_| ApiError::Protocol("response headers are not UTF-8".into()))?;
    let mut lines = text.split("\r\n");
    let mut status_line = lines.next().unwrap_or_default().splitn(3, ' ');
    let version = status_line.next().unwrap_or_default();
    let code = status_line.next().unwrap_or_default();
    let status = if matches!(version, "HTTP/1.0" | "HTTP/1.1")
        && code.len() == 3 && code.bytes().all(|b| b.is_ascii_digit())
    {
        code.parse::<u16>().ok().filter(|code| (100..=599).contains(code))
    } else {
        None
    }.ok_or_else(|| ApiError::Protocol("malformed status line".into()))?;
    match status {
        200 => {}
        401 => return Err(ApiError::Locked),
        other => return Err(ApiError::Http(other)),
    }

    let mut content_length = None;
    for line in lines {
        let (name, value) = line.split_once(':')
            .ok_or_else(|| ApiError::Protocol("malformed response header".into()))?;
        // Do not silently overlook framing fields with malformed names.
        if name.is_empty() || !name.bytes().all(|b| {
            b.is_ascii_alphanumeric() || b"!#$%&'*+-.^_`|~".contains(&b)
        }) || value.bytes().any(|b| (b < b' ' && b != b'\t') || b == 127) {
            return Err(ApiError::Protocol("malformed response header".into()));
        }
        if name.eq_ignore_ascii_case("Transfer-Encoding") {
            // Patched JSONResponse endpoints use Content-Length, never chunked.
            return Err(ApiError::Protocol("unsupported Transfer-Encoding".into()));
        }
        if name.eq_ignore_ascii_case("Content-Length") {
            let value = value.trim_matches([' ', '\t']);
            if content_length.is_some() || value.is_empty()
                || !value.bytes().all(|b| b.is_ascii_digit())
            {
                return Err(ApiError::Protocol("invalid or duplicate Content-Length".into()));
            }
            let length = value.parse::<usize>()
                .map_err(|_| ApiError::Protocol("invalid Content-Length".into()))?;
            if length > MAX_BODY_BYTES {
                return Err(ApiError::Protocol("response body exceeds 1 MiB".into()));
            }
            content_length = Some(length);
        }
    }
    Ok(content_length)
}

fn parse_instance(body: &[u8]) -> Result<InstanceState, ApiError> {
    serde_json::from_slice(body).map_err(|e| ApiError::Protocol(e.to_string()))
}

pub fn api_instances(port: u16) -> Result<Vec<InstanceState>, ApiError> {
    let body = request(port, "GET", "/api/alas/instances")?;
    serde_json::from_slice(&body).map_err(|e| ApiError::Protocol(e.to_string()))
}

pub fn api_protocol(port: u16) -> Result<ProtocolState, ApiError> {
    let body = request(port, "GET", "/api/alas/protocol")?;
    serde_json::from_slice(&body).map_err(|e| ApiError::Protocol(e.to_string()))
}

/// Call synchronously on the worker while holding the operation permit.
/// A matching version recovers a previous mismatch; transport errors leave
/// the last confirmed result unchanged and the next backend start retries.
pub fn run_protocol_handshake(port: u16) {
    match api_protocol(port) {
        Ok(state) if state.version == EXPECTED_PROTOCOL_VERSION => {
            PROTOCOL_MISMATCH.store(false, Ordering::Relaxed);
            info!(target: "control_api", "protocol handshake ok (v{})", state.version);
        }
        Ok(state) => {
            warn!(
                "control API protocol mismatch: payload reports v{}, launcher expects v{EXPECTED_PROTOCOL_VERSION}; scheduler control degrades",
                state.version
            );
            PROTOCOL_MISMATCH.store(true, Ordering::Relaxed);
        }
        Err(e) => {
            warn!("control API protocol handshake failed; preserving last confirmed result: {e}");
        }
    }
}

pub fn api_scheduler_start(port: u16, name: &str) -> Result<InstanceState, ApiError> {
    let body = request(port, "POST", &format!("/api/alas/{name}/scheduler/start"))?;
    parse_instance(&body)
}

pub fn api_scheduler_stop(port: u16, name: &str) -> Result<InstanceState, ApiError> {
    let body = request(port, "POST", &format!("/api/alas/{name}/scheduler/stop"))?;
    parse_instance(&body)
}

/// Relay a launcher-originated notification through the payload's onepush
/// channel (direction-2 占位): POST /api/alas/notify {title, content}. The
/// payload pushes via its own Error.OnePushConfig; an unset provider logs
/// "skip sending" and still returns ok — 渠道留空 by design, filling the
/// webui form later needs zero launcher changes.
pub fn api_notify(port: u16, title: &str, content: &str) -> Result<(), ApiError> {
    let body = serde_json::json!({ "title": title, "content": content }).to_string();
    request_with_body(port, "POST", "/api/alas/notify", &body)?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{Read, Write};
    use std::net::TcpListener;
    use std::sync::mpsc::{self, Receiver, RecvTimeoutError};
    use std::thread;
    use std::time::Instant;

    const HEADER_LIMIT: usize = 16 * 1024;
    const BODY_LIMIT: usize = 1024 * 1024;

    /// All new servers are bounded and joined before the caller asserts, even
    /// when the old client waits for EOF or a test unwinds. The stop channel
    /// interrupts both drip delays and deliberately held-open connections.
    fn exchange(
        timeout: Duration,
        serve: impl FnOnce(&mut TcpStream, Receiver<()>) + Send,
    ) -> (Result<Vec<u8>, ApiError>, Duration) {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        listener.set_nonblocking(true).unwrap();
        let port = listener.local_addr().unwrap().port();
        let (stop, stopped) = mpsc::channel();
        thread::scope(|scope| {
            let server = scope.spawn(move || {
                let accept_deadline = Instant::now() + Duration::from_secs(2);
                let mut sock = loop {
                    match listener.accept() {
                        Ok((sock, _)) => break sock,
                        Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                            if Instant::now() >= accept_deadline
                                || !matches!(
                                    stopped.recv_timeout(Duration::from_millis(5)),
                                    Err(RecvTimeoutError::Timeout)
                                )
                            {
                                return;
                            }
                        }
                        Err(e) => panic!("mock accept: {e}"),
                    }
                };
                // macOS accepted sockets inherit the listener's O_NONBLOCK.
                sock.set_nonblocking(false).unwrap();
                sock.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
                sock.set_write_timeout(Some(Duration::from_secs(2))).unwrap();
                let mut request = Vec::new();
                let mut chunk = [0; 1024];
                while request.len() < HEADER_LIMIT {
                    let Ok(n) = sock.read(&mut chunk) else { return };
                    if n == 0 {
                        return;
                    }
                    request.extend_from_slice(&chunk[..n]);
                    if request.windows(4).any(|w| w == b"\r\n\r\n") {
                        serve(&mut sock, stopped);
                        return;
                    }
                }
            });
            let start = Instant::now();
            let result = request_with_body_timeout(port, "GET", "/test", "", timeout);
            let elapsed = start.elapsed();
            let _ = stop.send(());
            server.join().unwrap();
            (result, elapsed)
        })
    }

    fn response_bytes(response: &[u8]) -> Result<Vec<u8>, ApiError> {
        exchange(Duration::from_secs(1), |sock, _| {
            let _ = sock.write_all(response);
        }).0
    }

    fn assert_protocol_error(result: Result<Vec<u8>, ApiError>) {
        assert!(matches!(result, Err(ApiError::Protocol(_))), "{result:?}");
    }

    fn assert_rejected_while_open(response: &[u8]) {
        let (result, _) = exchange(Duration::from_millis(500), |sock, stopped| {
            let _ = sock.write_all(response);
            let _ = stopped.recv_timeout(Duration::from_secs(2));
        });
        // An EOF-only size check would time out instead of rejecting now.
        assert_protocol_error(result);
    }

    #[test]
    fn canned_content_lengths_match_bytes() {
        for response in [OK_INSTANCES, LOCKED, OK_PROTOCOL, BAD_PROTOCOL] {
            let (head, body) = response.split_once("\r\n\r\n").unwrap();
            let length: usize = head.lines()
                .find_map(|line| line.strip_prefix("Content-Length: "))
                .unwrap().parse().unwrap();
            assert_eq!(length, body.len(), "{response}");
        }
    }

    #[test]
    fn total_deadline_expires_during_header_and_body_drips() {
        for prefix in [
            &b"HTTP/1.1 200 OK\r\nX-Padding: "[..],
            &b"HTTP/1.1 200 OK\r\nContent-Length: 20\r\n\r\n"[..],
        ] {
            let (result, elapsed) = exchange(Duration::from_millis(200), |sock, stopped| {
                if sock.write_all(prefix).is_err() {
                    return;
                }
                // 30ms between bytes is below the old per-read 200ms timeout,
                // but the finite 600ms response exceeds the entire budget.
                for _ in 0..20 {
                    if sock.write_all(b" ").is_err()
                        || !matches!(
                            stopped.recv_timeout(Duration::from_millis(30)),
                            Err(RecvTimeoutError::Timeout)
                        )
                    {
                        return;
                    }
                }
                if !prefix.ends_with(b"\r\n\r\n") {
                    let _ = sock.write_all(b"\r\n\r\n{}");
                }
            });
            assert!(matches!(result, Err(ApiError::Io(ref e)) if matches!(
                e.kind(), std::io::ErrorKind::TimedOut | std::io::ErrorKind::WouldBlock
            )), "drip must exhaust the total budget: {result:?} after {elapsed:?}");
            assert!(elapsed < Duration::from_millis(500), "{elapsed:?}");
        }
    }

    #[test]
    fn oversized_headers_are_rejected_before_eof() {
        let mut response = b"HTTP/1.1 200 OK\r\nX-Padding: ".to_vec();
        response.resize(HEADER_LIMIT + 1, b'x');
        assert_rejected_while_open(&response);
    }

    #[test]
    fn oversized_content_length_is_rejected_without_reading_body() {
        let response = format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n", BODY_LIMIT + 1);
        assert_rejected_while_open(response.as_bytes());
    }

    #[test]
    fn oversized_close_delimited_body_is_rejected_before_eof() {
        let mut response = b"HTTP/1.0 200 OK\r\nConnection: close\r\n\r\n".to_vec();
        response.resize(response.len() + BODY_LIMIT + 1, b'x');
        assert_rejected_while_open(&response);
    }

    #[test]
    fn segmented_headers_and_utf8_body_succeed() {
        let body = "{\"name\":\"模拟器\",\"state\":1}";
        let response = format!(
            "HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n{body}", body.len()
        );
        let (result, _) = exchange(Duration::from_secs(2), |sock, stopped| {
            for byte in response.as_bytes() {
                if sock.write_all(&[*byte]).is_err()
                    || !matches!(
                        stopped.recv_timeout(Duration::from_millis(1)),
                        Err(RecvTimeoutError::Timeout)
                    )
                {
                    return;
                }
            }
        });
        let bytes = result.unwrap();
        assert_eq!(bytes, body.as_bytes());
        assert_eq!(parse_instance(&bytes).unwrap().name, "模拟器");
    }

    #[test]
    fn invalid_utf8_json_is_not_lossily_repaired() {
        let body = b"{\"name\":\"al\xffas\",\"state\":1}";
        let mut response = format!(
            "HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n", body.len()
        ).into_bytes();
        response.extend_from_slice(body);
        let bytes = response_bytes(&response).unwrap();
        assert!(matches!(parse_instance(&bytes), Err(ApiError::Protocol(_))));
        assert_eq!(bytes, body);
    }

    #[test]
    fn truncated_content_length_is_rejected() {
        assert_protocol_error(response_bytes(b"HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\n{}"));
    }

    #[test]
    fn content_length_returns_without_waiting_for_keepalive_eof() {
        for body in ["", "{}"] {
            let response = format!(
                "HTTP/1.1 200 OK\r\ncOnTeNt-LeNgTh: {}\r\nConnection: keep-alive\r\n\r\n{body}",
                body.len()
            );
            let (result, elapsed) = exchange(Duration::from_millis(200), |sock, stopped| {
                let _ = sock.write_all(response.as_bytes());
                let _ = stopped.recv_timeout(Duration::from_secs(2));
            });
            assert_eq!(result.unwrap(), body.as_bytes());
            assert!(elapsed < Duration::from_millis(200), "{elapsed:?}");
        }
    }

    #[test]
    fn malformed_status_lines_are_rejected() {
        for status in [
            "HTTP/2 200 OK", "garbage 200 OK", "HTTP/1.1 20 OK",
            "HTTP/1.1 2000 OK", "HTTP/1.1 +200 OK", "HTTP/1.1 20x OK",
            "HTTP/1.1 099 Invalid", "HTTP/1.1 600 Invalid",
        ] {
            assert_protocol_error(response_bytes(format!("{status}\r\n\r\n{{}}").as_bytes()));
        }
    }

    #[test]
    fn invalid_or_duplicate_content_lengths_are_rejected() {
        for length in ["", "abc", "-1", "+2", "2,2", "999999999999999999999999",
            "2\r\nContent-Length: 3"]
        {
            assert_protocol_error(response_bytes(format!(
                "HTTP/1.1 200 OK\r\nContent-Length: {length}\r\n\r\n{{}}"
            ).as_bytes()));
        }
    }

    #[test]
    fn unsupported_transfer_encodings_are_protocol_errors() {
        for encoding in ["chunked", "gzip", "identity", ""] {
            assert_protocol_error(response_bytes(format!(
                "HTTP/1.1 200 OK\r\ntRaNsFeR-EnCoDiNg: {encoding}\r\nContent-Length: 2\r\n\r\n{{}}"
            ).as_bytes()));
        }
    }

    #[test]
    fn invalid_utf8_headers_are_rejected() {
        assert_protocol_error(response_bytes(b"HTTP/1.1 200 OK\r\nX-Test: \xff\r\n\r\n{}"));
    }

    #[test]
    fn missing_header_separator_is_rejected() {
        assert_protocol_error(response_bytes(b"HTTP/1.1 200 OK\r\nContent-Length: 2"));
    }

    #[test]
    fn non_200_status_is_preserved() {
        assert!(matches!(
            response_bytes(b"HTTP/1.1 503 Unavailable\r\nContent-Length: 2\r\n\r\n{}"),
            Err(ApiError::Http(503))
        ));
    }

    #[test]
    fn exact_header_limit_is_allowed() {
        let mut response = b"HTTP/1.1 200 OK\r\nContent-Length: 2\r\nX-Padding: ".to_vec();
        response.resize(HEADER_LIMIT - 4, b'x');
        response.extend_from_slice(b"\r\n\r\n{}");
        assert_eq!(response_bytes(&response).unwrap(), b"{}");
    }

    #[test]
    fn exact_body_limit_is_allowed_with_length_or_eof() {
        for framing in [format!("Content-Length: {BODY_LIMIT}\r\n"), String::new()] {
            let mut response = format!("HTTP/1.0 200 OK\r\n{framing}\r\n").into_bytes();
            response.resize(response.len() + BODY_LIMIT, b'x');
            let body = response_bytes(&response).unwrap();
            assert_eq!(body.len(), BODY_LIMIT, "framing: {framing:?}");
            assert!(body.iter().all(|&byte| byte == b'x'));
        }
    }

    /// Serve ONE canned HTTP response, capture the request line, then close.
    fn mock_server(response: &'static str) -> (u16, std::sync::mpsc::Receiver<String>) {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let (tx, rx) = std::sync::mpsc::channel();
        thread::spawn(move || {
            let (mut sock, _) = listener.accept().unwrap();
            let mut buf = [0u8; 1024];
            let n = sock.read(&mut buf).unwrap();
            tx.send(String::from_utf8_lossy(&buf[..n]).to_string()).unwrap();
            sock.write_all(response.as_bytes()).unwrap();
            let _ = sock.shutdown(std::net::Shutdown::Both);
        });
        (port, rx)
    }

    const OK_INSTANCES: &str = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 27\r\n\r\n[{\"name\":\"alas\",\"state\":1}]";
    const LOCKED: &str = "HTTP/1.1 401 Unauthorized\r\nContent-Length: 18\r\n\r\n{\"error\":\"locked\"}";
    const OK_PROTOCOL: &str = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 13\r\n\r\n{\"version\":3}";
    const BAD_PROTOCOL: &str = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 13\r\n\r\n{\"version\":1}";

    #[test]
    fn instances_parses_json_array() {
        let (port, _rx) = mock_server(OK_INSTANCES);
        let list = api_instances(port).unwrap();
        assert_eq!(list, vec![InstanceState { name: "alas".into(), state: 1 }]);
    }

    #[test]
    fn locked_returns_api_error_locked() {
        let (port, _rx) = mock_server(LOCKED);
        assert!(matches!(api_scheduler_start(port, "alas"), Err(ApiError::Locked)));
    }

    #[test]
    fn protocol_parses_version() {
        let (port, _rx) = mock_server(OK_PROTOCOL);
        assert_eq!(api_protocol(port).unwrap(), ProtocolState { version: EXPECTED_PROTOCOL_VERSION });
    }

    #[test]
    fn notify_posts_json_body_to_notify_endpoint() {
        let (port, rx) = mock_server(OK_PROTOCOL); // any 200 body works for ()
        api_notify(port, "ALAS", "模拟器事件（Azurelane）：guest stuck").unwrap();
        let req = rx.recv_timeout(Duration::from_secs(2)).unwrap();
        assert!(
            req.starts_with("POST /api/alas/notify HTTP/1.1"),
            "must POST the notify path: {req}"
        );
        assert!(req.contains("Content-Type: application/json"), "{req}");
        // Content-Length matches the byte length of the (UTF-8) body —
        // multibyte content must not truncate server-side.
        let body = req.split("\r\n\r\n").nth(1).unwrap_or_default();
        assert!(
            req.contains(&format!("Content-Length: {}\r\n", body.len())),
            "Content-Length must be the byte length: {req}"
        );
        assert!(body.contains("\"title\":\"ALAS\""), "{body}");
        assert!(body.contains("guest stuck"), "{body}");
    }

    #[test]
    fn notify_maps_401_to_locked() {
        let (port, _rx) = mock_server(LOCKED);
        let err = api_notify(port, "ALAS", "x").unwrap_err();
        assert!(matches!(err, ApiError::Locked), "{err}");
    }

    /// PATCH test serialization: the mismatch flag is a process global.
    static HANDSHAKE_FLAG_TEST_LOCK: std::sync::Mutex<()> = std::sync::Mutex::new(());

    #[test]
    fn handshake_recovers_on_matching_version_and_preserves_result_on_io_error() {
        let _g = HANDSHAKE_FLAG_TEST_LOCK.lock().unwrap();
        PROTOCOL_MISMATCH.store(false, Ordering::Relaxed);
        let (port, _rx) = mock_server(OK_PROTOCOL);
        run_protocol_handshake(port);
        assert!(!protocol_mismatch(), "matching version must stay fail-open");
        let (port, _rx) = mock_server(BAD_PROTOCOL);
        run_protocol_handshake(port);
        assert!(protocol_mismatch(), "wrong version must latch the flag");
        run_protocol_handshake(1);
        assert!(protocol_mismatch(), "transport failure must not clear a confirmed mismatch");
        let (port, _rx) = mock_server(OK_PROTOCOL);
        run_protocol_handshake(port);
        assert!(!protocol_mismatch(), "matching version must recover the control channel");
        // Transport error: fail-open — unknown ≠ wrong.
        run_protocol_handshake(1);
        assert!(!protocol_mismatch(), "io error must NOT latch the flag");
    }
}

/// Real-payload integration test, ported from the deleted src/pywebio.rs
/// `real_payload_tests` module (commit 029e95b removed the pywebio DOM
/// client). The helpers now require a disposable isolated copy, refuse port
/// reuse and clean up only the test-owned process group. The pywebio version guard and
/// the WebSocket `click_scheduler` are replaced by:
///   - `crate::patch::apply_patch` (idempotent; anchor mismatch fails), and
///   - the control API `api_instances` / `api_scheduler_start` /
///     `api_scheduler_stop`.
///
/// State assertions poll with `wait_for` (start is async — asserting
/// `state == 1` immediately would race).
///
/// Run with ALAS_TEST_PAYLOAD set to a marked disposable temp copy:
/// `cargo test api_roundtrip_real_payload -- --ignored --nocapture --test-threads=1`
#[cfg(all(test, target_os = "macos"))] // nix + std::os::unix + isolated real payload
mod real_payload_tests {
    use super::*;
    use std::os::unix::process::CommandExt;
    use std::path::Path;
    use std::process::{Child, Command};
    use std::time::Instant;

    /// Only disposable copies under the system temp directory are accepted.
    /// Running an ignored integration test must never mutate /Applications.
    fn isolated_payload() -> std::path::PathBuf {
        let configured = std::env::var_os("ALAS_TEST_PAYLOAD")
            .expect("set ALAS_TEST_PAYLOAD to a disposable payload copy under the system temp directory");
        validate_isolated_payload(Path::new(&configured))
    }

    fn validate_isolated_payload(configured: &Path) -> std::path::PathBuf {
        let payload = configured.canonicalize().unwrap();
        let temp = std::env::temp_dir().canonicalize().unwrap();
        assert!(payload.starts_with(temp), "real-payload tests require an isolated temp-directory copy");
        assert_eq!(
            std::fs::read_to_string(payload.join(".alas-launcher-test-root")).expect(
                ".alas-launcher-test-root marker file missing — prepare the copy per README 隔离验证（macOS）"
            ),
            "disposable-alas-payload\n",
            "missing disposable-payload marker"
        );
        payload
    }

    #[test]
    fn real_payload_guard_rejects_installed_paths_and_requires_disposable_marker() {
        assert!(std::panic::catch_unwind(|| validate_isolated_payload(Path::new("/Applications"))).is_err());
        let tmp = std::env::temp_dir().join(format!("alas-payload-guard-{}", std::process::id()));
        std::fs::create_dir_all(&tmp).unwrap();
        assert!(std::panic::catch_unwind(|| validate_isolated_payload(&tmp)).is_err());
        std::fs::write(tmp.join(".alas-launcher-test-root"), "disposable-alas-payload\n").unwrap();
        assert_eq!(validate_isolated_payload(&tmp), tmp.canonicalize().unwrap());
        std::fs::remove_dir_all(tmp).unwrap();
    }
    /// Isolated test port — NEVER 22267 (a user's live backend may be there).
    const TEST_PORT: u16 = 22367;
    /// The live backend port, probed read-only to prove we never touched it.
    const LIVE_PORT: u16 = 22267;
    /// Budget for the webui to boot after spawn.
    const BOOT_TIMEOUT: Duration = Duration::from_secs(90);
    /// Budget for the scheduler child to appear after Start (todo 7: <=20s).
    const START_TIMEOUT: Duration = Duration::from_secs(20);
    /// Budget for the scheduler child to disappear after Stop (todo 7: <=10s).
    const STOP_TIMEOUT: Duration = Duration::from_secs(10);

    /// Mirror of src/setup.rs `prepend_path_to_env`.
    fn prepend_path(key: &str, path: &Path) {
        let mut paths = vec![path.to_path_buf()];
        if let Some(old) = std::env::var_os(key) {
            paths.extend(std::env::split_paths(&old));
        }
        std::env::set_var(key, std::env::join_paths(paths).unwrap());
    }

    /// Mirror src/setup.rs setup_environment (PATH prepend order) (unix `setup_environment`): cwd becomes
    /// the payload dir and PATH/LD_LIBRARY_PATH gain the toolkit entries.
    fn setup_payload_env(payload: &Path) {
        std::env::set_current_dir(payload).expect("set cwd to payload");
        prepend_path(
            "PATH",
            &payload.join("toolkit").join("libexec").join("git-core"),
        );
        prepend_path("PATH", &payload.join("toolkit").join("bin"));
        prepend_path("PATH", &payload.join(".venv").join("bin"));
        prepend_path("LD_LIBRARY_PATH", &payload.join("toolkit").join("lib"));
    }

    /// `Deploy.Update.EnableReload` from config/deploy.yaml (true when
    /// missing — the ALAS default): decides which process is the uvicorn.
    /// Kept as a payload-path mirror (QA runs against an arbitrary installed
    /// payload, not the launcher cwd) but the traversal itself is delegated
    /// to the shared `deploy_config` module so the mirror cannot drift.
    fn deploy_enable_reload(payload: &Path) -> bool {
        std::fs::read_to_string(payload.join("config").join("deploy.yaml"))
            .ok()
            .and_then(|s| serde_yaml::from_str::<serde_json::Value>(&s).ok())
            .map(|c| crate::deploy_config::DeployConfig::from_value(Some(&c)).enable_reload())
            .unwrap_or(true)
    }

    /// The multiprocessing resource_tracker child, excluded from the count
    /// (present in BOTH tree shapes; tray.rs `is_resource_tracker`).
    fn is_resource_tracker(p: &sysinfo::Process) -> bool {
        p.cmd()
            .iter()
            .any(|c| c.to_string_lossy().contains("multiprocessing.resource_tracker"))
    }

    /// The todo-3 discriminator, mirrored from tray.rs
    /// `uvicorn_alive_child_count`: alive non-zombie non-resource-tracker
    /// children of the uvicorn process. 0 when the backend is gone
    /// (conservative — scheduler shown stopped).
    fn scheduler_child_count(backend_pid: u32, enable_reload: bool) -> usize {
        let mut sys = sysinfo::System::new_all();
        sys.refresh_processes(sysinfo::ProcessesToUpdate::All, true);
        let uvicorn_pid = if enable_reload {
            sys.processes()
                .values()
                .find(|p| {
                    p.parent().map(|q| q.as_u32()) == Some(backend_pid) && !is_resource_tracker(p)
                })
                .map(|p| p.pid())
        } else {
            Some(sysinfo::Pid::from_u32(backend_pid))
        };
        let Some(uvicorn_pid) = uvicorn_pid else {
            return 0;
        };
        sys.processes()
            .values()
            .filter(|p| p.parent() == Some(uvicorn_pid))
            .filter(|p| p.status() != sysinfo::ProcessStatus::Zombie)
            .filter(|p| !is_resource_tracker(p))
            .count()
    }

    fn port_open(port: u16) -> bool {
        let addr = SocketAddr::new(Ipv4Addr::LOCALHOST.into(), port);
        TcpStream::connect_timeout(&addr, Duration::from_millis(200)).is_ok()
    }

    /// HTTP status code of `GET /`; -1 when the port is not serving HTTP.
    fn webui_status(port: u16) -> i32 {
        let addr = SocketAddr::new(Ipv4Addr::LOCALHOST.into(), port);
        let Ok(mut stream) = TcpStream::connect_timeout(&addr, Duration::from_millis(500)) else {
            return -1;
        };
        let _ = stream.set_read_timeout(Some(Duration::from_secs(2)));
        let _ = stream.write_all(b"GET / HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n");
        let mut buf = [0u8; 64];
        let Ok(n) = stream.read(&mut buf) else {
            return -1;
        };
        String::from_utf8_lossy(&buf[..n])
            .split_whitespace()
            .nth(1)
            .and_then(|c| c.parse::<i32>().ok())
            .unwrap_or(-1)
    }

    /// Poll `cond` every 500ms until it holds or `timeout` elapses.
    fn wait_for(timeout: Duration, mut cond: impl FnMut() -> bool) -> bool {
        let deadline = Instant::now() + timeout;
        loop {
            if cond() {
                return true;
            }
            if Instant::now() >= deadline {
                return false;
            }
            std::thread::sleep(Duration::from_millis(500));
        }
    }

    /// Poll the discriminator, printing each observation, until `pred`
    /// holds or `timeout` elapses. Returns the last observed count.
    fn wait_scheduler_count(
        what: &str,
        backend_pid: u32,
        reload: bool,
        timeout: Duration,
        pred: impl Fn(usize) -> bool,
    ) -> usize {
        let deadline = Instant::now() + timeout;
        loop {
            let count = scheduler_child_count(backend_pid, reload);
            eprintln!("  [{what}] scheduler child count = {count}");
            if pred(count) || Instant::now() >= deadline {
                return count;
            }
            std::thread::sleep(Duration::from_millis(500));
        }
    }

    /// Poll `api_instances` for the named instance until its state satisfies
    /// `pred` or `timeout` elapses. Returns the last observed state (-1 when
    /// the API never returned the instance).
    fn wait_instance_state(
        what: &str,
        port: u16,
        name: &str,
        timeout: Duration,
        pred: impl Fn(u8) -> bool,
    ) -> i32 {
        let deadline = Instant::now() + timeout;
        let mut last: i32 = -1;
        loop {
            let list = api_instances(port);
            match list {
                Ok(list) => {
                    if let Some(inst) = list.iter().find(|i| i.name == name) {
                        last = i32::from(inst.state);
                        eprintln!("  [{what}] instance state = {last}");
                        if pred(inst.state) {
                            return last;
                        }
                    } else {
                        eprintln!("  [{what}] instance '{name}' not in API list");
                    }
                }
                Err(e) => eprintln!("  [{what}] api_instances error: {e}"),
            }
            if Instant::now() >= deadline {
                return last;
            }
            std::thread::sleep(Duration::from_millis(500));
        }
    }

    /// Owns exactly one test process group; never reuses an occupied port
    /// and never uses a process-name/port-wide pkill fallback.
    struct BackendGuard {
        child: Child,
        pgid: i32,
    }

    impl Drop for BackendGuard {
        fn drop(&mut self) {
            let _ = nix::sys::signal::killpg(
                nix::unistd::Pid::from_raw(self.pgid),
                nix::sys::signal::Signal::SIGTERM,
            );
            let deadline = Instant::now() + Duration::from_secs(3);
            while Instant::now() < deadline {
                if self.child.try_wait().ok().flatten().is_some() {
                    break;
                }
                std::thread::sleep(Duration::from_millis(100));
            }
            // Also terminate descendants if the leader exited first.
            let _ = nix::sys::signal::killpg(
                nix::unistd::Pid::from_raw(self.pgid),
                nix::sys::signal::Signal::SIGKILL,
            );
            let _ = self.child.wait();
        }
    }

    fn spawn_backend(payload: &Path) -> BackendGuard {
        assert!(!port_open(TEST_PORT), "test port {TEST_PORT} is occupied; refusing reuse");
        let python = [payload.join(".venv/bin/python"), payload.join("toolkit/bin/python")]
            .into_iter().find(|path| path.exists()).expect("payload Python missing");
        let mut cmd = Command::new(python);
        if payload.join("gui.py").exists() {
            cmd.arg("gui.py");
        } else {
            cmd.args(["-m", "module.cli", "run", "web"]);
            cmd.arg("--no-open");
        }
        cmd.args(["--host", "127.0.0.1", "--port", &TEST_PORT.to_string()]);
        cmd.current_dir(payload);
        cmd.process_group(0);
        let log = std::fs::File::create(payload.join("integration-backend.log")).unwrap();
        cmd.stdout(log.try_clone().unwrap()).stderr(log);
        let child = cmd.spawn().expect("failed to spawn the ALAS backend");
        let pid = child.id();
        eprintln!("spawned backend pid {pid} on port {TEST_PORT} (own process group)");
        BackendGuard { child, pgid: pid as i32 }
    }

    /// End-to-end scheduler control against the real payload on an isolated
    /// port: apply the control API patch -> spawn backend -> control API
    /// instances/start/stop -> scheduler child count + state assertions.
    /// Env mirrors the app (cwd = isolated payload, venv/toolkit PATH).
    #[test]
    #[ignore]
    fn api_roundtrip_real_payload() {
        let isolated = isolated_payload();
        let payload = isolated.as_path();
        assert!(!port_open(TEST_PORT), "test port occupied; refusing to patch or reuse a running payload");
        eprintln!("=== api_roundtrip_real_payload: isolated payload at {}", payload.display());
        eprintln!(
            "live backend ({LIVE_PORT}) listening before test = {}",
            port_open(LIVE_PORT)
        );

        // 1. Apply the control API patch (idempotent, anchor-verified). This
        //    is the production behavior — the launcher patches the real
        //    payload; the test exercises the same path. AnchorMismatch ->
        //    degraded mode -> the API cannot exist -> skip (documented).
        let init_path = payload
            .join("module")
            .join("webui")
            .join("api")
            .join("__init__.py");
        let control_path = payload.join("module").join("webui").join("control_api.py");
        let before = std::fs::read_to_string(&init_path).unwrap_or_default();
        eprintln!(
            "api/__init__.py patched marker before apply = {}",
            crate::patch::is_already_patched(&before)
        );
        match crate::patch::apply_patch(payload) {
            Ok(crate::patch::PatchOutcome::Applied) => {
                eprintln!("patch applied (fresh)");
            }
            Ok(crate::patch::PatchOutcome::AlreadyApplied) => {
                eprintln!("patch already applied (idempotent)");
            }
            Ok(crate::patch::PatchOutcome::AnchorMismatch) => {
                panic!("patch anchor mismatch in isolated real payload");
            }
            Err(e) => {
                panic!("apply_patch failed against real payload: {e:#}");
            }
        }
        // Idempotency + marker uniqueness on the real payload (F5).
        let second = crate::patch::apply_patch(payload).expect("second apply");
        assert_eq!(
            second,
            crate::patch::PatchOutcome::AlreadyApplied,
            "second apply must be AlreadyApplied"
        );
        let init_after = std::fs::read_to_string(&init_path).expect("read patched api/__init__.py");
        assert!(
            crate::patch::is_already_patched(&init_after),
            "marker missing after apply"
        );
        assert_eq!(
            init_after.matches(crate::patch::MARKER).count(),
            1,
            "marker must be unique (no double injection)"
        );
        assert!(control_path.exists(), "control_api.py missing after apply");
        eprintln!("patch idempotent: second apply AlreadyApplied, marker unique, control_api.py present");

        // Exercise upgrade and a failed write/recovery on real payload files,
        // before importing them into the backend. Nothing is mocked here.
        let importer = std::fs::read_to_string(&init_path).unwrap();
        std::fs::write(&control_path, "PROTOCOL_VERSION = 1\n# stale launcher module\n").unwrap();
        let blocked = control_path.with_extension("tmp");
        std::fs::create_dir(&blocked).unwrap();
        assert!(crate::patch::apply_patch(payload).is_err());
        assert!(crate::patch::patch_failed());
        assert!(std::fs::read_to_string(&control_path).unwrap().contains("PROTOCOL_VERSION = 1"));
        std::fs::remove_dir(&blocked).unwrap();
        assert_eq!(crate::patch::apply_patch(payload).unwrap(), crate::patch::PatchOutcome::Applied);
        assert!(!crate::patch::patch_failed());
        assert_eq!(std::fs::read_to_string(&init_path).unwrap(), importer);
        eprintln!("real payload: old module upgrade + write failure recovery verified");

        setup_payload_env(payload);
        let reload = deploy_enable_reload(payload);
        eprintln!("Deploy.Update.EnableReload = {reload}");

        let guard = spawn_backend(payload);
        let backend_pid = guard.child.id();
        eprintln!("backend pid = {backend_pid}");

        assert!(
            wait_for(BOOT_TIMEOUT, || port_open(TEST_PORT)),
            "webui did not open port {TEST_PORT} within {BOOT_TIMEOUT:?}"
        );
        assert_eq!(webui_status(TEST_PORT), 200, "webui not serving HTTP 200");
        eprintln!("webui up on {TEST_PORT}: HTTP 200");
        assert_eq!(api_protocol(TEST_PORT).unwrap().version, EXPECTED_PROTOCOL_VERSION);
        run_protocol_handshake(TEST_PORT);
        assert!(!protocol_mismatch());
        eprintln!("upgraded control API protocol handshake: v{EXPECTED_PROTOCOL_VERSION}");

        // 3. instances: non-empty, contains "alas", state is a known value.
        assert!(
            wait_for(BOOT_TIMEOUT, || !api_instances(TEST_PORT)
                .map(|l| l.is_empty())
                .unwrap_or(true)),
            "api_instances never returned a non-empty list"
        );
        let instances = api_instances(TEST_PORT).expect("api_instances failed");
        assert!(!instances.is_empty(), "instances list is empty");
        let alas = instances
            .iter()
            .find(|i| i.name == "alas")
            .unwrap_or_else(|| panic!("'alas' missing from instances: {instances:?}"));
        assert!(
            (1..=4).contains(&alas.state),
            "instance state {} outside {{1,2,3,4}}",
            alas.state
        );
        eprintln!("instances: {instances:?} (state {})", alas.state);

        // Settle on the baseline (Manager-only) count before starting, so a
        // transient startup child can never satisfy the Start check.
        assert!(
            wait_for(Duration::from_secs(30), || {
                scheduler_child_count(backend_pid, reload) <= 1
            }),
            "scheduler child count never settled to baseline"
        );
        let baseline = scheduler_child_count(backend_pid, reload);
        eprintln!("baseline scheduler child count = {baseline}");

        // ---- START ----
        // start() is async: the response may still show the pre-start state,
        // so poll for state == 1 (Round-1 SHOULD-FIX) AND count == baseline+1.
        eprintln!("api_scheduler_start(\"alas\")");
        let started_state = api_scheduler_start(TEST_PORT, "alas")
            .expect("api_scheduler_start failed")
            .state;
        eprintln!("start response state = {started_state} (async; polling…)");
        let polled = wait_instance_state(
            "after Start",
            TEST_PORT,
            "alas",
            START_TIMEOUT,
            |state| state == 1,
        );
        assert_eq!(
            polled, 1,
            "scheduler must reach state 1 after Start (polled; last = {polled})"
        );
        let started = wait_scheduler_count(
            "after Start",
            backend_pid,
            reload,
            START_TIMEOUT,
            |count| count == baseline + 1,
        );
        assert_eq!(
            started,
            baseline + 1,
            "exactly one scheduler child must appear after Start; count {started} (a double spawn would show {})",
            baseline + 2,
        );
        assert_eq!(
            webui_status(TEST_PORT),
            200,
            "webui died while scheduler running"
        );
        eprintln!("scheduler STARTED: state 1, child count {started} (baseline {baseline} + 1), webui still 200");

        // ---- STOP ----
        eprintln!("api_scheduler_stop(\"alas\")");
        let stopped_state = api_scheduler_stop(TEST_PORT, "alas")
            .expect("api_scheduler_stop failed")
            .state;
        eprintln!("stop response state = {stopped_state} (async; polling…)");
        let stopped = wait_scheduler_count(
            "after Stop",
            backend_pid,
            reload,
            STOP_TIMEOUT,
            |count| count == baseline,
        );
        assert_eq!(
            stopped,
            baseline,
            "scheduler child count must return to the pre-Start baseline; count {stopped}"
        );
        let polled_stop = wait_instance_state(
            "after Stop",
            TEST_PORT,
            "alas",
            STOP_TIMEOUT,
            |state| state == 2,
        );
        assert_eq!(
            polled_stop, 2,
            "scheduler must reach state 2 (stopped) after Stop; last = {polled_stop}"
        );
        assert_eq!(webui_status(TEST_PORT), 200, "webui died after scheduler stop");
        eprintln!("scheduler STOPPED: child count {stopped}, state {polled_stop}, webui still 200");
        eprintln!(
            "live backend ({LIVE_PORT}) still listening = {}",
            port_open(LIVE_PORT)
        );

        drop(guard);
        std::thread::sleep(Duration::from_millis(300));
        assert!(
            !port_open(TEST_PORT),
            "port {TEST_PORT} still open after guard cleanup"
        );
        eprintln!(
            "cleanup verified: port {TEST_PORT} closed; live {LIVE_PORT} intact = {}",
            port_open(LIVE_PORT)
        );
    }
}
