# Cryptographic profile — algorithm registry, versions and migration

**Status:** design note, 2027-01-01 (tree at v0.1.8502). No code changes yet; the work is on the
job board as the roadmap item below. **Read with:** `docs/house-key-phase2.md`,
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
| House CA key and CA signature | ECDSA P-256 (`prime256v1`) | `scripts/house_ca.pl:148-155` | migrating-out (named) | P-384 (still accepted by the statement) | ML-DSA-65 / ML-DSA-87 (CNSA 2.0) |
| Peer TLS leaf key | ECDSA P-256 | `scripts/house_ca.pl:272-273` | migrating-out (named) | P-384 | ML-DSA-65/87, dual-trust window |
| Fresh-install placeholder cert | RSA-2048 | `lib/JawnOS/Platform/TLS.pm:64` | interim only | P-384 | ML-DSA-65 |
| HTTPS listener key exchange | whatever OpenSSL 3.5.10 offers by default — no explicit group list in the repo; listener TLS is set by the Mojo listen URL `?cert=…&key=…` in `perl/President.pl:306-307`, `:516-517` | migrating-out (X25519 and P-256 are both classical ECDHE) | explicit group list, `X25519MLKEM768` first | `MLKEM768` + P-384 |
| Peer request signing | Ed25519 (`~/.peer.key`) | `lib/JawnOS/Domain/Crypt.pm:944-961`; verify `:1030-1095`; `lib/JawnOS/Domain/People.pm:195-211` | migrating-out (named) | hybrid Ed25519 + ML-DSA-65 | ML-DSA-65 / ML-DSA-87 |
| Crest record signing | Ed25519 | `lib/JawnOS/Domain/Crypt.pm:1341-1381`; `lib/JawnOS/Domain/Crypto.pm:614-661` | migrating-out (named) | hybrid Ed25519 + ML-DSA-65 | ML-DSA-65 / ML-DSA-87 |
| House-key wrap, Shamir share wrap | ephemeral X25519 (alg 1) or P-256 (alg 2) ECDH + SHA-256 derivation + AES-256-GCM | `lib/JawnOS/Domain/Tunnel.pm:605-679`; magic and alg map `perl/subroutines.pl:787-789` | migrating-out (named) | alg 3 = X25519 + ML-KEM-768 hybrid write, keep reading 1 and 2 | alg 4 = ML-KEM-768 (ML-KEM-1024 for CNSA) |
| Browser login / desktop app key | Ed25519 (WebCrypto / desktop keyring); phone bio key EC P-256 | `lib/JawnOS/Controller/manager_device.pm:308-309`; `docs/app-only-access.md:38-47` | migrating-out | hybrid when the platform exposes ML-DSA | platform-driven |
| Passkey / WebAuthn credential | EC2 P-256 or OKP Ed25519 | `perl/webauthn.pl:229-266`, `:407` | accepted, platform-controlled | keep accepting; add ML-DSA when authenticators ship it | platform-driven |
| Phone biometric unlock key | EC P-256 in Android Keystore, `SHA256withECDSA` | `android/app/src/main/java/com/jawnos/app/JawnBiometricKey.java:110`, `:243` | accepted, platform-controlled; lowest priority (local factor, not long-term data) | — | Android Keystore's own PQC support |
| Peer SSH | OpenSSH ed25519 keys; hybrid `mlkem768x25519-sha256` KEX in current OpenSSH | `scripts/remote_machine.pl:352` | external | follow OpenSSH | follow OpenSSH |

**Not present anywhere in the tree:** DSA, deprecated DH groups, pairing-based cryptography, and any
PQC primitive today (no `ML-KEM`, `ML-DSA` or `SLH-DSA` mention outside vendor JavaScript).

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
   key + IV + tag + ciphertext (`lib/JawnOS/Domain/Tunnel.pm:640`), alg map in
   `perl/subroutines.pl:789` (`Crypt::PK::X25519` → 1, `Crypt::PK::ECC` → 2; documented in
   `docs/house-key-phase2.md:82`). New ids 3 (X25519 + ML-KEM-768 hybrid) and 4 (ML-KEM-768) need
   **no magic change** — the alg byte already selects the unwrap path. `house_key_unwrap` keeps
   accepting 1 and 2 until every stored wrap and share has been re-wrapped.
2. **Peer signature.** Today the signature is an opaque Ed25519 signature over
   `peer_sign_message` (`lib/JawnOS/Domain/Crypt.pm:969-972`) verified with
   `openssl pkeyutl -verify -rawin` (`lib/JawnOS/Domain/People.pm:195-211`). Add an algorithm tag
   to the signed request (and to the pin) so verify accepts Ed25519, hybrid Ed25519 + ML-DSA-65, and
   ML-DSA-65. `remote_machines.pubkey` already stores a PEM SPKI, which names its algorithm; add a
   key-kind column beside it so the migration kind is explicit and dated.
3. **CA leaf.** The leaf's SPKI names its algorithm already; a dual-trust window means the house CA
   can hold both a classical key (P-384) and an ML-DSA key and issue leaves under either while older
   clients update. `ca_fingerprint` (`scripts/house_ca.pl:162`) is printed once, so a CA rotation is
   an announced operational step, never a silent flip.
4. **TLS listener.** Set an explicit group list with `X25519MLKEM768` first and P-384 next (keeping
   legacy groups available for older clients), at the listener options in `perl/President.pl`.

---

## Slices (migration order the statement implies)

| # | Slice | Done when |
|---|---|---|
| 1 | **Registry and agility tests** | One registry (algorithm id → use, primitive, status, replacement) drives the wrap alg map and the peer key-kind map; tests pin id ↔ implementation, version negotiation, downgrade refusal, hybrid needs both halves |
| 2 | **House-key wrap alg 3** (X25519 + ML-KEM-768 hybrid) | New wraps and re-wrapped shares use alg 3; unwrap still accepts 1 and 2; test round-trips 1, 2 and 3; retiring 1 and 2 is a registry edit |
| 3 | **Peer and Crest signatures: hybrid Ed25519 + ML-DSA-65** | New peer keys are hybrid; verify accepts pure Ed25519 and hybrid per peer during the migration window; Crest records carry an algorithm tag |
| 4 | **House CA and leaf: P-256 → P-384, then ML-DSA-65** | CA and leaf issue P-384 first (cheap, still accepted); then a dual-trust window with ML-DSA leaves and a printed new fingerprint; placeholder cert (`TLS.pm:64`) moves off RSA-2048 to P-384 |
| 5 | **TLS listener group list** | Explicit groups with `X25519MLKEM768` first, verified on the live listener (`openssl s_client`) |
| 6 | **Second KEM family for the house-key wrap (HQC or Classic McEliece)** | A code-based KEM (HQC or Classic McEliece) hybridised with X25519/ML-KEM as a new alg id in the `JHKY1` blob, round-tripped by a test, so a lattice warning has a drop-in replacement instead of a redesign |
| 7 | **Higher-margin root and record signing (ML-DSA-87 or SLH-DSA/XMSS)** | After S4: the house CA root and long-lived record signatures (Crest, recovery records) move to ML-DSA-87 or a hash-based root, while leaf and per-request signatures stay on ML-DSA-65 |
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
- `openssl list -tls-groups` prints the supported list; whether `X25519MLKEM768` is in the
  **default** negotiated order must be confirmed with a read-only `openssl s_client` probe before the
  doc or any test claims the hybrid group is already negotiated.

## Non-goals

- No custom cipher, hash, KDF or signature scheme; no house "standard" that no one else implements.
- AES-256-GCM / SHA-256 / SHA-384 / Argon2id untouched.
- No emergency patch: nothing here is a live vulnerability, and no part of the house uses DSA,
  deprecated DH groups or pairing-based cryptography.

## Next / Open

- Probe the live listener for its negotiated TLS 1.3 group (read-only `openssl s_client`), and record
  the result here.
- Find every place the listener's TLS context is built (`perl/President.pl:306-307`, `:516-517`) and
  add the group list in one place.
- Write the retirement dates into the registry table when slice 1 lands, instead of leaving them in
  prose.
- The statement is USG guidance; re-check NIST's transition page (`csrc.nist.gov/projects/crypto-transitions`)
  when slice 1 fixes the registry's status column.
