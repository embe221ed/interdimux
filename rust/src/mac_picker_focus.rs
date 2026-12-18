//! Keep the originating Mac's client id on each remote host, ready before Enter.
//!
//! An id is proven only by the originating app itself: its own action attaches a
//! session over its own connection to the host and returns the id (M-716). The id
//! belongs to that connection, so one entry serves every session on the host. The
//! sessions known to be attached for that exact id are kept beside it, because the
//! app must not be asked to select a session its connection has not attached.
//!
//! With the resident picker (M-796) a lookup starts no process: the helper
//! stages and collects over its resident home connection (M-813), and the
//! picker sends the Apple Event itself, when the helper grants it one.
use super::{
    automate_session_until, bundled_picker, connection::socket_identity, request, AppAction, LocalApp,
    RemoteSessionInfo,
};
use crate::rex::{self, RexContext};
use crate::rex_local::{CallError, CallKind, LocalRex};
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet, VecDeque};
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, AtomicU8, Ordering};
use std::sync::mpsc::{self, RecvTimeoutError, TryRecvError};
use std::sync::{Arc, OnceLock};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

// Each step keeps today's bound: one home-server exchange, or the Apple Event.
const BACKGROUND_EXCHANGE: Duration = Duration::from_secs(2);
pub(super) const EXCHANGE: Duration = Duration::from_secs(5);
const BACKGROUND_EVENT: Duration = Duration::from_secs(3);
pub(super) const EVENT: Duration = Duration::from_secs(12);
/// The app's action names: separate background and explicit actions (M-759).
pub(super) const PREPARE_ACTION: &str = "interdimux_macos_prepare_remote_client";
pub(super) const IDENTIFY_ACTION: &str = "interdimux_macos_remote_client";
/// A background grant the resident picker has not answered by then is abandoned.
const GRANT_TIMEOUT: Duration = Duration::from_secs(5);
/// How long a background grant waits for the resident connection to be ready
/// (it is spent by each open's collection, and its spare starts after the
/// reply) before it stages through a CLI start instead.
const GRANT_DEFER: Duration = Duration::from_secs(1);
/// A background lookup: two exchanges and one non-prompting Apple Event.
const BACKGROUND_BOUND: Duration = Duration::from_secs(7);
/// The explicit lookup that `macos-serve --identify-remote-client` runs.
pub(super) const IDENTIFY_BOUND: Duration = Duration::from_secs(22);
pub(super) const TOO_SLOW: &str = "Rex took too long to identify this Mac's connection. Press Enter again.";
const SUPERSEDED: &str = "Preparation superseded";

/// The home server address, "" for the default one.
pub(super) fn home_server(context: &RexContext) -> String {
    context.server.clone().or_else(|| std::env::var("REX_SERVER").ok()).unwrap_or_default()
}

/// Everything a proof is scoped to. The session is not part of it: the id is
/// the same for every session the connection attaches to.
#[derive(Clone, Debug, Eq, PartialEq, Hash)]
pub(super) struct ClientKey {
    pub app: LocalApp,
    /// The app's client id on the home server.
    pub local_client: String,
    pub local_server: String,
    /// The declared host label the Apple Event lookup addresses.
    pub host: String,
    /// The physical host id from the verified inventory.
    pub host_id: String,
    /// The forward socket, for SSH hosts.
    pub tunnel: Option<PathBuf>,
}

impl ClientKey {
    pub fn new(app: &LocalApp, session: &RemoteSessionInfo, context: &RexContext) -> Self {
        Self {
            app: app.clone(),
            local_client: context.client_id.clone(),
            local_server: home_server(context),
            host: session.host.clone(),
            host_id: session.host_id.clone(),
            tunnel: session.tunnel.clone(),
        }
    }
}

/// One lookup: the key, and the session the app's action attaches.
#[derive(Clone, Debug)]
pub(super) struct ClientLookup {
    pub key: ClientKey,
    pub session_id: String,
}

/// A one-use token for a prepare and its take, unique to this helper process.
pub(super) fn new_token() -> Result<String, String> {
    static SEQUENCE: AtomicU64 = AtomicU64::new(0);
    let pid = std::process::id();
    let birth = crate::worker_identity::get(pid).ok_or("Could not identify this picker request.")?;
    Ok(format!("{pid}:{birth}:{}", SEQUENCE.fetch_add(1, Ordering::Relaxed)))
}

impl ClientLookup {
    /// The `prepare` request the app's action keeps until its Apple Event.
    pub fn prepare_args(&self, token: &str) -> Value {
        let key = &self.key;
        json!({"phase":"prepare", "token":token, "client_id":key.local_client,
               "host":key.host, "host_id":key.host_id, "session_id":self.session_id})
    }

    pub fn take_args(&self, token: &str) -> Value {
        json!({"phase":"take", "token":token, "client_id":self.key.local_client})
    }

    /// Ask the originating app to identify its connection to the host. Every
    /// step is bounded by its own limit and by `deadline`.
    pub fn identify(&self, background: bool, deadline: Instant, cancelled: &dyn Fn() -> bool) -> Result<String, String> {
        let key = &self.key;
        key.app.check_process()?;
        let token = new_token()?;
        let binary = rex::resolve_binary()?;
        // An unrelated explicit Enter can proceed while a speculative lookup unwinds.
        let action_name = if background { PREPARE_ACTION } else { IDENTIFY_ACTION };
        let step = |bound: Duration| {
            let remaining = deadline.saturating_duration_since(Instant::now());
            if remaining.is_zero() { Err(TOO_SLOW.to_owned()) } else { Ok(bound.min(remaining)) }
        };
        let exchange = |args: Value| {
            let body = json!({"action":action_name, "args":args}).to_string();
            request(
                &binary,
                (!key.local_server.is_empty()).then_some(key.local_server.as_str()),
                &["api", "call", "client.action", &body],
                step(if background { BACKGROUND_EXCHANGE } else { EXCHANGE })?,
                || false,
            )
        };
        if cancelled() {
            return Err(SUPERSEDED.into());
        }
        // Let each home-server request finish. Otherwise a late prepare could replace
        // a newer request in the same app's configuration action.
        exchange(self.prepare_args(&token))?;
        if cancelled() {
            return Err(SUPERSEDED.into());
        }
        let (action, bound) = if background {
            (AppAction::PrepareClient, BACKGROUND_EVENT)
        } else {
            (AppAction::IdentifyClient, EVENT)
        };
        automate_session_until(&key.app, &key.host, &self.session_id, action, Some(step(bound)?), cancelled)?;
        if cancelled() {
            return Err(SUPERSEDED.into());
        }
        taken(&exchange(self.take_args(&token))?)
    }
}

/// The id a `take` returned. Since the Apple Event no longer reads the host and
/// session first (M-796), the action keeps its own failure for `take`.
pub(super) fn taken(response: &Value) -> Result<String, String> {
    let result = &response["result"];
    if let Some(error) = result["error"].as_str().filter(|error| !error.is_empty()) {
        return Err(error.to_owned());
    }
    result["client_id"]
        .as_str()
        .filter(|id| id.strip_prefix("client:").is_some_and(|suffix| !suffix.is_empty()))
        .map(str::to_owned)
        .ok_or_else(|| "The originating Rex app did not identify its connection to the selected session.".into())
}

/// One home-server exchange of the lookup action (M-796).
#[derive(Debug)]
pub(super) enum Exchange {
    Done(Value),
    /// Not sent: the resident connection did not run the call, and the caller
    /// chose not to start a CLI for it (`Fallback::Defer` or `Fallback::Never`).
    /// Only a background staging gets this.
    Later,
    Failed(String),
}

/// When an exchange the resident connection did not run starts the one-shot CLI.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(super) enum Fallback {
    /// Always: an Enter's own exchange, or a background one that waited long enough.
    Cli,
    /// Not while the connection is only briefly unavailable (busy, its handshake
    /// still in flight, or spent by the collection this request answers): that
    /// answers `Later`. Any other reason (no child, connection off) starts the CLI.
    Defer,
    /// Never: every call it did not run answers `Later`. Staging on an `open`
    /// reply, where the child is always spent by that open's own collection (or
    /// the open went one-shot), so a CLI start would only delay the reply.
    Never,
}

/// `(action, args, bound, fallback)`: one `client.action` exchange on the home
/// server. Production is `home_action`; tests inject one.
pub(super) type Home<'a> = dyn FnMut(&str, Value, Duration, Fallback) -> Exchange + 'a;

/// The lookup action's `client.action` on the home server: over the helper's
/// resident connection (M-813) when it is idle and ready, else the one-shot CLI
/// as `fallback` allows. A stage or take changes the action's state, so the CLI
/// replays only a call that was certainly not delivered (`State`).
pub(super) fn home_action(local: &LocalRex, context: &RexContext, action: &str, args: Value, bound: Duration,
                          fallback: Fallback) -> Exchange {
    home_action_with(local, context, action, args, bound, fallback, &mut |body, bound| {
        let server = home_server(context);
        rex::resolve_binary().and_then(|binary| {
            request(&binary, (!server.is_empty()).then_some(server.as_str()),
                    &["api", "call", "client.action", &body.to_string()], bound, || false)
        })
    })
}

/// `home_action` with the one-shot CLI injected (`(body, bound)`), so tests
/// never resolve or start a real `rex`.
fn home_action_with(local: &LocalRex, context: &RexContext, action: &str, args: Value, bound: Duration,
                    fallback: Fallback, cli: &mut dyn FnMut(&Value, Duration) -> Result<Value, String>) -> Exchange {
    let body = json!({"action":action, "args":args});
    match local.call(context, CallKind::State, "client.action", &body, bound) {
        Ok(reply) => return Exchange::Done(reply),
        Err(CallError::Failed(message)) => return Exchange::Failed(message),
        Err(CallError::Unknown(reason)) => {
            return Exchange::Failed(format!("The local Rex connection stopped answering ({reason})."));
        }
        Err(CallError::NotRun(reason)) => match fallback {
            Fallback::Never => return Exchange::Later,
            Fallback::Defer if matches!(reason, "used" | "not_ready" | "busy") => return Exchange::Later,
            Fallback::Defer | Fallback::Cli => {}
        },
    }
    match cli(&body, bound) {
        Ok(reply) => Exchange::Done(reply),
        Err(error) => Exchange::Failed(error),
    }
}

/// Runs one lookup: (lookup, background, deadline, cancelled). Tests inject one.
pub(super) type Runner =
    Arc<dyn Fn(&ClientLookup, bool, Instant, &dyn Fn() -> bool) -> Result<String, String> + Send + Sync>;

fn default_runner() -> Runner {
    Arc::new(|lookup, background, deadline, cancelled| lookup.identify(background, deadline, cancelled))
}

/// Where an Enter's id came from, as reported in `client_source`.
#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(super) enum Source {
    Cache,
    Joined,
    Inline,
    AttachMiss,
    Retry,
}

impl Source {
    pub fn name(self) -> &'static str {
        match self {
            Self::Cache => "cache",
            Self::Joined => "joined",
            Self::Inline => "inline",
            Self::AttachMiss => "attach_miss",
            Self::Retry => "retry",
        }
    }

    /// No lookup ran in this Enter.
    pub fn prepared(self) -> bool {
        matches!(self, Self::Cache | Self::Joined)
    }
}

#[derive(Debug, Eq, PartialEq)]
pub(super) enum Found {
    Cache(String),
    Joined(String),
    Miss(Miss),
}

#[derive(Debug, Eq, PartialEq)]
pub(super) enum Miss {
    NoEntry,
    /// The id is known, but the session is not known to be attached for it.
    NotAttached(String, Source),
    /// The app answered that it cannot find this session; look it up first.
    NeedsLookup,
    Failed,
}

const QUEUED: u8 = 0;
const STARTED: u8 = 1;
const CANCELLED: u8 = 2;

type Outcome = (Result<String, String>, Duration);

struct Job {
    lookup: ClientLookup,
    state: Arc<AtomicU8>,
    deadline: Arc<OnceLock<Instant>>,
    reply: mpsc::Sender<Outcome>,
}

/// A background lookup the resident picker runs (M-796): queued until its grant
/// is out, then waiting for the app's answer, which only the request thread can
/// read. An Enter therefore never waits for one.
struct Native {
    session_id: String,
    generation: u64,
    /// When staging first had to wait for the resident connection in this
    /// opening (reset at each open: the connection is respawned for each one).
    deferred: Option<Instant>,
    grant: Option<Grant>,
}

struct Grant {
    token: String,
    /// When staging began: `lookup_ms` runs from here to seeding.
    since: Instant,
}

struct Pending {
    session_id: String,
    /// The open the job was queued in. A failure belongs to that open, however
    /// late it is settled, so the next open retries it.
    generation: u64,
    state: Arc<AtomicU8>,
    /// Set by the worker when it takes the job.
    deadline: Arc<OnceLock<Instant>>,
    result: mpsc::Receiver<Outcome>,
}

enum State {
    Ready { id: String, attached: HashSet<String>, needs_lookup: HashSet<String> },
    Pending(Pending),
    PendingNative(Native),
    Failed { generation: u64 },
}

impl State {
    fn ready(id: String, session: &str) -> Self {
        Self::Ready { id, attached: HashSet::from([session.to_owned()]), needs_lookup: HashSet::new() }
    }

    fn cancel(&self) {
        if let Self::Pending(pending) = self {
            pending.state.store(CANCELLED, Ordering::SeqCst);
        }
    }

    /// The state a finished job leaves.
    fn settle(pending: &Pending, outcome: Result<Outcome, ()>) -> Self {
        match outcome {
            Ok((Ok(id), _)) => Self::ready(id, &pending.session_id),
            _ => Self::Failed { generation: pending.generation },
        }
    }
}

struct Entry {
    /// (dev, ino) of the forward socket when the id was proven or the job started.
    socket: Option<(u64, u64)>,
    state: State,
}

/// The proven ids of the helper's current app, per host. One serial worker runs
/// background lookups: the app keeps one staged request per action name per home
/// client, so parallel lookups would replace each other's request.
pub(super) struct ClientIds {
    entries: HashMap<ClientKey, Entry>,
    worker: Option<(mpsc::Sender<Job>, JoinHandle<()>)>,
    runner: Runner,
    /// Background lookups need the bundled picker's non-prompting permission check.
    background: bool,
    background_bound: Duration,
    /// Bumped at every open, so a failed background lookup retries once per open.
    generation: u64,
    /// Background lookups are granted to the resident picker (M-796).
    native: bool,
    native_queue: VecDeque<ClientKey>,
    /// The key whose grant is out. One at a time: the app keeps one staged
    /// request per action name.
    granted: Option<ClientKey>,
    grant_timeout: Duration,
    grant_defer: Duration,
}

impl Default for ClientIds {
    fn default() -> Self {
        Self::new(default_runner(), bundled_picker().is_some(), BACKGROUND_BOUND)
    }
}

impl ClientIds {
    pub fn new(runner: Runner, background: bool, background_bound: Duration) -> Self {
        Self {
            entries: HashMap::new(),
            worker: None,
            runner,
            background,
            background_bound,
            generation: 0,
            native: false,
            native_queue: VecDeque::new(),
            granted: None,
            grant_timeout: GRANT_TIMEOUT,
            grant_defer: GRANT_DEFER,
        }
    }

    /// At open: whether this opening's app runs background lookups itself
    /// (`open.native_lookup`). Only the bundled picker can; a standalone helper
    /// keeps the process path. Without it no grant can be answered, so queued
    /// and granted native lookups are dropped. Returns the effective value.
    pub fn set_native(&mut self, native: bool) -> bool {
        self.native = native && self.background;
        if !self.native {
            self.entries.retain(|_, entry| !matches!(entry.state, State::PendingNative(_)));
            self.native_queue.clear();
            self.granted = None;
        }
        self.native
    }

    /// The id for `session`. A started background job for the key is joined
    /// until its own deadline, capped by `until`. A queued job that has not
    /// started is cancelled, so the app never runs two lookups for one Enter.
    pub fn get(&mut self, key: &ClientKey, socket: Option<(u64, u64)>, session: &str, until: Instant) -> Found {
        let Some(entry) = self.entries.get_mut(key) else { return Found::Miss(Miss::NoEntry) };
        if entry.socket != socket {
            // A replaced forward means a new ssh process, so the app reconnected.
            self.forget(key);
            return Found::Miss(Miss::NoEntry);
        }
        if matches!(entry.state, State::PendingNative(_)) {
            // The app's answer can only arrive on this request thread, so an Enter
            // cannot wait for it. It looks the id up itself; a late answer is ignored.
            self.forget(key);
            return Found::Miss(Miss::NoEntry);
        }
        let mut source = Source::Cache;
        if let State::Pending(pending) = &entry.state {
            if pending.state.compare_exchange(QUEUED, CANCELLED, Ordering::SeqCst, Ordering::SeqCst).is_ok() {
                self.entries.remove(key);
                return Found::Miss(Miss::NoEntry);
            }
            let bound = pending.deadline.get().map_or(until, |deadline| (*deadline).min(until));
            let outcome = match pending.result.recv_timeout(bound.saturating_duration_since(Instant::now())) {
                Ok(outcome) => Ok(outcome),
                Err(RecvTimeoutError::Disconnected) => Err(()),
                Err(RecvTimeoutError::Timeout) => {
                    self.forget(key);
                    return Found::Miss(Miss::NoEntry);
                }
            };
            entry.state = State::settle(pending, outcome);
            source = Source::Joined;
            // The forward can be replaced while Enter waits for the job; its id
            // would belong to the app's previous connection.
            if entry.socket != socket_identity(key.tunnel.as_deref()) {
                self.forget(key);
                return Found::Miss(Miss::NoEntry);
            }
        }
        match &entry.state {
            State::Ready { id, attached, .. } if attached.contains(session) => {
                if source == Source::Joined { Found::Joined(id.clone()) } else { Found::Cache(id.clone()) }
            }
            State::Ready { needs_lookup, .. } if needs_lookup.contains(session) => Found::Miss(Miss::NeedsLookup),
            State::Ready { id, .. } => Found::Miss(Miss::NotAttached(id.clone(), source)),
            State::Failed { .. } => Found::Miss(Miss::Failed),
            State::Pending(_) | State::PendingNative(_) => unreachable!("joined or forgotten above"),
        }
    }

    /// Queue a background lookup unless the key has an entry for this socket.
    /// A failure from an earlier open is retried once.
    pub fn ensure(&mut self, lookup: ClientLookup, socket: Option<(u64, u64)>) -> bool {
        if !self.background {
            return false;
        }
        match self.entries.get(&lookup.key) {
            Some(entry) if entry.socket == socket => match entry.state {
                State::Failed { generation } if generation < self.generation => {}
                _ => return false,
            },
            Some(_) => self.forget(&lookup.key),
            None => {}
        }
        if self.native {
            // The resident picker runs it once the helper grants it (`next_grant`).
            let native = Native { session_id: lookup.session_id, generation: self.generation, deferred: None,
                                  grant: None };
            self.entries.insert(lookup.key.clone(), Entry { socket, state: State::PendingNative(native) });
            self.native_queue.push_back(lookup.key);
            return true;
        }
        let state = Arc::new(AtomicU8::new(QUEUED));
        let deadline = Arc::new(OnceLock::new());
        let (reply, result) = mpsc::channel();
        let key = lookup.key.clone();
        let pending = Pending {
            session_id: lookup.session_id.clone(),
            generation: self.generation,
            state: state.clone(),
            deadline: deadline.clone(),
            result,
        };
        let job = Job { lookup, state, deadline, reply };
        if !self.sender().is_some_and(|sender| sender.send(job).is_ok()) {
            return false;
        }
        self.entries.insert(key, Entry { socket, state: State::Pending(pending) });
        true
    }

    fn sender(&mut self) -> Option<&mpsc::Sender<Job>> {
        if self.worker.is_none() {
            let (send, receive) = mpsc::channel::<Job>();
            let runner = self.runner.clone();
            let bound = self.background_bound;
            let thread = thread::Builder::new()
                .name("imux-rex-client".into())
                .spawn(move || {
                    for job in receive {
                        let deadline = Instant::now() + bound;
                        let _ = job.deadline.set(deadline);
                        if job.state.compare_exchange(QUEUED, STARTED, Ordering::SeqCst, Ordering::SeqCst).is_err() {
                            continue;
                        }
                        let started = Instant::now();
                        let state = &job.state;
                        let result = runner(&job.lookup, true, deadline, &|| state.load(Ordering::SeqCst) == CANCELLED);
                        let _ = job.reply.send((result, started.elapsed()));
                    }
                })
                .ok()?;
            self.worker = Some((send, thread));
        }
        self.worker.as_ref().map(|(send, _)| send)
    }

    /// Run a lookup now, in this thread, and keep its id.
    pub fn inline(&mut self, lookup: &ClientLookup, socket: Option<(u64, u64)>, deadline: Instant) -> Result<String, String> {
        if Instant::now() >= deadline {
            return Err(TOO_SLOW.into());
        }
        let id = (self.runner)(lookup, false, deadline, &|| false)?;
        self.seed(&lookup.key, socket, &id, &lookup.session_id);
        Ok(id)
    }

    /// Keep a proven id. The same id keeps its attachment sets.
    pub fn seed(&mut self, key: &ClientKey, socket: Option<(u64, u64)>, id: &str, session: &str) {
        if let Some(Entry { socket: known, state: State::Ready { id: old, attached, needs_lookup } }) = self.entries.get_mut(key) {
            if *known == socket && old == id {
                attached.insert(session.to_owned());
                needs_lookup.remove(session);
                return;
            }
        }
        self.forget(key);
        self.entries.insert(key.clone(), Entry { socket, state: State::ready(id.to_owned(), session) });
    }

    pub fn mark_attached(&mut self, key: &ClientKey, session: &str) {
        if let Some(Entry { state: State::Ready { attached, needs_lookup, .. }, .. }) = self.entries.get_mut(key) {
            needs_lookup.remove(session);
            attached.insert(session.to_owned());
        }
    }

    pub fn mark_needs_lookup(&mut self, key: &ClientKey, session: &str) {
        if let Some(Entry { state: State::Ready { attached, needs_lookup, .. }, .. }) = self.entries.get_mut(key) {
            attached.remove(session);
            needs_lookup.insert(session.to_owned());
        }
    }

    pub fn forget(&mut self, key: &ClientKey) {
        if let Some(entry) = self.entries.remove(key) {
            entry.state.cancel();
        }
        if self.granted.as_ref() == Some(key) {
            self.granted = None;
        }
    }

    /// Connection proofs are bound to a declaration, even when an edited
    /// endpoint still reaches the same physical host under the same name.
    pub fn forget_host(&mut self, label: &str) {
        self.entries.retain(|key, entry| {
            if key.host != label {
                return true;
            }
            entry.state.cancel();
            false
        });
        self.native_queue.retain(|key| key.host != label);
        if self.granted.as_ref().is_some_and(|key| key.host == label) {
            self.granted = None;
        }
    }

    /// Keep proofs and pending lookups only for this app's current connections.
    /// With no app, every keyed entry stays.
    pub fn retain(&mut self, app: Option<&LocalApp>, local_client: &str, local_server: &str,
                  app_servers: Option<&HashSet<String>>) {
        self.generation += 1;
        // Each opening spends the resident connection and starts its spare after
        // the reply, so a staging's wait for it counts from this opening.
        for entry in self.entries.values_mut() {
            if let State::PendingNative(native) = &mut entry.state {
                native.deferred = None;
            }
        }
        let Some(app) = app else { return };
        self.entries.retain(|key, entry| {
            let keep = key.app == *app && key.local_client == local_client && key.local_server == local_server
                && app_servers.map_or(true, |names| names.contains(&key.host));
            if !keep {
                entry.state.cancel();
            }
            keep
        });
        if self.granted.as_ref().is_some_and(|key| !self.entries.contains_key(key)) {
            self.granted = None;
        }
    }

    /// Settle every finished background lookup.
    pub fn drain(&mut self) {
        self.expire_grant();
        for entry in self.entries.values_mut() {
            let State::Pending(pending) = &entry.state else { continue };
            let outcome = match pending.result.try_recv() {
                Ok(outcome) => Ok(outcome),
                Err(TryRecvError::Disconnected) => Err(()),
                Err(TryRecvError::Empty) => continue,
            };
            entry.state = State::settle(pending, outcome);
        }
    }

    /// Benchmark hook: wait for the key's background lookup, until `until`.
    /// Returns `ready`, `failed`, `pending` or `none`, and the lookup's time.
    /// A native lookup cannot be waited for here: its answer is a later request.
    pub fn wait(&mut self, key: &ClientKey, until: Instant) -> (&'static str, Option<f64>) {
        let Some(entry) = self.entries.get_mut(key) else { return ("none", None) };
        if matches!(entry.state, State::PendingNative(_)) {
            return ("pending", None);
        }
        let mut lookup_ms = None;
        if let State::Pending(pending) = &entry.state {
            let outcome = match pending.result.recv_timeout(until.saturating_duration_since(Instant::now())) {
                Ok(outcome) => Ok(outcome),
                Err(RecvTimeoutError::Disconnected) => Err(()),
                Err(RecvTimeoutError::Timeout) => return ("pending", None),
            };
            if let Ok((_, elapsed)) = &outcome {
                lookup_ms = Some((elapsed.as_secs_f64() * 1000.0 * 100.0).round() / 100.0);
            }
            entry.state = State::settle(pending, outcome);
        }
        (if matches!(entry.state, State::Ready { .. }) { "ready" } else { "failed" }, lookup_ms)
    }

    /// A grant the app left unanswered past its timeout fails until the next open.
    fn expire_grant(&mut self) {
        let Some(key) = self.granted.clone() else { return };
        let Some(entry) = self.entries.get_mut(&key) else {
            self.granted = None;
            return;
        };
        match &entry.state {
            State::PendingNative(Native { grant: Some(grant), generation, .. }) => {
                if grant.since.elapsed() >= self.grant_timeout {
                    entry.state = State::Failed { generation: *generation };
                    self.granted = None;
                }
            }
            _ => self.granted = None,
        }
    }

    /// The next background lookup for the resident picker: stages `prepare` for
    /// the oldest queued native lookup and returns its grant,
    /// `{token, pid, birth}`, at most one at a time. A staging that has to wait
    /// for the resident connection keeps its place for a later reply. On an
    /// `opening` reply staging never starts a CLI: that open's own collection
    /// spent the connection, and the polls that follow can use its spare.
    pub fn next_grant(&mut self, home: &mut Home, opening: bool) -> Option<Value> {
        self.expire_grant();
        if !self.native || self.granted.is_some() {
            return None;
        }
        while let Some(key) = self.native_queue.pop_front() {
            let Some(entry) = self.entries.get_mut(&key) else { continue };
            let State::PendingNative(native) = &mut entry.state else { continue };
            if native.grant.is_some() {
                continue;
            }
            let generation = native.generation;
            let lookup = ClientLookup { key: key.clone(), session_id: native.session_id.clone() };
            let fallback = if opening {
                Fallback::Never
            } else if native.deferred.map_or(true, |first| first.elapsed() < self.grant_defer) {
                Fallback::Defer
            } else {
                Fallback::Cli
            };
            let staged = key.app.check_process().and_then(|()| new_token()).map(|token| {
                let since = Instant::now();
                (home(PREPARE_ACTION, lookup.prepare_args(&token), BACKGROUND_EXCHANGE, fallback), token, since)
            });
            match staged {
                Ok((Exchange::Done(_), token, since)) => {
                    let grant = json!({"token":token, "pid":key.app.pid, "birth":key.app.birth});
                    native.grant = Some(Grant { token, since });
                    self.granted = Some(key);
                    return Some(grant);
                }
                Ok((Exchange::Later, _, since)) => {
                    // The wait starts at the first poll that finds the connection unavailable.
                    if !opening {
                        native.deferred.get_or_insert(since);
                    }
                    self.native_queue.push_front(key);
                    return None;
                }
                Ok((Exchange::Failed(_), ..)) | Err(_) => entry.state = State::Failed { generation },
            }
        }
        None
    }

    /// The resident picker's answer to the grant that is out. A wrong or old
    /// token is ignored and leaves that grant out. Otherwise `take` collects
    /// the proof and seeds the cache, or the key fails until the next open.
    /// Returns `client_state` (`ready`, `failed`, `none` or `ignored`) and the
    /// lookup's time from staging to seeding.
    pub fn native_done(&mut self, token: &str, result: &Value, home: &mut Home) -> (&'static str, Option<f64>) {
        self.expire_grant();
        let Some(key) = self.granted.clone() else { return ("ignored", None) };
        let Some(entry) = self.entries.get_mut(&key) else { return ("ignored", None) };
        let State::PendingNative(Native { session_id, generation, grant: Some(grant), .. }) = &entry.state else {
            return ("ignored", None);
        };
        if grant.token != token {
            return ("ignored", None);
        }
        let (lookup, generation, since) =
            (ClientLookup { key: key.clone(), session_id: session_id.clone() }, *generation, grant.since);
        self.granted = None;
        let proof = key.app.check_process().and_then(|()| {
            if result["identified"] != true {
                return Err(result["error"].as_str().unwrap_or("The Rex app did not run the lookup.").to_owned());
            }
            match home(PREPARE_ACTION, lookup.take_args(token), BACKGROUND_EXCHANGE, Fallback::Cli) {
                Exchange::Done(reply) => taken(&reply),
                Exchange::Failed(error) => Err(error),
                Exchange::Later => Err("The local Rex connection was busy.".into()),
            }
        });
        let lookup_ms = Some((since.elapsed().as_secs_f64() * 1000.0 * 100.0).round() / 100.0);
        match proof {
            // The forward can be replaced while the app runs the lookup.
            Ok(id) if entry.socket == socket_identity(key.tunnel.as_deref()) => {
                entry.state = State::ready(id, &lookup.session_id);
                ("ready", lookup_ms)
            }
            Ok(_) => {
                self.entries.remove(&key);
                ("none", lookup_ms)
            }
            Err(_) => {
                entry.state = State::Failed { generation };
                ("failed", lookup_ms)
            }
        }
    }
}

impl Drop for ClientIds {
    fn drop(&mut self) {
        for entry in self.entries.values() {
            entry.state.cancel();
        }
        if let Some((sender, thread)) = self.worker.take() {
            drop(sender);
            let _ = thread.join();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Mutex;

    fn app(pid: u32) -> LocalApp {
        LocalApp { pid, birth: "test".into() }
    }

    fn key(app: &LocalApp, host: &str, tunnel: Option<PathBuf>) -> ClientKey {
        ClientKey {
            app: app.clone(),
            local_client: "client:mac".into(),
            local_server: "home".into(),
            host: host.into(),
            host_id: format!("host:{host}"),
            tunnel,
        }
    }

    fn lookup(key: &ClientKey, session: &str) -> ClientLookup {
        ClientLookup { key: key.clone(), session_id: session.into() }
    }

    /// A runner that records each run and can be held per host until released.
    #[derive(Clone, Default)]
    struct Counting {
        runs: Arc<Mutex<Vec<(String, String, bool)>>>,
        held: Arc<Mutex<HashSet<String>>>,
        delay: Arc<Mutex<Duration>>,
        answer: Arc<Mutex<Option<Result<String, String>>>>,
    }

    impl Counting {
        fn runner(&self) -> Runner {
            let this = self.clone();
            Arc::new(move |lookup, background, deadline, cancelled| {
                this.runs.lock().unwrap().push((lookup.key.host.clone(), lookup.session_id.clone(), background));
                let delay = *this.delay.lock().unwrap();
                let until = Instant::now() + delay;
                while this.held.lock().unwrap().contains(&lookup.key.host) || Instant::now() < until {
                    if cancelled() || Instant::now() >= deadline {
                        return Err("stopped".into());
                    }
                    thread::sleep(Duration::from_millis(2));
                }
                this.answer.lock().unwrap().clone().unwrap_or_else(|| Ok(format!("client:{}", lookup.key.host)))
            })
        }

        fn ids(&self, bound: Duration) -> ClientIds {
            ClientIds::new(self.runner(), true, bound)
        }

        fn runs(&self) -> usize {
            self.runs.lock().unwrap().len()
        }

        fn settle(&self, ids: &mut ClientIds, key: &ClientKey) -> &'static str {
            ids.wait(key, Instant::now() + Duration::from_secs(3)).0
        }
    }

    fn later() -> Instant {
        Instant::now() + Duration::from_secs(3)
    }

    #[test]
    fn one_lookup_per_key_and_each_change_causes_exactly_one_more() {
        let counting = Counting::default();
        let mut ids = counting.ids(Duration::from_secs(3));
        let mac = app(1);
        let build = key(&mac, "build", None);
        assert!(ids.ensure(lookup(&build, "session:a"), None));
        assert_eq!(counting.settle(&mut ids, &build), "ready");
        // Repeated prefill with an unchanged key, at the same and at later opens.
        for _ in 0..3 {
            assert!(!ids.ensure(lookup(&build, "session:b"), None));
            ids.retain(Some(&mac), "client:mac", "home", None);
        }
        assert_eq!(counting.runs(), 1);
        assert_eq!(ids.get(&build, None, "session:a", later()), Found::Cache("client:build".into()));
        // Reading never consumes.
        assert_eq!(ids.get(&build, None, "session:a", later()), Found::Cache("client:build".into()));
        assert_eq!(ids.get(&build, None, "session:b", later()),
                   Found::Miss(Miss::NotAttached("client:build".into(), Source::Cache)));

        // A changed app process: its open drops the old app's entries.
        let replaced = app(2);
        let moved = key(&replaced, "build", None);
        ids.retain(Some(&replaced), "client:mac", "home", None);
        assert_eq!(ids.get(&build, None, "session:a", later()), Found::Miss(Miss::NoEntry));
        assert!(ids.ensure(lookup(&moved, "session:a"), None));
        assert_eq!(counting.settle(&mut ids, &moved), "ready");
        assert_eq!(counting.runs(), 2);

        // A not_found answer drops the key.
        ids.forget(&moved);
        assert!(ids.ensure(lookup(&moved, "session:a"), None));
        assert_eq!(counting.settle(&mut ids, &moved), "ready");
        assert!(!ids.ensure(lookup(&moved, "session:a"), None));
        assert_eq!(counting.runs(), 3);
        assert!(counting.runs.lock().unwrap().iter().all(|(_, _, background)| *background));
    }

    #[cfg(unix)]
    #[test]
    fn a_replaced_forward_socket_causes_exactly_one_new_lookup() {
        let counting = Counting::default();
        let mut ids = counting.ids(Duration::from_secs(3));
        let dir = std::env::temp_dir().join(format!("imux-client-ids-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("forward.sock");
        std::fs::write(&path, "").unwrap();
        let socket = || socket_identity(Some(&path));
        // A new file at the same path has a new inode.
        let replace = |dir: &std::path::Path, path: &std::path::Path| {
            let spare = dir.join("spare");
            std::fs::write(&spare, "").unwrap();
            std::fs::remove_file(path).unwrap();
            std::fs::rename(&spare, path).unwrap();
        };
        let build = key(&app(1), "build", Some(path.clone()));
        assert!(ids.ensure(lookup(&build, "session:a"), socket()));
        assert_eq!(counting.settle(&mut ids, &build), "ready");
        assert_eq!(ids.get(&build, socket(), "session:a", later()), Found::Cache("client:build".into()));
        let old = socket();
        replace(&dir, &path);
        assert_ne!(socket(), old);
        assert_eq!(ids.get(&build, socket(), "session:a", later()), Found::Miss(Miss::NoEntry));
        assert!(ids.ensure(lookup(&build, "session:a"), socket()));
        assert_eq!(counting.settle(&mut ids, &build), "ready");
        assert!(!ids.ensure(lookup(&build, "session:a"), socket()));
        assert_eq!(counting.runs(), 2);

        // The forward is replaced while Enter joins a started job: the joined id
        // belongs to the app's previous connection, so it is dropped.
        ids.forget(&build);
        counting.held.lock().unwrap().insert("build".into());
        assert!(ids.ensure(lookup(&build, "session:a"), socket()));
        while counting.runs() < 3 {
            thread::sleep(Duration::from_millis(2));
        }
        let before = socket();
        let (held, swap_dir, swap_path) = (counting.held.clone(), dir.clone(), path.clone());
        let swapper = thread::spawn(move || {
            thread::sleep(Duration::from_millis(50));
            replace(&swap_dir, &swap_path);
            held.lock().unwrap().clear();
        });
        assert_eq!(ids.get(&build, before, "session:a", later()), Found::Miss(Miss::NoEntry));
        swapper.join().unwrap();
        assert_ne!(socket(), before);
        assert!(!ids.entries.contains_key(&build));
        // Exactly one new lookup follows, on the new forward.
        assert!(ids.ensure(lookup(&build, "session:a"), socket()));
        assert_eq!(counting.settle(&mut ids, &build), "ready");
        assert_eq!(ids.get(&build, socket(), "session:a", later()), Found::Cache("client:build".into()));
        assert_eq!(counting.runs(), 4);
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn a_failed_lookup_retries_only_at_the_next_open() {
        let counting = Counting::default();
        *counting.answer.lock().unwrap() = Some(Err("Background Automation unavailable".into()));
        let mut ids = counting.ids(Duration::from_secs(3));
        let mac = app(1);
        let build = key(&mac, "build", None);
        assert!(ids.ensure(lookup(&build, "session:a"), None));
        assert_eq!(counting.settle(&mut ids, &build), "failed");
        assert!(!ids.ensure(lookup(&build, "session:a"), None));
        assert_eq!(ids.get(&build, None, "session:a", later()), Found::Miss(Miss::Failed));
        assert_eq!(counting.runs(), 1);
        ids.retain(Some(&mac), "client:mac", "home", None);
        assert!(ids.ensure(lookup(&build, "session:a"), None));
        ids.drain();
        assert_eq!(counting.settle(&mut ids, &build), "failed");
        assert!(!ids.ensure(lookup(&build, "session:a"), None));
        assert_eq!(counting.runs(), 2);
    }

    #[test]
    fn a_failure_first_settled_after_the_next_open_is_retried_at_that_open() {
        let counting = Counting::default();
        *counting.answer.lock().unwrap() = Some(Err("Background Automation unavailable".into()));
        let mut ids = counting.ids(Duration::from_secs(3));
        let mac = app(1);
        let build = key(&mac, "build", None);
        let pending = |ids: &ClientIds| matches!(ids.entries[&build].state, State::Pending(_));
        // Nothing polls after a quick Esc, so the failure is first read at the next open.
        assert!(ids.ensure(lookup(&build, "session:a"), None));
        while counting.runs() == 0 {
            thread::sleep(Duration::from_millis(2));
        }
        ids.retain(Some(&mac), "client:mac", "home", None);
        let deadline = Instant::now() + Duration::from_secs(3);
        while pending(&ids) {
            assert!(Instant::now() < deadline, "the failed job never settled");
            ids.drain();
            thread::sleep(Duration::from_millis(2));
        }
        assert_eq!(ids.get(&build, None, "session:a", later()), Found::Miss(Miss::Failed));
        // That open's prefill retries it once.
        assert!(ids.ensure(lookup(&build, "session:a"), None));
        // The same holds when an Enter's join or the benchmark's wait settles it.
        ids.retain(Some(&mac), "client:mac", "home", None);
        assert_eq!(counting.settle(&mut ids, &build), "failed");
        assert!(ids.ensure(lookup(&build, "session:a"), None));
        assert_eq!(counting.settle(&mut ids, &build), "failed");
        assert!(!ids.ensure(lookup(&build, "session:a"), None));
        assert_eq!(counting.runs(), 3);
    }

    #[test]
    fn a_queued_job_is_cancelled_by_enter_and_a_started_one_is_joined() {
        let counting = Counting::default();
        let mut ids = counting.ids(Duration::from_secs(3));
        let mac = app(1);
        let first = key(&mac, "first", None);
        let second = key(&mac, "second", None);
        counting.held.lock().unwrap().insert("first".into());
        assert!(ids.ensure(lookup(&first, "session:a"), None));
        assert!(ids.ensure(lookup(&second, "session:b"), None));
        let deadline = Instant::now() + Duration::from_secs(3);
        while counting.runs() == 0 {
            assert!(Instant::now() < deadline, "the first job never started");
            thread::sleep(Duration::from_millis(2));
        }
        // Enter on another host never waits for the first host's lookup,
        // and the queued lookup of its own host is cancelled, not joined.
        let started = Instant::now();
        assert_eq!(ids.get(&second, None, "session:b", later()), Found::Miss(Miss::NoEntry));
        assert!(started.elapsed() < Duration::from_millis(500));
        // A started job of the same key is joined until it finishes.
        let release = counting.held.clone();
        let releaser = thread::spawn(move || {
            thread::sleep(Duration::from_millis(50));
            release.lock().unwrap().clear();
        });
        assert_eq!(ids.get(&first, None, "session:a", later()), Found::Joined("client:first".into()));
        releaser.join().unwrap();
        // The cancelled job never runs, even after the worker is free.
        thread::sleep(Duration::from_millis(50));
        assert_eq!(counting.runs(), 1);
        assert_eq!(ids.get(&first, None, "session:a", later()), Found::Cache("client:first".into()));
        assert_eq!(ids.get(&first, None, "session:other", later()),
                   Found::Miss(Miss::NotAttached("client:first".into(), Source::Cache)));
    }

    #[test]
    fn a_started_job_is_joined_only_until_its_own_deadline() {
        // This runner ignores its deadline and ends only when cancelled, so only
        // the join's own bound can end the wait.
        const IDLE: u8 = 0;
        const RUNNING: u8 = 1;
        const SAW_CANCEL: u8 = 2;
        let phase = Arc::new(AtomicU8::new(IDLE));
        let runner: Runner = {
            let phase = phase.clone();
            Arc::new(move |_: &ClientLookup, _: bool, _: Instant, cancelled: &dyn Fn() -> bool| {
                phase.store(RUNNING, Ordering::SeqCst);
                let limit = Instant::now() + Duration::from_secs(10);
                while !cancelled() {
                    assert!(Instant::now() < limit, "the abandoned job was never cancelled");
                    thread::sleep(Duration::from_millis(2));
                }
                phase.store(SAW_CANCEL, Ordering::SeqCst);
                Err("cancelled".into())
            })
        };
        let build = key(&app(1), "build", None);
        let run = |ids: &mut ClientIds, until: Duration| {
            phase.store(IDLE, Ordering::SeqCst);
            assert!(ids.ensure(lookup(&build, "session:a"), None));
            while phase.load(Ordering::SeqCst) != RUNNING {
                thread::sleep(Duration::from_millis(2));
            }
            let joined = Instant::now();
            let found = ids.get(&build, None, "session:a", Instant::now() + until);
            let waited = joined.elapsed();
            // Giving up on the join cancels the job.
            let limit = Instant::now() + Duration::from_secs(3);
            while phase.load(Ordering::SeqCst) != SAW_CANCEL {
                assert!(Instant::now() < limit, "the abandoned job was not cancelled");
                thread::sleep(Duration::from_millis(2));
            }
            (found, waited)
        };
        // The job's 150 ms deadline ends the join; the Enter's own bound is far later.
        let mut ids = ClientIds::new(runner.clone(), true, Duration::from_millis(150));
        let (found, waited) = run(&mut ids, Duration::from_secs(5));
        assert_eq!(found, Found::Miss(Miss::NoEntry));
        assert!(waited >= Duration::from_millis(100) && waited < Duration::from_secs(1),
                "the join did not end at the job's deadline: {waited:?}");
        // The Enter's bound also caps a join.
        let mut ids = ClientIds::new(runner, true, Duration::from_secs(5));
        let (found, waited) = run(&mut ids, Duration::from_millis(100));
        assert_eq!(found, Found::Miss(Miss::NoEntry));
        assert!(waited >= Duration::from_millis(90) && waited < Duration::from_secs(1),
                "the join did not end at the Enter's bound: {waited:?}");
    }

    #[test]
    fn attachment_sets_follow_the_exact_id_and_apps_never_share_entries() {
        let counting = Counting::default();
        let mut ids = counting.ids(Duration::from_secs(3));
        let (one, two) = (app(1), app(2));
        let mine = key(&one, "build", None);
        let theirs = key(&two, "build", None);
        assert_ne!(mine, theirs);
        ids.seed(&mine, None, "client:mine", "session:a");
        assert_eq!(ids.get(&theirs, None, "session:a", later()), Found::Miss(Miss::NoEntry));
        ids.mark_attached(&mine, "session:b");
        assert_eq!(ids.get(&mine, None, "session:b", later()), Found::Cache("client:mine".into()));
        ids.mark_needs_lookup(&mine, "session:b");
        assert_eq!(ids.get(&mine, None, "session:b", later()), Found::Miss(Miss::NeedsLookup));
        // A lookup for the same id attaches the session again and keeps the others.
        ids.seed(&mine, None, "client:mine", "session:b");
        assert_eq!(ids.get(&mine, None, "session:a", later()), Found::Cache("client:mine".into()));
        assert_eq!(ids.get(&mine, None, "session:b", later()), Found::Cache("client:mine".into()));
        // A different id restarts the sets.
        ids.seed(&mine, None, "client:new", "session:c");
        assert_eq!(ids.get(&mine, None, "session:a", later()),
                   Found::Miss(Miss::NotAttached("client:new".into(), Source::Cache)));
        // Without an app nothing is dropped; another home client drops this app's entry.
        ids.retain(None, "client:other", "home", None);
        assert_eq!(ids.get(&mine, None, "session:c", later()), Found::Cache("client:new".into()));
        ids.retain(Some(&one), "client:other", "home", None);
        assert_eq!(ids.get(&mine, None, "session:c", later()), Found::Miss(Miss::NoEntry));
        assert_eq!(counting.runs(), 0);
        // Without the bundled picker nothing runs in the background.
        let mut standalone = ClientIds::new(counting.runner(), false, Duration::from_secs(1));
        assert!(!standalone.ensure(lookup(&mine, "session:a"), None));
        assert_eq!(standalone.wait(&mine, later()).0, "none");
    }

    /// The home server as the resident connection would answer it: each
    /// exchange is recorded; `take` returns `id`, or the action's own `error`.
    /// With `later`, the resident connection is unavailable: any staging that
    /// may wait answers `Later`, as `home_action` does for a spent child.
    #[derive(Default)]
    struct HomeLog {
        calls: Vec<(String, Value, Fallback)>,
        later: bool,
        fail: Option<String>,
        take: Option<Value>,
    }

    impl HomeLog {
        fn exchange(&mut self, action: &str, args: Value, _: Duration, fallback: Fallback) -> Exchange {
            let take = args["phase"] == "take";
            self.calls.push((action.to_owned(), args, fallback));
            if self.later && fallback != Fallback::Cli {
                return Exchange::Later;
            }
            if let Some(error) = &self.fail {
                return Exchange::Failed(error.clone());
            }
            Exchange::Done(if take {
                self.take.clone().unwrap_or_else(|| json!({"result":{"client_id":"client:proven"}}))
            } else {
                json!({"client_actions":[]})
            })
        }

        fn phases(&self) -> Vec<String> {
            self.calls.iter().map(|(_, args, _)| args["phase"].as_str().unwrap().to_owned()).collect()
        }
    }

    /// A grant on a remote poll's reply.
    fn grant(ids: &mut ClientIds, home: &mut HomeLog) -> Option<Value> {
        grant_on(ids, home, false)
    }

    fn grant_on(ids: &mut ClientIds, home: &mut HomeLog, opening: bool) -> Option<Value> {
        ids.next_grant(&mut |action: &str, args: Value, bound: Duration, fallback: Fallback| {
            home.exchange(action, args, bound, fallback)
        }, opening)
    }

    fn done(ids: &mut ClientIds, home: &mut HomeLog, token: &str, result: Value) -> (&'static str, Option<f64>) {
        ids.native_done(token, &result, &mut |action: &str, args: Value, bound: Duration, fallback: Fallback| {
            home.exchange(action, args, bound, fallback)
        })
    }

    /// The test process as the Rex app: native lookups check its pid and birth.
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    fn this_app() -> LocalApp {
        LocalApp { pid: std::process::id(), birth: crate::worker_identity::get(std::process::id()).unwrap() }
    }

    fn native(counting: &Counting) -> ClientIds {
        let mut ids = counting.ids(Duration::from_secs(3));
        assert!(ids.set_native(true));
        ids
    }

    /// M-796: a background lookup starts no process. Staging and collection go
    /// to the home server, the app runs the Apple Event, one grant at a time.
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    #[test]
    fn native_lookups_are_staged_then_granted_one_at_a_time() {
        let counting = Counting::default();
        let mut ids = native(&counting);
        let mac = this_app();
        let build = key(&mac, "build", None);
        let other = key(&mac, "other", None);
        assert!(ids.ensure(lookup(&build, "session:a"), None));
        assert!(ids.ensure(lookup(&other, "session:b"), None));
        assert!(!ids.ensure(lookup(&build, "session:a"), None), "a queued native lookup was queued twice");
        let mut home = HomeLog::default();
        let first = grant(&mut ids, &mut home).expect("no grant for the first host");
        let token = first["token"].as_str().unwrap().to_owned();
        assert_eq!((first["pid"].as_u64(), first["birth"].as_str()), (Some(mac.pid as u64), Some(mac.birth.as_str())));
        // Staged before the grant goes out, with the grant's own token.
        let (action, args, fallback) = &home.calls[0];
        assert_eq!((action.as_str(), *fallback), (PREPARE_ACTION, Fallback::Defer));
        assert_eq!((&args["phase"], &args["token"], &args["session_id"], &args["host"], &args["client_id"]),
                   (&json!("prepare"), &json!(token), &json!("session:a"), &json!("build"), &json!("client:mac")));
        // The app holds one staged request per action name: no second grant while one is out.
        assert_eq!(grant(&mut ids, &mut home), None);
        assert_eq!(home.calls.len(), 1);
        // A wrong token, and a late answer with an old one, are ignored; the grant stays out.
        assert_eq!(done(&mut ids, &mut home, "other-token", json!({"identified":true})), ("ignored", None));
        assert_eq!(grant(&mut ids, &mut home), None);
        let (state, lookup_ms) = done(&mut ids, &mut home, &token, json!({"identified":true}));
        assert_eq!(state, "ready");
        assert!(lookup_ms.is_some_and(|ms| ms >= 0.0));
        assert_eq!(home.phases(), ["prepare", "take"]);
        assert_eq!((&home.calls[1].1["token"], home.calls[1].2), (&json!(token), Fallback::Cli));
        assert_eq!(ids.get(&build, None, "session:a", later()), Found::Cache("client:proven".into()));
        assert_eq!(done(&mut ids, &mut home, &token, json!({"identified":true})), ("ignored", None));
        // Then the next host.
        let second = grant(&mut ids, &mut home).expect("no grant for the second host");
        assert_ne!(second["token"], first["token"]);
        assert_eq!(home.calls[2].1["host"], "other");
        // No lookup process ran.
        assert_eq!(counting.runs(), 0);
    }

    #[cfg(any(target_os = "linux", target_os = "macos"))]
    #[test]
    fn a_grant_waits_briefly_for_the_resident_connection_then_uses_the_cli() {
        let counting = Counting::default();
        let mut ids = native(&counting);
        ids.grant_defer = Duration::from_millis(60);
        let mac = this_app();
        let build = key(&mac, "build", None);
        assert!(ids.ensure(lookup(&build, "session:a"), None));
        // The collection this reply answers spent the connection: no grant, no CLI.
        let mut home = HomeLog { later: true, ..HomeLog::default() };
        assert_eq!(grant(&mut ids, &mut home), None);
        assert_eq!(grant(&mut ids, &mut home), None);
        assert!(home.calls.iter().all(|(_, _, fallback)| *fallback == Fallback::Defer));
        // Past the bound, staging may start the CLI.
        thread::sleep(Duration::from_millis(80));
        assert!(grant(&mut ids, &mut home).is_some());
        assert_eq!(home.calls.last().unwrap().2, Fallback::Cli);
    }

    /// An open's reply never stages through the CLI: that open's collection
    /// spent the resident connection. The wait for its spare counts from each
    /// opening's first poll, so a key that waited in an earlier opening does not
    /// start a CLI at the next one.
    #[cfg(any(target_os = "linux", target_os = "macos"))]
    #[test]
    fn a_grant_on_an_open_reply_or_after_reopening_never_starts_the_cli_at_once() {
        let counting = Counting::default();
        let mut ids = native(&counting);
        ids.grant_defer = Duration::from_millis(60);
        let mac = this_app();
        let build = key(&mac, "build", None);
        assert!(ids.ensure(lookup(&build, "session:a"), None));
        let mut home = HomeLog { later: true, ..HomeLog::default() };
        // Deferred in one opening, then dismissed before its spare was ready.
        assert_eq!(grant(&mut ids, &mut home), None);
        thread::sleep(Duration::from_millis(80));
        // The next open: no new lookup is queued, and its reply never starts a CLI.
        ids.retain(Some(&mac), "client:mac", "home", None);
        assert!(!ids.ensure(lookup(&build, "session:a"), None));
        assert_eq!(grant_on(&mut ids, &mut home, true), None);
        assert_eq!(home.calls.last().unwrap().2, Fallback::Never);
        // Long after that open, its first poll may still wait: the window restarted.
        thread::sleep(Duration::from_millis(80));
        assert_eq!(grant(&mut ids, &mut home), None);
        assert_eq!(home.calls.last().unwrap().2, Fallback::Defer);
        thread::sleep(Duration::from_millis(80));
        let first = grant(&mut ids, &mut home).expect("no grant once the wait ran out");
        assert_eq!(home.calls.last().unwrap().2, Fallback::Cli);
        assert_eq!(done(&mut ids, &mut home, first["token"].as_str().unwrap(), json!({"identified":true})).0, "ready");
        // An open reply whose connection does run the call (a debug policy that
        // keeps the child for several collections) grants at once.
        ids.retain(Some(&mac), "client:mac", "home", None);
        let other = key(&mac, "other", None);
        assert!(ids.ensure(lookup(&other, "session:b"), None));
        home.later = false;
        assert!(grant_on(&mut ids, &mut home, true).is_some());
        assert_eq!((home.calls.last().unwrap().1["host"].as_str(), home.calls.last().unwrap().2),
                   (Some("other"), Fallback::Never));
        assert_eq!(counting.runs(), 0);
    }

    #[cfg(any(target_os = "linux", target_os = "macos"))]
    #[test]
    fn unanswered_and_failed_grants_retry_at_the_next_open() {
        let counting = Counting::default();
        let mut ids = native(&counting);
        ids.grant_timeout = Duration::from_millis(50);
        let mac = this_app();
        let build = key(&mac, "build", None);
        assert!(ids.ensure(lookup(&build, "session:a"), None));
        let mut home = HomeLog::default();
        let token = grant(&mut ids, &mut home).unwrap()["token"].as_str().unwrap().to_owned();
        thread::sleep(Duration::from_millis(70));
        ids.drain();
        assert_eq!(ids.get(&build, None, "session:a", later()), Found::Miss(Miss::Failed));
        // The abandoned grant's late answer is ignored, and nothing retries before the next open.
        assert_eq!(done(&mut ids, &mut home, &token, json!({"identified":true})), ("ignored", None));
        assert!(!ids.ensure(lookup(&build, "session:a"), None));
        ids.retain(Some(&mac), "client:mac", "home", None);
        assert!(ids.ensure(lookup(&build, "session:a"), None));
        // A denied Apple Event fails the key without a take.
        let token = grant(&mut ids, &mut home).unwrap()["token"].as_str().unwrap().to_owned();
        let calls = home.calls.len();
        let (state, _) = done(&mut ids, &mut home, &token, json!({"error":"Background Automation unavailable"}));
        assert_eq!(state, "failed");
        assert_eq!(home.calls.len(), calls);
        assert_eq!(ids.get(&build, None, "session:a", later()), Found::Miss(Miss::Failed));
        // The action's own failure, returned by take, fails it too.
        ids.retain(Some(&mac), "client:mac", "home", None);
        assert!(ids.ensure(lookup(&build, "session:a"), None));
        let token = grant(&mut ids, &mut home).unwrap()["token"].as_str().unwrap().to_owned();
        home.take = Some(json!({"result":{"error":"The Rex host changed. Refresh the picker."}}));
        assert_eq!(done(&mut ids, &mut home, &token, json!({"identified":true})).0, "failed");
        // A staging failure fails the key at once.
        ids.retain(Some(&mac), "client:mac", "home", None);
        assert!(ids.ensure(lookup(&build, "session:a"), None));
        home.fail = Some("Rex CLI: no such action".into());
        assert_eq!(grant(&mut ids, &mut home), None);
        assert_eq!(ids.get(&build, None, "session:a", later()), Found::Miss(Miss::Failed));
        assert_eq!(counting.runs(), 0);
    }

    #[cfg(any(target_os = "linux", target_os = "macos"))]
    #[test]
    fn an_enter_never_waits_for_a_native_lookup_and_its_late_answer_is_ignored() {
        let counting = Counting::default();
        let mut ids = native(&counting);
        let mac = this_app();
        let build = key(&mac, "build", None);
        let other = key(&mac, "other", None);
        let mut home = HomeLog::default();
        // Queued and not yet granted: the Enter takes it over at once.
        assert!(ids.ensure(lookup(&build, "session:a"), None));
        let started = Instant::now();
        assert_eq!(ids.get(&build, None, "session:a", later()), Found::Miss(Miss::NoEntry));
        // Granted: the same, and the answer that follows is ignored.
        assert!(ids.ensure(lookup(&build, "session:a"), None));
        assert!(ids.ensure(lookup(&other, "session:b"), None));
        let token = grant(&mut ids, &mut home).unwrap()["token"].as_str().unwrap().to_owned();
        assert_eq!(ids.wait(&build, later()), ("pending", None));
        assert_eq!(ids.get(&build, None, "session:a", later()), Found::Miss(Miss::NoEntry));
        assert!(started.elapsed() < Duration::from_millis(500));
        assert_eq!(done(&mut ids, &mut home, &token, json!({"identified":true})), ("ignored", None));
        // The next host's grant is no longer held up.
        assert_eq!(grant(&mut ids, &mut home).unwrap()["pid"], mac.pid);
        assert_eq!(home.calls.last().unwrap().1["host"], "other");
    }

    #[cfg(any(target_os = "linux", target_os = "macos"))]
    #[test]
    fn a_forward_replaced_while_the_app_looks_up_keeps_no_id() {
        let counting = Counting::default();
        let mut ids = native(&counting);
        let dir = std::env::temp_dir().join(format!("imux-native-forward-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        let path = dir.join("forward.sock");
        std::fs::write(&path, "").unwrap();
        let mac = this_app();
        let build = key(&mac, "build", Some(path.clone()));
        assert!(ids.ensure(lookup(&build, "session:a"), socket_identity(Some(&path))));
        let mut home = HomeLog::default();
        let token = grant(&mut ids, &mut home).unwrap()["token"].as_str().unwrap().to_owned();
        std::fs::write(dir.join("spare"), "").unwrap();
        std::fs::remove_file(&path).unwrap();
        std::fs::rename(dir.join("spare"), &path).unwrap();
        assert_eq!(done(&mut ids, &mut home, &token, json!({"identified":true})).0, "none");
        assert_eq!(ids.get(&build, socket_identity(Some(&path)), "session:a", later()), Found::Miss(Miss::NoEntry));
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn without_the_resident_picker_lookups_keep_the_process_path() {
        let counting = Counting::default();
        // A standalone helper has no bundled picker: no grant, no background lookup.
        let mut standalone = ClientIds::new(counting.runner(), false, Duration::from_secs(1));
        assert!(!standalone.set_native(true));
        let mac = app(1);
        let build = key(&mac, "build", None);
        assert!(!standalone.ensure(lookup(&build, "session:a"), None));
        let mut home = HomeLog::default();
        assert_eq!(grant(&mut standalone, &mut home), None);
        // An open without `native_lookup`: the process path, and no grant.
        let mut ids = counting.ids(Duration::from_secs(3));
        assert!(!ids.set_native(false));
        assert!(ids.ensure(lookup(&build, "session:a"), None));
        assert_eq!(counting.settle(&mut ids, &build), "ready");
        assert_eq!(grant(&mut ids, &mut home), None);
        assert_eq!((counting.runs(), home.calls.len()), (1, 0));
        // Native lookups an open without the flag can no longer answer are dropped.
        let mut native = native(&counting);
        assert!(native.ensure(lookup(&build, "session:a"), None));
        native.set_native(false);
        assert_eq!(native.get(&build, None, "session:a", later()), Found::Miss(Miss::NoEntry));
        assert_eq!(grant(&mut native, &mut home), None);
    }

    /// The resident connection's answers as staging sees them (M-796), on the
    /// counting stub: a child still in its handshake or spent by a collection
    /// makes a staging that may wait answer `Later`, with no CLI; an open
    /// reply's staging never starts one; an Enter's always may. The CLI is a
    /// closure here, so no test can start a real `rex`.
    #[cfg(unix)]
    #[test]
    fn home_action_leaves_a_starting_or_spent_child_to_a_later_reply_and_otherwise_uses_the_cli() {
        use crate::rex_local::Policy;
        use std::cell::RefCell;
        use std::os::unix::fs::PermissionsExt;
        struct Root(PathBuf);
        impl Drop for Root {
            fn drop(&mut self) {
                let _ = std::fs::remove_dir_all(&self.0);
            }
        }
        let root = Root(std::env::temp_dir().join(format!("imux-home-action-{}", std::process::id())));
        let _ = std::fs::remove_dir_all(&root.0);
        std::fs::create_dir_all(&root.0).unwrap();
        let root = &root.0;
        let binary = root.join("rex");
        std::fs::write(&binary, include_str!("../tests/rex_local_stub.py")).unwrap();
        std::fs::set_permissions(&binary, std::fs::Permissions::from_mode(0o700)).unwrap();
        // The child answers `ready` only after this, so it is still starting below.
        std::fs::write(root.join("ready_delay"), "0.5").unwrap();
        let local = LocalRex::for_test(binary, Policy { janitor: false, ..Policy::default() }, root);
        let context = RexContext {
            server: None, client_id: "client:mac".into(), session_id: String::new(), window_id: String::new(),
            block_id: String::new(), picker_block_id: None, origin_zoomed_block_id: None, snapshot_file: None,
            result_file: None,
        };
        let clis = RefCell::new(0);
        let served = || std::fs::read_to_string(root.join("actions")).unwrap_or_default().lines().count();
        let stage = |fallback: Fallback| {
            home_action_with(&local, &context, PREPARE_ACTION, json!({"phase":"prepare","token":"t"}),
                             Duration::from_secs(2), fallback, &mut |body: &Value, _: Duration| {
                assert_eq!(body["action"], PREPARE_ACTION);
                *clis.borrow_mut() += 1;
                Ok(json!({"client_actions":[], "cli":true}))
            })
        };
        let cli = |exchange: Exchange| matches!(exchange, Exchange::Done(reply) if reply["cli"] == true);
        let later = |exchange: Exchange| matches!(exchange, Exchange::Later);
        // No child yet (the first open goes one-shot): only an open reply holds back.
        assert!(later(stage(Fallback::Never)));
        assert!(cli(stage(Fallback::Defer)) && cli(stage(Fallback::Cli)));
        assert_eq!(*clis.borrow(), 2);
        let snapshot = json!({"version":1,"host_id":"local","local_host_id":"local","instance_id":"instance:1",
                              "sessions":[{"session_id":"session:local","label":"Local workspace"}],
                              "views":{"session:local":{"windows":[]}}});
        let oneshot = || rex::decode_native_collection(json!({"clients":{"clients":[]},"snapshot":snapshot}), &context);
        assert!(local.collect_native(&context, oneshot).0.is_ok());
        local.after_reply();
        // Its handshake is still in flight.
        assert!(later(stage(Fallback::Never)) && later(stage(Fallback::Defer)));
        assert!(cli(stage(Fallback::Cli)));
        assert_eq!((*clis.borrow(), served()), (3, 0));
        // Ready and idle: the resident connection runs it, whatever the fallback.
        let deadline = Instant::now() + Duration::from_secs(10);
        while !std::fs::read_to_string(root.join("readies")).is_ok_and(|text| !text.is_empty()) {
            assert!(Instant::now() < deadline, "the stub child never answered ready");
            thread::sleep(Duration::from_millis(10));
        }
        for fallback in [Fallback::Never, Fallback::Defer] {
            assert!(matches!(stage(fallback), Exchange::Done(reply) if reply["client_actions"].is_array()
                             && reply.get("cli").is_none()));
        }
        assert_eq!((*clis.borrow(), served()), (3, 2));
        // Spent by a collection, as on every open reply.
        let (collected, connection) = local.collect_native(&context, || panic!("served one-shot"));
        assert!(collected.is_ok() && connection.kind == "spare");
        assert!(later(stage(Fallback::Never)) && later(stage(Fallback::Defer)));
        assert!(cli(stage(Fallback::Cli)));
        assert_eq!((*clis.borrow(), served()), (4, 2));
    }

    #[test]
    fn take_returns_the_proof_or_the_actions_own_failure() {
        assert_eq!(taken(&json!({"result":{"client_id":"client:a"}})).as_deref(), Ok("client:a"));
        assert_eq!(taken(&json!({"result":{"error":"The Rex host changed. Refresh the picker."}})),
                   Err("The Rex host changed. Refresh the picker.".into()));
        for invalid in [json!({"result":{"client_id":"client:"}}), json!({"result":{"client_id":"other"}}),
                        json!({"client_actions":[]})] {
            assert!(taken(&invalid).unwrap_err().contains("did not identify"), "{invalid}");
        }
    }

    #[test]
    fn an_inline_lookup_seeds_and_respects_its_deadline() {
        let counting = Counting::default();
        let mut ids = counting.ids(Duration::from_secs(3));
        let build = key(&app(1), "build", None);
        assert_eq!(ids.inline(&lookup(&build, "session:a"), None, Instant::now()), Err(TOO_SLOW.into()));
        assert_eq!(counting.runs(), 0);
        assert_eq!(ids.inline(&lookup(&build, "session:a"), None, later()).as_deref(), Ok("client:build"));
        assert_eq!(counting.runs.lock().unwrap()[0], ("build".into(), "session:a".into(), false));
        assert_eq!(ids.get(&build, None, "session:a", later()), Found::Cache("client:build".into()));
    }
}
