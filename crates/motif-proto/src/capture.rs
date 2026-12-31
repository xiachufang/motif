//! Display discovery for live remote desktop sessions.
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CaptureDisplay {
    /// Opaque, short-lived identifier. Clients must refresh targets after a
    /// display topology change.
    pub id: String,
    pub name: String,
    pub width: u32,
    pub height: u32,
    pub x: i32,
    pub y: i32,
    pub scale_factor_milli: u32,
    pub primary: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, Default)]
pub struct TargetsParams {}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct TargetsResult {
    /// False when remote desktop was disabled, this build has no backend, or the
    /// process has no usable graphical session/permission.
    pub available: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    #[serde(default)]
    pub displays: Vec<CaptureDisplay>,
}

impl TargetsResult {
    pub fn unavailable(reason: impl Into<String>) -> Self {
        Self {
            available: false,
            reason: Some(reason.into()),
            displays: Vec::new(),
        }
    }
}
