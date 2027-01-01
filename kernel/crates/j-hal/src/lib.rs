//! J HAL: the x86_64 hardware mechanisms the kernel core builds on.
//!
//! Slice 1 needs port I/O, control registers, the time-stamp counter and the
//! pause/halt primitives; later slices add MMIO mapping, IRQ and DMA grants
//! (`docs/j-kernel.md`). No allocator, no dependencies and no policy live here.
#![no_std]

pub mod x86;
