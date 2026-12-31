# motif [website](https://tech.xiachufang.xyz/motif/)

A remote dev agent in the spirit of code-server + `tmux attach`: a long-lived
**Session** on a host (workdir + PTY pool + git + file ops) that multiple
lightweight clients can attach to and see *completely mirrored* — same file
tree, same terminals, same diff. v1 is single-user and can optionally expose a
Codex workspace backed by the Codex CLI installed on the `motifd` host.

See [`docs/prd.md`](docs/prd.md) for the full design.

## Layout

```
crates/                  Rust workspace
├─ motif-server          motifd: HTTP /rpc + WS /events + WS /pty/<id>;
│                        embeds the Flutter Web client via rust-embed
├─ motif-cast            "cast my terminal to motifd" one-shot
├─ motif-client          shared client transport (HTTP + WS)
├─ motif-proto           wire types — JSON-RPC envelopes, events, RPC schemas
├─ motif-net             low-level net helpers (TLS, framing, SSH/tsnet dial)
└─ motif-tailscale       tsnet integration so motifd can join a tailnet

apps/
└─ flutter               Flutter client for iOS, macOS, Android, Web, Linux, Windows;
                         desktop builds can run an embedded motifd in-process,
                         controlled from the system tray (crates/motif-embed)

docs/                    architecture + protocol
├─ usage.md              how to use Motif as a remote server or local desktop server
├─ codex.md              Codex setup, threads, forks, and Side Chat workflows
├─ prd.md                product / architecture
├─ rpc.md                JSON-RPC method + event catalog (TUI and web share it)
├─ web-client.md         web SPA details
├─ shell-integration.md  prompt / command block markers (OSC 133 + 777)
├─ tailscale.md          tsnet wiring
├─ ssh-tunnel.md         `motif-tui --via ssh://…`
├─ release-metadata.md   per-platform stable App/motifd release pointers
└─ review-server.md      hardened no-tailscale motifd for App Review (image + VPS deploy)

deploy/
├─ motifd/               production/self-hosted motifd Docker image (GHCR)
├─ push-relay/           motif-push-relay APNs relay image
├─ rendezvous/           motif-rendezvous relay image
└─ review/               hardened disposable motifd image for App Review
```

## Build

**Prerequisite (motif-server only):** `motifd` depends on `libghostty-vt`, which
builds the [ghostty](https://github.com/ghostty-org/ghostty) VT engine from source
via **Zig 0.17.0**. The Rust wrapper and Flutter native/WASM bindings all build
against the `apps/flutter/ghostty` submodule, so clone with `--recursive` (or run
`git submodule update --init --recursive`) and put Zig 0.17.0 on `PATH`:
- Linux: install the Zig 0.17.0 official tarball.
- Windows: use a native MSVC developer environment with Rust, Git Bash, and
  Zig 0.17.0 on `PATH`. Native terminal sessions use Windows ConPTY.
- macOS: install with `brew install zig@0.17` or use the official Zig 0.17.0
  tarball.
- Offline/CI: set `GHOSTTY_SOURCE_DIR` / `GHOSTTY_ZIG_SYSTEM_DIR` to vendor the
  ghostty source and Zig packages.

The standalone `motifd` build is headless by default. Flutter desktop enables
the optional screen-capture backend through `motif-embed`; to include the same
backend in a standalone build, pass `--features screen-capture`. On
Debian/Ubuntu install its native build dependencies with:

```bash
sudo apt-get install pkg-config libclang-dev libxcb1-dev libxrandr-dev \
  libdbus-1-dev libpipewire-0.3-dev libwayland-dev libegl-dev libgbm-dev
```

The runtime package corresponding to `libgbm-dev` is `libgbm1`; headless
standalone builds do not link it. Use `--no-default-features` to also omit
Tailscale, or explicitly select the features needed by the deployment.

Published standalone Linux x86_64 archives are built for
`x86_64-unknown-linux-musl` and have no glibc or shared-library runtime
dependency. To produce the same artifact locally, install `musl-tools`; the
`release-motifd-linux` target installs the Rust musl target automatically.

```bash
# Flutter Web — built separately, then embedded by motif-server's build.rs.
cd apps/flutter
flutter pub get
flutter build web --no-wasm-dry-run
cd ../..

# Rust binaries (motifd / motif-cast / motif-push-relay)
cargo build --release                   # motif-server picks up apps/flutter/build/web
```

`crates/motif-server/build.rs` copies `apps/flutter/build/web/` into a
`static/` dir, which `rust-embed` bakes into the `motifd` binary. If the Flutter
Web build does not exist, build.rs writes a placeholder index.html so
`cargo build` still works.

### Release artifacts

The root `Makefile` is the release entry point:

```bash
make deps
make release-flutter-web
make release-macos       # Rust + Flutter macOS artifacts
make release-linux       # Rust + Flutter Linux artifacts
make release-windows     # Rust + Flutter Windows artifacts
make release-motifd-linux   # Standalone static-musl motifd (on Linux x86_64)
make release-motifd-windows # Standalone motifd.exe (on a Windows host)
```

Artifacts are written to `dist/release/`. Platform-specific targets are meant for
a CI matrix: each host builds its own artifact and fails fast if it is run on the
wrong OS. Mobile targets intentionally fail early if Android is still using debug
signing or iOS is still configured with development APNs entitlements.

## Run

Motif has two normal usage modes:

- **Run on a server**: start `motifd` as a daemon on a VPS/dev box, then attach
  from the Flutter app or browser.
- **Run on a computer**: use the desktop Flutter app's embedded `motifd`, managed
  from the Server view or system tray.

See [`docs/usage.md`](docs/usage.md) for the full guide, including Direct,
SSH, Tailscale, and rendezvous-pairing connection paths.

Docker image:

```bash
docker run -d --name motifd --restart=unless-stopped \
  -p 7777:7777 \
  -v motifd-data:/data \
  -v "$PWD:/work" \
  -e MOTIFD_ADVERTISE_HOST=<your-public-ip-or-domain> \
  ghcr.io/<owner>/motifd:latest
# Pair the app with the printed link:
docker logs motifd 2>&1 | grep -o 'motif://pair[^ ]*'
```

A non-loopback listener is automatically encrypted (self-signed TLS, the client
pins the cert) and authenticated (psk-derived bearer); motifd prints a single
`motif://pair` link/QR. See [`deploy/motifd/README.md`](deploy/motifd/README.md)
for image tags, configuration, and GHCR details.

```bash
# Local dev: a loopback listener is plaintext + unauthenticated.
./target/release/motifd --listen 127.0.0.1:7777

# On macOS, build with --features screen-capture to enable Remote Desktop.
./target/release/motifd --listen 127.0.0.1:7777 --allow-remote-desktop

# Desktop-only host with no Terminal, Codex or filesystem endpoints.
./target/release/motifd --listen 127.0.0.1:7777 --allow-remote-desktop --desktop-only

# Browser (standard mode) — open http://localhost:7777; the embedded Flutter Web client
# auto-configures itself to the motifd origin on first launch.
```

The Codex view is separate from terminal sessions. It uses `codex app-server`
on the `motifd` host to provide streamed conversations, persistent thread
history, forks, approvals, and Side Chats in Motif. When the embedded server or
standalone `motifd` first needs Codex and cannot find it, it silently runs
OpenAI's official standalone installer for the current OS user. Authentication
is still explicit; Codex usage follows that account or API key rather than
Motif itself. For standalone `motifd`, pass `--no-auto-install-codex` or set
`MOTIFD_NO_AUTO_INSTALL_CODEX=true` to manage installation yourself.

`motifd` first checks `MOTIFD_CODEX_PATH`, then the Codex bundled with the
ChatGPT desktop app, `PATH`, the standalone install location
(`~/.local/bin/codex` on macOS/Linux or the per-user OpenAI Programs directory
on Windows), Homebrew prefixes, and common npm/node-manager locations. This
keeps shared thread storage on the ChatGPT app's protocol version when possible.
Set `MOTIFD_CODEX_PATH` when Codex is installed elsewhere. See
[`docs/codex.md`](docs/codex.md) for setup, authentication, thread, and Side
Chat details.

On native Windows, run `motifd.exe --listen 127.0.0.1:7777` from PowerShell.
Keep the packaged `ghostty-vt.dll` beside `motifd.exe`.
New PTYs prefer PowerShell 7 (`pwsh.exe`) and fall back to Windows PowerShell;
set `MOTIFD_SHELL` to override the executable. Direct TCP/TLS and rendezvous
pairing work natively. Embedded Tailscale currently degrades to an unavailable
stub on Windows, so use the system Tailscale client or rendezvous instead.

motifd injects its PowerShell bootstrap into every PTY automatically, following
the [Windows Terminal shell-integration lifecycle](https://learn.microsoft.com/en-us/windows/terminal/tutorials/shell-integration)
for prompt boundaries and exit-status tracking. The remote Motif app performs
the terminal parsing itself, so users do not need to edit `$PROFILE` or enable
`autoMarkPrompts` in Windows Terminal.

The Windows desktop App also bundles `motif_embed.dll`, so its **Server** page
can start a native motifd in-process with PowerShell PTYs. Its Client-side
**WSL** connection type runs the same bootstrap used by SSH Auto initialize
through `wsl.exe`, then reaches the Linux motifd over localhost. See
[`docs/windows-wsl.md`](docs/windows-wsl.md) for both flows and their test checklist.

For deployments behind a TLS terminator or on a tailnet, see
[`docs/tailscale.md`](docs/tailscale.md) and the `motifd --help` flags.

## Dev mode

Two Procfiles (run with `overmind start -f <file>` / `foreman start -f <file>`):

**`Procfile.watch`** — fast iteration. motifd + relay under `cargo watch`
(auto-rebuild on Rust changes) plus the Flutter web-server:

```
motifd: cargo watch ... -x "run -p motif-server --bin motifd -- --listen 127.0.0.1:7777 --tailscale ..."
relay:  cargo watch -w crates/motif-push-relay -x "run -p motif-push-relay -- ..."
web-dev: cd apps/flutter && flutter run -d web-server --web-hostname 0.0.0.0 --web-port 5173
```

Browsing `http://localhost:5173/` gives you Flutter hot reload. Add
`127.0.0.1:7777` as a direct server in that dev UI, or use motifd's own
`http://localhost:7777/` to exercise the embedded snapshot from the last
`flutter build web --no-wasm-dry-run`.

**`Procfile.dev`** — no `cargo watch`. Runs
`flutter build web --no-wasm-dry-run` first, then `cargo run` motifd (whose
`build.rs` embeds the freshly-built
`apps/flutter/build/web`), so `http://localhost:7777/` serves the current web —
the same path a release binary takes. No hot reload: restart the Procfile to pick
up changes.
Use this to exercise the real embedded `:7777` path (and to avoid the session/
device-registration churn that `cargo watch` restarts cause).

## License

MIT OR Apache-2.0.
