# tests-for: scripts/tools/cargo-cache.pl
# covers:    the shared cargo cache prune - oldest crate directory first, under
#            a size cap, dry-run touches nothing, and the root files survive

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use Test::More;

my $root = "$FindBin::Bin/..";
my $tool = "$root/scripts/tools/cargo-cache.pl";

sub run_tool {
	my @args = @_;
	my $cmd = join(' ', map { "'" . do { (my $s = $_) =~ s/'/'\\''/g; $s } . "'" } $^X, $tool, @args);
	my $out = `$cmd 2>&1`;
	return ($? >> 8, defined $out ? $out : '');
}

sub blob {
	my ($dir, $bytes) = @_;
	make_path($dir);
	open(my $fh, '>', "$dir/blob") or die "$dir/blob: $!";
	print $fh 'x' x $bytes;
	close $fh;
}

my $tmp = tempdir(CLEANUP => 1);
my $cache = "$tmp/jawnos-cargo";
my $now = time;
blob("$cache/old", 600_000);
blob("$cache/mid", 600_000);
blob("$cache/new", 600_000);
utime($now - 30000, $now - 30000, "$cache/old");
utime($now - 20000, $now - 20000, "$cache/mid");
utime($now - 10000, $now - 10000, "$cache/new");
open(my $keep, '>', "$cache/keep.txt") or die "$cache/keep.txt: $!";
print $keep "root\n";
close $keep;

my ($rc, $out) = run_tool('--dir', $cache, '--max-mb', 1, '--dry-run');
is($rc, 0, 'a dry run exits 0');
like($out, qr/would prune .*old/, 'it names the oldest directory first');
like($out, qr/old.*mid/s, 'and keeps the order oldest first');
ok(-d "$cache/old" && -d "$cache/mid" && -d "$cache/new", 'a dry run removes nothing');

($rc, $out) = run_tool('--dir', $cache, '--max-mb', 1);
is($rc, 0, 'the prune exits 0');
ok(!-d "$cache/old", 'the oldest directory is gone');
ok(!-d "$cache/mid", 'the next one goes until the cache fits');
ok(-d "$cache/new", 'the newest directory survives');
ok(-f "$cache/keep.txt", 'a file at the root survives');

($rc, $out) = run_tool('--dir', $cache, '--max-mb', 10);
is($rc, 0, 'a cap above the size exits 0');
ok(-d "$cache/new", 'and removes nothing');

my $other = tempdir(CLEANUP => 1);
($rc, $out) = run_tool('--dir', $other, '--max-mb', 1);
is($rc, 2, 'a directory not named jawnos-cargo is refused');
like($out, qr/refusing to prune/, 'and says why');

done_testing();
