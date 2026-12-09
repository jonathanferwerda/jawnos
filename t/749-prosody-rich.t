# tests-for: lib/JawnOS/Domain/Ai.pm lib/JawnOS/Domain/Feel.pm lib/JawnOS/Domain/HealthLogic.pm
# covers:    Richer prosody (pitch and speaking rate from a PCM clip), the
#            per-person baseline in the prosody summary, the Health
#            derivation asking for that person, and the locked log append
#            that keeps a forked writer from dropping a turn.

use strict;
use warnings;
no warnings 'once';
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use JSON::PP qw(encode_json decode_json);
use Math::Trig qw(pi);

require "$FindBin::Bin/../lib/JawnOS/Domain/Ai.pm";
{
	# Ai and Feel both import encode_json into package subs (Mojo::JSON and
	# JSON::PP); the prototype difference is benign and not this test's subject.
	local $SIG{__WARN__} = sub { warn $_[0] unless $_[0] =~ /Prototype mismatch/ };
	require "$FindBin::Bin/../lib/JawnOS/Domain/Feel.pm";
}
require "$FindBin::Bin/../lib/JawnOS/Domain/HealthLogic.pm";

my $root = "$FindBin::Bin/..";

sub wav {
	my ($fmt, $ch, $rate, $bits, $align, $data) = @_;
	my $fmt_chunk = pack('vvVVvv', $fmt, $ch, $rate, $rate * $ch, $align, $bits);
	my $body = 'WAVE' . 'fmt ' . pack('V', length $fmt_chunk) . $fmt_chunk
		. 'data' . pack('V', length $data) . $data;
	return 'RIFF' . pack('V', length $body) . $body;
}

# ------------------------------------------------------------- pitch and rate
my @tone = map { int(16000 * sin(2 * pi * 100 * $_ / 8000)) } 0 .. 7999;
my $p = &subs::voice_prosody(wav(1, 1, 8000, 16, 2, pack('s<*', @tone)));
ok($p->{'ok'}, 'a 100 Hz tone reads');
cmp_ok($p->{'pitch_hz'}, '>=', 90, 'the pitch is near 100 Hz');
cmp_ok($p->{'pitch_hz'}, '<=', 110, 'and not an octave away');
cmp_ok($p->{'voiced'}, '>', 0.5, 'a tone is voiced almost throughout');

my @am;
for my $i (0 .. 15999) {
	my $amp = 0.5 + 0.5 * sin(2 * pi * 4 * $i / 8000);
	push @am, int(16000 * $amp * sin(2 * pi * 100 * $i / 8000));
}
$p = &subs::voice_prosody(wav(1, 1, 8000, 16, 2, pack('s<*', @am)));
ok($p->{'ok'}, 'an amplitude-modulated tone reads');
cmp_ok($p->{'speaking_rate'}, '>', 3, 'four envelope peaks a second reads as a speaking rate');
cmp_ok($p->{'speaking_rate'}, '<', 5, 'without counting the carrier or a second peak per burst');

my $sil = &subs::voice_prosody(wav(1, 1, 8000, 16, 2, "\0\0" x 800));
is($sil->{'pitch_hz'}, 0, 'silence has no pitch');
is($sil->{'speaking_rate'}, 0, 'and no speaking rate');

# Stereo IMA: one 4-byte header per channel, then four bytes per channel.
my $stereo = wav(0x11, 2, 8000, 4, 16,
	pack('s<C2', 1000, 0, 0) . pack('s<C2', 0, 0, 0)
	. ("\0" x 4) . ("\0" x 4));
$p = &subs::voice_prosody($stereo);
ok($p->{'ok'}, 'a stereo IMA block reads');
is($p->{'samples'}, 9, 'both headers and one interleaved group yield nine averaged frames');
cmp_ok($p->{'rms'}, '>', 0, 'the average of the two channel predictors has energy');

# ------------------------------------------------------ the per-person baseline
my $since = 1_000_000_000_000;
my %store;
$store{'health/voice_prosody'} = encode_json([
	{ ts => $since - 2000, rms => 0.40, person => 'alice' },
	{ ts => $since - 3000, rms => 0.20, person => 'bob' },
	{ ts => $since + 1000, rms => 0.10, person => 'alice' },
	{ ts => $since + 2000, rms => 0.50, person => 'bob' },
]);
{
	no warnings 'redefine';
	local *subs::setting_grabber = sub {
		my ($o) = @_;
		return $store{ $o->{'app'} . '/' . $o->{'setting'} } // '';
	};
	my $alice = &subs::health_prosody_summary($since, 'alice');
	is($alice->{'n'}, 1, 'the person summary counts only that person');
	is($alice->{'mean_rms'}, 0.1, 'and means only their turns');
	is($alice->{'low'}, 1, 'a quiet window against their own louder week is low');
	my $house = &subs::health_prosody_summary($since);
	is($house->{'n'}, 2, 'the one-argument call still reads the whole house');
	is($house->{'low'}, 0, 'and the house-wide window is not low');
}

# Older log rows written before the person field fall back to house-wide.
$store{'health/voice_prosody'} = encode_json([
	{ ts => $since - 2000, rms => 0.40 },
	{ ts => $since + 1000, rms => 0.10 },
]);
{
	no warnings 'redefine';
	local *subs::setting_grabber = sub {
		my ($o) = @_;
		return $store{ $o->{'app'} . '/' . $o->{'setting'} } // '';
	};
	my $legacy = &subs::health_prosody_summary($since, 'alice');
	is($legacy->{'n'}, 1, 'legacy rows with no person still count in the person window');
	is($legacy->{'low'}, 1, 'and keep the house-wide baseline behavior');
}

# A caller's call row is filed under the caller, not the subject.
$store{'health/voice_prosody'} = encode_json([
	{ ts => $since - 2000, rms => 0.40, person => 'alice' },
	{ ts => $since + 1000, rms => 0.10, person => 'caller' },
]);
{
	no warnings 'redefine';
	local *subs::setting_grabber = sub {
		my ($o) = @_;
		return $store{ $o->{'app'} . '/' . $o->{'setting'} } // '';
	};
	my $subject = &subs::health_prosody_summary($since, 'alice');
	is($subject->{'n'}, 0, 'a caller row is not the subject window');
}

# --------------------------------------------- the Health derivation asks for it
{
	no warnings 'redefine';
	my $asked;
	local *subs::rightNow = sub { return 2_000_000_000_000 };
	local *subs::health_subject = sub { return 'alice' };
	local *subs::health_prosody_summary = sub {
		$asked = [ $_[0], $_[1] ];
		return { low => 0 };
	};
	my $facts = &subs::health_logic_facts({
		now => 2_000_000_000_000, since => 2_000_000_000_000 - 1000,
		feel_rows => [], experiences => [], calendar => [],
	});
	ok(ref $facts eq 'ARRAY', 'the derivation builds its facts');
	is_deeply($asked, [ 2_000_000_000_000 - 1000, 'alice' ],
		'the summary is asked for the health subject, not the house');
}

# -------------------------------------------------------------- the log merge
my @many = map { { ts => $_, rms => 0.1 } } 1 .. 240;
my $merged = &subs::_prosody_log_append(
	\@many, { rms => 0.9, speaking_rate => 5 }, {}, 'alice', 241,
);
is(scalar @{$merged}, 240, 'the log still keeps 240 rows');
is($merged->[0]{'ts'}, 2, 'the oldest row is dropped first');
is($merged->[-1]{'rms'}, 0.9, 'the new row is kept');
is($merged->[-1]{'speaking_rate'}, 5, 'the speaking rate is stored as speaking_rate');

{
	no warnings 'redefine';
	my %log_store;
	my $dir = tempdir(CLEANUP => 1);
	local *subs::runtime_dir = sub { return $dir };
	local *subs::setting_grabber = sub {
		my ($o) = @_;
		return $log_store{ $o->{'app'} . '/' . $o->{'setting'} } // '';
	};
	local *subs::setting_setter = sub {
		my ($o) = @_;
		$log_store{ $o->{'app'} . '/' . $o->{'setting'} } = $o->{'value'};
		return 1;
	};
	local *subs::rightNow = sub { return 42 };
	local *subs::person_for_device = sub { return { app => 'alice' } };

	my $ok = &subs::health_prosody_log(
		{
			ok => 1, rms => 0.2, peak => 0.3, zcr => 0.1, seconds => 1.2,
			format => 1, pitch_hz => 110, speaking_rate => 4.25, voiced => 0.7,
		},
		{ ts => 1000, chip_id => 'watch-1' },
	);
	is($ok, 1, 'a whole-clip turn is logged');
	ok(-e "$dir/health_prosody.lock", 'the cross-process lock lives under runtime_dir');
	my $rows = decode_json($log_store{'health/voice_prosody'});
	is(scalar @{$rows}, 1, 'one row lands');
	is($rows->[0]{'person'}, 'alice', 'the device maps to its person');
	is($rows->[0]{'pitch_hz'}, 110, 'the pitch is kept');
	is($rows->[0]{'speaking_rate'}, 4.25, 'the speaking rate is kept');
	is($rows->[0]{'voiced'}, 0.7, 'and the voiced ratio');
	is($rows->[0]{'chip'}, 'watch-1', 'the device chip is kept');

	&subs::health_prosody_log({ ok => 1, rms => 0.3 }, { ts => 2000, chip_id => 'watch-1' });
	$rows = decode_json($log_store{'health/voice_prosody'});
	is(scalar @{$rows}, 2, 'the next turn appends rather than replacing the log');
}

# --------------------------------------------------------- the source contract
my $feel = read_file("$root/lib/JawnOS/Domain/Feel.pm");
like($feel, qr/\bsysopen\b/, 'the log opens a lock file');
like($feel, qr/\bflock\b/, 'and takes a cross-process lock');
like($feel, qr/\bLOCK_EX\b/, 'exclusively');
like($feel, qr/runtime_dir/, 'under the runtime directory');
like($feel, qr{health_prosody\.lock}, 'with one shared lock name');
my $lock_at = index($feel, q{flock($fh, LOCK_EX)});
my $set_at = index($feel, "setting_setter({ app => 'health', setting => 'voice_prosody'");
ok($lock_at >= 0 && $set_at > $lock_at,
	'the read, append and write all happen after the lock is taken');

my $hl = read_file("$root/lib/JawnOS/Domain/HealthLogic.pm");
like($hl, qr/health_prosody_summary\(\$since,\s*\$person\)/,
	'the derivation passes the subject to the summary');

done_testing();
