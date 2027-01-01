//! J kernel hot-reload update slots (docs/j-kernel.md hot reload H1).
//!
//! A staged update is a slot image: a 128-byte slot descriptor followed by
//! the kernel image itself. The descriptor names the target A/B slot, the
//! kernel version text, the image length, the FNV-1a checksum and a 64-bit
//! build id derived from the same image. Staging refuses an empty, corrupt,
//! oversized or non-`MZ` image; verification re-checks size, magic, checksum
//! and build id and refuses a corrupted descriptor.
//!
//! The library is no_std and allocates nothing: callers hand in byte slices
//! and output buffers. The format is pinned by the crate tests and by
//! `scripts/j_kernel_reload.pl` / `t/2350-j-kernel-reload-stage.t`.
#![cfg_attr(not(test), no_std)]

/// Descriptor magic.
pub const MAGIC: [u8; 8] = *b"JRELOAD1";
/// Descriptor format version.
pub const FORMAT_VERSION: u32 = 1;
/// Bytes of the slot descriptor at the start of every slot image.
pub const DESCRIPTOR_SIZE: usize = 128;
/// Bytes of the kernel image magic (a PE32+ UEFI image starts with MZ).
pub const IMAGE_MAGIC: [u8; 2] = *b"MZ";
/// Longest kernel version text carried in a descriptor.
pub const MAX_VERSION: usize = 32;
/// Largest kernel image a slot accepts (16 MiB).
pub const MAX_IMAGE_BYTES: usize = 16 * 1024 * 1024;

/// A bounded hot-reload failure.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ReloadError {
    /// The descriptor magic is not `JRELOAD1`.
    BadMagic,
    /// The descriptor format version is not `FORMAT_VERSION`, or the version
    /// text length is out of range.
    BadVersion,
    /// The target slot byte is neither A (0) nor B (1).
    BadSlot,
    /// The kernel version text is empty, too long or not printable ASCII.
    BadVersionText,
    /// The image length does not match the descriptor.
    BadSize,
    /// The image is larger than `MAX_IMAGE_BYTES` or its length is not a u32.
    TooLarge,
    /// A needed buffer is too small or a slice is short.
    OutOfRange,
    /// The descriptor checksum, image checksum or build id did not match.
    BadChecksum,
    /// The image build id does not match the descriptor.
    BadBuildId,
    /// The caller's output buffer is too small.
    BufferTooSmall,
}

impl ReloadError {
    /// Stable short code for logs and the verify runner.
    pub fn code(self) -> &'static str {
        match self {
            ReloadError::BadMagic => "JRELOAD_BAD_MAGIC",
            ReloadError::BadVersion => "JRELOAD_BAD_VERSION",
            ReloadError::BadSlot => "JRELOAD_BAD_SLOT",
            ReloadError::BadVersionText => "JRELOAD_BAD_VERSION_TEXT",
            ReloadError::BadSize => "JRELOAD_BAD_SIZE",
            ReloadError::TooLarge => "JRELOAD_TOO_LARGE",
            ReloadError::OutOfRange => "JRELOAD_OUT_OF_RANGE",
            ReloadError::BadChecksum => "JRELOAD_BAD_CHECKSUM",
            ReloadError::BadBuildId => "JRELOAD_BAD_BUILD_ID",
            ReloadError::BufferTooSmall => "JRELOAD_BUFFER_TOO_SMALL",
        }
    }
}

/// The A/B update slot a staged image targets.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Slot {
    /// First slot (index 0, name "a").
    A,
    /// Second slot (index 1, name "b").
    B,
}

impl Slot {
    /// Slot index stored in the descriptor.
    pub fn index(self) -> u8 {
        match self {
            Slot::A => 0,
            Slot::B => 1,
        }
    }

    /// Slot name printed by the runner.
    pub fn name(self) -> &'static str {
        match self {
            Slot::A => "a",
            Slot::B => "b",
        }
    }

    /// Decode a slot index from the descriptor.
    pub fn from_index(value: u8) -> Option<Self> {
        match value {
            0 => Some(Slot::A),
            1 => Some(Slot::B),
            _ => None,
        }
    }

    /// The other slot (the A/B fallback target).
    pub fn other(self) -> Self {
        match self {
            Slot::A => Slot::B,
            Slot::B => Slot::A,
        }
    }
}

/// A decoded staged update slot descriptor.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct SlotDescriptor {
    /// A/B slot the image is staged into.
    pub slot: Slot,
    /// Length of the version text in `version`.
    pub version_len: u8,
    /// Kernel version text (ASCII, NUL padded).
    pub version: [u8; MAX_VERSION],
    /// Kernel image length in bytes.
    pub image_len: u32,
    /// FNV-1a 32 checksum of the kernel image.
    pub checksum: u32,
    /// 64-bit build id derived from the kernel image.
    pub build_id: u64,
}

impl SlotDescriptor {
    /// The kernel version text as a string.
    pub fn version_str(&self) -> Result<&str, ReloadError> {
        let len = self.version_len as usize;
        if len == 0 || len > MAX_VERSION {
            return Err(ReloadError::BadVersionText);
        }
        core::str::from_utf8(&self.version[..len]).map_err(|_| ReloadError::BadVersionText)
    }
}

fn fnv1a32_basis(bytes: &[u8], basis: u32) -> u32 {
    let mut hash = basis;
    let mut i = 0;
    while i < bytes.len() {
        hash ^= bytes[i] as u32;
        hash = hash.wrapping_mul(16_777_619);
        i += 1;
    }
    hash
}

/// FNV-1a 32-bit checksum of an image (the seed filesystem uses the same).
pub fn checksum32(bytes: &[u8]) -> u32 {
    fnv1a32_basis(bytes, 2_166_136_261)
}

/// 64-bit build id of a kernel image: the FNV-1a 32 checksum in the high half
/// and an independent FNV-1a 32 pass (different offset basis) in the low half.
pub fn build_id(image: &[u8]) -> u64 {
    let high = checksum32(image) as u64;
    let low = fnv1a32_basis(image, 2_166_136_261 ^ 0x9e37_79b9) as u64;
    (high << 32) | low
}

/// Write a 64-bit build id as 16 lowercase hex digits.
pub fn write_hex16(id: u64, out: &mut [u8; 16]) {
    const DIGITS: &[u8; 16] = b"0123456789abcdef";
    let mut i = 0;
    while i < 16 {
        let shift = 60 - i * 4;
        out[i] = DIGITS[((id >> shift) & 0xf) as usize];
        i += 1;
    }
}

fn read_u32(bytes: &[u8], at: usize) -> u32 {
    u32::from_le_bytes([bytes[at], bytes[at + 1], bytes[at + 2], bytes[at + 3]])
}

fn read_u64(bytes: &[u8], at: usize) -> u64 {
    u64::from_le_bytes([
        bytes[at],
        bytes[at + 1],
        bytes[at + 2],
        bytes[at + 3],
        bytes[at + 4],
        bytes[at + 5],
        bytes[at + 6],
        bytes[at + 7],
    ])
}

fn write_u32(bytes: &mut [u8], at: usize, value: u32) {
    bytes[at..at + 4].copy_from_slice(&value.to_le_bytes());
}

fn write_u64(bytes: &mut [u8], at: usize, value: u64) {
    bytes[at..at + 8].copy_from_slice(&value.to_le_bytes());
}

fn validate_version(version: &str) -> Result<u8, ReloadError> {
    let bytes = version.as_bytes();
    if bytes.is_empty() || bytes.len() > MAX_VERSION {
        return Err(ReloadError::BadVersionText);
    }
    let mut i = 0;
    while i < bytes.len() {
        let byte = bytes[i];
        if byte < 0x20 || byte > 0x7e {
            return Err(ReloadError::BadVersionText);
        }
        i += 1;
    }
    Ok(bytes.len() as u8)
}

/// Encode a descriptor into `out` (at least `DESCRIPTOR_SIZE` bytes).
pub fn descriptor_encode(desc: &SlotDescriptor, out: &mut [u8]) -> Result<usize, ReloadError> {
    if out.len() < DESCRIPTOR_SIZE {
        return Err(ReloadError::BufferTooSmall);
    }
    if desc.version_len == 0 || desc.version_len as usize > MAX_VERSION {
        return Err(ReloadError::BadVersion);
    }
    out[..DESCRIPTOR_SIZE].fill(0);
    out[0..8].copy_from_slice(&MAGIC);
    write_u32(out, 8, FORMAT_VERSION);
    out[12] = desc.slot.index();
    out[13] = desc.version_len;
    write_u32(out, 16, desc.image_len);
    write_u32(out, 20, desc.checksum);
    write_u64(out, 24, desc.build_id);
    out[32..32 + desc.version_len as usize]
        .copy_from_slice(&desc.version[..desc.version_len as usize]);
    let crc = checksum32(&out[0..64]);
    write_u32(out, 64, crc);
    Ok(DESCRIPTOR_SIZE)
}

/// Decode and validate a slot descriptor from the start of `bytes`.
pub fn descriptor_decode(bytes: &[u8]) -> Result<SlotDescriptor, ReloadError> {
    if bytes.len() < DESCRIPTOR_SIZE {
        return Err(ReloadError::OutOfRange);
    }
    if bytes[0..8] != MAGIC {
        return Err(ReloadError::BadMagic);
    }
    if read_u32(bytes, 8) != FORMAT_VERSION {
        return Err(ReloadError::BadVersion);
    }
    let slot = Slot::from_index(bytes[12]).ok_or(ReloadError::BadSlot)?;
    let version_len = bytes[13];
    if version_len == 0 || version_len as usize > MAX_VERSION {
        return Err(ReloadError::BadVersion);
    }
    let image_len = read_u32(bytes, 16);
    if image_len == 0 || image_len as usize > MAX_IMAGE_BYTES {
        return Err(ReloadError::BadSize);
    }
    let checksum = read_u32(bytes, 20);
    let build_id = read_u64(bytes, 24);
    if read_u32(bytes, 64) != checksum32(&bytes[0..64]) {
        return Err(ReloadError::BadChecksum);
    }
    let mut version = [0u8; MAX_VERSION];
    version.copy_from_slice(&bytes[32..64]);
    let len = version_len as usize;
    let mut i = 0;
    while i < len {
        if version[i] < 0x20 || version[i] > 0x7e {
            return Err(ReloadError::BadVersionText);
        }
        i += 1;
    }
    Ok(SlotDescriptor { slot, version_len, version, image_len, checksum, build_id })
}

/// Check a kernel image against a descriptor: size, `MZ` magic, checksum and
/// build id.
pub fn verify_image(desc: &SlotDescriptor, image: &[u8]) -> Result<(), ReloadError> {
    if image.len() > MAX_IMAGE_BYTES {
        return Err(ReloadError::TooLarge);
    }
    if image.len() != desc.image_len as usize {
        return Err(ReloadError::BadSize);
    }
    if image.len() < IMAGE_MAGIC.len() || image[0..2] != IMAGE_MAGIC {
        return Err(ReloadError::BadMagic);
    }
    if checksum32(image) != desc.checksum {
        return Err(ReloadError::BadChecksum);
    }
    if build_id(image) != desc.build_id {
        return Err(ReloadError::BadBuildId);
    }
    Ok(())
}

/// Build a descriptor for `image` staged into `slot` with `version` text,
/// refusing an empty, corrupt (bad magic), oversized or bad-version image.
pub fn stage_image(image: &[u8], version: &str, slot: Slot) -> Result<SlotDescriptor, ReloadError> {
    if image.len() > MAX_IMAGE_BYTES {
        return Err(ReloadError::TooLarge);
    }
    if image.len() < IMAGE_MAGIC.len() || image[0..2] != IMAGE_MAGIC {
        return Err(ReloadError::BadMagic);
    }
    let image_len = u32::try_from(image.len()).map_err(|_| ReloadError::TooLarge)?;
    let version_len = validate_version(version)?;
    let mut version_bytes = [0u8; MAX_VERSION];
    version_bytes[..version_len as usize].copy_from_slice(version.as_bytes());
    let desc = SlotDescriptor {
        slot,
        version_len,
        version: version_bytes,
        image_len,
        checksum: checksum32(image),
        build_id: build_id(image),
    };
    verify_image(&desc, image)?;
    Ok(desc)
}

/// Length of the packed slot image for `image`.
pub fn slot_image_len(image: &[u8]) -> Option<usize> {
    DESCRIPTOR_SIZE.checked_add(image.len())
}

/// Pack a staged slot image: the 128-byte descriptor followed by the image.
pub fn pack_slot_image(
    out: &mut [u8],
    slot: Slot,
    version: &str,
    image: &[u8],
) -> Result<SlotDescriptor, ReloadError> {
    let desc = stage_image(image, version, slot)?;
    let total = slot_image_len(image).ok_or(ReloadError::TooLarge)?;
    if out.len() < total {
        return Err(ReloadError::BufferTooSmall);
    }
    descriptor_encode(&desc, out)?;
    out[DESCRIPTOR_SIZE..total].copy_from_slice(image);
    verify_slot_image(&out[..total])?;
    Ok(desc)
}

/// Verify a packed slot image (descriptor + image): decode the descriptor and
/// re-check size, magic, checksum and build id of the trailing image.
pub fn verify_slot_image(bytes: &[u8]) -> Result<SlotDescriptor, ReloadError> {
    if bytes.len() <= DESCRIPTOR_SIZE {
        return Err(ReloadError::BadSize);
    }
    let desc = descriptor_decode(&bytes[..DESCRIPTOR_SIZE])?;
    let image = &bytes[DESCRIPTOR_SIZE..];
    if image.len() != desc.image_len as usize {
        return Err(ReloadError::BadSize);
    }
    verify_image(&desc, image)?;
    Ok(desc)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fixture() -> Vec<u8> {
        let mut image = vec![0u8; 520];
        image[0] = b'M';
        image[1] = b'Z';
        for (i, byte) in image.iter_mut().enumerate().skip(2) {
            *byte = (i * 7 % 251) as u8;
        }
        image
    }

    #[test]
    fn build_id_and_checksum_pin_fnv_vectors() {
        assert_eq!(checksum32(b""), 0x811c_9dc5);
        assert_eq!(checksum32(b"a"), 0xe40c_292c);
        assert_eq!(checksum32(b"foobar"), 0xbf9c_f968);
        let image = fixture();
        assert_eq!(build_id(&image) >> 32, checksum32(&image) as u64);
        let mut hex = [0u8; 16];
        write_hex16(0x0123_4567_89ab_cdef, &mut hex);
        assert_eq!(&hex, b"0123456789abcdef");
        assert_eq!(build_id(b"") >> 32, checksum32(b"") as u64);
    }

    #[test]
    fn descriptor_round_trips_and_matches_staged_image() {
        let image = fixture();
        let desc = stage_image(&image, "0.1.8468", Slot::A).unwrap();
        assert_eq!(desc.slot, Slot::A);
        assert_eq!(desc.version_str().unwrap(), "0.1.8468");
        assert_eq!(desc.image_len as usize, image.len());
        assert_eq!(desc.checksum, checksum32(&image));
        assert_eq!(desc.build_id, build_id(&image));
        let mut encoded = [0u8; DESCRIPTOR_SIZE];
        assert_eq!(descriptor_encode(&desc, &mut encoded).unwrap(), DESCRIPTOR_SIZE);
        assert_eq!(&encoded[0..8], &MAGIC);
        let decoded = descriptor_decode(&encoded).unwrap();
        assert_eq!(decoded, desc);
        assert_eq!(decoded.version_str().unwrap(), "0.1.8468");
        verify_image(&decoded, &image).unwrap();
    }

    #[test]
    fn stage_refuses_corrupt_or_oversize_images() {
        let image = fixture();
        assert_eq!(stage_image(b"ZZnot-a-kernel", "1.0", Slot::A), Err(ReloadError::BadMagic));
        assert_eq!(stage_image(b"", "1.0", Slot::A), Err(ReloadError::BadMagic));
        let mut too_big = vec![0u8; MAX_IMAGE_BYTES + 1];
        too_big[0] = b'M';
        too_big[1] = b'Z';
        assert_eq!(stage_image(&too_big, "1.0", Slot::A), Err(ReloadError::TooLarge));
        assert_eq!(stage_image(&image, "", Slot::A), Err(ReloadError::BadVersionText));
        let long = "x".repeat(MAX_VERSION + 1);
        assert_eq!(stage_image(&image, &long, Slot::A), Err(ReloadError::BadVersionText));
        assert_eq!(stage_image(&image, "bad\nversion", Slot::A), Err(ReloadError::BadVersionText));
        assert_eq!(stage_image(&image, "ok", Slot::A).unwrap().version_str().unwrap(), "ok");
    }

    #[test]
    fn verify_refuses_size_checksum_magic_and_descriptor_corruption() {
        let image = fixture();
        let desc = stage_image(&image, "2.0", Slot::B).unwrap();
        verify_image(&desc, &image).unwrap();

        let mut flipped = image.clone();
        flipped[100] ^= 0xff;
        assert_eq!(verify_image(&desc, &flipped), Err(ReloadError::BadChecksum));

        let mut short = image.clone();
        short.pop();
        assert_eq!(verify_image(&desc, &short), Err(ReloadError::BadSize));

        let mut long = image.clone();
        long.push(0);
        assert_eq!(verify_image(&desc, &long), Err(ReloadError::BadSize));

        let mut no_magic = image.clone();
        no_magic[0] = b'Z';
        no_magic[1] = b'Z';
        let bad_magic_desc = SlotDescriptor { checksum: checksum32(&no_magic), build_id: build_id(&no_magic), ..desc };
        assert_eq!(verify_image(&bad_magic_desc, &no_magic), Err(ReloadError::BadMagic));

        let bad_build = SlotDescriptor { build_id: desc.build_id ^ 1, ..desc };
        assert_eq!(verify_image(&bad_build, &image), Err(ReloadError::BadBuildId));

        let mut encoded = [0u8; DESCRIPTOR_SIZE];
        descriptor_encode(&desc, &mut encoded).unwrap();
        let mut bad_magic = encoded;
        bad_magic[0] = b'X';
        assert_eq!(descriptor_decode(&bad_magic), Err(ReloadError::BadMagic));

        let mut bad_version = encoded;
        bad_version[8] = 9;
        assert_eq!(descriptor_decode(&bad_version), Err(ReloadError::BadVersion));

        let mut bad_crc = encoded;
        bad_crc[40] ^= 0xff;
        assert_eq!(descriptor_decode(&bad_crc), Err(ReloadError::BadChecksum));

        let mut bad_slot = encoded;
        bad_slot[12] = 2;
        let crc = checksum32(&bad_slot[0..64]);
        write_u32(&mut bad_slot, 64, crc);
        assert_eq!(descriptor_decode(&bad_slot), Err(ReloadError::BadSlot));

        let mut bad_text = encoded;
        bad_text[32] = 0x01;
        let crc = checksum32(&bad_text[0..64]);
        write_u32(&mut bad_text, 64, crc);
        assert_eq!(descriptor_decode(&bad_text), Err(ReloadError::BadVersionText));
    }

    #[test]
    fn slot_pack_round_trips_and_refuses_bad_bytes() {
        let image = fixture();
        let mut packed = vec![0u8; slot_image_len(&image).unwrap()];
        let desc = pack_slot_image(&mut packed, Slot::B, "3.1.4", &image).unwrap();
        assert_eq!(desc.slot, Slot::B);
        assert_eq!(verify_slot_image(&packed).unwrap(), desc);

        let mut corrupt = packed.clone();
        corrupt[DESCRIPTOR_SIZE + 50] ^= 0xff;
        assert_eq!(verify_slot_image(&corrupt), Err(ReloadError::BadChecksum));

        let mut cut = packed.clone();
        cut.pop();
        assert_eq!(verify_slot_image(&cut), Err(ReloadError::BadSize));

        let mut bad_desc = packed.clone();
        bad_desc[0] = b'X';
        assert_eq!(verify_slot_image(&bad_desc), Err(ReloadError::BadMagic));

        let tiny = vec![0u8; DESCRIPTOR_SIZE - 1];
        assert_eq!(verify_slot_image(&tiny), Err(ReloadError::BadSize));

        let mut small_out = vec![0u8; DESCRIPTOR_SIZE + 10];
        assert_eq!(
            pack_slot_image(&mut small_out, Slot::A, "1.0", &image),
            Err(ReloadError::BufferTooSmall)
        );
    }

    #[test]
    fn slot_a_and_b_are_distinct_and_round_trip() {
        let image = fixture();
        let mut a = vec![0u8; slot_image_len(&image).unwrap()];
        let mut b = vec![0u8; slot_image_len(&image).unwrap()];
        let desc_a = pack_slot_image(&mut a, Slot::A, "4.0", &image).unwrap();
        let desc_b = pack_slot_image(&mut b, Slot::B, "4.0", &image).unwrap();
        assert_eq!(desc_a.slot, Slot::A);
        assert_eq!(desc_b.slot, Slot::B);
        assert_eq!(Slot::A.index(), 0);
        assert_eq!(Slot::B.index(), 1);
        assert_eq!(Slot::A.name(), "a");
        assert_eq!(Slot::B.name(), "b");
        assert_eq!(Slot::A.other(), Slot::B);
        assert_eq!(Slot::B.other(), Slot::A);
        assert_ne!(a, b);
        assert_eq!(verify_slot_image(&a).unwrap().slot, Slot::A);
        assert_eq!(verify_slot_image(&b).unwrap().slot, Slot::B);
    }
}
