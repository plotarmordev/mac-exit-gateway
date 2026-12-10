//! Command-line configuration (`--key value`). Every key also reads `GW_WATCH_<KEY>`
//! from the environment (dashes -> underscores, upper case); the flag wins.

use std::collections::HashMap;
use std::net::SocketAddr;
use std::time::Duration;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Switch {
    On,
    Off,
    /// Decide and log, never act (lab / first deployment).
    DryRun,
}

#[derive(Clone, Debug)]
pub struct Config {
    // mihomo / route plane
    pub canary_netns: String,
    pub target_netns: String,
    pub canary_target: SocketAddr,
    pub tick: Duration,
    pub probe_timeout: Duration,
    pub fail_streak: u32,
    pub recheck: Duration,
    pub progress_min_bytes: u64,
    pub overload_grace: Duration,
    pub reapply_cmd: Vec<String>,
    pub mihomo_unit: String,
    /// Executable name (`/proc/<pid>/comm`) of mihomo inside the unit's cgroup.
    pub mihomo_comm: String,
    /// Pause after a SIGKILL before the next probe (systemd restarts mihomo within 100 ms).
    pub kill_settle: Duration,
    pub mihomo: Switch,
    // tailscaled plane
    pub tailscale: Switch,
    pub ts_sock: String,
    pub ts_tick: Duration,
    pub ts_timeout: Duration,
    pub ts_fail_streak: u32,
    pub ts_rebind_cmd: Vec<String>,
    pub ts_restart_cmd: Vec<String>,
    pub ts_restart_cooldown: Duration,
    // node failover plane
    pub failover: Switch,
    pub fo_tick: Duration,
    pub fo_api: SocketAddr,
    pub fo_secret: Option<String>,
    pub fo_group: String,
    pub fo_primary: String,
    pub fo_backups: Vec<String>,
    pub fo_proxy: String,
    /// mihomo listener pinned to the primary node (`listeners: ... proxy: <primary>`).
    pub fo_primary_proxy: String,
    pub fo_endpoints: Vec<String>,
    pub fo_timeout: Duration,
    /// Latency budget of one endpoint probe: an answer slower than this counts as no answer,
    /// so a degraded (slow but alive) node fails over exactly like a dead one.
    pub fo_slow_ms: u32,
    pub fo_fail_streak: u32,
    pub fo_failback: Duration,
    /// Settings that were downgraded instead of refusing to start (logged once at start).
    pub warnings: Vec<String>,
}

const KEYS: &[(&str, &str)] = &[
    ("canary-netns", "gwk"),
    ("target-netns", "gwkt"),
    ("canary-target", "198.19.254.254:7"),
    ("tick-ms", "1000"),
    ("probe-timeout-ms", "800"),
    ("fail-streak", "3"),
    ("recheck-ms", "1000"),
    ("progress-min-bytes", "65536"),
    ("overload-grace-s", "30"),
    ("reapply-cmd", "/usr/local/lib/gw/gw-policy.sh reapply"),
    ("mihomo-unit", "gw-mihomo"),
    ("mihomo-comm", "mihomo"),
    ("kill-settle-ms", "500"),
    ("mihomo", "on"),
    ("tailscale", "on"),
    ("ts-sock", "/var/run/tailscale/tailscaled.sock"),
    ("ts-tick-ms", "2000"),
    ("ts-timeout-ms", "1500"),
    ("ts-fail-streak", "3"),
    ("ts-rebind-cmd", "tailscale debug rebind"),
    ("ts-restart-cmd", "systemctl restart tailscaled"),
    ("ts-restart-cooldown-s", "900"),
    // Off until /etc/gw/gw-watch.env names the nodes: the unit starts with no env file at all.
    ("failover", "off"),
    ("fo-tick-ms", "5000"),
    ("fo-api", "127.0.0.1:9090"),
    ("fo-secret", ""),
    ("fo-group", "EXIT"),
    ("fo-primary", ""),
    ("fo-backups", ""),
    ("fo-proxy", "http://127.0.0.1:7890"),
    ("fo-primary-proxy", "http://127.0.0.1:7891"),
    // Plain-HTTP captive-portal checks. gemini.google.com answers 403 to datacenter IPs, which
    // read as a geo block and failed a healthy node over.
    ("fo-endpoints", "http://cp.cloudflare.com/generate_204,http://www.gstatic.com/generate_204"),
    ("fo-timeout-ms", "4000"),
    ("fo-slow-ms", "1500"),
    ("fo-fail-streak", "2"),
    ("fo-failback-s", "30"),
];

pub const USAGE: &str = "usage: gw-watch [--key value]...  (keys: see `gw-watch --help`; env GW_WATCH_<KEY> works too)";

pub fn help() -> String {
    let mut s = String::from(USAGE);
    s.push('\n');
    for (k, d) in KEYS {
        s.push_str(&format!("  --{k:<22} default: {d}\n"));
    }
    s
}

fn env_key(k: &str) -> String {
    format!("GW_WATCH_{}", k.replace('-', "_").to_uppercase())
}

fn ms(v: &str, k: &str) -> Result<Duration, String> {
    v.parse::<u64>().map(Duration::from_millis).map_err(|_| format!("--{k}: not a number: {v}"))
}

fn secs(v: &str, k: &str) -> Result<Duration, String> {
    v.parse::<u64>().map(Duration::from_secs).map_err(|_| format!("--{k}: not a number: {v}"))
}

fn num<T: std::str::FromStr>(v: &str, k: &str) -> Result<T, String> {
    v.parse::<T>().map_err(|_| format!("--{k}: not a number: {v}"))
}

fn switch(v: &str, k: &str) -> Result<Switch, String> {
    match v {
        "on" | "1" | "true" => Ok(Switch::On),
        "off" | "0" | "false" => Ok(Switch::Off),
        "dry-run" => Ok(Switch::DryRun),
        _ => Err(format!("--{k}: expected on|off|dry-run, got {v}")),
    }
}

fn words(v: &str) -> Vec<String> {
    v.split_whitespace().map(str::to_string).collect()
}

fn list(v: &str) -> Vec<String> {
    v.split(',').map(|s| s.trim()).filter(|s| !s.is_empty()).map(str::to_string).collect()
}

impl Config {
    /// `args` excludes argv[0]; `env` looks up an environment variable.
    pub fn parse(args: &[String], env: impl Fn(&str) -> Option<String>) -> Result<Config, String> {
        let mut m: HashMap<&str, String> = HashMap::new();
        for (k, d) in KEYS {
            m.insert(k, env(&env_key(k)).unwrap_or_else(|| d.to_string()));
        }
        let mut it = args.iter();
        while let Some(a) = it.next() {
            let key = a.strip_prefix("--").ok_or_else(|| format!("unexpected argument {a}\n{USAGE}"))?;
            let (key, val) = match key.split_once('=') {
                Some((k, v)) => (k, v.to_string()),
                None => (key, it.next().ok_or_else(|| format!("--{key} needs a value"))?.clone()),
            };
            let slot = KEYS.iter().find(|(k, _)| *k == key).ok_or_else(|| format!("unknown flag --{key}\n{USAGE}"))?;
            m.insert(slot.0, val);
        }
        let g = |k: &str| m[k].as_str();
        // The unit is `Restart=always`: a refused start would crash-loop away the mihomo and
        // tailscaled self-heal planes too. An unusable failover setting is switched off with a
        // warning instead; the shipped defaults (no env file) must always start.
        let mut warnings = Vec::new();
        let mut failover = switch(g("failover"), "failover")?;
        let fo_backups = list(g("fo-backups"));
        let fo_endpoints = list(g("fo-endpoints"));
        if failover != Switch::Off {
            let problem = if fo_backups.is_empty() {
                Some("no --fo-backups node")
            } else if fo_endpoints.len() != 2 {
                Some("failover needs exactly 2 --fo-endpoints")
            } else if g("fo-primary").trim().is_empty() {
                // The shipped default names no primary node.
                Some("no --fo-primary node")
            } else {
                None
            };
            if let Some(p) = problem {
                warnings.push(format!("failover {failover:?} switched off: {p}"));
                failover = Switch::Off;
            }
        }
        let c = Config {
            canary_netns: g("canary-netns").into(),
            target_netns: g("target-netns").into(),
            canary_target: g("canary-target").parse().map_err(|_| format!("--canary-target: bad ip:port {}", g("canary-target")))?,
            tick: ms(g("tick-ms"), "tick-ms")?,
            probe_timeout: ms(g("probe-timeout-ms"), "probe-timeout-ms")?,
            fail_streak: num(g("fail-streak"), "fail-streak")?,
            recheck: ms(g("recheck-ms"), "recheck-ms")?,
            progress_min_bytes: num(g("progress-min-bytes"), "progress-min-bytes")?,
            overload_grace: secs(g("overload-grace-s"), "overload-grace-s")?,
            reapply_cmd: words(g("reapply-cmd")),
            mihomo_unit: g("mihomo-unit").into(),
            mihomo_comm: g("mihomo-comm").into(),
            kill_settle: ms(g("kill-settle-ms"), "kill-settle-ms")?,
            mihomo: switch(g("mihomo"), "mihomo")?,
            tailscale: switch(g("tailscale"), "tailscale")?,
            ts_sock: g("ts-sock").into(),
            ts_tick: ms(g("ts-tick-ms"), "ts-tick-ms")?,
            ts_timeout: ms(g("ts-timeout-ms"), "ts-timeout-ms")?,
            ts_fail_streak: num(g("ts-fail-streak"), "ts-fail-streak")?,
            ts_rebind_cmd: words(g("ts-rebind-cmd")),
            ts_restart_cmd: words(g("ts-restart-cmd")),
            ts_restart_cooldown: secs(g("ts-restart-cooldown-s"), "ts-restart-cooldown-s")?,
            failover,
            fo_tick: ms(g("fo-tick-ms"), "fo-tick-ms")?,
            fo_api: g("fo-api").parse().map_err(|_| format!("--fo-api: bad ip:port {}", g("fo-api")))?,
            fo_secret: Some(g("fo-secret").to_string()).filter(|s| !s.is_empty()),
            fo_group: g("fo-group").into(),
            fo_primary: g("fo-primary").into(),
            fo_backups,
            fo_proxy: g("fo-proxy").into(),
            fo_primary_proxy: g("fo-primary-proxy").into(),
            fo_endpoints,
            fo_timeout: ms(g("fo-timeout-ms"), "fo-timeout-ms")?,
            fo_slow_ms: num(g("fo-slow-ms"), "fo-slow-ms")?,
            fo_fail_streak: num(g("fo-fail-streak"), "fo-fail-streak")?,
            fo_failback: secs(g("fo-failback-s"), "fo-failback-s")?,
            warnings,
        };
        if c.fail_streak == 0 || c.ts_fail_streak == 0 || (c.failover != Switch::Off && c.fo_fail_streak == 0) {
            return Err("fail streaks must be >= 1".into());
        }
        if c.probe_timeout >= c.tick {
            return Err("--probe-timeout-ms must be shorter than --tick-ms".into());
        }
        if c.mihomo != Switch::Off && c.reapply_cmd.is_empty() {
            return Err("--reapply-cmd is empty".into());
        }
        Ok(c)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn s(v: &[&str]) -> Vec<String> {
        v.iter().map(|x| x.to_string()).collect()
    }

    #[test]
    fn shipped_defaults_start_with_no_flags_and_no_env_file() {
        // `ExecStart=/usr/local/bin/gw-watch` with a missing /etc/gw/gw-watch.env.
        let c = Config::parse(&[], |_| None).unwrap();
        assert!(c.warnings.is_empty());
        assert_eq!(c.failover, Switch::Off);
        assert_eq!(c.tick, Duration::from_millis(1000));
        assert_eq!(c.fail_streak, 3);
        assert_eq!(c.recheck, Duration::from_millis(1000));
        assert_eq!(c.ts_tick, Duration::from_millis(2000));
        assert_eq!(c.ts_restart_cooldown, Duration::from_secs(900));
        assert_eq!(c.fo_tick, Duration::from_millis(5000));
        assert_eq!(c.fo_failback, Duration::from_secs(30));
        assert_eq!(c.fo_slow_ms, 1500);
        assert!(c.fo_slow_ms < c.fo_timeout.as_millis() as u32, "the slow budget must be reachable inside the probe timeout");
        assert_eq!(c.reapply_cmd, s(&["/usr/local/lib/gw/gw-policy.sh", "reapply"]));
    }

    #[test]
    fn shipped_defaults_probe_both_paths_and_settle_after_a_kill() {
        let c = Config::parse(&[], |_| None).unwrap();
        assert_eq!(c.kill_settle, Duration::from_millis(500));
        assert_eq!(c.mihomo_comm, "mihomo");
        assert_eq!(c.mihomo_unit, "gw-mihomo");
        assert_eq!(c.canary_target.to_string(), "198.19.254.254:7");
    }

    #[test]
    fn probe_endpoints_are_plain_http_captive_portal_checks() {
        let c = Config::parse(&[], |_| None).unwrap();
        assert_eq!(c.fo_endpoints, s(&["http://cp.cloudflare.com/generate_204", "http://www.gstatic.com/generate_204"]));
        assert!(!c.fo_endpoints.iter().any(|e| e.contains("gemini")));
    }

    #[test]
    fn env_disables_tailscale_and_flag_beats_env() {
        let env = |k: &str| match k {
            "GW_WATCH_TAILSCALE" => Some("off".to_string()),
            "GW_WATCH_TICK_MS" => Some("500".to_string()),
            _ => None,
        };
        let c = Config::parse(&s(&["--tick-ms=2000"]), env).unwrap();
        assert_eq!(c.tailscale, Switch::Off);
        assert_eq!(c.tick, Duration::from_millis(2000));
    }

    #[test]
    fn failover_without_backups_is_switched_off_not_refused() {
        for mode in ["on", "dry-run"] {
            let c = Config::parse(&s(&["--failover", mode]), |_| None).unwrap();
            assert_eq!(c.failover, Switch::Off, "mode {mode}");
            assert_eq!(c.warnings.len(), 1);
            assert!(c.warnings[0].contains("no --fo-backups"), "{}", c.warnings[0]);
        }
        // The same through the env file, the way the unit loads it.
        let env = |k: &str| (k == "GW_WATCH_FAILOVER").then(|| "on".to_string());
        let c = Config::parse(&[], env).unwrap();
        assert_eq!(c.failover, Switch::Off);
        assert_eq!(c.warnings.len(), 1);
    }

    #[test]
    fn failover_with_one_endpoint_is_switched_off_not_refused() {
        let c = Config::parse(&s(&["--failover", "on", "--fo-backups", "b1", "--fo-endpoints", "http://a"]), |_| None).unwrap();
        assert_eq!(c.failover, Switch::Off);
        assert!(c.warnings[0].contains("exactly 2 --fo-endpoints"));
    }

    #[test]
    fn failover_without_a_primary_is_switched_off_not_refused() {
        let c = Config::parse(&s(&["--failover", "on", "--fo-backups", "b1,b2"]), |_| None).unwrap();
        assert_eq!(c.failover, Switch::Off);
        assert_eq!(c.warnings.len(), 1);
        assert!(c.warnings[0].contains("no --fo-primary"), "{}", c.warnings[0]);
    }

    #[test]
    fn failover_stays_on_when_configured() {
        let c = Config::parse(
            &s(&["--failover", "on", "--fo-primary", "p1", "--fo-backups", "b1,b2", "--fo-endpoints", "http://a,http://b"]),
            |_| None,
        )
        .unwrap();
        assert_eq!(c.failover, Switch::On);
        assert!(c.warnings.is_empty());
        assert_eq!(c.fo_backups, s(&["b1", "b2"]));
        assert_eq!(c.fo_primary, "p1");
    }

    #[test]
    fn rejects_bad_input() {
        assert!(Config::parse(&s(&["--nope", "1"]), |_| None).is_err());
        assert!(Config::parse(&s(&["--tick-ms"]), |_| None).is_err());
        assert!(Config::parse(&s(&["--tick-ms", "500", "--probe-timeout-ms", "800"]), |_| None).is_err());
        assert!(Config::parse(&s(&["--failover", "maybe"]), |_| None).is_err());
        assert!(Config::parse(&s(&["--failover", "on", "--fo-primary", "p1", "--fo-backups", "b", "--fo-endpoints", "http://a,http://b", "--fo-fail-streak", "0"]), |_| None).is_err());
        assert!(Config::parse(&s(&["--tailscale", "maybe"]), |_| None).is_err());
        assert!(Config::parse(&s(&["--canary-target", "198.19.254.254"]), |_| None).is_err());
    }
}
