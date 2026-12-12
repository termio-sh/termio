//! The server half of the one `termio` binary: `termio server run`, and the
//! verbs the separate `termiod` binary used to answer.
//!
//! termio is one file, the way Rex is: the client a person types and the
//! session host it talks to. The host is `termio server run`. A file named
//! `termiod*` (the compatibility link on a box, a staged `termiod.prev`) keeps
//! the old daemon CLI, and so does any invocation whose first word is `serve` or
//! `handoff`. Those two spellings are fixed by builds already in the field: a
//! running daemon vets a new binary with `<path> handoff --probe` and then
//! `execve`s `<path> serve … --handoff <fd>`, and it resolves symlinks first,
//! so the new image may be called `termio` while it is asked the old questions.
//!
//! Both routes run before the client reads its channel off its own name. The
//! client overwrites `TERMIO_CHANNEL` with the channel its name implies; the
//! host must instead serve the channel whoever started it named, or a dev
//! app's host would bind the release socket.

use anyhow::{bail, Result};
use clap::{Args, Parser, Subcommand};
use std::ffi::OsString;
use std::net::SocketAddr;

use crate::{client, daemon, handoff, lifecycle, wss};

// How the host is started: `termio server run`, or `termiod serve`.
#[derive(Args, Debug, Clone, Default)]
pub struct ServeArgs {
    /// Also accept WebSocket clients on this address (default port 8790).
    ///
    /// Loopback only — 127.0.0.0/8 or ::1. `0.0.0.0`, `[::]`, a LAN
    /// address and a hostname that resolves off loopback are all refused.
    /// Put TLS in front with Tailscale Serve or Caddy; the server never
    /// terminates it. Needs a token from `termio pair`.
    #[arg(long, value_name = "ADDR", value_parser = wss::parse_bind)]
    pub wss: Option<SocketAddr>,

    /// Browser origin allowed on the WebSocket. Repeatable, or comma-separated.
    ///
    /// Required in front of a TLS terminator: the default same-origin check
    /// compares the page's Origin against a loopback Host and refuses.
    #[arg(long, value_name = "URL", value_parser = wss::parse_origin, value_delimiter = ',')]
    pub wss_origin: Vec<wss::Origin>,

    /// Adopt the sessions on this descriptor instead of starting empty.
    ///
    /// Set by a server replacing its own image (`termio server handoff`) and by
    /// nothing else: the number means something only inside the process that
    /// wrote it, which is the same process, on the far side of an `execve`.
    #[arg(long = "handoff", value_name = "FD", hide = true)]
    pub handoff_fd: Option<std::os::fd::RawFd>,

    /// Let the machine idle-sleep even while an agent is working or
    /// waiting on its user.
    ///
    /// By default (macOS, on AC power only) the server renews a short
    /// `caffeinate` assertion while any session is busy, so the box stays
    /// reachable for the phone that has to answer a waiting agent. The
    /// display sleeps either way. `TERMIOD_KEEP_AWAKE=off` in the server's
    /// environment does the same as this flag.
    #[arg(long)]
    pub no_keep_awake: bool,
}

/// Runs the session host on its multi-threaded Tokio runtime.
pub fn run_serve(args: ServeArgs) -> Result<()> {
    runtime()?.block_on(serve(args))
}

/// Runs the session host in the foreground until it is stopped.
pub async fn serve(args: ServeArgs) -> Result<()> {
    let keep_awake = !args.no_keep_awake
        && !matches!(
            std::env::var("TERMIOD_KEEP_AWAKE").as_deref(),
            Ok("off") | Ok("false") | Ok("0")
        );
    daemon::serve(args.wss, args.wss_origin, args.handoff_fd, keep_awake).await
}

/// The arguments that start the host from `binary`: `serve` for a file named
/// `termiod*`, which may be an older build that knows no other spelling, and
/// `server run` for everything else.
pub fn start_arguments(binary: &std::path::Path) -> &'static [&'static str] {
    if is_legacy_name(binary.as_os_str()) {
        &["serve"]
    } else {
        &["server", "run"]
    }
}

/// Which entry point an invocation takes, read off its raw arguments.
#[derive(Debug, PartialEq, Eq)]
pub enum Route {
    /// The old `termiod` CLI.
    Legacy,
    /// `termio server run`.
    ServerRun,
    /// Everything else: the client.
    Client,
}

pub fn route(arguments: &[OsString]) -> Route {
    let Some(program) = arguments.first() else {
        return Route::Client;
    };
    let first = arguments.get(1).and_then(|word| word.to_str());
    if first == Some("server") && arguments.get(2).and_then(|word| word.to_str()) == Some("run") {
        return Route::ServerRun;
    }
    if is_legacy_name(program) || matches!(first, Some("serve") | Some("handoff")) {
        return Route::Legacy;
    }
    Route::Client
}

pub fn is_legacy_name(program: &std::ffi::OsStr) -> bool {
    std::path::Path::new(program)
        .file_name()
        .and_then(|name| name.to_str())
        .is_some_and(|name| name.starts_with("termiod"))
}

fn default_channel_from_program(program: Option<&std::ffi::OsStr>) {
    if std::env::var("TERMIO_CHANNEL").map_or(true, |value| value.is_empty()) {
        let name = program
            .and_then(|value| std::path::Path::new(value).file_name())
            .and_then(|name| name.to_str())
            .map(str::to_owned)
            .unwrap_or_else(crate::channel::program_name);
        let (channel, _) = crate::channel::Channel::for_invocation(&name, None);
        std::env::set_var("TERMIO_CHANNEL", &channel.name);
    }
}

/// `termio server run`. The channel is `TERMIO_CHANNEL` when the starter set
/// it — the app always does — and otherwise the one this file's name implies,
/// so `termio-dev server run` typed by hand serves the dev channel.
/// A LaunchAgent from an earlier version starts the server as the bundle's
/// `Contents/Resources` copy. The server belongs in its Termio Server helper,
/// which is how macOS names it in Privacy & Security, so that copy hands
/// itself over to the helper's: same build, same arguments, same pid. An
/// older app's handoff reaches the Resources copy as `serve --handoff`, and
/// takes the same way in.
fn serve_from_helper(arguments: &[OsString]) {
    if !cfg!(target_os = "macos") {
        return;
    }
    let Some(own) = std::env::current_exe().ok().and_then(|own| own.canonicalize().ok()) else {
        return;
    };
    let (Some(parent), Some(name)) = (own.parent(), own.file_name()) else {
        return;
    };
    if !parent.ends_with("Contents/Resources") {
        return;
    }
    let Some(helper) = crate::channel::helper_server(parent, name) else {
        return;
    };
    use std::os::unix::process::CommandExt as _;
    // argv[0] unchanged: the channel is read off the program name.
    let mut command = std::process::Command::new(&helper);
    if let Some(program) = arguments.first() {
        command.arg0(program);
    }
    let error = command.args(arguments.iter().skip(1)).exec();
    eprintln!("termiod: serving from {} instead: {error}", helper.display());
}

pub fn server_run_main(arguments: Vec<OsString>) -> Result<()> {
    serve_from_helper(&arguments);
    #[derive(Parser)]
    #[command(
        name = "termio server run",
        version = lifecycle::BUILD_VERSION,
        about = "Run the Termio server in the foreground."
    )]
    struct Cli {
        #[command(flatten)]
        serve: ServeArgs,
    }
    let program = arguments.first().cloned().unwrap_or_default();
    default_channel_from_program(Some(program.as_os_str()));
    let name = std::path::Path::new(&program)
        .file_name()
        .and_then(|name| name.to_str())
        .unwrap_or("termio")
        .to_string();
    use clap::{CommandFactory, FromArgMatches};
    let matches = Cli::command()
        .bin_name(format!("{name} server run"))
        .get_matches_from(std::iter::once(program).chain(arguments.into_iter().skip(3)));
    let cli = Cli::from_arg_matches(&matches)?;
    runtime()?.block_on(serve(cli.serve))
}

/// The old `termiod` CLI, unchanged in what it accepts.
pub fn legacy_main(arguments: Vec<OsString>) -> Result<()> {
    serve_from_helper(&arguments);
    #[derive(Parser)]
    #[command(
        name = "termiod",
        version = lifecycle::BUILD_VERSION,
        about = "The Termio server under its old name. Start it as `termio server run`."
    )]
    struct Cli {
        #[command(subcommand)]
        cmd: Cmd,
    }

    #[derive(Subcommand)]
    enum Cmd {
        /// Run the session host in the foreground; `termio server run` is the same.
        Serve(ServeArgs),

        /// The SSH pipe released apps open: `ssh <host> termiod stdio`.
        #[command(hide = true)]
        Stdio,

        /// The server's own `status --json`, which the deploy loop reads when
        /// the client beside it cannot answer.
        #[command(hide = true)]
        Status {
            #[arg(long)]
            json: bool,
        },

        /// Which handoff contract this build speaks. Asked of every build, old
        /// and new, so the spelling never changes.
        #[command(hide = true)]
        Handoff {
            #[arg(long)]
            probe: bool,
            /// Dry-run decode a packed handoff blob from stdin without taking
            /// ownership of any descriptors. Run by the outgoing daemon before
            /// `execve` so an unreadable blob aborts safely instead of killing
            /// every session.
            #[arg(long, conflicts_with = "probe")]
            check: bool,
        },
    }

    let program = arguments.first().cloned();
    let cli = Cli::parse_from(arguments);
    match cli.cmd {
        Cmd::Handoff { probe: true, .. } => {
            println!("{}", handoff::probe_token());
            Ok(())
        }
        Cmd::Handoff { check: true, .. } => handoff::check_stdin(),
        Cmd::Handoff { .. } => bail!("handing off is `termio server handoff` now"),
        Cmd::Serve(args) => {
            default_channel_from_program(program.as_deref());
            runtime()?.block_on(serve(args))
        }
        Cmd::Stdio => runtime()?.block_on(client::stdio()),
        Cmd::Status { json } => runtime()?.block_on(async {
            let status = lifecycle::status().await?;
            if json {
                println!("{}", serde_json::to_string_pretty(&status)?);
            } else {
                lifecycle::print_status(&status);
            }
            Ok(())
        }),
    }
}

/// The multi-threaded runtime `#[tokio::main]` gave the separate binary.
fn runtime() -> Result<tokio::runtime::Runtime> {
    Ok(tokio::runtime::Builder::new_multi_thread().enable_all().build()?)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn words(text: &str) -> Vec<OsString> {
        text.split_whitespace().map(OsString::from).collect()
    }

    #[test]
    fn a_file_named_termiod_keeps_the_old_cli() {
        assert_eq!(route(&words("/home/u/.local/bin/termiod serve")), Route::Legacy);
        assert_eq!(route(&words("/state/termiod.prev handoff --probe")), Route::Legacy);
        assert_eq!(route(&words("termiod stdio")), Route::Legacy);
    }

    #[test]
    fn the_old_spellings_reach_the_server_under_any_name() {
        // A running daemon resolves the link before it asks and execs.
        assert_eq!(route(&words("/opt/termio handoff --probe")), Route::Legacy);
        assert_eq!(route(&words("/opt/termio handoff --check")), Route::Legacy);
        assert_eq!(route(&words("/opt/termio serve --wss 127.0.0.1:8790 --handoff 9")), Route::Legacy);
    }

    #[test]
    fn server_run_is_the_server_and_everything_else_the_client() {
        assert_eq!(route(&words("termio-dev server run --no-keep-awake")), Route::ServerRun);
        assert_eq!(route(&words("termio server status")), Route::Client);
        assert_eq!(route(&words("termio stdio")), Route::Client);
        assert_eq!(route(&words("termio tab send serve")), Route::Client);
        assert_eq!(route(&words("termio")), Route::Client);
    }

    #[test]
    fn server_run_routes_before_the_termiod_name_check() {
        assert_eq!(route(&words("/home/u/.local/bin/termiod server run")), Route::ServerRun);
        assert_eq!(
            route(&words("/state/termiod.prev server run --handoff 9")),
            Route::ServerRun
        );
    }

    #[test]
    fn a_legacy_file_is_started_with_serve() {
        assert_eq!(start_arguments(std::path::Path::new("/b/termiod")), ["serve"]);
        assert_eq!(start_arguments(std::path::Path::new("/b/termio-dev")), ["server", "run"]);
    }
}
