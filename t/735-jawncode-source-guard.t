# tests-for: scripts/jawncode_emit_registry.pl perl/gb/app_actions.jawncode perl/gb/guide_tools.jawncode perl/gb/capability_policy.jawncode perl/gb/app_actions_generated.pl perl/gb/guide_tools_generated.pl perl/gb/capability_policy_generated.pl t/fixtures/jawncode-app-actions.json
# covers:    The source guard: --guard proves the checked-in app-action,
#            guide-tool and policy sources agree with the fixture and every
#            generated data module. A changed form makes it fail and names the
#            regenerate command (including --policy-out and --policy-module-out),
#            and --guard refuses a write option so it stays read-only.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Temp qw(tempfile);
use IPC::Open3 qw(open3);
use Symbol qw(gensym);

my $root       = "$FindBin::Bin/..";
my $script     = "$root/scripts/jawncode_emit_registry.pl";
my $app_source = "$root/perl/gb/app_actions.jawncode";
my $tool_source = "$root/perl/gb/guide_tools.jawncode";
my $fixture    = "$root/t/fixtures/jawncode-app-actions.json";

ok(-f $script, 'the emitter is present') or BAIL_OUT("missing $script");
ok(-f $app_source, 'the app-action source is present') or BAIL_OUT("missing $app_source");
ok(-f $tool_source, 'the guide-tool source is present') or BAIL_OUT("missing $tool_source");
ok(-f $fixture, 'the fixture is present') or BAIL_OUT("missing $fixture");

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

# The checked-in tree passes as it stands.
{
	my ($rc, $msg) = run_script('--guard');
	is($rc, 0, '--guard passes on the checked-in tree') or diag $msg;
	like($msg, qr/sources, fixture and modules are current/, 'and says so');
}

# An edited app-action form is stale until the fixture and module are regenerated.
{
	my ($fh, $tmp) = tempfile(SUFFIX => '.jawncode', UNLINK => 1);
	my $text = slurp($app_source);
	$text =~ s/\(desc "read the running timers and the next alarm"\)/(desc "the edited timers")/;
	print {$fh} $text;
	close $fh;
	my ($rc, $msg) = run_script('--guard', '--source', $tmp);
	is($rc, 1, '--guard refuses an edited app-action source');
	like($msg, qr/stale|drift|first difference/i, 'and reports the drift');
	like($msg, qr/--out t\/fixtures\/jawncode-app-actions\.json/,
		'and names the regenerate command');
	like($msg, qr/--policy-out/, 'and the policy source in the command');
	like($msg, qr/--policy-module-out/, 'and the policy module in the command');
}

# An edited guide-tool form is stale too.
{
	my ($fh, $tmp) = tempfile(SUFFIX => '.jawncode', UNLINK => 1);
	my $text = slurp($tool_source);
	$text =~ s/\(desc "open one app's window"\)/(desc "open one app window now")/;
	print {$fh} $text;
	close $fh;
	my ($rc, $msg) = run_script('--guard', '--tools', $tmp);
	is($rc, 1, '--guard refuses an edited guide-tool source');
	like($msg, qr/stale|drift|first difference/i, 'and reports the drift');
}

# It is read-only: a write option is a usage error, not a silent overwrite.
{
	my ($fh, $out) = tempfile(UNLINK => 1);
	close $fh;
	unlink $out;
	my ($rc, $msg) = run_script('--guard', '--out', $out);
	is($rc, 2, '--guard refuses a write option');
	like($msg, qr/^usage:/m, 'and prints the usage');
	ok(!-e $out, 'and writes nothing');
}

done_testing();
