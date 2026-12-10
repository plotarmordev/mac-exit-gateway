//! Pure decision logic for the three planes. No I/O here: main.rs feeds probe
//! results in and executes the returned actions, so every branch is unit-tested.

use std::time::{Duration, Instant};

// ---------------------------------------------------------------- mihomo / route plane

/// What the 1 s mihomo plane does after a probe.
#[derive(Debug, PartialEq, Eq)]
pub enum MStep {
    Ok,
    /// Failed, streak still below the threshold.
    Fail(u32),
    /// Threshold reached on this tick: re-apply nft + policy rules, wait `recheck`, probe
    /// again. Exactly once per failing episode.
    Escalate,
    /// Still failing in an episode whose rules were already re-applied: judge again from a
    /// fresh progress sample. The rules are not reloaded a second time.
    Decide,
}

/// Split a single probe timeout into independent TCP and UDP budgets so a slow TCP probe
/// never starves the UDP probe down to a tiny tail window.
pub fn probe_budgets(timeout: Duration) -> (Duration, Duration) {
    let tcp = (timeout / 2).max(Duration::from_millis(1));
    let udp = timeout.saturating_sub(tcp).max(Duration::from_millis(1));
    (tcp, udp)
}

/// What to do when the path is still dead after the re-apply + recheck.
#[derive(Debug, PartialEq, Eq)]
pub enum Verdict {
    /// mihomo moved (almost) no bytes through its own sockets: frozen or wedged.
    Kill,
    /// mihomo is busy moving traffic; the canary loses to load, not to a stall.
    HoldOverload,
    /// mihomo is quiet (e.g. an AI agent waiting on an SSE thinking pause) but its Go runtime
    /// still answered loopback `/version`: hold within grace instead of severing live streams.
    HoldControllerAlive,
    /// Failing longer than the overload grace even though bytes move or controller answers: kill anyway.
    KillAfterGrace,
    /// mihomo is not running or just restarted: systemd owns this, do nothing.
    Wait,
}

#[derive(Debug)]
pub struct MihomoPlane {
    pub streak: u32,
    pub fail_since: Option<Instant>,
    fail_streak: u32,
}

impl MihomoPlane {
    pub fn new(fail_streak: u32) -> Self {
        MihomoPlane { streak: 0, fail_since: None, fail_streak }
    }

    pub fn probe(&mut self, ok: bool, now: Instant) -> MStep {
        if ok {
            self.streak = 0;
            self.fail_since = None;
            return MStep::Ok;
        }
        self.streak += 1;
        self.fail_since.get_or_insert(now);
        match self.streak.cmp(&self.fail_streak) {
            std::cmp::Ordering::Less => MStep::Fail(self.streak),
            // `Escalate` on exactly one tick: a second re-apply only happens in a new episode
            // (the streak is reset by a success or by a Kill / Wait verdict). Staying in
            // `Escalate` reloaded nftables on every tick of a 30 s overload window.
            std::cmp::Ordering::Equal => MStep::Escalate,
            std::cmp::Ordering::Greater => MStep::Decide,
        }
    }

    /// Called when the path is still dead after a re-apply (Escalate) or on a later failing
    /// tick of that episode (Decide).
    /// `progress`: bytes mihomo read+wrote through syscalls since the previous look
    /// (`/proc/<pid>/io` rchar+wchar delta); None when the PID vanished or changed.
    /// Interface packet counters are deliberately NOT used: any background client
    /// traffic ticks them while mihomo is frozen (the v1 bash watchdog's blind spot).
    #[cfg(test)]
    pub fn verdict(&mut self, progress: Option<u64>, now: Instant, min_bytes: u64, grace: Duration) -> Verdict {
        self.verdict_with_liveness(progress, false, now, min_bytes, grace)
    }

    /// Same as `verdict`, plus `controller_alive` (true when mihomo's loopback `/version`
    /// answered promptly and `/proc/<pid>/stat` is not stopped/D-state): prevents false SIGKILL
    /// during quiet AI-agent SSE thinking pauses under brief host CPU contention, while still
    /// killing after `grace` if the data plane stays genuinely broken.
    pub fn verdict_with_liveness(
        &mut self,
        progress: Option<u64>,
        controller_alive: bool,
        now: Instant,
        min_bytes: u64,
        grace: Duration,
    ) -> Verdict {
        let failing_for = self.fail_since.map_or(Duration::ZERO, |t| now.saturating_duration_since(t));
        let v = match progress {
            None => Verdict::Wait,
            Some(b) if b < min_bytes && !controller_alive => Verdict::Kill,
            Some(_) if failing_for >= grace => Verdict::KillAfterGrace,
            Some(b) if b < min_bytes => Verdict::HoldControllerAlive,
            Some(_) => Verdict::HoldOverload,
        };
        if matches!(v, Verdict::Kill | Verdict::KillAfterGrace | Verdict::Wait) {
            // a fresh process gets a fresh streak
            self.streak = 0;
            self.fail_since = None;
        }
        v
    }

    /// The recheck after a re-apply succeeded: rules were the problem.
    pub fn healed(&mut self) {
        self.streak = 0;
        self.fail_since = None;
    }
}

// ---------------------------------------------------------------- tailscaled plane

#[derive(Debug, PartialEq, Eq)]
pub enum TsAction {
    None,
    Rebind,
    Restart,
    /// Wedged, but tailscaled was restarted less than the cooldown ago.
    Cooldown,
    /// Wedged while the mihomo plane is red: fix the local path first.
    Deferred,
}

#[derive(Debug)]
pub struct TsPlane {
    streak: u32,
    rebound: bool,
    last_restart: Option<Instant>,
    fail_streak: u32,
    cooldown: Duration,
}

impl TsPlane {
    pub fn new(fail_streak: u32, cooldown: Duration) -> Self {
        TsPlane { streak: 0, rebound: false, last_restart: None, fail_streak, cooldown }
    }

    /// Ladder: N straight failures -> `tailscale debug rebind`; N more -> restart
    /// tailscaled (at most once per cooldown). Never touches mihomo.
    pub fn check(&mut self, healthy: bool, mihomo_green: bool, now: Instant) -> TsAction {
        if healthy {
            self.streak = 0;
            self.rebound = false;
            return TsAction::None;
        }
        self.streak += 1;
        if self.streak < self.fail_streak {
            return TsAction::None;
        }
        self.streak = 0;
        if !mihomo_green {
            return TsAction::Deferred;
        }
        if !self.rebound {
            self.rebound = true;
            return TsAction::Rebind;
        }
        if self.last_restart.is_some_and(|t| now.saturating_duration_since(t) < self.cooldown) {
            return TsAction::Cooldown;
        }
        self.last_restart = Some(now);
        self.rebound = false;
        TsAction::Restart
    }
}

// ---------------------------------------------------------------- node failover plane

/// One endpoint probe through mihomo's proxy port: HTTP status, or None on
/// connect error / timeout.
pub type Probe = Option<u16>;

/// Google-style geo blocks answer 403 / 451 instead of failing the connection, so
/// a plain url-test (which only measures delay) happily keeps a blocked node.
pub fn is_block(code: u16) -> bool {
    code == 403 || code == 451
}

/// Bad = any endpoint geo-blocked, or both endpoints unreachable / non-2xx-3xx.
/// One endpoint failing alone is an endpoint problem, not a node problem.
pub fn node_bad(probes: &[Probe]) -> bool {
    if probes.iter().flatten().any(|&c| is_block(c)) {
        return true;
    }
    probes.iter().all(|p| !matches!(p, Some(c) if (200..400).contains(c)))
}

/// Timed probe -> the status the failover logic may trust. A node that answers, but only
/// after more than `slow_budget_ms`, is degraded: interactive traffic stalls on it exactly
/// as on a dead one, so its answer counts as no answer. Without this a 3-second node stays
/// primary forever — it never hard-fails, it is just slow.
pub fn live(timed: Option<(u16, u32)>, slow_budget_ms: u32) -> Probe {
    match timed {
        Some((code, ms)) if ms <= slow_budget_ms => Some(code),
        _ => None,
    }
}

#[derive(Debug, PartialEq, Eq)]
pub enum FoAction {
    None,
    Switch(String),
    /// Current node bad and no alternative exists (a single backup, which is the current node).
    Exhausted,
}

#[derive(Debug)]
pub struct Failover {
    pub current: String,
    primary: String,
    backups: Vec<String>,
    bad_streak: u32,
    fail_streak: u32,
    failback: Duration,
    primary_ok_since: Option<Instant>,
    paused: bool,
}

impl Failover {
    pub fn new(current: String, primary: String, backups: Vec<String>, fail_streak: u32, failback: Duration) -> Self {
        Failover { current, primary, backups, bad_streak: 0, fail_streak, failback, primary_ok_since: None, paused: false }
    }

    pub fn on_primary(&self) -> bool {
        self.current == self.primary
    }

    /// `probes`: both endpoints through the current node. `primary_ok`: the primary
    /// node's own health check (only asked for while on a backup).
    pub fn tick(&mut self, probes: &[Probe], primary_ok: Option<bool>, now: Instant) -> FoAction {
        if node_bad(probes) {
            self.bad_streak += 1;
            self.primary_ok_since = None;
            if self.bad_streak < self.fail_streak {
                return FoAction::None;
            }
            self.bad_streak = 0;
            let next = if self.on_primary() {
                // primary -> backups[0]
                self.backups.first()
            } else if primary_ok == Some(true) {
                // The backup we failed over to is bad and the primary answers: it comes back at
                // once. It needs no hysteresis here, the alternative is a dead node.
                self.current = self.primary.clone();
                return FoAction::Switch(self.primary.clone());
            } else {
                // next backup, wrapping around on the last one: an earlier backup may have
                // recovered, and parking traffic on a dead last backup is a blackhole.
                let i = self.backups.iter().position(|b| *b == self.current);
                match (i, self.backups.len()) {
                    (_, 0) => None,
                    (None, _) => self.backups.first(),
                    (Some(k), n) if k + 1 < n => self.backups.get(k + 1),
                    (Some(_), n) if n > 1 => self.backups.first(),
                    (Some(_), _) => None,
                }
            };
            return match next {
                Some(n) => {
                    self.current = n.clone();
                    FoAction::Switch(n.clone())
                }
                None => FoAction::Exhausted,
            };
        }
        self.bad_streak = 0;
        if self.on_primary() {
            return FoAction::None;
        }
        // Failback hysteresis: the primary must stay healthy for the whole window.
        if primary_ok != Some(true) {
            self.primary_ok_since = None;
            return FoAction::None;
        }
        let since = *self.primary_ok_since.get_or_insert(now);
        if now.saturating_duration_since(since) >= self.failback {
            self.primary_ok_since = None;
            self.current = self.primary.clone();
            return FoAction::Switch(self.primary.clone());
        }
        FoAction::None
    }

    /// The API switch failed (or was only logged in dry-run): stay logically on the node
    /// mihomo still uses.
    pub fn revert(&mut self, actual: String) {
        self.current = actual;
    }

    /// The mihomo plane is red (mihomo frozen, rules gone): every node looks dead from here,
    /// and a switch would burn the backups on a local fault. Forget the episode. Returns
    /// true when this call paused a plane that was running.
    pub fn pause(&mut self) -> bool {
        let was_running = !self.paused;
        self.paused = true;
        self.bad_streak = 0;
        self.primary_ok_since = None;
        was_running
    }

    /// Back to a green mihomo plane. Returns true when the plane had been paused.
    pub fn resume(&mut self) -> bool {
        std::mem::replace(&mut self.paused, false)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const S: Duration = Duration::from_secs(1);

    #[test]
    fn mihomo_needs_three_straight_failures() {
        let t = Instant::now();
        let mut p = MihomoPlane::new(3);
        assert_eq!(p.probe(false, t), MStep::Fail(1));
        assert_eq!(p.probe(false, t + S), MStep::Fail(2));
        assert_eq!(p.probe(true, t + 2 * S), MStep::Ok); // one success resets
        assert_eq!(p.probe(false, t + 3 * S), MStep::Fail(1));
        assert_eq!(p.probe(false, t + 4 * S), MStep::Fail(2));
        assert_eq!(p.probe(false, t + 5 * S), MStep::Escalate);
        assert_eq!(p.fail_since, Some(t + 3 * S));
    }

    #[test]
    fn frozen_mihomo_is_killed_despite_a_stray_packet() {
        // A stray packet worth of bytes must not look like progress.
        let t = Instant::now();
        let mut p = MihomoPlane::new(3);
        for i in 0..3 {
            p.probe(false, t + i * S);
        }
        assert_eq!(p.verdict(Some(1500), t + 4 * S, 65536, 30 * S), Verdict::Kill);
        assert_eq!(p.streak, 0);
        for i in 0..3 {
            p.probe(false, t + (10 + i) * S);
        }
        assert_eq!(p.verdict(Some(0), t + 14 * S, 65536, 30 * S), Verdict::Kill);
    }

    #[test]
    fn busy_mihomo_is_held_until_grace_then_killed() {
        let t = Instant::now();
        let mut p = MihomoPlane::new(3);
        for i in 0..3 {
            p.probe(false, t + i * S);
        }
        assert_eq!(p.verdict(Some(50 << 20), t + 4 * S, 65536, 30 * S), Verdict::HoldOverload);
        assert_eq!(p.probe(false, t + 5 * S), MStep::Decide); // judged again, rules untouched
        assert_eq!(p.verdict(Some(50 << 20), t + 6 * S, 65536, 30 * S), Verdict::HoldOverload);
        assert_eq!(p.probe(false, t + 31 * S), MStep::Decide);
        assert_eq!(p.verdict(Some(50 << 20), t + 32 * S, 65536, 30 * S), Verdict::KillAfterGrace);
        assert_eq!(p.fail_since, None);
        // the kill ended the episode: the next one escalates again
        assert_eq!(p.probe(false, t + 33 * S), MStep::Fail(1));
        assert_eq!(p.probe(false, t + 34 * S), MStep::Fail(2));
        assert_eq!(p.probe(false, t + 35 * S), MStep::Escalate);
    }

    #[test]
    fn rules_are_reapplied_once_per_overload_episode() {
        // v2 stayed in `Escalate` for every tick of the 30 s overload window: up to 75 full
        // nftables reloads (fast mode) on a mihomo that was merely busy.
        let t = Instant::now();
        let mut p = MihomoPlane::new(3);
        let mut escalates = 0;
        for i in 0..30 {
            let step = p.probe(false, t + i * S);
            if step == MStep::Escalate {
                escalates += 1;
            }
            if matches!(step, MStep::Escalate | MStep::Decide) {
                assert_eq!(p.verdict(Some(50 << 20), t + i * S + S / 2, 65536, 30 * S), Verdict::HoldOverload, "tick {i}");
            }
        }
        assert_eq!(escalates, 1);
        // the grace window ends this episode with a kill; the next one re-applies once more
        assert_eq!(p.probe(false, t + 30 * S), MStep::Decide);
        assert_eq!(p.verdict(Some(50 << 20), t + 30 * S + S / 2, 65536, 30 * S), Verdict::KillAfterGrace);
        assert_eq!(p.probe(false, t + 31 * S), MStep::Fail(1));
        assert_eq!(p.probe(false, t + 32 * S), MStep::Fail(2));
        assert_eq!(p.probe(false, t + 33 * S), MStep::Escalate);
        // a success ends an episode just the same
        assert_eq!(p.probe(true, t + 34 * S), MStep::Ok);
        assert_eq!(p.probe(false, t + 35 * S), MStep::Fail(1));
    }

    #[test]
    fn vanished_mihomo_is_left_to_systemd() {
        let t = Instant::now();
        let mut p = MihomoPlane::new(1);
        assert_eq!(p.probe(false, t), MStep::Escalate);
        assert_eq!(p.verdict(None, t + S, 65536, 30 * S), Verdict::Wait);
    }

    #[test]
    fn quiet_sse_mihomo_with_alive_controller_is_held_within_grace_then_killed() {
        let t = Instant::now();
        let mut p = MihomoPlane::new(3);
        for i in 0..3 {
            p.probe(false, t + i * S);
        }
        assert_eq!(p.verdict_with_liveness(Some(128), true, t + 4 * S, 65536, 30 * S), Verdict::HoldControllerAlive);
        assert_eq!(p.probe(false, t + 5 * S), MStep::Decide);
        assert_eq!(p.verdict_with_liveness(Some(128), false, t + 6 * S, 65536, 30 * S), Verdict::Kill);
        for i in 0..3 {
            p.probe(false, t + (10 + i) * S);
        }
        assert_eq!(p.verdict_with_liveness(Some(0), true, t + 20 * S, 65536, 30 * S), Verdict::HoldControllerAlive);
        assert_eq!(p.probe(false, t + 41 * S), MStep::Decide);
        assert_eq!(p.verdict_with_liveness(Some(0), true, t + 42 * S, 65536, 30 * S), Verdict::KillAfterGrace);
    }

    #[test]
    fn probe_budgets_split_timeout_without_starving_udp() {
        let (tcp, udp) = probe_budgets(Duration::from_millis(800));
        assert_eq!(tcp, Duration::from_millis(400));
        assert_eq!(udp, Duration::from_millis(400));
        let (tcp_s, udp_s) = probe_budgets(Duration::from_millis(1));
        assert!(tcp_s >= Duration::from_millis(1));
        assert!(udp_s >= Duration::from_millis(1));
    }

    #[test]
    fn tailscaled_ladder_rebind_then_restart_with_cooldown() {
        let t = Instant::now();
        let cd = Duration::from_secs(900);
        let mut p = TsPlane::new(3, cd);
        let run = |p: &mut TsPlane, at: Instant| {
            let mut last = TsAction::None;
            for _ in 0..3 {
                last = p.check(false, true, at);
            }
            last
        };
        assert_eq!(run(&mut p, t), TsAction::Rebind);
        assert_eq!(run(&mut p, t + 6 * S), TsAction::Restart);
        assert_eq!(run(&mut p, t + 12 * S), TsAction::Rebind);
        assert_eq!(run(&mut p, t + 18 * S), TsAction::Cooldown);
        assert_eq!(run(&mut p, t + 18 * S + cd), TsAction::Restart);
    }

    #[test]
    fn tailscaled_two_failures_and_a_success_do_nothing() {
        let t = Instant::now();
        let mut p = TsPlane::new(3, 900 * S);
        assert_eq!(p.check(false, true, t), TsAction::None);
        assert_eq!(p.check(false, true, t), TsAction::None);
        assert_eq!(p.check(true, true, t), TsAction::None);
        assert_eq!(p.check(false, true, t), TsAction::None);
        assert_eq!(p.check(false, true, t), TsAction::None);
        assert_eq!(p.check(false, true, t), TsAction::Rebind);
        assert_eq!(p.check(true, true, t), TsAction::None); // healthy resets the ladder
        for _ in 0..2 {
            p.check(false, true, t);
        }
        assert_eq!(p.check(false, true, t), TsAction::Rebind);
    }

    #[test]
    fn tailscaled_actions_wait_for_a_green_mihomo_plane() {
        let t = Instant::now();
        let mut p = TsPlane::new(1, 900 * S);
        assert_eq!(p.check(false, false, t), TsAction::Deferred);
        assert_eq!(p.check(false, true, t), TsAction::Rebind);
    }

    #[test]
    fn node_health_rules() {
        assert!(!node_bad(&[Some(204), Some(200)]));
        assert!(!node_bad(&[Some(204), None])); // one endpoint down: endpoint problem
        assert!(!node_bad(&[Some(301), Some(500)]));
        assert!(node_bad(&[None, None]));
        assert!(node_bad(&[Some(502), None]));
        assert!(node_bad(&[Some(204), Some(451)])); // geo block on either endpoint
        assert!(node_bad(&[Some(403), Some(200)]));
    }

    #[test]
    fn slow_answers_count_as_no_answer() {
        // a degraded node never hard-fails a generate_204 — it is just slow. Its answer must
        // count as no answer, or it stays primary forever.
        assert_eq!(live(Some((204, 300)), 1500), Some(204));
        assert_eq!(live(Some((204, 1500)), 1500), Some(204)); // at the budget: still fine
        assert_eq!(live(Some((204, 3000)), 1500), None); // 3 s node: dead for failover purposes
        assert_eq!(live(Some((451, 3000)), 1500), None);
        assert_eq!(live(None, 1500), None);
        // both endpoints slow -> node bad, failover walks off it; one fast endpoint -> not bad
        let slow = [live(Some((204, 2800)), 1500), live(Some((200, 2500)), 1500)];
        assert!(node_bad(&slow));
        let mixed = [live(Some((204, 2800)), 1500), live(Some((200, 400)), 1500)];
        assert!(!node_bad(&mixed));
    }

    #[test]
    fn failover_switches_on_block_and_fails_back_after_hysteresis() {
        let t = Instant::now();
        let b = |s: &str| s.to_string();
        let mut f = Failover::new(b("main"), b("main"), vec![b("b1"), b("b2")], 2, 30 * S);
        let blocked = [Some(204), Some(451)];
        let good = [Some(204), Some(200)];
        assert_eq!(f.tick(&blocked, None, t), FoAction::None);
        assert_eq!(f.tick(&blocked, None, t + 5 * S), FoAction::Switch(b("b1")));
        // on b1, healthy; primary still blocked -> stay
        assert_eq!(f.tick(&good, Some(false), t + 10 * S), FoAction::None);
        // primary healthy from t+15; one bad primary check at t+30 restarts the window
        assert_eq!(f.tick(&good, Some(true), t + 15 * S), FoAction::None);
        assert_eq!(f.tick(&good, Some(false), t + 30 * S), FoAction::None);
        assert_eq!(f.tick(&good, Some(true), t + 35 * S), FoAction::None);
        assert_eq!(f.tick(&good, Some(true), t + 60 * S), FoAction::None);
        assert_eq!(f.tick(&good, Some(true), t + 65 * S), FoAction::Switch(b("main")));
        assert!(f.on_primary());
    }

    #[test]
    fn failover_walks_the_backups_and_wraps_on_the_last_one() {
        // primary and b1 dead, on b2 when b2 dies too: back to b1 (it may have recovered),
        // never a permanent `Exhausted` while an alternative exists.
        let t = Instant::now();
        let b = |s: &str| s.to_string();
        let mut f = Failover::new(b("main"), b("main"), vec![b("b1"), b("b2")], 1, 30 * S);
        let dead = [None, None];
        assert_eq!(f.tick(&dead, None, t), FoAction::Switch(b("b1")));
        assert_eq!(f.tick(&dead, Some(false), t + S), FoAction::Switch(b("b2")));
        assert_eq!(f.tick(&dead, Some(false), t + 2 * S), FoAction::Switch(b("b1")));
        assert_eq!(f.tick(&dead, Some(false), t + 3 * S), FoAction::Switch(b("b2")));
        assert_eq!(f.tick(&dead, Some(false), t + 4 * S), FoAction::Switch(b("b1")));
    }

    #[test]
    fn failover_single_backup_reports_exhausted_and_stays_on_it() {
        let t = Instant::now();
        let b = |s: &str| s.to_string();
        let mut f = Failover::new(b("main"), b("main"), vec![b("b1")], 1, 30 * S);
        let dead = [None, None];
        assert_eq!(f.tick(&dead, None, t), FoAction::Switch(b("b1")));
        assert_eq!(f.tick(&dead, Some(false), t + S), FoAction::Exhausted);
        assert_eq!(f.current, "b1");
        assert_eq!(f.tick(&dead, None, t + 2 * S), FoAction::Exhausted);
    }

    #[test]
    fn failover_comes_back_to_a_recovered_primary_at_once() {
        // v2 bug: on the last backup with the primary healthy again it returned `Exhausted`
        // on every tick and never looked at `primary_ok`: traffic stuck on a dead backup.
        let t = Instant::now();
        let b = |s: &str| s.to_string();
        let mut f = Failover::new(b("main"), b("main"), vec![b("b1")], 1, 30 * S);
        let dead = [None, None];
        assert_eq!(f.tick(&dead, None, t), FoAction::Switch(b("b1")));
        assert_eq!(f.tick(&dead, Some(false), t + S), FoAction::Exhausted);
        assert_eq!(f.tick(&dead, Some(true), t + 2 * S), FoAction::Switch(b("main")));
        assert!(f.on_primary());
        // the same on any backup, not only the last one
        let mut f = Failover::new(b("main"), b("main"), vec![b("b1"), b("b2")], 1, 30 * S);
        assert_eq!(f.tick(&dead, None, t), FoAction::Switch(b("b1")));
        assert_eq!(f.tick(&dead, Some(true), t + S), FoAction::Switch(b("main")));
    }

    #[test]
    fn failover_two_backups_walk_forward_while_the_primary_stays_blocked() {
        let t = Instant::now();
        let b = |s: &str| s.to_string();
        let mut f = Failover::new(b("main"), b("main"), vec![b("b1"), b("b2")], 1, 30 * S);
        let dead = [None, None];
        assert_eq!(f.tick(&dead, None, t), FoAction::Switch(b("b1")));
        assert_eq!(f.tick(&dead, Some(false), t + S), FoAction::Switch(b("b2")));
        assert_eq!(f.current, "b2");
    }

    #[test]
    fn failover_node_set_outside_the_backups_starts_at_the_first_backup() {
        let t = Instant::now();
        let b = |s: &str| s.to_string();
        // mihomo's group was switched by hand to a node gw-watch does not know
        let mut f = Failover::new(b("other"), b("main"), vec![b("b1"), b("b2")], 1, 30 * S);
        assert_eq!(f.tick(&[None, None], Some(false), t), FoAction::Switch(b("b1")));
    }

    #[test]
    fn failover_pause_forgets_the_episode() {
        let t = Instant::now();
        let b = |s: &str| s.to_string();
        let mut f = Failover::new(b("main"), b("main"), vec![b("b1")], 2, 30 * S);
        let dead = [None, None];
        assert_eq!(f.tick(&dead, None, t), FoAction::None); // streak 1 of 2
        assert!(f.pause());
        assert!(!f.pause()); // logged once
        assert!(f.resume());
        assert!(!f.resume());
        // the sample taken while mihomo was frozen does not count towards the next switch
        assert_eq!(f.tick(&dead, None, t + 20 * S), FoAction::None);
        assert_eq!(f.tick(&dead, None, t + 25 * S), FoAction::Switch(b("b1")));
        assert!(f.on_primary() || f.current == "b1");
    }

    #[test]
    fn failover_pause_drops_a_half_open_failback_window() {
        let t = Instant::now();
        let b = |s: &str| s.to_string();
        let mut f = Failover::new(b("b1"), b("main"), vec![b("b1")], 2, 30 * S);
        let good = [Some(204), Some(204)];
        assert_eq!(f.tick(&good, Some(true), t), FoAction::None); // window opens
        assert!(f.pause());
        assert!(f.resume());
        assert_eq!(f.tick(&good, Some(true), t + 20 * S), FoAction::None); // window restarts here
        assert_eq!(f.tick(&good, Some(true), t + 49 * S), FoAction::None);
        assert_eq!(f.tick(&good, Some(true), t + 50 * S), FoAction::Switch(b("main")));
    }

    #[test]
    fn failover_revert_keeps_the_real_node() {
        let t = Instant::now();
        let b = |s: &str| s.to_string();
        let mut f = Failover::new(b("main"), b("main"), vec![b("b1")], 1, 30 * S);
        let dead = [None, None];
        assert_eq!(f.tick(&dead, None, t), FoAction::Switch(b("b1")));
        f.revert(b("main")); // the API said no
        assert!(f.on_primary());
        assert_eq!(f.tick(&dead, Some(false), t + S), FoAction::Switch(b("b1")));
    }

    #[test]
    fn failover_one_bad_sample_is_not_enough() {
        let t = Instant::now();
        let b = |s: &str| s.to_string();
        let mut f = Failover::new(b("main"), b("main"), vec![b("b1")], 2, 30 * S);
        assert_eq!(f.tick(&[None, None], None, t), FoAction::None);
        assert_eq!(f.tick(&[Some(204), Some(204)], None, t + 5 * S), FoAction::None);
        assert_eq!(f.tick(&[None, None], None, t + 10 * S), FoAction::None);
        assert!(f.on_primary());
    }
}
