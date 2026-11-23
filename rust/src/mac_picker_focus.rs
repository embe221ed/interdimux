//! Keep the originating Mac's client id on each remote host, ready before Enter.
//!
//! An id is proven only by the originating app itself: its own action attaches a
//! session over its own connection to the host and returns the id (M-716). The id
//! belongs to that connection, so one entry serves every session on the host. The
//! sessions known to be attached for that exact id are kept beside it, because the
//! app must not be asked to select a session its connection has not attached.
use super::{
    automate_session_until, bundled_picker, connection::socket_identity, request, AppAction, LocalApp,
    RemoteSessionInfo,
};
use crate::rex::{self, RexContext};
use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, AtomicU8, Ordering};
use std::sync::mpsc::{self, RecvTimeoutError, TryRecvError};
use std::sync::{Arc, OnceLock};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

// Each step keeps today's bound: one home-server exchange, or the Apple Event.
const BACKGROUND_EXCHANGE: Duration = Duration::from_secs(2);
const EXCHANGE: Duration = Duration::from_secs(5);
const BACKGROUND_EVENT: Duration = Duration::from_secs(3);
const EVENT: Duration = Duration::from_secs(12);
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

impl ClientLookup {
    /// Ask the originating app to identify its connection to the host. Every
    /// step is bounded by its own limit and by `deadline`.
    pub fn identify(&self, background: bool, deadline: Instant, cancelled: &dyn Fn() -> bool) -> Result<String, String> {
        let key = &self.key;
        key.app.check_process()?;
        static SEQUENCE: AtomicU64 = AtomicU64::new(0);
        let pid = std::process::id();
        let birth =
            crate::worker_identity::get(pid).ok_or("Could not identify this picker request.")?;
        let token = format!("{pid}:{birth}:{}", SEQUENCE.fetch_add(1, Ordering::Relaxed));
        let binary = rex::resolve_binary()?;
        // An unrelated explicit Enter can proceed while a speculative lookup unwinds.
        let action_name = if background {
            "interdimux_macos_prepare_remote_client"
        } else {
            "interdimux_macos_remote_client"
        };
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
        exchange(
            json!({"phase":"prepare", "token":token, "client_id":key.local_client,
            "host":key.host, "host_id":key.host_id, "session_id":self.session_id}),
        )?;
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
        let response =
            exchange(json!({"phase":"take", "token":token, "client_id":key.local_client}))?;
        response["result"]["client_id"]
            .as_str()
            .filter(|id| {
                id.strip_prefix("client:")
                    .is_some_and(|suffix| !suffix.is_empty())
            })
            .map(str::to_owned)
            .ok_or_else(|| {
                "The originating Rex app did not identify its connection to the selected session."
                    .into()
            })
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
}

impl Default for ClientIds {
    fn default() -> Self {
        Self::new(default_runner(), bundled_picker().is_some(), BACKGROUND_BOUND)
    }
}

impl ClientIds {
    pub fn new(runner: Runner, background: bool, background_bound: Duration) -> Self {
        Self { entries: HashMap::new(), worker: None, runner, background, background_bound, generation: 0 }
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
            State::Pending(_) => unreachable!("joined above"),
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
    }

    /// At open, once the app is known: keep only this app's, home client's and
    /// home server's entries. With no app, every keyed entry stays.
    pub fn retain(&mut self, app: Option<&LocalApp>, local_client: &str, local_server: &str) {
        self.generation += 1;
        let Some(app) = app else { return };
        self.entries.retain(|key, entry| {
            let keep = key.app == *app && key.local_client == local_client && key.local_server == local_server;
            if !keep {
                entry.state.cancel();
            }
            keep
        });
    }

    /// Settle every finished background lookup.
    pub fn drain(&mut self) {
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
    pub fn wait(&mut self, key: &ClientKey, until: Instant) -> (&'static str, Option<f64>) {
        let Some(entry) = self.entries.get_mut(key) else { return ("none", None) };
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
            ids.retain(Some(&mac), "client:mac", "home");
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
        ids.retain(Some(&replaced), "client:mac", "home");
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
        ids.retain(Some(&mac), "client:mac", "home");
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
        ids.retain(Some(&mac), "client:mac", "home");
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
        ids.retain(Some(&mac), "client:mac", "home");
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
        ids.retain(None, "client:other", "home");
        assert_eq!(ids.get(&mine, None, "session:c", later()), Found::Cache("client:new".into()));
        ids.retain(Some(&one), "client:other", "home");
        assert_eq!(ids.get(&mine, None, "session:c", later()), Found::Miss(Miss::NoEntry));
        assert_eq!(counting.runs(), 0);
        // Without the bundled picker nothing runs in the background.
        let mut standalone = ClientIds::new(counting.runner(), false, Duration::from_secs(1));
        assert!(!standalone.ensure(lookup(&mine, "session:a"), None));
        assert_eq!(standalone.wait(&mine, later()).0, "none");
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
