//! jawnql-crypto: AEAD page/value encryption, DEK/K_house key wrap and typed AAD.
//!
//! Implements `docs/jawnql-format.md` sections 3, 6 and 7 (decisions 1–3 of
//! `docs/jawnql.md`):
//!
//! * AES-256-GCM (cipher suite 1) and ChaCha20-Poly1305 (cipher suite 2), both
//!   96-bit nonce / 128-bit tag, with detached AAD;
//! * typed AAD builders binding file UUID, page number/type, superblock
//!   generation/slot, key epoch, WAL UUID/LSN/type and backup UUID/block;
//! * `K_house = HKDF-SHA256(IKM = house key, salt = "jawnql-kdf-salt-v1",
//!   info = "jawnql K_house v1", L = 32)`;
//! * per-file random 256-bit DEKs wrapped by `K_house` with the file UUID and
//!   key epoch in the wrap AAD, plus wrap/unwrap/rewrap helpers for K_house
//!   rotation.
//!
//! The storage/page/WAL crates in slice 1 consume this crate directly; it does
//! not depend on them. Keys are zeroized on drop and their Debug output is
//! redacted.
//!
//! This crate only provides the primitives. There is no file I/O, no key
//! persistence and no nonce table here; callers (page, WAL, superblock, backup)
//! own the nonce storage rules (fresh random nonce per page/superblock/wrap;
//! monotonic LSN-derived or fresh random nonce for WAL records) and must never
//! reuse a nonce under the same key.

#![forbid(unsafe_code)]

use std::fmt;

use aes_gcm::aead::{Aead, KeyInit, Payload};
use aes_gcm::{Aes256Gcm, Nonce as AesNonce};
use chacha20poly1305::{ChaCha20Poly1305, Nonce as ChaNonce};
use hkdf::Hkdf;
use sha2::Sha256;
use thiserror::Error;
use zeroize::{Zeroize, ZeroizeOnDrop};

/// Length of every symmetric key (file DEK, K_house, house key) in bytes.
pub const KEY_LEN: usize = 32;
/// AEAD nonce length in bytes (96 bits).
pub const NONCE_LEN: usize = 12;
/// AEAD authentication tag length in bytes (128 bits).
pub const TAG_LEN: usize = 16;
/// Length of the wrapped DEK as stored in the boot envelope:
/// 12-byte nonce + 32-byte ciphertext + 16-byte tag.
pub const WRAPPED_DEK_LEN: usize = NONCE_LEN + KEY_LEN + TAG_LEN;
/// Format version bound into page AAD.
pub const FORMAT_VERSION: u16 = 1;

/// AAD domain separation prefixes (ASCII, no NUL terminator).
pub const AAD_PAGE_PREFIX: &[u8] = b"jawnql-page-v1";
pub const AAD_SUPERBLOCK_PREFIX: &[u8] = b"jawnql-sb-v1";
pub const AAD_DEK_WRAP_PREFIX: &[u8] = b"jawnql-dek-v1";
pub const AAD_WAL_PREFIX: &[u8] = b"jawnql-wal-v1";
pub const AAD_BACKUP_PREFIX: &[u8] = b"jawnql-backup-v1";

/// HKDF-SHA256 domain separation for `K_house` (docs/jawnql-format.md §6).
pub const KDF_SALT: &[u8] = b"jawnql-kdf-salt-v1";
pub const KDF_INFO: &[u8] = b"jawnql K_house v1";

/// Errors from encryption, decryption, key wrapping and key derivation.
///
/// An AEAD failure is never treated as a cache miss: `AadMismatch` means the
/// wrong key, AAD/context or tampered data (wrong file, wrong page number or
/// type, wrong epoch, swapped page or corrupt ciphertext).
#[derive(Debug, Error, PartialEq, Eq)]
pub enum CryptoError {
    #[error("unknown cipher suite id {0}")]
    UnknownCipherSuite(u8),
    #[error("invalid key length {0} (expected 32)")]
    InvalidKeyLength(usize),
    #[error("invalid nonce length {0} (expected 12)")]
    InvalidNonceLength(usize),
    #[error("invalid wrapped DEK length {0} (expected {WRAPPED_DEK_LEN})")]
    InvalidWrappedDekLength(usize),
    #[error("ciphertext is too short (missing authentication tag)")]
    ShortCiphertext,
    #[error("AEAD authentication failed (wrong key, AAD mismatch or tampered data)")]
    AadMismatch,
    #[error("random source failed: {0}")]
    Rng(String),
}

/// AEAD cipher suite ids from the boot envelope (§3.1/§7).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash)]
#[repr(u8)]
pub enum CipherSuite {
    Aes256Gcm = 1,
    ChaCha20Poly1305 = 2,
}

impl CipherSuite {
    pub fn from_id(id: u8) -> Result<Self, CryptoError> {
        match id {
            1 => Ok(CipherSuite::Aes256Gcm),
            2 => Ok(CipherSuite::ChaCha20Poly1305),
            other => Err(CryptoError::UnknownCipherSuite(other)),
        }
    }

    pub fn id(self) -> u8 {
        self as u8
    }

    pub fn name(self) -> &'static str {
        match self {
            CipherSuite::Aes256Gcm => "aes-256-gcm",
            CipherSuite::ChaCha20Poly1305 => "chacha20-poly1305",
        }
    }
}

/// 16-byte file identifier bound into every AAD and the DEK wrap.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Default)]
pub struct FileUuid(pub [u8; 16]);

impl FileUuid {
    pub fn from_bytes(bytes: [u8; 16]) -> Self {
        Self(bytes)
    }

    pub fn random() -> Result<Self, CryptoError> {
        let mut bytes = [0u8; 16];
        fill_random(&mut bytes)?;
        Ok(Self(bytes))
    }

    pub fn as_bytes(&self) -> &[u8; 16] {
        &self.0
    }

    pub fn to_hex(&self) -> String {
        let mut out = String::with_capacity(32);
        for byte in self.0 {
            use fmt::Write as _;
            let _ = write!(out, "{byte:02x}");
        }
        out
    }
}

impl fmt::Display for FileUuid {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.to_hex())
    }
}

/// K_house epoch (monotonic, incremented on rotation).
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Default)]
pub struct KeyEpoch(pub u32);

/// Raw house key (32 bytes). Zeroized on drop; Debug is redacted.
#[derive(Clone, Zeroize, ZeroizeOnDrop)]
pub struct HouseKey([u8; KEY_LEN]);

impl HouseKey {
    pub fn from_bytes(bytes: [u8; KEY_LEN]) -> Self {
        Self(bytes)
    }

    pub fn generate() -> Result<Self, CryptoError> {
        let mut bytes = [0u8; KEY_LEN];
        fill_random(&mut bytes)?;
        Ok(Self(bytes))
    }

    pub fn as_bytes(&self) -> &[u8; KEY_LEN] {
        &self.0
    }

    /// Derive `K_house` with HKDF-SHA256 using the format's salt and info.
    pub fn derive_k_house(&self) -> KHouse {
        KHouse::derive(self)
    }
}

impl fmt::Debug for HouseKey {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("HouseKey(<redacted>)")
    }
}

/// Key-encryption key derived from the house key (`K_house`).
/// Zeroized on drop; Debug is redacted.
#[derive(Clone, Zeroize, ZeroizeOnDrop)]
pub struct KHouse([u8; KEY_LEN]);

impl KHouse {
    /// `HKDF-SHA256(IKM = house_key, salt = "jawnql-kdf-salt-v1",
    /// info = "jawnql K_house v1", L = 32)`.
    pub fn derive(house_key: &HouseKey) -> Self {
        let hk = Hkdf::<Sha256>::new(Some(KDF_SALT), house_key.as_bytes());
        let mut okm = [0u8; KEY_LEN];
        hk.expand(KDF_INFO, &mut okm)
            .expect("HKDF-SHA256 expand of 32 bytes cannot fail");
        Self(okm)
    }

    pub fn from_bytes(bytes: [u8; KEY_LEN]) -> Self {
        Self(bytes)
    }

    pub fn as_bytes(&self) -> &[u8; KEY_LEN] {
        &self.0
    }
}

impl fmt::Debug for KHouse {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("KHouse(<redacted>)")
    }
}

/// Per-file random data-encryption key (256 bits). Zeroized on drop; Debug is
/// redacted.
#[derive(Clone, PartialEq, Eq, Zeroize, ZeroizeOnDrop)]
pub struct FileDek([u8; KEY_LEN]);

impl FileDek {
    pub fn generate() -> Result<Self, CryptoError> {
        let mut bytes = [0u8; KEY_LEN];
        fill_random(&mut bytes)?;
        Ok(Self(bytes))
    }

    pub fn from_bytes(bytes: [u8; KEY_LEN]) -> Self {
        Self(bytes)
    }

    pub fn as_bytes(&self) -> &[u8; KEY_LEN] {
        &self.0
    }
}

impl fmt::Debug for FileDek {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("FileDek(<redacted>)")
    }
}

/// A file DEK wrapped by `K_house`: 12-byte nonce + 32-byte ciphertext +
/// 16-byte tag. Stored in the boot envelope (docs/jawnql-format.md §3.1).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct WrappedDek {
    pub nonce: [u8; NONCE_LEN],
    pub ciphertext: [u8; KEY_LEN + TAG_LEN],
}

impl WrappedDek {
    pub fn to_bytes(&self) -> [u8; WRAPPED_DEK_LEN] {
        let mut out = [0u8; WRAPPED_DEK_LEN];
        out[..NONCE_LEN].copy_from_slice(&self.nonce);
        out[NONCE_LEN..].copy_from_slice(&self.ciphertext);
        out
    }

    pub fn from_bytes(bytes: &[u8]) -> Result<Self, CryptoError> {
        if bytes.len() != WRAPPED_DEK_LEN {
            return Err(CryptoError::InvalidWrappedDekLength(bytes.len()));
        }
        let mut nonce = [0u8; NONCE_LEN];
        let mut ciphertext = [0u8; KEY_LEN + TAG_LEN];
        nonce.copy_from_slice(&bytes[..NONCE_LEN]);
        ciphertext.copy_from_slice(&bytes[NONCE_LEN..]);
        Ok(Self {
            nonce,
            ciphertext,
        })
    }
}

/// Fill a buffer from the OS random source.
pub fn fill_random(out: &mut [u8]) -> Result<(), CryptoError> {
    getrandom::getrandom(out).map_err(|err| CryptoError::Rng(err.to_string()))
}

/// Fresh random 96-bit nonce (page, superblock and wrapped-DEK writes).
pub fn random_nonce() -> Result<[u8; NONCE_LEN], CryptoError> {
    let mut nonce = [0u8; NONCE_LEN];
    fill_random(&mut nonce)?;
    Ok(nonce)
}

/// Seal `plaintext` with `key`/`nonce`, returning ciphertext || 16-byte tag.
pub fn seal(
    suite: CipherSuite,
    key: &[u8; KEY_LEN],
    nonce: &[u8; NONCE_LEN],
    plaintext: &[u8],
    aad: &[u8],
) -> Result<Vec<u8>, CryptoError> {
    let payload = Payload {
        msg: plaintext,
        aad,
    };
    match suite {
        CipherSuite::Aes256Gcm => {
            let cipher = Aes256Gcm::new_from_slice(key)
                .map_err(|_| CryptoError::InvalidKeyLength(key.len()))?;
            let nonce = AesNonce::from_slice(nonce);
            cipher.encrypt(nonce, payload).map_err(|_| CryptoError::AadMismatch)
        }
        CipherSuite::ChaCha20Poly1305 => {
            let cipher = ChaCha20Poly1305::new_from_slice(key)
                .map_err(|_| CryptoError::InvalidKeyLength(key.len()))?;
            let nonce = ChaNonce::from_slice(nonce);
            cipher.encrypt(nonce, payload).map_err(|_| CryptoError::AadMismatch)
        }
    }
}

/// Seal with a fresh random nonce, returning `(nonce, ciphertext || tag)`.
pub fn seal_random(
    suite: CipherSuite,
    key: &[u8; KEY_LEN],
    plaintext: &[u8],
    aad: &[u8],
) -> Result<([u8; NONCE_LEN], Vec<u8>), CryptoError> {
    let nonce = random_nonce()?;
    let ciphertext = seal(suite, key, &nonce, plaintext, aad)?;
    Ok((nonce, ciphertext))
}

/// Open `ciphertext || tag` with `key`/`nonce` and the same AAD used to seal.
pub fn open(
    suite: CipherSuite,
    key: &[u8; KEY_LEN],
    nonce: &[u8; NONCE_LEN],
    ciphertext: &[u8],
    aad: &[u8],
) -> Result<Vec<u8>, CryptoError> {
    if ciphertext.len() < TAG_LEN {
        return Err(CryptoError::ShortCiphertext);
    }
    let payload = Payload {
        msg: ciphertext,
        aad,
    };
    match suite {
        CipherSuite::Aes256Gcm => {
            let cipher = Aes256Gcm::new_from_slice(key)
                .map_err(|_| CryptoError::InvalidKeyLength(key.len()))?;
            let nonce = AesNonce::from_slice(nonce);
            cipher.decrypt(nonce, payload).map_err(|_| CryptoError::AadMismatch)
        }
        CipherSuite::ChaCha20Poly1305 => {
            let cipher = ChaCha20Poly1305::new_from_slice(key)
                .map_err(|_| CryptoError::InvalidKeyLength(key.len()))?;
            let nonce = ChaNonce::from_slice(nonce);
            cipher.decrypt(nonce, payload).map_err(|_| CryptoError::AadMismatch)
        }
    }
}

/// Page frame AAD: `"jawnql-page-v1" || file_uuid || page_number(u64 LE) ||
/// page_type(u8) || format_version(u16 LE)`.
pub fn page_aad(file_uuid: &FileUuid, page_number: u64, page_type: u8) -> Vec<u8> {
    let mut out = Vec::with_capacity(AAD_PAGE_PREFIX.len() + 16 + 8 + 1 + 2);
    out.extend_from_slice(AAD_PAGE_PREFIX);
    out.extend_from_slice(file_uuid.as_bytes());
    out.extend_from_slice(&page_number.to_le_bytes());
    out.push(page_type);
    out.extend_from_slice(&FORMAT_VERSION.to_le_bytes());
    out
}

/// Superblock AAD: `"jawnql-sb-v1" || file_uuid || generation(u64 LE) || slot(u8)`.
pub fn superblock_aad(file_uuid: &FileUuid, generation: u64, slot: u8) -> Vec<u8> {
    let mut out = Vec::with_capacity(AAD_SUPERBLOCK_PREFIX.len() + 16 + 8 + 1);
    out.extend_from_slice(AAD_SUPERBLOCK_PREFIX);
    out.extend_from_slice(file_uuid.as_bytes());
    out.extend_from_slice(&generation.to_le_bytes());
    out.push(slot);
    out
}

/// Wrapped-DEK AAD: `"jawnql-dek-v1" || file_uuid || key_epoch(u32 LE)`.
pub fn dek_wrap_aad(file_uuid: &FileUuid, key_epoch: KeyEpoch) -> Vec<u8> {
    let mut out = Vec::with_capacity(AAD_DEK_WRAP_PREFIX.len() + 16 + 4);
    out.extend_from_slice(AAD_DEK_WRAP_PREFIX);
    out.extend_from_slice(file_uuid.as_bytes());
    out.extend_from_slice(&key_epoch.0.to_le_bytes());
    out
}

/// WAL record AAD: `"jawnql-wal-v1" || wal_uuid || lsn(u64 LE) || record_type(u8)`.
pub fn wal_record_aad(wal_uuid: &FileUuid, lsn: u64, record_type: u8) -> Vec<u8> {
    let mut out = Vec::with_capacity(AAD_WAL_PREFIX.len() + 16 + 8 + 1);
    out.extend_from_slice(AAD_WAL_PREFIX);
    out.extend_from_slice(wal_uuid.as_bytes());
    out.extend_from_slice(&lsn.to_le_bytes());
    out.push(record_type);
    out
}

/// Backup/manifest block AAD: `"jawnql-backup-v1" || backup_uuid ||
/// block_index(u64 LE)`.
pub fn backup_aad(backup_uuid: &FileUuid, block_index: u64) -> Vec<u8> {
    let mut out = Vec::with_capacity(AAD_BACKUP_PREFIX.len() + 16 + 8);
    out.extend_from_slice(AAD_BACKUP_PREFIX);
    out.extend_from_slice(backup_uuid.as_bytes());
    out.extend_from_slice(&block_index.to_le_bytes());
    out
}

/// Wrap a file DEK under `K_house` with a fresh nonce and the typed wrap AAD.
pub fn wrap_dek(
    suite: CipherSuite,
    dek: &FileDek,
    k_house: &KHouse,
    file_uuid: &FileUuid,
    key_epoch: KeyEpoch,
) -> Result<WrappedDek, CryptoError> {
    let nonce = random_nonce()?;
    let aad = dek_wrap_aad(file_uuid, key_epoch);
    let sealed = seal(suite, k_house.as_bytes(), &nonce, dek.as_bytes(), &aad)?;
    let ciphertext: [u8; KEY_LEN + TAG_LEN] = sealed
        .as_slice()
        .try_into()
        .map_err(|_| CryptoError::InvalidKeyLength(sealed.len()))?;
    Ok(WrappedDek { nonce, ciphertext })
}

/// Unwrap a file DEK with `K_house`, the file UUID and key epoch.
pub fn unwrap_dek(
    suite: CipherSuite,
    wrapped: &WrappedDek,
    k_house: &KHouse,
    file_uuid: &FileUuid,
    key_epoch: KeyEpoch,
) -> Result<FileDek, CryptoError> {
    let aad = dek_wrap_aad(file_uuid, key_epoch);
    let plaintext = open(
        suite,
        k_house.as_bytes(),
        &wrapped.nonce,
        &wrapped.ciphertext,
        &aad,
    )?;
    let bytes: [u8; KEY_LEN] = plaintext
        .as_slice()
        .try_into()
        .map_err(|_| CryptoError::InvalidKeyLength(plaintext.len()))?;
    Ok(FileDek(bytes))
}

/// Rewrap a file DEK for K_house rotation: unwrap with the old K_house/epoch and
/// wrap with the new K_house/epoch using a fresh nonce. No page is rewritten.
pub fn rewrap_dek(
    suite: CipherSuite,
    wrapped: &WrappedDek,
    old_k_house: &KHouse,
    new_k_house: &KHouse,
    file_uuid: &FileUuid,
    old_epoch: KeyEpoch,
    new_epoch: KeyEpoch,
) -> Result<WrappedDek, CryptoError> {
    let dek = unwrap_dek(suite, wrapped, old_k_house, file_uuid, old_epoch)?;
    wrap_dek(suite, &dek, new_k_house, file_uuid, new_epoch)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn hex(bytes: &[u8]) -> String {
        let mut out = String::new();
        for byte in bytes {
            use fmt::Write as _;
            let _ = write!(out, "{byte:02x}");
        }
        out
    }

    fn uuid(byte: u8) -> FileUuid {
        FileUuid::from_bytes([byte; 16])
    }

    #[test]
    fn cipher_suite_ids_and_names() {
        assert_eq!(CipherSuite::Aes256Gcm.id(), 1);
        assert_eq!(CipherSuite::ChaCha20Poly1305.id(), 2);
        assert_eq!(CipherSuite::from_id(1), Ok(CipherSuite::Aes256Gcm));
        assert_eq!(CipherSuite::from_id(2), Ok(CipherSuite::ChaCha20Poly1305));
        assert_eq!(
            CipherSuite::from_id(9),
            Err(CryptoError::UnknownCipherSuite(9))
        );
        assert_eq!(CipherSuite::Aes256Gcm.name(), "aes-256-gcm");
        assert_eq!(CipherSuite::ChaCha20Poly1305.name(), "chacha20-poly1305");
    }

    #[test]
    fn file_uuid_hex_and_random() {
        let id = FileUuid::from_bytes([
            0x00, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0a, 0x0b, 0x0c, 0x0d,
            0x0e, 0x0f,
        ]);
        assert_eq!(id.to_hex(), "000102030405060708090a0b0c0d0e0f");
        assert_eq!(format!("{id}"), "000102030405060708090a0b0c0d0e0f");
        let a = FileUuid::random().unwrap();
        let b = FileUuid::random().unwrap();
        assert_ne!(a, b, "random file UUIDs must not collide");
    }

    #[test]
    fn aad_layouts_match_the_format_spec() {
        let id = uuid(0xAB);

        let page = page_aad(&id, 0x0102_0304_0506_0708, 2);
        let mut expected_page = b"jawnql-page-v1".to_vec();
        expected_page.extend_from_slice(&[0xAB; 16]);
        expected_page.extend_from_slice(&0x0102_0304_0506_0708u64.to_le_bytes());
        expected_page.push(2);
        expected_page.extend_from_slice(&1u16.to_le_bytes());
        assert_eq!(page, expected_page);

        let sb = superblock_aad(&id, 0x1122_3344_5566_7788, 1);
        let mut expected_sb = b"jawnql-sb-v1".to_vec();
        expected_sb.extend_from_slice(&[0xAB; 16]);
        expected_sb.extend_from_slice(&0x1122_3344_5566_7788u64.to_le_bytes());
        expected_sb.push(1);
        assert_eq!(sb, expected_sb);

        let dek = dek_wrap_aad(&id, KeyEpoch(7));
        let mut expected_dek = b"jawnql-dek-v1".to_vec();
        expected_dek.extend_from_slice(&[0xAB; 16]);
        expected_dek.extend_from_slice(&7u32.to_le_bytes());
        assert_eq!(dek, expected_dek);

        let wal = wal_record_aad(&id, 42, 4);
        let mut expected_wal = b"jawnql-wal-v1".to_vec();
        expected_wal.extend_from_slice(&[0xAB; 16]);
        expected_wal.extend_from_slice(&42u64.to_le_bytes());
        expected_wal.push(4);
        assert_eq!(wal, expected_wal);

        let backup = backup_aad(&id, 9);
        let mut expected_backup = b"jawnql-backup-v1".to_vec();
        expected_backup.extend_from_slice(&[0xAB; 16]);
        expected_backup.extend_from_slice(&9u64.to_le_bytes());
        assert_eq!(backup, expected_backup);
    }

    #[test]
    fn seal_and_open_roundtrip_both_suites() {
        for suite in [CipherSuite::Aes256Gcm, CipherSuite::ChaCha20Poly1305] {
            let key = [0x42u8; KEY_LEN];
            let nonce = [0x24u8; NONCE_LEN];
            let aad = page_aad(&uuid(1), 9, 2);
            let plaintext = b"jawnql sealed page payload";
            let sealed = seal(suite, &key, &nonce, plaintext, &aad).unwrap();
            assert_eq!(sealed.len(), plaintext.len() + TAG_LEN);
            let opened = open(suite, &key, &nonce, &sealed, &aad).unwrap();
            assert_eq!(opened, plaintext);
        }
    }

    #[test]
    fn empty_plaintext_roundtrips() {
        let key = [1u8; KEY_LEN];
        let nonce = [2u8; NONCE_LEN];
        let aad = superblock_aad(&uuid(3), 1, 0);
        let sealed = seal(CipherSuite::Aes256Gcm, &key, &nonce, b"", &aad).unwrap();
        assert_eq!(sealed.len(), TAG_LEN);
        assert_eq!(
            open(CipherSuite::Aes256Gcm, &key, &nonce, &sealed, &aad).unwrap(),
            b""
        );
    }

    #[test]
    fn tampering_wrong_key_and_wrong_nonce_fail() {
        let key = [7u8; KEY_LEN];
        let other_key = [8u8; KEY_LEN];
        let nonce = [9u8; NONCE_LEN];
        let other_nonce = [10u8; NONCE_LEN];
        let aad = wal_record_aad(&uuid(4), 100, 2);
        let plaintext = b"redo record bytes";
        let mut sealed = seal(CipherSuite::Aes256Gcm, &key, &nonce, plaintext, &aad).unwrap();

        // Flip one ciphertext byte.
        sealed[0] ^= 0x01;
        assert_eq!(
            open(CipherSuite::Aes256Gcm, &key, &nonce, &sealed, &aad),
            Err(CryptoError::AadMismatch)
        );
        sealed[0] ^= 0x01;

        // Wrong key.
        assert!(open(CipherSuite::ChaCha20Poly1305, &other_key, &nonce, &seal(
            CipherSuite::ChaCha20Poly1305,
            &key,
            &nonce,
            plaintext,
            &aad
        )
        .unwrap(), &aad)
            .is_err());

        // Wrong nonce keeps the tag invalid.
        let good = seal(CipherSuite::Aes256Gcm, &key, &nonce, plaintext, &aad).unwrap();
        assert_eq!(
            open(CipherSuite::Aes256Gcm, &key, &other_nonce, &good, &aad),
            Err(CryptoError::AadMismatch)
        );

        // Short ciphertext (no tag).
        assert_eq!(
            open(CipherSuite::Aes256Gcm, &key, &nonce, b"short", &aad),
            Err(CryptoError::ShortCiphertext)
        );
    }

    #[test]
    fn aad_binding_rejects_swapped_page_type_number_uuid_and_version() {
        let key = [0x55u8; KEY_LEN];
        let nonce = [0x66u8; NONCE_LEN];
        let file = uuid(1);
        let plaintext = b"page bytes";
        let sealed = seal(
            CipherSuite::Aes256Gcm,
            &key,
            &nonce,
            plaintext,
            &page_aad(&file, 10, 2),
        )
        .unwrap();

        // Correct context opens.
        assert!(open(
            CipherSuite::Aes256Gcm,
            &key,
            &nonce,
            &sealed,
            &page_aad(&file, 10, 2)
        )
        .is_ok());

        // Wrong page number (page swap).
        assert_eq!(
            open(
                CipherSuite::Aes256Gcm,
                &key,
                &nonce,
                &sealed,
                &page_aad(&file, 11, 2)
            ),
            Err(CryptoError::AadMismatch)
        );
        // Wrong page type.
        assert_eq!(
            open(
                CipherSuite::Aes256Gcm,
                &key,
                &nonce,
                &sealed,
                &page_aad(&file, 10, 3)
            ),
            Err(CryptoError::AadMismatch)
        );
        // Wrong file UUID (cross-file copy).
        assert_eq!(
            open(
                CipherSuite::Aes256Gcm,
                &key,
                &nonce,
                &sealed,
                &page_aad(&uuid(2), 10, 2)
            ),
            Err(CryptoError::AadMismatch)
        );

        // A page AAD is not a superblock/WAL/backup AAD even with the same bytes.
        assert!(open(
            CipherSuite::Aes256Gcm,
            &key,
            &nonce,
            &sealed,
            &superblock_aad(&file, 10, 2)
        )
        .is_err());

        let mut wrong_prefix = page_aad(&file, 10, 2);
        wrong_prefix[0] ^= 1;
        assert_eq!(
            open(CipherSuite::Aes256Gcm, &key, &nonce, &sealed, &wrong_prefix),
            Err(CryptoError::AadMismatch)
        );
    }

    #[test]
    fn random_nonces_and_keys_are_unique() {
        let mut nonces = std::collections::HashSet::new();
        for _ in 0..100 {
            assert!(nonces.insert(random_nonce().unwrap()));
        }
        let a = FileDek::generate().unwrap();
        let b = FileDek::generate().unwrap();
        assert_ne!(a.as_bytes(), b.as_bytes());
    }

    #[test]
    fn k_house_known_hkdf_vectors() {
        // HKDF-SHA256(IKM=bytes(0..32), salt="jawnql-kdf-salt-v1",
        //              info="jawnql K_house v1", L=32)
        let key: [u8; 32] = std::array::from_fn(|i| i as u8);
        let k_house = HouseKey::from_bytes(key).derive_k_house();
        assert_eq!(
            hex(k_house.as_bytes()),
            "d3b6acb5bc61a20907d223450c01aaf38edf0a7ae65ea0b196f81d36658e14bc"
        );

        let k_house_2 = KHouse::derive(&HouseKey::from_bytes([0xABu8; 32]));
        assert_eq!(
            hex(k_house_2.as_bytes()),
            "009125474d59d9789ee208f92dc375a9efbb2458124deedbe4073aba942fb2b3"
        );
        assert_ne!(k_house.as_bytes(), k_house_2.as_bytes());
    }

    #[test]
    fn debug_output_redacts_keys() {
        let house = HouseKey::from_bytes([0xAA; KEY_LEN]);
        let k_house = house.derive_k_house();
        let dek = FileDek::from_bytes([0xBB; KEY_LEN]);
        for rendered in [
            format!("{house:?}"),
            format!("{k_house:?}"),
            format!("{dek:?}"),
        ] {
            assert!(!rendered.contains("aa"));
            assert!(!rendered.contains("bb"));
            assert!(rendered.contains("redacted"));
        }
    }

    #[test]
    fn dek_wrap_unwrap_and_binding() {
        let k_house = KHouse::derive(&HouseKey::from_bytes([0x11; KEY_LEN]));
        let other_k_house = KHouse::derive(&HouseKey::from_bytes([0x22; KEY_LEN]));
        let file = uuid(0x33);
        let epoch = KeyEpoch(5);
        let dek = FileDek::from_bytes([0x44; KEY_LEN]);
        let suite = CipherSuite::Aes256Gcm;

        let wrapped = wrap_dek(suite, &dek, &k_house, &file, epoch).unwrap();
        assert_eq!(wrapped.to_bytes().len(), WRAPPED_DEK_LEN);

        // Unwrap in both suites where wrapped under that suite.
        let round = unwrap_dek(suite, &wrapped, &k_house, &file, epoch).unwrap();
        assert_eq!(round.as_bytes(), dek.as_bytes());

        // Reload from the boot-envelope bytes.
        let reloaded = WrappedDek::from_bytes(&wrapped.to_bytes()).unwrap();
        assert_eq!(reloaded, wrapped);
        assert_eq!(
            WrappedDek::from_bytes(&[0u8; 10]),
            Err(CryptoError::InvalidWrappedDekLength(10))
        );

        // Wrong file UUID, epoch, key or tampered wrapped bytes fail.
        assert_eq!(
            unwrap_dek(suite, &wrapped, &k_house, &uuid(0x34), epoch),
            Err(CryptoError::AadMismatch)
        );
        assert_eq!(
            unwrap_dek(suite, &wrapped, &k_house, &file, KeyEpoch(6)),
            Err(CryptoError::AadMismatch)
        );
        assert_eq!(
            unwrap_dek(suite, &wrapped, &other_k_house, &file, epoch),
            Err(CryptoError::AadMismatch)
        );
        let mut tampered = wrapped;
        tampered.ciphertext[0] ^= 0x80;
        assert_eq!(
            unwrap_dek(suite, &tampered, &k_house, &file, epoch),
            Err(CryptoError::AadMismatch)
        );

        // ChaCha suite also wraps/unwraps.
        let chacha = CipherSuite::ChaCha20Poly1305;
        let wrapped_chacha = wrap_dek(chacha, &dek, &k_house, &file, epoch).unwrap();
        assert_eq!(
            unwrap_dek(chacha, &wrapped_chacha, &k_house, &file, epoch)
                .unwrap()
                .as_bytes(),
            dek.as_bytes()
        );
    }

    #[test]
    fn rewrap_rotates_k_house_without_changing_the_dek() {
        let old_k = KHouse::derive(&HouseKey::from_bytes([0x01; KEY_LEN]));
        let new_k = KHouse::derive(&HouseKey::from_bytes([0x02; KEY_LEN]));
        let file = uuid(0x77);
        let dek = FileDek::generate().unwrap();
        let suite = CipherSuite::Aes256Gcm;
        let old_wrapped = wrap_dek(suite, &dek, &old_k, &file, KeyEpoch(1)).unwrap();

        let new_wrapped =
            rewrap_dek(suite, &old_wrapped, &old_k, &new_k, &file, KeyEpoch(1), KeyEpoch(2))
                .unwrap();
        assert_ne!(
            old_wrapped.to_bytes(),
            new_wrapped.to_bytes(),
            "rewrap uses a fresh nonce/ciphertext"
        );

        // New epoch + new K_house opens to the same DEK.
        let same_dek = unwrap_dek(suite, &new_wrapped, &new_k, &file, KeyEpoch(2)).unwrap();
        assert_eq!(same_dek.as_bytes(), dek.as_bytes());

        // Old epoch / old K_house no longer open the new wrap.
        assert!(unwrap_dek(suite, &new_wrapped, &new_k, &file, KeyEpoch(1)).is_err());
        assert!(unwrap_dek(suite, &new_wrapped, &old_k, &file, KeyEpoch(2)).is_err());
    }

    #[test]
    fn seal_random_returns_its_nonce() {
        let key = [0x3cu8; KEY_LEN];
        let aad = backup_aad(&uuid(9), 1);
        let plaintext = b"backup block";
        let (nonce, sealed) =
            seal_random(CipherSuite::ChaCha20Poly1305, &key, plaintext, &aad).unwrap();
        assert_eq!(
            open(CipherSuite::ChaCha20Poly1305, &key, &nonce, &sealed, &aad).unwrap(),
            plaintext
        );
    }
}
