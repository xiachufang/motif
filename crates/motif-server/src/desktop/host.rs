use super::*;
use crate::ws::AppState;
use axum::{
    extract::{
        ws::{Message, WebSocket, WebSocketUpgrade},
        ConnectInfo, Query, State,
    },
    http::{HeaderMap, StatusCode},
    response::{IntoResponse, Response},
};
use base64::Engine;
#[path = "session.rs"]
mod session;
use serde::Deserialize;
pub(crate) use session::{control, Sessions};
use std::ffi::c_void;
use tokio::sync::mpsc;

unsafe extern "C" {
    fn motif_desktop_can_control() -> bool;
    fn motif_virtual_supported() -> bool;
    fn motif_desktop_open(
        display: u32,
        width: u32,
        height: u32,
        retina: bool,
        fps: u32,
        encoder: u32,
        mirror: bool,
        previous: *mut c_void,
    ) -> *mut c_void;
    fn motif_desktop_pointer(
        ctx: *mut c_void,
        out: *mut Pointer,
        input: u32,
        known: u32,
        caret: bool,
        bytes: *mut u8,
        capacity: usize,
    ) -> i32;
    fn motif_desktop_sent(ctx: *mut c_void, bytes: u32);
    fn motif_desktop_close(ctx: *mut c_void);
    fn motif_desktop_release_drag(ctx: *mut c_void);
    fn motif_desktop_poll(ctx: *mut c_void, dst: *mut u8, cap: usize, rate: i32) -> i32;
    fn motif_desktop_input(
        context: *mut c_void,
        action: i32,
        x: f64,
        y: f64,
        delta: i32,
        horizontal: i32,
        text: *const u16,
        count: usize,
    ) -> bool;
}
pub(crate) fn virtual_supported() -> bool {
    unsafe { motif_virtual_supported() }
}

// Numeric values are shared with MotifEncoder in desktop.m.
#[derive(Clone, Copy, Debug, Default, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
#[repr(u32)]
enum Encoder {
    #[default]
    #[serde(alias = "auto")]
    Bitrate = 0,
    Quality = 1,
    Original = 2,
}

#[derive(Clone, Copy)]
struct Source {
    display: u32,
    width: u32,
    height: u32,
    hidpi: bool,
    fps: u32,
    encoder: Encoder,
    mirror: bool,
}
impl Source {
    fn valid(self) -> bool {
        if !matches!(self.fps, 30 | 60 | 120) {
            return false;
        }
        if self.display != 0 {
            return self.width == 0 && self.height == 0 && !self.hidpi && !self.mirror;
        }
        // WindowServer supports narrower 1x portrait displays on iPhone.
        let min = if self.hidpi {
            960
        } else if self.height >= 768 {
            400
        } else {
            480
        };
        [self.width, self.height]
            .iter()
            .all(|n| (min..=2880).contains(n) && n % 2 == 0)
            && self.width * self.height <= 4_000_000
    }
    async fn open(self, previous: Option<Capture>) -> Result<Capture, &'static str> {
        // An in-flight blocking open can outlive cancellation. Hold the permit
        // through native cleanup so a new mirror cannot race the old restore.
        static DISPLAY: tokio::sync::Semaphore = tokio::sync::Semaphore::const_new(1);
        let permit = match &previous {
            Some(old) => old.3.clone(),
            None => {
                std::sync::Arc::new(DISPLAY.acquire().await.map_err(|_| "Display unavailable")?)
            }
        };
        // WindowServer can take several hundred milliseconds to publish a mode.
        tokio::task::spawn_blocking(move || {
            let prior = previous.as_ref().map_or(std::ptr::null_mut(), |c| c.0);
            let ctx = unsafe {
                motif_desktop_open(
                    self.display,
                    self.width,
                    self.height,
                    self.hidpi,
                    self.fps,
                    self.encoder as u32,
                    self.mirror,
                    prior,
                )
            };
            if ctx.is_null() {
                return Err(if self.mirror {
                    "Could not mirror all displays at this resolution. Check Screen Recording, disable existing mirroring, or choose Extend."
                } else if self.display == 0 {
                    "Virtual display unavailable. Check Screen Recording or try another size."
                } else {
                    "Check the display and Screen Recording permission on the Mac."
                });
            }
            Ok(Capture(ctx, self, false,permit))
        })
        .await
        .map_err(|_| "Could not configure display")?
    }
}
struct Capture(
    *mut c_void,
    Source,
    bool,
    std::sync::Arc<tokio::sync::SemaphorePermit<'static>>,
);
// Single task owns the retained Objective-C object; its callbacks synchronize
// with poll/stop. No native method requires the task to stay on one thread.
unsafe impl Send for Capture {}
impl Drop for Capture {
    fn drop(&mut self) {
        unsafe { motif_desktop_close(self.0) }
    }
}
#[derive(Deserialize)]
pub(crate) struct Request {
    desktop: Option<String>,
    token: Option<String>,
    display: u32,
    #[serde(default)]
    width: u32,
    #[serde(default)]
    height: u32,
    #[serde(default)]
    hidpi: bool,
    fps: Option<u32>,
    #[serde(default)]
    encoder: Encoder,
    #[serde(default)]
    mirror: bool,
}
#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "lowercase")]
enum Op {
    Cursor {
        #[serde(default)]
        caret: bool,
        #[serde(skip)]
        sink: Option<mpsc::WeakSender<crate::ws::OutMsg>>,
    },
    Orientation {
        landscape: bool,
    },
    Ack {
        seq: u32,
    },
    Tap {
        x: f64,
        y: f64,
    },
    Scroll {
        x: f64,
        y: f64,
        dy: i32,
        #[serde(default)]
        dx: i32,
    },
    Move {
        x: f64,
        y: f64,
    },
    Right {
        x: f64,
        y: f64,
    },
    Down {
        x: f64,
        y: f64,
    },
    Drag {
        x: f64,
        y: f64,
    },
    Up {
        x: f64,
        y: f64,
    },
    Key {
        key: String,
        #[serde(default)]
        modifiers: u8,
    },
    Text {
        text: String,
    },
    Enter,
    Backspace,
    #[serde(skip)]
    ReleaseDrag,
    Stop,
}
#[derive(Deserialize)]
struct Control {
    stream: String,
    #[serde(default)]
    pointer: u32,
    #[serde(flatten)]
    op: Op,
}
pub(crate) async fn upgrade(
    State(state): State<AppState>,
    ConnectInfo(peer): ConnectInfo<motif_net::PeerAddr>,
    headers: HeaderMap,
    Query(q): Query<Request>,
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
    let source = Source {
        display: q.display,
        width: q.width,
        height: q.height,
        hidpi: q.hidpi,
        fps: q.fps.unwrap_or(30),
        encoder: q.encoder,
        mirror: q.mirror,
    };
    if !source.valid() || (source.display == 0 && !virtual_supported()) {
        return StatusCode::BAD_REQUEST.into_response();
    }
    let Some((session, rx)) = q
        .desktop
        .as_deref()
        .and_then(|key| state.capture.sessions.claim(key))
    else {
        return StatusCode::CONFLICT.into_response();
    };
    // Dropping the upgrade or video connection releases this session, including
    // when a client quits during display creation or a blocked video write.
    let guard = session.ended.clone().drop_guard();
    ws.max_message_size(1024).on_upgrade(move |mut socket| async move {
        let _guard = guard;
        let valid = || !session.ended.is_cancelled();
        let result = tokio::select! {
            _ = session.ended.cancelled() => return,
            result = serve(&mut socket, source, &session.stream, rx, valid, local_peer(peer.0.ip())) => result,
        };
        if let Err(reason) = result {
            let _ = tokio::time::timeout(Duration::from_secs(1), socket.send(Message::Text(reason.into()))).await;
        }
    })
}
// Low byte is the Mac virtual key code. Bits 8..11 carry Command, Shift,
// Option and Control for one down/up pair. Never keep modifiers held.
fn chord(key: &str, modifiers: u8) -> Option<i32> {
    if modifiers > 15 {
        return None;
    }
    let code = shortcut(key)?;
    Some(code | (i32::from(modifiers) << 8))
}

fn shortcut(key: &str) -> Option<i32> {
    Some(match key {
        "enter" => 36,
        "backspace" => 51,
        "space" => 49,
        "home" => 115,
        "end" => 119,
        "pageup" => 116,
        "pagedown" => 121,
        "delete" => 117,
        "esc" => 53,
        "tab" => 48,
        "left" => 123,
        "right" => 124,
        "down" => 125,
        "up" => 126,
        "copy" => 256 + 8,
        "paste" => 256 + 9,
        "cut" => 256 + 7,
        "undo" => 256 + 6,
        "selectall" => 256,
        "find" => 256 + 3,
        "save" => 256 + 1,
        "switch" => 256 + 48,
        _ if key.len() == 1 => {
            // ANSI key positions in A-Z and 0-9 order.
            let keys = b"abcdefghijklmnopqrstuvwxyz0123456789";
            let codes = [
                0, 11, 8, 2, 14, 3, 5, 4, 34, 38, 40, 37, 46, 45, 31, 35, 12, 15, 1, 17, 32, 9, 13,
                7, 16, 6, 29, 18, 19, 20, 21, 23, 22, 26, 28, 25,
            ];
            codes[keys.iter().position(|&k| k == key.as_bytes()[0])?]
        }
        _ => return None,
    })
}
fn input(capture: &mut Capture, op: Op) -> bool {
    let mut horizontal = 0;
    let (kind, x, y, delta, text) = match op {
        Op::Tap { x, y } => (1, x, y, 0, vec![]),
        Op::Scroll { x, y, dy, dx } => {
            horizontal = dx.clamp(-1200, 1200);
            (2, x, y, dy.clamp(-1200, 1200), vec![])
        }
        Op::Move { x, y } => (6, x, y, 0, vec![]),
        Op::Right { x, y } => (7, x, y, 0, vec![]),
        Op::Down { x, y } => (8, x, y, 0, vec![]),
        Op::Drag { x, y } => (9, x, y, 0, vec![]),
        Op::Up { x, y } => (10, x, y, 0, vec![]),
        Op::Key { key, modifiers } => match chord(&key, modifiers) {
            Some(code) => (11, 0., 0., code, vec![]),
            None => return false,
        },
        Op::Text { text } => (3, 0., 0., 0, text.encode_utf16().collect()),
        Op::Enter => (4, 0., 0., 0, vec![]),
        Op::Backspace => (5, 0., 0., 0, vec![]),
        _ => return false,
    };
    if !(0.0..=1.0).contains(&x) || !(0.0..=1.0).contains(&y) || text.len() > 20 {
        return false;
    }
    unsafe {
        motif_desktop_input(
            capture.0,
            kind,
            x,
            y,
            delta,
            horizontal,
            text.as_ptr(),
            text.len(),
        )
    }
}

#[repr(C)]
#[derive(Default, Copy, Clone, PartialEq)]
struct Pointer {
    x: f64,
    y: f64,
    width: f64,
    height: f64,
    hot_x: f64,
    hot_y: f64,
    caret_top: f64,
    caret_bottom: f64,
    input: u32,
    shape: u32,
    visible: bool,
    keyboard: i8,
}

#[derive(Default)]
struct CursorFeedback {
    caret: bool,
    sink: Option<mpsc::WeakSender<crate::ws::OutMsg>>,
    last: Option<Pointer>,
    input: u32,
    known: u32,
    png: Vec<u8>,
}

impl CursorFeedback {
    fn sample(&mut self, capture: &Capture, stream: &str) {
        let Some(out) = self.sink.as_ref().and_then(|weak| weak.upgrade()) else {
            return;
        };
        // Never queue a trail of positions or displace RPCs. On the next poll
        // we retry the latest snapshot, including any unsent shape change.
        if out.capacity() != out.max_capacity() {
            return;
        }
        self.png.resize(32768, 0);
        let mut p = Pointer::default();
        let n = unsafe {
            motif_desktop_pointer(
                capture.0,
                &mut p,
                self.input,
                self.known,
                self.caret,
                self.png.as_mut_ptr(),
                self.png.len(),
            )
        };
        if n >= 0 {
            self.publish(&out, stream, p, n as usize);
        }
    }

    fn publish(
        &mut self,
        out: &mpsc::Sender<crate::ws::OutMsg>,
        stream: &str,
        p: Pointer,
        n: usize,
    ) {
        if self.last == Some(p) {
            return;
        }
        let mut state = serde_json::json!({"stream":stream,"input":p.input,"visible":p.visible,
            "x":p.x,"y":p.y});
        if self.caret && p.keyboard != 0 {
            state["editable"] = (p.keyboard > 0).into();
        }
        if self.caret && p.caret_bottom > p.caret_top {
            state["caret"] = serde_json::json!([p.caret_top, p.caret_bottom]);
        }
        if p.visible
            && (self.known != p.shape
                || self.last.is_none()
                || self.last.is_some_and(|v| {
                    !v.visible
                        || (v.hot_x, v.hot_y, v.width, v.height)
                            != (p.hot_x, p.hot_y, p.width, p.height)
                }))
        {
            state["shape"] = p.shape.into();
            state["size"] = serde_json::json!([p.width, p.height, p.hot_x, p.hot_y]);
            if n > 0 {
                state["png"] = base64::engine::general_purpose::STANDARD
                    .encode(&self.png[..n])
                    .into();
            }
        }
        let text = format!("cursor:{state}");
        if out
            .try_send(crate::ws::OutMsg {
                size: text.len(),
                msg: Message::Text(text.into()),
                tag: "desktop.cursor".into(),
                enqueued_at: Instant::now(),
            })
            .is_ok()
        {
            self.last = Some(p);
            if p.visible {
                self.known = p.shape;
            }
        }
    }
}

async fn serve(
    socket: &mut WebSocket,
    source: Source,
    stream: &str,
    mut rx: mpsc::Receiver<(Op, u32)>,
    valid: impl Fn() -> bool,
    local: bool,
) -> Result<(), &'static str> {
    if !valid() {
        return Ok(());
    }
    let mut capture = source.open(None).await?;
    if !valid() {
        return Ok(());
    }
    let view_only = !unsafe { motif_desktop_can_control() };
    socket
        .send(Message::Text(
            serde_json::json!({"stream":stream,"input":2,"chords":!view_only,"caret":!view_only,"keyboardFocus":!view_only,"viewOnly":view_only})
                .to_string()
                .into(),
        ))
        .await
        .map_err(|_| "Video connection closed")?;
    let mut cursor = CursorFeedback::default();
    let handle = |op: Option<(Op, u32)>,
                  flow: &mut Flow,
                  capture: &mut Capture,
                  cursor: &mut CursorFeedback| {
        if !valid() {
            return Ok(false);
        }
        let Some((op, pointer)) = op else {
            return Ok(false);
        };
        match op {
            Op::Cursor { sink, caret } => {
                cursor.caret = caret;
                cursor.sink = sink;
                cursor.known = 0;
                cursor.last = None;
            }
            Op::Stop => return Ok(false),
            Op::ReleaseDrag => unsafe { motif_desktop_release_drag(capture.0) },
            Op::Ack { seq } => flow.ack(seq, Instant::now()),
            Op::Orientation { landscape } => {
                let src = capture.1;
                capture.2 = !src.mirror
                    && src.display == 0
                    && src.width != src.height
                    && landscape != (src.width > src.height);
            }
            _ if view_only || capture.2 => {}
            event => {
                cursor.input = cursor.input.max(pointer);
                if !input(capture, event) {
                    return Err(
                        "Enable Accessibility for Motif on the Mac to control this display.",
                    );
                }
            }
        }
        Ok(true)
    };
    let start = Instant::now();
    let mut flow = Flow::new(start, local, capture.1.fps);
    // Each frame needs separate submission and completion polls.
    let poll_ms = if local {
        2
    } else {
        240 / u64::from(capture.1.fps)
    };
    let mut tick = tokio::time::interval(Duration::from_millis(poll_ms));
    tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    let mut last_rotation = Instant::now();
    let mut cursor_tick = tokio::time::interval(Duration::from_millis(33));
    cursor_tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
    let mut data = vec![0u8; 4 * 1024 * 1024 + 4];
    loop {
        tokio::select! {
            inbound=socket.recv()=>match inbound{
                Some(Ok(Message::Ping(_)|Message::Pong(_)))=>continue,
                _=>break,
            },
            op=rx.recv()=>if !handle(op,&mut flow,&mut capture,&mut cursor)?{break},
            _=cursor_tick.tick(), if cursor.sink.is_some() => {
                if !valid() {break}
                cursor.sample(&capture, stream);
            },
            _=tick.tick()=>{
                let now=Instant::now();
                if !valid(){break}
                if flow.last_ack.elapsed()>Duration::from_secs(15) ||
                    flow.frames.front().is_some_and(|f|f.2.elapsed()>Duration::from_secs(15)) {
                    return Err("Desktop timed out. Reconnect to resume.")
                }
                // Poll even without new capture callbacks: the last raw surface
                // must drain when credit returns after the screen becomes idle.
                let rate=if capture.2 {-1} else if flow.ready(){flow.budget as i32}else{0};
                let len=unsafe{motif_desktop_poll(capture.0,data[4..].as_mut_ptr(),data.len()-4,rate)};
                match len {
                    0=>continue,
                    -5=>{
                        if !flow.frames.is_empty() || last_rotation.elapsed()<Duration::from_millis(750){continue}
                        let mut src=capture.1;
                        std::mem::swap(&mut src.width,&mut src.height);
                        capture=src.open(Some(capture)).await?;
                        cursor.known=0; cursor.last=None;
                        last_rotation=Instant::now();
                        continue;
                    },
                    -1=>return Err("Screen capture stopped. Check Screen Recording and the selected display."),
                    -2=>return Err("Hardware HEVC encoder unavailable."),
                    n if n<0=>return Err("HEVC encoding failed."),
                    _=>{}
                }
                let size=len as usize+4;
                let seq=flow.commit(size,now);
                data[..4].copy_from_slice(&seq.to_be_bytes());
                let msg=Message::Binary(bytes::Bytes::copy_from_slice(&data[..size]));
                // Keep handling input while the independent video writer stalls.
                // Pin the send so servicing events never restarts a partial write.
                let write=tokio::time::timeout(Duration::from_secs(10),socket.send(msg));
                tokio::pin!(write);
                loop {
                    tokio::select! {
                        result=&mut write=>match result {
                            Ok(Ok(()))=>{
                                // TailVision measures sender service time. Decoder ACKs
                                // remain independent and grant credit via Flow.
                                unsafe { motif_desktop_sent(capture.0, size as u32) };
                                break;
                            },
                            _=>return Ok(()),
                        },
                        _=cursor_tick.tick(), if cursor.sink.is_some() => {
                            if !valid() {return Ok(())}
                            cursor.sample(&capture, stream);
                        },
                        op=rx.recv()=>if !handle(op,&mut flow,&mut capture,&mut cursor)?{return Ok(())},
                    }
                }
            }
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn keyboard_chords_are_bounded_and_legacy_keys_work() {
        assert_eq!(chord("c", 1), chord("copy", 0));
        assert_eq!(chord("tab", 1), chord("switch", 0));
        assert_eq!(chord("z", 3), Some(768 + 6));
        assert_eq!(chord("left", 12), Some(3072 + 123));
        assert_eq!(chord("0", 0), Some(29));
        assert_eq!(chord("esc", 16), None);
        assert_eq!(chord("unknown", 0), None);
        let op: Op = serde_json::from_str(r#"{"op":"key","key":"save"}"#).unwrap();
        assert!(matches!(op, Op::Key { modifiers: 0, .. }));
    }

    #[test]
    fn desktop_encoder_names_and_legacy_default() {
        let mut query = serde_json::json!({"desktop":"s","display":1});
        let parse = |q| serde_json::from_value::<Request>(q).map(|r| r.encoder);
        assert_eq!(parse(query.clone()).unwrap(), Encoder::Bitrate);
        for (name, expected) in [
            ("auto", Encoder::Bitrate),
            ("quality", Encoder::Quality),
            ("bitrate", Encoder::Bitrate),
            ("original", Encoder::Original),
        ] {
            query["encoder"] = name.into();
            assert_eq!(parse(query.clone()).unwrap(), expected);
        }
        query["encoder"] = "unknown".into();
        assert!(parse(query).is_err());
    }
    #[test]
    fn validate_display_request() {
        let mut src = Source {
            display: 0,
            width: 1320,
            height: 2868,
            hidpi: true,
            fps: 60,
            encoder: Encoder::Bitrate,
            mirror: false,
        };
        assert!(Source {
            mirror: true,
            ..src
        }
        .valid());
        assert!(!Source {
            display: 1,
            width: 0,
            height: 0,
            hidpi: false,
            fps: 60,
            encoder: Encoder::Original,
            mirror: true
        }
        .valid());
        for fps in [0, 1, 59, 121, u32::MAX] {
            assert!(!Source { fps, ..src }.valid());
        }
        for fps in [30, 60, 120] {
            assert!(Source { fps, ..src }.valid());
            assert!(Source {
                display: 1,
                width: 0,
                height: 0,
                hidpi: false,
                mirror: false,
                encoder: Encoder::Bitrate,
                fps,
            }
            .valid());
        }
        assert!(src.valid());
        src.display = 1;
        assert!(!src.valid());
        src.display = 0;
        for width in [0, 400, 1319, 2000, u32::MAX] {
            src.width = width;
            assert!(!src.valid());
        }
        src.width = 880;
        src.height = 1912;
        assert!(!src.valid());
        src.hidpi = false;
        assert!(src.valid());
        for (width, height) in [(400, 768), (440, 860), (832, 480)] {
            assert!(Source {
                width,
                height,
                ..src
            }
            .valid());
        }
        for (width, height) in [(398, 860), (440, 766), (832, 420), (441, 860)] {
            assert!(!Source {
                width,
                height,
                ..src
            }
            .valid());
        }
    }
    #[test]
    fn cursor_deduplicates_idle_samples_and_retries_a_blocked_shape() {
        let (out, mut rx) = mpsc::channel(1);
        let mut cursor = CursorFeedback {
            png: vec![1, 2, 3],
            ..Default::default()
        };
        let mut p = Pointer {
            visible: true,
            shape: 1,
            input: 5,
            width: 20.,
            height: 18.,
            ..Default::default()
        };
        cursor.publish(&out, "test", p, 3);
        let decode = |msg: crate::ws::OutMsg| -> serde_json::Value {
            let Message::Text(text) = msg.msg else {
                panic!("expected text")
            };
            serde_json::from_str(text.strip_prefix("cursor:").unwrap()).unwrap()
        };
        let first = decode(rx.try_recv().unwrap());
        assert_eq!(first["png"], "AQID");
        assert_eq!(first["input"], 5);
        cursor.publish(&out, "test", p, 0);
        assert!(rx.try_recv().is_err());
        p.x = 0.35;
        cursor.publish(&out, "test", p, 0);
        p.shape = 2;
        cursor.publish(&out, "test", p, 3);
        assert_eq!(cursor.known, 1);
        let moved = decode(rx.try_recv().unwrap());
        assert!(moved.get("png").is_none());
        assert_eq!(moved["x"], 0.35);
        cursor.publish(&out, "test", p, 3);
        assert_eq!(decode(rx.try_recv().unwrap())["shape"], 2);
        p.visible = false;
        cursor.publish(&out, "test", p, 0);
        assert_eq!(decode(rx.try_recv().unwrap())["visible"], false);
        cursor.caret = true;
        for (keyboard, editable) in [(1, true), (-1, false)] {
            p.keyboard = keyboard;
            cursor.publish(&out, "test", p, 0);
            assert_eq!(decode(rx.try_recv().unwrap())["editable"], editable);
        }
        p.keyboard = 0;
        p.caret_top = 0.7;
        p.caret_bottom = 0.75;
        cursor.publish(&out, "test", p, 0);
        assert_eq!(
            decode(rx.try_recv().unwrap())["caret"],
            serde_json::json!([0.7, 0.75])
        );
        p.caret_top = 0.;
        p.caret_bottom = 0.;
        cursor.publish(&out, "test", p, 0);
        assert!(decode(rx.try_recv().unwrap()).get("caret").is_none());
    }
}
