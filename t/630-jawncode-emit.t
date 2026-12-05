# tests-for: scripts/jawncode_emit_registry.pl lib/JawnOS/Domain/CapabilityLang.pm
# covers:    The registry generator: every @gb::app_actions row is emitted once
#            as a jawncode define-capability form, the canonical document is
#            stable across runs, the checked-in fixture matches (--check exits
#            0), and a mutated copy is refused (--check exits 1).

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use Digest::SHA qw(sha256_hex);
use File::Temp qw(tempfile);
use IPC::Open3 qw(open3);
use JSON::PP ();
use Symbol qw(gensym);
use JawnOSTest;

# Same registry loading as t/628-jawncode-golden.t.
require './perl/gb/03_engines_and_tools.pl';
require './perl/gb/09_voice_actions_house.pl';
require './perl/gb/10_voice_actions_comms.pl';
require './perl/gb/11_voice_actions_system.pl';
require './perl/gb/12_voice_actions_errand.pl';
require './perl/gb/13_voice_actions_media.pl';
require './perl/help.pl';

my $root    = root();
my $script  = "$root/scripts/jawncode_emit_registry.pl";
my $fixture = "$root/t/fixtures/jawncode-app-actions.json";

ok(-f $script,  'the generator is present') or BAIL_OUT("missing $script");
ok(-f $fixture, 'the pinned fixture is present') or BAIL_OUT("missing $fixture");

my $JSON = JSON::PP->new->canonical->pretty->utf8;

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

my @apps = grep { ref $_ eq 'HASH' && length($_->{app} // '') && length($_->{do} // '') }
	@gb::app_actions;
ok(scalar @apps >= 150, 'the app-action registry is loaded (' . scalar(@apps) . ')');

my ($fh1, $file1) = tempfile(SUFFIX => '.json', UNLINK => 1);
close $fh1;
my ($rc1, $msg1) = run_script('--out', $file1);
is($rc1, 0, 'the generator emits the document') or diag $msg1;
my $bytes1 = slurp($file1);
my $doc = eval { JSON::PP->new->utf8(1)->decode($bytes1) };
ok($doc && ref $doc->{app_actions} eq 'ARRAY', 'the output is a JSON document')
	or BAIL_OUT($@ || 'no app_actions array');

# One record per app action, and the same (app, do) set.
is(
	scalar @{ $doc->{app_actions} },
	scalar @apps,
	'one record per app action',
);
my @got_keys = sort map { $_->{app} . '/' . $_->{do} } @{ $doc->{app_actions} };
my @want_keys = sort map { $_->{app} . '/' . $_->{do} } @apps;
is_deeply(\@got_keys, \@want_keys, 'every app action is emitted exactly once');
ok(
	!(grep { !length($_->{name} // '') || !length($_->{source} // '') } @{ $doc->{app_actions} }),
	'every record carries its capability name and emitted source',
);

# Two runs produce the same bytes.
my ($fh2, $file2) = tempfile(SUFFIX => '.json', UNLINK => 1);
close $fh2;
my ($rc2, $msg2) = run_script('--out', $file2);
is($rc2, 0, 'a second emit succeeds') or diag $msg2;
is(
	sha256_hex(slurp($file2)),
	sha256_hex($bytes1),
	'the emitted document is stable across two runs',
);

# The checked-in fixture is current.
my ($rc3, $msg3) = run_script('--check');
is($rc3, 0, '--check matches the pinned fixture') or diag $msg3;

# A deliberately mutated copy is refused, and the drift is reported.
my $mutated = eval { JSON::PP->new->utf8(1)->decode(slurp($fixture)) };
ok($mutated && ref $mutated->{app_actions} eq 'ARRAY', 'the fixture decodes')
	or BAIL_OUT($@ || 'no app_actions array');
$mutated->{app_actions}[0]{source} .= "\n";
my ($mfh, $mut) = tempfile(SUFFIX => '.json', UNLINK => 1);
print {$mfh} $JSON->encode($mutated);
close $mfh;
my ($rc4, $msg4) = run_script('--check', '--fixture', $mut);
is($rc4, 1, '--check refuses a mutated copy');
like($msg4, qr/drift|first difference/, 'the drift is reported');

done_testing();
