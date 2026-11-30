# tests-for: scripts/compress_assets.pl
# covers:    the precompression sidecars and the content token - paths mirror
#            public/, bytes round-trip through gzip, the manifest is one MD5
#            line and is stable, --if-stale does no work when nothing changed,
#            a changed source moves the token and only its own sidecar, and
#            --dry-run writes nothing.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use IO::Uncompress::Gunzip qw(gunzip $GunzipError);
use Test::More;

my $script = "$FindBin::Bin/../scripts/compress_assets.pl";
my $tmp    = tempdir(CLEANUP => 1);
my $root   = "$tmp/repo";
my $cache  = "$tmp/cache";
my $manifest = "$tmp/asset_version";

make_path("$root/public/css", "$root/public/js", "$root/perl");

my $a_bytes = 'a' x 2048;
my $b_bytes = 'b' x 1500;
write_bytes("$root/public/css/a.css", $a_bytes);
write_bytes("$root/public/js/b.js", $b_bytes);
# Below --min-bytes: the token still follows it, but it gets no sidecar.
write_bytes("$root/public/css/tiny.css", 'tiny' . "\n");
write_bytes("$root/perl/language.pl", "package language;\n1;\n");

my $base = ['--root', $root, '--cache', $cache, '--manifest', $manifest];

my $code = run_script(@$base, '--if-stale', '--quiet');
is($code, 0, 'the first --if-stale run succeeds');

ok(-f "$cache/css/a.css.gz", 'public/css/a.css has a sidecar at <cache>/css/a.css.gz');
ok(-f "$cache/js/b.js.gz", 'public/js/b.js has a sidecar at <cache>/js/b.js.gz');
is(gunzip_bytes("$cache/css/a.css.gz"), $a_bytes, 'a.css decompresses to the exact source bytes');
is(gunzip_bytes("$cache/js/b.js.gz"), $b_bytes, 'b.js decompresses to the exact source bytes');
ok(!-e "$cache/css/tiny.css.gz", 'a source under --min-bytes gets no sidecar');

my $manifest_text = slurp($manifest);
like($manifest_text, qr/\A[0-9a-f]{32}\n\z/, 'the manifest is exactly one line of 32 lowercase hex');

my $a_fp = fingerprint("$cache/css/a.css.gz");
my $b_fp = fingerprint("$cache/js/b.js.gz");
my $m_fp = fingerprint($manifest);

$code = run_script(@$base, '--if-stale', '--quiet');
is($code, 0, 'a second identical --if-stale run succeeds');
is(fingerprint("$cache/css/a.css.gz"), $a_fp, 'if-stale leaves a fresh sidecar untouched');
is(fingerprint("$cache/js/b.js.gz"), $b_fp, 'if-stale leaves the other fresh sidecar untouched');
is(fingerprint($manifest), $m_fp, 'if-stale leaves the manifest untouched');
is(slurp($manifest), $manifest_text, 'the manifest is stable across identical runs');

my $a_new = 'c' x 3000;
write_bytes("$root/public/css/a.css", $a_new);
my $future = time + 10;
utime($future, $future, "$root/public/css/a.css")
	or die "cannot set mtime on a.css: $!";

my $a_fp_before = fingerprint("$cache/css/a.css.gz");
my $b_fp_before = fingerprint("$cache/js/b.js.gz");

$code = run_script(@$base, '--if-stale', '--quiet');
is($code, 0, 'the run after a source change succeeds');
isnt(slurp($manifest), $manifest_text, 'changing one source changes the manifest');
is(gunzip_bytes("$cache/css/a.css.gz"), $a_new, 'the changed sidecar carries the new bytes');
isnt(fingerprint("$cache/css/a.css.gz"), $a_fp_before, 'the changed sidecar was refreshed');
is(fingerprint("$cache/js/b.js.gz"), $b_fp_before, 'the other sidecar was not rewritten');

my $dry_cache    = "$tmp/dry-cache";
my $dry_manifest = "$tmp/dry-asset_version";
$code = run_script(
	'--root', $root, '--cache', $dry_cache, '--manifest', $dry_manifest,
	'--dry-run', '--quiet',
);
is($code, 0, '--dry-run succeeds');
ok(!-e $dry_cache, '--dry-run creates no cache files');
ok(!-e $dry_manifest, '--dry-run writes no manifest');

done_testing();

sub run_script {
	my @args = @_;
	system($^X, $script, @args);
	my $status = $?;
	return -1 if $status == -1;
	return $status >> 8;
}

sub write_bytes {
	my ($path, $bytes) = @_;
	open(my $fh, '>:raw', $path) or die "cannot write $path: $!";
	print {$fh} $bytes or die "cannot write $path: $!";
	close $fh or die "cannot close $path: $!";
}

sub slurp {
	my $path = shift;
	open(my $fh, '<:raw', $path) or die "cannot read $path: $!";
	local $/;
	my $bytes = <$fh>;
	close $fh;
	return $bytes;
}

sub gunzip_bytes {
	my $path = shift;
	my $out = '';
	gunzip($path => \$out) or die "cannot gunzip $path: $GunzipError";
	return $out;
}

# The inode catches a rewrite even when two runs land in the same second; the
# mtime catches a rewrite that somehow reused the inode.
sub fingerprint {
	my $path = shift;
	my @stat = stat $path;
	return '' unless @stat;
	return "$stat[1]:$stat[9]";
}
