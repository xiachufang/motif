//! Display discovery for Remote Desktop. No window titles, icons or images.
use motif_proto::{capture::TargetsResult, error::RpcError};
use std::sync::Arc;

pub trait CaptureBackend: Send + Sync + 'static {
    fn targets(&self) -> Result<TargetsResult, RpcError>;
}

pub struct CaptureService {
    pub(crate) desktop: bool,
    #[cfg(all(target_os = "macos", feature = "screen-capture"))]
    pub(crate) sessions: crate::desktop::Sessions,
    backend: Arc<dyn CaptureBackend>,
}

impl CaptureService {
    pub(crate) fn configured(desktop: bool) -> Arc<Self> {
        Arc::new(Self::new(
            desktop && cfg!(all(target_os = "macos", feature = "screen-capture")),
            Arc::new(SystemCaptureBackend),
        ))
    }

    pub fn disabled() -> Arc<Self> {
        Self::configured(false)
    }

    pub fn new(desktop: bool, backend: Arc<dyn CaptureBackend>) -> Self {
        Self {
            desktop,
            backend,
            #[cfg(all(target_os = "macos", feature = "screen-capture"))]
            sessions: Default::default(),
        }
    }

    pub fn targets(&self) -> Result<TargetsResult, RpcError> {
        if !self.desktop {
            return Ok(TargetsResult::unavailable(
                "Remote Desktop is disabled on this server",
            ));
        }
        self.backend.targets()
    }
}

struct SystemCaptureBackend;
impl CaptureBackend for SystemCaptureBackend {
    #[cfg(not(all(target_os = "macos", feature = "screen-capture")))]
    fn targets(&self) -> Result<TargetsResult, RpcError> {
        Ok(TargetsResult::unavailable(
            "Remote Desktop is unavailable in this build",
        ))
    }

    #[cfg(all(target_os = "macos", feature = "screen-capture"))]
    fn targets(&self) -> Result<TargetsResult, RpcError> {
        use motif_proto::capture::CaptureDisplay;
        unsafe extern "C" {
            fn motif_desktop_can_record() -> bool;
        }
        if !unsafe { motif_desktop_can_record() } {
            return Ok(TargetsResult::unavailable(
                "Enable Screen Recording for Motif on the Mac in Server → Mac permissions, then retry.",
            ));
        }
        let found = xcap::Monitor::all()
            .map_err(|e| RpcError::internal(format!("display enumeration: {e}")))?;
        let mut displays = Vec::new();
        for monitor in found {
            let (Ok(id), Ok(width), Ok(height)) = (monitor.id(), monitor.width(), monitor.height())
            else {
                continue;
            };
            if width == 0 || height == 0 {
                continue;
            }
            let name = monitor
                .friendly_name()
                .or_else(|_| monitor.name())
                .unwrap_or_else(|_| format!("Display {id}"));
            let scale_factor_milli = monitor
                .scale_factor()
                .ok()
                .map(|value| (value.max(0.0) * 1000.0).round() as u32)
                .unwrap_or(1000);
            displays.push(CaptureDisplay {
                id: format!("display:{id}"),
                name,
                width,
                height,
                x: monitor.x().unwrap_or_default(),
                y: monitor.y().unwrap_or_default(),
                scale_factor_milli,
                primary: monitor.is_primary().unwrap_or(false),
            });
        }

        displays.sort_by_key(|d| (!d.primary, d.x, d.y));
        Ok(TargetsResult {
            available: true,
            reason: None,
            displays,
        })
    }
}
