# tests-for: engine/crates/jawnql-jawncode engine/crates/jawnql-jawncode/src/lib.rs lib/JawnOS/Domain/CapabilityLang.pm t/fixtures/jawnql-jawncode-golden.jawncode t/fixtures/jawnql-jawncode-golden.canonical t/fixtures/jawnql-jawncode-index.jawncode t/fixtures/jawnql-jawncode-index.jsonl
# covers:    jawnql slice 13 (job 723) part 1: the s-expression reader
#            (; comments, strings, :keywords, $vars, quasiquote), the
#            defmacro expander (collected-first, duplicate refusal,
#            composition, depth cap; exercised against the real
#            perl/gb/macros.jawncode), define-capability compilation to
#            the canonical IR, and the closed VM (allow-list gate,
#            seq/when/optional/fallback/retry steps, fact conditions),
#            plus the crate's unit tests.
#            Golden parity (part 2): t/fixtures/jawnql-jawncode-golden
#            .jawncode is compiled by BOTH CapabilityLang.pm (rendered
#            to the canonical spelling below) and the Rust crate
#            (golden_fixture_matches_shared_canonical); both must equal
#            jawnql-jawncode-golden.canonical line for line. The Perl
#            caller supplies action_kind/tool_kind exactly as
#            capability_lang_golden_compile does; the Rust compiler
#            records the declared effect, so the fixture declares one
#            on every capability.
#            Registry rows (part 3): CapabilityIndexRow encodes a compiled
#            capability as the jawncode_index JDoc shape (name, words, desc,
#            app, grp, surfaces, source hash, compiled IR, examples);
#            t/fixtures/jawnql-jawncode-index.{jawncode,jsonl} pins the
#            encoder in Rust. Storage/search wiring waits on the slice
#            5/6 service and FTS crates.

use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;

my $root = abs_path("$FindBin::Bin/..");
my $manifest = "$root/engine/Cargo.toml";
my $crate = "$root/engine/crates/jawnql-jawncode";

sub slurp {
	my ($path) = @_;
	open my $fh, '<', $path or die "read $path: $!\n";
	local $/;
	my $text = <$fh>;
	close $fh;
	return defined $text ? $text : '';
}

my $lib = slurp("$crate/src/lib.rs");
my $cargo_toml = slurp("$crate/Cargo.toml");
like($cargo_toml, qr/^name = "jawnql-jawncode"$/m, 'the crate manifest names jawnql-jawncode');
like($lib, qr/pub enum Sexpr \{/, 'reader node enum is public');
like($lib, qr/pub fn parse_program\(/, 'program reader is public');
like($lib, qr/pub fn collect_macros\(/, 'macro collection is public');
like($lib, qr/pub fn expand_macros\(/, 'macro expansion is public');
like($lib, qr/JC_DUPLICATE_MACRO/, 'duplicate-macro stable code is carried');
like($lib, qr/JC_EXPANSION_DEPTH/, 'expansion-depth stable code is carried');
like($lib, qr/JC_NOT_ALLOWED/, 'allow-list refusal stable code is carried');
like($lib, qr/JC_MISSING_SLOT/, 'missing-slot stable code is carried');
like($lib, qr/pub struct CapabilityDef/, 'compiled capability is public');
like($lib, qr/pub fn compile_program\(/, 'program compilation is public');
like($lib, qr/pub fn to_canonical\(/, 'canonical IR spelling is public');
like($lib, qr/perl\/gb\/macros\.jawncode/, 'the real house macros file is exercised');
like($lib, qr/pub trait CapabilityHost/, 'host boundary is public');
like($lib, qr/pub struct AllowList/, 'closed allow-list is public');
like($lib, qr/pub enum Step \{/, 'step vocabulary is public');
like($lib, qr/pub fn eval_condition\(/, 'fact-condition evaluator is public');
like($lib, qr/Does::None/, 'atomic (no-does) capability form is carried');
like($lib, qr/fn compile_verify\(/, 'verify spec compiler is present');
like($lib, qr/golden_fixture_matches_shared_canonical/, 'the shared golden fixture is exercised in Rust');
like($lib, qr/jawnql-jawncode-golden\.jawncode/, 'the Rust test reads the shared fixture source');
like($lib, qr/pub struct CapabilityIndexRow/, 'the registry row type is public');
like($lib, qr/pub const INDEX_COLLECTION/, 'the registry collection name is public');
like($lib, qr/pub fn from_definition\(/, 'the registry row encoder is public');
like($lib, qr/pub fn to_jdoc\(/, 'the JDoc encoder is public');
like($lib, qr/pub fn to_json_line\(/, 'the JSONL encoder is public');
like($lib, qr/index_fixture_matches_shared_jsonl/, 'the index fixture is exercised in Rust');
like($cargo_toml, qr/^sha2 = /m, 'the crate depends on sha2 for source hashes');

my $cargo = $ENV{'CARGO'} || '';
if (!length $cargo) {
	my $on_path = grep { -x "$_/cargo" } split /:/, ($ENV{'PATH'} || '');
	$cargo = $on_path ? 'cargo'
		: (-x "$ENV{'HOME'}/.cargo/bin/cargo" ? "$ENV{'HOME'}/.cargo/bin/cargo" : '');
}
SKIP: {
	skip 'no cargo toolchain on this machine', 2 unless length $cargo;
	my $out = `'$cargo' test --offline --manifest-path '$manifest' -p jawnql-jawncode 2>&1`;
	is($? >> 8, 0, 'cargo test --offline -p jawnql-jawncode passes') or diag($out);
	like($out, qr/test result: ok\. \d+ passed/, 'the jawncode crate unit tests passed');
}

# --- Golden parity: Perl IR rendered in the Rust canonical spelling ---
# The renderer mirrors CapabilityDef::to_canonical clause for clause.
# Perl IR stores slots/does params/verify variants/read_params as
# name-keyed maps, so those render sorted (the emitters sort them too,
# and the fixture source keeps them sorted for the Rust side).
sub golden_quote {
	my ($s) = @_;
	$s //= '';
	$s =~ s/\\/\\\\/g;
	$s =~ s/"/\\"/g;
	$s =~ s/\n/\\n/g;
	return '"' . $s . '"';
}

sub golden_value {
	my ($v) = @_;
	return '$' . $v->{slot} if ref $v eq 'HASH' && defined $v->{slot};
	return '0' unless defined $v && !ref $v;
	return "$v" if "$v" =~ /^-?\d+(?:\.\d+)?$/;
	return golden_quote("$v");
}

my @GOLD_VERIFY_KEYS = qw(do app field target equals not_equals contains exists needs skip_if miss);
sub golden_verify_spec {
	my ($spec) = @_;
	my $text = '';
	foreach my $key (@GOLD_VERIFY_KEYS) {
		next unless ref $spec eq 'HASH' && exists $spec->{$key};
		$text .= " ($key " . golden_value($spec->{$key}) . ')';
	}
	my $rp = ref $spec eq 'HASH' && ref $spec->{read_params} eq 'HASH' ? $spec->{read_params} : {};
	foreach my $name (sort keys %$rp) {
		$text .= " (read_param $name " . golden_quote("$rp->{$name}") . ')';
	}
	return $text;
}

sub golden_canonical {
	my ($ir) = @_;
	my $out = "(define-capability ($ir->{name})";
	my $words = ref $ir->{words} eq 'ARRAY' ? $ir->{words} : [];
	$out .= ' (words' . join('', map { ' ' . golden_quote($_) } @$words) . ')' if @$words;
	$out .= ' (desc ' . golden_quote($ir->{desc}) . ')' if length($ir->{desc} // '');
	$out .= " (effect :$ir->{effect})" if length($ir->{effect} // '');
	$out .= " (group :$ir->{group})" if length($ir->{group} // '');
	$out .= ' (route ' . golden_quote($ir->{route}) . ')' if length($ir->{route} // '');
	$out .= ' (method ' . golden_quote($ir->{method}) . ')' if length($ir->{method} // '');
	$out .= ' (function ' . golden_quote($ir->{function}) . ')' if length($ir->{function} // '');
	$out .= ' (source ' . golden_quote($ir->{source}) . ')'
		if length($ir->{source} // '') && $ir->{source} ne 'jawncode';
	my $surfaces = ref $ir->{surfaces} eq 'ARRAY' ? $ir->{surfaces} : [];
	$out .= ' (surfaces' . join('', map { " :$_" } @$surfaces) . ')' if @$surfaces;
	my $applies = ref $ir->{applies} eq 'ARRAY' ? $ir->{applies} : [];
	$out .= ' (applies' . join('', map { " :$_" } @$applies) . ')' if @$applies;
	$out .= ' (returns ' . golden_quote($ir->{returns}) . ')' if length($ir->{returns} // '');
	my $answers = ref $ir->{answers} eq 'ARRAY' ? $ir->{answers} : [];
	$out .= ' (answers' . join('', map { ' ' . golden_quote($_) } @$answers) . ')' if @$answers;
	$out .= " (cost :$ir->{cost})" if length($ir->{cost} // '');
	$out .= " (scope :$ir->{scope})" if length($ir->{scope} // '');
	$out .= " (permission :$ir->{permission})" if length($ir->{permission} // '');
	$out .= ' (confirm ' . golden_quote($ir->{confirm}) . ')' if length($ir->{confirm} // '');
	if (length($ir->{speech} // '')) {
		$out .= $ir->{speech} =~ /^[a-z0-9_]+$/
			? " (speech $ir->{speech})"
			: ' (speech ' . golden_quote($ir->{speech}) . ')';
	}
	my $slots = ref $ir->{slots} eq 'HASH' ? $ir->{slots} : {};
	if (keys %$slots) {
		$out .= ' (slots';
		foreach my $sname (sort keys %$slots) {
			my $slot = $slots->{$sname};
			$out .= " ($sname " . ($slot->{type} // 'string');
			$out .= ' ' . golden_quote($slot->{desc}) if length($slot->{desc} // '');
			if ($slot->{required}) {
				$out .= ' required';
				$out .= ' ' . golden_quote($slot->{required_desc})
					if length($slot->{required_desc} // '');
			}
			$out .= ')';
		}
		$out .= ')';
	}
	my $verify = $ir->{verify};
	if (ref $verify eq 'HASH' && defined $verify->{by}) {
		my $variants = ref $verify->{variants} eq 'HASH' ? $verify->{variants} : {};
		$out .= ' (verify (by ' . golden_quote($verify->{by}) . ')';
		foreach my $key (sort keys %$variants) {
			$out .= ' (variant ' . golden_quote($key) . golden_verify_spec($variants->{$key}) . ')';
		}
		$out .= ')';
	}
	elsif (ref $verify eq 'HASH') {
		$out .= ' (verify' . golden_verify_spec($verify) . ')';
	}
	my $body = ref $ir->{body} eq 'ARRAY' ? $ir->{body} : [];
	if (@$body == 1 && ref $body->[0] eq 'HASH') {
		my $prim = $body->[0];
		my $params = ref $prim->{params} eq 'HASH' ? $prim->{params} : {};
		my $arg_text = join('', map { " ($_ " . golden_value($params->{$_}) . ')' } sort keys %$params);
		if (($prim->{prim} // '') eq 'app') {
			$out .= ' (does (app ' . golden_quote($prim->{app}) . ' ' . golden_quote($prim->{do}) . $arg_text . '))';
		}
		elsif (($prim->{prim} // '') eq 'tool') {
			$out .= ' (does (tool ' . golden_quote($prim->{tool}) . $arg_text . '))';
		}
		else {
			$out .= ' (does (' . ($prim->{prim} // '?') . '))';
		}
	}
	elsif (@$body > 1) {
		$out .= ' (does (multi))';
	}
	my $examples = ref $ir->{examples} eq 'ARRAY' ? $ir->{examples} : [];
	foreach my $ex (@$examples) {
		my $args = ref $ex->{args} eq 'HASH' ? $ex->{args} : {};
		$out .= ' (example ' . golden_quote($ex->{text}) .
			join('', map { " ($_ " . golden_value($args->{$_}) . ')' } sort keys %$args) . ')';
	}
	$out .= ')';
	return $out;
}

my $golden_source = slurp("$root/t/fixtures/jawnql-jawncode-golden.jawncode");
my @golden_lines = grep { length $_ }
	map { my $l = $_; $l =~ s/\r?\n\z//; $l } slurp("$root/t/fixtures/jawnql-jawncode-golden.canonical") =~ /.*/g;
ok(length $golden_source, 'the shared golden fixture source is present');
is(scalar @golden_lines, 6, 'the shared golden corpus carries six capabilities');

my %golden_app_kind = (
	'mailbox/count_threads' => 'read',
	'ledger/record_spend'   => 'write',
	'player/transport'      => 'write',
);
my $golden_compiled = subs::capability_lang_compile(
	$golden_source,
	action_kind => sub { my ($app, $do) = @_; $golden_app_kind{"$app/$do"} },
	tool_kind   => sub { my ($name) = @_; $name eq 'measure' ? 'read' : $name eq 'run_self_test' ? 'write' : undef },
);
is_deeply($golden_compiled->{errors} || [], [], 'the Perl compiler accepts the shared golden corpus')
	or diag explain $golden_compiled->{errors};
my @golden_caps = @{ $golden_compiled->{capabilities} || [] };
is(scalar @golden_caps, scalar @golden_lines, 'Perl compiles one capability per golden line');
foreach my $i (0 .. $#golden_lines) {
	next unless $golden_caps[$i];
	is(golden_canonical($golden_caps[$i]), $golden_lines[$i],
		"Perl canonical IR matches golden line " . ($i + 1) . ' (' . $golden_caps[$i]{name} . ')');
}

done_testing();
