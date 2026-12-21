//! One warm Rex connection in the native helper for local calls (M-813).
//!
//! A pre-started `rex do -e` child (`rex_local_connection.lua`) answers one
//! JSON request per line. Opens and Cmd+R collect on it instead of starting
//! a CLI process while the user waits; `call` is the generic home-server call
//! M-796 uses. A local jump can also use a ready spare. A collection can
//! always be replayed, a jump only if it never ran. Each user takes
//! the slot with `try_lock`, so a key press never queues behind background
//! work (only behind a janitor round, which is bounded and never blocks).
//!
//! The child is a warm spare: it has done its handshake and holds no event
//! subscription. A collection subscribes it (`session.attach_all`), and the
//! CLI keeps every event it is sent until it exits; `session.detach` does
//! not stop that (private-server gate, M-813). So a child serves
//! `max_uses` collections (1), exits right after the last reply, and the
//! next spare starts after that reply, off the open's critical path. An idle
//! spare is replaced at `max_age`, on a clock that counts sleep. A jump
//! also subscribes (session.attach), so it always spends the spare.

use crate::model::{Snapshot, Target};
use crate::rex::{self, RexContext};
use serde_json::{json, Value};
use std::ffi::OsString;
use std::io::{self, Read, Write};
use std::path::PathBuf;
use std::process::{Child, ChildStdin, ChildStdout, Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, OnceLock, TryLockError, Weak};
use std::thread::{self, Thread};
use std::time::{Duration, Instant};

const CONNECTION_SCRIPT: &str = include_str!("rex_local_connection.lua");
/// Test stubs recognise the resident child by this text in its argv.
pub(crate) const MARKER: &str = "-- imux-local-connection v1";
/// What the script returns when this CLI cannot stream JSON lines.
const ONESHOT_MARKER: &str = "imux-local-oneshot";
/// Methods `call` may send. Adding one needs a design note (M-813).
const CALL_METHODS: &[&str] = &["client.action"];
/// The JSON reply cap. A larger reply drops the child; the CLI answers.
const REPLY_LIMIT: usize = 64 * 1024 * 1024;
/// How often the janitor looks for a fresh child's handshake.
const PENDING_RECHECK: Duration = Duration::from_millis(50);
/// A handshake slower than this is left for the next exchange to read.
const PENDING_WATCH: Duration = Duration::from_secs(2);
/// The janitor's longest park: it catches up within this after a wake.
const JANITOR_PARK: Duration = Duration::from_secs(60);
const JANITOR_BUSY_RETRY: Duration = Duration::from_secs(1);
/// The longest a slot user waits for a janitor round. A round never blocks
/// on the child (non-blocking reads; at most a kill and reap, or a spawn).
const JANITOR_WAIT: Duration = Duration::from_millis(50);
/// `after_reply` replaces a used child at once. One it skipped (a background
/// `call` held the slot) is replaced by the janitor this long after its
/// collection, never before the reply is out.
const USED_GRACE: Duration = Duration::from_secs(1);

/// Lifetime and retry bounds. Production uses `Policy::default()`; debug
/// builds accept `INTERDIMUX_LOCAL_POLICY` (`max_age_ms=200,janitor=off`).
#[derive(Clone, Debug)]
pub(crate) struct Policy {
    /// Any child this old is replaced.
    pub max_age: Duration,
    /// With an exit-on-empty server, no child outlives this much idleness.
    pub exit_empty_linger: Duration,
    /// Collections per child. 1, the warm-spare variant: the child exits
    /// after its collection, whose subscription it could never drop. More
    /// (debug builds only) keeps a subscribed child between opens.
    pub max_uses: u64,
    /// After `backoff_after` children in a row fail before serving a
    /// collection (spawn, handshake or first collection), no spawn for this
    /// long, doubling up to `backoff_max`. A served collection resets it.
    pub backoff: Duration,
    pub backoff_max: Duration,
    pub backoff_after: u32,
    /// End to end per collection exchange, including any wait for `ready`.
    pub deadline: Duration,
    /// Run the background janitor (replacement, linger, handshake reads).
    pub janitor: bool,
}

// The design's values (M-813 §3.1), accepted by the owner. With the
// production flags (`--timeout=10s`) a child still answered after 30 s and
// after 15 min idle (3.75 ms, private server). The gate found that a child
// that has collected buffers its subscription's events: RSS 26 -> 85 MB over
// ~56,000 session-scope events, never released (`rex.wait` does not drain
// them), and per-session `session.detach` does not stop it. So `max_uses`
// is 1, the design's warm-spare variant; with it the design's 15 min
// demotion of an idle used child has nothing left to demote.
impl Default for Policy {
    fn default() -> Self {
        Self {
            max_age: Duration::from_secs(2 * 60 * 60),
            exit_empty_linger: Duration::from_secs(60),
            max_uses: 1,
            backoff: Duration::from_secs(60),
            backoff_max: Duration::from_secs(10 * 60),
            backoff_after: 3,
            deadline: Duration::from_secs(2),
            janitor: true,
        }
    }
}

impl Policy {
    fn from_env() -> Self {
        #[allow(unused_mut)]
        let mut policy = Self::default();
        #[cfg(debug_assertions)]
        if let Some(spec) = std::env::var_os("INTERDIMUX_LOCAL_POLICY") {
            policy.apply(&spec.to_string_lossy());
        }
        policy
    }

    // Compiled into release unit tests too, so CI's release run checks it.
    #[cfg(any(debug_assertions, test))]
    fn apply(&mut self, spec: &str) {
        for item in spec.split(',').map(str::trim).filter(|item| !item.is_empty()) {
            let Some((name, value)) = item.split_once('=') else { continue };
            let millis = value.parse::<u64>().ok().map(Duration::from_millis);
            match (name, millis) {
                ("max_age_ms", Some(value)) => self.max_age = value,
                ("linger_ms", Some(value)) => self.exit_empty_linger = value,
                ("backoff_ms", Some(value)) => self.backoff = value,
                ("deadline_ms", Some(value)) => self.deadline = value,
                ("max_uses", _) => self.max_uses = value.parse().unwrap_or(self.max_uses),
                ("janitor", _) => self.janitor = value != "off",
                _ => {}
            }
        }
    }
}

/// Sleep-inclusive nanoseconds. Idle and age must count the hours a Mac
/// spends asleep; `Instant` on macOS (CLOCK_UPTIME_RAW) does not. The remote
/// Enter connections (M-798) use it for their bounds too.
pub(crate) fn monotonic_ns() -> u64 {
    #[cfg(target_os = "macos")]
    {
        extern "C" {
            fn clock_gettime_nsec_np(clock_id: u32) -> u64;
        }
        const CLOCK_MONOTONIC_RAW: u32 = 4;
        unsafe { clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) }
    }
    #[cfg(not(target_os = "macos"))]
    {
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|elapsed| elapsed.as_nanos() as u64)
            .unwrap_or(0)
    }
}

fn nanos(duration: Duration) -> u64 {
    u64::try_from(duration.as_nanos()).unwrap_or(u64::MAX)
}

#[cfg(unix)]
mod fd {
    use std::io;
    use std::time::Instant;

    pub(super) const POLLIN: i16 = 0x1;
    pub(super) const POLLOUT: i16 = 0x4;

    #[repr(C)]
    struct PollFd {
        fd: i32,
        events: i16,
        revents: i16,
    }
    #[cfg(target_os = "linux")]
    type Nfds = std::os::raw::c_ulong;
    #[cfg(not(target_os = "linux"))]
    type Nfds = std::os::raw::c_uint;

    extern "C" {
        fn poll(fds: *mut PollFd, nfds: Nfds, timeout: i32) -> i32;
        fn fcntl(fd: i32, command: i32, ...) -> i32;
        fn kill(pid: i32, signal: i32) -> i32;
    }

    pub(super) fn nonblocking(fd: i32) -> io::Result<()> {
        #[cfg(target_os = "linux")]
        const NONBLOCK: i32 = 0x800;
        #[cfg(not(target_os = "linux"))]
        const NONBLOCK: i32 = 0x4;
        let flags = unsafe { fcntl(fd, 3) };
        if flags < 0 || unsafe { fcntl(fd, 4, flags | NONBLOCK) } < 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(())
    }

    /// Waits until `fd` is ready for `events` (or hung up). `None` checks
    /// once without waiting. A readiness wait, never a fixed sleep.
    pub(super) fn wait(fd: i32, events: i16, deadline: Option<Instant>) -> io::Result<bool> {
        loop {
            let timeout = match deadline {
                None => 0,
                Some(deadline) => {
                    let remaining = deadline.saturating_duration_since(Instant::now());
                    if remaining.is_zero() {
                        return Ok(false);
                    }
                    // Round up: a sub-millisecond remainder still waits.
                    ((remaining.as_micros() + 999) / 1000).min(i32::MAX as u128) as i32
                }
            };
            let mut entry = PollFd { fd, events, revents: 0 };
            let ready = unsafe { poll(&mut entry, 1, timeout) };
            if ready > 0 {
                return Ok(true);
            }
            if ready == 0 {
                if deadline.is_none() {
                    return Ok(false);
                }
                continue;
            }
            let error = io::Error::last_os_error();
            if error.kind() != io::ErrorKind::Interrupted {
                return Err(error);
            }
        }
    }

    /// The child runs in its own process group; stop any descendants too.
    pub(super) fn kill_group(pid: u32) {
        unsafe {
            kill(-(pid as i32), 9);
        }
    }
}

#[cfg(not(unix))]
mod fd {
    use std::io;
    use std::time::Instant;
    pub(super) const POLLIN: i16 = 0x1;
    pub(super) const POLLOUT: i16 = 0x4;
    pub(super) fn nonblocking(_: i32) -> io::Result<()> {
        Err(io::Error::new(io::ErrorKind::Unsupported, "nonblocking pipe unavailable"))
    }
    pub(super) fn wait(_: i32, _: i16, _: Option<Instant>) -> io::Result<bool> {
        Err(io::Error::new(io::ErrorKind::Unsupported, "poll unavailable"))
    }
    pub(super) fn kill_group(_: u32) {}
}

#[cfg(unix)]
fn raw_fd(pipe: &impl std::os::fd::AsRawFd) -> i32 {
    pipe.as_raw_fd()
}
#[cfg(not(unix))]
fn raw_fd<T>(_: &T) -> i32 {
    -1
}

#[derive(Debug, PartialEq, Eq)]
enum ReadError {
    /// No whole line before the deadline (or, unbounded, none yet).
    Timeout,
    Eof,
    TooLong,
    Io,
}

/// A child read and written one line at a time with poll(2) readiness
/// waits. Dropping it kills its process group and reaps it.
struct LineChild {
    child: Child,
    stdin: ChildStdin,
    stdout: ChildStdout,
    buffer: Vec<u8>,
    scanned: usize,
}

impl LineChild {
    fn spawn(mut command: Command) -> io::Result<Self> {
        // stderr is never piped: a child living for hours must not block on
        // an undrained pipe. Errors arrive in-band; a fatal one becomes EOF.
        command.stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::null());
        #[cfg(unix)]
        {
            use std::os::unix::process::CommandExt;
            command.process_group(0);
        }
        let mut child = command.spawn()?;
        let (Some(stdin), Some(stdout)) = (child.stdin.take(), child.stdout.take()) else {
            let _ = child.kill();
            let _ = child.wait();
            return Err(io::Error::new(io::ErrorKind::Other, "child pipes missing"));
        };
        let line = Self { child, stdin, stdout, buffer: Vec::new(), scanned: 0 };
        fd::nonblocking(raw_fd(&line.stdin))?;
        fd::nonblocking(raw_fd(&line.stdout))?;
        Ok(line)
    }

    fn pid(&self) -> u32 {
        self.child.id()
    }

    /// Writes all of `bytes`, or returns how many went through.
    fn write_all(&mut self, bytes: &[u8], deadline: Instant) -> Result<(), usize> {
        let mut offset = 0;
        while offset < bytes.len() {
            match self.stdin.write(&bytes[offset..]) {
                Ok(0) => return Err(offset),
                Ok(n) => offset += n,
                Err(error) if error.kind() == io::ErrorKind::Interrupted => {}
                Err(error) if error.kind() == io::ErrorKind::WouldBlock => {
                    if !matches!(fd::wait(raw_fd(&self.stdin), fd::POLLOUT, Some(deadline)), Ok(true)) {
                        return Err(offset);
                    }
                }
                Err(_) => return Err(offset),
            }
        }
        Ok(())
    }

    fn take_line(&mut self) -> Option<Vec<u8>> {
        let Some(position) = self.buffer[self.scanned..].iter().position(|&byte| byte == b'\n') else {
            self.scanned = self.buffer.len();
            return None;
        };
        let rest = self.buffer.split_off(self.scanned + position + 1);
        let mut line = std::mem::replace(&mut self.buffer, rest);
        line.pop();
        self.scanned = 0;
        Some(line)
    }

    /// The next whole line. `None` reads only what is already available.
    fn read_line(&mut self, deadline: Option<Instant>) -> Result<Vec<u8>, ReadError> {
        let mut chunk = vec![0; 64 * 1024];
        loop {
            if let Some(line) = self.take_line() {
                return Ok(line);
            }
            if self.buffer.len() > REPLY_LIMIT {
                return Err(ReadError::TooLong);
            }
            match self.stdout.read(&mut chunk) {
                Ok(0) => return Err(ReadError::Eof),
                Ok(n) => self.buffer.extend_from_slice(&chunk[..n]),
                Err(error) if error.kind() == io::ErrorKind::Interrupted => {}
                Err(error) if error.kind() == io::ErrorKind::WouldBlock => {
                    match fd::wait(raw_fd(&self.stdout), fd::POLLIN, deadline) {
                        Ok(true) => {}
                        Ok(false) => return Err(ReadError::Timeout),
                        Err(_) => return Err(ReadError::Io),
                    }
                }
                Err(_) => return Err(ReadError::Io),
            }
        }
    }
}

impl Drop for LineChild {
    fn drop(&mut self) {
        fd::kill_group(self.child.id());
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

/// Why an exchange on the resident child did not produce a reply.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Failure {
    Busy,
    Expired,
    NotWritten,
    NotRun(&'static str),
    Timeout,
    Eof,
    BadReply,
    SeqMismatch,
    /// Part of the request was written, then the pipe failed.
    PartialWrite,
    InstanceChanged,
    Script(String),
    NotLocal,
    Handshake,
    Disabled,
    Off,
}

impl Failure {
    /// The `connection_fallback` name (snake case, no Rex text).
    pub(crate) fn name(&self) -> &'static str {
        match self {
            Self::Busy => "busy",
            Self::Expired => "expired",
            Self::NotWritten => "not_written",
            Self::NotRun(reason) => reason,
            Self::Timeout => "timeout",
            Self::Eof => "eof",
            Self::BadReply => "bad_reply",
            Self::SeqMismatch => "seq_mismatch",
            Self::PartialWrite => "partial_write",
            Self::InstanceChanged => "instance_changed",
            Self::Script(_) => "script",
            Self::NotLocal => "not_local",
            Self::Handshake => "handshake",
            Self::Disabled => "disabled",
            Self::Off => "off",
        }
    }

    fn call_error(self) -> CallError {
        match self {
            Self::Script(message) => CallError::Failed(message),
            // Written, then no trustworthy reply: the outcome is unknown.
            Self::Timeout | Self::Eof | Self::BadReply | Self::SeqMismatch | Self::PartialWrite => {
                CallError::Unknown(self.name())
            }
            other => CallError::NotRun(other.name()),
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum CallKind {
    /// No caller yet: M-796 only stages and takes, which change state.
    #[allow(dead_code)]
    Read,
    State,
}

#[derive(Debug, PartialEq, Eq)]
pub(crate) enum CallError {
    /// Certainly not delivered: busy, no ready child (none, not ready yet,
    /// or used), disabled, off, key, handshake, not_written, a failed
    /// precheck or a method not allowed.
    NotRun(&'static str),
    /// The call ran; Rex returned this error text.
    Failed(String),
    /// Written, then a timeout, EOF or a bad reply: the outcome is unknown.
    Unknown(&'static str),
}

pub(crate) enum JumpError {
    NotRun(String),
    Unknown(String),
}

/// How one collection was served, for `open_timing_ms` (M-802 trace).
#[derive(Debug, Clone, PartialEq)]
pub(crate) struct Connection {
    /// `resident`, `spare` (first exchange on this child) or `oneshot`.
    pub kind: &'static str,
    pub fallback: Option<&'static str>,
    pub uses: Option<u64>,
    pub age_s: Option<f64>,
}

impl Connection {
    fn oneshot(reason: &'static str) -> Self {
        Self { kind: "oneshot", fallback: Some(reason), uses: None, age_s: None }
    }

    pub(crate) fn record(&self, timing: &mut Value) {
        timing["connection"] = json!(self.kind);
        if let Some(reason) = self.fallback {
            timing["connection_fallback"] = json!(reason);
        }
        if let Some(uses) = self.uses {
            timing["connection_uses"] = json!(uses);
        }
        if let Some(age) = self.age_s {
            timing["connection_age_s"] = json!((age * 1000.0).round() / 1000.0);
        }
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct Key {
    binary: PathBuf,
    server: Option<String>,
}

enum Handshake {
    Pending,
    Ready { instance_id: Option<String> },
}

struct Resident {
    line: LineChild,
    key: Key,
    /// Spares replacing this child start with the same flags.
    context: RexContext,
    handshake: Handshake,
    exit_empty: bool,
    born: u64,
    last_used: u64,
    /// Collections served. At `max_uses` the child has subscribed and been
    /// told to exit; it is never written to again.
    uses: u64,
    seq: u64,
}

enum Slot {
    Empty,
    Child(Box<Resident>),
    /// This CLI cannot run the script at all (the capability marker).
    Disabled,
}

struct State {
    slot: Slot,
    /// Consecutive children that failed before serving a collection.
    failures: u32,
    backoff: Duration,
    /// CLOCK_MONOTONIC_RAW nanoseconds; no spawn before it.
    next_spawn_after: u64,
    /// Why the last child was dropped, reported by the next one-shot.
    last_drop: Option<&'static str>,
    spawned: bool,
}

struct Inner {
    state: Mutex<State>,
    /// The context of a collection that the one-shot CLI answered: after its
    /// reply, `after_reply` starts the resident child.
    wanted: Mutex<Option<RexContext>>,
    policy: Policy,
    off: bool,
    /// Tests pass the stub explicitly; production resolves `rex` per request.
    binary: Option<PathBuf>,
    child_env: Vec<(OsString, OsString)>,
    janitor: OnceLock<Option<Thread>>,
    /// Set while the janitor is in a round: a slot user that finds the lock
    /// held waits for it (bounded) instead of reporting `busy`. Only a
    /// background `call` makes a collection go `busy`.
    janitor_round: AtomicBool,
    /// Handed to the janitor, which holds only this between rounds.
    me: Weak<Inner>,
}

/// The helper's resident local Rex connection. `Clone` shares it.
#[derive(Clone)]
pub(crate) struct LocalRex {
    inner: Arc<Inner>,
}

impl LocalRex {
    /// `INTERDIMUX_LOCAL_CONNECTION=off` serves every request one-shot and
    /// spawns nothing (every pre-M-813 helper test sets it).
    pub(crate) fn from_env() -> Self {
        let off = std::env::var_os("INTERDIMUX_LOCAL_CONNECTION").is_some_and(|value| value == "off");
        Self::new(Policy::from_env(), off, None, Vec::new())
    }

    fn new(policy: Policy, off: bool, binary: Option<PathBuf>, child_env: Vec<(OsString, OsString)>) -> Self {
        let backoff = policy.backoff;
        Self {
            inner: Arc::new_cyclic(|me| Inner {
                state: Mutex::new(State {
                    slot: Slot::Empty,
                    failures: 0,
                    backoff,
                    next_spawn_after: 0,
                    last_drop: None,
                    spawned: false,
                }),
                wanted: Mutex::new(None),
                policy,
                off: off || cfg!(not(unix)),
                binary,
                child_env,
                janitor: OnceLock::new(),
                janitor_round: AtomicBool::new(false),
                me: me.clone(),
            }),
        }
    }

    /// Collection for `open`: fresh `client.list` plus the snapshot.
    pub(crate) fn collect_native(
        &self,
        context: &RexContext,
        oneshot: impl FnOnce() -> Result<(Value, Snapshot, Option<String>), String>,
    ) -> (Result<(Value, Snapshot, Option<String>), String>, Connection) {
        self.collection(context, "collect_native", json!({}), oneshot, rex::decode_native_collection)
    }

    /// Collection for Cmd+R: the snapshot alone, as `rex::collect`.
    pub(crate) fn collect(
        &self,
        context: &RexContext,
        oneshot: impl FnOnce() -> Result<Snapshot, String>,
    ) -> (Result<Snapshot, String>, Connection) {
        self.collection(context, "collect", rex::collection_args(context), oneshot, |reply, context| {
            rex::decode_collection(&reply["snapshot"], context)
        })
    }

    fn collection<T>(
        &self,
        context: &RexContext,
        op: &str,
        args: Value,
        oneshot: impl FnOnce() -> Result<T, String>,
        decode: impl FnOnce(Value, &RexContext) -> Result<T, String>,
    ) -> (Result<T, String>, Connection) {
        match self.inner.resident(context, op, args, decode) {
            Ok((value, connection)) => (Ok(value), connection),
            Err((failure, respawn)) => {
                // Collection only reads, so the CLI may always replay it.
                let result = oneshot();
                if respawn && result.is_ok() {
                    *lock(&self.inner.wanted) = Some(context.clone());
                }
                (result, Connection::oneshot(failure.name()))
            }
        }
    }

    /// Runs after the reply has been written: the only place a request
    /// spawns, so the child's start overlaps the app's rendering.
    pub(crate) fn after_reply(&self) {
        if self.inner.off {
            return;
        }
        let wanted = lock(&self.inner.wanted).take();
        // Busy: the next open spawns.
        let Some(mut state) = self.inner.take() else { return };
        let mut context = wanted;
        if let Slot::Child(child) = &state.slot {
            // The child that just served its last collection is exiting (it
            // was told so); reap it and start the next spare.
            if child.uses >= self.inner.policy.max_uses {
                context = Some(child.context.clone());
                self.inner.drop_child(&mut state, "used");
            }
        }
        if let (Some(context), Slot::Empty) = (context, &state.slot) {
            self.inner.spawn(&mut state, &context);
        }
    }

    /// The generic home-server call (M-796). Never waits for the lock or
    /// for a handshake, and never spawns: it uses the child only when one is
    /// there, idle and ready (`NotRun("not_ready")` while its handshake is
    /// still in flight, `NotRun("used")` once it has served its collection;
    /// the spare that replaces it starts only after that request's reply).
    /// `Read` callers may replay through the CLI on `NotRun` or `Unknown`;
    /// `State` callers only on `NotRun`.
    pub(crate) fn call(
        &self,
        context: &RexContext,
        kind: CallKind,
        method: &str,
        params: &Value,
        deadline: Duration,
    ) -> Result<Value, CallError> {
        if !CALL_METHODS.contains(&method) {
            return Err(CallError::NotRun("method"));
        }
        if !params.is_object() {
            return Err(CallError::NotRun("params"));
        }
        let kind = match kind {
            CallKind::Read => "read",
            CallKind::State => "state",
        };
        let request = json!({"op":"call","kind":kind,"method":method,"params":params});
        self.ready_exchange(context, request, deadline).map(|mut reply| reply["result"].take())
    }

    /// Use the same ID checks, focus and MRU update as the standalone CLI.
    /// Never queue Enter behind a lookup or retry a possibly executed focus.
    pub(crate) fn activate(&self, context: &RexContext, target: &Target) -> Result<(), JumpError> {
        if context.result_file.is_some() || context.snapshot_file.is_some() {
            return rex::activate(context, target).map_err(JumpError::NotRun);
        }
        let mut args = rex::activation_args(context, target).map_err(JumpError::NotRun)?;
        args["history_origin_session"] = json!(context.session_id);
        args["check_client"] = json!(true);
        let request = json!({"op":"activate", "args":args, "last":true});
        // client.perform has its own five-second timeout.
        let reply = match self.ready_exchange(context, request, Duration::from_secs(10)) {
            Ok(reply) => reply,
            Err(CallError::NotRun("instance_changed")) => {
                return Err(JumpError::NotRun("Rex restarted. Reopen the picker to switch sessions.".into()));
            }
            Err(CallError::NotRun(_)) => {
                let output = rex::activate_once(context, &args).map_err(JumpError::Unknown)?;
                serde_json::from_slice(&output).unwrap_or(Value::Null)
            }
            Err(CallError::Failed(error)) => return Err(JumpError::Unknown(error)),
            Err(CallError::Unknown(_)) => Value::Null,
        };
        if reply["selected"] == true {
            return Ok(());
        }
        let message = reply["failure"].as_str().unwrap_or("Rex didn't confirm the switch.").to_owned();
        Err(if reply["outcome"] == "none" { JumpError::NotRun(message) } else { JumpError::Unknown(message) })
    }

    fn ready_exchange(&self, context: &RexContext, request: Value, deadline: Duration) -> Result<Value, CallError> {
        if self.inner.off {
            return Err(CallError::NotRun("off"));
        }
        let key = self.inner.key(context).map_err(|_| CallError::NotRun("key"))?;
        let Some(mut state) = self.inner.take() else { return Err(CallError::NotRun("busy")) };
        match &state.slot {
            Slot::Disabled => return Err(CallError::NotRun("disabled")),
            Slot::Empty => return Err(CallError::NotRun("no_child")),
            Slot::Child(child) if child.key != key => return Err(CallError::NotRun("key")),
            // Spent by its collection and exiting: left in place, untouched,
            // so the after-reply step (or the janitor) reaps it and starts
            // the next spare. The lazy expiry in `exchange` would drop it
            // and leave nothing to respawn from, and the next open would go
            // one-shot. A call made while an open is handled, before its
            // reply, always lands here.
            Slot::Child(child) if child.uses >= self.inner.policy.max_uses => {
                return Err(CallError::NotRun("used"));
            }
            Slot::Child(_) => {}
        }
        // Only a child whose handshake is already in: a call never waits for
        // one, so a slow (healthy) spare is neither blocked on nor counted as
        // a failed handshake. What is already there is read without waiting.
        match self.inner.read_ready(&mut state, None) {
            Ok(true) => {}
            Ok(false) => return Err(CallError::NotRun("not_ready")),
            Err(failure) => return Err(failure.call_error()),
        }
        // A call reads and validates `ready` before writing anything, so a
        // failed handshake is exactly `NotRun`.
        let last = request["last"] == true;
        let result = self.inner.exchange(&mut state, request, true, Instant::now() + deadline);
        // A final request ends the child even if it returned a script error.
        // Leave it for after_reply to replace, off the Enter path.
        if last {
            if let Slot::Child(child) = &mut state.slot {
                child.uses = self.inner.policy.max_uses;
            }
        }
        drop(state);
        self.inner.unpark_janitor();
        result.map_err(Failure::call_error)
    }
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

fn script() -> &'static str {
    static SCRIPT: OnceLock<String> = OnceLock::new();
    SCRIPT.get_or_init(|| {
        format!(
            "{MARKER}\nlocal function snapshot()\n{}\nend\nlocal history=(function()\n{}\nend)()\n\
             local activate=(function()\n{}\nend)()\n{CONNECTION_SCRIPT}",
            rex::SNAPSHOT_SCRIPT,
            rex::HISTORY_SCRIPT,
            rex::ACTIVATE_SCRIPT
        )
    })
}

impl Inner {
    /// The slot, or `None` when someone else holds it. Never waits for a
    /// `call` (background work); waits at most `JANITOR_WAIT` for a janitor
    /// round, which the request thread itself just woke (after a spawn or an
    /// exchange), so a collection queued behind a reply does not go one-shot.
    fn take(&self) -> Option<MutexGuard<'_, State>> {
        let until = Instant::now() + JANITOR_WAIT;
        self.take_with_wait(|| {
            if Instant::now() >= until {
                return false;
            }
            thread::sleep(Duration::from_micros(50));
            true
        })
    }

    fn take_with_wait(&self, mut wait: impl FnMut() -> bool) -> Option<MutexGuard<'_, State>> {
        let try_slot = || match self.state.try_lock() {
            Ok(state) => Some(state),
            Err(TryLockError::Poisoned(poisoned)) => Some(poisoned.into_inner()),
            Err(TryLockError::WouldBlock) => None,
        };
        loop {
            if let Some(state) = try_slot() {
                return Some(state);
            }
            if !self.janitor_round.load(Ordering::SeqCst) || !wait() {
                // The round can release the slot and clear its flag between
                // try_lock and the load. Recheck once without sleeping.
                return try_slot();
            }
        }
    }

    fn key(&self, context: &RexContext) -> Result<Key, String> {
        let binary = match &self.binary {
            Some(binary) => binary.clone(),
            None => rex::resolve_binary()?,
        };
        Ok(Key { binary, server: context.server.clone() })
    }

    /// One collection on the resident child. `Err` carries the reason and
    /// whether the slot is now empty (so a successful one-shot respawns).
    fn resident<T>(
        &self,
        context: &RexContext,
        op: &str,
        args: Value,
        decode: impl FnOnce(Value, &RexContext) -> Result<T, String>,
    ) -> Result<(T, Connection), (Failure, bool)> {
        if self.off {
            return Err((Failure::Off, false));
        }
        // Hosted collection reads a prepared file, never a connection.
        if context.snapshot_file.is_some() || context.result_file.is_some() {
            return Err((Failure::NotRun("hosted"), false));
        }
        let key = self.key(context).map_err(|_| (Failure::NotRun("no_binary"), false))?;
        let Some(mut state) = self.take() else { return Err((Failure::Busy, false)) };
        let now = monotonic_ns();
        match &state.slot {
            Slot::Disabled => return Err((Failure::Disabled, false)),
            Slot::Empty => {
                let reason = if !state.spawned {
                    "first_open"
                } else if now < state.next_spawn_after {
                    "backoff"
                } else {
                    state.last_drop.take().unwrap_or("no_child")
                };
                return Err((Failure::NotRun(reason), true));
            }
            // M-560: one resident per server; other servers go one-shot.
            Slot::Child(child) if child.key != key => {
                return Err((Failure::NotRun("server_mismatch"), false));
            }
            Slot::Child(_) => {}
        }
        // A child that has never answered a collection: if it fails now, the
        // failure counts toward the spawn backoff like a failed handshake.
        let fresh = matches!(&state.slot, Slot::Child(child) if child.uses == 0);
        let deadline = Instant::now() + self.policy.deadline;
        let mut request = json!({"op":op,"args":args});
        // Its last collection: the child exits right after the reply, so its
        // subscription ends even if the after-reply replacement is late.
        if matches!(&state.slot, Slot::Child(child) if child.uses + 1 >= self.policy.max_uses) {
            request["last"] = json!(true);
        }
        let result = self.exchange(&mut state, request, false, deadline);
        let outcome = result.and_then(|reply| {
            let Slot::Child(child) = &mut state.slot else { return Err(Failure::BadReply) };
            let Handshake::Ready { instance_id } = &child.handshake else { return Err(Failure::Handshake) };
            // A CLI that reconnected to a restarted server must not be trusted.
            if reply["snapshot"]["instance_id"].as_str() != instance_id.as_deref() {
                return Err(Failure::InstanceChanged);
            }
            let value = decode(reply, context).map_err(|_| Failure::BadReply)?;
            child.uses += 1;
            child.last_used = monotonic_ns();
            let connection = Connection {
                kind: if child.uses == 1 { "spare" } else { "resident" },
                fallback: None,
                uses: Some(child.uses),
                age_s: Some(now.saturating_sub(child.born) as f64 / 1e9),
            };
            Ok((value, connection))
        });
        // An in-band error drops the child too: after a server restart the
        // CLI stays alive and answers every request with a transport error
        // (verified on a private server), so keeping it would never re-arm.
        if let Err(failure @ (Failure::InstanceChanged | Failure::BadReply | Failure::Script(_))) = &outcome {
            if matches!(state.slot, Slot::Child(_)) {
                self.drop_child(&mut state, failure.name());
            }
        }
        match &outcome {
            // Only a served collection proves a child healthy and ends a run
            // of failures; a good handshake alone does not.
            Ok(_) => self.reset_failures(&mut state),
            // A child that dies on its first collection, every time (a
            // collection always over the deadline, a resident-only script
            // error, an instance id that never matches), is as permanent a
            // cause as a failed handshake: without this, every open would
            // pay the failed exchange and start one more `rex` forever.
            // Handshake failures are already counted; expiry is no failure.
            Err(Failure::Handshake | Failure::NotLocal | Failure::Disabled | Failure::Expired) => {}
            Err(_) if fresh && matches!(state.slot, Slot::Empty) => self.count_failure(&mut state),
            Err(_) => {}
        }
        let respawn = matches!(state.slot, Slot::Empty);
        drop(state);
        self.unpark_janitor();
        outcome.map_err(|failure| (failure, respawn))
    }

    /// One request on the slot's child; the caller holds the lock and has
    /// checked that the slot holds a child. Collections may write before
    /// `ready` is read (pipelining); state-changing calls pass `ready_first`.
    fn exchange(
        &self,
        state: &mut State,
        mut request: Value,
        ready_first: bool,
        deadline: Instant,
    ) -> Result<Value, Failure> {
        let now = monotonic_ns();
        let expired = match &state.slot {
            Slot::Child(child) => self.expired(child, now),
            _ => return Err(Failure::NotRun("no_child")),
        };
        if expired {
            self.drop_child(state, "expired");
            return Err(Failure::Expired);
        }
        if ready_first {
            self.read_ready(state, Some(deadline))?;
        }
        let Slot::Child(child) = &mut state.slot else { return Err(Failure::Handshake) };
        child.seq += 1;
        let seq = child.seq;
        request["seq"] = json!(seq);
        let mut line = request.to_string().into_bytes();
        line.push(b'\n');
        if let Err(written) = child.line.write_all(&line, deadline) {
            if written == 0 && matches!(child.handshake, Handshake::Pending) {
                // A legacy CLI may have printed its marker and exited.
                self.read_ready(state, Some(deadline))?;
            }
            self.drop_child(state, if written == 0 { "not_written" } else { "partial_write" });
            return Err(if written == 0 { Failure::NotWritten } else { Failure::PartialWrite });
        }
        self.read_ready(state, Some(deadline))?;
        let Slot::Child(child) = &mut state.slot else { return Err(Failure::Handshake) };
        let reply = match child.line.read_line(Some(deadline)) {
            Ok(reply) => reply,
            Err(error) => {
                let failure = match error {
                    ReadError::Timeout => Failure::Timeout,
                    ReadError::Eof => Failure::Eof,
                    ReadError::TooLong | ReadError::Io => Failure::BadReply,
                };
                self.drop_child(state, failure.name());
                return Err(failure);
            }
        };
        let reply = match serde_json::from_slice::<Value>(&reply) {
            Ok(reply) if reply.is_object() => reply,
            _ => {
                self.drop_child(state, "bad_reply");
                return Err(Failure::BadReply);
            }
        };
        if reply["seq"].as_u64() != Some(seq) {
            self.drop_child(state, "seq_mismatch");
            return Err(Failure::SeqMismatch);
        }
        if let Some(reason) = reply.get("not_run") {
            let reason = match reason.as_str() {
                Some("status_failed") => "status_failed",
                Some("instance_changed") => "instance_changed",
                _ => "not_run",
            };
            self.drop_child(state, reason);
            return Err(Failure::NotRun(reason));
        }
        if let Some(error) = reply.get("error") {
            // A definite in-band failure: the connection is still in step.
            child.last_used = monotonic_ns();
            let message = error.as_str().map(str::to_owned).unwrap_or_else(|| error.to_string());
            return Err(Failure::Script(message));
        }
        child.last_used = monotonic_ns();
        Ok(reply)
    }

    /// A used child is spent (it holds a subscription and was told to exit),
    /// even when its after-reply replacement has not happened yet.
    fn expired(&self, child: &Resident, now: u64) -> bool {
        let idle = now.saturating_sub(child.last_used);
        let age = now.saturating_sub(child.born);
        age >= nanos(self.policy.max_age)
            || child.uses >= self.policy.max_uses
            || (child.exit_empty && idle >= nanos(self.policy.exit_empty_linger))
    }

    /// Reads and validates the handshake if it is still pending. With no
    /// deadline it only reads what is there: `Ok(false)` means not yet.
    fn read_ready(&self, state: &mut State, deadline: Option<Instant>) -> Result<bool, Failure> {
        let Slot::Child(child) = &mut state.slot else { return Err(Failure::Handshake) };
        if matches!(child.handshake, Handshake::Ready { .. }) {
            return Ok(true);
        }
        let line = match child.line.read_line(deadline) {
            Ok(line) => line,
            Err(ReadError::Timeout) if deadline.is_none() => return Ok(false),
            Err(_) => {
                self.handshake_failed(state, "handshake");
                return Err(Failure::Handshake);
            }
        };
        let ready: Value = serde_json::from_slice(&line).unwrap_or(Value::Null);
        if ready == ONESHOT_MARKER || std::str::from_utf8(&line).map(str::trim) == Ok(ONESHOT_MARKER) {
            // Only the capability marker disables: this CLI cannot stream.
            state.slot = Slot::Disabled;
            return Err(Failure::Disabled);
        }
        if ready["imux_local"] == 1 && ready["ready"] == true {
            child.handshake = Handshake::Ready {
                instance_id: ready["instance_id"].as_str().map(str::to_owned),
            };
            child.exit_empty = ready["exit_empty"] == true;
            // The failure run ends at the first served collection, not here:
            // a child that is ready but fails every collection is not healthy.
            return Ok(true);
        }
        let not_local = ready["not_local"] == true;
        self.handshake_failed(state, if not_local { "not_local" } else { "handshake" });
        Err(if not_local { Failure::NotLocal } else { Failure::Handshake })
    }

    /// An ordinary drop that counts toward the bounded spawn backoff.
    fn handshake_failed(&self, state: &mut State, reason: &'static str) {
        self.drop_child(state, reason);
        self.count_failure(state);
    }

    /// One more child that failed before serving a collection (a spawn
    /// error, a failed handshake, or a failed first collection). After
    /// `backoff_after` in a row, no spawn for `backoff`, doubling up to
    /// `backoff_max`.
    fn count_failure(&self, state: &mut State) {
        state.failures = state.failures.saturating_add(1);
        if state.failures >= self.policy.backoff_after {
            state.next_spawn_after = monotonic_ns().saturating_add(nanos(state.backoff));
            state.backoff = (state.backoff * 2).min(self.policy.backoff_max);
        }
    }

    fn reset_failures(&self, state: &mut State) {
        state.failures = 0;
        state.backoff = self.policy.backoff;
        state.next_spawn_after = 0;
    }

    fn drop_child(&self, state: &mut State, reason: &'static str) {
        if matches!(state.slot, Slot::Child(_)) {
            // Dropping the LineChild kills its process group and reaps it.
            state.slot = Slot::Empty;
            state.last_drop = Some(reason);
        }
    }

    fn spawn(&self, state: &mut State, context: &RexContext) {
        let now = monotonic_ns();
        if now < state.next_spawn_after || !matches!(state.slot, Slot::Empty) {
            return;
        }
        let Ok(key) = self.key(context) else { return };
        state.spawned = true;
        let mut command = rex::script_command_for(key.binary.clone(), context);
        command.env_remove("REX_WINDOW");
        for (name, value) in &self.child_env {
            command.env(name, value);
        }
        command.args(["do", "-e", script(), "--args", "{}"]);
        let mut line = match LineChild::spawn(command) {
            Ok(line) => line,
            Err(_) => {
                state.last_drop = Some("spawn");
                self.count_failure(state);
                return;
            }
        };
        state.last_drop = None;
        let handshake = format!("{} {}\n", line.pid(), rex::collector_uid());
        // A legacy CLI may exit before reading it; its marker still arrives.
        let _ = line.write_all(handshake.as_bytes(), Instant::now() + Duration::from_millis(250));
        state.slot = Slot::Child(Box::new(Resident {
            line,
            key,
            context: context.clone(),
            handshake: Handshake::Pending,
            exit_empty: false,
            born: now,
            last_used: now,
            uses: 0,
            seq: 0,
        }));
        self.start_janitor();
    }

    fn start_janitor(&self) {
        if !self.policy.janitor {
            return;
        }
        let thread = self.janitor.get_or_init(|| {
            let weak = self.me.clone();
            thread::Builder::new()
                .name("imux-rex-local".into())
                .spawn(move || janitor(weak))
                .ok()
                .map(|handle| handle.thread().clone())
        });
        if let Some(thread) = thread {
            thread.unpark();
        }
    }

    fn unpark_janitor(&self) {
        if let Some(Some(thread)) = self.janitor.get() {
            thread.unpark();
        }
    }

    /// One janitor round under the lock; returns how long to park. It reads
    /// a fresh child's handshake, replaces a used child `after_reply`
    /// skipped and an old spare, and with an exit-on-empty server drops an
    /// idle child for good.
    fn tidy(&self, state: &mut State) -> Duration {
        let now = monotonic_ns();
        let pending = match &state.slot {
            Slot::Child(child) => matches!(child.handshake, Handshake::Pending),
            _ => return JANITOR_PARK,
        };
        if pending {
            match self.read_ready(state, None) {
                Ok(true) => {}
                Ok(false) => {
                    let Slot::Child(child) = &state.slot else { return JANITOR_PARK };
                    if now.saturating_sub(child.born) < nanos(PENDING_WATCH) {
                        return PENDING_RECHECK;
                    }
                }
                // Dropped; the next request's reply respawns.
                Err(_) => return JANITOR_PARK,
            }
        }
        let Slot::Child(child) = &state.slot else { return JANITOR_PARK };
        let idle = now.saturating_sub(child.last_used);
        let age = now.saturating_sub(child.born);
        let policy = &self.policy;
        if child.uses >= policy.max_uses {
            if idle < nanos(USED_GRACE) {
                return Duration::from_nanos(nanos(USED_GRACE) - idle);
            }
            let context = child.context.clone();
            self.drop_child(state, "used");
            self.spawn(state, &context);
            return PENDING_RECHECK;
        }
        if child.exit_empty {
            // Such a server stops after its last connection closes; keep no spare.
            let linger = nanos(policy.exit_empty_linger);
            if idle >= linger || age >= nanos(policy.max_age) {
                self.drop_child(state, "expired");
                return JANITOR_PARK;
            }
            return Duration::from_nanos(linger - idle);
        }
        if age >= nanos(policy.max_age) {
            let context = child.context.clone();
            self.drop_child(state, "expired");
            // A new spare, so the first open after it is still warm.
            self.spawn(state, &context);
            return PENDING_RECHECK;
        }
        Duration::from_nanos(nanos(policy.max_age) - age)
    }
}

fn janitor(owner: Weak<Inner>) {
    loop {
        let Some(inner) = owner.upgrade() else { return };
        // Raised before the attempt and lowered only after the guard is
        // dropped, so a slot user never sees the lock held by an unflagged
        // round. (If a call holds the lock, this round gives up at once.)
        inner.janitor_round.store(true, Ordering::SeqCst);
        let wait = match inner.state.try_lock() {
            Ok(mut state) => Some(inner.tidy(&mut state)),
            Err(TryLockError::WouldBlock) => Some(JANITOR_BUSY_RETRY),
            Err(TryLockError::Poisoned(_)) => None,
        };
        inner.janitor_round.store(false, Ordering::SeqCst);
        let Some(wait) = wait else { return };
        drop(inner);
        // `park_timeout` runs on the uptime clock, which stops during sleep;
        // the 60 s cap bounds the catch-up, and every exchange re-checks.
        thread::park_timeout(wait.min(JANITOR_PARK));
    }
}

#[cfg(test)]
impl LocalRex {
    /// The stub binary is explicit: tests never resolve `rex` from PATH. The
    /// child also points REX_SERVER at a socket that does not exist.
    pub(crate) fn for_test(binary: PathBuf, policy: Policy, root: &std::path::Path) -> Self {
        let env = vec![
            (OsString::from("REX_SERVER"), OsString::from("unix:///nonexistent")),
            (OsString::from("IMUX_TEST_ROOT"), root.as_os_str().to_owned()),
        ];
        Self::new(policy, false, Some(binary), env)
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::fs;
    use std::os::unix::fs::PermissionsExt;
    use std::sync::atomic::{AtomicU64, AtomicUsize, Ordering};

    static NEXT: AtomicU64 = AtomicU64::new(1);

    struct Stub {
        root: PathBuf,
        local: LocalRex,
    }

    impl Stub {
        fn new(policy: Policy) -> Self {
            let root = std::env::temp_dir().join(format!(
                "imux-rex-local-{}-{}",
                std::process::id(),
                NEXT.fetch_add(1, Ordering::Relaxed)
            ));
            let _ = fs::remove_dir_all(&root);
            fs::create_dir_all(&root).unwrap();
            let binary = root.join("rex");
            fs::write(&binary, include_str!("../tests/rex_local_stub.py")).unwrap();
            fs::set_permissions(&binary, fs::Permissions::from_mode(0o700)).unwrap();
            let local = LocalRex::for_test(binary, policy, &root);
            Self { root, local }
        }

        fn set(&self, name: &str, value: &str) {
            fs::write(self.root.join(name), value).unwrap();
        }

        fn clear(&self, name: &str) {
            let _ = fs::remove_file(self.root.join(name));
        }

        fn lines(&self, name: &str) -> Vec<String> {
            fs::read_to_string(self.root.join(name))
                .unwrap_or_default()
                .lines()
                .map(str::to_owned)
                .collect()
        }

        fn calls(&self) -> usize {
            self.lines("requests").iter().filter(|line| line.contains(r#""op":"call""#)).count()
        }

        fn resident_pids(&self) -> Vec<u32> {
            self.lines("spawns")
                .iter()
                .filter_map(|line| line.strip_prefix("resident "))
                .map(|pid| pid.parse().unwrap())
                .collect()
        }

        /// The first collection is one-shot; its reply starts the child.
        fn start_child(&self) {
            let (result, connection) = self.local.collect_native(&context(), oneshot);
            assert!(result.is_ok());
            assert_eq!(connection.fallback, Some("first_open"));
            self.local.after_reply();
            // The stub logs itself once Python has started.
            let deadline = Instant::now() + Duration::from_secs(10);
            while self.resident_pids().is_empty() && Instant::now() < deadline {
                thread::sleep(Duration::from_millis(10));
            }
            assert_eq!(self.resident_pids().len(), 1, "{:?}", self.lines("spawns"));
        }

        /// `start_child`, then read its `ready` (a call never waits for it).
        fn start_ready_child(&self) {
            self.start_child();
            let deadline = Instant::now() + Duration::from_secs(10);
            loop {
                let mut state = lock(&self.local.inner.state);
                match self.local.inner.read_ready(&mut state, None) {
                    Ok(true) => return,
                    Ok(false) => {}
                    Err(failure) => panic!("the handshake failed: {failure:?}"),
                }
                drop(state);
                assert!(Instant::now() < deadline, "no ready line");
                thread::sleep(Duration::from_millis(10));
            }
        }

        fn call(&self, kind: CallKind, deadline: Duration) -> Result<Value, CallError> {
            self.local.call(&context(), kind, "client.action", &json!({"action":"probe"}), deadline)
        }

        /// A call, retried while the child's handshake is still in flight.
        fn call_when_ready(&self, kind: CallKind) -> Result<Value, CallError> {
            let deadline = Instant::now() + Duration::from_secs(10);
            loop {
                let result = self.call(kind, Duration::from_secs(2));
                if result != Err(CallError::NotRun("not_ready")) || Instant::now() >= deadline {
                    return result;
                }
                thread::sleep(Duration::from_millis(10));
            }
        }

        /// Waits until `count` children have read their handshake line, so
        /// a short test deadline never races Python's start.
        fn wait_handshakes(&self, count: usize) {
            let deadline = Instant::now() + Duration::from_secs(10);
            while self.lines("handshakes").len() < count {
                assert!(Instant::now() < deadline, "no handshake #{count}: {:?}", self.lines("spawns"));
                thread::sleep(Duration::from_millis(10));
            }
        }
    }

    impl Drop for Stub {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.root);
        }
    }

    fn context() -> RexContext {
        RexContext {
            server: None,
            client_id: String::new(),
            session_id: String::new(),
            window_id: String::new(),
            block_id: String::new(),
            picker_block_id: None,
            origin_zoomed_block_id: None,
            snapshot_file: None,
            result_file: None,
        }
    }

    fn snapshot_json(instance: &str) -> Value {
        json!({"version":1,"host_id":"local","local_host_id":"local","instance_id":instance,
            "sessions":[{"session_id":"session:local","label":"Local workspace"}],
            "views":{"session:local":{"windows":[]}}})
    }

    fn oneshot() -> Result<(Value, Snapshot, Option<String>), String> {
        rex::decode_native_collection(json!({"clients":{"clients":[]},"snapshot":snapshot_json("instance:1")}), &context())
    }

    fn alive(pid: u32) -> bool {
        Command::new("kill")
            .args(["-0", &pid.to_string()])
            .stderr(Stdio::null())
            .status()
            .unwrap()
            .success()
    }

    fn quiet() -> Policy {
        // The janitor would read handshakes in the background; these tests
        // drive every read themselves.
        Policy { janitor: false, ..Policy::default() }
    }

    /// The resident path hands its reply to the decoder the one-shot path
    /// uses (`rex::decode_native_collection`) unchanged. The shim test in
    /// tests/mac_picker.rs compares the real one-shot and resident routes.
    #[test]
    fn the_resident_reply_goes_through_the_shared_decoder_unchanged() {
        let stub = Stub::new(quiet());
        stub.start_child();
        let (resident, connection) = stub.local.collect_native(&context(), || panic!("served one-shot"));
        assert_eq!(connection.kind, "spare");
        let (clients, snapshot, host) = resident.unwrap();
        let (oneshot_clients, expected, oneshot_host) = rex::decode_native_collection(
            json!({"clients":clients.clone(),"snapshot":snapshot_json("instance:1")}),
            &context(),
        )
        .unwrap();
        assert_eq!(clients, oneshot_clients);
        assert_eq!(host, oneshot_host);
        let view = |s: &Snapshot| format!("{:?}", (&s.sessions, &s.windows, &s.panes, &s.current));
        assert_eq!(view(&snapshot), view(&expected));
        // Cmd+R on the next spare.
        stub.local.after_reply();
        let (refreshed, connection) = stub.local.collect(&context(), || panic!("served one-shot"));
        assert_eq!(connection.kind, "spare");
        assert_eq!(view(&refreshed.unwrap()), view(&expected));
    }

    fn served_pids(stub: &Stub) -> Vec<u32> {
        stub.lines("requests")
            .iter()
            .filter(|line| line.contains(r#""op":"collect"#))
            .map(|line| line.split(' ').next().unwrap().parse().unwrap())
            .collect()
    }

    /// Exited, reaped or not: a child that left on its own stays a zombie
    /// until its LineChild is dropped, and `kill -0` still finds a zombie.
    fn exited(pid: u32) -> bool {
        let output = Command::new("ps").args(["-o", "stat=", "-p", &pid.to_string()]).output().unwrap();
        let stat = String::from_utf8_lossy(&output.stdout);
        stat.trim().is_empty() || stat.trim_start().starts_with('Z')
    }

    fn wait_exited(pid: u32, what: &str) {
        let deadline = Instant::now() + Duration::from_secs(3);
        while !exited(pid) {
            assert!(Instant::now() < deadline, "{what}");
            thread::sleep(Duration::from_millis(10));
        }
    }

    /// The warm-spare rule (M-813): every collection is its child's last.
    /// The child is told so and exits by itself, so its subscription ends
    /// even when nothing replaces it; it is never written to again, and the
    /// next spare starts only after the reply.
    #[test]
    fn each_collection_is_its_childs_last() {
        assert_eq!(Policy::default().max_uses, 1);
        let stub = Stub::new(quiet());
        stub.start_child();
        let first = stub.resident_pids()[0];
        let (result, connection) = stub.local.collect_native(&context(), || panic!("served one-shot"));
        assert!(result.is_ok());
        assert_eq!((connection.kind, connection.uses), ("spare", Some(1)));
        let requests = stub.lines("requests");
        assert_eq!(requests.len(), 1);
        assert!(requests[0].contains(r#""last":true"#), "{requests:?}");
        // No after_reply yet: the child leaves on its own.
        wait_exited(first, "the used child kept running (and subscribed)");
        assert_eq!(stub.lines("exits"), [format!("{first} last")]);
        assert_eq!(stub.resident_pids().len(), 1, "a spare started before the reply was out");
        // A used child the after-reply step skipped is spent: one-shot, and
        // nothing is written to it.
        let (result, connection) = stub.local.collect(&context(), || Ok(oneshot()?.1));
        assert!(result.is_ok());
        assert_eq!(connection, Connection::oneshot("expired"));
        assert_eq!(stub.lines("requests").len(), 1);
        // That reply starts the next spare, which serves the next open.
        stub.local.after_reply();
        let (_, connection) = stub.local.collect_native(&context(), || panic!("served one-shot"));
        assert_eq!(connection.kind, "spare");
        let served = served_pids(&stub);
        assert_eq!(served.len(), 2);
        assert_ne!(served[0], served[1]);
        assert_eq!(served[1], stub.resident_pids()[1]);
    }

    /// `after_reply` replaces a used child at once; when it was skipped (a
    /// background call held the slot), the janitor does it, but only after
    /// `USED_GRACE`, never while the reply is still being built.
    #[test]
    fn the_janitor_replaces_a_used_child_after_reply_skipped() {
        let stub = Stub::new(Policy::default());
        stub.start_child();
        stub.wait_handshakes(1);
        let (result, connection) = stub.local.collect_native(&context(), || panic!("served one-shot"));
        assert!(result.is_ok() && connection.kind == "spare");
        let used = Instant::now();
        thread::sleep(Duration::from_millis(300));
        assert_eq!(stub.resident_pids().len(), 1, "the janitor spawned before the grace");
        let deadline = Instant::now() + Duration::from_secs(5);
        while stub.resident_pids().len() < 2 {
            assert!(Instant::now() < deadline, "no replacement: {:?}", stub.lines("spawns"));
            thread::sleep(Duration::from_millis(10));
        }
        assert!(used.elapsed() >= USED_GRACE, "{:?}", used.elapsed());
        let (_, connection) = stub.local.collect_native(&context(), || panic!("served one-shot"));
        assert_eq!(connection.kind, "spare");
    }

    fn wait_spawns(stub: &Stub, count: usize) -> u32 {
        let deadline = Instant::now() + Duration::from_secs(5);
        while stub.resident_pids().len() < count {
            assert!(Instant::now() < deadline, "no resident child #{count}: {:?}", stub.lines("spawns"));
            thread::sleep(Duration::from_millis(10));
        }
        stub.resident_pids()[count - 1]
    }

    /// A call between a collection and its reply (M-796 stages `prepare`
    /// while it builds the open reply) finds the used child. It is `NotRun`,
    /// writes nothing and leaves the child in place, so the after-reply step
    /// still reaps it and starts the next spare, and the next open is warm.
    #[test]
    fn a_call_before_the_reply_leaves_the_used_child_to_after_reply() {
        let stub = Stub::new(quiet());
        stub.start_ready_child();
        let used = stub.resident_pids()[0];
        let (result, connection) = stub.local.collect_native(&context(), || panic!("served one-shot"));
        assert!(result.is_ok() && connection.kind == "spare");
        for kind in [CallKind::Read, CallKind::State] {
            assert_eq!(stub.call(kind, Duration::from_secs(2)), Err(CallError::NotRun("used")));
        }
        assert_eq!(stub.calls(), 0);
        assert!(
            matches!(&lock(&stub.local.inner.state).slot, Slot::Child(child) if child.uses == 1),
            "the call dropped the used child"
        );
        stub.local.after_reply();
        let next = wait_spawns(&stub, 2);
        assert_ne!(next, used);
        let (_, connection) = stub.local.collect_native(&context(), || panic!("served one-shot"));
        assert_eq!(connection.kind, "spare");
        assert_eq!(served_pids(&stub), [used, next]);
    }

    /// The janitor replaces an idle spare at `max_age` with a new one, so
    /// the first open after a long idle stretch is still warm. The lazy
    /// check alone (tests/mac_picker.rs) would make it one-shot.
    #[test]
    fn the_janitor_replaces_an_old_spare() {
        // A slow Python startup must not exhaust the replacement's lifetime.
        // Age only the first spare, leaving the janitor a real interval to
        // wait so the lower bound below still catches premature replacement.
        let max_age = Duration::from_secs(30);
        let stub = Stub::new(Policy { max_age, ..Policy::default() });
        stub.start_ready_child();
        let (old, old_born) = {
            let mut state = lock(&stub.local.inner.state);
            let Slot::Child(child) = &mut state.slot else { panic!("no initial spare") };
            child.born = monotonic_ns().saturating_sub(nanos(max_age - Duration::from_millis(500)));
            (child.line.pid(), child.born)
        };
        stub.local.inner.unpark_janitor();
        let slot = || match &lock(&stub.local.inner.state).slot {
            Slot::Child(child) => Some((child.line.pid(), child.born)),
            _ => None,
        };
        let deadline = Instant::now() + Duration::from_secs(10);
        let (next, next_born) = loop {
            match slot() {
                Some((pid, born)) if pid != old => break (pid, born),
                _ => {}
            }
            assert!(Instant::now() < deadline, "no replacement: {:?}", stub.lines("spawns"));
            thread::sleep(Duration::from_millis(10));
        };
        let replaced_after = Duration::from_nanos(next_born - old_born);
        assert!(replaced_after >= max_age, "replaced before max_age: {replaced_after:?}");
        // Dropped (killed and reaped) by the round that spawned its successor.
        assert!(!alive(old), "the old spare survived its replacement");
        // The janitor reads the new spare's handshake; wait for it, so the
        // collection below meets a ready spare rather than `not_ready`.
        let deadline = Instant::now() + Duration::from_secs(10);
        loop {
            let mut state = lock(&stub.local.inner.state);
            match stub.local.inner.read_ready(&mut state, None) {
                Ok(true) => break,
                Ok(false) => {}
                Err(failure) => panic!("the new spare's handshake failed: {failure:?}"),
            }
            drop(state);
            assert!(Instant::now() < deadline, "the new spare never became ready");
            thread::sleep(Duration::from_millis(10));
        }
        assert_eq!(slot().map(|(pid, _)| pid), Some(next), "replaced again before the collection");
        let (result, connection) = stub.local.collect_native(&context(), oneshot);
        assert_eq!(connection.fallback, None);
        assert!(result.is_ok());
        assert_eq!((connection.kind, connection.uses), ("spare", Some(1)));
        assert_eq!(served_pids(&stub), [next]);
    }

    #[test]
    fn a_collection_during_a_background_call_goes_oneshot_at_once() {
        let stub = Arc::new(Stub::new(quiet()));
        stub.start_ready_child();
        stub.set("call_stall", "3");
        let background = {
            let stub = Arc::clone(&stub);
            thread::spawn(move || {
                let started = Instant::now();
                (stub.call(CallKind::State, Duration::from_secs(5)), started.elapsed())
            })
        };
        thread::sleep(Duration::from_millis(100));
        let fallbacks = AtomicUsize::new(0);
        let started = Instant::now();
        let (result, connection) = stub.local.collect_native(&context(), || {
            fallbacks.fetch_add(1, Ordering::Relaxed);
            oneshot()
        });
        assert!(started.elapsed() < Duration::from_millis(200), "{:?}", started.elapsed());
        assert!(result.is_ok());
        assert_eq!(fallbacks.load(Ordering::Relaxed), 1);
        assert_eq!(connection, Connection::oneshot("busy"));
        let (call, elapsed) = background.join().unwrap();
        assert_eq!(call.unwrap()["method"], "client.action");
        assert!(elapsed >= Duration::from_millis(2900), "{elapsed:?}");
        assert_eq!(stub.calls(), 1);
    }

    /// A janitor round is bounded housekeeping the request thread itself
    /// woke; a collection waits for it. Only a `call` makes it go `busy`.
    #[test]
    fn a_collection_waits_for_a_janitor_round() {
        let stub = Stub::new(quiet());
        stub.start_ready_child();
        let inner = Arc::clone(&stub.local.inner);
        let (held, wait_held) = std::sync::mpsc::channel();
        let (release, wait_release) = std::sync::mpsc::channel();
        let round = thread::spawn(move || {
            inner.janitor_round.store(true, Ordering::SeqCst);
            let state = lock(&inner.state);
            held.send(()).unwrap();
            wait_release.recv().unwrap();
            drop(state);
            inner.janitor_round.store(false, Ordering::SeqCst);
        });
        wait_held.recv().unwrap();
        assert!(stub.local.inner.take_with_wait(|| false).is_none(), "ignored the wait limit");
        // Release the slot on the first retry, independent of how long the
        // scheduler takes to run either thread on a busy machine.
        let mut round = Some(round);
        let slot = stub.local.inner.take_with_wait(|| {
            release.send(()).unwrap();
            round.take().unwrap().join().unwrap();
            true
        });
        assert!(round.is_none(), "did not wait for the janitor");
        drop(slot.expect("did not acquire the released slot"));
        let (result, connection) = stub.local.collect_native(&context(), || panic!("served one-shot"));
        assert!(result.is_ok());
        assert_eq!(connection.kind, "spare");
    }

    #[test]
    fn a_call_past_its_deadline_is_unknown_and_never_replayed() {
        let stub = Stub::new(quiet());
        stub.start_ready_child();
        let pid = stub.resident_pids()[0];
        stub.set("call_stall", "3");
        assert_eq!(stub.call(CallKind::State, Duration::from_secs(1)), Err(CallError::Unknown("timeout")));
        assert!(!alive(pid), "the stalled child's process group survived");
        assert_eq!(stub.calls(), 1);
        // The slot is empty now: nothing is sent, and nothing spawns.
        assert_eq!(stub.call(CallKind::State, Duration::from_secs(1)), Err(CallError::NotRun("no_child")));
        assert_eq!(stub.calls(), 1);
        assert_eq!(stub.resident_pids().len(), 1);
    }

    #[test]
    fn a_failed_handshake_writes_no_call() {
        let stub = Stub::new(quiet());
        // The stub waits 300 ms for a request written ahead of `ready`, logs
        // it in `unread_requests`, and only then answers ready=false.
        stub.set("ready_fails", "1");
        stub.start_child();
        assert_eq!(stub.call_when_ready(CallKind::State), Err(CallError::NotRun("handshake")));
        assert!(stub.lines("unread_requests").is_empty(), "{:?}", stub.lines("unread_requests"));
        assert!(stub.lines("requests").is_empty());
        assert_eq!(stub.lines("handshakes").len(), 1);
    }

    #[test]
    fn a_call_never_waits_for_a_pending_handshake() {
        let stub = Stub::new(quiet());
        stub.set("ready_delay", "1");
        stub.start_child();
        let pid = stub.resident_pids()[0];
        let started = Instant::now();
        assert_eq!(stub.call(CallKind::State, Duration::from_secs(5)), Err(CallError::NotRun("not_ready")));
        assert!(started.elapsed() < Duration::from_millis(200), "{:?}", started.elapsed());
        // A slow spare is healthy: kept, and no failure is counted.
        assert!(alive(pid));
        assert_eq!(lock(&stub.local.inner.state).failures, 0);
        assert!(stub.lines("unread_requests").is_empty() && stub.lines("requests").is_empty());
        let reply = stub.call_when_ready(CallKind::State).unwrap();
        assert_eq!(reply["method"], "client.action");
        assert_eq!((stub.calls(), stub.resident_pids().len()), (1, 1));
    }

    /// A child that is ready but fails its first collection every time is a
    /// permanent cause too: three such children, then no spawn (M-813 §3.2).
    #[test]
    fn a_child_that_fails_every_first_collection_backs_off() {
        for (mode, failed) in [("error", "script"), ("stall", "timeout"), ("bad", "bad_reply")] {
            let stub = Stub::new(Policy { deadline: Duration::from_millis(300), ..quiet() });
            stub.start_child();
            stub.set("mode", mode);
            let mut fallbacks = Vec::new();
            for index in 0..6 {
                if index < 3 {
                    stub.wait_handshakes(index + 1);
                }
                let (result, connection) = stub.local.collect_native(&context(), oneshot);
                assert!(result.is_ok());
                fallbacks.push(connection.fallback.unwrap_or("none"));
                stub.local.after_reply();
            }
            assert_eq!(fallbacks, [failed, failed, failed, "backoff", "backoff", "backoff"], "{mode}");
            thread::sleep(Duration::from_millis(400));
            assert_eq!(stub.resident_pids().len(), 3, "{mode}: {:?}", stub.lines("spawns"));
            assert_eq!(lock(&stub.local.inner.state).failures, 3, "{mode}");
        }
    }

    #[test]
    fn the_spawn_backoff_doubles_to_its_cap_and_a_served_collection_resets_it() {
        let policy = Policy {
            backoff: Duration::from_secs(60),
            backoff_max: Duration::from_secs(150),
            backoff_after: 2,
            ..quiet()
        };
        let local = LocalRex::new(policy, false, Some(PathBuf::from("/nonexistent/rex")), Vec::new());
        let inner = &local.inner;
        let mut state = lock(&inner.state);
        let window = |state: &State| state.next_spawn_after.saturating_sub(monotonic_ns()) as f64 / 1e9;
        inner.count_failure(&mut state);
        assert_eq!((state.failures, state.next_spawn_after), (1, 0));
        for (expected, next) in [(60.0, 120), (120.0, 150), (150.0, 150)] {
            inner.count_failure(&mut state);
            let open = window(&state);
            assert!(open > expected - 1.0 && open <= expected, "{open} s, expected {expected} s");
            assert_eq!(state.backoff, Duration::from_secs(next));
        }
        inner.reset_failures(&mut state);
        assert_eq!((state.failures, state.backoff, state.next_spawn_after), (0, Duration::from_secs(60), 0));
    }

    #[test]
    fn a_failed_precheck_is_not_run_and_drops_the_child() {
        let stub = Stub::new(quiet());
        stub.start_ready_child();
        stub.set("call_not_run", "");
        assert_eq!(stub.call(CallKind::State, Duration::from_secs(2)), Err(CallError::NotRun("instance_changed")));
        assert_eq!(stub.call(CallKind::State, Duration::from_secs(2)), Err(CallError::NotRun("no_child")));
        assert_eq!(stub.calls(), 1);
    }

    #[test]
    fn an_in_band_error_keeps_the_child() {
        let stub = Stub::new(quiet());
        stub.start_ready_child();
        stub.set("call_error", "client.action: no such action");
        assert_eq!(
            stub.call(CallKind::State, Duration::from_secs(2)),
            Err(CallError::Failed("client.action: no such action".into()))
        );
        stub.clear("call_error");
        let reply = stub.call(CallKind::Read, Duration::from_secs(2)).unwrap();
        assert_eq!(reply, json!({"method":"client.action","params":{"action":"probe"}}));
        assert_eq!(stub.calls(), 2);
        assert_eq!(stub.resident_pids().len(), 1);
    }

    #[test]
    fn a_method_outside_the_allowlist_is_never_written() {
        let stub = Stub::new(quiet());
        stub.start_ready_child();
        for method in ["session.select", "client.perform", "server.status"] {
            let result = stub.local.call(&context(), CallKind::Read, method, &json!({}), Duration::from_secs(2));
            assert_eq!(result, Err(CallError::NotRun("method")));
        }
        assert!(stub.lines("requests").is_empty());
    }

    #[test]
    fn calls_never_spawn_and_respect_the_kill_switch() {
        let stub = Stub::new(quiet());
        assert_eq!(stub.call(CallKind::Read, Duration::from_secs(1)), Err(CallError::NotRun("no_child")));
        let off = LocalRex::new(quiet(), true, Some(stub.root.join("rex")), Vec::new());
        assert_eq!(
            off.call(&context(), CallKind::Read, "client.action", &json!({}), Duration::from_secs(1)),
            Err(CallError::NotRun("off"))
        );
        let (result, connection) = off.collect_native(&context(), oneshot);
        assert!(result.is_ok());
        assert_eq!(connection, Connection::oneshot("off"));
        off.after_reply();
        assert!(stub.lines("spawns").is_empty());
    }

    #[test]
    fn debug_builds_read_policy_overrides() {
        let mut policy = Policy::default();
        policy.apply(" max_age_ms=300,linger_ms=400,backoff_ms=5,deadline_ms=6,max_uses=3,janitor=off,bogus=1");
        assert_eq!(policy.max_age, Duration::from_millis(300));
        assert_eq!(policy.exit_empty_linger, Duration::from_millis(400));
        assert_eq!(policy.backoff, Duration::from_millis(5));
        assert_eq!(policy.deadline, Duration::from_millis(6));
        assert_eq!(policy.max_uses, 3);
        assert!(!policy.janitor);
    }

    #[test]
    fn the_script_starts_with_its_marker_line() {
        assert!(script().starts_with(&format!("{MARKER}\n")));
        assert!(CONNECTION_SCRIPT.starts_with(MARKER));
    }
}
