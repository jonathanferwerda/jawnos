//! J boot skeleton: the x86_64 UEFI entry point.
//!
//! OVMF (or any UEFI firmware) loads this PE32+ application and calls
//! `efi_main`; `j_core::boot_main` then owns the COM1 serial console and the
//! tick loop. Slice 0 does not call ExitBootServices or read the firmware
//! memory map — the entry exists to prove the image boots and prints.
#![no_std]
#![no_main]

/// UEFI entry signature: `(EFI_HANDLE, EFI_SYSTEM_TABLE*) -> EFI_STATUS`.
/// The body never returns; `boot_main` idles after the banner and ticks.
#[no_mangle]
pub extern "efiapi" fn efi_main(_image: usize, _system_table: usize) -> usize {
	j_core::boot_main()
}
