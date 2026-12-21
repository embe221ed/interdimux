//! One dedicated CLI connection per remote host, kept ready for Enter (M-798).
//!
//! The catalog starts it from its own routes: each host with live rows whose
//! host id and forward socket (or direct endpoint) are known. Every open
//! touches it, and a host whose cached rows went stale keeps it. It verifies
//! its host itself with `server.status` and holds no
//! session while idle: a commit attaches its target session only to focus it,
//! detaches it once the reply went out, and says so in a trailing
//! `{done, detached}` line. While idle it pings with `server.whoami`. It closes
//! once no open touched it for 30 min, when idle past its 4 h lifetime (both on
//! a clock that counts sleep), and on any transport failure; nothing reconnects
//! it, the next open or inventory starts another. It never carries layout or
//! metadata reads, so no read can sit ahead of an Enter.
//!
//! A commit for a tab, or a tab with one pane, answers in two lines (M-799):
//! `{selected, focus_pending}` once the Mac switched, which goes to the Enter at
//! once, then the focus result, which this connection's thread reads itself. A
//! failure there becomes a notice for the next open; nothing is ever resent.
//!
//! An Enter queues its commit only on a ready connection, after waiting at most
//! 1 s for one still starting. A commit queued behind a running focus phase is
//! written only while at least its `min_left` remains; one still queued when
//! the connection ends, or when its Enter stops waiting, is "not written". In
//! each case the Enter decides again, and nothing is replayed.

use super::{command_with, Host, LocalApp, Notices, FOCUS_CLI_TIMEOUT, FOCUS_REMOTE, OUTPUT_LIMIT};
use crate::dirs::BoundedCommand;
use serde_json::{json, Value};
use std::collections::{BTreeSet, HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, AtomicU8, Ordering};
use std::sync::mpsc::{self, RecvTimeoutError};
use std::sync::{Arc, Condvar, Mutex, MutexGuard, OnceLock};
use std::thread;
use std::time::{Duration, Instant, SystemTime};

/// Hosts with rows that get a connection; an Enter to any other uses the one-shot CLI.
const MAX_ENTER: usize = 4;
const MAX_COMMAND: usize = 64 * 1024;
/// The connect through the forward, the host check and the ready line.
const READY_DEADLINE: Duration = Duration::from_secs(8);
/// The trailing `{done, detached}` line after a commit's reply.
const DONE_DEADLINE: Duration = Duration::from_secs(5);
const PONG_DEADLINE: Duration = Duration::from_secs(5);
/// How long an Enter waits for a connection that is still starting, and what
/// that wait leaves beyond `min_left` so a one-shot commit can still start.
const START_WAIT: Duration = Duration::from_secs(1);
const START_MARGIN: Duration = Duration::from_millis(100);

/// The script's first line, so `ps` shows ` do -e -- imux:enter-connection v1`.
pub(super) const ENTER_MARKER: &str = "-- imux:enter-connection v1";

#[derive(Clone, Copy, Debug)]
pub(super) struct Bounds {
    /// `server.whoami` while idle.
    pub ping: Duration,
    /// No open touched it for this long: it closes at the next tick.
    pub idle_since_open: Duration,
    /// It closes when idle after this; the next open starts a new one.
    pub lifetime: Duration,
}

impl Default for Bounds {
    fn default() -> Self {
        Self {
            ping: Duration::from_secs(45),
            idle_since_open: Duration::from_secs(30 * 60),
            lifetime: Duration::from_secs(4 * 60 * 60),
        }
    }
}

/// Sleep-inclusive milliseconds: the idle and lifetime bounds count the hours
/// a Mac spends asleep, which `Instant` on macOS (CLOCK_UPTIME_RAW) does not.
fn sleep_inclusive_ms() -> u64 {
    crate::rex_local::monotonic_ns() / 1_000_000
}

fn millis(duration: Duration) -> u64 {
    u64::try_from(duration.as_millis()).unwrap_or(u64::MAX)
}

/// Where an Enter connection goes. One per physical host: the declarations
/// that reach it through the same endpoint share it.
#[derive(Clone, Debug, PartialEq)]
pub(super) struct EnterRoute {
    pub host_id: String,
    pub endpoint: String,
    pub tunnel: Option<PathBuf>,
    pub hosts: Vec<Host>,
    /// The host has live rows, so a connection may start for it. Rows that
    /// went stale only keep the one it has: one failed inventory never closes
    /// a working connection, while the ping, the forward's identity and the
    /// host listing still end one to a host that is gone.
    pub live: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum SlotState {
    Starting,
    Ready,
    Dead,
}

/// What a connection's thread shares with the pool and the Enters that use it.
struct Shared {
    state: Mutex<SlotState>,
    changed: Condvar,
    /// When an open last touched it, in the pool's clock's ms.
    touched: AtomicU64,
    /// A commit is running.
    busy: AtomicBool,
    /// The pool let go of it: stop waiting for its ready line.
    released: AtomicBool,
}

impl Shared {
    fn state(&self) -> MutexGuard<'_, SlotState> {
        self.state.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    /// Dead is final.
    fn set(&self, state: SlotState) {
        let mut current = self.state();
        if *current != SlotState::Dead {
            *current = state;
        }
        drop(current);
        self.changed.notify_all();
    }
}

struct Slot {
    route: EnterRoute,
    /// The forward's identity when it started.
    socket: Option<(u64, u64)>,
    binary: PathBuf,
    /// The app whose forward this is.
    app: LocalApp,
    /// When it started, in the pool's clock's ms.
    born: u64,
    shared: Arc<Shared>,
    sender: mpsc::Sender<Commit>,
}

impl Slot {
    /// The replace rule: a connection that ended, goes elsewhere, belongs to
    /// another CLI or app, or is idle past its lifetime is not reused.
    fn reusable(&self, route: &EnterRoute, socket: Option<(u64, u64)>, binary: &Path, app: &LocalApp,
                lifetime: Duration, now: u64) -> bool {
        *self.shared.state() != SlotState::Dead
            && self.route.endpoint == route.endpoint
            && self.route.tunnel == route.tunnel
            && self.socket == socket
            && self.binary == binary
            && self.app == *app
            && (now.saturating_sub(self.born) < millis(lifetime) || self.shared.busy.load(Ordering::Relaxed))
    }
}

impl Drop for Slot {
    fn drop(&mut self) {
        // Its sender goes with it, so an idle thread ends at once and kills its
        // process; one still connecting stops waiting for its ready line.
        self.shared.released.store(true, Ordering::Relaxed);
    }
}

struct Commit {
    args: String,
    deadline: Instant,
    /// The least time before `deadline` in which this commit may still be written.
    min_left: Duration,
    reply: mpsc::Sender<CommitReply>,
    notice: FocusNotice,
    /// QUEUED until the connection takes it (TAKEN, then it may be written) or
    /// its Enter stops waiting (ABANDONED, then it never is). Whichever comes
    /// first wins, so an Enter that gave up knows nothing was written.
    claim: Arc<AtomicU8>,
}

const QUEUED: u8 = 0;
const TAKEN: u8 = 1;
const ABANDONED: u8 = 2;

enum CommitReply {
    /// `{selected, focus_pending}`: the connection reads the focus result itself.
    Early(Value),
    Final(Value),
    /// Nothing reached the connection, so the one-shot CLI may run.
    NotWritten,
    /// A transport failure after the write: never resent.
    Failed(String),
}

/// Where a focus failure after the early line goes: the queue the next open
/// reads, under the row's name, which Rust keeps.
pub(super) struct FocusNotice {
    pub notices: Notices,
    pub label: String,
}

const FOCUS_UNCONFIRMED: &str = "The session opened, but Rex did not confirm the focus:";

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

/// A CLI found unable to stream lines is not tried again until it changes.
fn cli_identity(binary: &Path) -> (PathBuf, Option<SystemTime>) {
    (binary.to_owned(), std::fs::metadata(binary).and_then(|metadata| metadata.modified()).ok())
}

fn script() -> &'static str {
    static SCRIPT: OnceLock<String> = OnceLock::new();
    SCRIPT.get_or_init(|| {
        format!(
            "{ENTER_MARKER}\nlocal function focus(target, conn)\n{FOCUS_REMOTE}\nend\n{}",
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

/// The trailing line of every commit: the script detached what it attached.
/// Anything else, or nothing in time, ends the connection: an attached idle
/// reader would receive all that session's events.
fn detached(process: &mut BoundedCommand) -> bool {
    process
        .read_line_until(Instant::now() + DONE_DEADLINE, || false)
        .ok()
        .and_then(|line| serde_json::from_slice::<Value>(&line).ok())
        .is_some_and(|line| line["done"] == true && line["detached"] == true)
}

fn ping(process: &mut BoundedCommand) -> bool {
    process
        .exchange_line(b"{\"op\":\"ping\"}\n", Instant::now() + PONG_DEADLINE, || false)
        .and_then(Result::ok)
        .and_then(|line| serde_json::from_slice::<Value>(&line).ok())
        .is_some_and(|reply| reply["pong"] == true)
}

pub(super) struct EnterConnections {
    slots: Mutex<HashMap<String /* host_id */, Slot>>,
    legacy: Arc<Mutex<HashSet<(PathBuf, Option<SystemTime>)>>>,
    bounds: Bounds,
    /// Milliseconds on a clock that counts sleep; tests move it.
    clock: fn() -> u64,
}

impl Default for EnterConnections {
    fn default() -> Self {
        Self {
            slots: Mutex::default(),
            legacy: Arc::default(),
            bounds: Bounds::default(),
            clock: sleep_inclusive_ms,
        }
    }
}

impl EnterConnections {
    fn slots(&self) -> MutexGuard<'_, HashMap<String, Slot>> {
        self.slots.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    /// Keep one connection per host in `routes`, touching each. Never blocks:
    /// a new connection connects on its own thread, and only for a route with
    /// live rows. A connection stays while a route of its host still uses its
    /// endpoint, stale rows included, and it is still reusable there; a host
    /// no longer in `routes` (no rows, or a changed host id) loses it.
    pub(super) fn ensure(&self, binary: &Path, app: &LocalApp, routes: &[EnterRoute]) {
        let now = (self.clock)();
        let legacy = self.legacy.lock().unwrap_or_else(|p| p.into_inner()).contains(&cli_identity(binary));
        let mut slots = self.slots();
        // A host keeps the endpoint its connection uses while that is still one
        // of its routes, so two declarations of one host never take turns.
        slots.retain(|host_id, slot| {
            let Some(route) = routes.iter().find(|route| route.host_id == *host_id
                && route.endpoint == slot.route.endpoint) else { return false };
            let socket = socket_identity(route.tunnel.as_deref());
            if !slot.reusable(route, socket, binary, app, self.bounds.lifetime, now) {
                return false;
            }
            slot.shared.touched.store(now, Ordering::Relaxed);
            slot.route.hosts.clone_from(&route.hosts);
            true
        });
        if legacy {
            return;
        }
        // Hosts that have one keep it: a fifth host never displaces them.
        for route in routes.iter().filter(|route| route.live) {
            if slots.len() >= MAX_ENTER {
                break;
            }
            if slots.contains_key(&route.host_id) {
                continue;
            }
            let socket = socket_identity(route.tunnel.as_deref());
            let slot = self.start(route.clone(), socket, binary, app, now);
            slots.insert(route.host_id.clone(), slot);
        }
    }

    fn start(&self, route: EnterRoute, socket: Option<(u64, u64)>, binary: &Path, app: &LocalApp, now: u64) -> Slot {
        let shared = Arc::new(Shared {
            state: Mutex::new(SlotState::Starting),
            changed: Condvar::new(),
            touched: AtomicU64::new(now),
            busy: AtomicBool::new(false),
            released: AtomicBool::new(false),
        });
        let (sender, receiver) = mpsc::channel();
        let worker = Worker {
            shared: shared.clone(),
            receiver,
            binary: binary.to_owned(),
            endpoint: route.endpoint.clone(),
            host_id: route.host_id.clone(),
            legacy: self.legacy.clone(),
            bounds: self.bounds,
            clock: self.clock,
            born: now,
        };
        if thread::Builder::new().name("imux-rex-enter".into()).spawn(move || worker.run()).is_err() {
            shared.set(SlotState::Dead);
        }
        Slot { route, socket, binary: binary.to_owned(), app: app.clone(), born: now, shared, sender }
    }

    /// At open: a connection of another Rex app process goes.
    pub(super) fn retain_app(&self, app: &LocalApp) {
        self.slots().retain(|_, slot| slot.app == *app);
    }

    /// After a host listing: a connection none of whose declarations is still
    /// listed goes.
    pub(super) fn retain_routes<'a>(&self, hosts: impl IntoIterator<Item = &'a Host>) {
        let listed: BTreeSet<&Host> = hosts.into_iter().collect();
        self.slots().retain(|_, slot| {
            slot.route.hosts.retain(|host| listed.contains(host));
            !slot.route.hosts.is_empty()
        });
    }

    /// The commit's first line: the early line of a tab or single-pane row, or
    /// its only reply. None: nothing was written, so the one-shot CLI may run.
    /// A commit that waits behind an earlier commit is not written once less
    /// than `min_left` of its deadline remains, nor once its deadline passed
    /// before the connection took it.
    #[allow(clippy::too_many_arguments)]
    pub(super) fn activate(
        &self,
        binary: &Path,
        host: &Host,
        app: &LocalApp,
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
        let (shared, sender) = {
            let mut slots = self.slots();
            let slot = slots.get(host_id)?;
            if slot.route.endpoint != endpoint || slot.binary != binary || slot.app != *app
                || !slot.route.hosts.contains(host) {
                return None;
            }
            if slot.socket != socket_identity(slot.route.tunnel.as_deref()) {
                // The forward was replaced since this connection started.
                slots.remove(host_id);
                return None;
            }
            (slot.shared.clone(), slot.sender.clone())
        };
        let (reply, receive) = mpsc::channel();
        let claim = Arc::new(AtomicU8::new(QUEUED));
        {
            // One still starting is already connecting: wait for it, but never
            // so long that a one-shot commit could no longer start.
            let left = deadline.saturating_duration_since(Instant::now());
            let wait = START_WAIT.min(left.saturating_sub(min_left + START_MARGIN));
            let (state, _) = shared
                .changed
                .wait_timeout_while(shared.state(), wait, |state| *state == SlotState::Starting)
                .unwrap_or_else(|poisoned| poisoned.into_inner());
            if *state != SlotState::Ready {
                return None;
            }
            // Queued under the state lock, so a connection that ends meanwhile
            // still answers it. From here there is no one-shot fallback but
            // "not written".
            sender
                .send(Commit { args: format!("{args}\n"), deadline, min_left, reply, notice, claim: claim.clone() })
                .ok()?;
        }
        match receive.recv_timeout(deadline.saturating_duration_since(Instant::now())) {
            Ok(CommitReply::Early(reply) | CommitReply::Final(reply)) => Some(Ok(reply)),
            Ok(CommitReply::NotWritten) => None,
            Ok(CommitReply::Failed(error)) => Some(Err(error)),
            // Still queued, behind an earlier commit's focus phase or done
            // line: the connection never took it, and now never will.
            Err(_) if claim.compare_exchange(QUEUED, ABANDONED, Ordering::AcqRel, Ordering::Acquire).is_ok() => None,
            // Loss of a reply after submission never replays a GUI action.
            Err(_) => Some(Err(
                "The Rex connection ended before confirming the switch. Refresh the picker.".into(),
            )),
        }
    }
}

/// A connection's own thread: connect, then commits and pings until it ends.
struct Worker {
    shared: Arc<Shared>,
    receiver: mpsc::Receiver<Commit>,
    binary: PathBuf,
    endpoint: String,
    host_id: String,
    legacy: Arc<Mutex<HashSet<(PathBuf, Option<SystemTime>)>>>,
    bounds: Bounds,
    clock: fn() -> u64,
    born: u64,
}

impl Drop for Worker {
    fn drop(&mut self) {
        // Also after a panic: no Enter may wait on, or queue for, a dead thread.
        self.shared.set(SlotState::Dead);
    }
}

impl Worker {
    fn run(self) {
        let mut process = self.connect();
        if let Some(process) = process.as_mut() {
            self.shared.set(SlotState::Ready);
            self.serve(process);
        }
        self.end();
        // Dropping the process kills its process group.
        drop(process);
    }

    fn connect(&self) -> Option<BoundedCommand> {
        let mut cli = command_with(&self.binary, Some(&self.endpoint), FOCUS_CLI_TIMEOUT);
        let args = json!({"host_id": self.host_id}).to_string();
        cli.args(["do", "-e", script(), "--args", &args]);
        let mut process = BoundedCommand::interactive(cli, Instant::now() + READY_DEADLINE, OUTPUT_LIMIT).ok()?;
        let line = process.first_line(|| self.shared.released.load(Ordering::Relaxed)).ok()?;
        let ready: Value = serde_json::from_slice(&line).ok()?;
        if ready["imux_enter_legacy"] == true {
            // This CLI cannot stream lines: no connection is started for it again.
            self.legacy.lock().unwrap_or_else(|p| p.into_inner()).insert(cli_identity(&self.binary));
            return None;
        }
        (ready["imux_enter_connection"] == true && ready["host_id"] == self.host_id.as_str()).then_some(process)
    }

    fn serve(&self, process: &mut BoundedCommand) {
        loop {
            match self.receiver.recv_timeout(self.bounds.ping) {
                Ok(commit) => {
                    if !self.commit(process, commit) || self.expired() {
                        return;
                    }
                }
                Err(RecvTimeoutError::Timeout) => {
                    if self.expired() || !ping(process) {
                        return;
                    }
                }
                Err(RecvTimeoutError::Disconnected) => return,
            }
        }
    }

    /// No open touched it for `idle_since_open`, or it outlived its lifetime,
    /// sleep included: after a night asleep the first tick closes it.
    fn expired(&self) -> bool {
        let now = (self.clock)();
        let idle = now.saturating_sub(self.shared.touched.load(Ordering::Relaxed));
        idle >= millis(self.bounds.idle_since_open) || now.saturating_sub(self.born) >= millis(self.bounds.lifetime)
    }

    /// One commit; false ends the connection.
    fn commit(&self, process: &mut BoundedCommand, commit: Commit) -> bool {
        if commit.deadline.saturating_duration_since(Instant::now()) < commit.min_left {
            // It waited behind a focus phase for too long. Nothing is written, so
            // the Enter can start it afresh or give up cleanly; the connection is fine.
            let _ = commit.reply.send(CommitReply::NotWritten);
            return true;
        }
        if commit.claim.compare_exchange(QUEUED, TAKEN, Ordering::AcqRel, Ordering::Acquire).is_err() {
            // Its Enter stopped waiting and was told nothing was written.
            return true;
        }
        self.shared.busy.store(true, Ordering::Relaxed);
        let keep = self.exchange(process, commit);
        self.shared.busy.store(false, Ordering::Relaxed);
        keep
    }

    fn exchange(&self, process: &mut BoundedCommand, commit: Commit) -> bool {
        let Some(first) = process.exchange_line(commit.args.as_bytes(), commit.deadline, || false) else {
            // Not a byte reached the connection: the Enter may use the one-shot CLI.
            self.shared.set(SlotState::Dead);
            let _ = commit.reply.send(CommitReply::NotWritten);
            return false;
        };
        let first = confirm_focus(first);
        let pending = first.as_ref().is_ok_and(early);
        let mut keep = first.as_ref().is_ok_and(keeps_slot);
        if !keep {
            // Before the Enter hears: its next Enter must not pick this connection.
            self.shared.set(SlotState::Dead);
        }
        let reply = match first {
            Ok(reply) if pending => CommitReply::Early(reply),
            Ok(reply) => CommitReply::Final(reply),
            Err(error) => CommitReply::Failed(error),
        };
        // The Enter gets its answer now, early or final.
        keep &= commit.reply.send(reply).is_ok();
        if pending {
            // Still under the commit's deadline; a later commit waits behind it.
            let last = confirm_focus(process.read_line(|| false));
            keep &= finish_focus(&commit.notice, last);
        }
        keep && detached(process)
    }

    fn end(&self) {
        self.shared.set(SlotState::Dead);
        // An Enter queues only while the state is Ready, under its lock, so every
        // commit queued before this is in the channel now, never written.
        while let Ok(commit) = self.receiver.try_recv() {
            let _ = commit.reply.send(CommitReply::NotWritten);
        }
    }
}

#[cfg(test)]
impl EnterConnections {
    pub(super) fn with_bounds(bounds: Bounds) -> Self {
        Self { bounds, ..Self::default() }
    }

    fn with_clock(bounds: Bounds, clock: fn() -> u64) -> Self {
        Self { bounds, clock, ..Self::default() }
    }

    fn state(&self, host_id: &str) -> Option<SlotState> {
        self.slots().get(host_id).map(|slot| *slot.shared.state())
    }

    /// True once the host's connection is ready; false if it ended or is missing.
    pub(super) fn wait_ready(&self, host_id: &str) -> bool {
        let until = Instant::now() + Duration::from_secs(5);
        loop {
            match self.state(host_id) {
                Some(SlotState::Ready) => return true,
                Some(SlotState::Starting) if Instant::now() < until => thread::sleep(Duration::from_millis(5)),
                _ => return false,
            }
        }
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::fs;
    use std::os::unix::fs::PermissionsExt;

    const PHYSICAL: &str = "physical";

    fn declared(name: &str, host_id: &str) -> Host {
        Host { label: name.into(), id: name.into(), host_id: host_id.into(), endpoints: vec![name.into()] }
    }

    /// A host reached at `endpoint`; the fake reads its mode from the endpoint.
    fn route_to(endpoint: &str, host_id: &str) -> EnterRoute {
        EnterRoute {
            host_id: host_id.into(),
            endpoint: endpoint.into(),
            tunnel: None,
            hosts: vec![declared(endpoint, host_id)],
            live: true,
        }
    }

    fn route(endpoint: &str) -> EnterRoute {
        route_to(endpoint, PHYSICAL)
    }

    fn app(n: u32) -> LocalApp {
        LocalApp { pid: n, birth: format!("birth-{n}") }
    }

    /// A fake Enter connection: the ready line for the host its `--args` name,
    /// a pong per ping, then one answer and a done line per action line, as the
    /// Enter script would give them. The endpoint (`--server=`) picks a mode.
    fn fake(dir: &Path) -> PathBuf {
        let cli = dir.join("rex");
        fs::write(
            &cli,
            r#"#!/bin/sh
root=${0%/*}
mode=${4#--server=}
printf '%s\n' "$$" >> "$root/children"
printf '%s\n' "$3" >> "$root/timeouts"
case "$7" in "-- imux:enter-connection v1"*) ;; *) exit 9 ;; esac
host_id=${9#*\"host_id\":\"}
host_id=${host_id%%\"*}
case "$mode" in
    legacy) printf '%s\n' '{"imux_enter_legacy":true}'; exit 0 ;;
    wrong-host) printf '%s\n' '{"imux_enter_connection":true,"host_id":"replaced"}'; exit 0 ;;
    slow*) sleep "${mode#slow}" ;;
esac
printf '{"imux_enter_connection":true,"host_id":"%s"}\n' "$host_id"
early='{"selected":true,"focus_pending":true}'
while IFS= read -r action; do
    if [ "$action" = '{"op":"ping"}' ]; then
        printf '%s\n' "$$" >> "$root/pings"
        case "$mode" in
            noping) printf '%s\n' '{"error":"ping failed"}' ;;
            *) printf '%s\n' '{"pong":true}' ;;
        esac
        continue
    fi
    printf '%s %s\n' "$$" "$action" >> "$root/actions"
    detached=true
    case "$action" in
        lose-reply) exit 1 ;;
        not-attached) printf '%s\n' '{"error":"x","outcome":"none","not_attached":true}' ;;
        timeout) printf '%s\n' '{"error":"Rex RPC code=timeout","code":"timeout","outcome":"unknown"}' ;;
        unavailable) printf '%s\n' '{"error":"Rex RPC code=client_unavailable","code":"client_unavailable","stale_client":true,"outcome":"unknown"}' ;;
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
        # The session it attached could not be detached.
        undetached) printf '%s\n' '{"selected":true,"focused":true}'; detached=false ;;
        bad-done) printf '%s\n%s\n' '{"selected":true,"focused":true}' '{"done":false}'; continue ;;
        # The done line comes 1 s after the reply: a slow detach.
        slow-done) printf '%s\n' '{"selected":true,"focused":true}'; sleep 1 ;;
        # Its reply and done line, then the process ends while the slot is idle.
        exit-after) printf '%s\n%s\n' '{"selected":true,"focused":true}' '{"done":true,"detached":true}'; exit 0 ;;
        *) printf '%s\n' '{"selected":true,"focused":true}' ;;
    esac
    printf '{"done":true,"detached":%s}\n' "$detached"
done
"#,
        )
        .unwrap();
        fs::set_permissions(&cli, fs::Permissions::from_mode(0o700)).unwrap();
        // The first start of a new executable can be slow; keep it out of short waits.
        let _ = std::process::Command::new(&cli).output();
        let _ = fs::remove_file(dir.join("children"));
        let _ = fs::remove_file(dir.join("timeouts"));
        cli
    }

    fn scratch(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("imux-enter-conn-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir(&dir).unwrap();
        dir
    }

    const MIN_LEFT: Duration = Duration::from_millis(200);
    const DEADLINE: Duration = Duration::from_secs(8);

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

    fn lines(dir: &Path, name: &str) -> Vec<String> {
        fs::read_to_string(dir.join(name)).unwrap_or_default().lines().map(str::to_owned).collect()
    }

    fn actions(dir: &Path) -> String {
        fs::read_to_string(dir.join("actions")).unwrap_or_default()
    }

    fn wait_ended(pool: &EnterConnections, host_id: &str) {
        let ended = Instant::now() + Duration::from_secs(3);
        while pool.state(host_id).is_some_and(|state| state != SlotState::Dead) {
            assert!(Instant::now() < ended, "the connection to {host_id} was kept");
            thread::sleep(Duration::from_millis(5));
        }
    }

    fn wait_for(what: &str, done: impl Fn() -> bool) {
        let until = Instant::now() + Duration::from_secs(5);
        while !done() {
            assert!(Instant::now() < until, "timed out waiting for {what}");
            thread::sleep(Duration::from_millis(5));
        }
    }

    fn alive(pid: &str) -> bool {
        extern "C" {
            fn kill(pid: i32, signal: i32) -> i32;
        }
        unsafe { kill(pid.parse().unwrap(), 0) == 0 }
    }

    fn reap(pids: &[String]) {
        let deadline = Instant::now() + Duration::from_secs(3);
        for pid in pids {
            while alive(pid) {
                assert!(Instant::now() < deadline, "connection process {pid} outlived its slot");
                thread::sleep(Duration::from_millis(5));
            }
        }
    }

    /// Commit `args` on `route`'s host, as `app`.
    fn commit_on(pool: &EnterConnections, cli: &Path, route: &EnterRoute, app: &LocalApp, args: &str,
                 deadline: Duration, min_left: Duration, notices: &Notices) -> Option<Result<Value, String>> {
        pool.activate(cli, &route.hosts[0], app, &route.host_id, &route.endpoint, args,
                      Instant::now() + deadline, min_left, notice(notices))
    }

    /// Keep a connection for `route` and wait until it is ready.
    fn keep(pool: &EnterConnections, cli: &Path, route: &EnterRoute) {
        pool.ensure(cli, &app(1), std::slice::from_ref(route));
        assert!(pool.wait_ready(&route.host_id), "the connection to {} did not start", route.endpoint);
    }

    #[test]
    fn reuses_only_the_verified_route_and_never_retries_a_lost_acknowledgement() {
        let dir = scratch("verified");
        let cli = fake(&dir);
        let notices = Notices::default();
        // An older CLI streams nothing: no connection, now or at the next open.
        let old_dir = scratch("verified-legacy");
        let old_cli = fake(&old_dir);
        let old = EnterConnections::default();
        let legacy = route("legacy");
        old.ensure(&old_cli, &app(1), std::slice::from_ref(&legacy));
        wait_ended(&old, PHYSICAL);
        assert!(commit_on(&old, &old_cli, &legacy, &app(1), "tab", DEADLINE, MIN_LEFT, &notices).is_none());
        old.ensure(&old_cli, &app(1), std::slice::from_ref(&legacy));
        old.ensure(&old_cli, &app(1), &[route("one")]);
        assert!(old.state(PHYSICAL).is_none());
        assert_eq!(lines(&old_dir, "children").len(), 1);
        // A ready line for another host is not a connection to this one.
        let pool = EnterConnections::default();
        let wrong = route("wrong-host");
        pool.ensure(&cli, &app(1), std::slice::from_ref(&wrong));
        wait_ended(&pool, PHYSICAL);
        assert!(commit_on(&pool, &cli, &wrong, &app(1), "tab", DEADLINE, MIN_LEFT, &notices).is_none());
        reap(&lines(&old_dir, "children"));
        fs::remove_dir_all(old_dir).unwrap();

        let one = route("one");
        keep(&pool, &cli, &one);
        let activate = |host: &Host, physical: &str, endpoint: &str, owner: &LocalApp, args: &str| {
            pool.activate(&cli, host, owner, physical, endpoint, args, Instant::now() + DEADLINE, MIN_LEFT,
                          notice(&notices))
        };
        let mut replaced = one.hosts[0].clone();
        replaced.endpoints.push("replacement".into());
        assert!(activate(&replaced, PHYSICAL, "one", &app(1), "incorrect").is_none());
        assert!(activate(&one.hosts[0], "replacement", "one", &app(1), "incorrect").is_none());
        assert!(activate(&one.hosts[0], PHYSICAL, "elsewhere", &app(1), "incorrect").is_none());
        assert!(activate(&one.hosts[0], PHYSICAL, "one", &app(2), "incorrect").is_none());
        assert!(pool.activate(&dir.join("other-rex"), &one.hosts[0], &app(1), PHYSICAL, "one", "incorrect",
                              Instant::now() + DEADLINE, MIN_LEFT, notice(&notices)).is_none());
        let on_one = |args: &str| activate(&one.hosts[0], PHYSICAL, "one", &app(1), args);
        assert_eq!(on_one("tab").unwrap().unwrap()["focused"], true);
        assert_eq!(on_one("pane").unwrap().unwrap()["focused"], true);
        // A classified failure is the script's answer, returned as data. It
        // describes the app's client, not this connection, so the slot stays.
        let failure = on_one("not-attached").unwrap().unwrap();
        assert_eq!((failure["not_attached"].as_bool(), failure["outcome"].as_str()), (Some(true), Some("none")));
        let failure = on_one("timeout").unwrap().unwrap();
        assert_eq!((failure["code"].as_str(), failure["outcome"].as_str()), (Some("timeout"), Some("unknown")));
        let failure = on_one("unavailable").unwrap().unwrap();
        assert_eq!(failure["code"], "client_unavailable");
        assert_eq!(on_one("tab").unwrap().unwrap()["focused"], true);
        // Some(Err) is terminal for this Enter; None would replay the action.
        assert!(on_one("lose-reply").unwrap().is_err());
        wait_ended(&pool, PHYSICAL);
        assert!(on_one("tab").is_none());
        // The next open starts one new connection; a script error ends that one.
        keep(&pool, &cli, &one);
        assert_eq!(on_one("uncaught").unwrap().unwrap()["uncaught"], true);
        wait_ended(&pool, PHYSICAL);
        assert!(on_one("tab").is_none());
        assert_eq!(notices.take(), None);
        let pids = lines(&dir, "children");
        assert_eq!(pids.len(), 3, "{pids:?}");
        assert_eq!(
            actions(&dir),
            format!("{0} tab\n{0} pane\n{0} not-attached\n{0} timeout\n{0} unavailable\n{0} tab\n{0} lose-reply\n\
                     {1} uncaught\n", pids[1], pids[2])
        );
        // These connections carry focus commits, so they get the longer CLI timeout.
        assert_eq!(fs::read_to_string(dir.join("timeouts")).unwrap(), "--timeout=10s\n".repeat(3));
        reap(&pids);
        fs::remove_dir_all(dir).unwrap();
    }

    /// Acceptance: open, reopen, Enter: one process, touched by each open,
    /// serves the Enter; concurrent opens while it starts never start a second.
    #[test]
    fn every_open_touches_one_connection_per_host_and_it_serves_enter() {
        let dir = scratch("one-per-host");
        let cli = fake(&dir);
        let notices = Notices::default();
        let pool = EnterConnections::default();
        // Still starting while five opens touch it, two of them at once.
        let one = route("slow0.4");
        thread::scope(|scope| {
            for _ in 0..2 {
                scope.spawn(|| {
                    pool.ensure(&cli, &app(1), std::slice::from_ref(&one));
                    pool.ensure(&cli, &app(1), std::slice::from_ref(&one));
                });
            }
        });
        assert_eq!(pool.state(PHYSICAL), Some(SlotState::Starting));
        pool.ensure(&cli, &app(1), std::slice::from_ref(&one));
        // An Enter while it starts waits for it, and it serves that Enter.
        let reply = commit_on(&pool, &cli, &one, &app(1), "tab", DEADLINE, MIN_LEFT, &notices);
        assert_eq!(reply.unwrap().unwrap()["focused"], true);
        pool.ensure(&cli, &app(1), std::slice::from_ref(&one));
        assert_eq!(commit_on(&pool, &cli, &one, &app(1), "tab", DEADLINE, MIN_LEFT, &notices).unwrap().unwrap()
                       ["focused"], true);
        let pids = lines(&dir, "children");
        assert_eq!(pids.len(), 1, "{pids:?}");
        assert_eq!(actions(&dir), format!("{0} tab\n{0} tab\n", pids[0]));

        // Five hosts: four connections, and a fifth never displaces them.
        let hosts: Vec<_> = (0..5).map(|n| route_to(&format!("host-{n}"), &format!("host:{n}"))).collect();
        pool.ensure(&cli, &app(1), &hosts);
        for host in &hosts[..4] {
            assert!(pool.wait_ready(&host.host_id), "{}", host.host_id);
        }
        assert!(pool.state("host:4").is_none());
        assert!(pool.state(PHYSICAL).is_none(), "a host without rows kept its connection");
        let mut reversed = hosts.clone();
        reversed.reverse();
        pool.ensure(&cli, &app(1), &reversed);
        assert!(pool.state("host:4").is_none());
        assert_eq!(lines(&dir, "children").len(), 5);
        assert!(commit_on(&pool, &cli, &hosts[4], &app(1), "tab", DEADLINE, MIN_LEFT, &notices).is_none());
        reap(&pids);
        drop(pool);
        // Closing the picker reaps every connection, used or not.
        reap(&lines(&dir, "children"));
        fs::remove_dir_all(dir).unwrap();
    }

    /// While idle it pings and stays ready; a failed ping ends it, and the next
    /// open starts exactly one new connection.
    #[test]
    fn idle_connections_ping_and_a_failed_ping_ends_one() {
        let dir = scratch("ping");
        let cli = fake(&dir);
        let notices = Notices::default();
        let pool = EnterConnections::with_bounds(Bounds { ping: Duration::from_millis(50), ..Bounds::default() });
        let one = route("one");
        keep(&pool, &cli, &one);
        wait_for("three pings", || lines(&dir, "pings").len() >= 3);
        assert_eq!(pool.state(PHYSICAL), Some(SlotState::Ready));
        assert_eq!(commit_on(&pool, &cli, &one, &app(1), "tab", DEADLINE, MIN_LEFT, &notices).unwrap().unwrap()
                       ["focused"], true);
        let first = lines(&dir, "children");
        assert_eq!(first.len(), 1);
        assert!(lines(&dir, "pings").iter().all(|pid| *pid == first[0]));

        let refusing = route("noping");
        pool.ensure(&cli, &app(1), std::slice::from_ref(&refusing));
        reap(&first);
        wait_ended(&pool, PHYSICAL);
        assert!(commit_on(&pool, &cli, &refusing, &app(1), "tab", DEADLINE, MIN_LEFT, &notices).is_none());
        pool.ensure(&cli, &app(1), std::slice::from_ref(&one));
        assert!(pool.wait_ready(PHYSICAL));
        pool.ensure(&cli, &app(1), std::slice::from_ref(&one));
        let pids = lines(&dir, "children");
        assert_eq!(pids.len(), 3, "{pids:?}");
        reap(&pids[1..2]);
        drop(pool);
        reap(&pids);
        fs::remove_dir_all(dir).unwrap();
    }

    /// Closed once no open touched it for `idle_since_open`, and when idle past
    /// its lifetime; an open past the lifetime replaces it at once.
    #[test]
    fn idle_and_lifetime_bounds_close_a_connection() {
        // The lifetime starts before the CLI handshake. Advance the worker's
        // clock explicitly so startup time cannot eat into the test interval.
        static NOW: AtomicU64 = AtomicU64::new(0);
        let clock = || NOW.load(Ordering::Relaxed);
        let dir = scratch("bounds");
        let cli = fake(&dir);
        let one = route("one");
        let idle = EnterConnections::with_clock(Bounds {
            ping: Duration::from_millis(20), idle_since_open: Duration::from_millis(400), ..Bounds::default()
        }, clock);
        keep(&idle, &cli, &one);
        // Opens keep touching it past the idle bound.
        for _ in 0..4 {
            NOW.fetch_add(200, Ordering::Relaxed);
            idle.ensure(&cli, &app(1), std::slice::from_ref(&one));
        }
        let pings = lines(&dir, "pings").len();
        wait_for("a ping after touching the connection", || lines(&dir, "pings").len() >= pings + 2);
        assert_eq!(idle.state(PHYSICAL), Some(SlotState::Ready));
        NOW.fetch_add(400, Ordering::Relaxed);
        wait_ended(&idle, PHYSICAL);
        reap(&lines(&dir, "children"));

        let short = EnterConnections::with_clock(Bounds {
            ping: Duration::from_secs(60), lifetime: Duration::from_millis(300), ..Bounds::default()
        }, clock);
        keep(&short, &cli, &one);
        NOW.fetch_add(350, Ordering::Relaxed);
        // Idle past its lifetime: the open replaces it at once.
        keep(&short, &cli, &one);
        let pids = lines(&dir, "children");
        assert_eq!(pids.len(), 3, "{pids:?}");
        reap(&pids[..2]);
        drop(short);
        reap(&pids);

        // With no open at all, the connection's own idle tick closes it once
        // its lifetime is over, well before the 30 min idle bound.
        let aged = EnterConnections::with_clock(Bounds {
            ping: Duration::from_millis(20), lifetime: Duration::from_millis(300), ..Bounds::default()
        }, clock);
        keep(&aged, &cli, &one);
        NOW.fetch_add(299, Ordering::Relaxed);
        // One ping could already be in flight when the clock advances.
        let pings = lines(&dir, "pings").len();
        wait_for("a ping just before expiry", || lines(&dir, "pings").len() >= pings + 2);
        assert_eq!(aged.state(PHYSICAL), Some(SlotState::Ready));
        NOW.fetch_add(1, Ordering::Relaxed);
        wait_ended(&aged, PHYSICAL);
        let pids = lines(&dir, "children");
        assert_eq!(pids.len(), 4, "{pids:?}");
        reap(&pids);
        fs::remove_dir_all(dir).unwrap();
    }

    /// The bounds count the time a Mac spends asleep, which `Instant` misses:
    /// after 31 min asleep the first idle tick closes the connection, and after
    /// a sleep past its lifetime the next open replaces it.
    #[test]
    fn the_bounds_count_the_time_a_mac_spends_asleep() {
        static ASLEEP_MS: AtomicU64 = AtomicU64::new(0);
        fn after_sleep() -> u64 {
            sleep_inclusive_ms() + ASLEEP_MS.load(Ordering::Relaxed)
        }
        let dir = scratch("asleep");
        let cli = fake(&dir);
        let one = route("one");
        let pinging = EnterConnections::with_clock(Bounds { ping: Duration::from_millis(20), ..Bounds::default() },
                                                   after_sleep);
        keep(&pinging, &cli, &one);
        wait_for("two pings", || lines(&dir, "pings").len() >= 2);
        assert_eq!(pinging.state(PHYSICAL), Some(SlotState::Ready));
        ASLEEP_MS.fetch_add(31 * 60 * 1000, Ordering::Relaxed);
        wait_ended(&pinging, PHYSICAL);
        reap(&lines(&dir, "children"));

        let quiet = EnterConnections::with_clock(Bounds { ping: Duration::from_secs(60), ..Bounds::default() },
                                                 after_sleep);
        keep(&quiet, &cli, &one);
        // Touched just before the lid closed; asleep past the 4 h lifetime.
        quiet.ensure(&cli, &app(1), std::slice::from_ref(&one));
        ASLEEP_MS.fetch_add(4 * 60 * 60 * 1000 + 60 * 1000, Ordering::Relaxed);
        keep(&quiet, &cli, &one);
        let pids = lines(&dir, "children");
        assert_eq!(pids.len(), 3, "{pids:?}");
        reap(&pids[..2]);
        drop(quiet);
        reap(&pids);
        fs::remove_dir_all(dir).unwrap();
    }

    /// Dropped when the forward socket, the host id or the Rex app changes:
    /// the old process exits, and the next open starts exactly one new one.
    #[test]
    fn a_changed_forward_host_id_or_app_replaces_the_connection() {
        let dir = scratch("dropped");
        let cli = fake(&dir);
        let notices = Notices::default();
        let pool = EnterConnections::default();
        let forward = dir.join("forward.sock");
        fs::write(&forward, "").unwrap();
        let mut one = route("one");
        one.tunnel = Some(forward.clone());
        keep(&pool, &cli, &one);
        // The forward replaced (a new inode at the same path): the Enter goes one-shot,
        // the old connection ends, and the next open starts one new connection.
        let replacement = dir.join("forward.new");
        fs::write(&replacement, "").unwrap();
        fs::rename(&replacement, &forward).unwrap();
        assert!(commit_on(&pool, &cli, &one, &app(1), "tab", DEADLINE, MIN_LEFT, &notices).is_none());
        reap(&lines(&dir, "children"));
        keep(&pool, &cli, &one);
        assert_eq!(lines(&dir, "children").len(), 2);
        // Replaced again, then an open: replaced at the open.
        let replacement = dir.join("forward.new");
        fs::write(&replacement, "").unwrap();
        fs::rename(&replacement, &forward).unwrap();
        keep(&pool, &cli, &one);
        let pids = lines(&dir, "children");
        assert_eq!(pids.len(), 3);
        reap(&pids[..2]);

        // The host id changed: the old key no longer matches.
        let renumbered = route_to("one", "physical:new");
        keep(&pool, &cli, &renumbered);
        assert!(pool.state(PHYSICAL).is_none());
        let pids = lines(&dir, "children");
        assert_eq!(pids.len(), 4);
        reap(&pids[..3]);

        // Another Rex app process: closed at the open, then one new connection.
        pool.retain_app(&app(1));
        assert!(pool.state("physical:new").is_some());
        pool.retain_app(&app(2));
        assert!(pool.state("physical:new").is_none());
        reap(&pids);
        pool.ensure(&cli, &app(2), std::slice::from_ref(&renumbered));
        assert!(pool.wait_ready("physical:new"));
        assert!(commit_on(&pool, &cli, &renumbered, &app(1), "tab", DEADLINE, MIN_LEFT, &notices).is_none());
        assert_eq!(commit_on(&pool, &cli, &renumbered, &app(2), "tab", DEADLINE, MIN_LEFT, &notices)
                       .unwrap().unwrap()["focused"], true);
        // An open by another app replaces it too.
        pool.ensure(&cli, &app(3), std::slice::from_ref(&renumbered));
        assert!(pool.wait_ready("physical:new"));
        let pids = lines(&dir, "children");
        assert_eq!(pids.len(), 6, "{pids:?}");
        reap(&pids[..5]);

        // A host listing that no longer declares it closes it.
        pool.retain_routes(&renumbered.hosts);
        assert!(pool.state("physical:new").is_some());
        let mut edited = renumbered.hosts[0].clone();
        edited.endpoints = vec!["ssh://elsewhere".into()];
        pool.retain_routes(&[edited]);
        assert!(pool.state("physical:new").is_none());
        reap(&pids);
        fs::remove_dir_all(dir).unwrap();
    }

    /// A trailing line that says the session stayed attached, or a malformed
    /// one, ends the connection after the Enter got its reply.
    #[test]
    fn a_session_left_attached_ends_the_connection() {
        let dir = scratch("undetached");
        let cli = fake(&dir);
        let notices = Notices::default();
        let pool = EnterConnections::default();
        let one = route("one");
        for action in ["undetached", "bad-done"] {
            keep(&pool, &cli, &one);
            let reply = commit_on(&pool, &cli, &one, &app(1), action, DEADLINE, MIN_LEFT, &notices);
            assert_eq!(reply.unwrap().unwrap()["focused"], true, "{action}");
            wait_ended(&pool, PHYSICAL);
            assert!(commit_on(&pool, &cli, &one, &app(1), "tab", DEADLINE, MIN_LEFT, &notices).is_none());
        }
        keep(&pool, &cli, &one);
        let pids = lines(&dir, "children");
        assert_eq!(pids.len(), 3);
        reap(&pids[..2]);
        assert_eq!(notices.take(), None);
        drop(pool);
        reap(&pids);
        fs::remove_dir_all(dir).unwrap();
    }

    /// M-799: the early line answers the Enter at once; the focus result is read
    /// by the connection itself, and a failure there is one notice, never a resend.
    #[test]
    fn an_early_line_answers_the_enter_and_a_late_focus_failure_is_one_notice() {
        let dir = scratch("early");
        let cli = fake(&dir);
        let notices = Notices::default();
        let pool = EnterConnections::default();
        let one = route("one");
        keep(&pool, &cli, &one);
        let activate = |args: &str| commit_on(&pool, &cli, &one, &app(1), args, DEADLINE, MIN_LEFT, &notices);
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
        wait_ended(&pool, PHYSICAL);
        assert!(activate("tab").is_none());
        // Exactly one commit per Enter: nothing was resent.
        let pids = lines(&dir, "children");
        assert_eq!(pids.len(), 1);
        assert_eq!(actions(&dir),
                   format!("{0} early-slow\n{0} tab\n{0} early-switched\n{0} tab\n{0} early-then-exit\n", pids[0]));
        drop(pool);
        reap(&pids);
        fs::remove_dir_all(dir).unwrap();
    }

    /// A failure of the CLI's own server connection ends the slot, early line or
    /// not; so does a final line after an early one that is a script error,
    /// another early line, or unclassified. Each leaves one notice.
    #[test]
    fn a_lost_connection_or_a_broken_final_line_ends_the_slot() {
        let dir = scratch("ending");
        let cli = fake(&dir);
        let notices = Notices::default();
        let pool = EnterConnections::default();
        let one = route("one");
        let activate = |args: &str| commit_on(&pool, &cli, &one, &app(1), args, DEADLINE, MIN_LEFT, &notices);
        // The answer still reaches the Enter as data; the next Enter goes one-shot.
        keep(&pool, &cli, &one);
        let reply = activate("lost").unwrap().unwrap();
        assert_eq!((reply["outcome"].as_str(), reply["connection_lost"].as_bool()), (Some("none"), Some(true)));
        wait_ended(&pool, PHYSICAL);
        assert!(activate("tab").is_none());
        assert_eq!(notices.take(), None);

        keep(&pool, &cli, &one);
        assert_eq!(activate("early-lost").unwrap().unwrap()["focus_pending"], true);
        let text = late(&notices);
        assert!(text.starts_with("Build tab on build: The session opened, but Rex could not focus"), "{text}");
        wait_ended(&pool, PHYSICAL);
        assert!(activate("tab").is_none());

        for action in ["early-uncaught", "early-early", "early-unclassified"] {
            keep(&pool, &cli, &one);
            assert_eq!(activate(action).unwrap().unwrap()["focus_pending"], true, "{action}");
            let text = late(&notices);
            assert!(text.starts_with(&format!("Build tab on build: {FOCUS_UNCONFIRMED}")), "{action}: {text}");
            wait_ended(&pool, PHYSICAL);
            assert!(activate("tab").is_none(), "{action} kept its connection");
            assert_eq!(notices.take(), None, "{action}");
        }
        // One commit per Enter, and nothing after a slot ended reached it.
        let pids = lines(&dir, "children");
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
        let dir = scratch("queued");
        let cli = fake(&dir);
        let notices = Notices::default();
        let pool = EnterConnections::default();
        let one = route("one");
        let commit_with = |args: &str, deadline: Duration, min_left: Duration| {
            commit_on(&pool, &cli, &one, &app(1), args, deadline, min_left, &notices)
        };
        let commit = |args: &str, deadline: Duration| commit_with(args, deadline, MIN_LEFT);
        keep(&pool, &cli, &one);
        // The second Enter queues while the first's focus phase runs (1 s). It
        // needs 1 s of its 1.5 s deadline, so by then it is too late to write.
        let started = Instant::now();
        assert_eq!(commit("early-slow", DEADLINE).unwrap().unwrap()["focus_pending"], true);
        assert!(commit_with("too-late", Duration::from_millis(1500), Duration::from_secs(1)).is_none());
        assert!(started.elapsed() >= Duration::from_millis(900), "the commit did not wait for the focus phase");
        // That said nothing about the connection: it is kept.
        assert_eq!(commit("tab", DEADLINE).unwrap().unwrap()["focused"], true);

        // A commit queued while the slot ends is answered "not written".
        assert_eq!(commit("early-then-exit", DEADLINE).unwrap().unwrap()["focus_pending"], true);
        assert!(commit("queued", DEADLINE).is_none());
        let text = late(&notices);
        assert!(text.starts_with(&format!("Build tab on build: {FOCUS_UNCONFIRMED}")), "{text}");
        assert_eq!(notices.take(), None);
        wait_ended(&pool, PHYSICAL);
        assert!(commit("tab", DEADLINE).is_none());
        let pids = lines(&dir, "children");
        assert_eq!(pids.len(), 1);
        assert_eq!(actions(&dir), format!("{0} early-slow\n{0} tab\n{0} early-then-exit\n", pids[0]));
        drop(pool);
        reap(&pids);
        fs::remove_dir_all(dir).unwrap();
    }

    /// A commit queued while the connection still reads an earlier commit's
    /// done line, whose own deadline passes first, was never taken: "not
    /// written", never "may have switched". The connection skips it and stays.
    #[test]
    fn a_commit_whose_deadline_passes_in_the_queue_was_not_written() {
        let dir = scratch("abandoned");
        let cli = fake(&dir);
        let notices = Notices::default();
        let pool = EnterConnections::default();
        let one = route("one");
        keep(&pool, &cli, &one);
        let started = Instant::now();
        let reply = commit_on(&pool, &cli, &one, &app(1), "slow-done", DEADLINE, MIN_LEFT, &notices);
        assert_eq!(reply.unwrap().unwrap()["focused"], true);
        assert!(started.elapsed() < Duration::from_millis(900), "the reply waited for the done line");
        let queued = Instant::now();
        let behind = commit_on(&pool, &cli, &one, &app(1), "behind", Duration::from_millis(400),
                               Duration::from_millis(100), &notices);
        assert!(behind.is_none(), "{behind:?}");
        assert!(queued.elapsed() >= Duration::from_millis(350), "it did not wait for its deadline");
        assert_eq!(commit_on(&pool, &cli, &one, &app(1), "tab", DEADLINE, MIN_LEFT, &notices).unwrap().unwrap()
                       ["focused"], true);
        let pids = lines(&dir, "children");
        assert_eq!(pids.len(), 1);
        assert_eq!(actions(&dir), format!("{0} slow-done\n{0} tab\n", pids[0]));
        drop(pool);
        reap(&pids);
        fs::remove_dir_all(dir).unwrap();
    }

    /// A connection whose process ended while it was idle takes no byte of the
    /// next commit: "not written", so that Enter may use the one-shot CLI, and
    /// the slot ends.
    #[test]
    fn a_commit_to_a_connection_that_exited_while_idle_is_not_written() {
        let dir = scratch("exited");
        let cli = fake(&dir);
        let notices = Notices::default();
        let pool = EnterConnections::default();
        let one = route("one");
        keep(&pool, &cli, &one);
        let reply = commit_on(&pool, &cli, &one, &app(1), "exit-after", DEADLINE, MIN_LEFT, &notices);
        assert_eq!(reply.unwrap().unwrap()["focused"], true);
        // The process is gone, but nothing tells the slot before its next ping.
        thread::sleep(Duration::from_millis(200));
        assert_eq!(pool.state(PHYSICAL), Some(SlotState::Ready));
        assert!(commit_on(&pool, &cli, &one, &app(1), "tab", DEADLINE, MIN_LEFT, &notices).is_none());
        wait_ended(&pool, PHYSICAL);
        let pids = lines(&dir, "children");
        assert_eq!(pids.len(), 1);
        assert_eq!(actions(&dir), format!("{} exit-after\n", pids[0]));
        drop(pool);
        reap(&pids);
        fs::remove_dir_all(dir).unwrap();
    }

    /// Rows that went stale keep their host's connection, touched, but never
    /// start one: not at first, nor once the one it had ended.
    #[test]
    fn stale_rows_keep_a_connection_but_never_start_one() {
        let dir = scratch("stale");
        let cli = fake(&dir);
        let notices = Notices::default();
        let pool = EnterConnections::default();
        let live = route("one");
        let stale = EnterRoute { live: false, ..live.clone() };
        pool.ensure(&cli, &app(1), std::slice::from_ref(&stale));
        assert!(pool.state(PHYSICAL).is_none());
        keep(&pool, &cli, &live);
        pool.ensure(&cli, &app(1), std::slice::from_ref(&stale));
        assert_eq!(pool.state(PHYSICAL), Some(SlotState::Ready));
        assert_eq!(commit_on(&pool, &cli, &stale, &app(1), "undetached", DEADLINE, MIN_LEFT, &notices)
                       .unwrap().unwrap()["focused"], true);
        wait_ended(&pool, PHYSICAL);
        pool.ensure(&cli, &app(1), std::slice::from_ref(&stale));
        assert!(pool.state(PHYSICAL).is_none());
        let pids = lines(&dir, "children");
        assert_eq!(pids.len(), 1, "{pids:?}");
        reap(&pids);
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn the_script_starts_with_its_marker_and_embeds_no_layout_read() {
        let script = script();
        assert!(script.starts_with(&format!("{ENTER_MARKER}\nlocal function focus(target, conn)\n")));
        assert!(!script.contains("local function layout()") && !script.contains("session.attach_all"));
        assert!(!script.contains("com.superlogical.terminal.title"));
    }
}
