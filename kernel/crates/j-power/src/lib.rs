//! J kernel power management state machine (Slice 8, docs/j-kernel.md).
//!
//! Host-testable mechanism for the box (i5-6500T) and the laptop (i5-1235U):
//! the lid switch, idle-timeout suspend, the suspend/resume transitions, a
//! failed suspend rolling back to Running, and the wake reason. No allocation,
//! no dependencies, `no_std` outside tests. The kernel feeds it the ACPI PM1
//! events (`j-acpi` `decode_pm1_status`/`lid_event`) and the timer tick, and
//! carries out the S3 control write from `j_acpi::hardware::sleep_control`.
#![cfg_attr(not(test), no_std)]

/// Where the power manager is.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PowerState {
	/// Fully running.
	Running,
	/// A suspend was asked for (lid closed or sleep button) and is pending.
	SuspendRequested,
	/// Suspend in progress: devices quiesced, waiting for the S3 entry.
	Suspending,
	/// Suspended (S3): the machine is asleep.
	Suspended,
	/// Resume in progress (wake from S3, devices re-initialised).
	Resuming,
	/// The last suspend failed; the machine is running again with an error.
	WakeFailed,
}

/// What woke the machine or caused a transition.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum WakeReason {
	None,
	LidOpen,
	PowerButton,
	SleepButton,
	IdleTimeout,
	Timer,
	Failure,
}

/// Inputs and steps the power manager consumes.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PowerEvent {
	LidClose,
	LidOpen,
	PowerButton,
	SleepButton,
	/// A timer tick elapsed (drives the idle suspend countdown and the lid
	/// check); `ticks` is the number of ticks since the last event.
	IdleTick { ticks: u32 },
	/// Suspend entry completed and the machine reached S3.
	SuspendEntered,
	/// Wake from S3 observed.
	WakeUp,
	/// Resume completed and the machine is running again.
	ResumeDone,
	/// Suspend entry failed.
	SuspendFailed,
}

/// A bounded transition error.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum PowerError {
	/// The event is not valid in the current state.
	BadTransition,
	/// A suspend was requested while one is already failing/pending.
	AlreadySuspending,
}

/// The power manager state.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct PowerManager {
	state: PowerState,
	lid_open: bool,
	suspend_after_ticks: u32,
	supend_ticks: u32,
	wake_reason: WakeReason,
	suspends: u32,
	resumes: u32,
	failed_suspends: u32,
}

impl PowerManager {
	/// A running machine with the lid open; `suspend_after_ticks` is the idle
	/// timeout while the lid is closed (0 disables the idle timeout).
	pub fn new(suspend_after_ticks: u32) -> PowerManager {
		PowerManager {
			state: PowerState::Running,
			lid_open: true,
			suspend_after_ticks,
			supend_ticks: 0,
			wake_reason: WakeReason::None,
			suspends: 0,
			resumes: 0,
			failed_suspends: 0,
		}
	}

	/// The current state.
	pub fn state(&self) -> PowerState {
		self.state
	}

	/// Whether the lid is open.
	pub fn lid_open(&self) -> bool {
		self.lid_open
	}

	/// Why the last wake happened.
	pub fn wake_reason(&self) -> WakeReason {
		self.wake_reason
	}

	/// Counters: (suspends entered, resumes completed, failed suspends).
	pub fn counters(&self) -> (u32, u32, u32) {
		(self.suspends, self.resumes, self.failed_suspends)
	}

	/// Feed one event and advance the state machine.
	pub fn handle(&mut self, event: PowerEvent) -> Result<PowerState, PowerError> {
		match (self.state, event) {
			(PowerState::Running, PowerEvent::LidClose) => {
				self.lid_open = false;
				self.supend_ticks = 0;
				self.state = PowerState::SuspendRequested;
				self.wake_reason = WakeReason::LidOpen;
				Ok(self.state)
			}
			(PowerState::Running, PowerEvent::SleepButton) => {
				self.state = PowerState::SuspendRequested;
				self.wake_reason = WakeReason::SleepButton;
				Ok(self.state)
			}
			(PowerState::Running, PowerEvent::PowerButton) => {
				// The power button asks a running machine to suspend as well;
				// wake from asleep is handled in Suspended.
				self.state = PowerState::SuspendRequested;
				self.wake_reason = WakeReason::PowerButton;
				Ok(self.state)
			}
			(PowerState::Running, PowerEvent::LidOpen) => {
				self.lid_open = true;
				Ok(self.state)
			}
			(PowerState::Running, PowerEvent::IdleTick { .. }) => {
				// The idle timeout only suspends a closed lid (the box sits
				// running with the lid open; the laptop closes it).
				if !self.lid_open && self.suspend_after_ticks > 0 {
					self.state = PowerState::SuspendRequested;
					self.wake_reason = WakeReason::IdleTimeout;
					Ok(self.state)
				}
				else {
					Ok(self.state)
				}
			}
			(PowerState::SuspendRequested, PowerEvent::LidOpen) => {
				self.lid_open = true;
				self.state = PowerState::Running;
				self.wake_reason = WakeReason::LidOpen;
				Ok(self.state)
			}
			(PowerState::SuspendRequested, PowerEvent::IdleTick { ticks }) => {
				self.supend_ticks = self.supend_ticks.saturating_add(ticks);
				if self.suspend_after_ticks > 0 && self.supend_ticks >= self.suspend_after_ticks {
					self.state = PowerState::Suspending;
				}
				Ok(self.state)
			}
			(PowerState::Suspending, PowerEvent::SuspendEntered) => {
				self.state = PowerState::Suspended;
				self.suspends = self.suspends.saturating_add(1);
				Ok(self.state)
			}
			(PowerState::Suspending, PowerEvent::SuspendFailed)
			| (PowerState::SuspendRequested, PowerEvent::SuspendFailed) => {
				self.state = PowerState::WakeFailed;
				self.failed_suspends = self.failed_suspends.saturating_add(1);
				self.wake_reason = WakeReason::Failure;
				Ok(self.state)
			}
			(PowerState::WakeFailed, PowerEvent::ResumeDone) => {
				self.state = PowerState::Running;
				Ok(self.state)
			}
			(PowerState::Suspended, PowerEvent::WakeUp) => {
				self.state = PowerState::Resuming;
				Ok(self.state)
			}
			(PowerState::Suspended, PowerEvent::LidOpen) => {
				self.lid_open = true;
				self.state = PowerState::Resuming;
				self.wake_reason = WakeReason::LidOpen;
				Ok(self.state)
			}
			(PowerState::Suspended, PowerEvent::PowerButton) => {
				self.state = PowerState::Resuming;
				self.wake_reason = WakeReason::PowerButton;
				Ok(self.state)
			}
			(PowerState::Resuming, PowerEvent::ResumeDone) => {
				self.state = PowerState::Running;
				self.resumes = self.resumes.saturating_add(1);
				Ok(self.state)
			}
			(PowerState::Running, PowerEvent::ResumeDone) => Ok(self.state),
			_ => Err(PowerError::BadTransition),
		}
	}
}

/// The lid switch edge mirror so callers can turn a raw EC lid read into an
/// event (`Some(LidClose)`/`Some(LidOpen)` on a change, `None` when steady).
pub fn lid_event(was_open: bool, is_open: bool) -> Option<PowerEvent> {
	if was_open == is_open {
		return None;
	}
	Some(if is_open { PowerEvent::LidOpen } else { PowerEvent::LidClose })
}

#[cfg(test)]
mod tests {
	use super::*;

	#[test]
	fn lid_close_suspends_and_lid_open_resumes() {
		let mut p = PowerManager::new(30);
		assert_eq!(p.state(), PowerState::Running);
		assert_eq!(p.handle(PowerEvent::LidClose), Ok(PowerState::SuspendRequested));
		assert!(!p.lid_open());
		// The lid stays closed while the suspend enters.
		assert_eq!(p.handle(PowerEvent::IdleTick { ticks: 10 }), Ok(PowerState::SuspendRequested));
		assert_eq!(p.handle(PowerEvent::IdleTick { ticks: 20 }), Ok(PowerState::Suspending));
		assert_eq!(p.handle(PowerEvent::SuspendEntered), Ok(PowerState::Suspended));
		assert_eq!(p.counters(), (1, 0, 0));
		assert_eq!(p.handle(PowerEvent::LidOpen), Ok(PowerState::Resuming));
		assert!(p.lid_open());
		assert_eq!(p.wake_reason(), WakeReason::LidOpen);
		assert_eq!(p.handle(PowerEvent::ResumeDone), Ok(PowerState::Running));
		assert_eq!(p.counters(), (1, 1, 0));
	}

	#[test]
	fn lid_open_cancels_a_pending_suspend_and_is_a_no_op_when_running() {
		let mut p = PowerManager::new(30);
		assert_eq!(p.handle(PowerEvent::LidOpen), Ok(PowerState::Running));
		assert_eq!(p.handle(PowerEvent::LidClose), Ok(PowerState::SuspendRequested));
		assert_eq!(p.handle(PowerEvent::LidOpen), Ok(PowerState::Running));
		assert_eq!(p.counters(), (0, 0, 0));
	}

	#[test]
	fn idle_timeout_suspends_only_a_closed_lid() {
		let mut p = PowerManager::new(30);
		assert_eq!(p.handle(PowerEvent::IdleTick { ticks: 100 }), Ok(PowerState::Running));
		assert_eq!(p.handle(PowerEvent::LidClose), Ok(PowerState::SuspendRequested));
		assert_eq!(p.wake_reason(), WakeReason::LidOpen);
		let mut p = PowerManager::new(0);
		assert_eq!(p.handle(PowerEvent::LidClose), Ok(PowerState::SuspendRequested));
		assert_eq!(p.handle(PowerEvent::IdleTick { ticks: 1000 }), Ok(PowerState::SuspendRequested));
	}

	#[test]
	fn a_failed_suspend_rolls_back_to_running_with_an_error() {
		let mut p = PowerManager::new(5);
		p.handle(PowerEvent::SleepButton).unwrap();
		assert_eq!(p.handle(PowerEvent::IdleTick { ticks: 5 }), Ok(PowerState::Suspending));
		assert_eq!(p.handle(PowerEvent::SuspendFailed), Ok(PowerState::WakeFailed));
		assert_eq!(p.wake_reason(), WakeReason::Failure);
		assert_eq!(p.counters(), (0, 0, 1));
		assert_eq!(p.handle(PowerEvent::LidClose), Err(PowerError::BadTransition));
		assert_eq!(p.handle(PowerEvent::ResumeDone), Ok(PowerState::Running));
		// It can suspend again once it recovered.
		assert_eq!(p.handle(PowerEvent::SleepButton), Ok(PowerState::SuspendRequested));
	}

	#[test]
	fn power_button_wakes_a_suspended_machine_and_events_are_state_checked() {
		let mut p = PowerManager::new(5);
		p.handle(PowerEvent::SleepButton).unwrap();
		p.handle(PowerEvent::IdleTick { ticks: 5 }).unwrap();
		p.handle(PowerEvent::SuspendEntered).unwrap();
		assert_eq!(p.handle(PowerEvent::PowerButton), Ok(PowerState::Resuming));
		assert_eq!(p.wake_reason(), WakeReason::PowerButton);
		assert_eq!(p.handle(PowerEvent::ResumeDone), Ok(PowerState::Running));
		assert_eq!(p.counters(), (1, 1, 0));
		assert_eq!(p.handle(PowerEvent::SuspendEntered), Err(PowerError::BadTransition));
		assert_eq!(p.handle(PowerEvent::WakeUp), Err(PowerError::BadTransition));
		assert_eq!(lid_event(true, false), Some(PowerEvent::LidClose));
		assert_eq!(lid_event(false, true), Some(PowerEvent::LidOpen));
		assert_eq!(lid_event(true, true), None);
	}
}
