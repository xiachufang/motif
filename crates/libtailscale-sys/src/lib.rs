//! Subset of tailscale.h used by the libtailscale 0.2.2 Rust wrapper.
#![allow(non_camel_case_types)]

use std::ffi::{c_char, c_int};

pub type tailscale = c_int;
pub type tailscale_conn = c_int;
pub type tailscale_listener = c_int;

extern "C" {
    pub fn tailscale_new() -> tailscale;
    pub fn tailscale_start(sd: tailscale) -> c_int;
    pub fn tailscale_up(sd: tailscale) -> c_int;
    pub fn tailscale_close(sd: tailscale) -> c_int;
    pub fn tailscale_set_dir(sd: tailscale, dir: *const c_char) -> c_int;
    pub fn tailscale_set_hostname(sd: tailscale, hostname: *const c_char) -> c_int;
    pub fn tailscale_set_authkey(sd: tailscale, key: *const c_char) -> c_int;
    pub fn tailscale_set_control_url(sd: tailscale, url: *const c_char) -> c_int;
    pub fn tailscale_set_ephemeral(sd: tailscale, ephemeral: c_int) -> c_int;
    pub fn tailscale_set_logfd(sd: tailscale, fd: c_int) -> c_int;
    pub fn tailscale_getips(sd: tailscale, buf: *mut c_char, len: usize) -> c_int;
    pub fn tailscale_dial(
        sd: tailscale,
        network: *const c_char,
        addr: *const c_char,
        conn: *mut tailscale_conn,
    ) -> c_int;
    pub fn tailscale_listen(
        sd: tailscale,
        network: *const c_char,
        addr: *const c_char,
        listener: *mut tailscale_listener,
    ) -> c_int;
    pub fn tailscale_getremoteaddr(
        listener: tailscale_listener,
        conn: tailscale_conn,
        buf: *mut c_char,
        len: usize,
    ) -> c_int;
    pub fn tailscale_accept(listener: tailscale_listener, conn: *mut tailscale_conn) -> c_int;
    pub fn tailscale_loopback(
        sd: tailscale,
        addr: *mut c_char,
        len: usize,
        proxy_cred: *mut c_char,
        local_api_cred: *mut c_char,
    ) -> c_int;
    pub fn tailscale_enable_funnel_to_localhost_plaintext_http1(
        sd: tailscale,
        port: c_int,
    ) -> c_int;
    pub fn tailscale_errmsg(sd: tailscale, buf: *mut c_char, len: usize) -> c_int;
}
