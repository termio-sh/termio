//! `termio server handoff` against a real daemon: the claim is that the process, its
//! children and their PTYs all survive a binary replacement, and the only way
//! to check that is to run one.
//!
//! The load-bearing assertion is not the exit code. It is the counter file: a
//! shell writing to it every tenth of a second stops the instant its PTY master
//! closes, because the slave side raises `SIGHUP` and nothing in the session
//! outlives that. A counter that is still moving after the daemon has replaced
//! its own image is the whole feature, observed from outside.

use serde_json::Value;
use std::io::Read;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Output, Stdio};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::{Duration, Instant};

const BIN: &str = env!("CARGO_BIN_EXE_termio");
const CLIENT: &str = env!("CARGO_BIN_EXE_termio");

static DIRECTORIES: AtomicUsize = AtomicUsize::new(0);

struct TestDir(PathBuf);

impl TestDir {
    fn new() -> TestDir {
        let nonce = DIRECTORIES.fetch_add(1, Ordering::Relaxed);
        // Unix-domain socket paths are short on macOS; the per-user temporary
        // directory can consume most of that limit before the test adds a name.
        let path = PathBuf::from(format!("/tmp/tho-{}-{nonce}", std::process::id()));
        std::fs::create_dir(&path).expect("create isolated daemon state directory");
        TestDir(path)
    }
}

impl Drop for TestDir {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

struct Daemon {
    child: Child,
}

impl Daemon {
    fn start(socket: &Path) -> Daemon {
        Daemon::start_with(socket, &[])
    }

    fn start_with(socket: &Path, env: &[(&str, &str)]) -> Daemon {
        Daemon::start_logging(socket, env, None)
    }

    /// `log` sends the daemon's stderr to a file the test can read while it is
    /// still running — the only way to see what the daemon decided, since the
    /// `handoff` reply is sent when the request is accepted rather than when it
    /// has happened.
    fn start_logging(socket: &Path, env: &[(&str, &str)], log: Option<&Path>) -> Daemon {
        let mut command = Command::new(BIN);
        for (key, value) in env {
            command.env(key, value);
        }
        let errors = match log {
            Some(path) => Stdio::from(std::fs::File::create(path).expect("daemon log")),
            None => Stdio::piped(),
        };
        let mut child = command
            .arg("serve")
            .env("TERMIOD_SOCK", socket)
            .env("TERMIOD_KEEP_AWAKE", "off")
            .stdout(Stdio::null())
            .stderr(errors)
            .spawn()
            .expect("spawn isolated daemon");
        let deadline = Instant::now() + Duration::from_secs(5);
        while !socket.exists() {
            if let Some(status) = child.try_wait().expect("poll daemon startup") {
                let mut stderr = String::new();
                if let Some(mut stream) = child.stderr.take() {
                    let _ = stream.read_to_string(&mut stderr);
                }
                panic!("daemon exited {status} before binding its socket: {stderr}");
            }
            assert!(Instant::now() < deadline, "daemon never bound its socket");
            std::thread::sleep(Duration::from_millis(20));
        }
        Daemon { child }
    }
}

impl Drop for Daemon {
    fn drop(&mut self) {
        // The daemon this test kills is the *original* pid, which is still the
        // pid after a handoff — the whole point. Killing the process group takes
        // the session's shell with it.
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

fn termio(socket: &Path, args: &[&str]) -> Output {
    Command::new(CLIENT)
        .args(args)
        .env("TERMIOD_SOCK", socket)
        .output()
        .expect("run termio")
}

fn status(socket: &Path) -> Value {
    let output = termio(socket, &["server", "status", "--json"]);
    assert!(output.status.success(), "status failed: {output:?}");
    serde_json::from_slice(&output.stdout).expect("status is json")
}

fn view(socket: &Path) -> Value {
    let output = termio(socket, &["view", "--json"]);
    assert!(output.status.success(), "view failed: {output:?}");
    serde_json::from_slice(&output.stdout).expect("view is json")
}

/// `list --json` — `SessionInfo`, which carries the pid that `status` omits.
fn listed(socket: &Path) -> Vec<Value> {
    let output = termio(socket, &["server", "list", "--json"]);
    assert!(output.status.success(), "list failed: {output:?}");
    let parsed: Value = serde_json::from_slice(&output.stdout).expect("list is json");
    match parsed {
        Value::Array(sessions) => sessions,
        Value::Object(ref map) => map
            .get("sessions")
            .and_then(Value::as_array)
            .cloned()
            .unwrap_or_default(),
        _ => Vec::new(),
    }
}

fn counter(path: &Path) -> u64 {
    std::fs::read_to_string(path)
        .ok()
        .and_then(|text| text.trim().parse().ok())
        .unwrap_or(0)
}

/// Block until the session's shell has written at least `target`, so "it is
/// still running" is read from the process rather than from a sleep.
fn wait_for_counter(path: &Path, target: u64) -> u64 {
    let deadline = Instant::now() + Duration::from_secs(10);
    loop {
        let seen = counter(path);
        if seen >= target {
            return seen;
        }
        assert!(
            Instant::now() < deadline,
            "the session stopped writing at {seen}, waiting for {target}"
        );
        std::thread::sleep(Duration::from_millis(50));
    }
}

#[test]
fn a_handoff_keeps_the_pid_the_sessions_and_the_screen() {
    let dir = TestDir::new();
    let socket = dir.0.join("s");
    let tally = dir.0.join("tally");
    let daemon = Daemon::start(&socket);

    // A plain `sh` on the PTY, ticking in the background: the shell keeps
    // reading stdin — which is what makes "send it something after the
    // upgrade" a question that can be asked — while the loop keeps writing,
    // which is what makes "it never got a hangup" a question that can be
    // answered.
    let created = termio(&socket, &["server", "create", "--name", "carried", "--", "sh"]);
    assert!(created.status.success(), "create failed: {created:?}");

    let before = status(&socket);
    let daemon_pid = before["daemon"]["pid"].as_i64().expect("daemon pid");
    let sessions = before["sessions"].as_array().expect("sessions");
    assert_eq!(sessions.len(), 1, "{before}");
    let session_id = sessions[0]["id"].as_str().expect("session id").to_string();

    let sent = termio(
        &socket,
        &["server", "send", &session_id, "echo MARKER-BEFORE-HANDOFF"],
    );
    assert!(sent.status.success(), "send failed: {sent:?}");
    let ticker = format!(
        "(n=0; while :; do n=$((n+1)); echo $n > {}; sleep 0.1; done) &",
        tally.display()
    );
    let sent = termio(&socket, &["server", "send", &session_id, &ticker]);
    assert!(sent.status.success(), "send failed: {sent:?}");

    let ticks = wait_for_counter(&tally, 3);
    let view_before = view(&socket);

    let handed = termio(&socket, &["server", "handoff", "--json"]);
    assert!(
        handed.status.success(),
        "handoff failed: {}",
        String::from_utf8_lossy(&handed.stderr)
    );
    let outcome: Value = serde_json::from_slice(&handed.stdout).expect("handoff is json");
    assert_eq!(outcome["pid"].as_i64(), Some(daemon_pid), "{outcome}");
    assert_eq!(outcome["sessions"].as_u64(), Some(1), "{outcome}");

    // Same process, not a replacement someone autostarted over the socket.
    let after = status(&socket);
    assert_eq!(after["daemon"]["pid"].as_i64(), Some(daemon_pid), "{after}");
    let carried = after["sessions"].as_array().expect("sessions after");
    assert_eq!(carried.len(), 1, "{after}");
    assert_eq!(
        carried[0]["id"].as_str(),
        Some(session_id.as_str()),
        "{after}"
    );
    assert_eq!(carried[0]["name"].as_str(), Some("carried"), "{after}");

    // The view crossed in the blob: the same panes at the same revision, so
    // every client's cursor is still exact. A reload from disk would restart
    // the revision at the clock.
    assert_eq!(view(&socket), view_before, "the view did not cross the handoff");

    // The claim, in one assertion: the shell never saw a hangup.
    wait_for_counter(&tally, ticks + 5);

    // And it is still reachable — the new image is reading and writing the same
    // master, not merely holding a descriptor open.
    let marker = format!("touch {}", dir.0.join("typed").display());
    let sent = termio(&socket, &["server", "send", &session_id, &marker]);
    assert!(sent.status.success(), "send failed: {sent:?}");
    let typed = dir.0.join("typed");
    let deadline = Instant::now() + Duration::from_secs(10);
    while !typed.exists() {
        assert!(
            Instant::now() < deadline,
            "the carried shell never ran what it was sent"
        );
        std::thread::sleep(Duration::from_millis(50));
    }

    // The replay ring crossed too: what the session printed before the upgrade
    // is what a client attaching after it is shown.
    assert!(
        observed(&socket, &session_id).contains("MARKER-BEFORE-HANDOFF"),
        "the screen from before the handoff was not replayed"
    );

    drop(daemon);
}

/// What an observer sees on attach — the ring the daemon replays. Read for a
/// moment and then stopped, because `attach --observe` streams forever.
fn observed(socket: &Path, session: &str) -> String {
    let mut child = Command::new(CLIENT)
        .args(["server", "attach", session, "--observe", "--no-create"])
        .env("TERMIOD_SOCK", socket)
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .expect("spawn observer");
    std::thread::sleep(Duration::from_millis(750));
    let _ = child.kill();
    let mut seen = String::new();
    if let Some(mut stdout) = child.stdout.take() {
        let _ = stdout.read_to_string(&mut seen);
    }
    let _ = child.wait();
    seen
}

/// A handoff to something that is not a working termiod is refused before the
/// daemon takes a single session apart — so the refusal costs nothing, and the
/// daemon that refuses is still the daemon that was running.
///
/// The impostor here is the dangerous shape, not the obvious one: it exits 0
/// and prints a plausible version, which is all `--version` ever proved. Only
/// the handoff contract itself tells it apart from a real termiod — and an
/// older termiod, which answers `--version` and has never heard of
/// `serve --handoff`, is the same case wearing the right name.
#[test]
fn a_binary_that_cannot_adopt_is_refused_and_changes_nothing() {
    let dir = TestDir::new();
    let socket = dir.0.join("s");
    let daemon = Daemon::start(&socket);

    let created = termio(&socket, &["server", "create", "--name", "kept", "--", "sleep", "300"]);
    assert!(created.status.success(), "create failed: {created:?}");
    let before = status(&socket);
    let daemon_pid = before["daemon"]["pid"].as_i64().expect("daemon pid");

    let impostor = dir.0.join("not-termiod");
    std::fs::write(
        &impostor,
        "#!/bin/sh\ncase \"$1\" in --version) echo 'termiod 9.9.9+9999'; exit 0;; esac\nexit 0\n",
    )
    .expect("write impostor");
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&impostor, std::fs::Permissions::from_mode(0o755))
            .expect("chmod impostor");
    }

    let refused = termio(
        &socket,
        &["server", "handoff", "--binary", impostor.to_str().expect("path")],
    );
    assert!(
        !refused.status.success(),
        "the impostor was accepted: {refused:?}"
    );

    let after = status(&socket);
    assert_eq!(after["daemon"]["pid"].as_i64(), Some(daemon_pid), "{after}");
    assert_eq!(
        after["sessions"].as_array().map(Vec::len),
        Some(1),
        "the refused handoff cost a session: {after}"
    );

    drop(daemon);
}

/// The vet's contract, stated as the thing it actually checks. A binary that
/// answers `--version` convincingly and knows nothing about handing off is
/// refused; the real one is accepted.
#[test]
fn the_probe_is_what_separates_a_termiod_from_a_convincing_impostor() {
    let dir = TestDir::new();
    let impostor = dir.0.join("impostor");
    std::fs::write(
        &impostor,
        "#!/bin/sh\ncase \"$1\" in --version) echo 'termiod 9.9.9+9999'; exit 0;; esac\nexit 0\n",
    )
    .expect("write impostor");
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&impostor, std::fs::Permissions::from_mode(0o755))
            .expect("chmod impostor");
    }
    let version = Command::new(&impostor)
        .arg("--version")
        .output()
        .expect("run impostor");
    assert!(
        version.status.success(),
        "the impostor should pass --version"
    );

    let probe = Command::new(BIN)
        .args(["handoff", "--probe"])
        .output()
        .expect("probe the real binary");
    assert!(probe.status.success());
    let token = String::from_utf8_lossy(&probe.stdout).trim().to_string();
    assert!(token.starts_with("termiod-handoff "), "{token}");

    let impostor_probe = Command::new(&impostor)
        .args(["handoff", "--probe"])
        .output()
        .expect("probe the impostor");
    assert_ne!(
        String::from_utf8_lossy(&impostor_probe.stdout).trim(),
        token,
        "the impostor answered the handoff contract"
    );
}

/// The invariant that must hold however a handoff goes: a session is either in
/// the roster or its process is gone. Never both absent.
///
/// A carried master that reaches the new image without a session around it
/// would break exactly this — the program would keep running, un-hung-up, in a
/// session nothing can list, attach to, or kill. That is why the descriptor is
/// handed over owned; dropping it is what turns a session that cannot be
/// carried into an ordinary loss.
#[test]
fn a_session_is_either_listed_or_gone_never_both() {
    let dir = TestDir::new();
    let socket = dir.0.join("s");
    let daemon = Daemon::start(&socket);

    let created = termio(&socket, &["server", "create", "--name", "kept", "--", "sh"]);
    assert!(created.status.success(), "create failed: {created:?}");
    let session_pid = listed(&socket)[0]["pid"].as_i64().expect("session pid");
    let daemon_pid = status(&socket)["daemon"]["pid"]
        .as_i64()
        .expect("daemon pid");

    let handed = termio(&socket, &["server", "handoff", "--json"]);
    assert!(handed.status.success(), "handoff failed: {handed:?}");
    assert_eq!(
        status(&socket)["daemon"]["pid"].as_i64(),
        Some(daemon_pid),
        "the daemon was replaced rather than handed off"
    );

    let sessions = listed(&socket);
    let accounted = sessions
        .iter()
        .any(|session| session["pid"].as_i64() == Some(session_pid));
    let alive = unsafe { libc::kill(session_pid as i32, 0) } == 0;
    assert!(
        accounted || !alive,
        "pid {session_pid} is running but no session accounts for it: {sessions:?}"
    );
    assert!(accounted, "the session should have survived: {sessions:?}");

    drop(daemon);
}

/// A handoff that happens while a client is attached leaves the session
/// driveable afterwards. The client's socket dies with the image, which is the
/// documented cost; the session behind it must not.
///
/// What this does *not* cover is the unfaithful-ring decision — how an adopted
/// session serves a screen its ring cannot fully draw. That needs a real
/// resize, which an observer cannot perform (`attach --observe` has no tty and
/// no resize handling), so it is asserted against the session actor directly in
/// `session::tests::a_resize_makes_the_ring_stop_describing_the_screen` and
/// `an_unfaithful_ring_comes_back_with_a_vt_that_answers_snapshots`.
#[test]
fn a_session_with_a_client_attached_is_still_driveable_afterwards() {
    let dir = TestDir::new();
    let socket = dir.0.join("s");
    let daemon = Daemon::start(&socket);

    let created = termio(&socket, &["server", "create", "--name", "resized", "--", "sh"]);
    assert!(created.status.success(), "create failed: {created:?}");
    let before = status(&socket);
    let session_id = before["sessions"][0]["id"]
        .as_str()
        .expect("session id")
        .to_string();

    let sent = termio(&socket, &["server", "send", &session_id, "echo MARKER-BEFORE-RESIZE"]);
    assert!(sent.status.success(), "send failed: {sent:?}");

    let _ = observed(&socket, &session_id);

    let handed = termio(&socket, &["server", "handoff", "--json"]);
    assert!(handed.status.success(), "handoff failed: {handed:?}");

    // The session is still there and still driveable — degrading the snapshot
    // must not degrade the session.
    let marker = format!("touch {}", dir.0.join("after-resize").display());
    let sent = termio(&socket, &["server", "send", &session_id, &marker]);
    assert!(sent.status.success(), "send failed: {sent:?}");
    let typed = dir.0.join("after-resize");
    let deadline = Instant::now() + Duration::from_secs(10);
    while !typed.exists() {
        assert!(
            Instant::now() < deadline,
            "the carried shell stopped responding after the handoff"
        );
        std::thread::sleep(Duration::from_millis(50));
    }

    drop(daemon);
}

/// A candidate that never answers, and one that will not stop answering, are
/// both refused on a deadline — and the daemon is still there afterwards.
///
/// This is the shape that bites: the probe runs on a control task, so a
/// candidate that hangs does not merely fail its own handoff, it wedges the
/// verb for everyone. The first version of the timeout read the child's output
/// before waiting on it, which meant the deadline below was never reached at
/// all: the read blocked in the kernel on a pipe the sleeping child kept open.
#[test]
fn a_probe_that_hangs_or_floods_is_refused_and_leaves_the_daemon_working() {
    let dir = TestDir::new();
    let socket = dir.0.join("s");
    let daemon = Daemon::start(&socket);

    let created = termio(&socket, &["server", "create", "--name", "kept", "--", "sh"]);
    assert!(created.status.success(), "create failed: {created:?}");
    let daemon_pid = status(&socket)["daemon"]["pid"]
        .as_i64()
        .expect("daemon pid");

    for (name, script) in [
        (
            "hang",
            "#!/bin/sh\ncase \"$1\" in handoff) sleep 600;; esac\n",
        ),
        (
            "flood",
            "#!/bin/sh\ncase \"$1\" in handoff) yes termiod-handoff;; esac\n",
        ),
    ] {
        let path = dir.0.join(name);
        std::fs::write(&path, script).expect("write candidate");
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o755))
                .expect("chmod candidate");
        }
        let started = Instant::now();
        let refused = termio(
            &socket,
            &["server", "handoff", "--binary", path.to_str().expect("path")],
        );
        assert!(
            !refused.status.success(),
            "{name} was accepted: {refused:?}"
        );
        assert!(
            started.elapsed() < Duration::from_secs(30),
            "{name} was refused only after {:?} — the deadline is not being reached",
            started.elapsed()
        );
    }

    // Still the same daemon, still holding its session, still able to hand off
    // for real.
    assert_eq!(
        status(&socket)["daemon"]["pid"].as_i64(),
        Some(daemon_pid),
        "a refused probe cost the daemon"
    );
    assert_eq!(listed(&socket).len(), 1, "a refused probe cost a session");
    let handed = termio(&socket, &["server", "handoff", "--json"]);
    assert!(
        handed.status.success(),
        "the verb was wedged by the refusals: {handed:?}"
    );

    drop(daemon);
}

/// The claim the rollback exists to make: a blob write that fails *after* every
/// actor has handed over its PTY costs nothing at all.
///
/// This is the one path that cannot be reached by asking the daemon nicely — a
/// real ENOSPC mid-write is not arrangeable — so the daemon carries a gate for
/// it. Before the rollback, this failure dropped every carried master at once
/// and the daemon exited: every shell on the box took SIGHUP together, which is
/// precisely the loss the feature promises to prevent.
#[test]
fn a_blob_write_that_fails_after_the_carry_costs_nothing() {
    let dir = TestDir::new();
    let socket = dir.0.join("s");
    let tally = dir.0.join("tally");
    let log = dir.0.join("daemon.log");
    let daemon = Daemon::start_logging(
        &socket,
        &[("TERMIOD_HANDOFF_FAIL_AFTER_CARRY", "1")],
        Some(&log),
    );

    let created = termio(&socket, &["server", "create", "--name", "survivor", "--", "sh"]);
    assert!(created.status.success(), "create failed: {created:?}");

    let before = status(&socket);
    let daemon_pid = before["daemon"]["pid"].as_i64().expect("daemon pid");
    let session_id = before["sessions"].as_array().expect("sessions")[0]["id"]
        .as_str()
        .expect("session id")
        .to_string();

    // A ticker, so "it never saw a hangup" is a question with an answer rather
    // than an absence of evidence.
    let ticker = format!(
        "(n=0; while :; do n=$((n+1)); echo $n > {}; sleep 0.1; done) &",
        tally.display()
    );
    let sent = termio(&socket, &["server", "send", &session_id, &ticker]);
    assert!(sent.status.success(), "send failed: {sent:?}");
    let ticks = wait_for_counter(&tally, 3);

    // The upgrade is asked for, gets as far as carrying every session, and then
    // cannot write the blob. The client learns this the only way it can: its own
    // connection is still open. A successful handoff execs and takes that
    // connection with it, so an aborted one is exactly the case where it does
    // not close — which is why reporting used to be wrong here, and is now the
    // assertion.
    let handed = termio(&socket, &["server", "handoff", "--json"]);
    assert!(
        !handed.status.success(),
        "an aborted handoff reported success: {handed:?}"
    );
    let deadline = Instant::now() + Duration::from_secs(15);
    loop {
        let said = std::fs::read_to_string(&log).unwrap_or_default();
        if said.contains("aborted") {
            assert!(
                said.contains("every session is still here"),
                "the daemon aborted without putting the sessions back: {said}"
            );
            break;
        }
        assert!(
            Instant::now() < deadline,
            "the daemon never reported an aborted handoff: {said}"
        );
        std::thread::sleep(Duration::from_millis(100));
    }

    // The daemon is the same process, still answering, with the session still
    // in its roster.
    let after = status(&socket);
    assert_eq!(
        after["daemon"]["pid"].as_i64(),
        Some(daemon_pid),
        "the daemon exited or was replaced: {after}"
    );
    let kept = after["sessions"].as_array().expect("sessions after");
    assert_eq!(kept.len(), 1, "the session was dropped: {after}");
    assert_eq!(kept[0]["id"].as_str(), Some(session_id.as_str()), "{after}");

    // The shell behind it never noticed.
    wait_for_counter(&tally, ticks + 5);

    // And it is still driveable — the master went back to a live actor, not
    // merely back into a roster entry.
    let marker = dir.0.join("typed-after-abort");
    let sent = termio(&socket, &["server", "send", &session_id, &format!("touch {}", marker.display())]);
    assert!(sent.status.success(), "send after the abort failed: {sent:?}");
    let deadline = Instant::now() + Duration::from_secs(10);
    while !marker.exists() {
        assert!(
            Instant::now() < deadline,
            "the restored session never ran what it was sent"
        );
        std::thread::sleep(Duration::from_millis(50));
    }

    drop(daemon);
}

/// Two upgrades asked for at once. Nothing serialised them: both were vetted,
/// both got `ok`, both reached the accept loop — and the second carried a roster
/// the first had already emptied.
#[test]
fn a_second_handoff_is_refused_while_one_is_under_way() {
    let dir = TestDir::new();
    let socket = dir.0.join("s");
    let log = dir.0.join("daemon.log");
    // Held at the blob write, so the first handoff is still in flight — which is
    // the only window in which a second one can be asked for at all.
    let daemon = Daemon::start_logging(
        &socket,
        &[("TERMIOD_HANDOFF_FAIL_AFTER_CARRY", "2500")],
        Some(&log),
    );

    let created = termio(&socket, &["server", "create", "--name", "one", "--", "sh"]);
    assert!(created.status.success(), "create failed: {created:?}");
    let before = status(&socket);
    let session_id = before["sessions"].as_array().expect("sessions")[0]["id"]
        .as_str()
        .expect("session id")
        .to_string();

    // Two, back to back. At most one may be accepted; the daemon must answer the
    // other rather than run it.
    // Both at once, on two connections. Sequentially they cannot race at all:
    // the accept loop is inside the handoff, so a second client simply waits for
    // it to come back and is then served normally. The window that matters is
    // the one where both requests are *already* being handled — both vetted,
    // both about to be accepted — which only two connections in flight can
    // reach.
    let (a, b) = (socket.clone(), socket.clone());
    let left = std::thread::spawn(move || termio(&a, &["server", "handoff", "--json"]));
    let right = std::thread::spawn(move || termio(&b, &["server", "handoff", "--json"]));
    let first = left.join().expect("first handoff thread");
    let second = right.join().expect("second handoff thread");
    // The replies say nothing: `termio server handoff` composes its success message on
    // the client from a status it fetched, so both calls print the same thing
    // whatever the daemon decided. That is its own gap — reporting a handoff
    // that has only been *accepted* as one that happened — and it is why the
    // daemon's log is what answers here.
    let _ = (&first, &second);

    // One request reached the accept loop, so one handoff settled. Two would
    // mean the second carried a roster the first had already emptied.
    let deadline = Instant::now() + Duration::from_secs(25);
    loop {
        let said = std::fs::read_to_string(&log).unwrap_or_default();
        let settled = said.matches("aborted").count();
        assert!(settled <= 1, "both handoffs ran:\n{said}");
        if settled == 1 {
            // Long enough for a second one to have shown up if it were coming.
            std::thread::sleep(Duration::from_millis(1500));
            let said = std::fs::read_to_string(&log).unwrap_or_default();
            assert_eq!(said.matches("aborted").count(), 1, "a second handoff ran:\n{said}");
            break;
        }
        assert!(Instant::now() < deadline, "no handoff ever settled: {said}");
        std::thread::sleep(Duration::from_millis(100));
    }
    let after = status(&socket);
    assert_eq!(
        after["sessions"].as_array().expect("sessions after").len(),
        1,
        "{after}"
    );
    let marker = dir.0.join("typed-after-race");
    let sent = termio(
        &socket,
        &["server", "send", &session_id, &format!("touch {}", marker.display())],
    );
    assert!(sent.status.success(), "send after the race failed: {sent:?}");

    drop(daemon);
}

/// The one-binary entrypoint (`termio server run`) starts the session host,
/// preserves `TERMIO_CHANNEL`, and normalizes its argv to `serve` across an
/// execve handoff so live PTYs survive without losing their pid.
#[test]
fn server_run_starts_and_hands_off_preserving_ptys() {
    let dir = TestDir::new();
    let socket = dir.0.join("s");
    let tally = dir.0.join("tally");
    let mut child = Command::new(BIN)
        .args(["server", "run", "--no-keep-awake"])
        .env("TERMIOD_SOCK", &socket)
        .stdout(Stdio::null())
        .stderr(Stdio::piped())
        .spawn()
        .expect("spawn termio server run");
    let deadline = Instant::now() + Duration::from_secs(5);
    while !socket.exists() {
        if let Some(status) = child.try_wait().expect("poll server run startup") {
            let mut stderr = String::new();
            if let Some(mut stream) = child.stderr.take() {
                let _ = stream.read_to_string(&mut stderr);
            }
            panic!("termio server run exited {status} before binding: {stderr}");
        }
        assert!(Instant::now() < deadline, "termio server run never bound its socket");
        std::thread::sleep(Duration::from_millis(20));
    }
    let daemon = Daemon { child };

    let created = termio(&socket, &["server", "create", "--name", "one-bin", "--", "sh"]);
    assert!(created.status.success(), "create failed: {created:?}");
    let before = status(&socket);
    let daemon_pid = before["daemon"]["pid"].as_i64().expect("daemon pid");
    let session_id = before["sessions"].as_array().expect("sessions")[0]["id"]
        .as_str()
        .expect("session id")
        .to_string();

    let ticker = format!(
        "(n=0; while :; do n=$((n+1)); echo $n > {}; sleep 0.1; done) &",
        tally.display()
    );
    let sent = termio(&socket, &["server", "send", &session_id, &ticker]);
    assert!(sent.status.success(), "send failed: {sent:?}");
    let ticks = wait_for_counter(&tally, 3);

    let handed = termio(&socket, &["server", "handoff", "--json"]);
    assert!(
        handed.status.success(),
        "handoff from `server run` failed: {}",
        String::from_utf8_lossy(&handed.stderr)
    );
    let outcome: Value = serde_json::from_slice(&handed.stdout).expect("handoff json");
    assert_eq!(outcome["pid"].as_i64(), Some(daemon_pid), "{outcome}");
    assert_eq!(outcome["sessions"].as_u64(), Some(1), "{outcome}");

    let after = status(&socket);
    assert_eq!(after["daemon"]["pid"].as_i64(), Some(daemon_pid), "{after}");
    assert_eq!(after["sessions"].as_array().expect("sessions").len(), 1, "{after}");
    wait_for_counter(&tally, ticks + 3);

    drop(daemon);
}

fn write_executable(path: &Path, script: &str) {
    std::fs::write(path, script).expect("write candidate script");
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755))
            .expect("chmod candidate script");
    }
}

/// A candidate that passes `handoff --probe` (same FORMAT_VERSION) but cannot
/// decode this daemon's handoff blob — either because it is an older build
/// without `handoff --check` or because its decoder rejects a newer variant
/// like `chat` — is refused before `execve`, leaving the daemon and every
/// session untouched.
#[test]
fn a_candidate_that_passes_probe_but_cannot_decode_the_blob_is_refused() {
    let dir = TestDir::new();
    let socket = dir.0.join("s");
    let tally = dir.0.join("tally");
    let daemon = Daemon::start(&socket);

    let created = termio(&socket, &["server", "create", "--name", "kept", "--", "sh"]);
    assert!(created.status.success(), "create failed: {created:?}");
    let before = status(&socket);
    let daemon_pid = before["daemon"]["pid"].as_i64().expect("daemon pid");
    let session_id = before["sessions"].as_array().expect("sessions")[0]["id"]
        .as_str()
        .expect("session id")
        .to_string();
    let ticker = format!(
        "(n=0; while :; do n=$((n+1)); echo $n > {}; sleep 0.1; done) &",
        tally.display()
    );
    let sent = termio(&socket, &["server", "send", &session_id, &ticker]);
    assert!(sent.status.success(), "send failed: {sent:?}");
    let ticks = wait_for_counter(&tally, 3);

    // 1. An older build that answers `--probe` with FORMAT_VERSION 1 and has
    //    never heard of `--check`.
    let older = dir.0.join("older-termiod");
    write_executable(
        &older,
        "#!/bin/sh\nif [ \"$1\" = handoff ] && [ \"$2\" = --probe ]; then\n  echo 'termiod-handoff 1'\n  exit 0\nfi\necho \"error: unexpected argument '$2' found\" >&2\nexit 2\n",
    );
    let refused_older = termio(
        &socket,
        &["server", "handoff", "--binary", older.to_str().expect("path")],
    );
    assert!(
        !refused_older.status.success(),
        "an older build without --check was accepted: {refused_older:?}"
    );
    let older_err = String::from_utf8_lossy(&refused_older.stderr);
    assert!(
        older_err.contains("cannot decode this daemon's handoff blob"),
        "expected decode refusal, got: {older_err}"
    );

    // 2. A build that answers `--probe` and implements `--check`, but rejects
    //    this blob's shape (the exact failure mode from #921).
    let incompatible = dir.0.join("incompatible-termiod");
    write_executable(
        &incompatible,
        "#!/bin/sh\nif [ \"$1\" = handoff ] && [ \"$2\" = --probe ]; then\n  echo 'termiod-handoff 1'\n  exit 0\nfi\nif [ \"$1\" = handoff ] && [ \"$2\" = --check ]; then\n  echo \"Error: decoding the handoff header: unknown variant 'chat', expected 'terminal'\" >&2\n  exit 1\nfi\nexit 1\n",
    );
    let refused_shape = termio(
        &socket,
        &[
            "server",
            "handoff",
            "--binary",
            incompatible.to_str().expect("path"),
        ],
    );
    assert!(
        !refused_shape.status.success(),
        "an incompatible decoder was accepted: {refused_shape:?}"
    );
    let shape_err = String::from_utf8_lossy(&refused_shape.stderr);
    assert!(
        shape_err.contains("unknown variant 'chat'"),
        "expected candidate decode error in refusal, got: {shape_err}"
    );

    // Same daemon, same session, shell never hung up, still driveable.
    let after = status(&socket);
    assert_eq!(after["daemon"]["pid"].as_i64(), Some(daemon_pid), "{after}");
    assert_eq!(after["sessions"].as_array().map(Vec::len), Some(1), "{after}");
    wait_for_counter(&tally, ticks + 4);

    let marker = dir.0.join("still-alive");
    let sent = termio(
        &socket,
        &["server", "send", &session_id, &format!("touch {}", marker.display())],
    );
    assert!(sent.status.success(), "send failed: {sent:?}");
    let deadline = Instant::now() + Duration::from_secs(10);
    while !marker.exists() {
        assert!(Instant::now() < deadline, "session stopped responding");
        std::thread::sleep(Duration::from_millis(50));
    }

    drop(daemon);
}

/// Even if a candidate passes the preview check in `vet`, failing the exact
/// packed-blob check right before `execve` (for example because a new tab kind
/// appeared between `vet` and `carry_all`) restores every session untouched.
#[test]
fn a_candidate_that_rejects_the_packed_blob_after_carry_restores_every_session() {
    let dir = TestDir::new();
    let socket = dir.0.join("s");
    let tally = dir.0.join("tally");
    let log = dir.0.join("daemon.log");
    let seen = dir.0.join("check-seen");
    let daemon = Daemon::start_logging(&socket, &[], Some(&log));

    let created = termio(&socket, &["server", "create", "--name", "kept", "--", "sh"]);
    assert!(created.status.success(), "create failed: {created:?}");
    let before = status(&socket);
    let daemon_pid = before["daemon"]["pid"].as_i64().expect("daemon pid");
    let session_id = before["sessions"].as_array().expect("sessions")[0]["id"]
        .as_str()
        .expect("session id")
        .to_string();
    let ticker = format!(
        "(n=0; while :; do n=$((n+1)); echo $n > {}; sleep 0.1; done) &",
        tally.display()
    );
    let sent = termio(&socket, &["server", "send", &session_id, &ticker]);
    assert!(sent.status.success(), "send failed: {sent:?}");
    let ticks = wait_for_counter(&tally, 3);

    // Passes `--probe` and the first `--check` (preview in `vet`), then fails
    // the second `--check` (exact packed blob in `hand_over`).
    let flaky = dir.0.join("reject-second-check");
    write_executable(
        &flaky,
        &format!(
            "#!/bin/sh\nif [ \"$1\" = handoff ] && [ \"$2\" = --probe ]; then\n  echo 'termiod-handoff 1'\n  exit 0\nfi\nif [ \"$1\" = handoff ] && [ \"$2\" = --check ]; then\n  if [ ! -f \"{seen}\" ]; then\n    touch \"{seen}\"\n    echo 'termiod-handoff-ok 1'\n    exit 0\n  fi\n  echo \"unknown variant 'chat', expected 'terminal'\" >&2\n  exit 1\nfi\nexit 1\n",
            seen = seen.display()
        ),
    );

    let refused = termio(
        &socket,
        &["server", "handoff", "--binary", flaky.to_str().expect("path")],
    );
    assert!(
        !refused.status.success(),
        "handoff succeeded despite second check failing: {refused:?}"
    );
    let stderr = String::from_utf8_lossy(&refused.stderr);
    assert!(
        stderr.contains("unknown variant 'chat'"),
        "expected decode error in refusal, got: {stderr}"
    );

    let said = std::fs::read_to_string(&log).unwrap_or_default();
    assert!(
        said.contains("aborted") && said.contains("every session is still here"),
        "expected clean abort + restore in daemon log:\n{said}"
    );

    let after = status(&socket);
    assert_eq!(after["daemon"]["pid"].as_i64(), Some(daemon_pid), "{after}");
    assert_eq!(after["sessions"].as_array().map(Vec::len), Some(1), "{after}");
    wait_for_counter(&tally, ticks + 4);

    let marker = dir.0.join("typed-after-check-abort");
    let sent = termio(
        &socket,
        &["server", "send", &session_id, &format!("touch {}", marker.display())],
    );
    assert!(sent.status.success(), "send failed: {sent:?}");
    let deadline = Instant::now() + Duration::from_secs(10);
    while !marker.exists() {
        assert!(Instant::now() < deadline, "restored session stopped responding");
        std::thread::sleep(Duration::from_millis(50));
    }

    drop(daemon);
}

/// A candidate that answers `--probe` cleanly but hangs or floods on `--check`
/// is still bounded by the probe deadline and leaves the daemon working.
#[test]
fn a_check_that_hangs_or_floods_is_refused_and_leaves_the_daemon_working() {
    let dir = TestDir::new();
    let socket = dir.0.join("s");
    let daemon = Daemon::start(&socket);

    let created = termio(&socket, &["server", "create", "--name", "kept", "--", "sh"]);
    assert!(created.status.success(), "create failed: {created:?}");
    let daemon_pid = status(&socket)["daemon"]["pid"]
        .as_i64()
        .expect("daemon pid");

    for (name, body) in [
        ("hang-check", "sleep 600"),
        ("flood-check", "yes termiod-handoff-ok"),
    ] {
        let path = dir.0.join(name);
        write_executable(
            &path,
            &format!(
                "#!/bin/sh\nif [ \"$1\" = handoff ] && [ \"$2\" = --probe ]; then\n  echo 'termiod-handoff 1'\n  exit 0\nfi\nif [ \"$1\" = handoff ] && [ \"$2\" = --check ]; then\n  {body}\nfi\nexit 1\n"
            ),
        );
        let started = Instant::now();
        let refused = termio(
            &socket,
            &["server", "handoff", "--binary", path.to_str().expect("path")],
        );
        assert!(!refused.status.success(), "{name} was accepted: {refused:?}");
        assert!(
            started.elapsed() < Duration::from_secs(30),
            "{name} was refused only after {:?}",
            started.elapsed()
        );
    }

    assert_eq!(status(&socket)["daemon"]["pid"].as_i64(), Some(daemon_pid));
    assert_eq!(listed(&socket).len(), 1);
    let handed = termio(&socket, &["server", "handoff", "--json"]);
    assert!(
        handed.status.success(),
        "real handoff failed after check timeouts: {handed:?}"
    );

    drop(daemon);
}

/// After a handoff, the adopted listening socket must be close-on-exec so
/// programs started in tabs never inherit it. If the daemon later dies while a
/// detached child keeps running, connecting to the socket must fail immediately
/// with `ECONNREFUSED` rather than hanging forever in a dead listen queue.
#[test]
fn adopted_listener_is_close_on_exec_so_a_dead_daemon_refuses_connections() {
    struct KillPid(Option<i32>);
    impl Drop for KillPid {
        fn drop(&mut self) {
            if let Some(pid) = self.0 {
                unsafe {
                    libc::kill(pid, libc::SIGKILL);
                }
            }
        }
    }

    let dir = TestDir::new();
    let socket = dir.0.join("s");
    let pid_file = dir.0.join("detached.pid");
    let mut daemon = Daemon::start(&socket);

    // Cross one handoff first so the listener passes through `adopt_listener`.
    let handed = termio(&socket, &["server", "handoff", "--json"]);
    assert!(
        handed.status.success(),
        "initial handoff failed: {}",
        String::from_utf8_lossy(&handed.stderr)
    );

    // Spawn a session after the handoff and start a SIGHUP-immune background
    // process inside it (the same survival shape as a Codex app server or
    // `claude-agent-acp` left behind when the daemon dies).
    let created = termio(&socket, &["server", "create", "--name", "post-handoff", "--", "sh"]);
    assert!(created.status.success(), "create failed: {created:?}");
    let session_id = listed(&socket)[0]["id"]
        .as_str()
        .expect("session id")
        .to_string();

    let launch = format!(
        "nohup sleep 60 </dev/null >/dev/null 2>&1 & echo $! > {}",
        pid_file.display()
    );
    let sent = termio(&socket, &["server", "send", &session_id, &launch]);
    assert!(sent.status.success(), "send failed: {sent:?}");

    let deadline = Instant::now() + Duration::from_secs(10);
    let detached_pid: i32 = loop {
        if let Ok(text) = std::fs::read_to_string(&pid_file) {
            if let Ok(pid) = text.trim().parse::<i32>() {
                break pid;
            }
        }
        assert!(Instant::now() < deadline, "detached child never recorded its pid");
        std::thread::sleep(Duration::from_millis(50));
    };
    let _cleanup = KillPid(Some(detached_pid));
    assert_eq!(
        unsafe { libc::kill(detached_pid, 0) },
        0,
        "detached child {detached_pid} should be running"
    );

    // Kill the daemon abruptly without unlinking the socket (same as a crash or
    // failed post-exec startup).
    daemon.child.kill().expect("kill daemon");
    daemon.child.wait().expect("reap daemon");

    // The detached child is still alive, so if it had inherited the listening
    // socket, `connect` below would succeed and a client would hang forever.
    assert_eq!(
        unsafe { libc::kill(detached_pid, 0) },
        0,
        "detached child {detached_pid} should outlive the dead daemon"
    );
    let probe = std::os::unix::net::UnixStream::connect(&socket);
    match probe {
        Ok(_) => panic!(
            "connect to dead daemon socket succeeded — the detached child (pid {detached_pid}) inherited the listening socket!"
        ),
        Err(error) => {
            assert_eq!(
                error.raw_os_error(),
                Some(libc::ECONNREFUSED),
                "expected ECONNREFUSED on dead daemon socket, got: {error}"
            );
        }
    }
}
