//! `imux macos-poke <app> <url>`: the Rex action's per-press sender (M-805).
//!
//! The resident native picker listens on a private Unix socket for the same
//! `interdimux-picker://` URL that Launch Services would deliver as an Apple
//! Event. This writes the URL there as one line and waits up to 500 ms for
//! the picker's `ok`. Whenever that fails (no picker, a quit or crashed one,
//! a stale socket, a stopped or hung listener), it becomes
//! `/usr/bin/open -g -a <app> <url>`, the action's previous argv, so the press
//! still opens the picker. A `no` means the picker rejected the URL, which
//! `open` would deliver to the same parser, so it ends there.
//!
//! The socket path is derived exactly as macos/Sources/PickerTrigger.swift
//! derives it: `$HOME/Library/Application Support/interdimux/run/` and
//! `picker-<dev>-<ino>.sock` from `stat` of the bundle. Standard library only.

use std::ffi::OsString;
use std::io::{ErrorKind, Read, Write};
use std::os::unix::fs::MetadataExt;
use std::os::unix::net::UnixStream;
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{Duration, Instant};

const SCHEME: &str = "interdimux-picker://";
/// The picker's limit for both the Apple Event string and the socket line.
const URL_LIMIT: usize = 16 * 1024;
const SOCKET_DIRECTORY: &str = "Library/Application Support/interdimux/run";
/// `sun_path` holds 104 bytes including the NUL.
const PATH_LIMIT: usize = 103;
/// For the write and the ack together.
const ACK_TIMEOUT: Duration = Duration::from_millis(500);

#[derive(Debug, PartialEq, Eq)]
pub(crate) enum Delivery {
    /// The picker queued the trigger.
    Acked,
    /// The picker's parser rejected it; `open` would reach the same parser.
    Refused,
    /// Nothing usable answered: start `open` instead.
    Fallback,
}

/// Exit status: 0 acked, 1 refused or `open` could not start, 2 bad input.
/// On the fallback path this process becomes `open` and does not return.
pub fn run(args: &[String]) -> i32 {
    let [app, url] = args else {
        eprintln!("imux: usage: imux macos-poke <app> <interdimux-picker URL>");
        return 2;
    };
    if !valid(app, url) {
        eprintln!("imux: macos-poke needs a bundle path and an interdimux-picker:// URL of at most 16 KiB on one line");
        return 2;
    }
    let delivery = home()
        .map(|home| deliver(&home, Path::new(app), url, ACK_TIMEOUT))
        .unwrap_or(Delivery::Fallback);
    match delivery {
        Delivery::Acked => 0,
        Delivery::Refused => 1,
        Delivery::Fallback => {
            let error = Command::new(open_binary())
                .args(["-g", "-a"])
                .arg(app)
                .arg(url)
                .exec();
            eprintln!("imux: macos-poke could not start open: {error}");
            1
        }
    }
}

/// The Rex action never sends anything else; this is defensive.
pub(crate) fn valid(app: &str, url: &str) -> bool {
    !app.is_empty()
        && url.starts_with(SCHEME)
        && url.len() <= URL_LIMIT
        && !url.bytes().any(|byte| byte == b'\r' || byte == b'\n')
}

/// `$HOME`, else the password database. A relative or empty result gives no
/// socket, and so the `open` path.
fn home() -> Option<PathBuf> {
    #[allow(deprecated)]
    std::env::home_dir().filter(|home| home.is_absolute())
}

fn open_binary() -> OsString {
    open_binary_with(|name| std::env::var_os(name))
}

/// `INTERDIMUX_POKE_OPEN` replaces `/usr/bin/open` for tests, in debug builds
/// only. A release sender inherits the Rex server's environment, so it must
/// never let that environment choose what it execs: it never even looks the
/// variable up, and the name is not in its binary (macos/build.sh checks).
fn open_binary_with(lookup: impl FnOnce(&str) -> Option<OsString>) -> OsString {
    #[cfg(debug_assertions)]
    if let Some(binary) = lookup("INTERDIMUX_POKE_OPEN").filter(|binary| !binary.is_empty()) {
        return binary;
    }
    #[cfg(not(debug_assertions))]
    let _ = lookup;
    OsString::from("/usr/bin/open")
}

/// `dev` as u32 lowercase hex (Darwin's dev_t is i32), `ino` as u64.
pub(crate) fn socket_name(dev: u64, ino: u64) -> String {
    format!("picker-{:x}-{:x}.sock", dev as u32, ino)
}

/// The bundle's socket, or None when the directory is not a real, private
/// directory of this user, the bundle cannot be read, or the path would not
/// fit in `sun_path`. `metadata` follows symlinks, like the picker's `stat`.
pub(crate) fn socket_path(home: &Path, app: &Path) -> Option<PathBuf> {
    let directory = home.join(SOCKET_DIRECTORY);
    if !private_directory(&directory) {
        return None;
    }
    let bundle = std::fs::metadata(app).ok()?;
    let path = directory.join(socket_name(bundle.dev(), bundle.ino()));
    (path.as_os_str().len() <= PATH_LIMIT).then_some(path)
}

fn private_directory(path: &Path) -> bool {
    extern "C" {
        fn getuid() -> u32;
    }
    std::fs::symlink_metadata(path).is_ok_and(|metadata| {
        metadata.file_type().is_dir() && metadata.uid() == unsafe { getuid() } && metadata.mode() & 0o077 == 0
    })
}

/// Writes `url\n` to the picker's socket and reads its one-line answer, all
/// within `timeout`. Rust ignores SIGPIPE, so a dead peer is an error here.
pub(crate) fn deliver(home: &Path, app: &Path, url: &str, timeout: Duration) -> Delivery {
    let Some(path) = socket_path(home, app) else {
        return Delivery::Fallback;
    };
    let deadline = Instant::now() + timeout;
    let Ok(mut stream) = UnixStream::connect(path) else {
        return Delivery::Fallback;
    };
    let mut line = Vec::with_capacity(url.len() + 1);
    line.extend_from_slice(url.as_bytes());
    line.push(b'\n');
    let mut written = 0;
    while written < line.len() {
        let Some(left) = remaining(deadline) else {
            return Delivery::Fallback;
        };
        if stream.set_write_timeout(Some(left)).is_err() {
            return Delivery::Fallback;
        }
        match stream.write(&line[written..]) {
            Ok(0) => return Delivery::Fallback,
            Ok(count) => written += count,
            Err(error) if error.kind() == ErrorKind::Interrupted => {}
            Err(_) => return Delivery::Fallback,
        }
    }
    read_reply(stream, deadline)
}

fn read_reply(mut stream: UnixStream, deadline: Instant) -> Delivery {
    let mut reply = Vec::new();
    let mut buffer = [0u8; 16];
    loop {
        let Some(left) = remaining(deadline) else {
            return Delivery::Fallback;
        };
        // Darwin rejects SO_RCVTIMEO with EINVAL once the picker closes,
        // even with its complete reply queued. Drain that reply without
        // risking an unbounded read if the timeout failed for another reason.
        if stream.set_read_timeout(Some(left)).is_err() && stream.set_nonblocking(true).is_err() {
            return Delivery::Fallback;
        }
        match stream.read(&mut buffer) {
            Ok(0) => return Delivery::Fallback,
            Ok(count) => {
                reply.extend_from_slice(&buffer[..count]);
                if let Some(end) = reply.iter().position(|&byte| byte == b'\n') {
                    return match &reply[..end] {
                        b"ok" => Delivery::Acked,
                        b"no" => Delivery::Refused,
                        _ => Delivery::Fallback,
                    };
                }
                if reply.len() > 64 {
                    return Delivery::Fallback;
                }
            }
            Err(error) if error.kind() == ErrorKind::Interrupted => {}
            Err(_) => return Delivery::Fallback,
        }
    }
}

fn remaining(deadline: Instant) -> Option<Duration> {
    deadline
        .checked_duration_since(Instant::now())
        .filter(|left| !left.is_zero())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::BufRead;
    use std::os::unix::fs::{symlink, PermissionsExt};
    use std::os::unix::net::UnixListener;
    use std::sync::atomic::{AtomicU64, Ordering};

    static NEXT: AtomicU64 = AtomicU64::new(1);

    /// A short home under /tmp: $TMPDIR paths are too long for sun_path.
    struct Home(PathBuf);

    impl Home {
        fn new(mode: Option<u32>) -> Self {
            let home = PathBuf::from(format!(
                "/tmp/imux-poke-u{}-{}",
                std::process::id(),
                NEXT.fetch_add(1, Ordering::Relaxed)
            ));
            std::fs::create_dir_all(home.join("Bundle.app")).unwrap();
            if let Some(mode) = mode {
                let run = home.join(SOCKET_DIRECTORY);
                std::fs::create_dir_all(&run).unwrap();
                std::fs::set_permissions(&run, std::fs::Permissions::from_mode(mode)).unwrap();
            }
            Self(home)
        }

        fn app(&self) -> PathBuf {
            self.0.join("Bundle.app")
        }

        fn socket(&self) -> PathBuf {
            let bundle = std::fs::metadata(self.app()).unwrap();
            self.0.join(SOCKET_DIRECTORY).join(socket_name(bundle.dev(), bundle.ino()))
        }
    }

    impl Drop for Home {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    /// A listener that answers one connection with `answer`, after reading
    /// its line, and returns that line.
    fn answer(path: &Path, answer: Option<&'static [u8]>) -> std::thread::JoinHandle<String> {
        let listener = UnixListener::bind(path).unwrap();
        std::thread::spawn(move || {
            let (stream, _) = listener.accept().unwrap();
            let mut reader = std::io::BufReader::new(stream);
            let mut line = String::new();
            reader.read_line(&mut line).unwrap();
            match answer {
                Some(answer) => reader.get_mut().write_all(answer).unwrap(),
                None => std::thread::sleep(Duration::from_millis(400)),
            }
            line
        })
    }

    const URL: &str = "interdimux-picker://open?client_id=app&press=1-1";

    #[test]
    fn input_is_one_picker_url_line_for_a_bundle() {
        assert!(valid("/Applications/Interdimux Picker.app", URL));
        let at_limit = format!("{URL}&pad={}", "x".repeat(URL_LIMIT - URL.len() - 5));
        assert_eq!(at_limit.len(), URL_LIMIT);
        assert!(valid("/a", &at_limit));
        assert!(!valid("/a", &format!("{at_limit}x")), "over 16 KiB");
        assert!(!valid("", URL), "no bundle");
        for url in ["https://example.invalid/", "interdimux-picker:open", "", &format!("{URL}\n"), &format!("{URL}\r")] {
            assert!(!valid("/a", url), "accepted {url:?}");
        }
    }

    /// Runs in both profiles; CI's `cargo test --release` is the release half.
    #[test]
    fn only_a_debug_sender_lets_the_environment_choose_open() {
        let mut asked = Vec::new();
        let chosen = open_binary_with(|name| {
            asked.push(name.to_owned());
            Some(OsString::from("/tmp/imux-poke-stub"))
        });
        if cfg!(debug_assertions) {
            assert_eq!(chosen, "/tmp/imux-poke-stub");
            assert_eq!(asked, ["INTERDIMUX_POKE_OPEN"]);
        } else {
            assert_eq!(chosen, "/usr/bin/open", "a release sender honoured the override");
            assert!(asked.is_empty(), "a release sender looked the override up: {asked:?}");
        }
        assert_eq!(open_binary_with(|_| Some(OsString::new())), "/usr/bin/open", "an empty override");
        assert_eq!(open_binary_with(|_| None), "/usr/bin/open");
    }

    #[test]
    fn socket_names_use_the_bit_pattern_of_darwins_signed_dev() {
        assert_eq!(socket_name(0x100_0004, 0x1a2b_3c4d), "picker-1000004-1a2b3c4d.sock");
        assert_eq!(socket_name((-2i32) as u64, u64::MAX), "picker-fffffffe-ffffffffffffffff.sock");
    }

    #[test]
    fn the_socket_path_needs_a_private_real_directory_and_fits_sun_path() {
        let home = Home::new(Some(0o700));
        assert_eq!(socket_path(&home.0, &home.app()), Some(home.socket()));
        let linked = home.0.join("Linked.app");
        symlink(home.app(), &linked).unwrap();
        assert_eq!(socket_path(&home.0, &linked), Some(home.socket()), "a symlinked bundle names the same socket");
        assert_eq!(socket_path(&home.0, &home.0.join("Missing.app")), None);

        assert_eq!(socket_path(&Home::new(None).0, &home.app()), None, "no directory");
        let open = Home::new(Some(0o755));
        assert_eq!(socket_path(&open.0, &open.app()), None, "a directory open to others");
        let redirected = Home::new(None);
        let target = redirected.0.join("elsewhere");
        std::fs::create_dir_all(&target).unwrap();
        std::fs::set_permissions(&target, std::fs::Permissions::from_mode(0o700)).unwrap();
        let run = redirected.0.join(SOCKET_DIRECTORY);
        std::fs::create_dir_all(run.parent().unwrap()).unwrap();
        symlink(&target, &run).unwrap();
        assert_eq!(socket_path(&redirected.0, &redirected.app()), None, "a symlinked directory");

        // Exactly 103 bytes fits; 104 does not.
        let fixed = home.socket().as_os_str().len() - home.0.as_os_str().len();
        for (extra, fits) in [(0, true), (1, false)] {
            let padding = PATH_LIMIT - fixed - home.0.as_os_str().len() - 1 + extra;
            let long = home.0.join("p".repeat(padding));
            let run = long.join(SOCKET_DIRECTORY);
            std::fs::create_dir_all(&run).unwrap();
            std::fs::set_permissions(&run, std::fs::Permissions::from_mode(0o700)).unwrap();
            let path = socket_path(&long, &home.app());
            assert_eq!(path.is_some(), fits, "{} bytes", fixed + long.as_os_str().len());
            if let Some(path) = path {
                assert_eq!(path.as_os_str().len(), PATH_LIMIT);
            }
        }
    }

    #[test]
    fn a_reply_queued_before_the_picker_disconnects_still_counts() {
        for (reply, expected) in [(b"ok\n", Delivery::Acked), (b"no\n", Delivery::Refused)] {
            let (sender, mut picker) = UnixStream::pair().unwrap();
            picker.write_all(reply).unwrap();
            drop(picker);
            assert_eq!(read_reply(sender, Instant::now() + ACK_TIMEOUT), expected);
        }
    }

    #[test]
    fn delivery_follows_the_pickers_answer() {
        let home = Home::new(Some(0o700));
        let reader = answer(&home.socket(), Some(b"ok\n"));
        assert_eq!(deliver(&home.0, &home.app(), URL, ACK_TIMEOUT), Delivery::Acked);
        assert_eq!(reader.join().unwrap(), format!("{URL}\n"), "exactly the URL and a newline");
        std::fs::remove_file(home.socket()).unwrap();

        let reader = answer(&home.socket(), Some(b"no\n"));
        assert_eq!(deliver(&home.0, &home.app(), URL, ACK_TIMEOUT), Delivery::Refused);
        reader.join().unwrap();
        std::fs::remove_file(home.socket()).unwrap();

        for garbage in [&b"maybe\n"[..], b"ok", b""] {
            let reader = answer(&home.socket(), Some(garbage));
            assert_eq!(deliver(&home.0, &home.app(), URL, ACK_TIMEOUT), Delivery::Fallback, "{garbage:?}");
            reader.join().unwrap();
            std::fs::remove_file(home.socket()).unwrap();
        }
    }

    #[test]
    fn anything_but_an_answer_falls_back_to_open() {
        let home = Home::new(Some(0o700));
        assert_eq!(deliver(&home.0, &home.app(), URL, ACK_TIMEOUT), Delivery::Fallback, "no socket file");
        drop(UnixListener::bind(home.socket()).unwrap());
        assert!(home.socket().exists());
        assert_eq!(deliver(&home.0, &home.app(), URL, ACK_TIMEOUT), Delivery::Fallback, "a stale socket");
        std::fs::remove_file(home.socket()).unwrap();

        let reader = answer(&home.socket(), None);
        let started = Instant::now();
        assert_eq!(deliver(&home.0, &home.app(), URL, Duration::from_millis(150)), Delivery::Fallback);
        let waited = started.elapsed();
        assert!(waited >= Duration::from_millis(140) && waited < Duration::from_millis(390), "{waited:?}");
        assert_eq!(reader.join().unwrap(), format!("{URL}\n"));
    }
}
