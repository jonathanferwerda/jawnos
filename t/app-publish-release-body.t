#!/usr/bin/perl
# tests-for: scripts/app_publish.pl docs/app-release-notes.md
# covers:    app_publish regenerates the GitHub release body from the current
#            docs/app-release-notes.md and the versionCode just published on
#            every publish (not only when the release is first created), even
#            when a stale manifest is staged on disk, and fails loudly when gh
#            refuses the body edit instead of still reporting success.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use RepoSource;

my $root = repo_root();
my $tmp  = tempdir('jawnos-publish-body-XXXXXX', TMPDIR => 1, CLEANUP => 1);
my $fake = "$tmp/root";
make_path("$fake/scripts", "$fake/docs", "$fake/releases", "$tmp/bin");
copy("$root/scripts/app_publish.pl", "$fake/scripts/app_publish.pl") or die "copy app_publish.pl: $!";
copy("$root/scripts/publish_lib.pl", "$fake/scripts/publish_lib.pl") or die "copy publish_lib.pl: $!";

write_file("$fake/docs/app-release-notes.md",
	"# JawnOS app release notes\n\n"
	. "## 2026-12-30 — NEW BUILD 1623\n\n- the new 1623 change.\n\n"
	. "## 2026-12-29 — OLD BUILD 1622\n\n- the old 1622 change.\n");
write_file("$fake/releases/jawnos-app-1623-0.118.625.apk", 'fake apk 1623');
# A stale manifest left by the previous publish: the body must still name the
# build this run publishes.
write_file("$fake/releases/app_release.json",
	'{"product":"app","versionCode":1622,"versionName":"0.118.624"}');

my $log     = "$tmp/gh.log";
my $capture = "$tmp/notes.txt";
my $gh_rc   = "$tmp/gh-edit-rc";

write_file("$tmp/bin/gh", <<'GH');
#!/bin/sh
printf '%s\n' "$*" >> "$GH_LOG"
case "$*" in
	*"--json assets"*) printf '%s\n' "jawnos-app-1623-0.118.625.apk app_release.json app_release-working.json" ;;
esac
case "$*" in
	"release edit"*)
		shift 3 2>/dev/null || true
		while [ $# -gt 0 ]; do
			case "$1" in
				--notes) printf '%s' "$2" > "$GH_CAPTURE"; shift 2 ;;
				*) shift ;;
			esac
		done
		exit "$(cat "$GH_EDIT_RC")"
		;;
esac
exit 0
GH
chmod 0755, "$tmp/bin/gh" or die "chmod gh: $!";

sub run_publish {
	my ($edit_rc) = @_;
	write_file($gh_rc, "$edit_rc\n");
	write_file($log, '');
	unlink $capture if -e $capture;
	local $ENV{'PATH'} = "$tmp/bin:$ENV{'PATH'}";
	local $ENV{'GH_LOG'} = $log;
	local $ENV{'GH_CAPTURE'} = $capture;
	local $ENV{'GH_EDIT_RC'} = $gh_rc;
	my $cmd = join ' ', map { "'$_'" } (
		$^X, "$fake/scripts/app_publish.pl",
		'--dir', "$fake/releases", '--repo', 'owner/name',
		'--app-repo', "$tmp/no-app-repo", '--no-runtime',
		'--apk', "$fake/releases/jawnos-app-1623-0.118.625.apk",
	);
	my $out = qx{$cmd 2>&1};
	return ($out, $? >> 8);
}

my ($out, $rc) = run_publish(0);
is($rc, 0, 'the publish succeeds when gh accepts the body edit') or diag($out);
like(read_file($log), qr/^release edit releases .*--notes /m,
	'publish runs gh release edit with the regenerated notes');
my $body = -f $capture ? read_file($capture) : '';
like($body, qr/NEW BUILD 1623/, 'the release body carries the current top notes section');
unlike($body, qr/OLD BUILD 1622/, 'and not the previous notes section');
like($body, qr/app 0\.118\.625 \(versionCode 1623\)/,
	'and names the build just published, not the stale manifest');
unlike($body, qr/versionCode 1622\)/, 'no stale versionCode is left in the body');

($out, $rc) = run_publish(1);
isnt($rc, 0, 'a refused gh release edit fails the publish instead of claiming success');
unlike($out, qr/^published /m, 'and does not print the published line');

done_testing();
