# tests-for: engine/crates/jawnjs/src/runtime.rs docs/compositor-backed-engine.md docs/engine-a-compatibility.md
# covers:    five A4 slices on jawnjs: Object.prototype methods, Object static
#            breadth, String match/search/substr, Array.from/Array.of and Date
#            with a configurable clock. The crate tests cover behavior; this pins
#            the entry points and docs, and runs cargo test -p jawnjs.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use Test::More;
use File::Slurp qw(read_file);

my $root = abs_path("$FindBin::Bin/..");
my $crate = "$root/engine/crates/jawnjs";
my $design = read_file("$root/docs/compositor-backed-engine.md");
my $acceptance = read_file("$root/docs/engine-a-compatibility.md");
my $runtime = read_file("$crate/src/runtime.rs");

# Slice 1: Object.prototype methods.
like($runtime, qr/fn object_has_own_property\b/, 'hasOwnProperty exists');
like($runtime, qr/fn object_proto_to_string\b/, 'Object.prototype.toString exists');
like($runtime, qr/fn has_own_property\b/, 'own-property lookup exists');
like($runtime, qr/object_prototype_methods_check_own_properties_and_tags/, 'with a unit test');
like($design, qr/A4\.6 jawnjs `Object\.prototype` methods landed 2026-12-24/,
	'the design note records Object.prototype methods');
like($acceptance, qr/A4\.6 jawnjs `Object\.prototype` methods landed 2026-12-24/,
	'and the acceptance plan records them');

# Slice 2: Object static breadth.
like($runtime, qr/fn object_values\b/, 'Object.values exists');
like($runtime, qr/fn object_entries\b/, 'Object.entries exists');
like($runtime, qr/fn object_from_entries\b/, 'Object.fromEntries exists');
like($runtime, qr/fn object_is\b/, 'Object.is exists');
like($runtime, qr/fn object_get_prototype_of\b/, 'Object.getPrototypeOf exists');
like($runtime, qr/fn object_set_prototype_of\b/, 'Object.setPrototypeOf exists');
like($runtime, qr/object_static_values_entries_from_entries_is_and_prototype/, 'with a unit test');
like($design, qr/A4\.6 jawnjs `Object` static breadth landed 2026-12-24/,
	'the design note records Object static breadth');
like($acceptance, qr/A4\.6 jawnjs `Object` static breadth landed 2026-12-24/,
	'and the acceptance plan records it');

# Slice 3: String match/search/substr.
like($runtime, qr/fn regex_arg\b/, 'a regex argument helper exists');
like($runtime, qr/fn string_match\b/, 'String.prototype.match exists');
like($runtime, qr/fn string_search\b/, 'String.prototype.search exists');
like($runtime, qr/"substr" =>/, 'String.prototype.substr exists');
like($runtime, qr/string_match_search_and_substr_work/, 'with a unit test');
like($design, qr/A4\.6 jawnjs String `match`\/`search`\/`substr` landed 2026-12-24/,
	'the design note records the String methods');
like($acceptance, qr/A4\.6 jawnjs String `match`\/`search`\/`substr` landed 2026-12-24/,
	'and the acceptance plan records them');

# Slice 4: Array.from / Array.of.
like($runtime, qr/fn array_from\b/, 'Array.from exists');
like($runtime, qr/fn array_of\b/, 'Array.of exists');
like($runtime, qr/array_from_and_array_of_build_arrays/, 'with a unit test');
like($design, qr/A4\.6 jawnjs `Array\.from`\/`Array\.of` landed 2026-12-24/,
	'the design note records Array.from/Array.of');
like($acceptance, qr/A4\.6 jawnjs `Array\.from`\/`Array\.of` landed 2026-12-24/,
	'and the acceptance plan records them');

# Slice 5: Date with configurable clock.
like($runtime, qr/Date\(i64\)/, 'a Date object kind exists');
like($runtime, qr/pub fn set_clock_ms\b/, 'the clock can be pinned');
like($runtime, qr/pub fn clock_now_ms\b/, 'and read back');
like($runtime, qr/fn date_constructor\b/, 'the Date constructor exists');
like($runtime, qr/fn iso_from_ms\b/, 'ISO formatting exists');
like($runtime, qr/fn date_utc\b/, 'Date.UTC exists');
like($runtime, qr/date_uses_the_configurable_clock_and_formats_iso/, 'with a unit test');
like($design, qr/A4\.6 jawnjs `Date` and configurable clock landed 2026-12-24/,
	'the design note records Date');
like($acceptance, qr/A4\.6 jawnjs `Date` and configurable clock landed 2026-12-24/,
	'and the acceptance plan records it');

# Cargo: the crate tests pass.
my $cargo = $ENV{CARGO} || '';
if (!length $cargo) {
	my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{PATH} || '');
	$cargo = $on_path ? 'cargo'
		: (-x "$ENV{HOME}/.cargo/bin/cargo" ? "$ENV{HOME}/.cargo/bin/cargo" : '');
}

SKIP: {
	skip 'no cargo toolchain on this machine', 3 unless length $cargo;
	local $ENV{PATH} = "$ENV{HOME}/.cargo/bin:$ENV{PATH}";
	my $manifest = "$root/engine/Cargo.toml";
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawnjs 2>&1`;
	is($? >> 8, 0, 'cargo test -p jawnjs passes') or diag($out);
	like($out, qr/date_uses_the_configurable_clock_and_formats_iso/, 'the Date test ran');
	like($out, qr/object_prototype_methods_check_own_properties_and_tags/,
		'the Object.prototype test ran');
}

done_testing();
