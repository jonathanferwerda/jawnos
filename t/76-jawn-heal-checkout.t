# tests-for: jawn
# covers:    ./jawn heals a checkout left half-reset by a stopped code sync
#            (the runtime swap stops the tree without waiting for git): when
#            core files are missing on Android it resets to HEAD before the
#            first module load, and it leaves a complete tree alone.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use File::Copy qw(copy);
use Cwd qw(abs_path getcwd);

my $root = abs_path("$FindBin::Bin/..");
my $tmp = tempdir(CLEANUP => 1);

# The preflight runs as the child, so the fake git records into a file the
# test names: it also creates the two sentinels a real reset would restore.
my $fake = "$tmp/bin/git";
make_path("$tmp/bin");
open(my $fh, '>', $fake) or die "write $fake: $!";
print {$fh} <<'FAKE';
#!/usr/bin/perl
use strict;
use warnings;
use File::Path qw(make_path);
my $dir = '.';
for (my $i = 0; $i < @ARGV; $i++) {
	$dir = $ARGV[$i + 1] if $ARGV[$i] eq '-C' && $i + 1 < @ARGV;
}
open(my $log, '>>', $ENV{'HEAL_MARKER'}) or die "$ENV{'HEAL_MARKER'}: $!";
print {$log} join(' ', @ARGV), "\n";
close $log;
make_path("$dir/lib/JawnOS", "$dir/perl");
open(my $module, '>', "$dir/lib/JawnOS/Transport.pm") or die $!;
print {$module} "package JawnOS::Transport; 1;\n";
close $module;
open(my $president, '>', "$dir/perl/President.pl") or die $!;
print {$president} "# fake president\n";
close $president;
exit 0;
FAKE
close $fh;
chmod 0755, $fake;

sub make_tree {
	my ($name, $complete) = @_;
	my $tree = "$tmp/$name";
	make_path("$tree/lib", "$tree/perl", "$tree/.git", "$tmp/home", "$tmp/prefix");
	copy("$root/jawn", "$tree/jawn") or die "copy jawn: $!";
	if ($complete) {
		make_path("$tree/lib/JawnOS");
		open(my $m, '>', "$tree/lib/JawnOS/Transport.pm") or die $!;
		print {$m} "package JawnOS::Transport; 1;\n";
		close $m;
		open(my $p, '>', "$tree/perl/President.pl") or die $!;
		print {$p} "# fake president\n";
		close $p;
	}
	return $tree;
}

sub run_jawn {
	my ($tree, $marker) = @_;
	my $here = getcwd();
	chdir $tree or die "chdir $tree: $!";
	local %ENV = (
		PATH        => "$tmp/bin:/usr/bin:/bin",
		HOME        => "$tmp/home",
		PREFIX      => "$tmp/prefix",
		ANDROID_ROOT => '/system',
		HEAL_MARKER => $marker,
		PERL5LIB    => '',
	);
	system($^X, "$tree/jawn", 'probe');
	chdir $here or die "chdir back: $!";
}

my $broken = make_tree('broken', 0);
my $marker = "$tmp/called-once";
run_jawn($broken, $marker);
ok(-f $marker, 'the preflight runs git on an incomplete checkout');
my $call = -f $marker ? do { local $/; open(my $in, '<', $marker); <$in> } : '';
like($call, qr/-C \Q$broken\E reset --hard HEAD/, 'it resets the checkout to HEAD');
ok(-f "$broken/lib/JawnOS/Transport.pm", 'the reset restored the modules');
ok(-f "$broken/perl/President.pl", 'the reset restored the tree');

my $complete = make_tree('complete', 1);
my $quiet = "$tmp/called-complete";
run_jawn($complete, $quiet);
ok(!-e $quiet, 'a complete checkout is not reset');

done_testing();
