# tests-for: scripts/help_audit.pl perl/help.pl
# covers:    the real registry - exit 0, the OK line, --quiet filtering, --all
#           listing the orphan app templates, and the counts matching help::audit()

use strict;
use warnings;

use Cwd qw(abs_path getcwd);
use Data::Dumper;
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use IPC::Open3 qw(open3);
use Symbol qw(gensym);
use Test::More;

my $root   = abs_path("$FindBin::Bin/..");
my $script = "$root/scripts/help_audit.pl";

# scripts/help_audit.pl is a thin CLI over help::audit(): it buckets the
# findings, decides which sections to show, and chooses the exit code. Those
# decisions are pinned twice - once against the real registry, and once against
# a fake one in a throwaway tree, because the real tree has no hard error to
# prove that an error is what fails the run.

sub run_audit {
	my ($path, @args) = @_;
	my $err  = gensym;
	my $pid  = open3(my $in, my $out, $err, $^X, $path, @args);
	close $in;
	local $/;
	my $stdout = <$out> // '';
	my $stderr = <$err> // '';
	close $out;
	close $err;
	waitpid($pid, 0);
	return ($? >> 8, $stdout, $stderr);
}

# --- the real registry ------------------------------------------------------
require "$root/perl/help.pl";

my $cwd = getcwd();
chdir $root or die "cannot enter $root: $!";
my @findings = help::audit();
chdir $cwd or die "cannot return to $cwd: $!";

my %bucket;
push @{ $bucket{ $_->[0] } }, $_ for @findings;
my $info = $bucket{'info'} || [];

{
	my ($code, $out, $err) = run_audit($script, '--quiet');
	is($code, 0, 'the real registry exits 0 (it has no hard error)')
		or diag("stderr: $err");
	like($out, qr{^Help registry OK\.$}m, 'it prints the OK line');
	like($out, qr{^ERRORS \(must fix\)$}m, '--quiet still reports the error section');
	unlike($out, qr{^WARNINGS$}m, '--quiet drops the warnings section');
	unlike($out, qr{^INFO }m, '--quiet drops the info section');

	my ($e, $s, $w, $i) = $out =~ /^(\d+) error\(s\), (\d+) stale, (\d+) warning\(s\), (\d+) info$/m;
	ok(defined $e, 'the summary line is present');
	is_deeply([ @{ $bucket{'error'} || [] } ], [], 'help::audit() finds no hard errors in the registry');
	is($e // -1, scalar @{ $bucket{'error'} || [] }, 'the error count matches help::audit()');
	is($s // -1, scalar @{ $bucket{'stale'} || [] }, 'the stale count matches help::audit()');
	is($w // -1, scalar @{ $bucket{'warn'}  || [] }, 'the warning count matches help::audit()');
	is($i // -1, scalar @$info, 'the info count matches help::audit()');
}

{
	my ($code, $out) = run_audit($script, '--all');
	is($code, 0, '--all still exits 0 when only advisory findings exist');
	like($out, qr{^INFO \(app templates with no topic\)$}m, '--all adds the info section');

	my @listed   = $out =~ /^\s+\(orphan\)\s+(templates\/apps\/\S+ has no topic)$/mg;
	my @expected = map { $_->[2] } @$info;
	cmp_ok(scalar @$info, '>', 0, 'the tree has orphan app templates for --all to list');
	is_deeply([ sort @listed ], [ sort @expected ],
		'--all lists exactly the orphans help::audit() reports, and no others');
}

done_testing();
