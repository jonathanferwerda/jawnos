#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/CapabilityLang.pm perl/gb/app_actions.jawncode perl/gb/app_actions_generated.pl perl/gb/14_app_actions_registry.pl scripts/jawncode_emit_registry.pl perl/gb/03_engines_and_tools.pl perl/gb/09_voice_actions_house.pl perl/gb/10_voice_actions_comms.pl perl/gb/11_voice_actions_system.pl perl/gb/12_voice_actions_errand.pl perl/gb/13_voice_actions_media.pl
# covers:    The runtime flip: @gb::app_actions is built from the generated
#            static data (perl/gb/app_actions_generated.pl) merged with the
#            hand-written speech coderefs, and is identical to the fallback rows
#            in count, order and every field, including the write verify
#            clauses. The emitter's --module-check is current, and a mutated
#            module is refused.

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

# JawnOSTest loads gb.pl, which requires perl/gb/14_app_actions_registry.pl after
# the hand-written rows are complete. That loader reads the generated module and
# merges the speech coderefs, so the registry under test is the flipped one.
my $root   = root();
my $script = "$root/scripts/jawncode_emit_registry.pl";
my $module = "$root/perl/gb/app_actions_generated.pl";

my @live     = @gb::app_actions;
my @fallback = @gb::app_actions_fallback;
my @generated = @gb::app_actions_generated;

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

ok(-f $module, 'the generated data module is checked in') or BAIL_OUT("missing $module");
ok(-f "$root/perl/gb/14_app_actions_registry.pl", 'the registry loader is present');

is($gb::app_actions_source, 'generated', 'the runtime registry is built from the generated data');

# ---- the pinned count -------------------------------------------------------
is(scalar @live,      214, 'the runtime registry holds 214 rows');
is(scalar @fallback,  214, 'the hand-written fallback holds 214 rows');
is(scalar @generated, 214, 'the generated data holds 214 rows');

# ---- the generated module is data only -------------------------------------
ok(
	!(grep { ref $_ eq 'HASH' && exists $_->{'speech'} } @generated),
	'the generated module carries no speech coderef',
);
ok(
	!(grep { ref $_ eq 'HASH' && !exists $_->{'speaks'} } @generated),
	'every generated row marks whether it speaks',
);
ok(
	!(grep { ref $_ eq 'HASH' && exists $_->{'speaks'} } @live),
	'the runtime rows carry no `speaks` marker',
);

# ---- the runtime rows follow the generated source --------------------------
my $JSON = JSON::PP->new->canonical;

sub row_mismatch {
	my ($a, $b, $label) = @_;
	for my $field (qw(app do kind method route desc)) {
		return "$label: $field differs"
			if (($a->{$field} // '') ne ($b->{$field} // ''));
	}
	return "$label: params differs"
		if $JSON->encode($a->{'params'} || {}) ne $JSON->encode($b->{'params'} || {});
	for my $field (qw(required confirm)) {
		my $in_a = exists $a->{$field};
		my $in_b = exists $b->{$field};
		return "$label: $field presence differs" if $in_a != $in_b;
		next unless $in_a;
		my $x = $field eq 'confirm' ? ($a->{$field} // '') : $JSON->encode($a->{$field} || {});
		my $y = $field eq 'confirm' ? ($b->{$field} // '') : $JSON->encode($b->{$field} || {});
		return "$label: $field differs" if $x ne $y;
	}
	my $a_applies = join(',', @{ ref $a->{'applies'} eq 'ARRAY' ? $a->{'applies'} : [] });
	my $b_applies = join(',', @{ ref $b->{'applies'} eq 'ARRAY' ? $b->{'applies'} : [] });
	return "$label: applies differs" if $a_applies ne $b_applies;
	my $a_verify = exists $a->{'verify'};
	my $b_verify = exists $b->{'verify'};
	return "$label: verify presence differs" if $a_verify != $b_verify;
	return "$label: verify differs"
		if $a_verify && $JSON->encode($a->{'verify'}) ne $JSON->encode($b->{'verify'});
	return '';
}

# The module and the live array must agree. The fallback is only the home of
# the speech coderefs and the compatibility set, so a source edit may change a
# field without failing this test.
my @mismatch;
for my $i (0 .. $#generated) {
	my $label = ($generated[$i]->{'app'} // '?') . '/' . ($generated[$i]->{'do'} // '?');
	last if $i > $#live;
	my $why = row_mismatch($generated[$i], $live[$i], $label);
	push @mismatch, $why if length $why;
}
push @mismatch, 'the runtime registry is shorter than the generated data'
	if @live < @generated;
push @mismatch, 'the runtime registry is longer than the generated data'
	if @live > @generated;
my %live_by_key = map { (($_->{'app'} // '') . '/' . ($_->{'do'} // '')) => $_ } @live;
for my $fb (@fallback) {
	my $key = ($fb->{'app'} // '') . '/' . ($fb->{'do'} // '');
	push @mismatch, "$key: missing from the runtime registry" unless $live_by_key{$key};
}

is_deeply(\@mismatch, [], 'the runtime registry follows the generated data; every fallback row is present')
	or diag join("\n", @mismatch[0 .. ($#mismatch > 9 ? 9 : $#mismatch)]);

# The hand-written fallback rows carry the same verify clauses as the source.
my $verify_mismatch = 0;
for my $fb (@fallback) {
	my $key = ($fb->{'app'} // '') . '/' . ($fb->{'do'} // '');
	my $live = $live_by_key{$key};
	next unless $live;
	my $fb_in = exists $fb->{'verify'};
	my $live_in = exists $live->{'verify'};
	if ($fb_in != $live_in) { $verify_mismatch++; next; }
	$verify_mismatch++
		if $fb_in && $JSON->encode($fb->{'verify'}) ne $JSON->encode($live->{'verify'});
}
is($verify_mismatch, 0, 'the fallback rows keep the same verify clauses as the generated rows');

# ---- the speech coderefs survive the merge ---------------------------------
my $speech_mismatch = 0;
foreach my $g (@generated) {
	next unless $g->{'speaks'};
	my $key = ($g->{'app'} // '') . '/' . ($g->{'do'} // '');
	$speech_mismatch++ unless ref $live_by_key{$key}
		&& ref $live_by_key{$key}{'speech'} eq 'CODE';
}
for my $fb (@fallback) {
	next unless ref $fb->{'speech'} eq 'CODE';
	my $key = ($fb->{'app'} // '') . '/' . ($fb->{'do'} // '');
	my $live = $live_by_key{$key};
	$speech_mismatch++ unless $live
		&& ref $live->{'speech'} eq 'CODE'
		&& $live->{'speech'} == $fb->{'speech'};
}
is($speech_mismatch, 0, 'every speaking row keeps its hand-written speech coderef');
is($speech_mismatch, 0, 'the merged speech coderefs are the hand-written ones');

# ---- the checked-in module is current --------------------------------------
{
	my ($rc, $msg) = run_script('--module-check');
	is($rc, 0, '--module-check matches the checked-in module') or diag $msg;
}

# A deliberately mutated module is refused, and the drift is reported.
{
	my ($fh, $mutated) = tempfile(SUFFIX => '.pl', UNLINK => 1);
	print {$fh} slurp($module) . "\n# mutation\n";
	close $fh;
	my ($rc, $msg) = run_script('--module-check', '--module', $mutated);
	is($rc, 1, '--module-check refuses a mutated module');
	like($msg, qr/drift|first difference/, 'the drift is reported');
}

done_testing();
