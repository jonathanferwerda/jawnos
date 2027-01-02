# Phase 2 — the house key (`K_house`) and the password as a recovery share

**Status:** implemented and drilled 2026-10-20 (v0.1.940–v0.1.959). The
password no longer resolves the data key and, since v0.1.959, no longer seals a
recovery share of it: the stored `__president/password_share` row is deleted by
a backfill and no login or password change mints another. Threshold shares
(paper or device) are the way back in. The lost-key drill passes on a scratch
copy and on a stand-in spare machine (fresh `HOME`, fresh snapshot, no key
file, three released shares, vault re-seeded).
**Read with:** `docs/house-key-roles-and-shamir.md`, `docs/app-only-access.md`, `help.pl` → `security`.

## Why

Today the house password is both the login and the data key:

```
sesh_check(password) -> login_gate -> session_suds -> note/file encryption
```

v0.1.938 removed the password from the citizen login — a password login is now a
`guest` + `bootstrap` session, and the app key is the citizen door — but the
password still unwraps the vault. Possessing it can still recover the house and
re-enrol a device. Phase 2 separates **authentication** from **key custody**.

## Current state after v0.1.938

- `sesh_check`: password -> `guest` + `bootstrap=1`; the peer rail
  (`neighbour`/`remote_timestamp`) -> `resident` + `peer=1` only when the login
  is body-bound and signed against a roster row. A browser Gate login no longer
  borrows the peer flag from `president`/`backup`, and an unproved password login
  stays `guest` + `bootstrap`.
- `app_login` promotes a paired app to `citizen` and clears `bootstrap`.
- `authentication_passer` denies a bootstrap session every manager path except the
  public pairing/recovery rail (`/manager/device/*`, `/sesh_check`, `/gate`,
  `/manager/health`, public assets), **even when `app_access=off`**.
- No loopback app-gate bypass: a tunnel proxy can make a remote browser look local.
- `app_access = enforce`. Enrolled: Chrome - Linux (app), Browser - Linux (app),
  two Android devices (phone). Two WebKit **Desktop window** rows have no app key
  and are denied `/manager`; they can pair, not open.
- Peer leases: `remote_machines.privilege` / `grant_scope` / `grant_expires`,
  `peer_allows`, action and message gates, rate limits (30 messages/min, 120
  actions/hour).
- The recovery code (`__president/recovery`) is sealed to the suds;
  `/manager/device/recover` unwraps it and pairs a device. A browser pairing key
  alone is not an app session under enforce.
- The password no longer rides URLs: `sesh_check` uses a POST body plus a
  `body_sha256` bound to the signed query.

## Target

- **`K_house`** — a random 32-byte data key, never derived from the password.
  Notes, files, backups and the vault use it.
- **Device-wrapped copies** — each authorised device gets `K_house` wrapped to its
  key. Prefer an ephemeral X25519 key per login (forward secrecy). P-256 phones can
  ECDH; Ed25519 device keys need conversion to X25519 (libsodium
  `crypto_sign_ed25519_pk_to_curve25519`) or a device-generated X25519 key.
- **Password = recovery share** — `wrap(K_house, Argon2id(password, salt))`, stored
  offline or as Shamir shares. It recovers the house; it does not log in.
  **Retired (v0.1.959):** the password is a login; it is not a recovery share.
- `session_suds` returns `K_house` (unwrapped for the session), not the password.
- Citizen sessions: app/device key challenge (+ biometric on phones). Password-only:
  bootstrap.
- Residents/guests: peer cards/tickets, never `K_house`.

## Decision recorded (2026-10-20) — the wrap curve

The device keys in `paired_devices` are not one kind:

| Column | Format | Can agree (ECDH)? |
| --- | --- | --- |
| `pubkey`, `app_pubkey` | Ed25519, PEM | no — signing only |
| `bio_pubkey` (phones) | P-256 SPKI, base64 DER | yes |

This box has libsodium, but nothing here depends on it: `Crypt::PK::X25519`
cannot import an Ed25519 key, so the conversion is done in plain Perl and
checked against libsodium (see below). Decision:

- the wrap takes any CryptX key object that can agree: **X25519** (a key the
  device generates for transport) or **P-256** (the phone's bio key); a hybrid
  recipient is `{ x25519 => …, mlkem768 => … }` (raw 32-byte X25519 and PEM or
  DER ML-KEM-768 halves are all accepted);
- a bare Ed25519 object is **refused** by `house_key_wrap`; conversion is an
  explicit step (`house_key_ed25519_x25519_public`), never silent;
- the blob records the algorithm (`JHKY1`; alg 1 = X25519, alg 2 = P-256, alg 3
  = X25519 + ML-KEM-768 hybrid, alg 5 = X25519 + Classic McEliece 6960119
  hybrid), so a later route can add one without
  ambiguity. The ids are the `house_key_wrap` rows of the crypto profile
  registry (`@crypto_profile` in `perl/subroutines.pl`; `docs/crypto-profile.md`).

Implemented in `lib/JawnOS/Domain/Tunnel.pm` as `house_key_wrap` /
`house_key_unwrap`, with `house_key_wrap_alg` choosing the alg through the
registry. Every wrap mints a fresh sender key pair, so **nothing is
stored: no wrapped copies and no `house_keys` table.** A leaked blob is useless
once the throwaway half is gone.

### Implemented 2027-01-01 — alg 3, the X25519 + ML-KEM-768 hybrid

- `house_key_wrap` sends alg 3 whenever the recipient holds both halves (`{ x25519 => …,
  mlkem768 => … }`): an ephemeral X25519 agreement plus an ML-KEM-768 encapsulation (openssl
  3.5 `pkeyutl -encap`; CryptX 0.085 has no ML-KEM module), mixed into one key with
  `SHA-256(context || x_shared || kem_ss || eph_pub || device_pub || kem_ct)` under the row's
  own context `jawnos/house-key/v1/x25519+mlkem768`, AES-256-GCM body with that context as AAD.
  A recipient holding only an X25519 or P-256 key falls back to alg 1 / alg 2 (rows
  `fallback`). `house_key_unwrap` still accepts 1 and 2, and unwraps alg 3 only when both
  private halves are present (openssl `pkeyutl -decap`). `t/2378-crypto-wrap-alg3.t` round-trips
  1, 2 and 3 and refuses a wrong or missing half.
- The blob for alg 3 keeps the `JHKY1` head and adds a 2-byte length + the 1088-byte ML-KEM-768
  ciphertext after the ephemeral X25519 key: magic | alg(3) | len | eph_pub | kct_len | kem_ct |
  iv | tag | ct. The alg byte still selects the unwrap path.
- Implemented 2027-01-01 (job 00001336) — the **browser/desktop device side** of the algorithm. The
  server accepts and stores a device's ML-KEM-768 share-key half and wraps stored shares as alg 3
  when it is on file (`paired_devices.share_pubkey_kem`, `POST /manager/security/shares/key`,
  `house_key_share_wrap` / `house_key_share_recipient` / `house_key_share_create_set`). On the
  device, `public/js/universal/08_device_shares_shadow_mode.js` (`jawnosShareCrypto`) now generates
  an ML-KEM-768 key beside the X25519 share key where WebCrypto has ML-KEM-768
  (`generateMlkem()` / `mlkemSupported()`), keeps the private half non-extractable in IndexedDB
  (`share_kem_key`, SPKI at `share_kem_spki`), and unwraps alg 3 with both halves: X25519 agreement
  plus `crypto.subtle.decapsulateBits` ML-KEM-768, the same NUL-separated SHA-256 derivation under
  `jawnos/house-key/v1/x25519+mlkem768` and AES-256-GCM AAD as `Tunnel.pm`. `public/js/manager/security/01_house_key.js`
  mints the KEM half for an existing device too and posts its base64 SPKI DER as `share_pubkey_kem`
  beside `share_pubkey` (`ensureShareKey`); a platform without ML-KEM omits the KEM half and keeps
  alg 1 (the fallback row), and an alg 3 blob without the ML-KEM private key, with a ciphertext
  length that is not 1088 or with a corrupt ciphertext is refused (never downgraded to alg 1).
  An existing device with only the X25519 key mints the ML-KEM-768 half the next time
  `ensureShareKey` runs (Recovery view opened or a share release), and the re-post is idempotent, so
  older installs move to alg 3 without re-pairing. Legacy alg 1 shares still open through the fallback.
  The recovery release path now seals alg 3 to an asker that advertised an ML-KEM-768 key (job
  `00001394`, below); without that it still seals alg 1. Because legacy alg 1 shares still
  open, a device that registered `share_pubkey_kem` still accepts an alg 1 wrap — a residual
  downgrade a compromised house could use; the house is the trust boundary, and an alg floor tied to
  the recorded share alg is optional future hardening.

### Implemented 2027-01-01 — recovery asker ML-KEM-768 half (job 00001394)

- `public/js/device.js` (`wireShareRecovery`) mints an ML-KEM-768 key beside its ephemeral X25519
  key where WebCrypto has ML-KEM (`generateMlkem` / `mlkemSupported`), posts the base64 SPKI DER as
  `kem_pubkey` to `POST /manager/device/shares/request`, and passes the ML-KEM private key to
  `jawnosShareCrypto.unwrap` when the releases arrive; without ML-KEM the ask stays alg 1.
- The server validates and stores the half in `house_key_share_requests.asker_pubkey_kem` (schema +
  migration, `house_key_share_kem_public`: 1206-byte ML-KEM-768 SPKI with its header; a bad key
  refuses the request), returns it as `asker_pubkey_kem` from
  `POST /manager/security/shares/requests`, and the release row in
  `templates/security/recovery.html.ep` carries `asker_kem` beside `asker`.
- `jawnosShareCrypto.wrap_alg3(bytes, recipientRawB64, recipientKemSpkiB64)` seals the share as
  the alg 3 hybrid to the asker's raw X25519 public key + ML-KEM-768 SPKI: ephemeral X25519
  agreement plus `crypto.subtle.encapsulateBits` ML-KEM-768, the same NUL-separated SHA-256 under
  `jawnos/house-key/v1/x25519+mlkem768` and AES-256-GCM AAD as `Tunnel.pm`, blob
  magic | alg(3) | eph_pub(44) | kct_len(2) | kem_ct(1088) | iv | tag | ct (strict lengths). The
  release handler in `01_house_key.js` uses `wrap_alg3` when the asker advertised a KEM key and the
  browser has ML-KEM, else `wrap` (alg 1).
- The release route validates the blob (`house_key_share_blob_check`): JHKY1 magic; alg 1 with a
  44-byte ephemeral key, or alg 3 with a 44-byte ephemeral key and the 1088-byte ML-KEM-768
  ciphertext; alg 3 is refused when the asker advertised no KEM key, and any other alg, garbage or
  an oversized blob is refused before it is stored.
- `t/2387-recovery-asker-kem.t` + `t/lib/recovery_asker_kem.js` round-trip: JS `wrap_alg3` to the
  Perl asker keys, Perl `house_key_unwrap` opens it with both private halves, JS unwraps its own
  wrap, the alg 1 wrap still works, and the blob check refuses the bad shapes.


### Implemented 2027-01-01 — alg 5, the X25519 + Classic McEliece 6960119 hybrid (S6)

- `house_key_wrap` sends alg 5 when the recipient holds `{ x25519 => …, mceliece6960119 =>
  <1047319-byte public key> }` and does not also hold `mlkem768` (row 3 comes first, so an
  ML-KEM-768 recipient still gets alg 3). `house_key_unwrap` takes `{ x25519 => …, mceliece6960119
  => <13948-byte secret key> }`; both halves must be present and right.
- The code-based KEM runs the `mceliece` CLI from the Debian package `mceliece` 0~20241009-2
  (`libmceliece1`, Classic McEliece microlibrary): OpenSSL 3.5.10 has no HQC/McEliece provider and
  CryptX has no binding, and HQC is not packaged on this box. The tools speak file descriptors
  only: `mceliece6960119f-keypair 5>pub 9>sec`, `mceliece6960119-enc 4<pub >ct 7>ss`,
  `mceliece6960119-dec 8<sec 7>ss <ct`; the wrap runs them with fork + dup2, no shell.
- The blob keeps the `JHKY1` head and the same shape: magic | alg(5) | len | eph_pub (44) |
  kct_len(2) | 194-byte McEliece ciphertext | iv | tag | ct, derived under its own context
  `jawnos/house-key/v1/x25519+mceliece6960119` with the same SHA-256 mix. Unwrap bounds
  `kct_len` to the row's `ct_len` (194) before decapsulation.
- Still to come: the browser/desktop device half (generate the Classic McEliece keypair, send
  the public key, unwrap alg 5) and the `mceliece` package on every machine that runs it.
  `t/2385-crypto-s6-code-kem.t` round-trips alg 5 and refuses a wrong half, a tampered
  ciphertext, a forged ciphertext length and a retired row.

### Implemented 2026-10-20 (v0.1.940–v0.1.941)

- `house_key_wrap` / `house_key_unwrap` — ephemeral ECDH + AES-256-GCM; X25519
  (alg 1) and P-256 (alg 2). No stored copies, no `house_keys` table.
- `house_key_ed25519_x25519_public` / `_private` — the birational map and the
  SHA-512 + clamp, in pure Perl. Checked against libsodium on four random keys,
  public and private, byte for byte. **So an app key needs no new key type:**
  convert its public half to wrap, and its seed to unwrap.
- `house_key_password_seal` / `_open` — the recovery share: Argon2id from
  OpenSSL 3.2+, or from the `argon2` tool with the same parameters and the
  same bytes where OpenSSL is older (the probe asserts the two agree). The
  salt is printable base64 so both providers hash identical bytes. Only when
  neither provider exists does a new share fall back to `scrypt`, then
  `pbkdf2,600000`; the descriptor and salt are stored in the blob, so a share
  sealed by an older machine still opens.
- The password share (`settings` `__president/password_share`) was minted by the
  first password login and rewritten on a password change. **v0.1.959 removes
  it:** `password_share_store` is no longer called, the recovery route's
  password branch is gone, and the `password_share_retired` backfill deletes the
  stored row once per database. A lost key needs the paper code or three shares.
- `session_suds` refuses a bootstrap session outright: a password login never
  resolves the data key, even when the worker already holds it in `$gb::suds`.
  Proved device/app sessions and internal work (no `$c`) are unchanged.

**Termux:** all of it uses CryptX and OpenSSL, both already present in the
app's Perl; no libsodium, no `Crypt::NaCl::Sodium`, no compiler. Where a Termux
OpenSSL lacks Argon2, the seal records `scrypt` instead and still opens.

## Migration order (do not reorder)

1. **Prove recovery first.** Keep the current password-wrapped suds. Add the
   `K_house` wrapper alongside it and test a full restore on a spare machine. Do
   not remove the old path until the drill passes.
2. **Introduce `K_house`.** Generate it; decrypt the current vault with the suds;
   re-encrypt with `K_house`; store `K_house` wrapped for every active
   `paired_devices` row that has an app or biometric key.
3. **Unwrap at login.** After a successful app/device challenge, the device sends
   an ephemeral public key; the server wraps `K_house` to it; the session holds
   `K_house`. `session_suds` returns it.
4. **Password becomes recovery only.** ~~Re-wrap `K_house` under
   `Argon2id(password)`; store the recovery blob. Change `/manager/device/recover`
   to unwrap `K_house` (not the suds), then require a device key challenge before
   minting a citizen session.~~ Retired in v0.1.959: the password is a login,
   never a recovery share.
5. **Per-person roles.** Citizens get their own credentials/keys; residents and
   guests get tickets/peer cards. Stop sharing the password.
6. **KDF and attempts.** Argon2id, or PBKDF2 at >= 600k (the note KDF is 10k, too
   weak for a password); per-IP/house backoff; audit; short sessions; rotation.
7. **Threshold recovery.** Shamir 3-of-5 for `K_house`; no single password.

## Code touchpoints

- `Manager.pl`: `post '/sesh_check'`, `post '/manager/device/app_login'`,
  `app_session_ok`, `app_public_path`, `authentication_passer` (bootstrap gate),
  `post '/manager/device/recover'`, `security_initializer`,
  `post '/manager/security/recovery/create'`.
- `subroutines.pl`: `login_gate`, `suds_grabber`, `session_suds`, `vault_seed`,
  `vault_read`, `note_encrypter` / `note_decrypter`, `seal_file` / `open_file`,
  `rotate_house_key`, `recovery_code_*`, `peer_*` lease helpers.
- `database/schema.sql`: `paired_devices` (`pubkey`, `app_pubkey`, `bio_pubkey`,
  `kind`, `share_pubkey`, `share_pubkey_kem`), and `house_key_shares` / `house_key_share_requests` /
  `house_key_share_releases` for threshold recovery. A stored share is always
  wrapped to a device's X25519 key — as the alg 3 hybrid (X25519 + ML-KEM-768) when the device
  also registered its ML-KEM-768 share-key half in `share_pubkey_kem`, else the alg 1
  fallback; the server never holds one in the clear.
- Backup/sync: `backup_now`, `rsync_*`, `vault_share`, `key_push`, and the
  "newest wins" rule for the recovery blob.
- Help: `security`, `devices_and_mesh`, `sealing_files`; add labels in all sixteen
  languages for anything new.

## Risks and guardrails

- **Never demote the password before a tested `K_house` recovery path exists.** A
  lost device must not mean a lost house. *Done in v0.1.959:* the threshold drill
  passes and the password share is gone.
- ~~Keep the old password-wrapped suds until the new path has been drilled on a
  spare machine.~~ Done: the stand-in spare-machine drill passes.
- **No loopback app-gate bypass.** A tunnel proxy can make a remote browser look
  local.
- The database carries no password-sealed copy of the house key: v0.1.959 removed
  the row and no login mints another. It carries the recovery code's sealed blob
  and the shares wrapped to device X25519 keys; a copy of the database alone opens
  neither.
- Do not share app/device keys; they are per-device. A stored share is wrapped to
  one device key, so revoking a device deletes its share as well as its row.
- Backups carry the recovery blob and the wrapped device shares (they are settings
  and table rows). The paper shares and the paper code are the pieces that must not
  live only beside the backup.
- ~~Decide the Ed25519 -> X25519 route~~ — **resolved 2026-10-20**: the
  conversion is pure Perl, checked against libsodium, so no native module is
  required on the server or on Termux.
- ~~The two Desktop window rows~~ — still keyless and denied `/manager` under
  enforce; they can pair but not open. Tracked under What remains.

## What remains

Steps 1–7 of the migration order are done. The password is a login and never a
recovery share; three paper or device shares recover the house. A stand-in
spare-machine drill (fresh `HOME`, fresh snapshot, no key file) passes. What is
left is operational, not a phase:

1. Run the same drill on a physical spare machine with three shares the person
   actually holds, before relying on it.
2. The two **Desktop window** rows still hold no app key and are denied
   `/manager` under enforce. Add the bridge or remove them.
