//! OS glue: network-namespace switching, /proc counters, child commands, logging.

use std::process::{Command, Stdio};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

/// One log line: `<unix time> <plane> <event> k=v ...` (journald adds its own stamp;
/// the unix time lets the lab line events up with probe timestamps).
pub fn log(plane: &str, msg: &str) {
    let t = SystemTime::now().duration_since(UNIX_EPOCH).unwrap_or_default();
    println!("{}.{:03} {plane} {msg}", t.as_secs(), t.subsec_millis());
}

/// rchar + wchar from /proc/<pid>/io: every byte the process moved through read/write-type
/// syscalls (sockets included). Frozen or wedged => the sum stops moving.
pub fn parse_io(text: &str) -> Option<u64> {
    let mut sum = 0u64;
    let mut seen = 0;
    for line in text.lines() {
        if let Some((k, v)) = line.split_once(':') {
            if k == "rchar" || k == "wchar" {
                sum = sum.checked_add(v.trim().parse().ok()?)?;
                seen += 1;
            }
        }
    }
    (seen == 2).then_some(sum)
}

pub fn proc_io(pid: u32) -> Option<u64> {
    parse_io(&std::fs::read_to_string(format!("/proc/{pid}/io")).ok()?)
}

/// Process state character from `/proc/<pid>/stat` (e.g. 'R', 'S', 'D', 'T', 'Z').
pub fn parse_proc_state(text: &str) -> Option<char> {
    text.rsplit_once(')')?.1.trim_start().chars().next()
}

pub fn proc_state(pid: u32) -> Option<char> {
    parse_proc_state(&std::fs::read_to_string(format!("/proc/{pid}/stat")).ok()?)
}

/// True when the process state indicates it is stopped, uninterruptible, or dead.
pub fn proc_state_wedged(state: Option<char>) -> bool {
    matches!(state, Some('T' | 't' | 'D' | 'Z' | 'X'))
}

/// The unit's mihomo process: the PID in its cgroup whose executable is `comm`. `cgroup.procs`
/// also holds the unit's ExecStartPost children (`gw-policy.sh tun-route`, `sleep`) and is
/// sorted by PID, so its first line is the wrong process once PIDs wrap around. When nothing
/// matches, None: the caller then never signals anything.
pub fn unit_pid(unit: &str, comm: &str) -> Option<u32> {
    let procs = std::fs::read_to_string(format!("/sys/fs/cgroup/system.slice/{unit}.service/cgroup.procs")).ok()?;
    pick_pid(&procs, |pid| std::fs::read_to_string(format!("/proc/{pid}/comm")).ok().map(|c| c.trim().to_string()), comm)
}

/// First PID of `procs` (one per line) whose `comm_of` equals `want`.
pub fn pick_pid(procs: &str, comm_of: impl Fn(u32) -> Option<String>, want: &str) -> Option<u32> {
    procs.lines().filter_map(|l| l.trim().parse::<u32>().ok()).find(|pid| comm_of(*pid).as_deref() == Some(want))
}

#[cfg(unix)]
pub fn sigkill(pid: u32) -> bool {
    extern "C" {
        fn kill(pid: i32, sig: i32) -> i32;
    }
    // SAFETY: plain syscall; pid comes from the unit's cgroup.procs.
    pid > 1 && unsafe { kill(pid as i32, 9) } == 0
}

/// Run a command (argv, no shell) with a deadline; returns (success, elapsed).
pub fn run(argv: &[String], timeout: Duration) -> (bool, Duration) {
    let t0 = Instant::now();
    let Some((prog, args)) = argv.split_first() else { return (false, Duration::ZERO) };
    let mut child = match Command::new(prog).args(args).stdin(Stdio::null()).spawn() {
        Ok(c) => c,
        Err(e) => {
            log("sys", &format!("spawn-failed cmd={prog} err={e}"));
            return (false, t0.elapsed());
        }
    };
    loop {
        match child.try_wait() {
            Ok(Some(st)) => return (st.success(), t0.elapsed()),
            Ok(None) if t0.elapsed() < timeout => std::thread::sleep(Duration::from_millis(2)),
            _ => {
                let _ = child.kill();
                let _ = child.wait();
                log("sys", &format!("timeout cmd={prog} after_ms={}", t0.elapsed().as_millis()));
                return (false, t0.elapsed());
            }
        }
    }
}

/// Probe HTTP status and total time through an HTTP(S) proxy with curl (TLS without a TLS
/// dependency; this plane runs every 5 s, so one fork per endpoint is cheap).
/// Some((status, elapsed_ms)); None = no response. The elapsed time matters as much as the
/// status: a node that answers a generate_204 only after seconds is degraded, and traffic
/// must move off it exactly as off a dead one.
pub fn curl_probe(url: &str, proxy: &str, timeout: Duration) -> Option<(u16, u32)> {
    let out = Command::new("curl")
        .args(["-s", "-o", "/dev/null", "-w", "%{http_code} %{time_total}", "--max-time"])
        .arg(format!("{:.1}", timeout.as_secs_f64()))
        .args(["--proxy", proxy, url])
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .output()
        .ok()?;
    let text = String::from_utf8_lossy(&out.stdout);
    let (code, secs) = text.trim().split_once(' ')?;
    match (code.parse::<u16>(), secs.parse::<f64>()) {
        (Ok(0), _) | (Err(_), _) | (_, Err(_)) => None,
        (Ok(c), Ok(s)) => Some((c, (s * 1000.0) as u32)),
    }
}

/// poll(2) for the listener's sockets and the tailscaled LocalAPI connect: std has no `pollfd`,
/// and this binary has no dependencies.
#[cfg(unix)]
pub mod poll {
    use std::time::Duration;

    #[repr(C)]
    #[derive(Clone, Copy)]
    pub struct PollFd {
        pub fd: i32,
        pub events: i16,
        pub revents: i16,
    }

    pub const POLLIN: i16 = 0x001;
    pub const POLLOUT: i16 = 0x004;
    pub const POLLERR: i16 = 0x008;
    pub const POLLHUP: i16 = 0x010;
    pub const POLLNVAL: i16 = 0x020;

    #[cfg(target_os = "macos")]
    type Nfds = u32;
    #[cfg(not(target_os = "macos"))]
    type Nfds = u64;
    extern "C" {
        fn poll(fds: *mut PollFd, nfds: Nfds, timeout: i32) -> i32;
    }

    /// Wait at most `timeout` for any readiness. Number of ready descriptors, 0 on timeout
    /// (and when a signal interrupted the call), else an error.
    pub fn wait(fds: &mut [PollFd], timeout: Duration) -> std::io::Result<usize> {
        let ms = i32::try_from(timeout.as_millis()).unwrap_or(i32::MAX);
        // SAFETY: `fds` holds `fds.len()` entries for the whole call, as poll(2) expects.
        let n = unsafe { poll(fds.as_mut_ptr(), fds.len() as Nfds, ms) };
        if n >= 0 {
            return Ok(n as usize);
        }
        let e = std::io::Error::last_os_error();
        if e.kind() == std::io::ErrorKind::Interrupted { Ok(0) } else { Err(e) }
    }
}

#[cfg(target_os = "linux")]
pub mod netns {
    //! setns(2) only switches the calling thread, so each plane can sit in its own
    //! namespace while the rest of the process stays in the root namespace.
    use std::fs::File;
    use std::os::fd::AsRawFd;

    const CLONE_NEWNET: i32 = 0x4000_0000;
    extern "C" {
        fn setns(fd: i32, nstype: i32) -> i32;
    }

    pub fn open(name: &str) -> std::io::Result<File> {
        File::open(format!("/run/netns/{name}"))
    }

    /// Identity of the namespace behind `/run/netns/<name>` (its nsfs inode). It changes when the
    /// namespace is deleted and created again, as gw-policy.sh does for a lost canary.
    pub fn id(name: &str) -> std::io::Result<(u64, u64)> {
        use std::os::unix::fs::MetadataExt;
        let m = std::fs::metadata(format!("/run/netns/{name}"))?;
        Ok((m.dev(), m.ino()))
    }

    pub fn current() -> std::io::Result<File> {
        File::open("/proc/thread-self/ns/net")
    }

    pub fn enter(ns: &File) -> std::io::Result<()> {
        // SAFETY: plain syscall on a valid, open namespace fd.
        if unsafe { setns(ns.as_raw_fd(), CLONE_NEWNET) } == 0 {
            Ok(())
        } else {
            Err(std::io::Error::last_os_error())
        }
    }

    /// Run `f` inside `ns`, then return to `home`. Sockets keep the namespace they were created in.
    pub fn within<T>(ns: &File, home: &File, f: impl FnOnce() -> T) -> std::io::Result<T> {
        enter(ns)?;
        let out = f();
        enter(home).expect("cannot return to the home network namespace");
        Ok(out)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_proc_io() {
        let t = "rchar: 1000\nwchar: 24\nsyscr: 5\nsyscw: 3\nread_bytes: 0\nwrite_bytes: 0\ncancelled_write_bytes: 0\n";
        assert_eq!(parse_io(t), Some(1024));
        assert_eq!(parse_io("rchar: 1\n"), None);
        assert_eq!(parse_io("rchar: x\nwchar: 1\n"), None);
    }

    #[test]
    fn parses_proc_stat_state() {
        assert_eq!(parse_proc_state("1234 (mihomo) S 1 1234 1234 0 -1"), Some('S'));
        assert_eq!(parse_proc_state("1234 (weird (name)) T 1 2"), Some('T'));
        assert_eq!(parse_proc_state("1234 (mihomo) D 1 2"), Some('D'));
        assert_eq!(parse_proc_state("malformed"), None);
        assert!(proc_state_wedged(Some('T')));
        assert!(proc_state_wedged(Some('D')));
        assert!(proc_state_wedged(Some('Z')));
        assert!(!proc_state_wedged(Some('S')));
        assert!(!proc_state_wedged(Some('R')));
        assert!(!proc_state_wedged(None));
    }

    #[test]
    fn run_reports_status_and_enforces_timeout() {
        let s = |v: &[&str]| v.iter().map(|x| x.to_string()).collect::<Vec<_>>();
        assert!(run(&s(&["true"]), Duration::from_secs(5)).0);
        assert!(!run(&s(&["false"]), Duration::from_secs(5)).0);
        assert!(!run(&s(&["/nonexistent/cmd"]), Duration::from_secs(5)).0);
        let (ok, took) = run(&s(&["sleep", "5"]), Duration::from_millis(200));
        assert!(!ok);
        assert!(took < Duration::from_secs(2));
    }

    #[test]
    fn unit_pid_is_the_process_named_mihomo_not_the_first_in_the_cgroup() {
        // cgroup.procs after PID wraparound: an ExecStartPost child has the lower PID.
        let procs = "4100\n4102\n998877\n";
        let comms = |pid: u32| match pid {
            4100 => Some("sleep".to_string()),       // ExecStartPost
            4102 => Some("mihomo".to_string()),
            _ => Some("gw-policy.sh".to_string()),
        };
        assert_eq!(pick_pid(procs, comms, "mihomo"), Some(4102));
        // nothing named mihomo (unit stopped mid-restart): no PID, so nothing is ever signalled
        assert_eq!(pick_pid(procs, comms, "clash"), None);
        // a vanished PID (no comm) is skipped, not guessed
        assert_eq!(pick_pid("7\n8\n", |pid| (pid == 8).then(|| "mihomo".to_string()), "mihomo"), Some(8));
        assert_eq!(pick_pid("7\n8\n", |_| None, "mihomo"), None);
        assert_eq!(pick_pid("", |_| Some("mihomo".to_string()), "mihomo"), None);
    }
}
