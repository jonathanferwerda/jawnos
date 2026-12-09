# tests-for: lib/JawnOS/Domain/Feel.pm perl/Reception.pl lib/JawnOS/Domain/Loader.pm
# covers:    A kept screened-call name recording is the caller's own voice: a
#            living person the house knows has the clip converted and analyzed
#            and logged as the `call` prosody source, with the matched person
#            and the recording moment. An unknown caller, a broken or non-WAV
#            clip and a non-name recording leave no row. The same call's
#            voicemail is attributed to the person its kept name matched, read
#            from the kept index by call id (last non-empty name row wins; a
#            missing file, bad line or miss reads as none). The direct person
#            beats the chip lookup, Reception only asks for a kept name, and
#            the Loader maps the new helpers.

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
	# Ai and Feel both import encode_json into package subs; the prototype
	# difference is benign and not this test's subject.
	local $SIG{__WARN__} = sub { warn $_[0] unless $_[0] =~ /Prototype mismatch/ };
	require "$FindBin::Bin/../lib/JawnOS/Domain/Feel.pm";
}
require "$FindBin::Bin/../lib/JawnOS/Domain/Loader.pm";

my $root = "$FindBin::Bin/..";

sub wav {
	my ($fmt, $ch, $rate, $bits, $align, $data) = @_;
	my $fmt_chunk = pack('vvVVvv', $fmt, $ch, $rate, $rate * $ch, $align, $bits);
	my $body = 'WAVE' . 'fmt ' . pack('V', length $fmt_chunk) . $fmt_chunk
		. 'data' . pack('V', length $data) . $data;
	return 'RIFF' . pack('V', length $body) . $body;
}

my $tone = wav(1, 1, 8000, 16, 2,
	pack('s<*', map { int(16000 * sin(2 * pi * 100 * $_ / 8000)) } 0 .. 799));

# ------------------------------------------- a known caller's name is recorded
{
	no warnings 'redefine';
	my ($seen_p, $seen_meta, $calls);
	local *subs::health_person_app = sub { return ($_[0] // '') eq 'alice' ? 'alice' : '' };
	local *subs::health_prosody_log = sub {
		($seen_p, $seen_meta) = @_;
		$calls++;
		return 1;
	};
	my $ok = &subs::health_call_prosody($tone, { ts => 1_700_000_000_000, person => 'alice' });
	is($ok, 1, 'a known caller\'s WAV is logged');
	is($calls, 1, 'the log is written once');
	is($seen_meta->{'prosody_source'}, 'call', 'the acoustic half is tagged as the call source');
	is($seen_meta->{'person'}, 'alice', 'the matched caller is kept');
	is($seen_meta->{'ts'}, 1_700_000_000_000, 'the recording moment is kept');
	ok(ref $seen_p eq 'HASH' && $seen_p->{'ok'}, 'the real analyzer read the clip');
}

# ------------------------------------------ and the row lands in the real log
{
	no warnings 'redefine';
	my %store;
	my $dir = tempdir(CLEANUP => 1);
	local *subs::health_person_app = sub { return ($_[0] // '') eq 'alice' ? 'alice' : '' };
	local *subs::runtime_dir = sub { return $dir };
	local *subs::setting_grabber = sub {
		my ($o) = @_;
		return $store{ $o->{'app'} . '/' . $o->{'setting'} } // '';
	};
	local *subs::setting_setter = sub {
		my ($o) = @_;
		$store{ $o->{'app'} . '/' . $o->{'setting'} } = $o->{'value'};
		return 1;
	};
	local *subs::rightNow = sub { return 42 };
	%subs::PROSODY_PERSON_MEMO = ();

	my $ok = &subs::health_call_prosody($tone, { ts => 1_700_000_000_000, person => 'alice' });
	is($ok, 1, 'the call reading lands in the real log');
	my $rows = $store{'health/voice_prosody'} ? decode_json($store{'health/voice_prosody'}) : [];
	is(scalar @{$rows}, 1, 'one row is written');
	is($rows->[0]{'person'}, 'alice', 'the row names the caller');
	is($rows->[0]{'ts'}, 1_700_000_000_000, 'the row keeps the recording moment');
}

# ------------------------------------------------- no row for a bad clip
{
	no warnings 'redefine';
	my $calls = 0;
	local *subs::health_person_app = sub { return 'alice' };
	local *subs::voice_prosody_wav = sub {
		my ($b) = @_;
		return (defined $b && length $b >= 12 && substr($b, 0, 4) eq 'RIFF'
			&& substr($b, 8, 4) eq 'WAVE') ? $b : '';
	};
	local *subs::health_prosody_log = sub { $calls++; return 1 };

	my $ok = &subs::health_call_prosody('not a wav clip', { person => 'alice' });
	is($ok, 0, 'a clip that will not convert logs nothing');
	$ok = &subs::health_call_prosody('', { person => 'alice' });
	is($ok, 0, 'an empty clip logs nothing');
	$ok = &subs::health_call_prosody('RIFF' . pack('V', 4) . 'WAVE', { person => 'alice' });
	is($ok, 0, 'a WAV that is not audio logs nothing');
	is($calls, 0, 'and the log is never written');
}

# ------------------------------------------------- no row for an unknown caller
{
	no warnings 'redefine';
	my $calls = 0;
	local *subs::health_person_app = sub { return '' };
	local *subs::health_prosody_log = sub { $calls++; return 1 };

	my $ok = &subs::health_call_prosody($tone, { ts => 1, person => 'ghost' });
	is($ok, 0, 'an unknown caller logs nothing');
	is($calls, 0, 'and the log is never written');
}

# --------------------------------------------- the direct person beats the chip
{
	no warnings 'redefine';
	local *subs::health_person_app = sub { return ($_[0] // '') eq 'alice' ? 'alice' : '' };
	%subs::PROSODY_PERSON_MEMO = ();

	is(&subs::_prosody_log_person({ person => 'alice', chip_id => 'watch-1' }), 'alice',
		'a direct living person is used before the chip lookup');
	is(&subs::_prosody_log_person({ person => 'ghost' }), '',
		'an unknown direct person is not carried as the row person');
}

# --------------------------------- the kept index names the call's caller
{
	my $dir = tempdir(CLEANUP => 1);
	my $index = "$dir/index.jsonl";
	my @lines = (
		encode_json({ call_id => 'c1', kind => 'voicemail', person => 'bob' }),
		encode_json({ call_id => 'c1', kind => 'name', person => 'alice' }),
		encode_json({ call_id => 'c2', kind => 'name', person => 'carol' }),
		'{ this is not json',
		encode_json({ call_id => 'c1', kind => 'name', person => 'dave' }),
		encode_json({ call_id => 'c1', kind => 'name', person => '' }),
		encode_json({ call_id => 'c1', kind => 'name', person => { bad => 1 } }),
		encode_json({ call_id => 'c1', kind => 'name', person => 'erin' }),
	);
	open(my $fh, '>', $index) or die "open: $!";
	print {$fh} "$_\n" for @lines;
	close $fh;

	is(&subs::health_call_person_from_index($index, 'c1'), 'erin',
		'the last non-empty kind-name row names the caller');
	is(&subs::health_call_person_from_index($index, 'c2'), 'carol',
		'a different call gets its own name');
	is(&subs::health_call_person_from_index($index, 'nope'), '',
		'a call with no name row has no person');
	is(&subs::health_call_person_from_index("$dir/missing.jsonl", 'c1'), '',
		'a missing index has no person');
	is(&subs::health_call_person_from_index($index, ''), '',
		'an empty call id has no person');
	is(&subs::health_call_person_from_index({}, 'c1'), '',
		'a reference index path has no person');
	is(&subs::health_call_person_from_index($index, []), '',
		'a reference call id has no person');
}

# ------------------------------------------------- Reception asks for the name only
my $reception = read_file("$root/perl/Reception.pl");
like($reception, qr/if \(\$kind eq 'name' && length \$person\) \{/,
	'Reception only asks for a kept name that matched a person');
like($reception, qr/eval \{\s*&subs::health_call_prosody\(\$bytes, \{/s,
	'the call writer is guarded in an eval');
like($reception, qr/&subs::health_call_prosody\(\$bytes, \{/,
	'Reception sends the kept bytes');
like($reception, qr/person => \$person/, 'and the matched person');
like($reception, qr/\$newest->\{'at'\} \? \$newest->\{'at'\} \* 1000 : &subs::rightNow\(\)/,
	'the recording moment in milliseconds, else now');

# ------------------------------------- and attributes the voicemail to that name
like($reception, qr/if \(\$kind eq 'voicemail' && length \$bytes\) \{/,
	'Reception analyzes a kept voicemail clip');
like($reception, qr/\$person = &subs::health_call_person_from_index\(\$index, \$id\);/,
	'and names it from the same call\'s kept name');
like($reception, qr/\$kind eq 'voicemail'[\s\S]*?&subs::health_call_prosody\(\$bytes, \{[\s\S]*?person => \$person,/,
	'the voicemail clip reaches the call writer with that caller');

# --------------------------------------------------------------- the Loader row
ok(subs::provides('health_call_prosody'), 'the Loader maps the new call writer');
ok(subs::provides('health_call_person_from_index'), 'and maps the index lookup');
my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/JawnOS::Domain::Feel' for qw\([^)]*\bhealth_call_prosody\b/,
	'and maps it to Domain::Feel');
like($loader, qr/JawnOS::Domain::Feel' for qw\([^)]*\bhealth_call_person_from_index\b/,
	'and maps the index lookup to Domain::Feel');

done_testing();
