//! The Mac app's own socket, spoken the way `scripts/termio` speaks it: one-line
//! JSON requests over `~/Library/Application Support/<channel dir>/app.sock`, with
//! the shell client's exact request shape, error taxonomy, and exit-code
//! semantics. This module exists so the Rust client can replace the script
//! wholesale at parity; verbs migrate off this socket onto the daemon's
//! framed protocol one at a time (unify-server-plane Stage 10), and each
//! migrated verb stops calling into here.

use crate::channel::Channel;
use std::io::{Read, Write};
use std::os::unix::fs::FileTypeExt;
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

/// How a one-shot request ended. `Timeout` is `--wait`'s "still running"
/// outcome, exit code 3 — distinct from success and from hard errors so
/// scripts can branch without parsing.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Outcome {
    Ok,
    Error,
    Timeout,
}

/// The name this socket carried before it was named for the process that binds it.
/// An app older than that rename answers only here. Delete this and `resolve_in`'s
/// second branch once the rename has shipped in a release: from then on every
/// installed app binds `app.sock`, since the app rewrites its own CLI copy on launch
/// and Sparkle keeps the app current.
const LEGACY_SOCKET_NAME: &str = "session-control.sock";

pub fn socket_path(channel: &Channel) -> PathBuf {
    let home = std::env::var_os("HOME").unwrap_or_default();
    resolve_in(
        &PathBuf::from(home)
            .join("Library/Application Support")
            .join(&channel.support_dir_name),
    )
}

/// Prefer the current name, but fall back rather than fail: this client ships ahead
/// of the app it drives (a checkout on `$PATH`, a dev build talking to a released
/// app), so a missing `app.sock` means an older app, not a missing one. With neither
/// present the current name is returned, so the connect error names the path a
/// current app would have bound.
fn resolve_in(dir: &Path) -> PathBuf {
    let current = dir.join("app.sock");
    if is_socket(&current) {
        return current;
    }
    let legacy = dir.join(LEGACY_SOCKET_NAME);
    if is_socket(&legacy) {
        return legacy;
    }
    current
}

/// `[ -S ]`, which is what `scripts/termio` asks — not "does a path exist". A plain
/// file where a socket belongs is not an older app to fall back to, and the two
/// clients must answer that the same way or they report different paths.
fn is_socket(path: &Path) -> bool {
    std::fs::metadata(path)
        .map(|data| data.file_type().is_socket())
        .unwrap_or(false)
}

/// The one-shot read bound in seconds: `TERMIO_CLI_TIMEOUT`, default 15.
pub fn client_timeout() -> u64 {
    std::env::var("TERMIO_CLI_TIMEOUT")
        .ok()
        .and_then(|value| value.parse().ok())
        .unwrap_or(15)
}

/// Whether the caller set an explicit `TERMIO_CLI_TIMEOUT` — the escape
/// hatch that wins over the widened `--wait` read bound.
pub fn explicit_client_timeout() -> bool {
    std::env::var_os("TERMIO_CLI_TIMEOUT").is_some_and(|value| !value.is_empty())
}

/// JSON-escape a string for embedding in a request, byte-for-byte the shell
/// client's `json_escape`: backslashes, double quotes, tabs, and newlines.
/// ESC survives as a JSON `\u001b` escape — an escape sequence is exactly the kind of
/// keypress `send --no-enter` exists to deliver. Every other C0 byte
/// (carriage returns included) is stripped outright: they are never
/// intentional in a prompt, and one raw byte would make the whole request
/// undecodable. One trailing newline is dropped — the shell's awk join eats
/// it — while interior newlines survive as escapes.
pub fn json_escape(input: &str) -> String {
    let mut kept = String::with_capacity(input.len());
    for character in input.chars() {
        match character {
            '\\' => kept.push_str("\\\\"),
            '"' => kept.push_str("\\\""),
            '\t' => kept.push_str("\\t"),
            '\u{1b}' => kept.push_str("\\u001b"),
            '\n' => kept.push('\n'),
            '\u{00}'..='\u{1f}' => {}
            _ => kept.push(character),
        }
    }
    // The shell pipeline ends in awk joining records with \n, which eats
    // exactly one trailing newline from the input; every interior newline
    // survives as an escape.
    let kept = kept.strip_suffix('\n').unwrap_or(&kept);
    kept.replace('\n', "\\n")
}

/// Whether a token addresses a tab rather than prompt text: a tab link of
/// any channel (`termio:tab_…`), a tab id or a prefix of one, or a hex
/// termiod id or a prefix of 8 or more characters. Deliberately permissive —
/// an unknown address fails loudly as `not_found` on the server, whereas an
/// unrecognized one would silently become the first words of a prompt to a
/// freshly spawned agent.
pub fn is_address(token: &str) -> bool {
    if crate::tab::is_link_shaped(token) || crate::tab::prefix_of(token).is_some() {
        return true;
    }
    (8..=32).contains(&token.len()) && token.bytes().all(|byte| byte.is_ascii_hexdigit())
}

/// The one-line JSON control request shared by the one-shot and streaming
/// paths, in the shell client's exact field order. `extra` is raw JSON
/// (`"key":value`) appended verbatim, for the rare per-verb field that
/// doesn't earn a slot in every request.
pub fn build_request(op: &str, format: &str, target: &str, agent: &str, text: &str, extra: &str) -> String {
    // The wire field keeps its name; its value is the caller's tab id,
    // `TERMIO_TAB`, passed as it is for the app to decode. Tabs carried from
    // pre-#887 releases or started directly on termiod may only carry
    // `TERMIO_SESSION` (raw UUID) or `TERMIOD_SESSION_ID` (daemon hex id).
    let caller_session = ["TERMIO_TAB", "TERMIO_SESSION", "TERMIOD_SESSION_ID"]
        .into_iter()
        .find_map(|key| std::env::var(key).ok().filter(|value| !value.is_empty()))
        .unwrap_or_default();
    // $PWD the way a shell provides it: the inherited logical path when it
    // still names the current directory (sh validates this at startup), the
    // physical path otherwise.
    let physical = std::env::current_dir().ok();
    let caller_cwd = std::env::var("PWD")
        .ok()
        .filter(|value| !value.is_empty())
        .filter(|value| std::fs::canonicalize(value).ok() == physical)
        .or_else(|| physical.map(|directory| directory.display().to_string()))
        .unwrap_or_default();
    let mut request = format!(
        "{{\"op\":\"{op}\",\"format\":\"{format}\",\"caller_session\":\"{}\",\"caller_cwd\":\"{}\",\"target\":\"{}\",\"agent\":\"{}\",\"text\":\"{}\"",
        json_escape(&caller_session),
        json_escape(&caller_cwd),
        json_escape(target),
        json_escape(agent),
        json_escape(text),
    );
    if !extra.is_empty() {
        request.push(',');
        request.push_str(extra);
    }
    request.push('}');
    request
}

/// The shell client's pre-flight: `tab` and `notify` refuse before
/// building a request when there is no control socket at all.
pub fn require_socket(channel: &Channel) -> PathBuf {
    let socket = socket_path(channel);
    let is_socket = std::fs::metadata(&socket)
        .map(|metadata| std::os::unix::fs::FileTypeExt::is_socket(&metadata.file_type()))
        .unwrap_or(false);
    if !is_socket {
        eprintln!(
            "termio: app is not running (no control socket at {})",
            socket.display()
        );
        std::process::exit(1);
    }
    socket
}

/// One request/response round-trip: prints the app's reply and reports the
/// outcome through the return value so callers surface it as an exit code —
/// agents check `$?`, not prose. An empty reply is a hard error, never a
/// silent success: a control CLI must fail loud.
pub fn request_once(
    channel: &Channel,
    timeout_seconds: u64,
    op: &str,
    format: &str,
    target: &str,
    agent: &str,
    text: &str,
    extra: &str,
) -> Outcome {
    let reply = request_reply(channel, timeout_seconds, op, format, target, agent, text, extra);
    finish(reply, format, extra)
}

/// What came back from one request to the app.
pub enum Reply {
    /// The app's reply, unprinted.
    Answered(String),
    /// No app: there is no socket file, or the file refused the connection
    /// and the app is not a running process (it quit and left the file). The
    /// request reached no one, so another owner may act instead. Unprinted;
    /// `finish` reports it. A refusal while the app runs is a busy app, whose
    /// backlog is full, and stays an error.
    NoApp(PathBuf, std::io::ErrorKind),
    /// Any other failure, already reported on stderr.
    Failed,
}

/// One request to the app. Failures other than an absent app are reported
/// here, on stderr.
pub fn request_reply(
    channel: &Channel,
    timeout_seconds: u64,
    op: &str,
    format: &str,
    target: &str,
    agent: &str,
    text: &str,
    extra: &str,
) -> Reply {
    let socket = socket_path(channel);
    let request = build_request(op, format, target, agent, text, extra);
    let response = exchange(&socket, &request, timeout_seconds);
    let response = match response {
        Ok(bytes) => bytes,
        // Only a connect fails these ways, so the request reached no one.
        Err(error)
            if error.kind() == std::io::ErrorKind::NotFound
                || (error.kind() == std::io::ErrorKind::ConnectionRefused
                    && !has_listener(&socket)) =>
        {
            return Reply::NoApp(socket, error.kind());
        }
        Err(error) if error.kind() == std::io::ErrorKind::ConnectionRefused => {
            eprintln!(
                "termio: the app refused the connection to {} — it is running but busy; try again",
                socket.display()
            );
            return Reply::Failed;
        }
        Err(error) => {
            // A refused connect and a live-but-silent app are different
            // failures with different fixes: EPERM is a sandbox denying this
            // process, not a stale socket, and "restart termio" sends that
            // reader the wrong way.
            match error.kind() {
                std::io::ErrorKind::PermissionDenied => eprintln!(
                    "termio: the OS denied the connection to {} — this process is likely sandboxed (Codex workspace-write blocks unix sockets); termio itself is fine and restarting it will not help — run the command outside the sandbox",
                    socket.display()
                ),
                std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut => eprintln!(
                    "termio: no reply from the app within {timeout_seconds}s — it may be busy or wedged; check the app, or raise TERMIO_CLI_TIMEOUT"
                ),
                _ => eprintln!("termio: the app's socket at {} failed: {error}", socket.display()),
            }
            return Reply::Failed;
        }
    };
    let response = String::from_utf8_lossy(&response);
    let response = response.trim_end_matches('\n');
    if response.is_empty() {
        eprintln!(
            "termio: no reply from the app within {timeout_seconds}s — it may be busy or wedged; check the app, or raise TERMIO_CLI_TIMEOUT"
        );
        return Reply::Failed;
    }
    Reply::Answered(response.to_string())
}

/// Whether a process holds the socket at `socket` by its path. A refused
/// connect means either a socket file the app left behind when it quit, or a
/// live app whose backlog is full. Only the second has a holder: the path
/// names the app's listening socket and the connections it accepted, never a
/// client's end. `lsof` matches the path as it was bound, so both the path
/// and its canonical form are asked. Never true where `lsof` is missing.
pub fn has_listener(socket: &Path) -> bool {
    let held = |path: &Path| {
        std::process::Command::new("lsof")
            .arg("-t")
            .arg(path)
            .stderr(std::process::Stdio::null())
            .output()
            .map(|found| found.status.success() && !found.stdout.trim_ascii().is_empty())
            .unwrap_or(false)
    };
    held(socket)
        || std::fs::canonicalize(socket)
            .ok()
            .filter(|canonical| canonical != socket)
            .is_some_and(|canonical| held(&canonical))
}

/// Prints a reply from `request_reply` and turns it into the outcome the exit
/// code reports.
pub fn finish(reply: Reply, format: &str, extra: &str) -> Outcome {
    let response = match reply {
        Reply::Answered(response) => response,
        Reply::NoApp(socket, kind) => {
            if kind == std::io::ErrorKind::NotFound {
                eprintln!("termio: app is not running (no control socket at {})", socket.display());
            } else {
                eprintln!(
                    "termio: nothing is listening at {} (connection refused) — the socket file outlived the app that made it; restart termio",
                    socket.display()
                );
            }
            // A JSON caller reads stdout only, so it gets the error contract.
            if format == "json" {
                println!(
                    "{}",
                    serde_json::json!({
                        "ok": false,
                        "error": "needs_app",
                        "message": "this needs the Termio app, and it is not running",
                        "schema_version": 1,
                    })
                );
            }
            return Outcome::Error;
        }
        Reply::Failed => return Outcome::Error,
    };
    println!("{response}");
    if response.starts_with("error:") || response.contains("\"ok\":false") {
        return Outcome::Error;
    }
    // A --wait that expired is its own outcome, on its own exit code (3).
    // JSON mode keys off the contract field, text mode off the headline;
    // both checks are scoped to wait requests (never `read`, whose payload
    // is an arbitrary screen) so no other reply can trip them.
    if extra.contains("\"wait\":true") {
        if format == "json" {
            if response.contains("\"timed_out\":true") {
                return Outcome::Timeout;
            }
        } else if response.lines().next().unwrap_or("").contains("— timed out") {
            return Outcome::Timeout;
        }
    }
    Outcome::Ok
}

fn exchange(socket: &std::path::Path, request: &str, timeout_seconds: u64) -> std::io::Result<Vec<u8>> {
    let mut stream = UnixStream::connect(socket)?;
    let timeout = Duration::from_secs(timeout_seconds);
    // Both timeouts are armed before the request goes out, and never again:
    // once the app has replied and closed its end, macOS refuses setsockopt
    // on the socket (EINVAL) even though the reply is still readable — so a
    // per-read re-arm would turn every fast reply into a phantom failure.
    stream.set_write_timeout(Some(timeout))?;
    stream.set_read_timeout(Some(timeout))?;
    stream.write_all(request.as_bytes())?;
    let deadline = Instant::now() + timeout;
    let mut response = Vec::new();
    let mut buffer = [0u8; 16 * 1024];
    loop {
        match stream.read(&mut buffer) {
            Ok(0) => break,
            Ok(count) => {
                response.extend_from_slice(&buffer[..count]);
                if Instant::now() >= deadline {
                    break;
                }
            }
            Err(error)
                if error.kind() == std::io::ErrorKind::WouldBlock
                    || error.kind() == std::io::ErrorKind::TimedOut =>
            {
                if response.is_empty() {
                    return Err(std::io::ErrorKind::TimedOut.into());
                }
                break;
            }
            Err(error) => return Err(error),
        }
    }
    Ok(response)
}

/// Streaming: the app holds the connection open and pushes one line per
/// scoped status transition until interrupted. No read bound here — watch
/// is *supposed* to sit open, and its liveness signal is the app's 30s
/// heartbeat line in `--json` mode. Returns the exit code: an immediate
/// error reply is 1; the stream reaching EOF means the *app* closed it —
/// 2, "termio died", the case to escalate. Ctrl-C is handled by the caller
/// installing a handler that exits 0 (the normal end of supervision).
pub fn watch(channel: &Channel, format: &str, states: &str, extra: &str) -> i32 {
    let socket = socket_path(channel);
    let request = build_request("watch", format, "", "", states, extra);
    let mut stream = match UnixStream::connect(&socket) {
        Ok(stream) => stream,
        Err(_) => return 2,
    };
    if stream.write_all(request.as_bytes()).is_err() {
        return 2;
    }
    // First line via the shell's `read` semantics: a line is only a line
    // once its newline arrives — an unterminated EOF fragment is not
    // printed, and the stream still counts as closed by the app (2). The
    // rest streams raw like `cat`, flushed per line so a supervisor sees
    // events as they happen, with an unterminated final fragment passed
    // through byte-for-byte.
    let mut reader = std::io::BufReader::new(stream);
    let mut stdout = std::io::stdout();
    let mut line: Vec<u8> = Vec::new();
    use std::io::BufRead;
    if reader.read_until(b'\n', &mut line).unwrap_or(0) == 0 || !line.ends_with(b"\n") {
        return 2;
    }
    let _ = stdout.write_all(&line);
    let _ = stdout.flush();
    let first_line = String::from_utf8_lossy(&line);
    if first_line.starts_with("error:") || first_line.contains("\"ok\":false") {
        return 1;
    }
    loop {
        line.clear();
        match reader.read_until(b'\n', &mut line) {
            Ok(0) => break,
            Ok(_) => {
                let _ = stdout.write_all(&line);
                let _ = stdout.flush();
            }
            Err(_) => break,
        }
    }
    2
}

#[cfg(test)]
mod tests {
    use super::*;

    fn bind(path: &std::path::Path) {
        std::os::unix::net::UnixListener::bind(path).expect("bind");
    }

    fn scratch(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "termiod-app-socket-{name}-{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).expect("scratch dir");
        dir
    }

    #[test]
    fn prefers_the_current_socket_name() {
        let dir = scratch("current");
        bind(&dir.join("app.sock"));
        bind(&dir.join("session-control.sock"));
        assert_eq!(resolve_in(&dir), dir.join("app.sock"));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn falls_back_to_the_pre_rename_name_for_an_older_app() {
        let dir = scratch("legacy");
        bind(&dir.join("session-control.sock"));
        assert_eq!(resolve_in(&dir), dir.join("session-control.sock"));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_plain_file_is_not_an_older_app() {
        let dir = scratch("plain");
        std::fs::write(dir.join("session-control.sock"), b"").unwrap();
        assert_eq!(resolve_in(&dir), dir.join("app.sock"));
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    #[cfg(target_os = "macos")]
    fn only_a_bound_listener_counts() {
        let directory = std::env::temp_dir().join(format!("termio-listener-{}", std::process::id()));
        std::fs::create_dir_all(&directory).unwrap();
        let path = directory.join("app.sock");
        let _ = std::fs::remove_file(&path);
        let listener = std::os::unix::net::UnixListener::bind(&path).unwrap();
        assert!(has_listener(&path));
        drop(listener);
        assert!(!has_listener(&path), "a socket file outlived its listener");
        let _ = std::fs::remove_dir_all(&directory);
    }

    #[test]
    fn names_the_current_socket_when_no_app_is_running() {
        let dir = scratch("absent");
        assert_eq!(resolve_in(&dir), dir.join("app.sock"));
        let _ = std::fs::remove_dir_all(&dir);
    }

    use super::*;

    #[test]
    fn escaping_matches_the_shell_clients_rules() {
        assert_eq!(json_escape(r#"a\b"c"#), r#"a\\b\"c"#);
        assert_eq!(json_escape("a\tb"), r"a\tb");
        assert_eq!(json_escape("a\nb"), r"a\nb");
        assert_eq!(json_escape("a\u{1b}[A"), r"a\u001b[A");
        // Other C0 bytes — carriage returns included — are stripped outright.
        assert_eq!(json_escape("a\rb\u{07}c"), "abc");
        // awk's record join eats exactly one trailing newline.
        assert_eq!(json_escape("hello\n"), "hello");
        assert_eq!(json_escape("a\n\n"), r"a\n");
        assert_eq!(json_escape("\n"), "");
        assert_eq!(json_escape("a\nb\n"), r"a\nb");
    }

    #[test]
    fn addresses_are_tab_links_tab_ids_or_hex_ids() {
        assert!(is_address("termio:tab_01h2xcejqtf2nbrexx3vqjhp41"));
        assert!(is_address("termio-dev:tab_x"));
        assert!(is_address("tab_01h2xcejqtf2nbrexx3vqjhp41"));
        assert!(is_address("tab_01h2xcej"));
        assert!(is_address("a1b2c3d4e5"));
        assert!(is_address("DEADBEEF"));
        assert!(!is_address("fix the build"));
        assert!(!is_address("tab_01h2xce"));
        assert!(!is_address("deadbee"));
        assert!(!is_address("termio:tab_ has space"));
        assert!(!is_address("https://example.com"));
        assert!(!is_address("termio://session/8de0b387-485a-4016-8990-cbcbfff03199"));
        assert!(!is_address("8de0b387-485a-4016-8990-cbcbfff03199"));
    }

    #[test]
    fn requests_carry_the_shell_clients_field_order() {
        std::env::remove_var("TERMIO_TAB");
        std::env::remove_var("TERMIO_SESSION");
        std::env::remove_var("TERMIOD_SESSION_ID");
        // A PWD that does not name the actual cwd is distrusted, sh-style,
        // so the physical directory is what lands in caller_cwd.
        std::env::set_var("PWD", "/tmp/not-the-cwd");
        let physical = std::env::current_dir().unwrap().display().to_string();
        let request = build_request("send", "json", "tab_01h2xcej", "", "hi", "\"enter\":false");
        assert_eq!(
            request,
            format!(
                "{{\"op\":\"send\",\"format\":\"json\",\"caller_session\":\"\",\"caller_cwd\":\"{}\",\"target\":\"tab_01h2xcej\",\"agent\":\"\",\"text\":\"hi\",\"enter\":false}}",
                json_escape(&physical)
            )
        );

        std::env::set_var("TERMIOD_SESSION_ID", "bcb2cd4d");
        let with_daemon = build_request("list", "json", "", "", "", "");
        assert!(with_daemon.contains("\"caller_session\":\"bcb2cd4d\""), "{with_daemon}");
        std::env::set_var("TERMIO_SESSION", "1779E110-1244-4273-8B64-0423F766CC7D");
        let with_legacy = build_request("list", "json", "", "", "", "");
        assert!(
            with_legacy.contains("\"caller_session\":\"1779E110-1244-4273-8B64-0423F766CC7D\""),
            "{with_legacy}"
        );
        std::env::set_var("TERMIO_TAB", "tab_0qf7gh04j489srps044fvpdk3x");
        let with_tab = build_request("list", "json", "", "", "", "");
        assert!(
            with_tab.contains("\"caller_session\":\"tab_0qf7gh04j489srps044fvpdk3x\""),
            "{with_tab}"
        );
        std::env::remove_var("TERMIO_TAB");
        std::env::remove_var("TERMIO_SESSION");
        std::env::remove_var("TERMIOD_SESSION_ID");
    }
}
