//! Two-way audio: the default speaker and microphone as 16 kHz mono s16le.
//!
//! The wire contract carries one PCM chunk per JSON message, base64. This
//! module is the host half. [`Player`] owns a bounded queue and a dedicated
//! thread that drives `waveOut`, so `play` copies the chunk and returns
//! instead of waiting for the sound card. [`Recorder`] keeps a small ring of
//! `waveIn` buffers; `read` polls them and never waits, returning `None` until
//! the microphone has filled one.
//!
//! The Win32 half is behind `cfg(windows)`. Off Windows `available` is false
//! and the constructors say why, so the crate still builds and tests on a
//! Linux host. The format itself is plain data: only these helpers are pure.

/// The contract's sample rate.
pub const SAMPLE_RATE: u32 = 16_000;
/// The contract is mono.
pub const CHANNELS: u16 = 1;
/// Signed 16-bit little-endian, the only PCM the contract carries.
pub const SAMPLE_FORMAT: &str = "s16le";

/// One sample is two bytes on the wire.
const BYTES_PER_SAMPLE: usize = 2;
/// Mono, so a frame is a sample. Kept separate because the rule is "whole
/// frames", not "whole samples", if the contract ever gains a second channel.
const FRAME_BYTES: usize = CHANNELS as usize * BYTES_PER_SAMPLE;
/// A capture buffer of 32 ms: long enough that the ring is not re-armed 50
/// times a second, short enough not to add noticeable latency to a call.
#[cfg_attr(not(windows), allow(dead_code))]
const CAPTURE_CHUNK_BYTES: usize = 1_024;
/// One second is already far longer than the contract's 20–50 ms chunks; a
/// larger message is treated as a mistake rather than queued.
const MAX_CHUNK_BYTES: usize = SAMPLE_RATE as usize * FRAME_BYTES;

/// Reject a buffer that is not whole 16-bit samples, is empty, or is longer
/// than [`MAX_CHUNK_BYTES`]. The odd-length check is the one that matters:
/// half a sample played as a sample is a click.
#[cfg_attr(not(windows), allow(dead_code))]
fn validate_pcm(pcm: &[u8]) -> Result<(), String> {
    if pcm.is_empty() {
        return Err("audio chunk is empty".to_string());
    }
    if pcm.len() % FRAME_BYTES != 0 {
        return Err(format!(
            "audio chunk is not whole samples ({} bytes)",
            pcm.len()
        ));
    }
    if pcm.len() > MAX_CHUNK_BYTES {
        return Err(format!(
            "audio chunk is longer than one second ({} bytes)",
            pcm.len()
        ));
    }
    Ok(())
}

/// Split a PCM buffer into chunks of at most `chunk_bytes`, cutting only on a
/// frame boundary and dropping a trailing partial frame. Used to turn one
/// completed capture buffer into contract-sized chunks.
#[cfg_attr(not(windows), allow(dead_code))]
fn split_pcm(pcm: &[u8], chunk_bytes: usize) -> Vec<Vec<u8>> {
    let step = (chunk_bytes / FRAME_BYTES * FRAME_BYTES).max(FRAME_BYTES);
    let whole = pcm.len() / FRAME_BYTES * FRAME_BYTES;
    pcm[..whole].chunks(step).map(<[u8]>::to_vec).collect()
}

/// True when this host has a usable default speaker and microphone.
#[cfg(windows)]
pub fn available() -> bool {
    platform::available()
}

/// Off Windows there is no wave device to open.
#[cfg(not(windows))]
pub fn available() -> bool {
    false
}

/// The message every constructor gives on a host without Win32 audio.
#[cfg(not(windows))]
const NON_WINDOWS: &str = "audio needs Windows";

/// Plays 16 kHz mono s16le PCM on the default output device.
#[cfg(windows)]
pub struct Player {
    inner: platform::Player,
}

#[cfg(windows)]
impl Player {
    /// Open the default speaker. Fails when the device, the format or the
    /// worker thread cannot be had; nothing is queued until `play`.
    pub fn new() -> Result<Self, String> {
        platform::Player::new().map(|inner| Self { inner })
    }

    /// Queue one chunk. The copy happens here; playback happens on the worker.
    /// A full queue is an error rather than a block, so a slow sound card never
    /// stalls the async session.
    pub fn play(&mut self, pcm_s16le: &[u8]) -> Result<(), String> {
        self.inner.play(pcm_s16le)
    }

    /// Flush and close now. Idempotent; dropping the player does the same.
    pub fn stop(&mut self) {
        self.inner.stop();
    }
}

/// Off Windows there is no speaker to open.
#[cfg(not(windows))]
pub struct Player {
    _private: (),
}

#[cfg(not(windows))]
impl Player {
    pub fn new() -> Result<Self, String> {
        Err(NON_WINDOWS.to_string())
    }

    pub fn play(&mut self, _pcm_s16le: &[u8]) -> Result<(), String> {
        Err(NON_WINDOWS.to_string())
    }

    pub fn stop(&mut self) {}
}

/// Captures the default microphone as 16 kHz mono s16le.
#[cfg(windows)]
pub struct Recorder {
    inner: Option<platform::Recorder>,
}

#[cfg(windows)]
impl Recorder {
    /// Open the default microphone and queue its capture buffers.
    pub fn new() -> Result<Self, String> {
        platform::Recorder::new().map(|inner| Self { inner: Some(inner) })
    }

    /// The next captured chunk (about 32 ms), or `None` when the microphone has
    /// not filled a buffer since the last call. Never sleeps; the session loop
    /// polls this alongside its other work.
    pub fn read(&mut self) -> Option<Vec<u8>> {
        self.inner.as_mut().and_then(platform::Recorder::read)
    }

    /// Flush and close now. Idempotent; dropping the recorder does the same.
    pub fn stop(&mut self) {
        if let Some(mut inner) = self.inner.take() {
            inner.stop();
        }
    }
}

/// Off Windows there is no microphone to open.
#[cfg(not(windows))]
pub struct Recorder {
    _private: (),
}

#[cfg(not(windows))]
impl Recorder {
    pub fn new() -> Result<Self, String> {
        Err(NON_WINDOWS.to_string())
    }

    pub fn read(&mut self) -> Option<Vec<u8>> {
        None
    }

    pub fn stop(&mut self) {}
}

#[cfg(windows)]
mod platform {
    use std::collections::VecDeque;
    use std::mem::size_of;
    use std::sync::Arc;
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::sync::mpsc::{
        Receiver, RecvTimeoutError, Sender, SyncSender, TrySendError, channel, sync_channel,
    };
    use std::thread::{self, JoinHandle};
    use std::time::Duration;

    use windows::Win32::Media::Audio::{
        CALLBACK_NULL, HWAVEIN, HWAVEOUT, WAVE_FORMAT_PCM, WAVE_MAPPER, WAVEFORMATEX, WAVEHDR,
        WHDR_DONE, waveInAddBuffer, waveInClose, waveInGetNumDevs, waveInOpen, waveInPrepareHeader,
        waveInReset, waveInStart, waveInUnprepareHeader, waveOutClose, waveOutGetErrorTextW,
        waveOutGetNumDevs, waveOutOpen, waveOutPrepareHeader, waveOutReset, waveOutUnprepareHeader,
        waveOutWrite,
    };
    use windows::core::PSTR;

    use super::{
        BYTES_PER_SAMPLE, CAPTURE_CHUNK_BYTES, CHANNELS, FRAME_BYTES, SAMPLE_RATE, split_pcm,
        validate_pcm,
    };

    /// Chunks accepted by `play` but not yet handed to the sound card.
    const PLAY_QUEUE: usize = 4;
    /// Headers the sound card may be playing at once. Together with the queue
    /// this bounds buffering at about a quarter second of 32 ms chunks.
    const PLAY_IN_FLIGHT: usize = 4;
    /// How often the worker checks for finished headers and the stop flag.
    const POLL: Duration = Duration::from_millis(5);
    /// Capture buffers kept in the microphone's ring.
    const CAPTURE_BUFFERS: usize = 4;

    /// A device count is cheap and does not open a device or disturb the
    /// person's current volume or recording.
    pub fn available() -> bool {
        // SAFETY: both calls are pure queries.
        unsafe { waveOutGetNumDevs() > 0 && waveInGetNumDevs() > 0 }
    }

    fn header_size() -> u32 {
        size_of::<WAVEHDR>() as u32
    }

    fn wave_format() -> WAVEFORMATEX {
        WAVEFORMATEX {
            wFormatTag: WAVE_FORMAT_PCM as u16,
            nChannels: CHANNELS,
            nSamplesPerSec: SAMPLE_RATE,
            nAvgBytesPerSec: SAMPLE_RATE * u32::from(CHANNELS) * BYTES_PER_SAMPLE as u32,
            nBlockAlign: FRAME_BYTES as u16,
            wBitsPerSample: (BYTES_PER_SAMPLE * 8) as u16,
            cbSize: 0,
        }
    }

    /// The `MMRESULT` text, e.g. "The specified device is not open or is not
    /// recognized by MMSYS". Both waveIn and waveOut share the table.
    fn error_text(code: u32) -> String {
        let mut buffer = [0u16; 160];
        // SAFETY: buffer is a valid writable slice of UTF-16 units.
        let result = unsafe { waveOutGetErrorTextW(code, &mut buffer) };
        if result != 0 {
            return format!("MMRESULT {code}");
        }
        let end = buffer
            .iter()
            .position(|&unit| unit == 0)
            .unwrap_or(buffer.len());
        let text = String::from_utf16_lossy(&buffer[..end]);
        if text.is_empty() {
            format!("MMRESULT {code}")
        } else {
            text
        }
    }

    enum Command {
        Pcm(Vec<u8>),
        Stop,
    }

    struct PlayBuf {
        header: WAVEHDR,
        // The header's lpData points into this allocation; the field is kept
        // alive until the driver marks the header done, not read.
        #[allow(dead_code)]
        data: Vec<u8>,
    }

    pub struct Player {
        commands: Option<SyncSender<Command>>,
        stop: Arc<AtomicBool>,
        failed: Arc<AtomicBool>,
        worker: Option<JoinHandle<()>>,
    }

    impl Player {
        pub fn new() -> Result<Self, String> {
            let (commands, worker_commands) = sync_channel::<Command>(PLAY_QUEUE);
            let (ready_tx, ready_rx) = channel::<Result<(), String>>();
            let stop = Arc::new(AtomicBool::new(false));
            let failed = Arc::new(AtomicBool::new(false));
            let worker_stop = Arc::clone(&stop);
            let worker_failed = Arc::clone(&failed);
            let worker = thread::Builder::new()
                .name("remote-audio-out".to_string())
                .spawn(move || run_output(worker_commands, ready_tx, worker_stop, worker_failed))
                .map_err(|error| format!("audio output thread: {error}"))?;

            match ready_rx.recv() {
                Ok(Ok(())) => Ok(Self {
                    commands: Some(commands),
                    stop,
                    failed,
                    worker: Some(worker),
                }),
                Ok(Err(error)) => {
                    let _ = worker.join();
                    Err(error)
                }
                Err(_) => {
                    let _ = worker.join();
                    Err("audio output thread stopped during startup".to_string())
                }
            }
        }

        pub fn play(&mut self, pcm: &[u8]) -> Result<(), String> {
            validate_pcm(pcm)?;
            if self.failed.load(Ordering::Relaxed) {
                return Err("audio output failed".to_string());
            }
            let Some(commands) = self.commands.as_ref() else {
                return Err("audio output stopped".to_string());
            };
            match commands.try_send(Command::Pcm(pcm.to_vec())) {
                Ok(()) => Ok(()),
                Err(TrySendError::Full(_)) => Err("audio output backlog".to_string()),
                Err(TrySendError::Disconnected(_)) => Err("audio output stopped".to_string()),
            }
        }

        pub fn stop(&mut self) {
            self.stop.store(true, Ordering::Relaxed);
            if let Some(commands) = self.commands.take() {
                // If the queue is full the drop disconnects it; the worker also
                // watches the stop flag, so either path ends playback promptly.
                let _ = commands.try_send(Command::Stop);
            }
            if let Some(worker) = self.worker.take() {
                let _ = worker.join();
            }
        }
    }

    impl Drop for Player {
        fn drop(&mut self) {
            self.stop();
        }
    }

    fn open_output() -> Result<HWAVEOUT, String> {
        let format = wave_format();
        let mut device = HWAVEOUT::default();
        let pointer: *mut HWAVEOUT = &mut device;
        // SAFETY: `format` is a valid PCM WAVEFORMATEX for `pointer`, and
        // CALLBACK_NULL means the worker polls WHDR_DONE itself.
        let code = unsafe {
            waveOutOpen(
                Some(pointer),
                WAVE_MAPPER,
                &format,
                None,
                None,
                CALLBACK_NULL,
            )
        };
        if code != 0 {
            return Err(format!(
                "could not open the default speaker: {}",
                error_text(code)
            ));
        }
        Ok(device)
    }

    fn run_output(
        commands: Receiver<Command>,
        ready: Sender<Result<(), String>>,
        stop: Arc<AtomicBool>,
        failed: Arc<AtomicBool>,
    ) {
        let device = match open_output() {
            Ok(device) => device,
            Err(error) => {
                let _ = ready.send(Err(error));
                return;
            }
        };
        if ready.send(Ok(())).is_err() {
            // SAFETY: the device was opened here and nothing is queued.
            unsafe {
                let _ = waveOutClose(device);
            }
            return;
        }

        let mut inflight: Vec<Box<PlayBuf>> = Vec::new();
        loop {
            reap_output(device, &mut inflight);
            if stop.load(Ordering::Relaxed) {
                break;
            }
            if inflight.len() >= PLAY_IN_FLIGHT {
                // The device is the bottleneck. Sleeping briefly keeps this
                // thread off the CPU while `play` continues to queue.
                thread::sleep(POLL);
                continue;
            }
            match commands.recv_timeout(POLL) {
                Ok(Command::Pcm(pcm)) => match queue_output(device, &pcm) {
                    Ok(buffer) => inflight.push(buffer),
                    Err(error) => {
                        eprintln!("remote-agent: audio output: {error}");
                        failed.store(true, Ordering::Relaxed);
                        break;
                    }
                },
                Ok(Command::Stop) | Err(RecvTimeoutError::Disconnected) => break,
                Err(RecvTimeoutError::Timeout) => {}
            }
        }

        // SAFETY: reset marks every queued header done, so the buffers can be
        // unprepared and the device closed without leaving the driver holding
        // memory that this process is about to free.
        unsafe {
            let _ = waveOutReset(device);
        }
        reap_output(device, &mut inflight);
        for mut buffer in inflight.drain(..) {
            // SAFETY: the reset above should have marked this done; if not, the
            // call fails harmlessly and the header is merely forgotten.
            unsafe {
                let _ = waveOutUnprepareHeader(device, &mut buffer.header, header_size());
            }
        }
        // SAFETY: every header is unprepared, so closing is safe.
        unsafe {
            let _ = waveOutClose(device);
        }
    }

    fn queue_output(device: HWAVEOUT, pcm: &[u8]) -> Result<Box<PlayBuf>, String> {
        // The Vec's heap allocation does not move when the Vec is moved into the
        // PlayBuf, so lpData stays valid; the Box keeps the header's address
        // stable in the in-flight list.
        let mut data = pcm.to_vec();
        let mut buffer = Box::new(PlayBuf {
            header: WAVEHDR {
                lpData: PSTR(data.as_mut_ptr()),
                dwBufferLength: data.len() as u32,
                ..Default::default()
            },
            data,
        });

        // SAFETY: the header points at `buffer.data` and is not shared.
        let code = unsafe { waveOutPrepareHeader(device, &mut buffer.header, header_size()) };
        if code != 0 {
            return Err(format!(
                "could not prepare audio output: {}",
                error_text(code)
            ));
        }
        // SAFETY: prepared header, valid length, and CALLBACK_NULL needs no
        // completion routine.
        let code = unsafe { waveOutWrite(device, &mut buffer.header, header_size()) };
        if code != 0 {
            // SAFETY: the header was prepared just above.
            unsafe {
                let _ = waveOutUnprepareHeader(device, &mut buffer.header, header_size());
            }
            return Err(format!(
                "could not write audio output: {}",
                error_text(code)
            ));
        }
        Ok(buffer)
    }

    fn reap_output(device: HWAVEOUT, inflight: &mut Vec<Box<PlayBuf>>) {
        let mut index = 0;
        while index < inflight.len() {
            if inflight[index].header.dwFlags & WHDR_DONE != 0 {
                let mut buffer = inflight.swap_remove(index);
                // SAFETY: the driver marked this header done, so it is no
                // longer in use.
                unsafe {
                    let _ = waveOutUnprepareHeader(device, &mut buffer.header, header_size());
                }
            } else {
                index += 1;
            }
        }
    }

    struct InBuf {
        header: WAVEHDR,
        data: Vec<u8>,
    }

    struct Input(HWAVEIN);

    // SAFETY: the handle is used only by whichever thread owns the Recorder.
    // Moving the Recorder moves that sole ownership; it never shares the
    // device between threads.
    unsafe impl Send for Input {}

    pub struct Recorder {
        device: Option<Input>,
        buffers: Vec<Box<InBuf>>,
        /// Completed chunks beyond the one returned, when a capture buffer held
        /// more than one contract chunk.
        pending: VecDeque<Vec<u8>>,
    }

    impl Recorder {
        pub fn new() -> Result<Self, String> {
            let device = open_input()?;
            let mut recorder = Self {
                device: Some(Input(device)),
                buffers: Vec::with_capacity(CAPTURE_BUFFERS),
                pending: VecDeque::new(),
            };
            if let Err(error) = recorder.arm() {
                recorder.stop();
                return Err(error);
            }
            Ok(recorder)
        }

        /// Queue the ring and start the device. On failure `stop` unwinds
        /// whatever was prepared or queued.
        fn arm(&mut self) -> Result<(), String> {
            let Some(device) = self.device.as_ref().map(|input| input.0) else {
                return Err("audio input stopped".to_string());
            };
            for _ in 0..CAPTURE_BUFFERS {
                let mut buffer = Box::new(InBuf {
                    header: WAVEHDR::default(),
                    data: vec![0u8; CAPTURE_CHUNK_BYTES],
                });
                buffer.header.lpData = PSTR(buffer.data.as_mut_ptr());
                buffer.header.dwBufferLength = buffer.data.len() as u32;
                // SAFETY: the header points at `buffer.data`'s own allocation.
                let code =
                    unsafe { waveInPrepareHeader(device, &mut buffer.header, header_size()) };
                if code != 0 {
                    return Err(format!(
                        "could not prepare the microphone: {}",
                        error_text(code)
                    ));
                }
                self.buffers.push(buffer);
            }
            for buffer in self.buffers.iter_mut() {
                // SAFETY: every header was prepared above and is not shared.
                let code = unsafe { waveInAddBuffer(device, &mut buffer.header, header_size()) };
                if code != 0 {
                    return Err(format!(
                        "could not queue microphone audio: {}",
                        error_text(code)
                    ));
                }
            }
            // SAFETY: the ring is queued; starting only enables the device.
            let code = unsafe { waveInStart(device) };
            if code != 0 {
                return Err(format!(
                    "could not start the microphone: {}",
                    error_text(code)
                ));
            }
            Ok(())
        }

        pub fn read(&mut self) -> Option<Vec<u8>> {
            if let Some(chunk) = self.pending.pop_front() {
                return Some(chunk);
            }
            let Some(device) = self.device.as_ref().map(|input| input.0) else {
                return None;
            };
            for index in 0..self.buffers.len() {
                if self.buffers[index].header.dwFlags & WHDR_DONE == 0 {
                    continue;
                }
                let recorded = (self.buffers[index].header.dwBytesRecorded as usize)
                    .min(self.buffers[index].data.len());
                let chunks = split_pcm(&self.buffers[index].data[..recorded], CAPTURE_CHUNK_BYTES);

                if let Err(error) = requeue_input(device, &mut self.buffers[index]) {
                    // Keep this buffer out of rotation instead of retrying on
                    // every poll; the rest of the ring still carries audio.
                    eprintln!("remote-agent: audio input: {error}");
                    self.buffers[index].header.dwFlags = 0;
                }

                if !chunks.is_empty() {
                    let mut chunks = chunks.into_iter();
                    let first = chunks.next().expect("chunks is not empty");
                    self.pending.extend(chunks);
                    return Some(first);
                }
            }
            None
        }

        pub fn stop(&mut self) {
            let Some(input) = self.device.take() else {
                return;
            };
            // SAFETY: reset returns every queued buffer to this thread before
            // unprepare and close run.
            unsafe {
                let _ = waveInReset(input.0);
            }
            for buffer in self.buffers.iter_mut() {
                // SAFETY: reset marked every queued header done.
                unsafe {
                    let _ = waveInUnprepareHeader(input.0, &mut buffer.header, header_size());
                }
            }
            // SAFETY: no header remains prepared.
            unsafe {
                let _ = waveInClose(input.0);
            }
            self.buffers.clear();
            self.pending.clear();
        }
    }

    impl Drop for Recorder {
        fn drop(&mut self) {
            self.stop();
        }
    }

    fn open_input() -> Result<HWAVEIN, String> {
        let format = wave_format();
        let mut device = HWAVEIN::default();
        let pointer: *mut HWAVEIN = &mut device;
        // SAFETY: `format` is a valid PCM WAVEFORMATEX for `pointer`; with
        // CALLBACK_NULL `read` polls WHDR_DONE itself.
        let code = unsafe {
            waveInOpen(
                Some(pointer),
                WAVE_MAPPER,
                &format,
                None,
                None,
                CALLBACK_NULL,
            )
        };
        if code != 0 {
            return Err(format!(
                "could not open the default microphone: {}",
                error_text(code)
            ));
        }
        Ok(device)
    }

    /// Re-arm a finished capture buffer. The driver leaves a done header
    /// prepared, so unprepare first: that clears DONE and the recorded count
    /// rather than carrying them into the next round.
    fn requeue_input(device: HWAVEIN, buffer: &mut InBuf) -> Result<(), String> {
        // SAFETY: the header is done and owned by this thread.
        unsafe {
            let _ = waveInUnprepareHeader(device, &mut buffer.header, header_size());
        }
        buffer.header.dwFlags = 0;
        buffer.header.dwBytesRecorded = 0;
        buffer.header.dwBufferLength = buffer.data.len() as u32;
        buffer.header.lpData = PSTR(buffer.data.as_mut_ptr());
        // SAFETY: fresh header over the same stable buffer allocation.
        let code = unsafe { waveInPrepareHeader(device, &mut buffer.header, header_size()) };
        if code != 0 {
            return Err(format!(
                "could not re-prepare the microphone: {}",
                error_text(code)
            ));
        }
        // SAFETY: prepared above; queueing starts the next capture.
        let code = unsafe { waveInAddBuffer(device, &mut buffer.header, header_size()) };
        if code != 0 {
            // SAFETY: prepared above, not queued.
            unsafe {
                let _ = waveInUnprepareHeader(device, &mut buffer.header, header_size());
            }
            return Err(format!(
                "could not requeue microphone audio: {}",
                error_text(code)
            ));
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_wire_format_matches_the_contract() {
        assert_eq!(SAMPLE_RATE, 16_000);
        assert_eq!(CHANNELS, 1);
        assert_eq!(SAMPLE_FORMAT, "s16le");
        assert_eq!(FRAME_BYTES, 2);
        assert_eq!(CAPTURE_CHUNK_BYTES % FRAME_BYTES, 0);
    }

    #[test]
    fn a_capture_chunk_is_twenty_to_fifty_milliseconds() {
        let millis =
            CAPTURE_CHUNK_BYTES as u64 * 1_000 / (u64::from(SAMPLE_RATE) * FRAME_BYTES as u64);
        assert!((20..=50).contains(&millis), "capture chunk is {millis} ms");
    }

    #[test]
    fn pcm_chunks_must_be_whole_non_empty_samples() {
        assert!(validate_pcm(&[0, 0]).is_ok());
        assert!(validate_pcm(&vec![0u8; MAX_CHUNK_BYTES]).is_ok());
        assert!(validate_pcm(&[]).is_err());
        assert!(validate_pcm(&[0]).is_err());
        assert!(validate_pcm(&[0, 0, 0]).is_err());
        assert!(validate_pcm(&vec![0u8; MAX_CHUNK_BYTES + 2]).is_err());
    }

    #[test]
    fn splitting_keeps_every_complete_sample_in_order() {
        let pcm: Vec<u8> = (0..12).collect();
        let chunks = split_pcm(&pcm, 4);
        assert_eq!(
            chunks,
            vec![vec![0, 1, 2, 3], vec![4, 5, 6, 7], vec![8, 9, 10, 11]]
        );
    }

    #[test]
    fn splitting_drops_a_partial_trailing_sample_smaller_than_a_chunk() {
        // 3 samples and a stray byte: the stray byte is not a sample.
        let pcm = [1u8, 2, 3, 4, 5, 6, 7];
        let chunks = split_pcm(&pcm, 4);
        assert_eq!(chunks, vec![vec![1, 2, 3, 4], vec![5, 6]]);
    }

    #[test]
    fn a_chunk_size_below_a_frame_still_cuts_on_frame_boundaries() {
        let pcm = [1u8, 2, 3, 4, 5];
        assert_eq!(split_pcm(&pcm, 1), vec![vec![1, 2], vec![3, 4]]);
        assert!(split_pcm(&[7], 4).is_empty());
        assert!(split_pcm(&[], 4).is_empty());
    }

    #[cfg(not(windows))]
    #[test]
    fn off_windows_the_audio_stubs_are_honest() {
        assert!(!available());
        assert_eq!(
            Player::new().err().expect("no speaker off Windows"),
            NON_WINDOWS
        );
        assert_eq!(
            Recorder::new().err().expect("no microphone off Windows"),
            NON_WINDOWS
        );

        let mut player = Player { _private: () };
        assert_eq!(player.play(&[0, 0]), Err(NON_WINDOWS.to_string()));
        player.stop();

        let mut recorder = Recorder { _private: () };
        assert_eq!(recorder.read(), None);
        recorder.stop();
    }
}
