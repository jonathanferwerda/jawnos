//! The audio block loop's hand-off to disk.
//!
//! A capture deadline of one period (1.33 ms at 64 frames / 48 kHz) cannot
//! afford a seek, a header rewrite or a stalled filesystem: a missed deadline
//! is a glitch in the take. So the audio side only copies a block into a
//! bounded queue and returns; a writer thread owns the [`WavWriter`] and does
//! every write, seek and sync. [`DiskWriter::push`] never blocks.
//!
//! Dropping is deliberate. If the queue is full — the disk fell behind, the
//! page cache is being written back, the machine stalled — the block is
//! **dropped** and its frames are counted ([`DiskWriter::dropped_frames`]).
//! A gap in a take is bad; blocking the audio thread past its deadline is
//! worse, because it costs every later block too. The take report carries the
//! count so the person learns the take has a gap, rather than the engine
//! pretending a late block arrived on time.
//!
//! The blocks themselves are pooled: the writer thread returns each written
//! block's buffer to a bounded pool ([`POOL_CAPACITY`]) and `push` reuses a
//! pooled buffer instead of allocating per period, allocating only when the
//! pool is empty. Every pool operation is a `try_`, so the pool can never
//! make `push` block either.
//!
//! A dead writer is not a drop. If the writer thread exits on a write error
//! (a full disk, say) it sets a flag before dying, and `push` then returns
//! [`PushError::WriterGone`] instead of counting frames nobody will write:
//! the caller aborts the take with that error rather than recording to
//! nowhere until the deadline. A clean [`DiskWriter::finish`] never sets the
//! flag.
//!
//! The writer thread rewrites the header sizes on a cadence (~2 s of audio,
//! not per block) and again in [`DiskWriter::finish`]. Between syncs the header
//! describes an older, shorter prefix of the file: never more samples than are
//! actually on disk, so a killed take is still a valid WAV. The tail since the
//! last sync is not counted in its sizes, which is the price of not seeking on
//! every block; a clean take always ends with an exact header.

use std::fmt;
use std::fs;
use std::io;
use std::path::Path;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{self, Receiver, SyncSender, TrySendError};
use std::sync::Arc;
use std::thread::{self, JoinHandle};

use crate::wav::{WavError, WavWriter};

/// Frames per header sync: two seconds of audio, so the seek cost is paid
/// once every couple of seconds instead of every beat. A killed take loses
/// at most the last sync interval from its header, not its samples.
const SYNC_SECONDS: u64 = 2;

/// A block as it crosses the queue: interleaved i16 samples, already the
/// on-disk format, so the writer thread does no conversion.
type Block = Vec<i16>;

/// How many written buffers the pool retains for reuse. At a 64-frame period
/// a block is 128 samples, so a full pool is 64 blocks of queue the writer
/// has already drained — generous headroom for the pool to stay warm without
/// retaining a take's worth of audio in RAM.
const POOL_CAPACITY: usize = 64;

/// Why a [`DiskWriter::push`] was refused outright, as opposed to dropping
/// its block like a full queue does.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PushError {
    /// The writer thread is gone: it exited on a write error and no frame
    /// pushed from now on will reach the file. The take must abort with this
    /// error rather than run to its full duration writing nowhere.
    WriterGone,
}

impl fmt::Display for PushError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            PushError::WriterGone => write!(
                f,
                "the disk writer thread is gone (its last write failed); \
                 the take cannot continue"
            ),
        }
    }
}

impl std::error::Error for PushError {}

/// The audio side's handle to a writer thread. See the module docs for the
/// drop policy and the header sync cadence.
pub struct DiskWriter {
    sender: SyncSender<Block>,
    /// Written buffers waiting to be reused, returned by the writer thread.
    pool: Receiver<Block>,
    /// This side's end of the pool, to recycle a buffer the queue refused.
    pool_tx: SyncSender<Block>,
    /// Set by the writer thread on exit-by-error, before it dies. A clean
    /// finish never sets it.
    dead: Arc<AtomicBool>,
    channels: u16,
    dropped: u64,
    handle: JoinHandle<Result<u64, WavError>>,
}

impl DiskWriter {
    /// Start a writer thread for `path`. `queue_blocks` is how many blocks may
    /// be waiting before the audio side starts dropping.
    ///
    /// The WAV is created here, on the caller's thread, so a bad path or an
    /// unwritable directory fails before any audio is captured.
    pub fn spawn(
        path: &Path,
        rate: u32,
        channels: u16,
        period: usize,
        queue_blocks: usize,
    ) -> Result<DiskWriter, WavError> {
        if queue_blocks == 0 {
            return Err(WavError::BadShape(
                "the disk queue needs room for at least one block",
            ));
        }
        let writer = WavWriter::create(path, rate, channels, period)?;
        let sync_frames = (u64::from(rate) * SYNC_SECONDS).max(1);

        // A bounded mpsc channel is the queue: `try_send` is the non-blocking
        // hand-off and `recv` is the writer's pull. The pool is the same
        // shape in reverse: the writer `try_send`s each written buffer back
        // and `push` `try_recv`s one before allocating.
        let (sender, receiver) = mpsc::sync_channel::<Block>(queue_blocks);
        let (pool_tx, pool) = mpsc::sync_channel::<Block>(POOL_CAPACITY);
        let dead = Arc::new(AtomicBool::new(false));
        let writer_pool = pool_tx.clone();
        let writer_dead = Arc::clone(&dead);
        let handle = match thread::Builder::new()
            .name("jawn-audio-disk".to_string())
            .spawn(move || writer_thread(writer, receiver, sync_frames, writer_pool, writer_dead))
        {
            Ok(handle) => handle,
            Err(error) => {
                // No thread, no take: do not leave an empty WAV behind.
                let _ = fs::remove_file(path);
                return Err(WavError::Io(error));
            }
        };

        Ok(DiskWriter {
            sender,
            pool,
            pool_tx,
            dead,
            channels,
            dropped: 0,
            handle,
        })
    }

    /// Hand one block of interleaved i16 samples to the thread. Never blocks:
    /// if the queue is full the block is dropped and its frames counted.
    /// On success returns the number of frames dropped from this block
    /// (0 = all accepted).
    ///
    /// A block that is not a whole number of frames is refused the same way —
    /// counted, not queued — so one malformed block cannot poison the take.
    ///
    /// If the writer thread is gone (it exited on a write error), returns
    /// [`PushError::WriterGone`] instead: the frames are still counted as
    /// dropped, but the error is the point — the caller must abort the take
    /// rather than keep capturing to nowhere.
    ///
    /// The copy that carries ownership to the thread reuses a buffer the
    /// writer thread returned to the pool after writing it, allocating only
    /// when the pool is empty. Every step is a `try_`, so neither the pool
    /// nor the queue can make this wait.
    pub fn push(&mut self, samples: &[i16]) -> Result<usize, PushError> {
        let channels = usize::from(self.channels);
        if channels == 0 {
            // Unreachable: `spawn` refuses a zero-channel WAV. Divide only
            // after this guard so a bad shape cannot panic the audio thread.
            return Ok(0);
        }
        let frames = samples.len() / channels;
        if samples.len() % channels != 0 {
            self.dropped += frames as u64;
            return Ok(frames);
        }
        if self.dead.load(Ordering::Acquire) {
            self.dropped += frames as u64;
            return Err(PushError::WriterGone);
        }
        let mut block = match self.pool.try_recv() {
            Ok(mut pooled) => {
                pooled.clear();
                pooled
            }
            Err(_) => Vec::new(),
        };
        block.resize(samples.len(), 0);
        block.copy_from_slice(samples);
        match self.sender.try_send(block) {
            Ok(()) => Ok(0),
            Err(TrySendError::Full(block)) => {
                // Queue full: the block is dropped like always, and its
                // buffer goes back to the pool for the next attempt instead
                // of being freed. `try_send` keeps this non-blocking even
                // when the pool itself is full.
                self.dropped += frames as u64;
                let _ = self.pool_tx.try_send(block);
                Ok(frames)
            }
            Err(TrySendError::Disconnected(_)) => {
                // The receiver is gone, so the writer thread has exited —
                // the flag check above can lose this race by a hair, and a
                // disconnected queue is the same fact told the other way.
                self.dropped += frames as u64;
                Err(PushError::WriterGone)
            }
        }
    }

    /// Whether the writer thread has exited on a write error. `push` reports
    /// the same fact as [`PushError::WriterGone`]; this is for a caller that
    /// wants to poll without offering a block.
    pub fn writer_dead(&self) -> bool {
        self.dead.load(Ordering::Acquire)
    }

    /// Frames dropped since the writer started because the queue was full.
    ///
    /// Read it before [`DiskWriter::finish`], which consumes the handle.
    pub fn dropped_frames(&self) -> u64 {
        self.dropped
    }

    /// Close the queue, join the thread, finish the WAV and return the frames
    /// written.
    ///
    /// Safe after any number of drops: the frames written plus
    /// [`DiskWriter::dropped_frames`] account for every frame pushed. The
    /// header is always synced before the file is closed.
    pub fn finish(self) -> Result<u64, WavError> {
        let DiskWriter { sender, handle, .. } = self;
        // Dropping the sender closes the channel, which ends the thread's loop
        // and lets it finish the WAV.
        drop(sender);
        match handle.join() {
            Ok(result) => result,
            Err(_) => Err(WavError::Io(io::Error::new(
                io::ErrorKind::Other,
                "the disk writer thread panicked",
            ))),
        }
    }
}

/// The writer thread: drain the queue, write with the header sync deferred to
/// a cadence, return each written block's buffer to the pool, and finish the
/// WAV when the sender is closed.
///
/// Every exit-by-error sets `dead` before returning, so a `push` racing the
/// dying thread learns the writer is gone from the flag even before the
/// queue disconnects. The clean finish path — the sender closed by
/// [`DiskWriter::finish`] — leaves the flag clear; only a failed final sync
/// sets it, and by then nobody can push again anyway.
fn writer_thread(
    mut writer: WavWriter,
    receiver: Receiver<Block>,
    sync_frames: u64,
    pool_tx: SyncSender<Block>,
    dead: Arc<AtomicBool>,
) -> Result<u64, WavError> {
    let channels = usize::from(writer.channels());
    let mut since_sync = 0u64;
    while let Ok(block) = receiver.recv() {
        if let Err(error) = writer.write_i16_unsynced(&block) {
            // Best effort: keep the header honest about what did reach disk,
            // then report the failure to `finish`.
            let _ = writer.sync();
            dead.store(true, Ordering::Release);
            return Err(error);
        }
        since_sync += (block.len() / channels) as u64;
        if since_sync >= sync_frames {
            if let Err(error) = writer.sync() {
                dead.store(true, Ordering::Release);
                return Err(error);
            }
            since_sync = 0;
        }
        // Written: the buffer is the pool's now. `try_send` because a full
        // pool must free the buffer, never stall the writer thread.
        let _ = pool_tx.try_send(block);
    }
    match writer.finish() {
        Ok(frames) => Ok(frames),
        Err(error) => {
            dead.store(true, Ordering::Release);
            Err(error)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::path::PathBuf;
    use std::sync::mpsc::channel;

    /// A path under the system temp directory, removed however the test ends.
    struct TempWav {
        path: PathBuf,
    }

    impl TempWav {
        fn new(name: &str) -> Self {
            let path = std::env::temp_dir().join(format!(
                "jawn-audio-disk-{}-{name}.wav",
                std::process::id()
            ));
            let _ = fs::remove_file(&path);
            TempWav { path }
        }
    }

    impl Drop for TempWav {
        fn drop(&mut self) {
            let _ = fs::remove_file(&self.path);
        }
    }

    fn u32_at(bytes: &[u8], offset: usize) -> u32 {
        u32::from_le_bytes([
            bytes[offset],
            bytes[offset + 1],
            bytes[offset + 2],
            bytes[offset + 3],
        ])
    }

    /// The deterministic drop test: a consumer held at the gate cannot drain
    /// the queue, so the second push must find it full. No timing involved.
    #[test]
    fn a_full_queue_drops_the_block_and_counts_its_frames() {
        let temp = TempWav::new("full-queue");
        let writer = WavWriter::create(&temp.path, 48_000, 2, 4).expect("create");
        let (sender, receiver) = mpsc::sync_channel::<Block>(1);
        let (pool_tx, pool) = mpsc::sync_channel::<Block>(POOL_CAPACITY);
        let dead = Arc::new(AtomicBool::new(false));
        let (gate_tx, gate_rx) = channel::<()>();
        let thread_dead = Arc::clone(&dead);
        let disk_pool_tx = pool_tx.clone();
        let handle = thread::spawn(move || {
            gate_rx.recv().expect("gate");
            writer_thread(writer, receiver, 1_000_000, pool_tx, thread_dead)
        });
        let mut disk = DiskWriter {
            sender,
            pool,
            pool_tx: disk_pool_tx,
            dead: Arc::clone(&dead),
            channels: 2,
            dropped: 0,
            handle,
        };

        assert_eq!(disk.push(&[1, 2, 3, 4]), Ok(0), "one block queued");
        // The writer is still at the gate, so the queue of one is full.
        assert_eq!(disk.push(&[5, 6, 7, 8]), Ok(2), "two frames dropped");
        assert_eq!(disk.dropped_frames(), 2);

        gate_tx.send(()).expect("open gate");
        drop(gate_tx);
        let frames = disk.finish().expect("finish");
        assert_eq!(frames, 2, "only the accepted block was written");
        assert!(!dead.load(Ordering::Acquire), "a clean finish is not a death");

        let bytes = fs::read(&temp.path).expect("read");
        assert_eq!(u32_at(&bytes, 40), 2 * 2 * 2, "header covers one block");
        assert_eq!(bytes.len(), crate::wav::HEADER_LEN + 8);
    }

    #[test]
    fn a_block_that_is_not_whole_frames_is_refused_and_counted() {
        let temp = TempWav::new("malformed");
        let mut disk = DiskWriter::spawn(&temp.path, 48_000, 2, 4, 4).expect("spawn");
        assert_eq!(disk.push(&[1, 2, 3]), Ok(1), "one whole frame exists");
        assert_eq!(disk.dropped_frames(), 1);
        assert_eq!(disk.finish().expect("finish"), 0);
    }

    /// A writer that dies on a write error must refuse later pushes, not
    /// drop them silently: the flag is set before the dying thread signals,
    /// so the push after the signal sees it deterministically.
    #[test]
    fn a_dead_writer_is_a_distinct_error_not_a_silent_drop() {
        let (sender, receiver) = mpsc::sync_channel::<Block>(4);
        let (pool_tx, pool) = mpsc::sync_channel::<Block>(POOL_CAPACITY);
        let dead = Arc::new(AtomicBool::new(false));
        let (ack_tx, ack_rx) = channel::<()>();
        let thread_dead = Arc::clone(&dead);
        let handle = thread::spawn(move || {
            drop(receiver);
            thread_dead.store(true, Ordering::Release);
            let _ = ack_tx.send(());
            Ok(0u64)
        });
        let mut disk = DiskWriter {
            sender,
            pool,
            pool_tx,
            dead: Arc::clone(&dead),
            channels: 2,
            dropped: 0,
            handle,
        };

        ack_rx.recv().expect("the writer set its flag before dying");
        assert!(disk.writer_dead());
        assert_eq!(
            disk.push(&[1, 2, 3, 4]),
            Err(PushError::WriterGone),
            "not a silent drop: the caller must abort the take"
        );
        assert_eq!(disk.dropped_frames(), 2, "the lost frames are still counted");
        assert_eq!(disk.finish().expect("join the dead writer"), 0);
    }

    /// The writer returns each written block's own buffer to the pool, so the
    /// next push reuses it instead of allocating. Joining the writer first
    /// makes the return deterministic: it happens before the thread can see
    /// the closed queue and exit.
    #[test]
    fn written_buffers_return_to_the_pool() {
        let temp = TempWav::new("pool");
        let writer = WavWriter::create(&temp.path, 48_000, 2, 4).expect("create");
        let (sender, receiver) = mpsc::sync_channel::<Block>(4);
        let (pool_tx, pool) = mpsc::sync_channel::<Block>(POOL_CAPACITY);
        let dead = Arc::new(AtomicBool::new(false));
        let handle = thread::spawn({
            let dead = Arc::clone(&dead);
            move || writer_thread(writer, receiver, 1_000_000, pool_tx, dead)
        });

        sender.send(vec![9, 8, 7, 6]).expect("queue one block");
        drop(sender);
        assert_eq!(handle.join().expect("writer thread").expect("finish"), 2);
        assert!(!dead.load(Ordering::Acquire), "a clean writer is not dead");

        let pooled = pool.try_recv().expect("the written buffer came back");
        assert_eq!(pooled, vec![9, 8, 7, 6], "the same block, ready to reuse");
        assert!(
            pool.try_recv().is_err(),
            "exactly the one written buffer is pooled"
        );
    }

    #[test]
    fn the_header_sync_is_two_seconds_not_a_beat() {
        // The 120 bpm click is one beat per 0.5 s; syncing on every beat
        // stalled the writers and underran the playback in the P2 gate.
        assert_eq!(SYNC_SECONDS, 2);
        assert_eq!(48_000 * SYNC_SECONDS, 96_000);
    }
}
