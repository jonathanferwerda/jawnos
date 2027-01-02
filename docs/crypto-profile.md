# Cryptographic profile — algorithm registry, versions and migration

**Status:** design note, 2027-01-01 (tree at v0.1.8502); slice 1 (the registry and its agility tests) landed 2027-01-01. Slices 2–8 are on the job board as the roadmap item below. **Read with:** `docs/house-key-phase2.md`,
`docs/house-key-roles-and-shamir.md`, `docs/app-only-access.md`, `docs/sync-transport.md`,
`scripts/house_ca.pl`, `perl/webauthn.pl`, `help.pl` → `security`.

This note answers one question: the US government has told the world to move off P-256 and Ed25519
sooner than planned, and whatever the house moves *to* will get the same warning one day. What does
JawnOS own, so a future warning is a config change instead of a rewrite?

The answer: **JawnOS owns a profile over standard primitives, not a primitive of its own.**

---

## Why now — the USG follow-up statement

The USG follow-up joint statement on post-quantum cryptography (ODNI, ONCD, NSA, CISA and NIST;
published around the turn of 2027, following Executive Order 14412 of June 2026, the 2 December 2026
ONCD/NSA/CISA joint statement, and the NSA CSA of December 2026) advises migrating on an accelerated
timeline away from:

- DSA;
- deprecated Diffie-Hellman groups (IKE groups 22, 23, 24);
- elliptic-curve pairing-based cryptography;
- prime-field elliptic curves other than **P-384** or **P-521** — it names **EC DH P-256,
  EC DSA P-256 and Ed25519**.

It asks for immediate mitigation of the first three, an interim move to algorithms still approved in
NIST's revised transition guidance (`csrc.nist.gov/projects/crypto-transitions`), and CNSA 2.0 for
national security systems (CNSA 1.0 until a 2.0 implementation is feasible). Its priority order for
what to migrate first: **long-term confidential data**, then **keys underpinning trust
infrastructure and authentication**, then internet-facing exposure, then time to transition.

JawnOS is a personal, self-hosted house, not a USG system and not a supplier to one, so the statement
is guidance for us and not a compliance duty. It still matters, because two of the three families the
house uses for signing and key agreement today are exactly the ones it names: **P-256** and
**Ed25519**.

---

## Decision — own the profile, not the primitive

Do not design a house cipher, hash, KDF, signature scheme or key-agreement. A private primitive has
no attack record, no open cryptanalysis, no constant-time Perl, no accelerator, no library, and no
interoperability with the four things JawnOS's crypto actually runs on — OpenSSL/TLS, platform
authenticators, Android Keystore, OpenSSH. It would also be *unreviewed* under every future USG-style
rule rather than *standard, on a timetable*.

What JawnOS does own is its **cryptographic profile**:

1. **Standard primitives only.** A primitive is permitted only if it is a NIST standard (FIPS 203
   ML-KEM, FIPS 204 ML-DSA, FIPS 205 SLH-DSA) or still approved on NIST's transition page.
2. **Every stored or on-wire object names its algorithm.** One version or algorithm id per object so
   a primitive can be retired by editing a registry row, not by rewriting call sites.
3. **Hybrid by default during migration.** A classical primitive plus a PQC primitive, so a weakness
   in either half still leaves the other half, and one half can be dropped on schedule.
4. **Dual-accept on read, new-only on write, one retirement date per algorithm id.**
5. **No silent key-kind conversion.** `house_key_wrap` already refuses a bare Ed25519 key rather than
   guessing (`docs/house-key-phase2.md`); keep that rule for every new algorithm.
6. **Symmetric crypto is out of scope.** AES-256-GCM, SHA-256/SHA-384 and Argon2id are not
   challenged by the statement and remain current.

---

## Algorithm registry — what the house uses today

| Purpose | Primitive today | Site (facts from the code, 2027-01-01) | Status | Interim | Target |
|---|---|---|---|---|---|
| House CA key and CA signature | ML-DSA-87 root (FIPS 204, CNSA 2.0) signs the ML-DSA-65 CA (FIPS 204) which signs P-384 and ML-DSA-65 leaves; P-384 CA kept for legacy | `scripts/house_ca.pl` (`house-ca-root.{key,pem}` ML-DSA-87 root, `house-ca-mldsa.{key,pem}` ML-DSA-65 CA, `house-ca.{key,pem}` P-384 CA; `issue --pq` leaf sign) | S7 landed 2027-01-01 (job `00001217`): root ML-DSA-87 -> ML-DSA-65 CA -> ML-DSA-65 leaves; P-384 legacy tree unchanged; older ML-DSA-65 and P-384 leaves verify during the dual-trust window | — | hash-based (SLH-DSA) root when its signature size is acceptable |
| Peer TLS leaf key | ECDSA P-384 (`secp384r1`, SHA-384) default; ML-DSA-65 leaf with `--pq` | `scripts/house_ca.pl:380` (P-384 leaf), `:370` (ML-DSA-65 leaf), `:385` / `:374` (sign) | P-384 current; ML-DSA-65 leaf ready in the dual-trust window (`peer-pq-*`) | — | ML-DSA-65/87 |
| Fresh-install placeholder cert | ECDSA P-384 (`secp384r1`), SHA-384 | `lib/JawnOS/Platform/TLS.pm:68` | self-signed bootstrap only (S4 step 1, landed 2027-01-01) | — | ML-DSA-65 |
| HTTPS listener key exchange | explicit group list `X25519MLKEM768:P-384:X25519:P-256` (`lib/JawnOS/Platform/TLS.pm` `listener_group_list`), applied to the server-side TLS defaults before the server processes fork (`perl/President.pl:536-545`); listener TLS is set by the Mojo listen URL `?cert=…&key=…` in `perl/President.pl:306-307`, `:516-517` | in place (S5, 2027-01-01): hybrid first, P-384 next, classical fallback | — | `MLKEM768` + P-384 |
| Peer request signing | Ed25519 primary + ML-DSA-65 half (hybrid); new peer keys are hybrid, pure Ed25519 is the fallback kind | `lib/JawnOS/Domain/Crypt.pm:950-1330`; verify `lib/JawnOS/Domain/People.pm:197-214` | hybrid current; Ed25519 accepted per peer through its recorded kind | pure ML-DSA-65 accepted too | ML-DSA-65 / ML-DSA-87 |
| Crest record signing | hybrid Ed25519 + ML-DSA-87 (`alg` `ed25519+ml-dsa-87`, `sig` 64 + `sig_mldsa` 4627 + `pubkey_mldsa` 2614 SPKI) for a new `CK3:` key; an older `CK2:` key signs hybrid Ed25519 + ML-DSA-65 (sig 3309, SPKI 1974); old Ed25519 records (no `alg`) still verify | `lib/JawnOS/Domain/Crypt.pm` (`crest_key_generate`, `crest_sign_record`, `crest_verify_record`), registry `perl/subroutines.pl` `@crypto_profile` | S7 landed 2027-01-01 (job `00001217`): ML-DSA-87 current for long-lived records; ML-DSA-65 hybrid and pure ML-DSA-65 readable | pure ML-DSA-87 accepted too | hash-based (SLH-DSA) record signature when its size is acceptable |
| House-key wrap, Shamir share wrap | alg 3 = ephemeral X25519 + FIPS 203 ML-KEM-768 (both shared secrets mixed under their own context, AES-256-GCM body); alg 1 = X25519, alg 2 = P-256 classical fallbacks | `lib/JawnOS/Domain/Tunnel.pm:604-899`; magic `perl/subroutines.pl:787`, registry `:812` | hybrid current; 1 and 2 fallback for a device holding only the classical half | server and device share transport landed (`share_pubkey_kem`, `house_key_share_wrap` alg 3; browser/desktop ML-KEM-768 share key and alg 3 unwrap in `08_device_shares_shadow_mode.js`, job `00001336`); recovery asker ML-KEM-768 half landed (job `00001394`): `asker_pubkey_kem`, `wrap_alg3` and `house_key_share_blob_check` | alg 4 = ML-KEM-768 (ML-KEM-1024 for CNSA) |
| House-key wrap, Shamir share wrap | alg 3 = ephemeral X25519 + FIPS 203 ML-KEM-768; alg 5 = ephemeral X25519 + Classic McEliece 6960119 (libmceliece CLI, code-based hedge, S6); both hybrids mix both shared secrets under their own context, AES-256-GCM body; alg 1 = X25519, alg 2 = P-256 classical fallbacks | `lib/JawnOS/Domain/Tunnel.pm` (`house_key_wrap`, `house_key_unwrap`, `house_key_mceliece_*`); magic `perl/subroutines.pl:787`, registry `@crypto_profile` | alg 3 and alg 5 current (alg 5 when the recipient holds a Classic McEliece public key and no ML-KEM-768; row 3 stays first); 1 and 2 fallback for a device holding only the classical half; 4 (ML-KEM-768) planned | server-side share transport landed (`share_pubkey_kem`, `house_key_share_wrap` alg 3); browser/desktop ML-KEM-768 share key remains; alg 5 needs the Debian `mceliece` package (libmceliece 0~20241009) on the machines that run it | alg 4 = ML-KEM-768 (ML-KEM-1024 for CNSA); HQC when packaged |
| Browser login / desktop app key | Ed25519 (WebCrypto / desktop keyring); phone bio key EC P-256 | `lib/JawnOS/Controller/manager_device.pm:308-309`; `docs/app-only-access.md:38-47` | migrating-out | hybrid when the platform exposes ML-DSA | platform-driven |
| Passkey / WebAuthn credential | EC2 P-256 or OKP Ed25519 | `perl/webauthn.pl:229-266`, `:407` | accepted, platform-controlled | keep accepting; add ML-DSA when authenticators ship it | platform-driven |
| Phone biometric unlock key | EC P-256 in Android Keystore, `SHA256withECDSA` | `android/app/src/main/java/com/jawnos/app/JawnBiometricKey.java:110`, `:243` | accepted, platform-controlled; lowest priority (local factor, not long-term data) | — | Android Keystore's own PQC support |
| Peer SSH | OpenSSH ed25519 keys; hybrid `mlkem768x25519-sha256` KEX in current OpenSSH | `scripts/remote_machine.pl:352` | external | follow OpenSSH | follow OpenSSH |

**Not present anywhere in the tree:** DSA, deprecated DH groups and pairing-based cryptography. The
PQC primitives in use (ML-KEM-768 in house-key wrap alg 3, ML-DSA-65 in the peer hybrid and the house
CA/leaf) all come from OpenSSL 3.5 — no house-designed cipher, hash, KDF or signature scheme.

---

## The registry in code (slice 1, landed 2027-01-01)

`@crypto_profile` in `perl/subroutines.pl:812` is the one registry. A row is:

| Field | Meaning |
|---|---|
| `use` | what the algorithm is for: `house_key_wrap` (the `JHKY1` alg byte) or `peer_signature` (a peer/device PEM key kind) |
| `id` | the value the envelope or the key carries: the wrap blob's alg byte (1, 2, …) or the key-kind name (`ed25519`) |
| `primitive` | the standard primitive (`X25519`, `P-256`, `Ed25519`, `X25519 + ML-KEM-768`, …) |
| `family` | the assumption family it rests on (`ec`, `lattice`, `rsa`, …) |
| `algo` / `key_class` | id ↔ implementation: the implementation the wrap path runs and the CryptX key class that runs it |
| `openssl_alg`, `spki_prefix` + `spki_len`, `spki_oid` | for a signature kind: how a new key is generated and how a PEM key's own DER is read back to the row |
| `hybrid`, `components` | a hybrid row names every half the envelope must carry |
| `status` | `current` (written when the recipient can run every half of the row, and read), `fallback` (read, and written only when no current row fits the recipient), `legacy` (read only), `retired` (refused on read and write), `planned` (declared for a later slice; neither) |
| `replacement`, `retire_after` | the id that takes over and the date the row retires |
| `context` | the KDF/AAD label a wrap row derives under |

Helpers (all in `package subs`, `perl/subroutines.pl:848-965`): `crypto_profile_row($use, $id)`,
`crypto_profile_rows($use)`, `crypto_profile_allows($row, $mode)`,
`crypto_profile_write_row($use, $key_class?)`, `crypto_profile_write_row_for($use, \%available)`,
`crypto_profile_pem_row($use, $pem)` and `crypto_profile_hybrid_ok($row, \%parts)`.

What reads it today:

- **The house-key wrap map.** `house_key_wrap_alg` / `house_key_wrap` / `house_key_unwrap`
  (`lib/JawnOS/Domain/Tunnel.pm:604-899`): a recipient is either a CryptX key object that can
  agree (X25519 or P-256, the classical form) or `{ x25519 => …, mlkem768 => … }` for the alg 3
  hybrid (public halves to write, private halves to unwrap; raw 32-byte X25519 and PEM or DER
  ML-KEM keys are all accepted). `crypto_profile_write_row_for` picks the current row the
  recipient can run every half of — alg 3 when both are there — else the fallback row for the
  half it holds (alg 1 or 2); a legacy, retired or planned row never writes, and an ML-KEM-only
  recipient fits no writable row. Unwrap resolves the blob's alg byte to a readable row and
  requires every half the row names (for alg 3, both private halves and their ciphertext),
  so a wrong or missing half, a wrong-curve device, or an unknown, planned or retired id
  unwraps nothing. A bare Ed25519 key has no wrap row and is still refused rather than
  converted.
- **The peer key-kind map.** `peer_key_paths` / `peer_mldsa_paths` / `peer_key_kind` /
  `peer_key_map` / `peer_local_kind` / `peer_sign_request` / `peer_verify_signature` /
  `peer_verify_hybrid` in `lib/JawnOS/Domain/Crypt.pm` and `signature_verify` in
  `lib/JawnOS/Domain/People.pm`: new peer keys are the hybrid (Ed25519 primary at
  `~/.peer.key` + ML-DSA-65 half at `~/.peer.mldsa.key`), signed as the two raw signatures one
  after the other under `X-Peer-Key-Kind: ed25519+ml-dsa-65`, with the second public key
  offered in `X-Peer-Key-MLDSA`. A row's `sig_len` splits the signature by component, and
  `crypto_profile_hybrid_ok` requires both halves to verify. A first verified contact pins
  `remote_machines.pubkey`, `pubkey_kind` and (hybrid) `pubkey_ml_dsa`; the offered kind must be
  the kind the offered key's own SPKI proves before anything is pinned. A pinned hybrid peer
  can never downgrade to a single Ed25519 signature, while a peer whose recorded kind (or an old
  row with no kind, read from the key's own SPKI) is `ed25519` still verifies its single
  signature, and a pure `ml-dsa-65` peer verifies against its ML-DSA-65 key. A retired kind is
  refused before openssl or CryptX runs.

Slice 2's alg 3 (`x25519+mlkem768`) is live, with the openssl 3.5 CLI doing ML-KEM-768
(`genpkey`, `pkeyutl -encap`/`-decap`, list-form without a shell) because CryptX 0.085 has no
ML-KEM module. Slice 3's `ed25519+ml-dsa-65` and `ml-dsa-65` are live for peer signatures the
same way (ML-DSA-65 through `openssl pkeyutl -sign`/`-verify -rawin`), with `ed25519` moved to
`fallback`; alg 4 (`mlkem768`) and the `peer_signature` `ml-dsa-87` row are declared `planned`
(slice 7 landed the `crest_signature` `ml-dsa-87` and `ed25519+ml-dsa-87` rows as `current`, and
left `peer_signature` `ml-dsa-87` planned because leaves and per-request signatures stay
ML-DSA-65). `crypto_profile_hybrid_ok`
answers true only when every `components` half of a hybrid row is present and verified: the
classical half alone is a downgrade, never the envelope. Slice 6 (a code-based KEM) adds the
remaining KEM family row; slice 7's choice is ML-DSA-87 (see the Crest and CA notes below);
nothing in the wrap or verify paths names an algorithm of its own.

Tests: `t/2376-crypto-profile-registry.t` pins the registry shape (unique ids, a dated
retirement, a replacement row for every current, fallback or legacy row, hybrid rows with two
distinct components), id ↔ implementation (alg 1 ↔ X25519 and alg 2 ↔ P-256 round-trips; the
Ed25519 SPKI prefix and length against a real key), version negotiation from the blob's alg
byte and the key's SPKI, downgrade refusal (a legacy or retired row never writes; unwrap and
verify refuse a retired row) and the hybrid both-halves rule. `t/2378-crypto-wrap-alg3.t`
round-trips alg 3 (blob layout, 44-byte ephemeral X25519 SPKI + 1088-byte ML-KEM-768
ciphertext, raw/DER halves), pins the fallback to alg 1 for an X25519-only recipient and the
round-trips of 1 and 2 beside it, refuses a wrong or missing half and a tampered ciphertext,
and shows retiring 1 and 2 is a registry edit. `t/2380-crypto-peer-hybrid.t` pins the peer
hybrid: registry rows and signature sizes, first-contact pinning of `pubkey_kind` and
`pubkey_ml_dsa`, both-halves verification, refusal of a single-signature or wrong-half or
wrong-length request by a pinned hybrid peer, no downgrade, pure Ed25519 (recorded or inferred
kind) and pure ML-DSA-65 acceptance, and a `peer_sign_request` round trip.

---

## Durability tiers and alternate families

"Standing the test of time" is two failure modes: the **math breaks** (Shor retired RSA, DH and
ECDSA; SIKE and Rainbow fell in 2022) or **policy retires** the algorithm (P-256 and Ed25519 today;
ML-KEM and ML-DSA one day). Policy retirement is the common one, so rank candidates by the age and
breadth of the assumption they rest on, not by how new they are.

| Tier | Family | Examples | Why it ages well | Catch |
|---|---|---|---|---|
| Most durable | Symmetric and hashes | AES-256-GCM, SHA-384/SHA-512, BLAKE2/3, HMAC, Argon2id | No hard-problem assumption; quantum only halves the margin (Grover), so a 256-bit key keeps about 128-bit quantum security | Key management, not the primitive, is where these fail |
| Very durable assumption | Hash-based signatures | SLH-DSA (FIPS 205), LMS/XMSS (SP 800-208; CNSA 2.0 for firmware and boot) | Security reduces to hash collision/preimage resistance, the best-understood assumption in cryptography, unbroken in 40+ years | Large signatures, slow; LMS/XMSS are stateful — right for firmware and root signing, wrong for every TLS handshake |
| Very durable assumption | Code-based KEMs | Classic McEliece (1978; the oldest unbroken public-key scheme), HQC (NIST-selected 2025 as an explicit non-lattice hedge) | Decades of attack without a break; no lattice-style algebraic structure | Large keys (McEliece roughly 200 KB to 1 MB); HQC is newer and larger than ML-KEM |
| Good today, single-family risk | Lattice | ML-KEM-768/1024, ML-DSA-65/87, FN-DSA (Falcon) | Best-studied PQC family, NIST-standardised (FIPS 203/204), fast and small | ML-KEM, ML-DSA and FN-DSA all rest on Module-LWE/SIS; one advance hits the family — the reason NIST also selected HQC |
| Interim only | NIST prime curves | P-384, P-521 | Not yet on the accelerated list; simple and well-analysed | Same math family as P-256 — the statement draws a policy line, not a mathematical one. Ed448/X448 are prime-field too and are not P-384/P-521, so they are no refuge |
| Out | Isogeny, multivariate, pairing | SIKE, Rainbow | — | Broken or named for migration |

Two consequences for the profile:

- **The Shamir split is already information-theoretic.** `shamir_split` / `shamir_combine` in GF(256)
  have no algorithm assumption at all; only the wrap of each share (X25519/P-256 today, alg 3
  afterwards) has an expiry date.
- **Mixing assumption families is the durability mechanism**, not picking one better algorithm. Seed
  the registry with at least one symmetric/hash, one lattice, one code-based and one hash-based row
  so no single mathematical advance holds everything up.

Rules that follow for this profile:

- Prefer the top CNSA level (**ML-DSA-87**, **ML-KEM-1024**) for long-lived roots and records that are
  kept for years and sign rarely; keep level 3 (ML-DSA-65, ML-KEM-768) for per-request traffic where
  latency matters.
- **SHA-384** rather than SHA-256 wherever the house derives a key or fingerprints a key; **AES-256**,
  never AES-128, for long-lived data.
- No classical-only refuge: Ed448/X448/Curve448 are prime-field and on nobody's "stays" list.

---

## Versioning seams to extend (the envelope pattern)

The pattern already exists in the house-key wrap blob; the other three surfaces copy it.

1. **House-key wrap blob.** `JHKY1` magic + 1-byte alg + 2-byte sender-pubkey length + sender public
   key + IV + tag + ciphertext (`lib/JawnOS/Domain/Tunnel.pm:736-806`), selected by the registry
   rows `perl/subroutines.pl:812` (`use => 'house_key_wrap'`: id 3 `x25519+mlkem768` current,
   ids 1 `x25519` / `Crypt::PK::X25519` and 2 `ecdh-p256` / `Crypt::PK::ECC` fallbacks; documented
   in `docs/house-key-phase2.md:82`). Alg 3 keeps the same head and appends a 2-byte ciphertext
   length + the 1088-byte ML-KEM-768 ciphertext after the ephemeral X25519 key, and derives under
   its own context (`jawnos/house-key/v1/x25519+mlkem768`) over both shared secrets, the
   ephemeral and recipient X25519 keys and the KEM ciphertext (GCM AAD = that context). Alg 4
   (ML-KEM-768) needs **no magic change** either — the alg byte already selects the unwrap path.
   **Landed S6 (2027-01-01, job `00001216`):** alg 5 (`x25519+mceliece6960119`, family
   code-based, registry row 5 `current`, `pub_len` 1047319, `ct_len` 194, `secret_len` 13948)
   keeps the same head and 2-byte ciphertext-length field, appends the 194-byte Classic McEliece
   6960119 ciphertext after the ephemeral X25519 key, and derives under its own context
   (`jawnos/house-key/v1/x25519+mceliece6960119`) with the same SHA-256 mix; `house_key_unwrap`
   bounds the KEM ciphertext length to the row's `ct_len` (194 for alg 5, 1088 for alg 3) before
   any decapsulation. A recipient hash `{ x25519 => …, mceliece6960119 => <1047319-byte public
   key> }` resolves to alg 5; a recipient that also holds `mlkem768` still gets alg 3 because row
   3 comes first in the registry. No OpenSSL provider or CryptX binding exists for Classic
   McEliece on this box: the code-based family runs the `mceliece` CLI (Debian package
   `mceliece` 0~20241009-2 / `libmceliece1`, file descriptors only, no shell —
   `mceliece6960119f-keypair 5>pub 9>sec`, `mceliece6960119-enc 4<pub >ct 7>ss`,
   `mceliece6960119-dec 8<sec 7>ss <ct`); HQC has no Debian package on this box.
   `house_key_unwrap` keeps accepting 1 and 2 until every stored wrap and share is re-wrapped.
2. **Peer signature.** The signed request now carries `X-Peer-Key-Kind` (`ed25519`,
   `ed25519+ml-dsa-65`, `ml-dsa-65`) and, for the hybrid, `X-Peer-Key-MLDSA` with the second
   public key; `X-Peer-Signature` is the raw component signatures one after the other in the
   row's `components` order, each split by its row's `sig_len` (64 + 3309 for the hybrid), so
   `peer_verify_signature` accepts Ed25519 / ML-DSA-65 through `openssl pkeyutl -verify -rawin`
   (RSA in-process for a legacy pinned key) and `peer_verify_hybrid` requires both halves.
   `remote_machines.pubkey_kind` and `remote_machines.pubkey_ml_dsa` carry the pinned kind and
   the ML-DSA-65 half beside `pubkey`. **Upgrade on a verified hybrid offer (2027-01-01, job
   00001368).** A row pinned Ed25519-only (no `pubkey_kind`, no `pubkey_ml_dsa` — every peer
   row before this) signs as the hybrid as soon as the machine mints `~/.peer.mldsa.key`;
   refusing the kind change answered 403 to every peer, which took the signed rail (the
   in-app IDE claims/teams relay, house levels, peer login) down. `peer_verify` now accepts
   `ed25519+ml-dsa-65` from an `ed25519`-pinned row when the Ed25519 half verifies against
   the pinned key and the ML-DSA-65 half verifies against the `X-Peer-Key-MLDSA` key the
   same request offers (a valid ML-DSA-65 SPKI, checked before openssl), then pins
   `pubkey_kind` and `pubkey_ml_dsa` on the row and keeps the pinned Ed25519 key as
   `pubkey`. A hybrid-pinned row still refuses Ed25519-only (no downgrade), a mismatched
   Ed25519 half refuses, and a wrong ML-DSA-65 half refuses. **Upgrade guard and mirror
   persistence (2027-01-02, job 00001379).** An upgrade never replaces a pinned ML-DSA-65 half:
   a row that already carries `pubkey_ml_dsa` (a half-written kind from an old sync) is
   upgraded only when that half is empty or equals the offered key, otherwise the request must
   verify as the hybrid kind against the pinned half. A hub-published mirror entry is not a
   local `remote_machines` row, so its upgrade (or first-contact pin) writes the entry inside
   the hub row's `mirrors` blob instead of matching 0 uuid rows
   (a pin-store closure inside `peer_verify`); `remote_machine_mirror_row` (`lib/JawnOS/Domain/Warehouse.pm`) now carries `pubkey_kind` and
   `pubkey_ml_dsa` so the hub's copy travels with the entry. Tests:
   `t/2380-crypto-peer-hybrid.t`. **Recurrence (2027-01-01, job
   00001401).** The owner's laptop Zed IDE lost the dev box again: both machines log `house
   levels: <peer> no answer` (the signed health GET dies at the HTTP level, so the peer
   rail is down both ways), the laptop logs `sesh_check peer login refused: <uuid> did not
   sign`, and both masters were watchdog-restarted (`the web port stopped answering for
   ~8s`, `status_before: frozen`). Diagnosis in progress. Findings so far (2027-01-01 22:35
   EST): the crypto trust rail is NOT the fault this time — the signed peer handshake
   answers both ways (`scripts/peer_pull.pl <peer> --status` returns counts from dev and
   from the laptop; TLS negotiates X25519MLKEM768; the house CA and the pinned hybrid
   keys match on both machines, remote_machines rows carry `ed25519+ml-dsa-65`). What
   actually broke the owner's in-app IDE on the laptop is the dev tree itself: the laptop
   relays the IDE panels to the coding host through `_claims_team_forward`
   (`lib/JawnOS/Controller/manager_intelligence.pm:574`), and its
   `GET /manager/intelligence/claims/person/messages` answered 400 after ~9s at 22:03:55
   and 22:04:09 (the relay timeout). The dev tree was watchdog-restarted every ~2-3
   minutes (wedge dumps `~/.president/wedge-*.txt` show several processes in D state on
   I/O and a load average near 25), and since the tree updated to v0.2.49 at 03:30 UTC
   its boot stops at `Can't exec "1": No such file or directory at ./perl/President.pl
   line 273` and the master reports `the tree did not come up in 90s (attempt 1)`. Root cause
   and fix (job 00001401): the **master liveness watchdog** in `perl/probe.pl` asked the
   tree for `/manager/health` with a **2s** timeout, three misses 3s apart, and under the
   dev box's build/test load (load average ~25, `claims_source`/`landing_queue`/
   `agent/host/agents` taking 3-14s on the 2-5 worker pools) it called an answering tree
   dead every 2-3 minutes — ~20 restarts between 23:45 and 03:35 UTC — and the restarts
   then starved the boot until the boot watch's **90s** grace killed it too, leaving the
   box down for minutes and the laptop's in-app IDE relay (`_claims_team_forward`) getting
   no answer (400 after ~9s at 22:03-22:04 EST). `perl/probe.pl` `watch_policy()` now gives
   a probe **5s** and `./jawn` `arm_boot_watch` gives a boot **180s** (`~21s` to call a
   wedged tree down, `~9.5 min` to give up on a boot); `docs/AGENTS-restart.md` carries the
   policy. The signed rail needs no change: the crypto-profile S4-S7 landings are not the
   cause and the hybrid peer keys pinned on both sides verify. Crest records carry `alg` (`ed25519` for an old or
   bare-Ed25519 key, `ed25519+ml-dsa-87` for a new `CK3:` hybrid key, `ed25519+ml-dsa-65` for an
   older `CK2:` hybrid key, `ml-dsa-87` / `ml-dsa-65` for a pure record): `crest_key_generate`
   mints the `CK3:` hybrid key blob (Ed25519 seed + ML-DSA-87 private + 2614-byte SPKI public),
   falling back to `CK2:` (ML-DSA-65) when openssl lacks ML-DSA-87; `crest_sign_record` sets
   `alg`/`pubkey_mldsa` and signs `sig` (Ed25519) and `sig_mldsa` (ML-DSA-87 4627 bytes for CK3,
   ML-DSA-65 3309 for CK2) over the same canonical JSON (which deletes both signature fields),
   and `crest_verify_record` takes the ML-DSA row from the hybrid row's `components` (or the
   pure row) and bounds `pubkey_mldsa` to the row's `spki_len`/`spki_prefix` and `sig_mldsa` to
   its `sig_len` before any temp-file write or openssl call; old Ed25519 records (no `alg`) and
   ML-DSA-65 records still verify in the window. **Slice 7 (2027-01-01, job `00001217`)** moved
   the long-lived record signature to ML-DSA-87 (CNSA 2.0) while leaf and per-request signatures
   stay ML-DSA-65: the registry's `crest_signature` `ed25519+ml-dsa-87` and `ml-dsa-87` rows are
   `current`; SLH-DSA (FIPS 205, supported by OpenSSL 3.5: `SLH-DSA-SHA2-256s` measured at
   82-byte SPKI and 29,792-byte signature) is the hash-based hedge but its signature size dwarfs
   a Crest record, and LMS/XMSS need a provider this OpenSSL build does not ship; the
   `peer_signature` `ml-dsa-87` row stays `planned` because per-request signatures stay
   ML-DSA-65. The record code is `lib/JawnOS/Domain/Crypt.pm`,
   `lib/JawnOS/Domain/Crest.pm` (`crest_code_build` / vouches) and
   `lib/JawnOS/Domain/Accounting.pm` (`crest_rows_all`, which re-seals the CK2 key blob
   unchanged; it re-seals CK2 and CK3 key blobs). **Still to do:** Crest vouches (`crest_vouch_sign` / `crest_vouch_verify`)
   remain Ed25519-only.
   **Verify cache, rate limit and rollout (2027-01-01, job `00001397`).** A checked record's
   outcome is cached for 60 s (256 entries, keyed by the canonical JSON plus both signatures;
   the registry read-permission check runs before the cache), so repeated crest cards and the
   Accounting loop do not fork openssl per record; the two public routes that call
   `crest_verify_record` (the crest lookup `GET /crest/:uuid/profile`, `crest_misc.pm`, and the
   store ticket form, `box_office_misc.pm`) are per-source rate limited at 30 crest checks per
   10 minutes (`crest_verify_rate_ok`, failing open without a store; the caller
   address rides in `subcontext` and `device` stays the constant `crest`; its predicate names every
   `idx1_cache` column so the check is an index seek, not a scan of the cache table); the
   manager/agent callers
   are authed. `crest_key_generate` warns and records its chosen tag (`CK3` ML-DSA-87, `CK2`
   ML-DSA-65 or bare `ed25519`) and the crest mint result carries `key_tag`, so a degraded box
   shows in key-mint output; the pure-record branch requires a non-hybrid `lattice` row mapped to
   `ml-dsa-<bits>`. **Minimum version before CK3/alg-87 is cut:** every house machine must run
   v0.2.34 or newer (a pre-S7 `crest_key_ok` accepts only `CK2:` and a pre-S7
   `crest_verify_record` has no `ed25519+ml-dsa-87` / `ml-dsa-87` row, so it refuses a CK3 key
   blob and an alg-87 record). Rollout order: upgrade every machine to >= v0.2.34, then rotate
   the CA root (`house_ca.pl init --force`, `peer --all --pq --force`, hand the bundle,
   `retire-previous`), then mint the new Crest key (`CK3`) and re-sign the record.
3. **CA leaf.** The leaf's SPKI names its algorithm already; a dual-trust window means the house CA
   can hold both a classical key (P-384) and an ML-DSA key and issue leaves under either while older
   clients update. `ca_fingerprint` (`scripts/house_ca.pl:138`, SHA-384) is printed once, so a CA
   rotation is an announced operational step, never a silent flip. **Landed S4 step 1 (2027-01-01):**
   the CA key (`scripts/house_ca.pl:198`) and every peer leaf key (`:327`) are ECDSA P-384
   (`secp384r1`, `:59`) under SHA-384 (`:60`, `:332`); the fresh-install placeholder
   (`lib/JawnOS/Platform/TLS.pm:68`) moved off RSA-2048 to ECDSA P-384 under SHA-384. `init --force`
   is the rotation: it keeps the outgoing CA cert at `server/house-ca-previous.pem` and writes the
   client trust bundle `server/house-ca-bundle.pem` holding the current and the previous CA
   (`scripts/house_ca.pl:148-158`, called at `:213`), and `retire-previous` (`:160-172`) drops the
   previous CA and rewrites the bundle to the current CA only once every leaf is re-issued. `verify`
   (`:448-453`) tries the current CA then the previous CA, so a leaf issued before the rotation
   still verifies during the dual-trust window, and `subs::peer_ca_file`
   (`lib/JawnOS/Domain/Remote.pm:733`) prefers the trust bundle, so every peer TLS verifier trusts
   both CAs while the window lasts. **Landed S4 step 2 (2027-01-01, job `00001347`):** `init` now
   also creates an ML-DSA-65 CA (`house-ca-mldsa.{key,pem}`, `scripts/house_ca.pl:235`) beside the
   P-384 CA (`:219`); `issue --pq` (`:370-376`, and `peer --pq` at `:457`) writes an ML-DSA-65 leaf
   (`peer-pq-fullchain.pem` / `peer-pq-privkey.pem`) signed by the ML-DSA-65 CA with no digest option
   (FIPS 204 signs the message itself), while a plain `issue` stays P-384 (`:379-386`). `verify`
   (`:504-533`) tries the P-384 CA, the ML-DSA-65 CA and the kept previous CA of either kind, so
   P-384 leaves, ML-DSA-65 leaves and pre-rotation leaves of either kind all verify during the
   dual-trust window. The trust bundle (`ca_bundle_write`, `:162-174`) holds both current CAs and
   both previous CAs during the window; `retire-previous` (`:176-188`) drops both previous CAs and
   rewrites the bundle to the two current CAs. The registry (`@crypto_profile` in
   `perl/subroutines.pl`) stays the wrap and peer-signature rows; the CA key kinds live in this
   profile table.
   **Landed S7 (2027-01-01, job `00001217`):** the house CA root is an ML-DSA-87 CA
   (`server/house-ca-root.{key,pem}`, self-signed `CN=JawnOS House Root CA ML-DSA-87`, `pathlen:1`,
   printed SHA-384 fingerprint) that signs the ML-DSA-65 CA (`house-ca-mldsa.{key,pem}`, now an
   intermediate `pathlen:0`, no digest - FIPS 204 signs the message); `issue --pq` / `peer --pq`
   writes the chain leaf -> ML-DSA-65 CA -> ML-DSA-87 root in `peer-pq-fullchain.pem`, while a
   plain `issue` stays P-384 under the unchanged P-384 CA. The trust bundle holds the root, the
   P-384 CA and the ML-DSA-65 CA (3 certificates; 6 during the rotation window with the three
   `*-previous.pem` CAs, 3 after `retire-previous`), and `verify` builds the chain against the
   root, the P-384 CA, the ML-DSA-65 CA or any previous CA using the untrusted chain from the
   fullchain plus the store's ML-DSA-65 CA files, with `-partial_chain` so an old self-signed
   ML-DSA-65 CA kept as previous still verifies. `init --force` also keeps the outgoing root at
   `house-ca-root-previous.pem`; `show` names the root and says the ML-DSA-65 CA is signed by it.
   Tests: `t/2384-crypto-s7-margin.t` (root key type, chain, bundle counts, rotation and retire),
   with t/187 and t/2382's bundle counts updated for the added root certificate.
4. **TLS listener.** Set an explicit group list with `X25519MLKEM768` first and P-384 next (keeping
   legacy groups available for older clients), at the listener options in `perl/President.pl`.
   **Landed (S5, 2027-01-01):** `JawnOS::Platform::TLS::listener_group_list` is
   `X25519MLKEM768:P-384:X25519:P-256`, and `apply_listener_groups` sets it on IO::Socket::SSL's
   server defaults (its `SSL_ecdh_curve` argument maps to OpenSSL's `SSL_CTX_set1_groups_list`,
   which orders TLS 1.3 groups too) in `perl/President.pl:536-545`, before the server processes
   fork, so the main, ws, peer, alarm and teletype listeners inherit it; outbound TLS clients are
   unaffected.

---

## Slices (migration order the statement implies)

| # | Slice | Done when |
|---|---|---|
| 1 | **Registry and agility tests** — landed 2027-01-01 | One registry (algorithm id → use, primitive, status, replacement) drives the wrap alg map and the peer key-kind map; tests pin id ↔ implementation, version negotiation, downgrade refusal, hybrid needs both halves |
| 2 | **House-key wrap alg 3** (X25519 + ML-KEM-768 hybrid) — landed 2027-01-01 | New wraps to a recipient holding both halves use alg 3; an X25519-only recipient falls back to alg 1; unwrap still accepts 1, 2 and 3; tests round-trip 1, 2 and 3; retiring 1 and 2 is a registry edit. Server-side share transport landed (job 00001329): `paired_devices.share_pubkey_kem` + the share key route + `house_key_share_wrap` write alg 3 when a device registers the ML-KEM-768 half. Client half landed (job 00001336): `public/js/universal/08_device_shares_shadow_mode.js` (`jawnosShareCrypto`) generates an ML-KEM-768 key beside the X25519 share key where WebCrypto has it, `public/js/manager/security/01_house_key.js` posts `share_pubkey_kem` (SPKI DER base64) and passes the ML-KEM key to unwrap, which opens alg 3 and keeps alg 1 legacy shares. Recovery asker half landed (job `00001394`): `device.js` `wireShareRecovery` posts `kem_pubkey`, `house_key_share_requests.asker_pubkey_kem` stores it (schema + migration), `asker_kem` rides the release row, `jawnosShareCrypto.wrap_alg3` seals alg 3 and `house_key_share_blob_check` validates alg 1/3 release blobs (alg 3 refused when the asker has no KEM key) |
| 3 | **Peer and Crest signatures: hybrid Ed25519 + ML-DSA-65** — landed 2027-01-01 | New peer keys are hybrid; verify accepts pure Ed25519 and hybrid per peer during the migration window and pure ML-DSA-65; pins record the kind and the ML-DSA-65 half (`remote_machines.pubkey_kind`, `pubkey_ml_dsa`). Crest records carry an `alg` tag and are signed hybrid (both halves required, old Ed25519 records still verify, pure ML-DSA-65 accepted); a new Crest key was the `CK2:` blob, now CK3/ML-DSA-87 (slice 7) |
| 4 | **House CA and leaf: P-256 → P-384, then ML-DSA-65** — step 1 landed 2027-01-01; step 2 landed 2027-01-01 (job `00001347`) | Step 1: CA and leaf issue P-384 under SHA-384 (`house_ca.pl:59-60`, `:198`, `:327`, `:332`), the placeholder cert (`TLS.pm:68`) moves off RSA-2048 to P-384, `init --force` rotates the CA and keeps the outgoing cert (`house-ca-previous.pem`) plus the trust bundle (`house-ca-bundle.pem`), `retire-previous` closes the window, `verify` dual-trusts a pre-rotation leaf, `ca_fingerprint` prints the announced SHA-384 fingerprint (rotation log below), and `subs::peer_ca_file` reads the bundle. Step 2: the house CA also holds an ML-DSA-65 signing key (`house-ca-mldsa.{key,pem}`, `:235`); `issue --pq` / `peer --pq` issue ML-DSA-65 leaves signed by the ML-DSA-65 CA (`peer-pq-*`, `:370-376`); `verify` accepts P-384 leaves, ML-DSA-65 leaves and pre-rotation leaves of either kind (`:504-533`); the trust bundle holds both current CAs and both previous CAs during the window (`:162-174`) |
| 3 | **Peer and Crest signatures: hybrid Ed25519 + ML-DSA-65** — landed 2027-01-01 | New peer keys are hybrid; verify accepts pure Ed25519 and hybrid per peer during the migration window and pure ML-DSA-65; pins record the kind and the ML-DSA-65 half (`remote_machines.pubkey_kind`, `pubkey_ml_dsa`). Crest records carry an `alg` tag and are signed hybrid (both halves required, old Ed25519 records still verify, pure ML-DSA-65 accepted); a new Crest key is the `CK2:` hybrid blob. Crest vouches remain Ed25519-only (note below) |
| 4 | **House CA and leaf: P-256 → P-384, then ML-DSA-65** — step 1 landed 2027-01-01; step 2 is job `00001347` | Step 1: CA and leaf issue P-384 under SHA-384 (`house_ca.pl:59-60`, `:198`, `:327`, `:332`), the placeholder cert (`TLS.pm:68`) moves off RSA-2048 to P-384, `init --force` rotates the CA and keeps the outgoing cert (`house-ca-previous.pem`) plus the trust bundle (`house-ca-bundle.pem`), `retire-previous` closes the window, `verify` dual-trusts a pre-rotation leaf, `ca_fingerprint` prints the announced SHA-384 fingerprint (rotation log below), and `subs::peer_ca_file` reads the bundle. Step 2 (job `00001347`): the CA also holds an ML-DSA-65 key and issues ML-DSA leaves in a dual-trust window |
| 5 | **TLS listener group list** — landed 2027-01-01 (S5) | Explicit groups with `X25519MLKEM768` first, verified on the live listener (`openssl s_client`) |
| 6 | **Second KEM family for the house-key wrap (HQC or Classic McEliece)** — landed 2027-01-01 (job `00001216`) | Chosen Classic McEliece 6960119 (Debian `mceliece` package / libmceliece 0~20241009-2; HQC has no package on this box and OpenSSL 3.5.10 has no provider or CryptX binding for either): registry row alg 5 `x25519+mceliece6960119` (family `code-based`, hybrid, `pub_len` 1047319 / `ct_len` 194 / `secret_len` 13948), `house_key_wrap`/`house_key_unwrap` round-trip the hybrid under its own context, a recipient holding X25519 + the McEliece public key gets alg 5 while a recipient that also holds ML-KEM-768 keeps alg 3, a bad-length key is ignored and the classical fallback still applies, and retiring alg 5 is a registry edit. Remaining: the browser/desktop device half (generate the Classic McEliece keypair, send the public key, unwrap alg 5), and the `mceliece` package on every machine that runs it |
| 7 | **Higher-margin root and record signing (ML-DSA-87 or SLH-DSA/XMSS)** — landed 2027-01-01 (job `00001217`) | Chosen ML-DSA-87 (CNSA 2.0): the house CA root is an ML-DSA-87 CA (`house-ca-root.{key,pem}`) signing the ML-DSA-65 CA, and a new Crest key is a `CK3:` Ed25519 + ML-DSA-87 blob whose record carries `alg` `ed25519+ml-dsa-87`; records signed by an old `CK2:` key (ML-DSA-65), old Ed25519 records and pure ML-DSA-87/ML-DSA-65 records still verify. Leaf and per-request signatures stay P-384/ML-DSA-65. SLH-DSA is the hash-based hedge but its 29,792-byte signature (82-byte SPKI) dwarfs a Crest record and LMS/XMSS need a provider this OpenSSL build lacks; the `peer_signature` `ml-dsa-87` row stays `planned` |
| 8 | **Track only: passkeys, phone key, SSH** | Nothing to build until platform authenticators / Android Keystore / OpenSSH ship PQC; accept-list already permits adding ML-DSA |

Slices 1–7 are the build path; slice 8 is a reminder to revisit, not work.

---

## Facts measured on the box (2027-01-01, v0.1.8502)

- `openssl version` → **OpenSSL 3.5.10 (1 Dec 2026)**; `openssl list -signature-algorithms` shows
  ML-DSA-44/65/87 and the full SLH-DSA family (SHA2 and SHAKE, 128/192/256, s/f);
  `openssl list -kem-algorithms` shows ML-KEM-512/768/1024 and the hybrids `X25519MLKEM768`,
  `X448MLKEM1024`, `SecP256r1MLKEM768`, `SecP384r1MLKEM1024`; `openssl list -tls-groups` includes
  `X25519MLKEM768`, `SecP256r1MLKEM768`, `MLKEM768`, `MLKEM1024`, `SecP384r1MLKEM1024`. **Not
  present in this OpenSSL build:** any HQC or Classic McEliece KEM, and any LMS/XMSS signature —
  slices 6 and 7 have to bring their own provider or binding.
- `Net::SSLeay 1.94` is linked against the same OpenSSL 3.5.10.
- `CryptX 0.085` has **no** `Crypt::PK::MLKEM*` / `MLDSA*` / `SLHDSA` / `PQC` module, so the first
  slices use the `openssl` CLI the code already shells out to (`openssl genpkey -algorithm ED25519`,
  `openssl pkeyutl -sign`, `openssl req` in `scripts/house_ca.pl`) until a Perl binding appears.
- S7 measured with the openssl 3.5.10 CLI: ML-DSA-87 SPKI 2614 bytes (prefix
  `30820a32300b060960864801650304031303820a2100`) and signature 4627 bytes; ML-DSA-65 as
  registered (1974 / 3309); SLH-DSA-SHA2-256s SPKI 82 bytes and signature 29,792 bytes;
  SLH-DSA-SHA2-256f 49,856 bytes. Chosen: ML-DSA-87 for the root and long-lived Crest record.
- S6 measured on the box (2027-01-01): `openssl list -kem-algorithms` has no HQC or Classic
  McEliece and no oqs/HQC provider is installed (only `legacy.so`); CryptX 0.085 has no
  McEliece/HQC module; Debian 13's apt has `libmceliece1` / `libmceliece-dev` / `mceliece`
  **0~20241009-2** (Classic McEliece microlibrary, no HQC package), installed on this box. The
  CLI speaks file descriptors only: `mceliece6960119f-keypair 5>pub 9>sec`,
  `mceliece6960119-enc 4<pub >ct 7>ss`, `mceliece6960119-dec 8<sec 7>ss <ct`; measured Classic
  McEliece 6960119 sizes: public key 1,047,319 bytes, secret key 13,948 bytes, ciphertext 194
  bytes, session key 32 bytes.
- `openssl list -tls-groups` prints the supported list; whether `X25519MLKEM768` is in the
  **default** negotiated order is confirmed by the read-only `openssl s_client` probe below.
- **Live listener probe (2027-01-01, dev listener, read-only `openssl s_client`):**
  `openssl s_client -connect 127.0.0.1:3000 -servername localhost` negotiated TLS 1.3 with
  `Negotiated TLS1.3 group: X25519MLKEM768` and `Cipher is TLS_AES_256_GCM_SHA384` — OpenSSL
  3.5.10's default already put `X25519MLKEM768` first. The S5 explicit list pins that order:
  `X25519MLKEM768:P-384:X25519:P-256`. On a `Mojo::Server::Daemon` listener built with the same
  `?cert=…&key=…` listener options and `JawnOS::Platform::TLS::apply_listener_groups()`, a
  default client negotiated `X25519MLKEM768`, a `-groups P-384` client and a `-groups X25519`
  client still connected, and a `-groups P-521` client was refused (handshake failure), so the
  explicit list is in force rather than OpenSSL's default.

## House CA rotation log (S4)

`perl scripts/house_ca.pl init --force` is the announced CA rotation: it prints
`created … (mldsa87 root)` with the ML-DSA-87 root's SHA-384 fingerprint, `created … (secp384r1)`
and `created … (mldsa65)` with each CA's SHA-384 fingerprint (`ca_fingerprint`,
`scripts/house_ca.pl:149`), keeps the outgoing ML-DSA-87 root, P-384 and ML-DSA-65 certificates at
`server/house-ca-root-previous.pem`, `server/house-ca-previous.pem` and
`server/house-ca-mldsa-previous.pem`, and writes the trust bundle `server/house-ca-bundle.pem`
(current ML-DSA-87 root, current P-384 CA, current ML-DSA-65 CA, then the previous CAs) that
`subs::peer_ca_file` (`lib/JawnOS/Domain/Remote.pm:733`) hands every peer TLS verifier during the
dual-trust window. `perl scripts/house_ca.pl show` prints every CA fingerprint (and says the
ML-DSA-65 CA is signed by the ML-DSA-87 root) and whether the previous CAs and the bundle are
present; `verify` trusts the ML-DSA-87 root, the P-384 CA, the ML-DSA-65 CA and the previous CAs of
every kind (`scripts/house_ca.pl:504-533`).

Rotation runbook (in order, so no peer loses trust):

1. `perl scripts/house_ca.pl init --force` on the house — prints the new SHA-384 fingerprints
   (ML-DSA-87 root, P-384 CA, ML-DSA-65 CA) and keeps `house-ca-root-previous.pem`,
   `house-ca-previous.pem` and `house-ca-mldsa-previous.pem`; record the printed fingerprints in
   the log below.
2. `perl scripts/house_ca.pl peer --all --force` for P-384 leaves and `peer --all --pq --force` for
   ML-DSA-65 leaves — re-issue every enrolled leaf under the rotated CAs (the previous CAs stay
   trusted, so old leaves keep verifying during the window).
3. Hand `server/house-ca-root.pem`, `server/house-ca.pem` and `server/house-ca-mldsa.pem` (and, where
   a machine keeps a bundle, `server/house-ca-bundle.pem`) to the other machines.
4. `perl scripts/house_ca.pl retire-previous` — remove the three `*-previous.pem` files (root,
   P-384, ML-DSA-65) and rewrite the trust bundle to the three current CAs, closing the dual-trust
   window once every leaf is re-issued.

| Date | CA key | SHA-384 fingerprint | Note |
|---|---|---|---|
| 2027-01-01 | ECDSA P-384 (`secp384r1`) + ML-DSA-65 | recorded from the `init --force` / `show` print when the rotation runs | S4 step 1 and step 2 landed; the live dev house CA at `server/house-ca.pem` is still the pre-rotation P-256 CA until the owner runs the announced rotation |
| 2027-01-01 | ML-DSA-87 root (`mldsa87`) over the ML-DSA-65 CA + P-384 CA | printed by `init` / `show` (`house-ca-root.pem`, SHA-384) | S7 landed (job `00001217`); a fresh install or the next `init --force` mints the root and prints its fingerprint for the announcement |

## Non-goals

- No custom cipher, hash, KDF or signature scheme; no house "standard" that no one else implements.
- AES-256-GCM / SHA-256 / SHA-384 / Argon2id untouched.
- No emergency patch: nothing here is a live vulnerability, and no part of the house uses DSA,
  deprecated DH groups or pairing-based cryptography.

## Next / Open

- Retirement dates live in the registry rows (`retire_after`); slice 2 edits `house_key_wrap`
  rows 1 and 2 to `legacy` when it makes alg 3 the writer.
- Probe the live listener for its negotiated TLS 1.3 group (read-only `openssl s_client`), and record
  the result here.
- Find every place the listener's TLS context is built (`perl/President.pl:306-307`, `:516-517`) and
  add the group list in one place.
- S4 step 2 landed (job `00001347`): the house CA also holds an ML-DSA-65 signing key and issues
  ML-DSA-65 leaves (`issue --pq`, `peer --pq`) while P-384 leaves still verify; the TLS listeners
  still present the P-384 leaf (`peer-fullchain.pem`) — serving an ML-DSA-65 leaf on a listener
  depends on OpenSSL's TLS 1.3 ML-DSA signature support and is not proven yet.
- S7 landed (job `00001217`): the house CA root is ML-DSA-87 and signs the ML-DSA-65 CA; a new
  Crest key is the `CK3:` ML-DSA-87 blob (`ed25519+ml-dsa-87` records). Not migrated: Crest
  vouches (still Ed25519-only), recovery-code sealing (AEAD only, no signature), and the
  `peer_signature` `ml-dsa-87` row stays `planned` (per-request signatures stay ML-DSA-65). An
  SLH-DSA record signature is the hash-based hedge once a 29,792-byte signature fits the record.
- S6 landed (job `00001216`): alg 5 `x25519+mceliece6960119` (Classic McEliece 6960119 through
  the libmceliece CLI) is a current `house_key_wrap` row, so a lattice warning has a code-based
  drop-in instead of a redesign. Remaining: the browser/desktop device half (generate and hold a
  Classic McEliece keypair, send its 1,047,319-byte public key, unwrap alg 5), and the `mceliece`
  package (libmceliece1 0~20241009) on every machine that runs alg 5; HQC stays a later row when
  Debian packages it (OpenSSL 3.5.10 still has no code-based provider).
- The CA key kinds (ECDSA P-384, ML-DSA-65) are recorded in the profile table above rather than as
  `@crypto_profile` rows (`perl/subroutines.pl`), whose `use` vocabulary is `house_key_wrap` and
  `peer_signature`; add CA rows there if a later slice needs programmatic key-kind lookup.
- Retirement dates live in the registry rows (`retire_after`); `house_key_wrap` rows 1 and 2 are
  `fallback` now that alg 3 is current — retiring them is the same edit (status → `legacy`, then
  `retired`).
- Device share keys: both halves landed. Server side (job 00001329: `paired_devices.share_pubkey_kem`,
  `POST /manager/security/shares/key` taking `share_pubkey_kem`, `house_key_share_recipient` /
  `house_key_share_wrap` writing alg 3, `house_key_shares.alg` from the registry). Client side (job
  `00001336`): `public/js/universal/08_device_shares_shadow_mode.js` (`jawnosShareCrypto`) mints an
  ML-KEM-768 key beside the X25519 share key where WebCrypto has ML-KEM-768 (`mlkemSupported` /
  `generateMlkem`), stores its private half non-extractable in IndexedDB, and unwraps alg 3 with
  both halves under the `jawnos/house-key/v1/x25519+mlkem768` context while legacy alg 1 shares
  still open; `public/js/manager/security/01_house_key.js` posts `share_pubkey_kem` (SPKI DER
  base64) and hands the ML-KEM key to unwrap. A platform without ML-KEM keeps the alg 1 fallback.
  The alg 3 parser in `08_device_shares_shadow_mode.js` requires the exact 44-byte X25519 SPKI and a
  1088-byte ML-KEM-768 ciphertext (refusing anything else before `importKey`), and refuses a
  tampered ciphertext or a wrong key.
  The recovery asker half landed (job `00001394`): `public/js/device.js` wireShareRecovery mints
  an ML-KEM-768 key beside its ephemeral X25519 key and posts `kem_pubkey`
  (`house_key_share_requests.asker_pubkey_kem`), `jawnosShareCrypto.wrap_alg3` seals the released
  share as alg 3, and `house_key_share_blob_check` validates the release blob before it is stored.
- Residual downgrade (documented, Freja II second opinion on the S2 client): a device that registered
  `share_pubkey_kem` still accepts an alg 1 wrap in `jawnosShareCrypto.unwrap`, because legacy alg 1
  shares must keep opening; a compromised house could therefore serve alg 1 and drop the hybrid. The
  house is the trust boundary for share wraps; an alg floor tied to the recorded share alg
  (`house_key_shares.alg`) is optional future hardening. Until job `00001394` lands, the recovery
  release path (`01_house_key.js`) now seals alg 3 when the asker advertised a KEM key (job
  `00001394`), and still falls back to alg 1 (X25519 only) when the asker or browser lacks
  ML-KEM-768.
- The statement is USG guidance; re-check NIST's transition page (`csrc.nist.gov/projects/crypto-transitions`)
  when slice 1 fixes the registry's status column.
