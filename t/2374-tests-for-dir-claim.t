#!/usr/bin/perl
# tests-for: scripts/tests_for.pl t/99-untested.t
# covers:    --check-dir-claims: a test that scans a directory (a literal
#            glob("$root/<dir>/*.pm") or a File::Find walk of "$root/<dir>")
#            claims that tree in its tests-for header, so a new file in it runs
#            the scan at landing. A glob scan is covered by a matching glob or a
#            directory prefix; a recursive File::Find walk needs the directory
#            prefix; `# dir-claim: ok <why>` on the scan line exempts a scan that
#            is not a claim; the real tree passes today.

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path);
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use FindBin;
use JSON::PP ();
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
my $script = "$root/scripts/tests_for.pl";
my $src = read_file($script);
my $t99 = read_file("$root/t/99-untested.t");

# --- the mode, usage text and the rule wording -------------------------------
like($src, qr/'check-dir-claims'\s*=>\s*\\\$check_dir_claims/, 'tests_for.pl accepts --check-dir-claims');
like($src, qr/sub dir_claim_offenders\b/, 'with a directory-claim scanner');
like($src, qr/sub dir_scan_covered\b/, 'and a coverage check over the tests-for globs');
like($src, qr/--check-dir-claims/, 'the usage text names the mode');
like($src, qr/dir-claim:\s*ok/, 'the inline escape is documented in the source');
like($t99, qr/--check-dir-claims/, 't/99-untested.t runs the check on every t/ change');

sub run_check {
	my ($dir) = @_;
	my $cmd = join(' ', $^X, $script, '--check-dir-claims', '--root', $dir, '--json');
	my $out = `$cmd 2>&1`;
	my $rc = $? >> 8;
	my $json = eval { JSON::PP->new->utf8->decode($out) };
	return ($rc, $out, $json);
}

my $dir = tempdir(CLEANUP => 1);
make_path("$dir/t", "$dir/lib/foo", "$dir/templates/bar");

sub write_fixture {
	my ($name, $text) = @_;
	write_file("$dir/t/$name", $text);
}

# glob scan without a claim -> reported
write_fixture('a-glob-bad.t',
	"# tests-for: lib/other/\nuse strict;\nmy \@f = glob(\"\$root/lib/foo/*.pm\");\n");
# glob scan with the directory prefix claimed -> clean
write_fixture('b-glob-ok.t',
	"# tests-for: lib/foo/\nuse strict;\nmy \@f = glob(\"\$root/lib/foo/*.pm\");\n");
# glob scan with the matching wildcard claimed -> clean
write_fixture('c-wild-ok.t',
	"# tests-for: lib/*.pm\nuse strict;\nmy \@f = glob(\"\$root/lib/*.pm\");\n");
# File::Find walk without the directory prefix -> reported
write_fixture('d-find-bad.t',
	"# tests-for: templates/other/\nuse File::Find qw(find);\nmy \@all;\nfind(sub { push \@all, \$_ if /\\.ep\$/; }, \"\$root/templates/bar\");\n");
# File::Find walk with the directory prefix claimed -> clean
write_fixture('e-find-ok.t',
	"# tests-for: templates/bar/\nuse File::Find qw(find);\nmy \@all;\nfind(sub { push \@all, \$_ if /\\.ep\$/; }, \"\$root/templates/bar\");\n");
# inline escape on the scan line -> clean
write_fixture('f-escape.t',
	"# tests-for: other/\nuse strict;\nmy \@f = glob(\"\$root/lib/foo/*.pm\"); # dir-claim: ok another test owns it\n");
# an interpolated base is not a literal directory scan -> ignored
write_fixture('g-var.t',
	"# tests-for: other/\nuse strict;\nmy \$d = 'foo';\nmy \@f = glob(\"\$root/\$d/*.pm\");\n");

my ($rc, $out, $json) = run_check($dir);
is($rc, 1, 'an unclaimed glob scan and an unclaimed File::Find walk are reported');
is(ref $json, 'HASH', '--json prints JSON');
is($json->{'ok'}, JSON::PP::false, 'ok is false');
my @off = @{ $json->{'offenders'} || [] };
is(scalar(@off), 2, 'two offenders (the clean, escaped and variable scans are not reported)');
is_deeply([ map { $_->{'test'} } @off ], [ 't/a-glob-bad.t', 't/d-find-bad.t' ], 'the offenders are the two bad scans');
is($off[0]->{'kind'}, 'glob', 'the glob scan is a glob offender');
is($off[0]->{'dir'}, 'lib/foo', 'and names the scanned directory');
is($off[0]->{'pattern'}, '*.pm', 'and the pattern');
is($off[0]->{'line'}, 3, 'and the scan line');
is($off[1]->{'kind'}, 'find', 'the File::Find walk is a find offender');
is($off[1]->{'dir'}, 'templates/bar', 'and names the walked directory');

# Fix the two headers: the check passes.
write_fixture('a-glob-bad.t',
	"# tests-for: lib/foo/\nuse strict;\nmy \@f = glob(\"\$root/lib/foo/*.pm\");\n");
write_fixture('d-find-bad.t',
	"# tests-for: templates/bar/\nuse File::Find qw(find);\nmy \@all;\nfind(sub { push \@all, \$_ if /\\.ep\$/; }, \"\$root/templates/bar\");\n");
($rc, $out, $json) = run_check($dir);
is($rc, 0, 'once the headers claim the scanned directories the check passes');
is(scalar @{ $json->{'offenders'} || [] }, 0, 'with no offenders');

# The real tree passes today.
my $real = `$^X $script --check-dir-claims --root '$root' 2>&1`;
my $real_rc = $? >> 8;
is($real_rc, 0, 'the real tree has no unclaimed directory scan') or diag($real);

done_testing();
