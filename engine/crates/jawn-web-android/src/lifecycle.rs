//! Android Activity lifecycle and background audio for the `jawn-web` host
//! (A8).
//!
//! The controller is the pure state machine the host applies to a `Page`: a
//! foreground Activity runs timers and renders frames, a paused Activity
//! suspends timers/rendering and (unless background audio is enabled) pauses
//! playing media, and an Activity that has stopped or been destroyed runs
//! nothing. Background audio keeps the audio graph running while timed
//! rendering stays suspended.

/// The Activity state the host follows.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LifecycleState {
    Foreground,
    Background,
    BackgroundAudio,
    Stopped,
    Destroyed,
}

/// One Activity callback entering the controller.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum LifecycleEvent {
    Start,
    Resume,
    Pause,
    Stop,
    Destroy,
    /// The app turned the "keep audio in background" preference on or off.
    SetBackgroundAudio(bool),
}

/// What the host should do after a lifecycle event.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LifecycleEffects {
    pub state: LifecycleState,
    /// Whether the page's timers/animation frames are running (`Page::set_visible`).
    pub visible: bool,
    /// Whether the host loop may present rendered frames to the surface.
    pub render_frames: bool,
    /// Whether the host keeps feeding the page's audio/media output.
    pub audio_running: bool,
}

impl LifecycleEffects {
    pub fn allows_timers(&self) -> bool {
        self.visible
    }
}

/// Follows Android `Activity` callbacks and answers what the page does.
#[derive(Clone, Debug)]
pub struct LifecycleController {
    state: LifecycleState,
    background_audio: bool,
}

impl LifecycleController {
    pub fn new(background_audio: bool) -> LifecycleController {
        LifecycleController {
            state: LifecycleState::Stopped,
            background_audio,
        }
    }

    pub fn state(&self) -> LifecycleState {
        self.state
    }

    pub fn background_audio(&self) -> bool {
        self.background_audio
    }

    /// Apply one callback and return the resulting host effects.
    pub fn handle(&mut self, event: LifecycleEvent) -> LifecycleEffects {
        match event {
            LifecycleEvent::Start | LifecycleEvent::Resume => {
                if self.state != LifecycleState::Destroyed {
                    self.state = LifecycleState::Foreground;
                }
            }
            LifecycleEvent::Pause => {
                if self.state != LifecycleState::Destroyed {
                    self.state = if self.background_audio {
                        LifecycleState::BackgroundAudio
                    } else {
                        LifecycleState::Background
                    };
                }
            }
            LifecycleEvent::Stop => {
                if self.state != LifecycleState::Destroyed {
                    self.state = LifecycleState::Stopped;
                }
            }
            LifecycleEvent::Destroy => {
                self.state = LifecycleState::Destroyed;
            }
            LifecycleEvent::SetBackgroundAudio(enabled) => {
                self.background_audio = enabled;
                if self.state == LifecycleState::Background && enabled {
                    self.state = LifecycleState::BackgroundAudio;
                } else if self.state == LifecycleState::BackgroundAudio && !enabled {
                    self.state = LifecycleState::Background;
                }
            }
        }
        self.effects()
    }

    pub fn effects(&self) -> LifecycleEffects {
        match self.state {
            LifecycleState::Foreground => LifecycleEffects {
                state: self.state,
                visible: true,
                render_frames: true,
                audio_running: true,
            },
            LifecycleState::BackgroundAudio => LifecycleEffects {
                state: self.state,
                visible: false,
                render_frames: false,
                audio_running: true,
            },
            LifecycleState::Background | LifecycleState::Stopped | LifecycleState::Destroyed => {
                LifecycleEffects {
                    state: self.state,
                    visible: false,
                    render_frames: false,
                    audio_running: false,
                }
            }
        }
    }
}
