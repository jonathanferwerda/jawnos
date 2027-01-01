#!/usr/bin/perl
# tests-for: perl/gb/app_actions.jawncode perl/gb/app_actions_generated.pl scripts/jawncode_emit_registry.pl lib/JawnOS/Domain/CapabilityLang.pm perl/gb/09_voice_actions_house.pl perl/gb/10_voice_actions_comms.pl perl/gb/11_voice_actions_system.pl perl/gb/12_voice_actions_errand.pl perl/gb/13_voice_actions_media.pl
# covers:    The app-action source is the emitter's input: the checked-in
#            perl/gb/app_actions.jawncode compiles to the data module and the
#            fixture, carrying the real group, the parameter prose, the
#            required-field prose and the speech marker. An edit to a form in a
#            temporary source reaches a temporary module while the fallback row
#            still carries the old text. --source-check refuses a changed form
#            (drift from the fixture), --source-out bootstraps from the fallback,
#            and the generated data module matches the source.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Temp qw(tempfile);
use IPC::Open3 qw(open3);
use JSON::PP ();
use Symbol qw(gensym);
use JawnOSTest;

# JawnOSTest loads gb.pl, which loads the fallback rows and the generated data
# module. The source is the jawncode the module is compiled from.
my $root   = root();
my $script = "$root/scripts/jawncode_emit_registry.pl";
my $source = "$root/perl/gb/app_actions.jawncode";

sub run_script {
	my (@args) = @_;
	my $err = gensym;
	my $pid = open3(my $in, my $out, $err, $^X, $script, @args);
	close $in;
	my $stdout = do { local $/; <$out> };
	my $stderr = do { local $/; <$err> };
	waitpid($pid, 0);
	my $rc = $? >> 8;
	return ($rc, (defined $stdout ? $stdout : '') . (defined $stderr ? $stderr : ''));
}

sub slurp {
	my ($path) = @_;
	open(my $fh, '<:raw', $path) or die "cannot read $path: $!\n";
	my $bytes = do { local $/; <$fh> };
	close $fh;
	return $bytes;
}

ok(-f $source, 'the app-action jawncode source is checked in')
	or BAIL_OUT("missing $source");

my @fallback = grep { ref $_ eq 'HASH' } @gb::app_actions_fallback;
is(scalar @fallback, 209, 'the fallback holds 209 rows');

# ---- the source compiles to one capability per row -------------------------
my $text = slurp($source);
my $read = subs::capability_lang_read($text);
ok($read->{ok}, 'the checked-in source parses') or BAIL_OUT($read->{error} // 'read failed');
is(scalar @{ $read->{forms} || [] }, scalar(@fallback),
	'one define-capability form per fallback row');

my %kind = map {
	(($_->{app} // '') . '/' . ($_->{do} // '')) =>
		(($_->{kind} // 'read') eq 'write' ? 'write' : 'read')
} @fallback;
my $compiled = subs::capability_lang_compile($text, action_kind => sub {
	my ($app, $do) = @_;
	return $kind{ $app . '/' . $do } // 'write';
});
ok($compiled->{ok}, 'the checked-in source compiles')
	or diag explain $compiled->{errors};
is(scalar @{ $compiled->{capabilities} || [] }, scalar(@fallback),
	'one compiled capability per fallback row');

# Index the compiled capabilities by the app/do their body calls.
my %by_key;
foreach my $cap (@{ $compiled->{capabilities} || [] }) {
	my ($body) = grep { ($_->{prim} // '') eq 'app' } @{ $cap->{body} || [] };
	next unless $body;
	$by_key{ ($body->{app} // '') . '/' . ($body->{do} // '') } = $cap;
}

my $JSON = JSON::PP->new->canonical;
my @mismatch;
foreach my $row (@fallback) {
	my $key   = ($row->{app} // '') . '/' . ($row->{do} // '');
	my $cap   = $by_key{$key};
	if (!$cap) { push @mismatch, "$key: no compiled capability"; next; }

	my $want_kind = (($row->{kind} // 'read') eq 'write') ? 'write' : 'read';
	push @mismatch, "$key: effect $cap->{effect} != $want_kind"
		unless ($cap->{effect} // '') eq $want_kind;

	my $group = subs::voice_action_group({ app => $row->{app} // '' });
	push @mismatch, "$key: group $cap->{group} != $group"
		if ($cap->{group} // '') ne ($group // '');

	my $want_params = ref $row->{params} eq 'HASH' ? $row->{params} : {};
	push @mismatch, "$key: params prose differs"
		if $JSON->encode($cap->{params} || {}) ne $JSON->encode($want_params);

	my $want_required = ref $row->{required} eq 'HASH' ? $row->{required} : {};
	push @mismatch, "$key: required prose differs"
		if $JSON->encode($cap->{required} || {}) ne $JSON->encode($want_required);

	my $want_speech = ref $row->{speech} eq 'CODE' ? 1 : 0;
	my $got_speech  = length($cap->{speech} // '') ? 1 : 0;
	push @mismatch, "$key: speech presence $got_speech != $want_speech"
		unless $got_speech == $want_speech;

	push @mismatch, "$key: desc" if ($cap->{desc} // '') ne ($row->{desc} // '');
	push @mismatch, "$key: route" if ($cap->{route} // '') ne ($row->{route} // '');
	push @mismatch, "$key: method"
		if ($cap->{method} // '') ne lc($row->{method} // '');
	push @mismatch, "$key: confirm"
		if ($cap->{confirm} // '') ne ($row->{confirm} // '');

	my @want_applies = @{ ref $row->{applies} eq 'ARRAY' ? $row->{applies} : [] };
	my @got_applies  = @{ ref $cap->{applies} eq 'ARRAY' ? $cap->{applies} : [] };
	push @mismatch, "$key: applies [@got_applies] != [@want_applies]"
		if "@got_applies" ne "@want_applies";
}
is_deeply(\@mismatch, [], 'the source reproduces every fallback field, including prose');
diag join("\n", @mismatch[0 .. ($#mismatch > 9 ? 9 : $#mismatch)]) if @mismatch;

# ---- the generated data module matches the fallback ------------------------
my @generated = @gb::app_actions_generated;
is(scalar @generated, scalar @fallback, 'the generated data holds one row per fallback row');

my @data_mismatch;
for my $i (0 .. $#fallback) {
	my $fb  = $fallback[$i];
	my $gen = $generated[$i];
	my $key = ($fb->{app} // '') . '/' . ($fb->{do} // '');
	if (ref $gen ne 'HASH') { push @data_mismatch, "$key: missing generated row"; next; }
	push @data_mismatch, "$key: wrong row at position $i"
		if ($gen->{app} // '') ne ($fb->{app} // '')
		|| ($gen->{do} // '') ne ($fb->{do} // '');
	push @data_mismatch, "$key: params"
		if $JSON->encode($gen->{params} || {}) ne $JSON->encode($fb->{params} || {});
	my $want_required = ref $fb->{required} eq 'HASH' ? $fb->{required} : {};
	push @data_mismatch, "$key: required"
		if $JSON->encode($gen->{required} || {}) ne $JSON->encode($want_required);
	my $want_speaks = ref $fb->{speech} eq 'CODE' ? 1 : 0;
	push @data_mismatch, "$key: speaks $gen->{speaks} != $want_speaks"
		if ($gen->{speaks} ? 1 : 0) != $want_speaks;
	my @fb_applies  = @{ ref $fb->{applies} eq 'ARRAY' ? $fb->{applies} : [] };
	my @gen_applies = @{ ref $gen->{applies} eq 'ARRAY' ? $gen->{applies} : [] };
	push @data_mismatch, "$key: applies [@gen_applies] != [@fb_applies]"
		if "@gen_applies" ne "@fb_applies";
}
is_deeply(\@data_mismatch, [], 'the generated data reproduces the fallback prose and speech marker');
diag join("\n", @data_mismatch[0 .. ($#data_mismatch > 9 ? 9 : $#data_mismatch)]) if @data_mismatch;

# ---- the emitter checks and writes ----------------------------------------
{
	my ($rc, $msg) = run_script('--source-check');
	is($rc, 0, '--source-check matches the checked-in source') or diag $msg;
}
{
	my ($fh, $tmp) = tempfile(SUFFIX => '.jawncode', UNLINK => 1);
	my $mutated = slurp($source);
	$mutated =~ s/\(desc "read the running timers and the next alarm"\)/(desc "the edited timers")/;
	print {$fh} $mutated;
	close $fh;
	my ($rc, $msg) = run_script('--source-check', '--source', $tmp);
	is($rc, 1, '--source-check refuses a mutated source');
	like($msg, qr/drift|first difference/, 'the source drift is reported');
}
{
	# The source is the input, not just a pin: an edit reaches the generated data
	# even though the fallback row still carries the old description.
	my ($fh, $tmp) = tempfile(SUFFIX => '.jawncode', UNLINK => 1);
	my $mutated = slurp($source);
	$mutated =~ s/\(desc "read the running timers and the next alarm"\)/(desc "the edited timers")/;
	print {$fh} $mutated;
	close $fh;
	my ($mfh, $mod) = tempfile(SUFFIX => '.pl', UNLINK => 1);
	close $mfh;
	my ($rc, $msg) = run_script('--source', $tmp, '--module-out', $mod);
	is($rc, 0, 'an edited app-action source compiles') or diag $msg;
	like(slurp($mod), qr/the edited timers/,
		'the generated app-action module follows the source, not the fallback');
}
{
	my ($fh, $tmp) = tempfile(SUFFIX => '.jawncode', UNLINK => 1);
	close $fh;
	my ($rc, $msg) = run_script('--source-out', $tmp);
	is($rc, 0, '--source-out writes the source') or diag $msg;
	is(slurp($tmp), slurp($source), '--source-out reproduces the checked-in bytes');
}

done_testing();
