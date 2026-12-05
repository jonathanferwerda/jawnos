# tests-for: perl/gb/capability_policy_generated.pl perl/gb/capability_policy.jawncode perl/help.pl scripts/jawncode_emit_registry.pl
# covers:    The capability-policy flip: help::capability_policy reads the
#            generated data (perl/gb/capability_policy_generated.pl), and every
#            row is identical to the hand-written %help::CAPABILITY_POLICY, in
#            order and field by field. The checked-in jawncode source compiles to
#            one capability per policy row; the emitter's --policy-check and
#            --policy-module-check pass, and a mutated copy of either is refused.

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

require './perl/help.pl';

my $root   = root();
my $script = "$root/scripts/jawncode_emit_registry.pl";
my $source = "$root/perl/gb/capability_policy.jawncode";
my $module = "$root/perl/gb/capability_policy_generated.pl";

my @order     = @help::CAPABILITY_POLICY_ORDER;
my @fallback  = map { $help::CAPABILITY_POLICY{$_} } @order;
my @generated = @help::CAPABILITY_POLICY_GENERATED;
my @live      = help::capability_policy();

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

ok(-f $module, 'the generated policy module is checked in') or BAIL_OUT("missing $module");
ok(-f $source, 'the jawncode policy source is checked in') or BAIL_OUT("missing $source");

is($help::capability_policy_source, 'generated',
	'capability_policy reads the generated data');

# ---- the pinned count and order --------------------------------------------
is(scalar @order,     5, 'the policy order names five rows');
is(scalar @fallback,  5, 'the hand-written table holds five rows');
is(scalar @generated, 5, 'the generated data holds five rows');
is(scalar @live,      5, 'capability_policy returns five rows');

my @live_order = map { $_->{'name'} // $_->{'function'} // '?' } @live;
is_deeply(\@live_order, \@order, 'capability_policy returns the rows in @CAPABILITY_POLICY_ORDER');

# ---- field-by-field equivalence, in order ----------------------------------
my $JSON = JSON::PP->new->canonical;
my @fallback_json = map { $JSON->encode($_) } @fallback;
my @live_json     = map { $JSON->encode($_) } @live;
is_deeply(\@live_json, \@fallback_json,
	'every generated policy row reproduces the hand-written row');

# The generated data is the hand-written table too, not just the accessor.
my @generated_json = map { $JSON->encode($_) } @generated;
is_deeply(\@generated_json, \@fallback_json,
	'the generated module reproduces %CAPABILITY_POLICY field by field');

# The accessor hands out copies, so a caller cannot edit the table.
$live[0]{'source'} = 'mutated';
my @again = help::capability_policy();
isnt($again[0]{'source'}, 'mutated', 'capability_policy returns a copy of each row');

# ---- the checked-in jawncode source -----------------------------------------
my $read_back = subs::capability_lang_read(slurp($source));
ok($read_back->{ok}, 'the policy source parses') or diag explain [ $read_back->{errors} ];
is(scalar @{ $read_back->{forms} || [] }, scalar(@order),
	'one define-capability form per policy row');

my $compiled = subs::capability_lang_compile(slurp($source));
ok($compiled->{ok}, 'the policy source compiles') or diag explain [ $compiled->{errors} ];
my @source_names = map { $_->{name} // '' } @{ $compiled->{capabilities} || [] };
my @policy_names = map { $_->{'name'} // $_->{'function'} // '' } @fallback;
is_deeply(\@source_names, \@policy_names, 'the compiled forms name exactly the policy rows, in order');

# ---- the checked-in source and module are current ---------------------------
{
	my ($rc, $msg) = run_script('--policy-check');
	is($rc, 0, '--policy-check matches the checked-in source') or diag $msg;
}
{
	my ($rc, $msg) = run_script('--policy-module-check');
	is($rc, 0, '--policy-module-check matches the checked-in module') or diag $msg;
}

# A deliberately mutated copy of each is refused, and the drift is reported.
{
	my ($fh, $mutated) = tempfile(SUFFIX => '.jawncode', UNLINK => 1);
	print {$fh} slurp($source) . "\n; mutation\n";
	close $fh;
	my ($rc, $msg) = run_script('--policy-check', '--policy', $mutated);
	is($rc, 1, '--policy-check refuses a mutated source');
	like($msg, qr/drift|first difference/, 'the source drift is reported');
}
{
	my ($fh, $mutated) = tempfile(SUFFIX => '.pl', UNLINK => 1);
	print {$fh} slurp($module) . "\n# mutation\n";
	close $fh;
	my ($rc, $msg) = run_script('--policy-module-check', '--policy-module', $mutated);
	is($rc, 1, '--policy-module-check refuses a mutated module');
	like($msg, qr/drift|first difference/, 'the module drift is reported');
}

done_testing();
