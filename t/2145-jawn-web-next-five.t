# tests-for: engine/crates/jawn-web-a11y/src/accessibility.rs engine/crates/jawn-web-leaf/src/indexeddb.rs engine/crates/jawn-web-net/src/webauthn.rs engine/crates/jawn-web-dom/src/layout.rs engine/crates/jawn-web-dom/src/css.rs engine/crates/jawn-web-dom/src/dom.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    five jawn-web slices: the A9 AT-SPI and Android accessibility
#            bridge, A5 IndexedDB secondary indexes and key ranges, A5 WebAuthn
#            attestation object decoding and ES256 packed self-attestation,
#            A3 nested positioned ancestors and inline relative offsets, and
#            A2/A3 CSS :has(), :focus-within, :focus-visible and
#            :placeholder-shown. Crate tests (run by t/2105) cover behavior;
#            this pins the modules, shim names, tests and docs.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $crate = "$root/engine/crates/jawn-web";
my $domdir = "$root/engine/crates/jawn-web-dom";
my $leaf = "$root/engine/crates/jawn-web-leaf";
my $netdir = "$root/engine/crates/jawn-web-net";
my $a11ydir = "$root/engine/crates/jawn-web-a11y";
my $design = read_file("$root/docs/compositor-backed-engine.md");
my $acceptance = read_file("$root/docs/engine-a-compatibility.md");

# Slice 1: A9 AT-SPI and Android accessibility bridge.
like(read_file("$a11ydir/src/accessibility.rs"), qr/pub fn atspi_role_name\b/,
	'the AT-SPI role name mapping is present');
like(read_file("$a11ydir/src/accessibility.rs"), qr/pub fn atspi_interfaces\b/,
	'with AT-SPI interface sets');
like(read_file("$a11ydir/src/accessibility.rs"), qr/pub fn android_class_name\b/,
	'and Android widget class names');
like(read_file("$a11ydir/src/accessibility.rs"), qr/pub fn atspi_snapshot_json\b/,
	'plus an AT-SPI snapshot');
like(read_file("$a11ydir/src/accessibility.rs"), qr/pub fn android_snapshot_json\b/,
	'and an Android node-info snapshot');
like(read_file("$a11ydir/src/accessibility.rs"),
	qr/fn atspi_snapshot_serializes_roles_states_and_children\b/,
	'covered by the snapshot test');
like($design, qr/AT-SPI and Android accessibility bridge landed 2026-12-24/,
	'the design note records the accessibility bridge');
like($acceptance, qr/AT-SPI and Android accessibility bridge landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 2: A5 IndexedDB secondary indexes and key ranges.
like(read_file("$leaf/src/indexeddb.rs"), qr/pub struct IndexSpec\b/,
	'the secondary index spec is modelled');
like(read_file("$leaf/src/indexeddb.rs"), qr/pub struct KeyRange\b/,
	'with index key ranges');
like(read_file("$leaf/src/indexeddb.rs"), qr/pub fn create_index\b/,
	'and index creation');
like(read_file("$leaf/src/indexeddb.rs"), qr/pub fn index_entries\b/,
	'and index queries');
like(read_file("$leaf/src/indexeddb.rs"), qr/IDBKeyRange/,
	'the shim installs IDBKeyRange');
like(read_file("$leaf/src/indexeddb.rs"), qr/fn indexeddb_secondary_indexes_query_and_enforce_uniqueness\b/,
	'covered by the index test');
like($design, qr/IndexedDB secondary indexes and key ranges landed 2026-12-24/,
	'the design note records the indexes');
like($acceptance, qr/IndexedDB secondary indexes and key ranges landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 3: A5 WebAuthn attestation and packed self-attestation.
like(read_file("$netdir/src/webauthn.rs"), qr/pub fn parse_attestation_object\b/,
	'attestation objects are parsed');
like(read_file("$netdir/src/webauthn.rs"), qr/pub fn parse_authenticator_data\b/,
	'with authenticator data parsing');
like(read_file("$netdir/src/webauthn.rs"), qr/pub struct AttestationObject\b/,
	'and an AttestationObject model');
like(read_file("$netdir/src/webauthn.rs"), qr/pub fn verify_packed_self\b/,
	'packed self-attestation verifies');
like(read_file("$netdir/src/webauthn.rs"), qr/fn verify_es256\b/,
	'with an ES256 verifier');
like(read_file("$netdir/src/webauthn.rs"),
	qr/fn es256_verifies_the_rfc6979_vector_and_rejects_tampering\b/,
	'validated against the RFC 6979 vector');
like($design, qr/WebAuthn attestation object and packed self-attestation landed/,
	'the design note records attestation');
like($acceptance, qr/WebAuthn attestation object and packed self-attestation landed/,
	'and the acceptance plan records it');

# Slice 4: A3 nested positioned ancestors and inline relative offsets.
like(read_file("$domdir/src/layout.rs"), qr/struct PositionedBlock\b/,
	'the nearest positioned ancestor is tracked');
like(read_file("$domdir/src/layout.rs"),
	qr/fn nested_positioned_ancestor_is_the_absolute_containing_block\b/,
	'covered by the nested ancestor test');
like(read_file("$domdir/src/layout.rs"),
	qr/fn inline_relative_offset_shifts_text_without_moving_the_line\b/,
	'and the inline relative offset test');
like($design, qr/nested positioned ancestors and inline relative offsets landed/,
	'the design note records positioning breadth');
like($acceptance, qr/nested positioned ancestors and inline relative offsets landed/,
	'and the acceptance plan records it');

# Slice 5: A2/A3 CSS :has(), :focus-within, :focus-visible, :placeholder-shown.
like(read_file("$domdir/src/css.rs"), qr/FocusWithin/,
	'focus-within is modelled');
like(read_file("$domdir/src/css.rs"), qr/FocusVisible/,
	'focus-visible is modelled');
like(read_file("$domdir/src/css.rs"), qr/PlaceholderShown/,
	'placeholder-shown is modelled');
like(read_file("$domdir/src/css.rs"), qr/PseudoClass::Has \{/,
	'has() is parsed');
like(read_file("$domdir/src/css.rs"), qr/fn has_descendant_matching\b/,
	'with descendant matching');
like(read_file("$domdir/src/dom.rs"), qr/fn is_focus_within\b/,
	'the live DOM answers focus-within');
like(read_file("$domdir/src/css.rs"),
	qr/fn parses_and_matches_has_focus_within_and_placeholder_shown\b/,
	'covered by the selector tests');
like($design, qr/CSS :has\(\), :focus-within, :focus-visible and :placeholder-shown/,
	'the design note records selector breadth');
like($acceptance, qr/CSS :has\(\), :focus-within, :focus-visible and :placeholder-shown/,
	'and the acceptance plan records it');

done_testing();
