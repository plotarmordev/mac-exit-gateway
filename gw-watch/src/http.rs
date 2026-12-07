//! Minimal HTTP/1.0 client (Connection: close, no chunking) for two local APIs:
//! mihomo's controller on 127.0.0.1:9090 and tailscaled's LocalAPI unix socket.

use std::io::{Read, Write};
use std::net::{SocketAddr, TcpStream};
use std::time::Duration;

pub struct Response {
    pub status: u16,
    pub body: String,
}

/// Send one request over an already-connected stream and read the full reply.
pub fn exchange<S: Read + Write>(mut s: S, method: &str, path: &str, host: &str, headers: &[(&str, &str)], body: &str) -> std::io::Result<Response> {
    let mut req = format!("{method} {path} HTTP/1.0\r\nHost: {host}\r\nConnection: close\r\n");
    for (k, v) in headers {
        req.push_str(&format!("{k}: {v}\r\n"));
    }
    if !body.is_empty() || method == "PUT" || method == "POST" {
        req.push_str(&format!("Content-Type: application/json\r\nContent-Length: {}\r\n", body.len()));
    }
    req.push_str("\r\n");
    req.push_str(body);
    s.write_all(req.as_bytes())?;
    let mut buf = Vec::with_capacity(4096);
    // Bound memory: the replies we need are tiny; tailscaled status without peers is a few KB.
    s.take(1 << 20).read_to_end(&mut buf)?;
    parse(&buf).ok_or_else(|| std::io::Error::new(std::io::ErrorKind::InvalidData, "bad HTTP response"))
}

pub fn parse(raw: &[u8]) -> Option<Response> {
    let text = String::from_utf8_lossy(raw);
    let (head, body) = text.split_once("\r\n\r\n").unwrap_or((&text, ""));
    let status = head.lines().next()?.split_whitespace().nth(1)?.parse().ok()?;
    Some(Response { status, body: body.to_string() })
}

pub fn tcp(addr: SocketAddr, timeout: Duration, method: &str, path: &str, headers: &[(&str, &str)], body: &str) -> std::io::Result<Response> {
    let s = TcpStream::connect_timeout(&addr, timeout)?;
    s.set_read_timeout(Some(timeout))?;
    s.set_write_timeout(Some(timeout))?;
    exchange(s, method, path, &addr.to_string(), headers, body)
}

#[cfg(unix)]
pub fn unix(sock: &str, timeout: Duration, path: &str) -> std::io::Result<Response> {
    let s = nb::unix_connect(sock, timeout)?;
    s.set_read_timeout(Some(timeout))?;
    s.set_write_timeout(Some(timeout))?;
    exchange(s, "GET", path, "local-tailscaled.sock", &[("Sec-Tailscale", "localapi")], "")
}

/// connect(2) on a Unix socket with a deadline. std's `UnixStream::connect` blocks in the
/// kernel for as long as it takes: when a frozen tailscaled stops accepting and its backlog
/// fills, that is forever on Linux, and the tailscaled plane would never reach its
/// rebind/restart. So: non-blocking socket; a connect that was not queued is tried again,
/// one in flight is waited for with poll(POLLOUT), and neither past the deadline.
#[cfg(unix)]
pub mod nb {
    use crate::sys::poll::{self, PollFd, POLLOUT};
    use std::io;
    use std::os::fd::{AsRawFd, FromRawFd, IntoRawFd, OwnedFd};
    use std::os::unix::net::UnixStream;
    use std::time::{Duration, Instant};

    // AF_UNIX, SOCK_STREAM, F_SETFL, F_SETFD, FD_CLOEXEC mean the same on Linux and macOS.
    const AF_UNIX: i32 = 1;
    const SOCK_STREAM: i32 = 1;
    const F_SETFL: i32 = 4;
    const F_SETFD: i32 = 2;
    const FD_CLOEXEC: i32 = 1;
    #[cfg(target_os = "macos")]
    const O_NONBLOCK: i32 = 0x0004;
    #[cfg(not(target_os = "macos"))]
    const O_NONBLOCK: i32 = 0o4000;
    #[cfg(target_os = "macos")]
    const SOL_SOCKET: i32 = 0xffff;
    #[cfg(not(target_os = "macos"))]
    const SOL_SOCKET: i32 = 1;
    #[cfg(target_os = "macos")]
    const SO_ERROR: i32 = 0x1007;
    #[cfg(not(target_os = "macos"))]
    const SO_ERROR: i32 = 4;
    /// errno EAGAIN (= EWOULDBLOCK): the listener's backlog is full, the connect was not
    /// queued at all. Linux answers this at once on a non-blocking socket.
    #[cfg(target_os = "macos")]
    const BACKLOG_FULL: i32 = 35;
    #[cfg(not(target_os = "macos"))]
    const BACKLOG_FULL: i32 = 11;
    /// errno EINPROGRESS: the connect is in flight, the socket reports the result later.
    #[cfg(target_os = "macos")]
    const IN_PROGRESS: i32 = 36;
    #[cfg(not(target_os = "macos"))]
    const IN_PROGRESS: i32 = 115;
    /// How soon a connect that bounced off a full backlog is tried again.
    const RETRY: Duration = Duration::from_millis(2);
    #[cfg(target_os = "macos")]
    const PATH_CAP: usize = 104;
    #[cfg(not(target_os = "macos"))]
    const PATH_CAP: usize = 108;

    /// `struct sockaddr_un`: Darwin leads with `sun_len` and an 8-bit family, Linux has a
    /// 16-bit family and no length byte.
    #[cfg(target_os = "macos")]
    #[repr(C)]
    struct SockAddrUn {
        len: u8,
        family: u8,
        path: [u8; PATH_CAP],
    }
    #[cfg(not(target_os = "macos"))]
    #[repr(C)]
    struct SockAddrUn {
        family: u16,
        path: [u8; PATH_CAP],
    }

    impl SockAddrUn {
        /// All zero: the buffer getpeername(2) fills.
        #[cfg(target_os = "macos")]
        const EMPTY: Self = Self { len: 0, family: 0, path: [0; PATH_CAP] };
        #[cfg(not(target_os = "macos"))]
        const EMPTY: Self = Self { family: 0, path: [0; PATH_CAP] };

        /// The address and the length to hand to connect(2).
        fn new(path: &[u8]) -> io::Result<(Self, u32)> {
            if path.is_empty() || path.len() >= PATH_CAP {
                return Err(io::Error::new(io::ErrorKind::InvalidInput, "unix socket path too long"));
            }
            #[cfg(target_os = "macos")]
            let mut a = Self { len: (2 + path.len() + 1) as u8, family: AF_UNIX as u8, path: [0u8; PATH_CAP] };
            #[cfg(not(target_os = "macos"))]
            let mut a = Self { family: AF_UNIX as u16, path: [0u8; PATH_CAP] };
            a.path[..path.len()].copy_from_slice(path);
            // everything up to sun_path, the path, and its NUL terminator
            Ok((a, (std::mem::size_of::<Self>() - PATH_CAP + path.len() + 1) as u32))
        }
    }

    extern "C" {
        fn socket(domain: i32, ty: i32, protocol: i32) -> i32;
        fn connect(fd: i32, addr: *const SockAddrUn, len: u32) -> i32;
        fn getpeername(fd: i32, addr: *mut SockAddrUn, len: *mut u32) -> i32;
        fn getsockopt(fd: i32, level: i32, name: i32, value: *mut i32, len: *mut u32) -> i32;
        fn fcntl(fd: i32, cmd: i32, ...) -> i32;
        #[cfg(test)]
        fn bind(fd: i32, addr: *const SockAddrUn, len: u32) -> i32;
        #[cfg(test)]
        fn listen(fd: i32, backlog: i32) -> i32;
    }

    /// Time left before the deadline, or the timeout error once it has passed.
    fn time_left(t0: Instant, timeout: Duration) -> io::Result<Duration> {
        match timeout.saturating_sub(t0.elapsed()) {
            Duration::ZERO => Err(io::Error::new(io::ErrorKind::TimedOut, "unix connect timed out")),
            left => Ok(left),
        }
    }

    /// True once the socket is connected: getpeername(2) succeeds only then. Writability is
    /// no proof (a Unix socket that never left the idle state reports itself writable on
    /// Linux), so this is what ends the loop.
    fn connected(fd: i32) -> bool {
        let mut peer = SockAddrUn::EMPTY;
        let mut len = std::mem::size_of::<SockAddrUn>() as u32;
        // SAFETY: `peer` is a sockaddr_un of `len` bytes; `fd` is a valid descriptor.
        unsafe { getpeername(fd, &mut peer, &mut len) == 0 }
    }

    /// The socket's pending error (SO_ERROR), if any.
    fn pending_error(fd: i32) -> io::Result<Option<io::Error>> {
        let mut err: i32 = 0;
        let mut len = std::mem::size_of::<i32>() as u32;
        // SAFETY: writes at most one int into `err`.
        if unsafe { getsockopt(fd, SOL_SOCKET, SO_ERROR, &mut err, &mut len) } < 0 {
            return Err(io::Error::last_os_error());
        }
        Ok((err != 0).then(|| io::Error::from_raw_os_error(err)))
    }

    /// Test support: a listening socket with a small backlog that is never accepted from.
    #[cfg(test)]
    pub fn frozen_listener(path: &str, backlog: i32) -> io::Result<OwnedFd> {
        let (addr, addr_len) = SockAddrUn::new(path.as_bytes())?;
        // SAFETY: socket(2) with fixed arguments.
        let raw = unsafe { socket(AF_UNIX, SOCK_STREAM, 0) };
        if raw < 0 {
            return Err(io::Error::last_os_error());
        }
        // SAFETY: `raw` is a fresh socket descriptor.
        let fd = unsafe { OwnedFd::from_raw_fd(raw) };
        // SAFETY: `addr` is a complete sockaddr_un of `addr_len` bytes; `fd` is valid.
        let failed = unsafe { bind(fd.as_raw_fd(), &addr, addr_len) } != 0
            || unsafe { listen(fd.as_raw_fd(), backlog) } != 0;
        if failed {
            return Err(io::Error::last_os_error());
        }
        Ok(fd)
    }

    pub fn unix_connect(path: &str, timeout: Duration) -> io::Result<UnixStream> {
        let (addr, addr_len) = SockAddrUn::new(path.as_bytes())?;
        // SAFETY: socket(2) with fixed arguments. From here on the descriptor is owned and
        // closed on every exit path.
        let raw = unsafe { socket(AF_UNIX, SOCK_STREAM, 0) };
        if raw < 0 {
            return Err(io::Error::last_os_error());
        }
        // SAFETY: `raw` is a fresh socket descriptor.
        let fd = unsafe { OwnedFd::from_raw_fd(raw) };
        for (cmd, arg) in [(F_SETFL, O_NONBLOCK), (F_SETFD, FD_CLOEXEC)] {
            // SAFETY: fcntl(2) on a valid descriptor with its documented int argument.
            if unsafe { fcntl(fd.as_raw_fd(), cmd, arg) } < 0 {
                return Err(io::Error::last_os_error());
            }
        }
        let t0 = Instant::now();
        loop {
            let left = time_left(t0, timeout)?;
            // SAFETY: `addr` is a complete sockaddr_un of `addr_len` bytes; `fd` is valid.
            if unsafe { connect(fd.as_raw_fd(), &addr, addr_len) } == 0 {
                break;
            }
            let e = io::Error::last_os_error();
            // A retry after a connect that already went through answers EISCONN: done.
            if connected(fd.as_raw_fd()) {
                break;
            }
            match e.raw_os_error() {
                Some(IN_PROGRESS) => {
                    // In flight: wait for the socket to report, then look again.
                    let mut pfd = PollFd { fd: fd.as_raw_fd(), events: POLLOUT, revents: 0 };
                    while pfd.revents == 0 {
                        poll::wait(std::slice::from_mut(&mut pfd), time_left(t0, timeout)?)?;
                    }
                    if let Some(e) = pending_error(fd.as_raw_fd())? {
                        return Err(e);
                    }
                }
                // EAGAIN: the backlog is full and nothing was queued. EINTR: nothing was
                // done. Both are simply tried again, RETRY apart at most.
                Some(BACKLOG_FULL) => {
                    poll::wait(&mut [], left.min(RETRY))?;
                }
                _ if e.kind() == io::ErrorKind::Interrupted => {
                    poll::wait(&mut [], left.min(RETRY))?;
                }
                _ => return Err(e),
            }
        }
        // Blocking again: the exchange above is bounded by its read/write timeouts.
        // SAFETY: as the fcntl calls above.
        if unsafe { fcntl(fd.as_raw_fd(), F_SETFL, 0) } < 0 {
            return Err(io::Error::last_os_error());
        }
        // SAFETY: the descriptor is valid and connected; the stream owns it from here.
        Ok(unsafe { UnixStream::from_raw_fd(fd.into_raw_fd()) })
    }
}

/// Value of a top-level string field in a flat JSON object, e.g. `"now":"main"`.
/// Enough for the two fields we read; avoids a JSON dependency.
pub fn json_str<'a>(body: &'a str, key: &str) -> Option<&'a str> {
    let pat = format!("\"{key}\"");
    let mut rest = &body[body.find(&pat)? + pat.len()..];
    rest = rest.trim_start().strip_prefix(':')?.trim_start().strip_prefix('"')?;
    let end = rest.find('"')?;
    Some(&rest[..end])
}

/// Percent-encode a URL for a query-string value.
pub fn urlencode(s: &str) -> String {
    let mut o = String::with_capacity(s.len() * 3);
    for b in s.bytes() {
        match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => o.push(b as char),
            _ => o.push_str(&format!("%{b:02X}")),
        }
    }
    o
}

/// Escape a string for a JSON string literal (node names).
pub fn json_escape(s: &str) -> String {
    s.replace('\\', "\\\\").replace('"', "\\\"")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_status_and_body() {
        let r = parse(b"HTTP/1.1 451 Unavailable For Legal Reasons\r\nX: y\r\n\r\n{\"a\":1}").unwrap();
        assert_eq!(r.status, 451);
        assert_eq!(r.body, "{\"a\":1}");
        assert!(parse(b"garbage").is_none());
        assert_eq!(parse(b"HTTP/1.0 204 No Content\r\n\r\n").unwrap().status, 204);
    }

    #[test]
    fn reads_flat_json_fields() {
        let b = r#"{"BackendState": "Running","Self":{"x":1}}"#;
        assert_eq!(json_str(b, "BackendState"), Some("Running"));
        let g = r#"{"all":["main","b1"],"name":"EXIT","now":"b1","type":"Selector"}"#;
        assert_eq!(json_str(g, "now"), Some("b1"));
        assert_eq!(json_str(g, "missing"), None);
    }

    #[test]
    fn encodes_query_values() {
        assert_eq!(urlencode("http://a.b/c?d=1"), "http%3A%2F%2Fa.b%2Fc%3Fd%3D1");
        assert_eq!(json_escape(r#"a"b\c"#), r#"a\"b\\c"#);
    }

    #[cfg(unix)]
    fn test_dir(name: &str) -> std::path::PathBuf {
        let dir = std::env::temp_dir().join(format!("gw-watch-test-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[cfg(unix)]
    #[test]
    fn localapi_over_unix_socket() {
        use std::os::unix::net::UnixListener;
        let dir = test_dir("localapi");
        let sock = dir.join("ts.sock");
        let l = UnixListener::bind(&sock).unwrap();
        let h = std::thread::spawn(move || {
            let (mut c, _) = l.accept().unwrap();
            let mut req = [0u8; 512];
            let n = c.read(&mut req).unwrap();
            let req = String::from_utf8_lossy(&req[..n]).to_string();
            c.write_all(b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n{\"BackendState\":\"Running\"}").unwrap();
            req
        });
        let r = unix(sock.to_str().unwrap(), Duration::from_secs(2), "/localapi/v0/status?peers=false").unwrap();
        let req = h.join().unwrap();
        assert!(req.starts_with("GET /localapi/v0/status?peers=false HTTP/1.0\r\n"));
        assert!(req.contains("Host: local-tailscaled.sock\r\n"));
        assert_eq!(r.status, 200);
        assert_eq!(json_str(&r.body, "BackendState"), Some("Running"));
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn unix_connect_is_bounded_when_nobody_accepts() {
        // A listener with a tiny backlog that is never accepted from = a frozen tailscaled
        // that stopped accepting. Every connect must return by its deadline instead of
        // blocking the tailscaled plane, and one that was not queued is never reported as up.
        use std::time::Instant;
        let dir = test_dir("backlog");
        let sock = dir.join("full.sock");
        let _l = nb::frozen_listener(sock.to_str().unwrap(), 4).unwrap();
        let path = sock.to_str().unwrap().to_string();
        let mut held = Vec::new();
        let mut refused = 0;
        let mut first_refused = None;
        for _ in 0..140 {
            let t = Instant::now();
            match nb::unix_connect(&path, Duration::from_millis(10)) {
                Ok(s) => {
                    assert!(first_refused.is_none(), "a connect was queued although the backlog was full");
                    held.push(s); // still fits the backlog
                }
                Err(e) => {
                    assert!(
                        matches!(e.kind(), std::io::ErrorKind::TimedOut | std::io::ErrorKind::WouldBlock | std::io::ErrorKind::ConnectionRefused),
                        "{e}"
                    );
                    assert!(t.elapsed() < Duration::from_secs(2), "connect ran past its deadline");
                    refused += 1;
                    first_refused.get_or_insert(held.len());
                }
            }
        }
        assert!(refused >= 100, "only {refused} of 140 connects were refused on a full backlog");
        assert!(!held.is_empty());
        // Linux queues backlog + 1 connects and answers EAGAIN to every further one at once.
        #[cfg(target_os = "linux")]
        assert_eq!(first_refused, Some(5));
        // With the backlog full a longer deadline is honoured: the connect is retried until
        // it and ends as a timeout (Linux) or a refusal at once (macOS), never as "up".
        let t = Instant::now();
        let r = nb::unix_connect(&path, Duration::from_millis(300));
        let took = t.elapsed();
        assert!(r.is_err(), "the backlog is full, the connect must not be reported as up");
        assert!(took < Duration::from_secs(2), "{took:?}");
        #[cfg(target_os = "linux")]
        {
            assert_eq!(r.unwrap_err().kind(), std::io::ErrorKind::TimedOut);
            assert!(took >= Duration::from_millis(250), "{took:?}");
        }
        drop(held);
        std::fs::remove_dir_all(&dir).unwrap();
    }

    #[cfg(unix)]
    #[test]
    fn refuses_unusable_socket_paths() {
        let long = "x".repeat(200);
        let e = nb::unix_connect(&long, Duration::from_millis(10)).unwrap_err();
        assert_eq!(e.kind(), std::io::ErrorKind::InvalidInput);
        let e = nb::unix_connect("", Duration::from_millis(10)).unwrap_err();
        assert_eq!(e.kind(), std::io::ErrorKind::InvalidInput);
        let e = nb::unix_connect("/nonexistent/dir/ts.sock", Duration::from_millis(10)).unwrap_err();
        assert_eq!(e.kind(), std::io::ErrorKind::NotFound);
    }
}
