//! Keep a bounded number of the CLI connections already opened to fetch layouts.
//! The script waits on stdin after publishing its layout. Only an explicit
//! activation writes that pipe. A bounded lifetime also releases session subscriptions.
//!
//! A commit for a tab, or a tab with one pane, answers in two lines (M-799):
//! `{selected, focus_pending}` once the Mac switched, which goes to the Enter at
//! once, then the focus result, which this connection's thread reads itself. A
//! failure there becomes a notice for the next open; nothing is ever resent.
//!
//! A commit queued behind a running focus phase is written only while at least
//! its `min_left` remains, and one still queued when the slot ends is answered
//! "not written". Either way the Enter decides again, and nothing is replayed.

use super::{command_with, Host, LayoutJob, Notices, FOCUS_CLI_TIMEOUT, FOCUS_REMOTE, LAYOUTS, OUTPUT_LIMIT};
use crate::dirs::BoundedCommand;
use serde_json::Value;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{mpsc, Arc, Mutex, OnceLock, Weak};
use std::thread;
use std::time::{Duration, Instant};

// Two simultaneous layouts can retain their connections. Other hosts discover
// and activate normally. Idle workers block on a channel with no wakeup loop.
const MAX_PARKED: usize = 2;
const IDLE: Duration = Duration::from_secs(45);
const LIFETIME: Duration = Duration::from_secs(120);
const MAX_COMMAND: usize = 64 * 1024;

struct Commit {
    args: String,
    deadline: Instant,
    /// The least time before `deadline` in which this commit may still be written.
    min_left: Duration,
    reply: mpsc::Sender<Option<Result<Value, String>>>,
    notice: FocusNotice,
}

/// Where a focus failure after the early line goes: the queue the next open
/// reads, under the row's name, which Rust keeps.
pub(super) struct FocusNotice {
    pub notices: Notices,
    pub label: String,
}

const FOCUS_UNCONFIRMED: &str = "The session opened, but Rex did not confirm the focus:";

struct Slot {
    job: LayoutJob,
    socket: Option<(u64, u64)>,
    binary: PathBuf,
    ready: Weak<AtomicBool>,
    sender: mpsc::Sender<Commit>,
}

#[derive(Default, Clone)]
pub(super) struct Connections(Arc<Mutex<Vec<Slot>>>);

#[cfg(unix)]
pub(super) fn socket_identity(socket: Option<&Path>) -> Option<(u64, u64)> {
    use std::os::unix::fs::MetadataExt;
    let metadata = std::fs::symlink_metadata(socket?).ok()?;
    Some((metadata.dev(), metadata.ino()))
}

#[cfg(not(unix))]
pub(super) fn socket_identity(_: Option<&Path>) -> Option<(u64, u64)> {
    None
}

fn script() -> &'static str {
    static SCRIPT: OnceLock<String> = OnceLock::new();
    SCRIPT.get_or_init(|| {
        format!(
        "local function layout()\n{LAYOUTS}\nend\nlocal function focus(target, conn)\n{FOCUS_REMOTE}\nend\n{}",
        include_str!("rex_remote_connection.lua")
    )
    })
}

/// A success and a classified failure are both data. Only a transport failure
/// or a malformed line is an error.
fn confirm_focus(line: std::io::Result<Vec<u8>>) -> Result<Value, String> {
    let line = line.map_err(|error| error.to_string())?;
    let reply: Value = serde_json::from_slice(&line).map_err(|error| error.to_string())?;
    if reply.is_object() {
        Ok(reply)
    } else {
        Err("Rex did not confirm the requested focus.".into())
    }
}

fn early(reply: &Value) -> bool {
    reply["selected"] == true && reply["focus_pending"] == true
}

/// A classified answer describes the Mac app's client, not this CLI connection,
/// so it keeps the slot: a timeout, client_unavailable or a performed_by
/// mismatch included. A script error or an unclassified line ends it, and so
/// does a failure the script found to be its own connection's (`connection_lost`):
/// `rex do` never reconnects, so every later call would fail the same way.
fn keeps_slot(reply: &Value) -> bool {
    reply["uncaught"] != true
        && reply["connection_lost"] != true
        && (reply["focused"] == true
            || early(reply)
            || matches!(reply["outcome"].as_str(), Some("none" | "unknown" | "switched")))
}

/// The line after an early one. Whatever it says, the Mac already switched:
/// a failure is reported once at the next open and never resent.
fn finish_focus(notice: &FocusNotice, last: Result<Value, String>) -> bool {
    let (text, keep) = match last {
        Ok(reply) if reply["focused"] == true => return true,
        Ok(reply) => {
            let error = reply["error"].as_str().unwrap_or("Rex returned no result.");
            let text = if reply["outcome"] == "switched" {
                error.to_owned()
            } else {
                format!("{FOCUS_UNCONFIRMED} {error}")
            };
            (text, keeps_slot(&reply) && !early(&reply))
        }
        Err(error) => (format!("{FOCUS_UNCONFIRMED} {error}"), false),
    };
    notice.notices.push(format!("{}: {text}", notice.label));
    keep
}

impl Connections {
    /// Called from the background layout worker. An occupied slot leaves this
    /// read to the regular one-shot CLI without delaying the catalog.
    pub(super) fn layout(
        &self,
        binary: &Path,
        job: &LayoutJob,
        args: &str,
        deadline: Instant,
        cancelled: &AtomicBool,
    ) -> Option<Result<Value, String>> {
        let ready = Arc::new(AtomicBool::new(false));
        let pool = Arc::downgrade(&self.0);
        let (sender, receiver) = mpsc::channel::<Commit>();
        let socket = socket_identity(job.tunnel.as_deref());
        let mut slots = self.0.lock().unwrap();
        slots.retain(|s| s.ready.strong_count() > 0);
        if slots.len() >= MAX_PARKED || slots.iter().any(|s| s.job.endpoint() == job.endpoint()) {
            return None;
        }
        slots.push(Slot {
            job: job.clone(),
            socket,
            binary: binary.to_owned(),
            ready: Arc::downgrade(&ready),
            sender,
        });
        drop(slots);

        // This connection also carries focus commits, which wait for the Mac app.
        let mut cli = command_with(binary, Some(job.endpoint()), FOCUS_CLI_TIMEOUT);
        cli.args(["do", "-e", script(), "--args", args]);
        let mut process = match BoundedCommand::interactive(cli, deadline, OUTPUT_LIMIT) {
            Ok(child) => child,
            Err(error) => return Some(Err(error.to_string())),
        };
        let layout = process
            .first_line(|| cancelled.load(Ordering::Relaxed))
            .map_err(|e| e.to_string())
            .and_then(|line| serde_json::from_slice::<Value>(&line).map_err(|e| e.to_string()));
        if layout.as_ref().is_ok_and(|data| {
            data["imux_focus_connection"] == true
                && data["host_id"] == job.host_id
                && data["layouts"].is_object()
        }) {
            ready.store(true, Ordering::Release);
            let _ = thread::Builder::new()
                .name("imux-rex-connection".into())
                .spawn(move || {
                    let alive = ready;
                    let expires = Instant::now() + LIFETIME;
                    loop {
                        let remaining = expires.saturating_duration_since(Instant::now());
                        let Ok(commit) = receiver.recv_timeout(IDLE.min(remaining)) else {
                            break;
                        };
                        if commit.deadline.saturating_duration_since(Instant::now()) < commit.min_left {
                            // It waited behind a focus phase for too long. Nothing is
                            // written, so the Enter can start it afresh or give up
                            // cleanly; the connection is fine.
                            let _ = commit.reply.send(None);
                            if remaining.is_zero() {
                                break;
                            }
                            continue;
                        }
                        // None: nothing was written, so the Enter may use the one-shot CLI.
                        let Some(first) = process.exchange_line(commit.args.as_bytes(), commit.deadline, || false)
                        else {
                            alive.store(false, Ordering::Release);
                            let _ = commit.reply.send(None);
                            break;
                        };
                        let first = confirm_focus(first);
                        let pending = first.as_ref().is_ok_and(early);
                        let mut keep = first.as_ref().is_ok_and(keeps_slot);
                        if !keep {
                            // Before the Enter hears: its next Enter must not pick this slot.
                            alive.store(false, Ordering::Release);
                        }
                        // The Enter gets its answer now, early or final.
                        keep &= commit.reply.send(Some(first)).is_ok();
                        if pending {
                            // Still under the commit's deadline; a later commit waits behind it.
                            let last = confirm_focus(process.read_line(|| false));
                            keep &= finish_focus(&commit.notice, last);
                        }
                        if !keep || remaining.is_zero() {
                            break;
                        }
                    }
                    // Commits queued behind the last one were never written. Under the
                    // pool's lock, which activate() holds from finding this slot until
                    // its commit is queued: every commit queued is answered below.
                    match pool.upgrade() {
                        Some(pool) => {
                            let _slots = pool.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
                            alive.store(false, Ordering::Release);
                        }
                        None => alive.store(false, Ordering::Release),
                    }
                    while let Ok(commit) = receiver.try_recv() {
                        let _ = commit.reply.send(None);
                    }
                });
        }
        Some(layout)
    }

    /// The commit's first line: the early line of a tab or single-pane row, or
    /// its only reply. None: nothing was written, so the one-shot CLI may run.
    /// A commit that waits behind an earlier focus phase is not written once
    /// less than `min_left` of its deadline remains.
    #[allow(clippy::too_many_arguments)]
    pub(super) fn activate(
        &self,
        binary: &Path,
        host: &Host,
        host_id: &str,
        endpoint: &str,
        args: &str,
        deadline: Instant,
        min_left: Duration,
        notice: FocusNotice,
    ) -> Option<Result<Value, String>> {
        if args.len() >= MAX_COMMAND {
            return None;
        }
        let slots = self.0.lock().unwrap();
        let slot = slots.iter().find(|s| {
            s.job.host_id == host_id
                && s.job.endpoint() == endpoint
                && s.binary == binary
                && (s.job.host == *host || s.job.aliases.contains(host))
                && s.socket == socket_identity(s.job.tunnel.as_deref())
                && s.ready
                    .upgrade()
                    .is_some_and(|ready| ready.load(Ordering::Acquire))
        })?;
        let (reply, receive) = mpsc::channel();
        // Queued under the lock, so a slot that ends meanwhile still answers it.
        slot.sender
            .send(Commit {
                args: format!("{args}\n"),
                deadline,
                min_left,
                reply,
                notice,
            })
            .ok()?;
        drop(slots);
        // An input write that failed before sending any bytes permits a cold
        // retry. Loss of a reply after submission never replays a GUI action.
        receive.recv_timeout(deadline.saturating_duration_since(Instant::now())).unwrap_or_else(|_| {
            Some(Err(
                "The Rex connection ended before confirming the switch. Refresh the picker.".into(),
            ))
        })
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use crate::mac_picker::remote::REFRESH_TIMEOUT;
    use std::fs;
    use std::os::unix::fs::PermissionsExt;

    fn job(name: &str) -> LayoutJob {
        LayoutJob {
            host: Host {
                label: name.into(),
                id: name.into(),
                host_id: "physical".into(),
                endpoints: vec![name.into()],
            },
            host_id: "physical".into(),
            aliases: Vec::new(),
            tunnel: None,
        }
    }

    /// A fake kept connection: its layout line, then one answer per action line,
    /// as the Enter script would give it. Every action is logged with the pid.
    fn fake(dir: &Path) -> PathBuf {
        let cli = dir.join("rex");
        fs::write(
            &cli,
            r#"#!/bin/sh
root=${0%/*}
printf '%s\n' "$$" >> "$root/children"
printf '%s\n' "$3" >> "$root/timeouts"
if [ "$4" = "--server=legacy" ]; then
    printf '%s\n' '{"host_id":"physical","layouts":{"session:one":[]}}'
    exit 0
fi
printf '%s\n' '{"host_id":"physical","layouts":{"session:one":[]},"imux_focus_connection":true}'
early='{"selected":true,"focus_pending":true}'
while IFS= read -r action; do
    printf '%s %s\n' "$$" "$action" >> "$root/actions"
    case "$action" in
        lose-reply) exit 1 ;;
        not-attached) printf '%s\n' '{"error":"x","outcome":"none","not_attached":true}' ;;
        timeout) printf '%s\n' '{"error":"Rex RPC code=timeout","code":"timeout","outcome":"unknown"}' ;;
        uncaught) printf '%s\n' '{"error":"attempt to index a nil value","outcome":"unknown","uncaught":true}' ;;
        # Both lines in one write: the early one must not swallow the final one.
        early-switched) printf '%s\n%s\n' "$early" \
            '{"error":"The session opened, but Rex could not focus the selection: code=not_found","outcome":"switched"}' ;;
        early-slow) printf '%s\n' "$early"; sleep 1; printf '%s\n' '{"selected":true,"focused":true}' ;;
        early-then-exit) printf '%s\n' "$early"; sleep 0.1; exit 1 ;;
        # The script found its own connection dead: rex do never reconnects.
        lost) printf '%s\n' '{"error":"reading API control: failed to read frame header: EOF","outcome":"none","connection_lost":true}' ;;
        early-lost) printf '%s\n%s\n' "$early" \
            '{"error":"The session opened, but Rex could not focus the selection: EOF","outcome":"switched","connection_lost":true}' ;;
        early-uncaught) printf '%s\n%s\n' "$early" '{"error":"attempt to index a nil value","outcome":"unknown","uncaught":true}' ;;
        early-early) printf '%s\n%s\n' "$early" "$early" ;;
        early-unclassified) printf '%s\n%s\n' "$early" '{}' ;;
        *) printf '%s\n' '{"selected":true,"focused":true}' ;;
    esac
done
"#,
        )
        .unwrap();
        fs::set_permissions(&cli, fs::Permissions::from_mode(0o700)).unwrap();
        cli
    }

    const MIN_LEFT: Duration = Duration::from_millis(200);

    fn notice(notices: &Notices) -> FocusNotice {
        FocusNotice { notices: notices.clone(), label: "Build tab on build".into() }
    }

    /// The notice a focus phase leaves once it ends.
    fn late(notices: &Notices) -> String {
        let until = Instant::now() + Duration::from_secs(3);
        loop {
            if let Some(text) = notices.take() {
                return text;
            }
            assert!(Instant::now() < until, "no notice for the late focus result");
            thread::sleep(Duration::from_millis(5));
        }
    }

    fn actions(dir: &Path) -> String {
        fs::read_to_string(dir.join("actions")).unwrap_or_default()
    }

    fn kept(pool: &Connections, endpoint: &str) -> bool {
        pool.0.lock().unwrap().iter().any(|s| s.job.endpoint() == endpoint && s.ready.strong_count() > 0)
    }

    fn wait_ended(pool: &Connections, endpoint: &str) {
        let ended = Instant::now() + Duration::from_secs(3);
        while kept(pool, endpoint) {
            assert!(Instant::now() < ended, "the connection to {endpoint} was kept");
            thread::sleep(Duration::from_millis(5));
        }
    }

    fn reap(pids: &[&str]) {
        extern "C" {
            fn kill(pid: i32, signal: i32) -> i32;
        }
        let deadline = Instant::now() + Duration::from_secs(3);
        for pid in pids {
            while unsafe { kill(pid.parse().unwrap(), 0) } == 0 {
                assert!(Instant::now() < deadline, "parked process {pid} outlived its owner");
                thread::sleep(Duration::from_millis(5));
            }
        }
    }

    #[test]
    fn reuses_only_the_verified_route_and_never_retries_a_lost_acknowledgement() {
        let dir = std::env::temp_dir().join(format!("imux-parked-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir(&dir).unwrap();
        let cli = fake(&dir);
        let notices = Notices::default();
        let pool = Connections::default();
        let legacy = job("legacy");
        let first = job("one");
        let second = job("two");
        let third = job("three");
        let load = |route: &LayoutJob| {
            pool.layout(
                &cli,
                route,
                "{}",
                Instant::now() + REFRESH_TIMEOUT,
                &AtomicBool::new(false),
            )
        };
        assert!(load(&legacy).unwrap().is_ok());
        assert!(pool
            .activate(&cli, &legacy.host, "physical", "legacy", "incorrect", Instant::now() + REFRESH_TIMEOUT,
                      MIN_LEFT, notice(&notices))
            .is_none());
        assert!(load(&first).unwrap().is_ok());
        assert!(load(&first).is_none());
        assert!(load(&second).unwrap().is_ok());
        assert!(load(&third).is_none());
        assert!(!dir.join("actions").exists());

        let activate = |host: &Host, physical: &str, args: &str| {
            pool.activate(&cli, host, physical, "one", args, Instant::now() + REFRESH_TIMEOUT, MIN_LEFT,
                          notice(&notices))
        };
        let mut replaced = first.host.clone();
        replaced.endpoints.push("replacement".into());
        assert!(activate(&replaced, "physical", "incorrect").is_none());
        assert!(activate(&first.host, "replacement", "incorrect").is_none());
        assert_eq!(
            activate(&first.host, "physical", "tab").unwrap().unwrap()["focused"],
            true
        );
        assert_eq!(
            activate(&first.host, "physical", "pane").unwrap().unwrap()["focused"],
            true
        );
        // Some(Err) is terminal for this Enter; None would replay the action.
        assert!(activate(&first.host, "physical", "lose-reply")
            .unwrap()
            .is_err());
        // A classified failure is the script's answer, returned as data. It
        // describes the app's client, not this connection, so the slot stays.
        let on_second = |args: &str| {
            pool.activate(&cli, &second.host, "physical", "two", args, Instant::now() + REFRESH_TIMEOUT,
                          MIN_LEFT, notice(&notices))
        };
        let failure = on_second("not-attached").unwrap().unwrap();
        assert_eq!((failure["not_attached"].as_bool(), failure["outcome"].as_str()), (Some(true), Some("none")));
        let failure = on_second("timeout").unwrap().unwrap();
        assert_eq!((failure["code"].as_str(), failure["outcome"].as_str()), (Some("timeout"), Some("unknown")));
        assert_eq!(on_second("tab").unwrap().unwrap()["focused"], true);
        // A script error ends it: the next commit goes to the one-shot CLI (None).
        let failure = on_second("uncaught").unwrap().unwrap();
        assert_eq!(failure["uncaught"], true);
        wait_ended(&pool, "two");
        assert!(on_second("tab").is_none());
        assert_eq!(notices.take(), None);
        let children = fs::read_to_string(dir.join("children")).unwrap();
        let pids: Vec<_> = children.lines().collect();
        assert_eq!(pids.len(), 3);
        assert_eq!(
            fs::read_to_string(dir.join("actions")).unwrap(),
            format!("{0} tab\n{0} pane\n{0} lose-reply\n{1} not-attached\n{1} timeout\n{1} tab\n{1} uncaught\n",
                    pids[1], pids[2])
        );
        // Kept connections carry focus commits, so they get the longer CLI timeout.
        assert_eq!(fs::read_to_string(dir.join("timeouts")).unwrap(), "--timeout=10s\n".repeat(3));
        drop(pool);
        // Closing a picker must reap even the untouched second connection.
        reap(&pids);
        fs::remove_dir_all(dir).unwrap();
    }

    /// M-799: the early line answers the Enter at once; the focus result is read
    /// by the connection itself, and a failure there is one notice, never a resend.
    #[test]
    fn an_early_line_answers_the_enter_and_a_late_focus_failure_is_one_notice() {
        let dir = std::env::temp_dir().join(format!("imux-early-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir(&dir).unwrap();
        let cli = fake(&dir);
        let notices = Notices::default();
        let pool = Connections::default();
        let route = job("one");
        assert!(pool.layout(&cli, &route, "{}", Instant::now() + REFRESH_TIMEOUT, &AtomicBool::new(false))
            .unwrap().is_ok());
        let activate = |args: &str| {
            pool.activate(&cli, &route.host, "physical", "one", args, Instant::now() + REFRESH_TIMEOUT, MIN_LEFT,
                          notice(&notices))
        };
        let late = || late(&notices);
        // The reply does not wait for focus, and the next commit waits behind it.
        let started = Instant::now();
        let reply = activate("early-slow").unwrap().unwrap();
        assert_eq!((reply["selected"].as_bool(), reply["focus_pending"].as_bool()), (Some(true), Some(true)));
        assert!(started.elapsed() < Duration::from_millis(900), "the early line waited for focus");
        assert_eq!(activate("tab").unwrap().unwrap()["focused"], true);
        assert!(started.elapsed() >= Duration::from_secs(1), "a commit overtook the focus phase");
        assert_eq!(notices.take(), None);

        // Both lines in one write: the early line alone answers the Enter.
        let reply = activate("early-switched").unwrap().unwrap();
        assert_eq!(reply, serde_json::json!({"selected":true, "focus_pending":true}));
        let text = late();
        assert!(text.starts_with("Build tab on build: The session opened, but Rex could not focus"), "{text}");
        assert_eq!(notices.take(), None);
        // A focus failure says nothing about the connection: it is kept.
        assert_eq!(activate("tab").unwrap().unwrap()["focused"], true);

        // A transport failure after the early line: one notice, and the slot ends.
        assert_eq!(activate("early-then-exit").unwrap().unwrap()["focus_pending"], true);
        let text = late();
        assert!(text.starts_with("Build tab on build: The session opened, but Rex did not confirm the focus:"), "{text}");
        wait_ended(&pool, "one");
        assert!(activate("tab").is_none());
        // Exactly one commit per Enter: nothing was resent.
        let children = fs::read_to_string(dir.join("children")).unwrap();
        let pids: Vec<_> = children.lines().collect();
        assert_eq!(pids.len(), 1);
        assert_eq!(
            fs::read_to_string(dir.join("actions")).unwrap(),
            format!("{0} early-slow\n{0} tab\n{0} early-switched\n{0} tab\n{0} early-then-exit\n", pids[0])
        );
        drop(pool);
        reap(&pids);
        fs::remove_dir_all(dir).unwrap();
    }

    /// A failure of the CLI's own server connection ends the slot, early line or
    /// not; so does a final line after an early one that is a script error,
    /// another early line, or unclassified. Each leaves one notice.
    #[test]
    fn a_lost_connection_or_a_broken_final_line_ends_the_slot() {
        let dir = std::env::temp_dir().join(format!("imux-ending-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir(&dir).unwrap();
        let cli = fake(&dir);
        let notices = Notices::default();
        let pool = Connections::default();
        let route = job("one");
        let activate = |args: &str| {
            pool.activate(&cli, &route.host, "physical", "one", args, Instant::now() + REFRESH_TIMEOUT, MIN_LEFT,
                          notice(&notices))
        };
        let park = || {
            assert!(pool.layout(&cli, &route, "{}", Instant::now() + REFRESH_TIMEOUT, &AtomicBool::new(false))
                .unwrap().is_ok());
        };
        // The answer still reaches the Enter as data; the next Enter goes one-shot.
        park();
        let reply = activate("lost").unwrap().unwrap();
        assert_eq!((reply["outcome"].as_str(), reply["connection_lost"].as_bool()), (Some("none"), Some(true)));
        wait_ended(&pool, "one");
        assert!(activate("tab").is_none());
        assert_eq!(notices.take(), None);

        park();
        assert_eq!(activate("early-lost").unwrap().unwrap()["focus_pending"], true);
        let text = late(&notices);
        assert!(text.starts_with("Build tab on build: The session opened, but Rex could not focus"), "{text}");
        wait_ended(&pool, "one");
        assert!(activate("tab").is_none());

        for action in ["early-uncaught", "early-early", "early-unclassified"] {
            park();
            assert_eq!(activate(action).unwrap().unwrap()["focus_pending"], true, "{action}");
            let text = late(&notices);
            assert!(text.starts_with(&format!("Build tab on build: {FOCUS_UNCONFIRMED}")), "{action}: {text}");
            wait_ended(&pool, "one");
            assert!(activate("tab").is_none(), "{action} kept its connection");
            assert_eq!(notices.take(), None, "{action}");
        }
        // One commit per Enter, and nothing after a slot ended reached it.
        let children = fs::read_to_string(dir.join("children")).unwrap();
        let pids: Vec<_> = children.lines().collect();
        assert_eq!(pids.len(), 5);
        let logged: Vec<_> = actions(&dir).lines().map(|line| line.split_once(' ').unwrap().1.to_owned()).collect();
        assert_eq!(logged, ["lost", "early-lost", "early-uncaught", "early-early", "early-unclassified"]);
        drop(pool);
        reap(&pids);
        fs::remove_dir_all(dir).unwrap();
    }

    /// A commit queued behind a focus phase is never written once the slot
    /// ends, nor once too little of its deadline is left: both answer None, so
    /// the Enter decides again, and the connection stays for the second case.
    #[test]
    fn a_commit_queued_behind_a_focus_phase_is_written_only_in_time() {
        let dir = std::env::temp_dir().join(format!("imux-queued-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir(&dir).unwrap();
        let cli = fake(&dir);
        let notices = Notices::default();
        let pool = Connections::default();
        let route = job("one");
        let commit_with = |args: &str, deadline: Duration, min_left: Duration| {
            pool.activate(&cli, &route.host, "physical", "one", args, Instant::now() + deadline, min_left,
                          notice(&notices))
        };
        let commit = |args: &str, deadline: Duration| commit_with(args, deadline, MIN_LEFT);
        assert!(pool.layout(&cli, &route, "{}", Instant::now() + REFRESH_TIMEOUT, &AtomicBool::new(false))
            .unwrap().is_ok());
        // The second Enter queues while the first's focus phase runs (1 s). It
        // needs 1 s of its 1.5 s deadline, so by then it is too late to write.
        let started = Instant::now();
        assert_eq!(commit("early-slow", REFRESH_TIMEOUT).unwrap().unwrap()["focus_pending"], true);
        assert!(commit_with("too-late", Duration::from_millis(1500), Duration::from_secs(1)).is_none());
        assert!(started.elapsed() >= Duration::from_millis(900), "the commit did not wait for the focus phase");
        // That said nothing about the connection: it is kept.
        assert_eq!(commit("tab", REFRESH_TIMEOUT).unwrap().unwrap()["focused"], true);

        // A commit queued while the slot ends is answered "not written".
        assert_eq!(commit("early-then-exit", REFRESH_TIMEOUT).unwrap().unwrap()["focus_pending"], true);
        assert!(commit("queued", REFRESH_TIMEOUT).is_none());
        let text = late(&notices);
        assert!(text.starts_with(&format!("Build tab on build: {FOCUS_UNCONFIRMED}")), "{text}");
        assert_eq!(notices.take(), None);
        wait_ended(&pool, "one");
        assert!(commit("tab", REFRESH_TIMEOUT).is_none());
        let children = fs::read_to_string(dir.join("children")).unwrap();
        let pids: Vec<_> = children.lines().collect();
        assert_eq!(pids.len(), 1);
        assert_eq!(actions(&dir), format!("{0} early-slow\n{0} tab\n{0} early-then-exit\n", pids[0]));
        drop(pool);
        reap(&pids);
        fs::remove_dir_all(dir).unwrap();
    }
}
