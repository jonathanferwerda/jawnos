//! Page-facing timer helpers.
//!
//! The timer queue, frame pacer and house clock live in `jawn-web-shims`
//! (`timers`); this module keeps the inherent `Page` methods that drive them
//! on the page crate.

use crate::Page;

impl Page {
    /// Set the minimum gap between presented animation frames (host control).
    pub fn set_frame_interval_ms(&self, interval_ms: u64) {
        self.timers.set_frame_interval_ms(interval_ms);
    }

    pub fn frame_interval_ms(&self) -> u64 {
        self.timers.frame_interval_ms()
    }

    /// The number of frames the pacer has presented so far.
    pub fn presented_frames(&self) -> u64 {
        self.timers.frame_pacer().presented_frames()
    }

    /// The next animation-frame deadline, if callbacks are queued for a
    /// visible view. `None` when idle or hidden.
    pub fn next_frame_ms(&self) -> Option<u64> {
        if !self.timers.is_visible() {
            return None;
        }
        self.timers.frame_pacer().next_deadline()
    }
}


#[cfg(test)]
mod tests {
    use crate::timers::*;

    #[test]
    fn page_next_wakeup_includes_the_paced_frame_deadline() {
        let page = crate::Page::parse("<html><body></body></html>");
        page.timers.set_now(200);
        assert_eq!(page.next_wakeup_ms(), None);
        assert!(page.timers.request_animation_frame(4));
        assert_eq!(page.next_wakeup_ms(), Some(216));
        assert_eq!(page.next_frame_ms(), Some(216));
        assert_eq!(page.timers.take_animation_frames(), vec![4]);
        assert_eq!(page.presented_frames(), 1);
        assert_eq!(page.next_wakeup_ms(), None);
        page.set_visible(false);
        assert!(page.timers.request_animation_frame(5));
        assert_eq!(page.next_frame_ms(), None);
    }
}
