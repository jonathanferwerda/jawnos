//! Pure-Rust acoustic echo cancellation for a mono microphone against the
//! engine's own output.
//!
//! The engine owns the output when it is managed, so it already holds the exact
//! reference the room hears: the block it wrote on the previous period. A
//! partitioned block frequency-domain adaptive filter (PBFDAF) learns the
//! speaker-to-microphone path, including the acoustic delay, and subtracts the
//! echo from the microphone. Everything is plain Rust: no C library, no model,
//! no allocation after [`EchoCanceller::new`].
//!
//! The filter block is 256 frames and the default span is 16 partitions — 4096
//! taps, 85 ms at 48 kHz — which covers the laptop's hardware and capture
//! latency plus the room's short tail. Input frames of any length are buffered
//! into those blocks and delivered back in order, delayed by at most one
//! internal block; the engine's 256/1024-frame loop and its 192-frame ALSA loop
//! both use the same code.
//!
//! The update is constrained (overlap-save) so the learned impulse response
//! stays causal, and normalized per frequency bin so quiet and loud playback
//! adapt at the same rate. A reference silence leaves the filter untouched: a
//! person talking while nothing plays passes through at unity.


/// Frames in one internal filter block. 256 at 48 kHz is 5.3 ms; the FFT is
/// twice this because overlap-save holds the previous and current blocks.
pub const AEC_BLOCK: usize = 256;

/// Filter partitions. `partitions * AEC_BLOCK` taps is the echo path length:
/// 16 * 256 = 4096 samples, about 85 ms at 48 kHz. The managed engine gives the
/// canceller the block it played last, and the microphone capture's own 20 ms
/// buffering and the built-in speakers' latency sit inside that span with room
/// to spare; keeping it 16 halves the update cost of a 48 kHz stereo desktop.
pub const AEC_PARTITIONS: usize = 16;

/// How many 256-frame blocks one filter update spans. Adaptation every two
/// blocks (about 11 ms) still converges in under two seconds of playback and
/// halves the constrained frequency-domain update's FFTs; the filtered output
/// still runs every block.
const AEC_UPDATE_BLOCKS: usize = 2;

/// Step size for the normalized frequency-domain update. A little below one
/// keeps double-talk and the near-end voice from pulling the filter away while
/// still converging within a second or two of playback.
const AEC_STEP: f32 = 0.45;

/// Floor on the per-bin reference power, as a fraction of the block's average
/// power. A bin the reference barely excites must not divide by almost nothing
/// when the near-end voice or room noise supplies the error; a speech signal
/// concentrates its energy in a few bins, so two runs at the same level still
/// have very different per-bin powers.
const AEC_POWER_FLOOR: f32 = 0.02;

/// Floor on the per-bin reference power, so silence cannot divide by zero.
const AEC_EPSILON: f32 = 1.0e-6;

#[derive(Clone, Copy, Debug, Default)]
struct Cpx {
    re: f32,
    im: f32,
}

impl Cpx {
    #[inline]
    fn new(re: f32, im: f32) -> Self {
        Cpx { re, im }
    }
    #[inline]
    fn add(self, other: Cpx) -> Cpx {
        Cpx::new(self.re + other.re, self.im + other.im)
    }
    #[inline]
    fn sub(self, other: Cpx) -> Cpx {
        Cpx::new(self.re - other.re, self.im - other.im)
    }
    #[inline]
    fn mul(self, other: Cpx) -> Cpx {
        Cpx::new(
            self.re * other.re - self.im * other.im,
            self.re * other.im + self.im * other.re,
        )
    }
    #[inline]
    fn conj(self) -> Cpx {
        Cpx::new(self.re, -self.im)
    }
}

/// A radix-2, in-place, decimation-in-time FFT of one fixed power-of-two size.
/// The bit reversal and twiddles are built once; `run` only reads them.
struct Fft {
    len: usize,
    twiddle: Vec<Cpx>,
    bitrev: Vec<u32>,
}

impl Fft {
    fn new(len: usize) -> Self {
        assert!(len >= 2 && len.is_power_of_two(), "FFT length must be a power of two");
        let bits = len.trailing_zeros();
        let mut bitrev = vec![0u32; len];
        for (index, slot) in bitrev.iter_mut().enumerate() {
            let mut source = index as u32;
            let mut reversed = 0u32;
            for _ in 0..bits {
                reversed = (reversed << 1) | (source & 1);
                source >>= 1;
            }
            *slot = reversed;
        }
        let twiddle = (0..len / 2)
            .map(|k| {
                let angle = -2.0 * std::f64::consts::PI * k as f64 / len as f64;
                Cpx::new(angle.cos() as f32, angle.sin() as f32)
            })
            .collect();
        Fft { len, twiddle, bitrev }
    }

    fn run(&self, buf: &mut [Cpx], inverse: bool) {
        let n = self.len;
        if n < 2 || buf.len() < n {
            return;
        }
        for index in 0..n {
            let mirror = self.bitrev[index] as usize;
            if mirror > index {
                buf.swap(index, mirror);
            }
        }
        let mut span = 2;
        while span <= n {
            let half = span / 2;
            let stride = n / span;
            let mut base = 0;
            while base < n {
                for k in 0..half {
                    let w = self.twiddle[k * stride];
                    let w = if inverse { w.conj() } else { w };
                    let u = buf[base + k];
                    let v = buf[base + k + half].mul(w);
                    buf[base + k] = u.add(v);
                    buf[base + k + half] = u.sub(v);
                }
                base += span;
            }
            span <<= 1;
        }
        if inverse {
            let scale = 1.0 / n as f32;
            for value in buf[..n].iter_mut() {
                value.re *= scale;
                value.im *= scale;
            }
        }
    }
}

/// One mono echo canceller. Construct it on the setup thread; [`process`] is
/// wait-free and allocates nothing, so it is safe on the audio callback.
///
/// [`process`]: EchoCanceller::process
pub struct EchoCanceller {
    rate: u32,
    block: usize,
    fft_len: usize,
    partitions: usize,
    fft: Fft,
    /// Filter spectra, one length-`fft_len` vector per partition. Each is the
    /// transform of a causal length-`block` impulse response zero-padded to
    /// `fft_len`.
    filter: Vec<Vec<Cpx>>,
    /// Ring of reference overlap-save spectra: `[previous_block, current]` each.
    history: Vec<Vec<Cpx>>,
    /// Slot of the most recent reference block in `history`.
    history_pos: usize,
    started: bool,
    /// Previous reference block, the first half of the next overlap-save input.
    previous_ref: Vec<f32>,
    /// Per-bin reference power over the active history, with a floor tied to
    /// the block's average power, recomputed per block.
    power: Vec<f32>,
    /// Consecutive blocks whose reference was silent. After the filter span
    /// of silence there is no echo left to cancel, so the block passes the
    /// microphone through without running the FFTs; a paused show costs the
    /// engine almost nothing.
    silent_run: usize,
    /// Block counter for [`AEC_UPDATE_BLOCKS`].
    update_tick: u64,
    /// Scratch for the filtered spectrum and the gradient.
    y_freq: Vec<Cpx>,
    grad_freq: Vec<Cpx>,
    /// Time-domain work buffers, length `fft_len`.
    work: Vec<Cpx>,
    /// Pending input before it fills one internal block.
    pending_mic: Vec<f32>,
    pending_ref: Vec<f32>,
    filled: usize,
    /// Delivered output waiting for the caller's next block size. A small
    /// latency of at most one internal block comes from filling the first
    /// frame; the queue itself never grows without bound.
    queue: Vec<f32>,
    queue_head: usize,
    queue_len: usize,
    /// Per-call scratch, allocated once.
    mic_block: Vec<f32>,
    ref_block: Vec<f32>,
    out_block: Vec<f32>,
}

impl EchoCanceller {
    /// Create a canceller for `rate` (the engine's 48 kHz) whose caller may
    /// deliver blocks up to `max_frames` samples long. `max_frames` sizes the
    /// output queue; a larger block is clamped rather than allocated for.
    pub fn new(rate: u32, max_frames: usize) -> Self {
        let block = AEC_BLOCK;
        let fft_len = block * 2;
        let partitions = AEC_PARTITIONS;
        let max_frames = max_frames.max(1);
        let queue_capacity = max_frames + (partitions.min(4) + 2) * block;
        EchoCanceller {
            rate,
            block,
            fft_len,
            partitions,
            fft: Fft::new(fft_len),
            filter: vec![vec![Cpx::default(); fft_len]; partitions],
            history: vec![vec![Cpx::default(); fft_len]; partitions],
            history_pos: 0,
            started: false,
            previous_ref: vec![0.0; block],
            power: vec![0.0; fft_len],
            silent_run: 0,
            update_tick: 0,
            y_freq: vec![Cpx::default(); fft_len],
            grad_freq: vec![Cpx::default(); fft_len],
            work: vec![Cpx::default(); fft_len],
            pending_mic: vec![0.0; block],
            pending_ref: vec![0.0; block],
            filled: 0,
            queue: vec![0.0; queue_capacity],
            queue_head: 0,
            queue_len: 0,
            mic_block: vec![0.0; block],
            ref_block: vec![0.0; block],
            out_block: vec![0.0; block],
        }
    }

    /// The sample rate this canceller was built for.
    pub fn rate(&self) -> u32 {
        self.rate
    }

    /// The echo path span in samples (`partitions * block`).
    pub fn taps(&self) -> usize {
        self.partitions * self.block
    }

    /// The echo path span in milliseconds.
    pub fn span_ms(&self) -> f32 {
        if self.rate == 0 {
            0.0
        } else {
            1000.0 * self.taps() as f32 / self.rate as f32
        }
    }

    /// Clear the learned filter and all buffered audio, as if just created.
    pub fn reset(&mut self) {
        for h in &mut self.filter {
            h.fill(Cpx::default());
        }
        for u in &mut self.history {
            u.fill(Cpx::default());
        }
        self.history_pos = 0;
        self.started = false;
        self.previous_ref.fill(0.0);
        self.power.fill(0.0);
        self.silent_run = 0;
        self.update_tick = 0;
        self.y_freq.fill(Cpx::default());
        self.grad_freq.fill(Cpx::default());
        self.work.fill(Cpx::default());
        self.pending_mic.fill(0.0);
        self.pending_ref.fill(0.0);
        self.filled = 0;
        self.queue.fill(0.0);
        self.queue_head = 0;
        self.queue_len = 0;
        self.mic_block.fill(0.0);
        self.ref_block.fill(0.0);
        self.out_block.fill(0.0);
    }

    /// Process one engine block: `mic` is the raw microphone, `reference` the
    /// engine output the room heard, and `out` receives the echo-cancelled
    /// microphone. The three are the same length in the engine; shorter slices
    /// are handled by processing the common prefix and writing silence after.
    pub fn process(&mut self, mic: &[f32], reference: &[f32], out: &mut [f32]) {
        let len = mic.len().min(reference.len()).min(out.len());
        for sample in out.iter_mut() {
            *sample = 0.0;
        }
        let mut pos = 0;
        while pos < len {
            let take = (self.block - self.filled).min(len - pos);
            self.pending_mic[self.filled..self.filled + take]
                .copy_from_slice(&mic[pos..pos + take]);
            self.pending_ref[self.filled..self.filled + take]
                .copy_from_slice(&reference[pos..pos + take]);
            self.filled += take;
            pos += take;
            if self.filled == self.block {
                self.process_block();
                self.filled = 0;
            }
        }
        self.drain(len, &mut out[..len]);
    }

    /// Drain up to `len` queued samples into `out`; a short queue is silence,
    /// which only happens while the first internal block is filling.
    fn drain(&mut self, len: usize, out: &mut [f32]) {
        let capacity = self.queue.len();
        let mut written = 0;
        while written < len && self.queue_len > 0 {
            let first = self.queue_head;
            let run = self.queue_len.min(len - written).min(capacity - first);
            out[written..written + run].copy_from_slice(&self.queue[first..first + run]);
            self.queue_head = (first + run) % capacity;
            self.queue_len -= run;
            written += run;
        }
    }

    fn push_block(&mut self) {
        let capacity = self.queue.len();
        for index in 0..self.block {
            if self.queue_len == capacity {
                // The caller asked for more than the queue was sized for; drop
                // the oldest sample rather than panic on the audio path.
                self.queue_head = (self.queue_head + 1) % capacity;
                self.queue_len -= 1;
            }
            let tail = (self.queue_head + self.queue_len) % capacity;
            self.queue[tail] = self.out_block[index];
            self.queue_len += 1;
        }
    }

    fn process_block(&mut self) {
        let block = self.block;
        let fft_len = self.fft_len;
        let partitions = self.partitions;

        // Overlap-save input: the previous reference block then this block.
        self.mic_block.copy_from_slice(&self.pending_mic);
        self.ref_block.copy_from_slice(&self.pending_ref);
        let silent = self
            .ref_block
            .iter()
            .all(|sample| sample.abs() < 1.0e-7);
        if silent {
            self.silent_run = self.silent_run.saturating_add(1);
        } else {
            self.silent_run = 0;
        }
        // Once the whole filter span has been silent the history is already
        // zero and no echo can remain; pass the microphone straight through
        // and keep the learned path for when playback returns.
        if self.silent_run > self.partitions {
            self.out_block.copy_from_slice(&self.mic_block);
            self.push_block();
            self.previous_ref.fill(0.0);
            return;
        }
        for index in 0..block {
            self.work[index] = Cpx::new(self.previous_ref[index], 0.0);
            self.work[block + index] = Cpx::new(self.ref_block[index], 0.0);
        }
        self.fft.run(&mut self.work, false);

        // Advance the history ring and store this reference spectrum.
        if self.started {
            self.history_pos = (self.history_pos + 1) % partitions;
        } else {
            self.started = true;
        }
        let current = self.history_pos;
        self.history[current].copy_from_slice(&self.work);

        // Filtered echo estimate: sum_k U_{t-k} * H_k.
        self.y_freq.fill(Cpx::default());
        for k in 0..partitions {
            let slot = (current + partitions - k) % partitions;
            let reference = &self.history[slot];
            let filter = &self.filter[k];
            for b in 0..fft_len {
                let product = reference[b].mul(filter[b]);
                self.y_freq[b] = self.y_freq[b].add(product);
            }
        }
        self.work.copy_from_slice(&self.y_freq);
        self.fft.run(&mut self.work, true);

        // Error = microphone - echo estimate; this is the cleaned voice. The
        // last block of the inverse transform is the current output block.
        for index in 0..block {
            let echo = self.work[block + index].re;
            self.out_block[index] = self.mic_block[index] - echo;
        }
        self.push_block();
        self.previous_ref.copy_from_slice(&self.ref_block);

        // A silent reference has no path information to teach: adapting on the
        // stale history while room noise supplies the error would pull the
        // learned filter away from the room. Keep the path for when sound returns.
        if silent {
            return;
        }

        self.update_tick = self.update_tick.wrapping_add(1);
        if self.update_tick % AEC_UPDATE_BLOCKS as u64 != 0 {
            return;
        }

        // Reference power per bin over the active partitions, with a floor
        // relative to the average bin power. Divide by the FFT length so the
        // average is comparable to one bin's power; without the floor a quiet
        // bin lets the near-end voice blow the filter up, and a scalar floor
        // would be too small for a speech signal's narrowband bins.
        let mut total = 0.0f32;
        self.power.fill(0.0);
        for k in 0..partitions {
            let slot = (current + partitions - k) % partitions;
            let reference = &self.history[slot];
            for b in 0..fft_len {
                let value = reference[b];
                let energy = value.re * value.re + value.im * value.im;
                self.power[b] += energy;
                total += energy;
            }
        }
        let floor = (total / fft_len as f32) * AEC_POWER_FLOOR + AEC_EPSILON;
        for bin in self.power.iter_mut() {
            *bin += floor;
        }

        // Error spectrum with the error in the second half, so the correlation
        // below lands on the causal filter lags.
        for index in 0..block {
            self.work[index] = Cpx::default();
            self.work[block + index] = Cpx::new(self.out_block[index], 0.0);
        }
        self.fft.run(&mut self.work, false);
        // Keep the error spectrum in a scratch we already own: `grad_freq`.
        self.grad_freq.copy_from_slice(&self.work);

        for k in 0..partitions {
            let slot = (current + partitions - k) % partitions;
            let reference = &self.history[slot];
            // G = conj(U) * E * mu / power, then constrain to the first block.
            for b in 0..fft_len {
                let conjugate = reference[b].conj().mul(self.grad_freq[b]);
                let scale = AEC_STEP / self.power[b];
                self.work[b] = Cpx::new(conjugate.re * scale, conjugate.im * scale);
            }
            self.fft.run(&mut self.work, true);
            for sample in &mut self.work[block..fft_len] {
                *sample = Cpx::default();
            }
            self.fft.run(&mut self.work, false);
            let filter = &mut self.filter[k];
            for b in 0..fft_len {
                filter[b] = filter[b].add(self.work[b]);
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::f32::consts::PI;

    struct Noise(u32);
    impl Noise {
        fn next(&mut self) -> f32 {
            let mut x = self.0;
            x ^= x << 13;
            x ^= x >> 17;
            x ^= x << 5;
            self.0 = x;
            ((x >> 8) & 0xffff) as f32 / 32768.0 - 1.0
        }
    }

    fn rms(samples: &[f32]) -> f32 {
        if samples.is_empty() {
            return 0.0;
        }
        (samples.iter().map(|v| v * v).sum::<f32>() / samples.len() as f32).sqrt()
    }

    /// A simple echo path: `delay` samples of pure delay then a short decaying
    /// FIR. This is what the speaker-to-microphone path looks like once the
    /// acoustic delay is included.
    fn echo(reference: &[f32], delay: usize, taps: &[f32]) -> Vec<f32> {
        let mut out = vec![0.0f32; reference.len()];
        for n in 0..reference.len() {
            let mut sum = 0.0f32;
            for (j, tap) in taps.iter().enumerate() {
                if n >= delay + j {
                    sum += reference[n - delay - j] * tap;
                }
            }
            out[n] = sum;
        }
        out
    }

    #[test]
    fn silence_stays_silence() {
        let mut aec = EchoCanceller::new(48_000, 256);
        let mic = vec![0.0f32; 256];
        let reference = vec![0.0f32; 256];
        let mut out = vec![1.0f32; 256];
        for _ in 0..20 {
            aec.process(&mic, &reference, &mut out);
        }
        assert!(out.iter().all(|sample| *sample == 0.0), "{out:?}");
    }

    #[test]
    fn it_cancels_a_delayed_echo_and_keeps_the_room_quiet() {
        let rate = 48_000usize;
        let seconds = 6usize;
        let mut noise = Noise(0x1234_5678);
        let reference: Vec<f32> = (0..rate * seconds)
            .map(|_| noise.next() * 0.25)
            .collect();
        // Direct sound plus a short reverberant tail, after a 700-sample path
        // delay (about 15 ms plus the engine and capture buffers).
        let mut taps = vec![0.0f32; 192];
        for (index, tap) in taps.iter_mut().enumerate() {
            let decay = (-(index as f32) / 48.0).exp();
            *tap = if index == 0 { 0.55 } else { 0.11 * decay * noise.next() };
        }
        let echo = echo(&reference, 700, &taps);
        let mic = echo.clone();

        let mut aec = EchoCanceller::new(rate as u32, 256);
        let mut out = vec![0.0f32; 256];
        let mut cleaned = Vec::with_capacity(mic.len());
        for chunk in 0..mic.len() / 256 {
            let start = chunk * 256;
            aec.process(
                &mic[start..start + 256],
                &reference[start..start + 256],
                &mut out,
            );
            cleaned.extend_from_slice(&out);
        }
        // Let the filter adapt for the first two seconds, then judge the last
        // two. The output is delayed by at most one internal block.
        let judge_start = rate * 2;
        let judge_end = rate * 4;
        let raw = rms(&mic[judge_start..judge_end]);
        let residual = rms(&cleaned[judge_start..judge_end]);
        let reduction_db = 20.0 * (raw / residual.max(1.0e-9)).log10();
        assert!(
            reduction_db > 18.0,
            "echo reduction was only {reduction_db:.1} dB (raw {raw:.4}, residual {residual:.4})"
        );
        assert!(residual.is_finite() && residual >= 0.0);
    }

    #[test]
    fn a_reference_silence_passes_the_near_end_at_unity() {
        let rate = 48_000usize;
        let mut aec = EchoCanceller::new(rate as u32, 256);
        let mut out = vec![0.0f32; 256];
        let quiet = vec![0.0f32; 256];
        // A near-end voice is a changing signal, not a DC constant.
        let near: Vec<f32> = (0..rate)
            .map(|index| {
                let t = index as f32 / rate as f32;
                0.3 * (2.0 * PI * 220.0 * t).sin() + 0.1 * (2.0 * PI * 660.0 * t).sin()
            })
            .collect();
        let mut produced = Vec::with_capacity(near.len());
        for chunk in (0..near.len()).step_by(256) {
            let end = (chunk + 256).min(near.len());
            let block = &near[chunk..end];
            if block.len() < 256 {
                break;
            }
            aec.process(block, &quiet, &mut out);
            produced.extend_from_slice(&out);
        }
        let raw = rms(&near[rate / 2..rate - 512]);
        let passed = rms(&produced[rate / 2..rate - 512]);
        assert!(
            (passed - raw).abs() < raw * 0.02,
            "near-end level changed: raw {raw:.4}, passed {passed:.4}"
        );
    }

    #[test]
    fn arbitrary_block_sizes_deliver_a_continuous_stream() {
        let rate = 48_000usize;
        let mut noise = Noise(0xfeed_face);
        let reference: Vec<f32> = (0..rate * 3).map(|_| noise.next() * 0.2).collect();
        let taps = [0.4f32, 0.0, 0.0, 0.2, -0.1];
        let mic = echo(&reference, 400, &taps);
        let mut aec = EchoCanceller::new(rate as u32, 1024);
        let mut out = vec![0.0f32; 1024];
        let mut produced = Vec::with_capacity(mic.len());
        let step = 192usize;
        let mut at = 0;
        while at + step <= mic.len() {
            aec.process(&mic[at..at + step], &reference[at..at + step], &mut out[..step]);
            produced.extend_from_slice(&out[..step]);
            at += step;
        }
        // After the pipeline has filled (a couple of blocks), every sample is
        // real output, not gaps: the cleaned stream has energy through the end.
        let tail = &produced[produced.len() - rate / 2..];
        assert!(rms(tail) > 0.0, "the output stopped delivering samples");
        // The echo is gone by the second half. Compare against the same span of
        // the raw microphone (allowing the small delivery latency).
        let raw = rms(&mic[rate..]);
        let residual = rms(tail);
        assert!(residual < raw * 0.5, "raw {raw:.4}, residual {residual:.4}");
    }

    #[test]
    fn it_keeps_cancelling_while_the_person_talks() {
        let rate = 48_000usize;
        let mut noise = Noise(0x2468_ace0);
        let reference: Vec<f32> = (0..rate * 4).map(|_| noise.next() * 0.25).collect();
        let taps = [0.5f32, 0.0, 0.0, 0.18, -0.08, 0.04];
        let echo = echo(&reference, 700, &taps);
        let near: Vec<f32> = (0..reference.len())
            .map(|index| {
                if index < rate * 2 {
                    0.0
                } else {
                    noise.next() * 0.12
                }
            })
            .collect();
        let mic: Vec<f32> = echo.iter().zip(&near).map(|(e, n)| e + n).collect();

        let mut aec = EchoCanceller::new(rate as u32, 256);
        let mut out = vec![0.0f32; 256];
        let mut cleaned = Vec::with_capacity(mic.len());
        for start in (0..mic.len()).step_by(256) {
            aec.process(
                &mic[start..start + 256],
                &reference[start..start + 256],
                &mut out,
            );
            cleaned.extend_from_slice(&out);
        }
        // In the double-talk half the cleaned signal should be mostly the
        // near-end voice plus a small echo residue, not the echo itself.
        let start = rate * 2;
        let end = rate * 3;
        let residual_echo: Vec<f32> = (start..end)
            .map(|index| cleaned[index] - near[index])
            .collect();
        let raw = rms(&echo[start..end]);
        let residual = rms(&residual_echo);
        assert!(
            residual < raw * 0.35,
            "double-talk echo residual: raw {raw:.4}, residual {residual:.4}"
        );
        let voice = rms(&near[start..end]);
        let heard = rms(&cleaned[start..end]);
        assert!(heard > voice * 0.5, "near-end was crushed: {heard:.4} vs {voice:.4}");
    }

    #[test]
    fn a_narrowband_reference_does_not_blow_up_the_filter() {
        // Speech and a tone put almost all their energy in a few frequency
        // bins. A per-bin normaliser without a floor divided by near zero in
        // the quiet bins and sent the filter to infinity on the laptop; the
        // relative floor keeps the update bounded.
        let rate = 48_000usize;
        let mut reference = vec![0.0f32; rate * 3];
        for (index, value) in reference.iter_mut().enumerate() {
            let t = index as f32 / rate as f32;
            let envelope = 0.5 + 0.5 * (2.0 * PI * 2.0 * t).sin();
            *value = envelope
                * 0.2
                * ((2.0 * PI * 440.0 * t).sin() + 0.5 * (2.0 * PI * 1320.0 * t).sin());
        }
        let mut mic = vec![0.0f32; reference.len()];
        for index in 700..reference.len() {
            mic[index] = 0.5 * reference[index - 700];
        }
        let mut aec = EchoCanceller::new(rate as u32, 256);
        let mut out = vec![0.0f32; 256];
        let mut cleaned = Vec::with_capacity(mic.len());
        for start in (0..mic.len()).step_by(256) {
            if start + 256 > mic.len() {
                break;
            }
            aec.process(
                &mic[start..start + 256],
                &reference[start..start + 256],
                &mut out,
            );
            cleaned.extend_from_slice(&out);
        }
        assert!(cleaned.iter().all(|sample| sample.is_finite()));
        let judge = rate..rate * 2;
        let raw = rms(&mic[judge.clone()]);
        let residual = rms(&cleaned[judge]);
        assert!(
            residual < raw * 0.2,
            "tone echo was not cancelled: raw {raw:.4}, residual {residual:.4}"
        );
    }

    #[test]
    fn it_resumes_cancelling_after_a_long_silence() {
        let rate = 48_000usize;
        let mut noise = Noise(0x1357_9bdf);
        let mut reference = vec![0.0f32; rate * 5];
        for (index, value) in reference.iter_mut().enumerate() {
            let second = index / rate;
            if second < 2 || second >= 4 {
                *value = noise.next() * 0.25;
            }
        }
        let taps = [0.5f32, 0.0, 0.0, 0.18, -0.08];
        let mic = echo(&reference, 700, &taps);
        let mut aec = EchoCanceller::new(rate as u32, 256);
        let mut out = vec![0.0f32; 256];
        let mut cleaned = Vec::with_capacity(mic.len());
        for start in (0..mic.len()).step_by(256) {
            if start + 256 > mic.len() {
                break;
            }
            aec.process(
                &mic[start..start + 256],
                &reference[start..start + 256],
                &mut out,
            );
            cleaned.extend_from_slice(&out);
        }
        assert!(cleaned.iter().all(|sample| sample.is_finite()));
        let judge = rate * 4 + rate / 2..rate * 5 - 256;
        let raw = rms(&mic[judge.clone()]);
        let residual = rms(&cleaned[judge]);
        assert!(
            residual < raw * 0.35,
            "echo after silence was not cancelled: raw {raw:.4}, residual {residual:.4}"
        );
    }

    #[test]
    fn speech_like_echo_with_a_room_noise_floor_is_cancelled() {
        // The live microphone always has room noise on it. A sparse, speech-like
        // reference must not let the room noise drive the filter's quiet bins.
        let rate = 48_000usize;
        let seconds = 4usize;
        let total = rate * seconds;
        let mut reference = vec![0.0f32; total];
        let formants = [(220.0f32, 0.08f32), (440.0, 0.05), (880.0, 0.035), (1760.0, 0.02)];
        for (n, sample) in reference.iter_mut().enumerate() {
            let t = n as f32 / rate as f32;
            // Syllables: about 4 Hz with pauses, so the reference is not steady.
            let syllable = (2.0 * PI * 4.0 * t).sin();
            let envelope = 0.15 + if syllable > 0.0 { syllable } else { 0.0 };
            let mut value = 0.0f32;
            for (hz, gain) in formants {
                value += gain * (2.0 * PI * hz * t).sin();
            }
            *sample = value * envelope;
        }
        let taps = [0.5f32, 0.0, 0.0, 0.25, 0.1, 0.04];
        let raw_echo = echo(&reference, 700, &taps);
        let mut noise = Noise(0x55aa_1234);
        let mic: Vec<f32> = raw_echo
            .iter()
            .map(|sample| sample + noise.next() * 0.02)
            .collect();
        let mut aec = EchoCanceller::new(rate as u32, 256);
        let mut out = vec![0.0f32; 256];
        let mut cleaned = Vec::with_capacity(total);
        for start in (0..total).step_by(256) {
            if start + 256 > total {
                break;
            }
            aec.process(
                &mic[start..start + 256],
                &reference[start..start + 256],
                &mut out,
            );
            cleaned.extend_from_slice(&out);
        }
        let judge = rate * 2..rate * 4;
        let raw = rms(&raw_echo[judge.clone()]);
        let residual = rms(&cleaned[judge]);
        let reduction_db = 20.0 * (raw / residual.max(1.0e-9)).log10();
        assert!(
            reduction_db > 9.0,
            "speech echo reduction was only {reduction_db:.1} dB (raw {raw:.4}, residual {residual:.4})"
        );
    }

    #[test]
    fn it_keeps_the_learned_path_across_a_silence() {
        // A pause between songs must not cost the learned room path: the
        // filter used to adapt on the stale history while the reference was
        // silent, so the first half second after playback returned leaked the
        // echo the listener had already cancelled.
        let rate = 48_000usize;
        let mut noise = Noise(0x2468_ace0);
        let mut reference = vec![0.0f32; rate * 5];
        for (index, value) in reference.iter_mut().enumerate() {
            let second = index / rate;
            if second < 2 || second >= 4 {
                *value = noise.next() * 0.25;
            }
        }
        let taps = [0.5f32, 0.0, 0.0, 0.25, 0.1, 0.04];
        let mic = echo(&reference, 700, &taps);
        let mut aec = EchoCanceller::new(rate as u32, 256);
        let mut out = vec![0.0f32; 256];
        let mut cleaned = Vec::with_capacity(mic.len());
        for start in (0..mic.len()).step_by(256) {
            if start + 256 > mic.len() {
                break;
            }
            aec.process(
                &mic[start..start + 256],
                &reference[start..start + 256],
                &mut out,
            );
            cleaned.extend_from_slice(&out);
        }
        let judge = rate * 4 + rate / 10..rate * 4 + rate / 2;
        let raw = rms(&mic[judge.clone()]);
        let residual = rms(&cleaned[judge]);
        assert!(
            residual < raw * 0.1,
            "echo leaked after silence: raw {raw:.4}, residual {residual:.4}"
        );
    }

    #[test]
    fn the_shape_is_the_house_rate_and_span() {
        let aec = EchoCanceller::new(48_000, 256);
        assert_eq!(aec.rate(), 48_000);
        assert_eq!(aec.taps(), AEC_PARTITIONS * AEC_BLOCK);
        assert!(
            (aec.span_ms() - 85.33333).abs() < 0.01,
            "span was {}",
            aec.span_ms()
        );
    }
}
