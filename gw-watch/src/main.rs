//! gw-watch: split-plane watchdog for the gateway micro-VM.
//!
//! 1. mihomo / route plane (1 s): a canary netns talks to a target that only exists behind
//!    mihomo (TCP: nft TPROXY, UDP: policy route -> TUN; both then mihomo DIRECT -> in-process
//!    echo listener in a second netns). Zero WAN calls, so ISP blips cannot cause false
//!    positives. Both client paths are probed, so a lost UDP route is seen too.
//!    3 straight failures -> re-apply nft + policy rules (once per episode); still dead after
//!    1 s and mihomo moved no bytes -> SIGKILL (systemd restarts it).
//! 2. tailscaled plane (2 s): LocalAPI BackendState; wedged -> rebind -> restart (cooldown).
//! 3. node failover plane (5 s, off until configured): two endpoints through mihomo, 403/451 =
//!    geo block; switch the mihomo selector group, fail back after a hysteresis window.
//!    Paused while the mihomo plane is red: a local fault must not burn the backup nodes.

// Off Linux only the pure logic is built (for `cargo test` on a Mac); the runtime is Linux-only.
#![cfg_attr(not(target_os = "linux"), allow(dead_code))]

mod canary;
#[cfg(unix)]
mod echo;
mod config;
mod http;
mod planes;
mod sys;

use config::Config;

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.iter().any(|a| a == "--help" || a == "-h") {
        print!("{}", config::help());
        return;
    }
    let cfg = Config::parse(&args, |k| std::env::var(k).ok()).unwrap_or_else(|e| {
        eprintln!("gw-watch: {e}");
        std::process::exit(2)
    });
    #[cfg(target_os = "linux")]
    linux::run(cfg);
    #[cfg(not(target_os = "linux"))]
    {
        let _ = cfg;
        eprintln!("gw-watch: Linux only (network namespaces, /proc)");
        std::process::exit(2)
    }
}

#[cfg(target_os = "linux")]
mod linux {
    use crate::config::{Config, Switch};
    use crate::planes::{node_bad, probe_budgets, FoAction, Failover, MStep, MihomoPlane, Probe, TsAction, TsPlane, Verdict};
    use crate::sys::{self, log, netns};
    use crate::echo;
    use crate::http;
    use std::fs::File;
    use std::io::{Read, Write};
    use std::net::{TcpListener, TcpStream, UdpSocket};
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::sync::Arc;
    use std::thread;
    use std::time::{Duration, Instant};

    /// Last mihomo-plane probe result; the other planes only act while this is green.
    static MIHOMO_GREEN: AtomicBool = AtomicBool::new(true);
    const CMD_TIMEOUT: Duration = Duration::from_secs(10);

    pub fn run(cfg: Config) -> ! {
        log("main", &format!("start pid={} mihomo={:?} tailscale={:?} failover={:?} target={}",
            std::process::id(), cfg.mihomo, cfg.tailscale, cfg.failover, cfg.canary_target));
        for w in &cfg.warnings {
            log("main", &format!("warning: {w}"));
        }
        if cfg.fo_secret.as_deref() == Some("REPLACE_CONTROLLER_SECRET") {
            log("main", "warning: the controller secret is still the shipped placeholder (mihomo `secret:` = GW_WATCH_FO_SECRET)");
        }
        let cfg = Arc::new(cfg);
        if cfg.mihomo != Switch::Off {
            let c = cfg.clone();
            thread::Builder::new().name("listener".into()).spawn(move || listener(&c)).unwrap();
        }
        if cfg.tailscale != Switch::Off {
            let c = cfg.clone();
            thread::Builder::new().name("tailscaled".into()).spawn(move || ts_loop(&c)).unwrap();
        }
        if cfg.failover != Switch::Off {
            let c = cfg.clone();
            thread::Builder::new().name("failover".into()).spawn(move || fo_loop(&c)).unwrap();
        }
        if cfg.mihomo != Switch::Off {
            mihomo_loop(&cfg)
        }
        loop {
            thread::park();
        }
    }

    fn pace(next: &mut Instant, tick: Duration) {
        *next += tick;
        let now = Instant::now();
        if *next > now {
            thread::sleep(*next - now);
        } else {
            *next = now; // fell behind (slow probe): don't burst to catch up
        }
    }

    // ------------------------------------------------------------ mihomo / route plane

    /// Both client paths through mihomo, as seen from the canary netns.
    #[derive(Debug, Clone, Copy, PartialEq, Eq)]
    struct Path {
        tcp: bool,
        udp: bool,
    }

    impl Path {
        const DEAD: Path = Path { tcp: false, udp: false };

        fn ok(&self) -> bool {
            self.tcp && self.udp
        }
    }

    /// Canary target in the target netns: the only thing behind the canary address. TCP
    /// echoes a `gw-watch ` nonce (the TPROXY probe) and answers a plain HTTP proxy request
    /// with 204 (the Mac host's canary); UDP echoes `gw-watch ` nonces (the TUN probe).
    fn listener(cfg: &Config) {
        loop {
            let up = netns::id(&cfg.target_netns).and_then(|id| {
                netns::open(&cfg.target_netns)
                    .and_then(|ns| netns::enter(&ns))
                    .and_then(|_| {
                        let tcp = TcpListener::bind(cfg.canary_target)?;
                        let udp = UdpSocket::bind(cfg.canary_target)?;
                        tcp.set_nonblocking(true)?;
                        udp.set_nonblocking(true)?;
                        Ok((tcp, udp))
                    })
                    .map(|socks| (socks, id))
            });
            match up {
                Ok(((tcp, udp), id)) => {
                    log("mihomo", &format!("listener-up netns={} addr={}", cfg.target_netns, cfg.canary_target));
                    // Serves until the namespace is replaced (deleted and created again, as
                    // gw-policy.sh does for a lost canary): the thread then enters the new one.
                    let name = cfg.target_netns.clone();
                    echo::serve(tcp, udp, || netns::id(&name).is_ok_and(|now| now == id));
                    log("mihomo", &format!("listener-lost netns={} err=namespace-replaced", cfg.target_netns));
                }
                Err(e) => {
                    log("mihomo", &format!("listener-wait netns={} err={e}", cfg.target_netns));
                    thread::sleep(Duration::from_secs(1));
                }
            }
        }
    }

    /// TCP connect from the canary netns and get our nonce echoed back. With TPROXY the kernel
    /// completes the handshake on mihomo's listening socket even when mihomo is frozen, so
    /// only the echo (which needs mihomo to dial out and relay) proves the path.
    fn tcp_probe(cfg: &Config, ns: &File, home: &File, seq: u64, deadline: Instant) -> bool {
        let timeout = deadline.saturating_duration_since(Instant::now());
        let Ok(Ok(mut s)) = netns::within(ns, home, || TcpStream::connect_timeout(&cfg.canary_target, timeout)) else {
            return false;
        };
        let nonce = format!("gw-watch {seq:016x}\n");
        let left = || deadline.checked_duration_since(Instant::now()).filter(|d| !d.is_zero());
        let Some(d) = left() else { return false };
        if s.set_write_timeout(Some(d)).is_err() || s.write_all(nonce.as_bytes()).is_err() {
            return false;
        }
        let mut got = vec![0u8; nonce.len()];
        let Some(d) = left() else { return false };
        s.set_read_timeout(Some(d)).is_ok() && s.read_exact(&mut got).is_ok() && got == nonce.as_bytes()
    }

    /// A UDP datagram to the same target, which only travels through mihomo's TUN (gw-policy.sh
    /// routes client UDP into it). One datagram per attempt, a few attempts: UDP may lose one
    /// under load, but a missing route or TUN fails every attempt.
    fn udp_probe(cfg: &Config, ns: &File, home: &File, seq: u64, deadline: Instant) -> bool {
        let Ok(Ok(s)) = netns::within(ns, home, || UdpSocket::bind("0.0.0.0:0")) else {
            return false;
        };
        let nonce = format!("gw-watch udp {seq:016x}\n");
        let mut buf = [0u8; 128];
        for _ in 0..UDP_ATTEMPTS {
            // every attempt gets its own slice of what is left
            let Some(left) = deadline.checked_duration_since(Instant::now()).filter(|d| !d.is_zero()) else { return false };
            let budget = (left / UDP_ATTEMPTS).max(Duration::from_millis(20));
            if s.set_read_timeout(Some(budget)).is_err() {
                return false;
            }
            // No route (the `unreachable default` is back): refused here and now, no waiting.
            if s.send_to(nonce.as_bytes(), cfg.canary_target).is_err() {
                return false;
            }
            match s.recv_from(&mut buf) {
                Ok((n, _)) if &buf[..n] == nonce.as_bytes() => return true,
                Ok(_) => {} // a stray datagram: not the answer
                Err(e) if matches!(e.kind(), std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut) => {}
                Err(_) => return false, // ICMP unreachable and the like
            }
        }
        false
    }

    const UDP_ATTEMPTS: u32 = 3;

    /// The probe of one tick: TCP and UDP get independent budgets so a slow TCP probe never
    /// starves UDP down to a few milliseconds.
    fn probe(cfg: &Config, ns: &File, home: &File, seq: u64, timeout: Duration) -> Path {
        let (tcp_budget, udp_min) = probe_budgets(timeout);
        let t0 = Instant::now();
        let tcp = tcp_probe(cfg, ns, home, seq, t0 + tcp_budget);
        let udp_budget = timeout.saturating_sub(t0.elapsed()).max(udp_min);
        let udp = udp_probe(cfg, ns, home, seq, Instant::now() + udp_budget);
        Path { tcp, udp }
    }

    /// Loopback `/version` + `/proc/<pid>/stat` liveness probe before SIGKILL: if mihomo's Go
    /// runtime answers promptly and is not stopped/D-state, it is quiet or CPU-starved, not deadlocked.
    fn controller_alive(cfg: &Config, pid: Option<u32>) -> bool {
        let Some(p) = pid else { return false };
        if sys::proc_state_wedged(sys::proc_state(p)) {
            return false;
        }
        let auth = cfg.fo_secret.as_ref().map(|s| format!("Bearer {s}"));
        let headers: Vec<(&str, &str)> = auth.iter().map(|a| ("Authorization", a.as_str())).collect();
        matches!(
            http::tcp(cfg.fo_api, Duration::from_millis(200), "GET", "/version", &headers, ""),
            Ok(r) if r.status == 200 || r.status == 401
        )
    }

    /// Loop state of the mihomo plane.
    struct Ctx<'a> {
        cfg: &'a Config,
        home: &'a File,
        /// Handle on the canary namespace; re-opened after every re-apply (it may be recreated).
        ns: Option<File>,
        seq: u64,
        /// (pid, bytes moved) seen at the last look: a later failing tick measures progress against it.
        last_io: Option<(u32, u64)>,
    }

    impl Ctx<'_> {
        /// Probe through a fresh handle on the canary namespace.
        fn reprobe(&mut self, timeout: Duration) -> Path {
            let fresh = netns::open(&self.cfg.canary_netns).ok();
            self.ns = fresh.or_else(|| self.ns.take());
            self.seq += 1;
            self.ns.as_ref().map(|n| probe(self.cfg, n, self.home, self.seq, timeout)).unwrap_or(Path::DEAD)
        }

        /// mihomo's PID and the bytes it moved so far, when both can be read.
        fn look(&self) -> Option<(u32, u64)> {
            let pid = sys::unit_pid(&self.cfg.mihomo_unit, &self.cfg.mihomo_comm);
            pid.zip(pid.and_then(sys::proc_io))
        }
    }

    fn mihomo_loop(cfg: &Config) -> ! {
        let home = netns::current().expect("open own netns");
        let mut plane = MihomoPlane::new(cfg.fail_streak);
        let mut ctx = Ctx { cfg, home: &home, ns: None, seq: 0, last_io: None };
        let mut next = Instant::now();
        // set after an escalation that did not heal on the spot (kill / hold / wait)
        let mut recovering = false;
        loop {
            if ctx.ns.is_none() {
                match netns::open(&cfg.canary_netns) {
                    Ok(f) => ctx.ns = Some(f),
                    Err(e) if ctx.seq.is_multiple_of(30) => log("mihomo", &format!("canary-netns-missing name={} err={e}", cfg.canary_netns)),
                    Err(_) => {}
                }
            }
            ctx.seq += 1;
            let t = Instant::now();
            let path = ctx.ns.as_ref().map(|n| probe(cfg, n, &home, ctx.seq, cfg.probe_timeout)).unwrap_or(Path::DEAD);
            let ok = path.ok();
            MIHOMO_GREEN.store(ok, Ordering::Relaxed);
            let was = plane.streak;
            match plane.probe(ok, t) {
                MStep::Ok if was > 0 || recovering => {
                    log("mihomo", &format!("path-ok after_fails={was} after_action={recovering}"));
                    recovering = false;
                }
                MStep::Ok => {}
                MStep::Fail(n) => log("mihomo", &format!("probe-fail streak={n} tcp={} udp={}", path.tcp, path.udp)),
                MStep::Escalate => {
                    recovering = !escalate(&mut ctx, &mut plane);
                    ctx.ns = None;
                }
                MStep::Decide => judge(&mut ctx, &mut plane),
            }
            pace(&mut next, cfg.tick);
        }
    }

    /// Returns true when the re-apply alone healed the path.
    fn escalate(ctx: &mut Ctx, plane: &mut MihomoPlane) -> bool {
        let cfg = ctx.cfg;
        let before = ctx.look();
        log("mihomo", &format!("path-dead streak={} action=reapply", plane.streak));
        let (rok, took) = if cfg.mihomo == Switch::On { sys::run(&cfg.reapply_cmd, CMD_TIMEOUT) } else { (true, Duration::ZERO) };
        log("mihomo", &format!("reapplied ok={rok} took_ms={:.1} dry_run={}", took.as_secs_f64() * 1e3, cfg.mihomo == Switch::DryRun));
        if ctx.reprobe(cfg.recheck).ok() {
            plane.healed();
            MIHOMO_GREEN.store(true, Ordering::Relaxed);
            log("mihomo", "healed-by-reapply");
            return true;
        }
        // "still stuck after 1 s": progress over the re-apply + recheck window.
        let after = ctx.look();
        let progress = match (before, after) {
            (Some((p0, x)), Some((p1, y))) if p0 == p1 => Some(y.saturating_sub(x)),
            _ => None,
        };
        ctx.last_io = after;
        let pid = after.map(|x| x.0);
        let ctrl_ok = progress.is_some_and(|b| b < cfg.progress_min_bytes) && controller_alive(cfg, pid);
        let v = plane.verdict_with_liveness(progress, ctrl_ok, Instant::now(), cfg.progress_min_bytes, cfg.overload_grace);
        act(ctx, plane, v, pid, progress);
        false
    }

    /// A failing tick inside an episode whose rules were already re-applied: a fresh progress
    /// sample and the grace clock, no second reload.
    fn judge(ctx: &mut Ctx, plane: &mut MihomoPlane) {
        let cfg = ctx.cfg;
        let now_io = ctx.look();
        let progress = match (ctx.last_io, now_io) {
            (Some((p0, x)), Some((p1, y))) if p0 == p1 => Some(y.saturating_sub(x)),
            _ => None,
        };
        ctx.last_io = now_io;
        let pid = now_io.map(|x| x.0);
        let ctrl_ok = progress.is_some_and(|b| b < cfg.progress_min_bytes) && controller_alive(cfg, pid);
        let v = plane.verdict_with_liveness(progress, ctrl_ok, Instant::now(), cfg.progress_min_bytes, cfg.overload_grace);
        act(ctx, plane, v, pid, progress);
    }

    /// Carry out the verdict on a path that is still dead after the re-apply.
    fn act(ctx: &mut Ctx, plane: &mut MihomoPlane, v: Verdict, pid: Option<u32>, progress: Option<u64>) {
        let cfg = ctx.cfg;
        let pb = progress.map_or("none".into(), |b| b.to_string());
        match v {
            Verdict::Kill | Verdict::KillAfterGrace => {
                log("mihomo", &format!("still-dead verdict={v:?} pid={} progress_bytes={pb} action=sigkill", pid.unwrap_or(0)));
                if let (Switch::On, Some(p)) = (cfg.mihomo, pid) {
                    // SIGKILL also ends a SIGSTOPped / wedged process; systemd restarts the unit.
                    log("mihomo", &format!("killed pid={p} ok={}", sys::sigkill(p)));
                    // systemd restarts mihomo within RestartSec (100 ms); a probe fired 25 ms after
                    // the kill only found the port closed and started the next false escalation.
                    thread::sleep(cfg.kill_settle);
                    if ctx.reprobe(cfg.recheck).ok() {
                        plane.healed();
                        MIHOMO_GREEN.store(true, Ordering::Relaxed);
                        log("mihomo", "path-ok-after-kill");
                    }
                }
            }
            Verdict::HoldOverload => log("mihomo", &format!("still-failing verdict=HoldOverload progress_bytes={pb} action=none")),
            Verdict::HoldControllerAlive => log("mihomo", &format!("still-failing verdict=HoldControllerAlive progress_bytes={pb} action=none")),
            Verdict::Wait => log("mihomo", &format!("still-dead verdict=Wait pid={pid:?} action=none")),
        }
    }

    // ------------------------------------------------------------ tailscaled plane

    fn ts_loop(cfg: &Config) {
        let mut p = TsPlane::new(cfg.ts_fail_streak, cfg.ts_restart_cooldown);
        let mut next = Instant::now();
        loop {
            let t = Instant::now();
            let (healthy, why) = match http::unix(&cfg.ts_sock, cfg.ts_timeout, "/localapi/v0/status?peers=false") {
                Ok(r) if r.status == 200 => match http::json_str(&r.body, "BackendState") {
                    Some("Running") => (true, String::new()),
                    s => (false, format!("state={}", s.unwrap_or("?"))),
                },
                Ok(r) => (false, format!("http={}", r.status)),
                Err(e) => (false, format!("err={}", e.kind())),
            };
            if !healthy {
                log("tailscaled", &format!("unhealthy {why}"));
            }
            let a = p.check(healthy, MIHOMO_GREEN.load(Ordering::Relaxed), t);
            let cmd = match a {
                TsAction::Rebind => Some(&cfg.ts_rebind_cmd),
                TsAction::Restart => Some(&cfg.ts_restart_cmd),
                TsAction::None => None,
                TsAction::Cooldown | TsAction::Deferred => {
                    log("tailscaled", &format!("wedged action={a:?}"));
                    None
                }
            };
            if let Some(cmd) = cmd {
                if cfg.tailscale == Switch::On {
                    let (ok, took) = sys::run(cmd, Duration::from_secs(30));
                    log("tailscaled", &format!("wedged action={a:?} ok={ok} took_ms={}", took.as_millis()));
                } else {
                    log("tailscaled", &format!("wedged action={a:?} dry_run=true cmd={:?}", cmd.join(" ")));
                }
            }
            pace(&mut next, cfg.ts_tick);
        }
    }

    // ------------------------------------------------------------ node failover plane

    fn api(cfg: &Config, method: &str, path: &str, body: &str) -> std::io::Result<http::Response> {
        let auth = cfg.fo_secret.as_ref().map(|s| format!("Bearer {s}"));
        let headers: Vec<(&str, &str)> = auth.iter().map(|a| ("Authorization", a.as_str())).collect();
        http::tcp(cfg.fo_api, Duration::from_secs(3), method, path, &headers, body)
    }

    fn group_now(cfg: &Config, group: &str) -> Option<String> {
        let r = api(cfg, "GET", &format!("/proxies/{}", http::urlencode(group)), "").ok()?;
        (r.status == 200).then(|| http::json_str(&r.body, "now").map(str::to_string))?
    }

    /// Both endpoints through `proxy` (in parallel), HTTP status per endpoint. An answer slower
    /// than cfg.fo_slow_ms counts as no answer: a degraded node fails over like a dead one.
    fn probe_endpoints(cfg: &Config, proxy: &str) -> Vec<Probe> {
        thread::scope(|s| {
            let hs: Vec<_> = cfg.fo_endpoints.iter()
                .map(|u| s.spawn(move || sys::curl_probe(u, proxy, cfg.fo_timeout)))
                .collect();
            hs.into_iter().map(|h| crate::planes::live(h.join().unwrap_or(None), cfg.fo_slow_ms)).collect()
        })
    }

    fn fo_loop(cfg: &Config) {
        let cur = loop {
            match group_now(cfg, &cfg.fo_group) {
                Some(n) => break n,
                None => {
                    // the controller is down, or it wants the secret gw-watch was not given
                    let why = match api(cfg, "GET", &format!("/proxies/{}", http::urlencode(&cfg.fo_group)), "") {
                        Ok(r) if r.status == 401 => "http=401: set GW_WATCH_FO_SECRET to mihomo's `secret:`".to_string(),
                        Ok(r) => format!("http={}", r.status),
                        Err(e) => format!("err={}", e.kind()),
                    };
                    log("failover", &format!("api-wait group={} api={} {why}", cfg.fo_group, cfg.fo_api));
                    thread::sleep(cfg.fo_tick);
                }
            }
        };
        log("failover", &format!("start group={} now={cur}", cfg.fo_group));
        let mut f = Failover::new(cur, cfg.fo_primary.clone(), cfg.fo_backups.clone(), cfg.fo_fail_streak, cfg.fo_failback);
        let mut next = Instant::now();
        loop {
            let t = Instant::now();
            if !MIHOMO_GREEN.load(Ordering::Relaxed) {
                // Every node looks dead from a frozen mihomo: switching would burn the backups
                // on a local fault (primary -> all backups -> exhausted in a few ticks).
                if f.pause() {
                    log("failover", "paused: mihomo plane red");
                }
                pace(&mut next, cfg.fo_tick);
                continue;
            }
            if f.resume() {
                log("failover", "resumed");
            }
            if cfg.failover == Switch::On {
                if let Some(actual) = group_now(cfg, &cfg.fo_group).filter(|a| *a != f.current) {
                    log("failover", &format!("external-change now={actual}"));
                    f.revert(actual);
                }
            }
            let probes = probe_endpoints(cfg, &cfg.fo_proxy);
            // The primary's own health while we sit on a backup, through a mihomo listener
            // pinned to that node. (mihomo's delay API counts a 451 as a fast success.)
            let primary_ok = (!f.on_primary()).then(|| !node_bad(&probe_endpoints(cfg, &cfg.fo_primary_proxy)));
            if !MIHOMO_GREEN.load(Ordering::Relaxed) {
                // mihomo went red while these probes ran, so they ran through a frozen proxy:
                // their failure says nothing about the nodes. The tick is dropped, not counted.
                if f.pause() {
                    log("failover", "paused: mihomo plane red");
                }
                pace(&mut next, cfg.fo_tick);
                continue;
            }
            let from = f.current.clone();
            match f.tick(&probes, primary_ok, t) {
                FoAction::None => {}
                FoAction::Exhausted => log("failover", &format!("node-bad node={from} probes={probes:?} primary_ok={primary_ok:?} action=none reason=no-alternative")),
                FoAction::Switch(to) => {
                    if cfg.failover == Switch::On {
                        let body = format!("{{\"name\":\"{}\"}}", http::json_escape(&to));
                        let st = api(cfg, "PUT", &format!("/proxies/{}", http::urlencode(&cfg.fo_group)), &body).map(|r| r.status);
                        if matches!(st, Ok(204) | Ok(200)) {
                            log("failover", &format!("switched from={from} to={to} probes={probes:?} primary_ok={primary_ok:?}"));
                        } else {
                            log("failover", &format!("switch-failed from={from} to={to} status={st:?}"));
                            f.revert(from);
                        }
                    } else {
                        // Decided and logged only: mihomo still runs `from`, so the state must say so too.
                        log("failover", &format!("would-switch from={from} to={to} probes={probes:?} primary_ok={primary_ok:?} dry_run=true"));
                        f.revert(from);
                    }
                }
            }
            pace(&mut next, cfg.fo_tick);
        }
    }
}
