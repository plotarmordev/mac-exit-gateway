//! Payload rules of the canary target's listener (main.rs runs it in the target netns;
//! the logic lives here so it is unit-tested everywhere, also off Linux).
//!
//! Two clients reach `canary-target:7`, and only these two (nftables drops it from the
//! tailnet, mihomo rejects every other source):
//!   - gw-watch itself, with a `gw-watch <nonce>\n` line over TCP (the TPROXY path) or as a
//!     UDP datagram (the TUN path): echoed verbatim.
//!   - the Mac host's canary (`mac-gw-canary.sh`) with a plain HTTP proxy request through
//!     mihomo's `:7890`: answered `204`, so its T and L probes need no WAN request.

/// What the listener answers on a TCP connection.
#[derive(Debug, PartialEq, Eq)]
pub enum Reply {
    /// Echo the bytes back (gw-watch's nonce).
    Echo,
    /// An HTTP proxy request: `204 No Content`.
    Http204,
    /// Anything else: nothing, the connection is closed.
    Ignore,
}

pub const NONCE_PREFIX: &[u8] = b"gw-watch ";
pub const HTTP_204: &[u8] = b"HTTP/1.0 204 No Content\r\nContent-Length: 0\r\nConnection: close\r\n\r\n";
const HTTP_METHODS: [&[u8]; 6] = [b"GET ", b"HEAD ", b"POST ", b"PUT ", b"OPTIONS ", b"CONNECT "];

pub fn tcp_reply(data: &[u8]) -> Reply {
    if data.starts_with(NONCE_PREFIX) {
        Reply::Echo
    } else if HTTP_METHODS.iter().any(|m| data.starts_with(m)) {
        Reply::Http204
    } else {
        Reply::Ignore
    }
}

/// True when `data` is a strict prefix of a valid nonce or HTTP method (split first TCP read).
pub fn is_prefix_incomplete(data: &[u8]) -> bool {
    !data.is_empty()
        && ((data.len() < NONCE_PREFIX.len() && NONCE_PREFIX.starts_with(data))
            || HTTP_METHODS.iter().any(|m| data.len() < m.len() && m.starts_with(data)))
}

/// Nonces end with a newline: the echo is complete once that newline went back.
pub fn is_last_chunk(data: &[u8]) -> bool {
    data.contains(&b'\n')
}

/// UDP: only gw-watch's nonce datagrams are echoed.
pub fn udp_echo(data: &[u8]) -> bool {
    data.starts_with(NONCE_PREFIX)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn nonce_lines_are_echoed() {
        assert_eq!(tcp_reply(b"gw-watch 0000000000000001\n"), Reply::Echo);
        assert!(is_last_chunk(b"gw-watch 0000000000000001\n"));
        // a nonce split by the transport: echo both parts, keep the connection until the newline
        assert_eq!(tcp_reply(b"gw-watch 0000"), Reply::Echo);
        assert!(!is_last_chunk(b"gw-watch 0000"));
        assert!(udp_echo(b"gw-watch udp 0000000000000001\n"));
    }

    #[test]
    fn proxy_requests_get_a_204() {
        let req = b"GET http://198.19.254.254:7/canary HTTP/1.1\r\nHost: 198.19.254.254:7\r\n\r\n";
        assert_eq!(tcp_reply(req), Reply::Http204);
        assert_eq!(tcp_reply(b"HEAD / HTTP/1.0\r\n\r\n"), Reply::Http204);
        assert!(HTTP_204.starts_with(b"HTTP/1.0 204"));
        assert!(HTTP_204.ends_with(b"\r\n\r\n"));
    }

    #[test]
    fn everything_else_is_ignored() {
        assert_eq!(tcp_reply(b"\x16\x03\x01\x02\x00\x01\x00\x01\xfc"), Reply::Ignore);
        assert_eq!(tcp_reply(b""), Reply::Ignore);
        assert_eq!(tcp_reply(b"gw-watchx"), Reply::Ignore);
        assert!(!udp_echo(b"gw-watchx\n"));
        assert!(!udp_echo(b"GET / HTTP/1.1\r\n"));
        assert!(!udp_echo(b""));
        assert!(is_prefix_incomplete(b"gw-"));
        assert!(is_prefix_incomplete(b"GE"));
        assert!(!is_prefix_incomplete(b"gw-watch "));
        assert!(!is_prefix_incomplete(b"nope"));
    }
}
