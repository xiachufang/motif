//! The only discardable frame is the raw surface waiting in desktop.m.
//! A submitted frame either reaches the decoder in order or ends the stream.
use std::collections::VecDeque;
use std::time::{Duration, Instant};

#[cfg(all(target_os = "macos", feature = "screen-capture"))]
mod host;
#[cfg(all(target_os = "macos", feature = "screen-capture"))]
pub(crate) use host::{control, upgrade, virtual_supported, Sessions};

// Encoder quality targets only. Transmission is clocked by decoder credit.
const BITS_PER_FRAME: u32 = 200_000;
const REMOTE_START: u32 = 2_000_000;
const FLOOR: u32 = 400_000;
const MAX_BYTES: usize = 192 * 1024;
const WINDOW: usize = 3;
// RZV connections have an unspecified peer address. Never take a route hint
// from a query parameter or a forwarded HTTP header.
fn local_peer(ip: std::net::IpAddr) -> bool {
    match ip.to_canonical() {
        std::net::IpAddr::V4(v4) => v4.is_private() || v4.is_loopback() || v4.is_link_local(),
        std::net::IpAddr::V6(v6) => {
            v6.is_loopback() || v6.is_unicast_link_local() || v6.is_unique_local()
        }
    }
}

struct Flow {
    local: bool,
    last_cut: Option<Instant>,
    frames: VecDeque<(u32, usize, Instant)>,
    seq: u32,
    budget: u32,
    quality_target: u32,
    last_ack: Instant,
}
impl Flow {
    fn new(now: Instant, local: bool, fps: u32) -> Self {
        let quality_target = BITS_PER_FRAME * fps;
        Self {
            local,
            last_cut: None,
            frames: VecDeque::new(),
            seq: 0,
            budget: if local { quality_target } else { REMOTE_START },
            quality_target,
            last_ack: now,
        }
    }
    fn ready(&self) -> bool {
        // Limit remote bursts to roughly 60 ms of payload at the current
        // target. Always allow one frame after the previous one is ACKed.
        let credit = if self.local {
            MAX_BYTES
        } else {
            (self.budget as usize / 8 * 60 / 1000).clamp(24 * 1024, MAX_BYTES)
        };
        self.frames.len() < (if self.local { 2 } else { WINDOW })
            && self.frames.iter().map(|f| f.1).sum::<usize>() < credit
    }
    fn commit(&mut self, size: usize, now: Instant) -> u32 {
        self.seq += 1;
        self.frames.push_back((self.seq, size, now));
        self.seq
    }
    fn ack(&mut self, id: u32, now: Instant) {
        if id == 0 || id > self.seq {
            return;
        }
        // Idle displays still receive the periodic decoded watermark.
        self.last_ack = now;
        let mut delay = None;
        while self.frames.front().is_some_and(|f| f.0 <= id) {
            let (_, _, sent) = self.frames.pop_front().unwrap();
            delay = Some(now.duration_since(sent));
        }
        if let Some(d) = delay {
            let (fast, slow) = if self.local { (30, 55) } else { (100, 180) };
            if d > Duration::from_millis(slow)
                && self
                    .last_cut
                    .is_none_or(|last| now.duration_since(last) >= Duration::from_millis(100))
            {
                self.budget = (self.budget * 3 / 4).max(FLOOR);
                self.last_cut = Some(now);
            } else if d < Duration::from_millis(fast) {
                let step = if self.local { 150_000 } else { 50_000 };
                self.budget = (self.budget + step).min(self.quality_target);
            }
        }
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn direct_link_waits_for_credit_without_post_ack_sleep() {
        let start = Instant::now();
        let mut f = Flow::new(start, true, 60);
        f.commit(MAX_BYTES, start);
        assert!(!f.ready());
        let t = start + Duration::from_millis(12);
        f.ack(1, t);
        assert!(f.ready());
        f.commit(512, t);
        f.commit(512, t);
        assert!(!f.ready());
        let slow = t + Duration::from_millis(90);
        f.ack(2, slow);
        let reduced = f.budget;
        assert!(reduced < f.quality_target);
        f.ack(3, slow);
        assert_eq!(f.budget, reduced);
        assert!(f.ready());
    }

    #[test]
    fn relay_and_unknown_routes_use_conservative_start() {
        for ip in ["0.0.0.0", "::", "100.64.1.2", "203.0.113.1"] {
            assert!(!local_peer(ip.parse().unwrap()));
        }
        for ip in ["192.168.1.3", "10.1.2.3", "::ffff:192.168.1.3", "::1"] {
            assert!(local_peer(ip.parse().unwrap()));
        }
    }

    #[test]
    fn cumulative_credit_never_skips_unsubmitted_frames() {
        let t = Instant::now();
        let mut f = Flow::new(t, false, 60);
        for _ in 0..WINDOW {
            f.commit(100, t);
        }
        let later = t + Duration::from_millis(220);
        f.ack(4, later);
        assert!(!f.ready());
        f.ack(2, later);
        assert!(f.ready());
        assert_eq!(f.frames.front().unwrap().0, 3);
        let rate = f.budget;
        assert!(rate < REMOTE_START);
        f.ack(1, later);
        assert_eq!(f.budget, rate);
        f.ack(3, later);
        assert!(f.frames.is_empty());
    }
    #[test]
    fn relay_recovers_immediately_and_can_grow_past_three_mbps() {
        let mut now = Instant::now();
        let mut f = Flow::new(now, false, 60);
        for _ in 0..30 {
            assert!(f.ready());
            let id = f.commit(MAX_BYTES, now);
            assert!(!f.ready());
            now += Duration::from_millis(60);
            f.ack(id, now);
        }
        assert!(f.ready());
        assert!(f.budget > 3_000_000);
    }
}
