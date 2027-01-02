# Mac desktop control from iPhone

Use a Mac running macOS 12.3 or newer with ScreenCaptureKit and hardware
HEVC encoding. The iOS app requires hardware HEVC decoding. You can stream
an existing display directly or create a temporary virtual display. Only
virtual **Mirror** mode reconfigures the Mac’s physical displays.

1. Open **Server → Mac permissions** on the Mac. New Mac installations enable
   **Settings → Services → Remote Desktop** by default. Existing settings are
   preserved. Without Accessibility, connections are view-only. Reconnect after
   granting access to enable control. For standalone motifd built with the
   `screen-capture` feature, pass `--allow-remote-desktop`.
2. In macOS Privacy & Security, grant Screen Recording to the hosting app
   and Accessibility for input. Restart the hosting app if macOS requests it.
3. Open **Remote Desktop** under the server. For a physical display, set the
   FPS limit beside **Displays** and tap the display. For a virtual display,
   set the frame rate alongside orientation and resolution. The two limits
   are saved separately.
4. The entire desktop fits inside the phone’s safe area. Pinch to zoom in
   and tap **Fit** to return to the full desktop.
5. In landscape on iPhone, the keyboard, input mode and shortcut buttons
   appear opposite the camera cutout. Open **…** for gestures or disconnect.
   If space is tight, drag the floating **…** button into either side margin.
   In portrait, tap the floating **…** button to reveal the controls.
   Leaving the viewer releases both channels. Backgrounding pauses sharing
   and releases the display. Returning to the viewer opens a fresh stream.
   Use **Reconnect** if automatic recovery fails.

## Virtual display

Choose **Remote Desktop → Virtual display**. On supported servers, the
default is **Mirror**. All active physical displays mirror the temporary
display at the selected resolution. macOS may move or resize windows.
The server snapshots the display modes, positions and existing mirror
groups before connecting and requests restoration on disconnect or capture
failure. Individual window positions are not saved. If any selected screen
cannot join the group, the server attempts to restore the original layout.
Screens manually reassigned during the session are left alone.

**Extend** leaves the main display independent. Move windows to **Motif
Mobile** to use them from the phone. The app remembers the chosen mode.
Older servers only offer Extend.

Choose **Portrait** or **Landscape**, then open **Desktop size**. The
presets scale the whole desktop, including controls, without changing Mac
font settings. **Standard** targets one phone point per Mac point.
**Larger text** targets 110%, **Compact** 85% and **More space** 70%.
**Custom** reveals width and height fields in pixels.

Expand **Quality** to select 30, 60 or 120 FPS and enable **HiDPI** for
2× rendering. The collapsed row shows both settings. The preview shows
the resolution and estimated text size. Starting a session uses the displayed
dimensions without requesting a phone rotation. Rotating the phone during
a session changes only the local viewport. The viewer initially fits the
whole desktop without stretching or cropping.

Presets scale both dimensions together to keep the safe area’s aspect
ratio within Mac limits, rounding to even pixels. This can make text
smaller than requested. For example, a landscape safe area of 832 × 420 pt
gives 950 × 480 at Standard or 2140 × 1080 with HiDPI. Presets use a
minimum of 1080 × 1664 pixels in portrait at 2×, reversed in landscape.
Servers advertising `desktop_narrow_1x_v1` accept 1× widths down to 400
for heights of at least 768. Other 1× modes need at least 480 on both
axes. Custom HiDPI modes require at least 960 pixels per side. All modes
are limited to 2880 pixels per side and four million pixels total.
WindowServer can still reject a particular mode.

Settings are remembered locally. Both modes share the current login,
keyboard and pointer. Closing the session removes this display and macOS
may move its windows to another screen.

The Mac uses private CoreGraphics virtual display classes resolved at
runtime. OS changes and Mac App Store review are compatibility risks.
The server advertises `desktop_virtual_v1` when the classes are available.
Virtual requests use `display=0` plus `width`, `height` and `hidpi`.
Servers advertising `desktop_mirror_v1` accept `mirror=true` on virtual
requests only. An omitted flag keeps Extend for previous clients.
The server uses an app-scoped CoreGraphics configuration and only detaches a
mirror that still points at its own display. For Extend clients that support
mode switching, the
`orientation` control message provides an absolute `landscape` flag.
Before the mode switch the server drains submitted frames and waits for
their ACKs. A new encoder sends a sync frame with the new dimensions on the
same connection. If the system refuses an in-place change, the server tries
to recreate the temporary display. This may move its windows.

## Input

| Action | Gesture |
| --- | --- |
| Direct touch | Tap a target to click, swipe to scroll |
| Trackpad | Swipe anywhere to move the local pointer, tap anywhere to click |
| Double-click | Tap twice at the same position |
| Right-click | Tap with two fingers or hold and release |
| Drag | Hold for 380 ms until the ring lights up, move and release |
| Zoom | Pinch around the area of interest, up to 6×. Tap Fit to reset |
| Two-finger swipe | Pan locally while zoomed or when the keyboard covers the desktop. Otherwise scroll remotely |

The keyboard button opens **输入法** using the iOS system keyboard. Only the
mode tabs and close button appear above it. Composing text stays on the
phone until the IME commits it. Committed text goes directly to the Mac.
Use the system keyboard for Return and Backspace.

**电脑键盘** provides Mac key presses. Tap any combination of Control,
Shift, Option and Command, then a key. Modifiers clear after one key
unless **锁定** is selected. Swipe to the second page for arrows, navigation
and common shortcuts. Command-C and Command-V use the Mac clipboard.
The client never copies the phone clipboard automatically.

Servers with `"chords":true` in the desktop hello accept a `key` operation
with a key name and an optional `modifiers` bit mask (Command 1, Shift 2,
Option 4, Control 8). Each operation posts a complete key-down and key-up
pair. Clients connected to an earlier enhanced server show the original
shortcut set only.

The server hello advertises enhanced controls with `"input":2`. An older
server keeps basic touch and keyboard support. The phone coalesces motion
per display frame. Button transitions flush pending motion and the host
releases a held mouse button when the stream closes.

Only enable control for trusted clients. Any authenticated client can
request the live display when enabled. Keyboard input goes to
the Mac's focused app, which may be on another display. One viewer at a time
is allowed per server process.

## Client cursor

ScreenCaptureKit excludes the cursor from the HEVC stream. After the video hello
and after each control reconnect, the phone sends the `cursor` operation with
the stream ID. The Mac replies on the desktop control socket with
`cursor:` followed by JSON. Positions are normalized within the selected
display. A pointer outside the display is hidden. The Mac samples at about
30 Hz and only sends changes. Sprite changes include a bounded PNG, dimensions
and hotspot in points. If AppKit cannot supply the sprite the phone uses an
arrow. macOS can report a sprite even when an app hides the cursor.

The phone moves the overlay locally on touch or trackpad input. Each pointer
operation includes an increasing `pointer` number. The host echoes the latest
processed number as `input` so delayed samples cannot undo newer motion.
Video decoding and cursor feedback are independent.

When the video hello advertises `"caret":true`, the phone adds a boolean
`caret` to the cursor subscription. While the keyboard is open the Mac
queries Accessibility on a background thread at about 10 Hz. The optional
`caret: [top, bottom]` event field gives the insertion line's vertical
extent relative to the selected display. A small focused text field can
stand in for a missing line. No text is requested or sent.

With `"keyboardFocus":true` in the hello, mobile clients can also subscribe
briefly after a tap. The optional `editable` cursor flag applies to that
pointer sequence. A positive result requires a writable focused element
containing the tap. A confirmed negative can dismiss the keyboard after
a short delay. An absent flag leaves it unchanged. A manual dismissal
cancels the probe until the next tap. Disable **Auto-show keyboard** in
**Desktop gestures** to use only the manual button.

The phone keeps the original canvas size and pans vertically to keep the
line clear of the keyboard, using the last tap if geometry is unavailable.
Two-finger panning suspends following until another tap. Closing the
keyboard restores the previous pan and zoom.

## Transport and latency

The client and server must support `desktop_session_v1` alongside
`desktop_hevc_v1`. Update both ends together. Discovery calls the server-level
`capture.targets` RPC. Opening a desktop never creates or attaches a shell.
On macOS, a standalone build with `screen-capture` can run with
`--allow-remote-desktop --desktop-only` to expose only ping, display discovery
and desktop sockets, with Terminal, Codex, filesystem and TCP routes disabled.

The server connection pool opens two independently authenticated WebSockets
over the selected Direct or [RZV v2](rzv-protocol.md) route. Both share the
existing transport quota. The `/desktop/control` hello contains an opaque
`desktop` capability and a `stream` identifier. Keep the capability in memory.
Only one video connection can claim it via `/desktop?desktop=…&display=…`.
The video hello must echo the stream identifier. Each subsequent binary message holds one HEVC
access unit, with big-endian fields in this order.

| Field | Encoding |
| --- | --- |
| Sequence starting at 1 | u32 |
| Width and height | u16 each |
| Sync flag | u8 |
| VPS, SPS, PPS on sync frames | u16 length followed by bytes for each |
| HEVC sample | u32 length before each NAL unit |

The control socket carries input, cursor feedback and cumulative decoder
ACKs sent after texture submission. A one-second heartbeat detects a lost
control path. Reconnect with `resume` and the same capability within six
seconds of control disconnect to preserve the video stream. The new control
generation invalidates the old one. Resubscribe to cursor feedback and repeat
the decoded watermark without replaying clicks or keys. A lost video stream
requires a new encoder and decoder. The same owner may provide `replace`
when starting a new generation to supersede a half-open connection.

An unclaimed control session expires after 12 seconds. A stop, video loss,
server shutdown or expiry releases capture and restores the mirror group.
A missing decoder ACK for 15 seconds also closes a stalled stream.

The optional `fps` query parameter accepts 30, 60 or 120. The iPhone defaults
to 60 and remembers the selection. Clients omitting the parameter keep the
previous 30 FPS limit. Virtual displays request 120 Hz for 120 FPS, otherwise
60 Hz. Actual delivery depends on display refresh, screen changes, encoder
throughput, network pacing and decoder credit. The pixel limit is four million
pixels and 2880 pixels on the longer side. Only one unsubmitted surface is
kept. The encoder rechecks credit even after capture goes idle. Private
LAN peers use a 2 ms poll and at most two unacknowledged frames. Remote
peers allow up to three frames and a smaller adaptive byte window to
limit bursts on a shared relay. Both paths stop submitting at 192 KiB
outstanding. A single frame may exceed that threshold (4 MiB packet limit).

Decoder ACKs release credit immediately. There is no fixed video send rate
or per-frame sleep. The HEVC bit budget adapts to ACK delay.
LAN sessions begin at 200 kbit per requested frame, remote sessions start
at 2 Mbit/s and increase on timely feedback. These are encoder hints.
RZV still enforces the user's shared quota across connections.

Servers advertising `desktop_encoder_v1` accept an optional `encoder` query
parameter on the desktop WebSocket. On iOS, Android and macOS, open **Display settings**
beside Displays, or expand **Quality** for a virtual display. Both panels contain the
frame rate limit and HEVC encoding. The client remembers the encoder per server across
physical and virtual displays. Reconnecting and rotating a virtual display
preserve the selected mode.

- `bitrate` is the default, including omitted or legacy `auto` requests.
  TailVision uses bitrate control directly, preferring constant bitrate
  when supported.
- `quality` is available with `desktop_quality_v1`. It requests dynamic
  quality control and falls back to bitrate if unsupported.
- `original` uses VideoToolbox average bitrate with the existing ACK budget.
  It skips TailVision analysis and idle refinements.

The two adaptive modes use the [vendored TailVision C core](../crates/motif-server/src/desktop/tailvision/README.md).
In quality mode a one-time HEVC probe checks whether quality settings affect the output.
The controller analyzes the NV12 luma plane of each selected capture and
adjusts VideoToolbox quality or bitrate within the ACK-driven budget. After
each socket write it receives elapsed time, packet size and, when available,
the encoder's luma error. This feedback does not grant decoder credit.

When the screen becomes idle, the same one-slot mailbox can supply a
refinement for up to one second. New captures replace that image immediately.
Refinements require credit and use the same ordered HEVC stream as other
frames. Rotation drains the stream without requesting new refinements.

## Verification

Run `bash crates/motif-server/tests/desktop/run.sh` on a Mac to exercise
the native encoder and the iOS decoder code using synthetic NV12 images.
The test withholds credit, replaces a pending image, then restores credit
without another capture callback and checks the decoded luma. It also
decodes a synthetic scrolling sequence and any idle refinements in both
quality and bitrate modes.

Set `MOTIF_TEST_VIRTUAL=1` to also create temporary virtual screens on
a logged-in Mac with Screen Recording permission. This captures only the
test displays, checks actual pixel and point sizes, checks the first HEVC
sync unit and verifies removal. It exercises both AppKit and CLI event loops.

Set `MOTIF_IOS_SIMULATOR` to a booted simulator UDID when running the
same script to include the iOS integration test. It sends the first packet
over a loopback WebSocket, checks the decode ACK and records input without
posting events to the Mac. Simulator builds let VideoToolbox choose a
decoder. Physical iPhones require hardware decode.

For an opt-in pool test, run `flutter test test/motif/desktop_live_test.dart`
in `apps/flutter` with `MOTIF_DESKTOP_TEST_BIN` set to an absolute path to
a local macOS motifd built with screen capture. The test opens a temporary
extended display, replaces the pool route and verifies release.

For an end-to-end check, use a physical iPhone over the relay. Scroll a
text-heavy page while typing into a separate terminal session. Briefly
throttle the link, stop scrolling and restore bandwidth. Verify that the
final page appears without touching the Mac. Check that closing the viewer
stops capture and releases the single viewer slot.
