#![cfg(all(unix, feature = "macos-picker"))]
//! `imux macos-poke <app> <url>` end to end (M-805).
//!
//! Each test gets a short home under /tmp and a fake bundle that is a bare
//! directory. `INTERDIMUX_POKE_OPEN` replaces `/usr/bin/open` with a stub
//! that records its arguments. Only debug builds honour that override, so
//! under `cargo test --release` every case that could reach the fallback is
//! skipped: no test may ever run the real `open`. The in-crate tests of
//! `mac_poke` cover the same decisions without exec in both profiles.

use std::io::{BufRead, BufReader, Write};
use std::os::unix::fs::{symlink, MetadataExt, PermissionsExt};
use std::os::unix::net::UnixListener;
use std::path::{Path, PathBuf};
use std::process::{Command, Output};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant};

const RUN: &str = "Library/Application Support/interdimux/run";
const URL: &str = "interdimux-picker://open?client_id=client%3Aapp&session_id=s&origin=key&press=5ca1-1&lua_ms=0.42";

static NEXT: AtomicU64 = AtomicU64::new(1);

fn fallback_is_safe() -> bool {
    if !cfg!(debug_assertions) {
        eprintln!("skipped: a release imux ignores INTERDIMUX_POKE_OPEN and would run the real open");
        return false;
    }
    true
}

struct Fixture {
    root: PathBuf,
    home: PathBuf,
    app: PathBuf,
    stub: PathBuf,
    record: PathBuf,
}

impl Fixture {
    /// `run_mode`: the socket directory's mode, or None for no directory.
    fn new(run_mode: Option<u32>) -> Self {
        let root = PathBuf::from(format!("/tmp/imux-poke-{}-{}", std::process::id(), NEXT.fetch_add(1, Ordering::Relaxed)));
        let home = root.join("h");
        let app = root.join("Fake.app");
        std::fs::create_dir_all(&app).unwrap();
        std::fs::create_dir_all(home.join("Library/Application Support")).unwrap();
        let stub = root.join("open-stub");
        std::fs::write(&stub, "#!/bin/sh\nfor arg in \"$@\"; do printf '%s\\n' \"$arg\"; done > \"$POKE_RECORD\"\n").unwrap();
        std::fs::set_permissions(&stub, std::fs::Permissions::from_mode(0o755)).unwrap();
        let fixture = Self { record: root.join("open-argv"), root, home, app, stub };
        if let Some(mode) = run_mode {
            fixture.make_run(&fixture.home, mode);
        }
        fixture
    }

    fn make_run(&self, home: &Path, mode: u32) {
        let run = home.join(RUN);
        std::fs::create_dir_all(&run).unwrap();
        std::fs::set_permissions(run.parent().unwrap(), std::fs::Permissions::from_mode(0o700)).unwrap();
        std::fs::set_permissions(&run, std::fs::Permissions::from_mode(mode)).unwrap();
    }

    /// The name macos/Sources/PickerTrigger.swift gives this bundle.
    fn name(&self) -> String {
        let bundle = std::fs::metadata(&self.app).unwrap();
        format!("picker-{:x}-{:x}.sock", bundle.dev() as u32, bundle.ino())
    }

    fn socket(&self) -> PathBuf {
        self.home.join(RUN).join(self.name())
    }

    fn poke_with(&self, home: &Path, args: &[&str]) -> (Output, Duration) {
        let started = Instant::now();
        let output = Command::new(env!("CARGO_BIN_EXE_imux"))
            .arg("macos-poke")
            .args(args)
            .env_clear()
            .env("HOME", home)
            .env("PATH", "/usr/bin:/bin")
            .env("REX_SERVER", "unix:///nonexistent")
            .env("INTERDIMUX_POKE_OPEN", &self.stub)
            .env("POKE_RECORD", &self.record)
            .output()
            .unwrap();
        (output, started.elapsed())
    }

    fn poke(&self) -> (Output, Duration) {
        let app = self.app.to_str().unwrap().to_owned();
        self.poke_with(&self.home, &[&app, URL])
    }

    /// The stub's argv, if it ran.
    fn opened(&self) -> Option<Vec<String>> {
        std::fs::read_to_string(&self.record).ok().map(|text| text.lines().map(String::from).collect())
    }

    fn open_argv(&self) -> Vec<String> {
        vec!["-g".into(), "-a".into(), self.app.to_str().unwrap().into(), URL.into()]
    }
}

impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.root);
    }
}

/// Accepts one connection, reads its line, then sends `answer`. Without an
/// answer it waits for the sender to hang up, and also returns how long the
/// sender kept the connection after it was accepted.
fn listen(path: &Path, answer: Option<&'static [u8]>) -> std::thread::JoinHandle<(String, Option<Duration>)> {
    let listener = UnixListener::bind(path).unwrap();
    std::thread::spawn(move || {
        let (stream, _) = listener.accept().unwrap();
        let accepted = Instant::now();
        let mut reader = BufReader::new(stream);
        let mut line = String::new();
        reader.read_line(&mut line).unwrap();
        let Some(answer) = answer else {
            // The sender's socket closes when it execs the fallback.
            reader.get_mut().set_read_timeout(Some(Duration::from_secs(5))).unwrap();
            let mut rest = Vec::new();
            let hung_up = std::io::Read::read_to_end(&mut reader, &mut rest).is_ok() && rest.is_empty();
            return (line, hung_up.then(|| accepted.elapsed()));
        };
        reader.get_mut().write_all(answer).unwrap();
        (line, None)
    })
}

/// A listener that must never be contacted.
fn decoy(path: &Path) -> UnixListener {
    let listener = UnixListener::bind(path).unwrap();
    listener.set_nonblocking(true).unwrap();
    listener
}

fn untouched(listener: &UnixListener) -> bool {
    matches!(listener.accept(), Err(error) if error.kind() == std::io::ErrorKind::WouldBlock)
}

#[test]
fn an_ack_from_the_resident_picker_ends_the_press() {
    if !fallback_is_safe() {
        return;
    }
    let fixture = Fixture::new(Some(0o700));
    let reader = listen(&fixture.socket(), Some(b"ok\n"));
    let (output, _) = fixture.poke();
    assert_eq!(output.status.code(), Some(0), "{output:?}");
    assert_eq!(reader.join().unwrap().0, format!("{URL}\n"), "the picker must receive exactly the URL and a newline");
    assert_eq!(fixture.opened(), None, "an acked press must not start open");
}

#[test]
fn no_socket_file_starts_open_with_the_previous_arguments() {
    if !fallback_is_safe() {
        return;
    }
    for mode in [Some(0o700), None] {
        let fixture = Fixture::new(mode);
        let (output, _) = fixture.poke();
        assert_eq!(output.status.code(), Some(0), "{output:?}");
        assert_eq!(fixture.opened(), Some(fixture.open_argv()), "directory mode {mode:?}");
    }
}

#[test]
fn a_stale_socket_file_starts_open() {
    if !fallback_is_safe() {
        return;
    }
    let fixture = Fixture::new(Some(0o700));
    drop(UnixListener::bind(fixture.socket()).unwrap());
    assert!(fixture.socket().exists());
    let (output, _) = fixture.poke();
    assert_eq!(output.status.code(), Some(0), "{output:?}");
    assert_eq!(fixture.opened(), Some(fixture.open_argv()));
}

#[test]
fn a_listener_that_never_answers_starts_open_after_500_ms() {
    if !fallback_is_safe() {
        return;
    }
    let fixture = Fixture::new(Some(0o700));
    let reader = listen(&fixture.socket(), None);
    let (output, _) = fixture.poke();
    assert_eq!(output.status.code(), Some(0), "{output:?}");
    assert_eq!(fixture.opened(), Some(fixture.open_argv()));
    let (line, held) = reader.join().unwrap();
    assert_eq!(line, format!("{URL}\n"), "the line was written before the timeout");
    // Measured at the listener: process start-up and the stub's first exec
    // can take seconds on a loaded Mac, the ack timeout must not.
    let held = held.expect("the sender never hung up");
    assert!(held >= Duration::from_millis(450) && held < Duration::from_millis(1500), "held {held:?}");
}

#[test]
fn a_rejected_url_is_not_retried_through_open() {
    if !fallback_is_safe() {
        return;
    }
    let fixture = Fixture::new(Some(0o700));
    let reader = listen(&fixture.socket(), Some(b"no\n"));
    let (output, _) = fixture.poke();
    assert_eq!(output.status.code(), Some(1), "{output:?}");
    reader.join().unwrap();
    assert_eq!(fixture.opened(), None, "the same bundle would reject the URL from open too");
}

#[test]
fn a_path_over_103_bytes_starts_open_without_connecting() {
    if !fallback_is_safe() {
        return;
    }
    let fixture = Fixture::new(None);
    // A home that makes the socket path exactly 104 bytes.
    let fixed = 1 + RUN.len() + 1 + fixture.name().len();
    let base = fixture.root.join("l");
    let padding = 104 - fixed - base.as_os_str().len() - 1;
    let home = base.join("p".repeat(padding));
    fixture.make_run(&home, 0o700);
    let socket = home.join(RUN).join(fixture.name());
    assert_eq!(socket.as_os_str().len(), 104);
    // A sender that truncated the path to fit sun_path would land here.
    let truncated = PathBuf::from(&socket.to_str().unwrap()[..103]);
    let listener = decoy(&truncated);
    let app = fixture.app.to_str().unwrap().to_owned();
    let (output, _) = fixture.poke_with(&home, &[&app, URL]);
    assert_eq!(output.status.code(), Some(0), "{output:?}");
    assert_eq!(fixture.opened(), Some(fixture.open_argv()));
    assert!(untouched(&listener), "no connection may be attempted for an over-long path");
}

#[test]
fn a_directory_open_to_others_or_a_symlink_starts_open() {
    if !fallback_is_safe() {
        return;
    }
    let shared = Fixture::new(Some(0o755));
    let listener = decoy(&shared.socket());
    let (output, _) = shared.poke();
    assert_eq!(output.status.code(), Some(0), "{output:?}");
    assert_eq!(shared.opened(), Some(shared.open_argv()));
    assert!(untouched(&listener), "a 0755 directory must not be used");

    let linked = Fixture::new(None);
    let target = linked.root.join("private");
    std::fs::create_dir_all(&target).unwrap();
    std::fs::set_permissions(&target, std::fs::Permissions::from_mode(0o700)).unwrap();
    let run = linked.home.join(RUN);
    std::fs::create_dir_all(run.parent().unwrap()).unwrap();
    symlink(&target, &run).unwrap();
    let listener = decoy(&target.join(linked.name()));
    let (output, _) = linked.poke();
    assert_eq!(output.status.code(), Some(0), "{output:?}");
    assert_eq!(linked.opened(), Some(linked.open_argv()));
    assert!(untouched(&listener), "a symlinked directory must not be used");
}

#[test]
fn malformed_input_exits_2_before_connecting_or_opening() {
    if !fallback_is_safe() {
        return;
    }
    let fixture = Fixture::new(Some(0o700));
    let listener = decoy(&fixture.socket());
    let app = fixture.app.to_str().unwrap().to_owned();
    let newline = format!("{URL}\n&x=1");
    let carriage = format!("{URL}\r");
    let oversized = format!("{URL}&pad={}", "x".repeat(16 * 1024));
    for args in [
        vec![app.as_str(), newline.as_str()],
        vec![app.as_str(), carriage.as_str()],
        vec![app.as_str(), "https://example.invalid/open"],
        vec![app.as_str(), "interdimux://open?client_id=a"],
        vec![app.as_str(), oversized.as_str()],
        vec!["", URL],
        vec![app.as_str()],
        vec![app.as_str(), URL, "extra"],
        vec![],
    ] {
        let (output, _) = fixture.poke_with(&fixture.home, &args);
        assert_eq!(output.status.code(), Some(2), "{args:?}: {output:?}");
    }
    assert_eq!(fixture.opened(), None, "malformed input must never start open");
    assert!(untouched(&listener), "malformed input must never reach the picker");
}
