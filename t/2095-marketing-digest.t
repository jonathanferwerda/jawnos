# tests-for: scripts/marketing_digest.pl scripts/supporters_page.pl .github/supporters.json docs/supporters.md docs/marketing.md docs/marketing/youtube-description-template.md .github/workflows/marketing-digest.yml .github/FUNDING.yml README.md
# covers:    The weekly marketing digest drafts posts from the changelog
#            (window, grouping, sponsor CTA, quiet-week no-op, overwrite
#            refusal), and the supporters page renders validated sponsor
#            JSON in tier order with a refused tokenless --fetch.

use strict;
use warnings;
use FindBin;
use Test::More;
use File::Temp qw(tempdir);

my $root = "$FindBin::Bin/..";
my $tmp  = tempdir(CLEANUP => 1);

sub run {
	my (@cmd) = @_;
	my $err = "$tmp/stderr.txt";
	my $pid = fork();
	die "fork failed" unless defined $pid;
	if (!$pid) {
		open STDERR, '>', $err or exit 127;
		exec @cmd;
		exit 127;
	}
	waitpid $pid, 0;
	my $code = $? >> 8;
	open my $fh, '<', $err or die $!;
	my $stderr = do { local $/; <$fh> } // '';
	close $fh;
	return ($code, $stderr);
}

sub slurp {
	my ($file) = @_;
	open my $fh, '<', $file or die "read $file: $!";
	my $c = do { local $/; <$fh> } // '';
	close $fh;
	return $c;
}

sub write_file {
	my ($file, $content) = @_;
	open my $fh, '>', $file or die "write $file: $!";
	print {$fh} $content;
	close $fh;
}

# --- marketing_digest -------------------------------------------------------

my $changelog = "$tmp/CHANGELOG.md";
write_file($changelog, <<'MD');
# Changelog

## 2026-12-22

- v0.1.9999 - music: keep engine subtitles inside a zoomed picture
- guide: screen brightness and named play

## 2026-12-21

- v0.1.9998 - voice: follow the lower AEC mic gain in the speech endpoint

## 2026-01-01

- old: this entry is outside the window
MD

my $out = "$tmp/draft.md";
my ($code, $err) = run('perl', "$root/scripts/marketing_digest.pl",
	'--changelog', $changelog, '--date', '2026-12-22', '--days', '2',
	'--out', $out, '--sponsor-url', 'https://example.test/sponsor');
is($code, 0, 'digest exits 0') or diag $err;
my $draft = slurp($out);
like($draft, qr/^### music$/m, 'newest area grouped first');
like($draft, qr/^### voice$/m, 'second day inside the window');
unlike($draft, qr/outside the window/, 'entry before the window is excluded');
unlike($draft, qr/v0\.1\.9999/, 'version prefix stripped');
like($draft, qr{example\.test/sponsor}, 'custom sponsor URL in the drafts');
like($draft, qr/human-only/, 'Reddit/HN section marked human-only');

my ($short) = $draft =~ /^## Short post.*?\n\n(.*?)\n\n## /sm;
ok(defined $short, 'short post section found');
ok(defined $short && length($short) <= 300,
	'short post fits the shortest target (300 chars)');

($code, $err) = run('perl', "$root/scripts/marketing_digest.pl",
	'--changelog', $changelog, '--date', '2026-12-22', '--days', '2',
	'--out', $out);
isnt($code, 0, 'existing draft refused without --force');
like($err, qr/already exists/, 'refusal says why');

($code, $err) = run('perl', "$root/scripts/marketing_digest.pl",
	'--changelog', $changelog, '--date', '2099-01-01', '--days', '1',
	'--out', "$tmp/quiet.md");
is($code, 0, 'quiet week exits 0');
ok(!-e "$tmp/quiet.md", 'quiet week writes nothing (Action opens no PR)');

# --- supporters_page --------------------------------------------------------

my $sup = "$tmp/supporters.json";
write_file($sup, <<'JSON');
{"sponsors":[{"login":"zeta","monthly_usd":5},{"login":"Alpha","monthly_usd":50}]}
JSON
($code, $err) = run('perl', "$root/scripts/supporters_page.pl",
	'--input', $sup, '--stdout');
is($code, 0, 'supporters render exits 0') or diag $err;
my $got = `perl "$root/scripts/supporters_page.pl" --input "$sup" --stdout 2>/dev/null`;
like($got, qr/Alpha.*Patron.*\$50/, 'highest tier first');
like($got, qr/zeta.*Supporter.*\$5/, 'lower tier after, alphabetical within tier');
like($got, qr/\$55 a month pledged/, 'total computed from the list');
like($got, qr/goal \$375/, 'goal shown');

write_file($sup, '{"sponsors":[{"login":"bad login!","monthly_usd":5}]}');
($code, $err) = run('perl', "$root/scripts/supporters_page.pl",
	'--input', $sup, '--stdout');
isnt($code, 0, 'invalid login refused');
like($err, qr/no valid login/, 'refusal names the bad entry');

($code, $err) = run('sh', '-c',
	'unset SPONSORS_TOKEN; exec perl "' . "$root/scripts/supporters_page.pl"
	. '" --fetch --input "' . "$sup" . '" --stdout');
isnt($code, 0, 'tokenless --fetch refused (never overwrites with a guess)');
like($err, qr/SPONSORS_TOKEN/, 'fetch refusal names the missing token');

write_file($sup, '{"sponsors":[]}');
my $empty = `perl "$root/scripts/supporters_page.pl" --input "$sup" --stdout 2>/dev/null`;
like($empty, qr/founding supporters/, 'empty list frames founding supporters');

# The committed page must match what the generator renders from the
# committed JSON, so the thank-you list can never drift by hand.
my $rendered = `perl "$root/scripts/supporters_page.pl" --stdout 2>/dev/null`;
my $committed = slurp("$root/docs/supporters.md");
is($rendered, $committed, 'docs/supporters.md is the current render');

done_testing();
