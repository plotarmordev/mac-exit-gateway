//! The canary target's listener: TCP and UDP in one non-blocking poll(2) loop. Built on every
//! Unix (main.rs runs it inside the target netns on Linux) so its behaviour is unit-tested off
//! Linux too. Two clients reach it, and only these two (nftables drops it from the tailnet,
//! mihomo rejects every other source):
//!   - gw-watch itself: a `gw-watch <nonce>\n` line over TCP (the TPROXY path) or a UDP
//!     datagram with the same prefix (the TUN path), echoed verbatim;
//!   - the Mac host's canary (`mac-gw-canary.sh`): a plain HTTP proxy request through
//!     mihomo's `:7890`, answered `204`.

use crate::canary;
use crate::sys::poll::{self, PollFd, POLLERR, POLLHUP, POLLIN, POLLNVAL};
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream, UdpSocket};
use std::os::fd::AsRawFd;
use std::time::{Duration, Instant};

/// A connection lives at most this long, silent or not: a peer that never sends (or floods)
/// costs one table slot for a moment, never the loop's time. v2 served one connection at a
/// time and sat 300 ms in `read` on each silent one: four of them starved gw-watch's own
/// probe and got a healthy mihomo SIGKILLed.
pub const IDLE: Duration = Duration::from_millis(300);
/// Connections kept at once. When the table is full, the oldest connection makes room for
/// the new one: a flood can only ever evict itself, gw-watch's fresh probe always gets a slot.
pub const MAX_CONNS: usize = 256;

#[derive(PartialEq, Eq)]
/// What a connection is, decided from its first bytes and kept for its whole life (a nonce
/// that arrives in two pieces is still a nonce on the second one).
enum Stream {
    /// Nothing read yet.
    New,
    /// A nonce stream: every further chunk goes straight back until the newline.
    Echo,
    /// The reply went out (or the request was ignored): nothing more is read.
    Done,
}

struct Conn {
    s: TcpStream,
    since: Instant,
    stream: Stream,
    prefix: Vec<u8>,
}

/// One poll(2) loop for the TCP and the UDP canary socket; nothing in it ever blocks. The
/// sockets must be non-blocking and share one port number (`canary-target`). Returns when
/// `current` says so, at the latest one idle period later: the target namespace can be deleted
/// and created again (gw-policy.sh rebuilds a lost canary), and the caller then re-enters it.
pub fn serve(tcp: TcpListener, udp: UdpSocket, current: impl Fn() -> bool) {
    let mut conns: Vec<Conn> = Vec::with_capacity(MAX_CONNS);
    let mut fds: Vec<PollFd> = Vec::with_capacity(MAX_CONNS + 2);
    let mut buf = [0u8; 1024];
    loop {
        if !current() {
            return; // the sockets are dropped with the namespace they belong to
        }
        let n_old = conns.len();
        // Slots of this round whose connection was evicted while accepting: such a slot now
        // holds a newer connection whose poll entry sits elsewhere, so it waits one round.
        let mut skip: Vec<usize> = Vec::new();
        fds.clear();
        fds.push(PollFd { fd: tcp.as_raw_fd(), events: POLLIN, revents: 0 });
        fds.push(PollFd { fd: udp.as_raw_fd(), events: POLLIN, revents: 0 });
        for c in &conns {
            fds.push(PollFd { fd: c.s.as_raw_fd(), events: POLLIN, revents: 0 });
        }
        // wake for the oldest connection's expiry
        let timeout = conns.iter().map(|c| c.since).min().map_or(IDLE, |oldest| oldest.saturating_duration_since(Instant::now()).min(IDLE));
        if let Err(e) = poll::wait(&mut fds, timeout) {
            crate::sys::log("mihomo", &format!("listener-poll err={e}"));
            std::thread::sleep(Duration::from_millis(20));
            continue;
        }
        if fds[0].revents & POLLIN != 0 {
            while let Ok((s, _)) = tcp.accept() {
                let _ = s.set_nonblocking(true);
                if conns.len() >= MAX_CONNS {
                    // Full: evict the oldest connection (closing it). A fresh probe is never
                    // the oldest, a flooder only ever displaces its own earlier connections.
                    if let Some(oldest) = conns.iter().enumerate().min_by_key(|(_, c)| c.since).map(|(i, _)| i) {
                        conns.swap_remove(oldest);
                        if oldest < n_old {
                            skip.push(oldest);
                        }
                    }
                }
                conns.push(Conn { s, since: Instant::now(), stream: Stream::New, prefix: Vec::new() });
            }
        }
        if fds[1].revents & POLLIN != 0 {
            while let Ok((n, peer)) = udp.recv_from(&mut buf) {
                if canary::udp_echo(&buf[..n]) {
                    let _ = udp.send_to(&buf[..n], peer);
                }
            }
        }
        // The connections that were in this poll round. The ones accepted just now sit after
        // them and take part in the next round. Nothing is removed while the loop runs, so the
        // poll entries and the table stay index-aligned (slots that changed hands are skipped).
        let now = Instant::now();
        let mut dead = Vec::new();
        for k in 0..n_old {
            if skip.contains(&k) {
                continue; // this slot changed hands during accept
            }
            let re = fds[k + 2].revents;
            let c = &mut conns[k];
            let mut close = c.stream == Stream::Done || now.saturating_duration_since(c.since) >= IDLE;
            if !close && re & (POLLIN | POLLERR | POLLHUP | POLLNVAL) != 0 {
                match c.s.read(&mut buf) {
                    Ok(0) => close = true, // closed without sending anything
                    Ok(n) => {
                        if c.stream == Stream::Echo {
                            let _ = c.s.write_all(&buf[..n]);
                            c.stream = if canary::is_last_chunk(&buf[..n]) { Stream::Done } else { Stream::Echo };
                        } else {
                            c.prefix.extend_from_slice(&buf[..n]);
                            if !canary::is_prefix_incomplete(&c.prefix) {
                                match canary::tcp_reply(&c.prefix) {
                                    canary::Reply::Echo => {
                                        let _ = c.s.write_all(&c.prefix);
                                        c.stream = if canary::is_last_chunk(&c.prefix) { Stream::Done } else { Stream::Echo };
                                        c.prefix.clear();
                                    }
                                    canary::Reply::Http204 => {
                                        let _ = c.s.write_all(canary::HTTP_204);
                                        c.stream = Stream::Done;
                                    }
                                    canary::Reply::Ignore => c.stream = Stream::Done,
                                }
                            }
                        }
                        close = c.stream == Stream::Done;
                    }
                    Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {}
                    Err(_) => close = true,
                }
            }
            if close {
                dead.push(k);
            }
        }
        for k in dead.into_iter().rev() {
            conns.swap_remove(k); // in reverse, so the remaining indices stay valid
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A listener on loopback with the same port number for TCP and UDP, serving in a thread
    /// until `current` turns false; its address and the thread's handle.
    fn target_with(current: impl Fn() -> bool + Send + 'static) -> (std::net::SocketAddr, std::thread::JoinHandle<()>) {
        for _ in 0..50 {
            let udp = UdpSocket::bind("127.0.0.1:0").unwrap();
            udp.set_nonblocking(true).unwrap();
            let port = udp.local_addr().unwrap().port();
            if let Ok(tcp) = TcpListener::bind(("127.0.0.1", port)) {
                tcp.set_nonblocking(true).unwrap();
                let h = std::thread::spawn(move || serve(tcp, udp, current));
                return (format!("127.0.0.1:{port}").parse().unwrap(), h);
            }
        }
        panic!("no free port for a TCP+UDP pair");
    }

    fn target() -> std::net::SocketAddr {
        target_with(|| true).0
    }

    #[test]
    fn serve_returns_once_its_namespace_is_replaced() {
        use std::sync::atomic::{AtomicBool, Ordering};
        let live = std::sync::Arc::new(AtomicBool::new(true));
        let (addr, h) = target_with({
            let live = live.clone();
            move || live.load(Ordering::Relaxed)
        });
        assert!(roundtrip(addr, b"gw-watch 0000000000000001\n").is_ok());
        live.store(false, Ordering::Relaxed);
        let t = Instant::now(); // noticed within one idle period, then the sockets are dropped
        h.join().unwrap();
        assert!(t.elapsed() < Duration::from_secs(2), "{:?}", t.elapsed());
        assert!(TcpStream::connect(addr).is_err());
    }

    /// Connect, send `text`, return everything that comes back (until the server closes).
    fn roundtrip(addr: std::net::SocketAddr, text: &[u8]) -> std::io::Result<Vec<u8>> {
        let mut s = TcpStream::connect(addr)?;
        s.set_read_timeout(Some(Duration::from_secs(2)))?;
        s.write_all(text)?;
        let mut out = Vec::new();
        s.read_to_end(&mut out)?;
        Ok(out)
    }

    #[test]
    fn echoes_the_nonce_and_answers_http_with_204() {
        let addr = target();
        assert_eq!(roundtrip(addr, b"gw-watch 0000000000000001\n").unwrap(), b"gw-watch 0000000000000001\n");
        let r = roundtrip(addr, b"GET http://198.19.254.254:7/canary HTTP/1.1\r\nHost: x\r\n\r\n").unwrap();
        assert!(r.starts_with(b"HTTP/1.0 204"), "{r:?}");
        // anything else is ignored and the connection is closed
        assert!(roundtrip(addr, b"\x16\x03\x01\x02\x00").unwrap().is_empty());
    }

    #[test]
    fn echoes_a_nonce_that_arrives_in_two_parts() {
        let addr = target();
        let mut s = TcpStream::connect(addr).unwrap();
        s.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
        s.write_all(b"gw-watch 0000").unwrap();
        std::thread::sleep(Duration::from_millis(50));
        s.write_all(b"0001\n").unwrap();
        let mut out = Vec::new();
        s.read_to_end(&mut out).unwrap();
        assert_eq!(out, b"gw-watch 00000001\n");
    }

    #[test]
    fn echoes_a_nonce_split_inside_the_prefix() {
        let addr = target();
        let mut s = TcpStream::connect(addr).unwrap();
        s.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
        s.write_all(b"gw-").unwrap();
        std::thread::sleep(Duration::from_millis(30));
        s.write_all(b"watch 00000002\n").unwrap();
        let mut out = Vec::new();
        s.read_to_end(&mut out).unwrap();
        assert_eq!(out, b"gw-watch 00000002\n");
    }

    #[test]
    fn udp_nonces_are_echoed_and_garbage_is_not() {
        let addr = target();
        let s = UdpSocket::bind("127.0.0.1:0").unwrap();
        s.set_read_timeout(Some(Duration::from_millis(300))).unwrap();
        s.send_to(b"gw-watch udp 0000000000000001\n", addr).unwrap();
        let mut buf = [0u8; 128];
        let (n, peer) = s.recv_from(&mut buf).unwrap();
        assert_eq!(&buf[..n], b"gw-watch udp 0000000000000001\n");
        assert_eq!(peer, addr);
        for i in 0..20 {
            s.send_to(format!("junk {i}").as_bytes(), addr).unwrap();
        }
        assert!(s.recv_from(&mut buf).is_err()); // nothing comes back for garbage
    }

    #[test]
    fn a_silent_connection_is_closed_after_the_idle_limit() {
        let addr = target();
        let mut s = TcpStream::connect(addr).unwrap();
        s.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
        let t = Instant::now();
        let mut b = [0u8; 16];
        // the server closes it: EOF, and not before the idle limit
        assert_eq!(s.read(&mut b).unwrap(), 0);
        assert!(t.elapsed() >= Duration::from_millis(280), "{:?}", t.elapsed());
        assert!(t.elapsed() < Duration::from_secs(2), "{:?}", t.elapsed());
    }

    /// The canary DoS (the v2 bug): 300 silent connections held open, more than the table
    /// holds, plus UDP garbage, while gw-watch's own probe keeps being served without delay.
    #[test]
    fn a_silent_flood_never_delays_the_probe() {
        let addr = target();
        let mut held = Vec::new();
        for _ in 0..300 {
            if let Ok(s) = TcpStream::connect(addr) {
                held.push(s); // silent: never sends a byte
            }
        }
        assert!(held.len() >= MAX_CONNS);
        let udp = UdpSocket::bind("127.0.0.1:0").unwrap();
        for i in 0..300 {
            udp.send_to(format!("junk {i}").as_bytes(), addr).unwrap();
        }
        let mut worst = Duration::ZERO;
        for i in 0..60u64 {
            let t = Instant::now();
            let nonce = format!("gw-watch {i:016x}\n");
            let got = roundtrip(addr, nonce.as_bytes()).unwrap();
            assert_eq!(got, nonce.as_bytes());
            worst = worst.max(t.elapsed());
            std::thread::sleep(Duration::from_millis(5));
        }
        assert!(worst < Duration::from_millis(100), "slowest echo {worst:?}");
        drop(held);
    }
}
