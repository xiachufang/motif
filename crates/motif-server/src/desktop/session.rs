//! A desktop has no shell, workspace, or Terminal attachment. Both sockets
//! authenticate to the server. Only the initiating control socket receives
//! the random capability used to claim video or replace a lost control socket.
use super::{Control, Op};
use crate::ws::{AppState, OutMsg};
use axum::{
    extract::{
        ws::{Message, WebSocket, WebSocketUpgrade},
        Query, State,
    },
    http::{HeaderMap, StatusCode},
    response::{IntoResponse, Response},
};
use parking_lot::Mutex;
use serde::Deserialize;
use std::{
    sync::{Arc, Weak},
    time::Duration,
};
use tokio::sync::mpsc;
use tokio_util::sync::CancellationToken;

type Input = (Op, u32);
const GRACE: Duration = Duration::from_secs(6);
const OPEN_TIMEOUT: Duration = Duration::from_secs(12);

#[derive(Default)]
pub(crate) struct Sessions {
    current: Mutex<Weak<Session>>,
    pub(crate) shutdown: CancellationToken,
}

pub(super) struct Session {
    key: String,
    pub stream: String,
    pub ended: CancellationToken,
    control: Mutex<u64>,
    tx: mpsc::Sender<Input>,
    video: Mutex<Option<mpsc::Receiver<Input>>>,
}

impl Sessions {
    fn connect(
        &self,
        resume: Option<&str>,
        replace: Option<&str>,
    ) -> Result<(Arc<Session>, u64), StatusCode> {
        let mut slot = self.current.lock();
        if let Some(session) = slot.upgrade().filter(|s| !s.ended.is_cancelled()) {
            // A new video generation may supersede its own half-open stream.
            // An unrelated viewer cannot evict the active desktop.
            if resume.is_none() && replace == Some(session.key.as_str()) {
                session.ended.cancel();
            } else {
                if resume != Some(session.key.as_str()) {
                    return Err(StatusCode::CONFLICT);
                }
                let mut owner = session.control.lock();
                if session.ended.is_cancelled() {
                    return Err(StatusCode::CONFLICT);
                }
                session.release_drag();
                *owner += 1;
                return Ok((session.clone(), *owner));
            }
        }
        if resume.is_some() || self.shutdown.is_cancelled() {
            return Err(StatusCode::CONFLICT);
        }
        let (tx, rx) = mpsc::channel(64);
        let session = Arc::new(Session {
            key: crate::auth::generate_token(),
            stream: ulid::Ulid::new().to_string(),
            ended: self.shutdown.child_token(),
            control: Mutex::new(1),
            tx,
            video: Mutex::new(Some(rx)),
        });
        *slot = Arc::downgrade(&session);
        Ok((session, 1))
    }

    pub(super) fn claim(&self, key: &str) -> Option<(Arc<Session>, mpsc::Receiver<Input>)> {
        let session = self.current.lock().upgrade()?;
        if session.key != key || session.ended.is_cancelled() {
            return None;
        }
        let rx = session.video.lock().take()?;
        Some((session, rx))
    }
}

impl Session {
    fn release_drag(&self) {
        if self.tx.try_send((Op::ReleaseDrag, 0)).is_err() {
            self.ended.cancel();
        }
    }

    fn expire(&self, owner: u64) {
        let generation = self.control.lock();
        if *generation == owner {
            self.ended.cancel();
        }
    }

    fn input(&self, owner: u64, json: &str, out: &mpsc::Sender<OutMsg>) {
        let Ok(mut msg) = serde_json::from_str::<Control>(json) else {
            return;
        };
        let generation = self.control.lock();
        if *generation != owner || self.ended.is_cancelled() || self.stream != msg.stream {
            return;
        }
        if let Op::Cursor { sink, .. } = &mut msg.op {
            *sink = Some(out.downgrade());
        }
        // A stop cannot sit behind a stalled video write or a full input queue.
        if matches!(msg.op, Op::Stop) || self.tx.try_send((msg.op, msg.pointer)).is_err() {
            self.ended.cancel();
        }
    }

    async fn run(&self, owner: u64, mut ws: WebSocket) {
        let hello = serde_json::json!({"desktop":self.key,"stream":self.stream});
        let (out, mut feedback) = mpsc::channel::<OutMsg>(2);
        let mut next = Some(Message::Text(hello.to_string().into()));
        let mut idle = tokio::time::interval(Duration::from_secs(1));
        let mut last = tokio::time::Instant::now();
        loop {
            if let Some(msg) = next.take() {
                if !matches!(
                    tokio::time::timeout(Duration::from_secs(2), ws.send(msg)).await,
                    Ok(Ok(()))
                ) {
                    return;
                }
            }
            tokio::select! {
                _ = self.ended.cancelled() => return,
                _ = idle.tick() => {
                    if *self.control.lock() != owner || last.elapsed() > OPEN_TIMEOUT { return; }
                }
                Some(packet) = feedback.recv() => next = Some(packet.msg),
                frame = ws.recv() => {
                    if *self.control.lock() != owner { return; }
                    match frame {
                        Some(Ok(Message::Text(text))) => {
                            last = tokio::time::Instant::now();
                            if text == "ping" {
                                next = Some(Message::Text("pong".into()));
                            } else {
                                self.input(owner, &text, &out);
                            }
                        }
                        Some(Ok(Message::Ping(_) | Message::Pong(_))) => (),
                        _ => return,
                    }
                }
            }
        }
    }
}

#[derive(Deserialize)]
pub(crate) struct ControlQuery {
    token: Option<String>,
    resume: Option<String>,
    replace: Option<String>,
}

pub(crate) async fn control(
    State(state): State<AppState>,
    headers: HeaderMap,
    Query(q): Query<ControlQuery>,
    ws: WebSocketUpgrade,
) -> Response {
    if !state
        .auth
        .verify_header_or_query(&headers, q.token.as_deref())
    {
        return StatusCode::UNAUTHORIZED.into_response();
    }
    if !state.capture.desktop {
        return StatusCode::FORBIDDEN.into_response();
    }
    let Ok((session, owner)) = state
        .capture
        .sessions
        .connect(q.resume.as_deref(), q.replace.as_deref())
    else {
        return StatusCode::CONFLICT.into_response();
    };
    if owner == 1 {
        let weak = Arc::downgrade(&session);
        tokio::spawn(async move {
            tokio::time::sleep(OPEN_TIMEOUT).await;
            if let Some(s) = weak.upgrade() {
                if s.video.lock().is_some() {
                    s.ended.cancel()
                }
            }
        });
    }
    ws.max_message_size(2048)
        .on_upgrade(move |socket| async move {
            session.run(owner, socket).await;
            {
                let generation = session.control.lock();
                if *generation != owner || session.ended.is_cancelled() {
                    return;
                }
                session.release_drag();
            }
            tokio::select! {
                _ = session.ended.cancelled() => (),
                _ = tokio::time::sleep(GRACE) => session.expire(owner),
            }
        })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn only_owner_can_replace_half_open_video() {
        let registry = Sessions::default();
        let (s, _) = registry.connect(None, None).unwrap();
        assert!(registry.connect(None, Some("wrong")).is_err());
        let (new, _) = registry.connect(None, Some(&s.key)).unwrap();
        assert!(s.ended.is_cancelled());
        assert!(registry.claim(&s.key).is_none());
        assert!(registry.claim(&new.key).is_some());
        registry.shutdown.cancel();
        assert!(new.ended.is_cancelled());
    }

    #[test]
    fn isolated_single_use_video_and_control_recovery() {
        let registry = Sessions::default();
        let (s, first) = registry.connect(None, None).unwrap();
        assert!(registry.claim("terminal-id").is_none());
        assert!(Sessions::default().claim(&s.key).is_none());
        let (_, mut rx) = registry.claim(&s.key).unwrap();
        assert!(registry.claim(&s.key).is_none());
        assert!(registry.connect(None, None).is_err());
        assert!(registry.connect(Some("wrong"), None).is_err());
        let (_, second) = registry.connect(Some(&s.key), None).unwrap();
        assert!(matches!(rx.try_recv(), Ok((Op::ReleaseDrag, 0))));
        s.expire(first);
        let (out, _) = mpsc::channel(1);
        let ack = serde_json::json!({"op":"ack","seq":3,"stream":s.stream}).to_string();
        s.input(first, &ack, &out);
        s.input(second, r#"{"op":"stop","stream":"stale"}"#, &out);
        assert!(rx.try_recv().is_err());
        s.input(second, &ack, &out);
        assert!(matches!(rx.try_recv(), Ok((Op::Ack { seq: 3 }, 0))));
        s.expire(second);
        assert!(s.ended.is_cancelled());
        assert!(registry.connect(Some(&s.key), None).is_err());
        let (new, owner) = registry.connect(None, None).unwrap();
        new.input(
            owner,
            &serde_json::json!({"op":"stop","stream":new.stream}).to_string(),
            &out,
        );
        assert!(new.ended.is_cancelled());
    }
}
