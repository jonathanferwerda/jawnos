#!/usr/bin/perl
# tests-for: scripts/charm_gate.pl templates/ide.html.ep docs/ferwerda-charm-roadmap.md
# covers:    Ferwerda Charm zoom reflow rule: text that scales with a zoomed or
#            theme-text-scaled window reflows inside its container instead of
#            spilling out of it. charm_gate.pl promotes zoom-line-height-unitless
#            (no pixel line-height) and zoom-fixed-height-text (no pixel height on
#            a text-bearing control), judges changed .css files too, and the IDE
#            Message modal's conversation rows keep flex:0 0 auto so a zoomed
#            thread pill never shrinks its text out the bottom.

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path);
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use FindBin;
use lib "$FindBin::Bin/../lib";
use JSON::PP ();
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
my $gate_src = read_file("$root/scripts/charm_gate.pl");
my $ide = read_file("$root/templates/ide.html.ep");
my $doc = read_file("$root/docs/ferwerda-charm-roadmap.md");

# --- the promoted rule in the gate -------------------------------------------
like($gate_src, qr/rule => 'zoom-line-height-unitless'/, 'charm_gate promotes the unitless line-height rule');
like($gate_src, qr/rule => 'zoom-fixed-height-text'/, 'charm_gate promotes the fixed-height text rule');
ok(index($gate_src, 'line-height\s*:\s*-?\d*\.?\d+px') >= 0, 'catching a pixel line-height');
ok(index($gate_src, 'height\s*:\s*\d+(?:\.\d+)?px\s*;') >= 0, 'catching a fixed pixel height on a text control');
like($gate_src, qr/min-height \+ padding/, 'with a fix naming min-height + padding');
like($gate_src, qr/\.\(\?:pm\|pl\|js\|mjs\|cjs\|ep\|css\)\$/, 'changed .css files are judged by the source rules');

# --- the IDE Message modal rows reflow at zoom ------------------------------
like($ide, qr/#ide_claim_message \.ide_claim_message_conv \{([^}]*)\bflex:0 0 auto;/s,
	'the thread pills keep flex:0 0 auto so a zoomed row cannot shrink its text out');
like($ide, qr/#ide_claim_message \.ide_claim_message_conv \{([^}]*)\bline-height:1\.3;/s,
	'the row keeps a unitless line-height');
like($ide, qr/#ide_claim_message \.ide_claim_message_conv_list \{[^}]*overflow-y:auto/s,
	'the thread list scrolls inside its bounded rail');
like($ide, qr/zoom reflow/i, 'a comment states the zoom reflow rule near the rows');

# --- the rule stated in the roadmap ------------------------------------------
like($doc, qr/zoom-line-height-unitless/, 'the roadmap states the unitless line-height rule');
like($doc, qr/zoom-fixed-height-text/, 'the roadmap states the fixed-height text rule');
like($doc, qr/zoomed text stays in its box/i, 'the charm rule is stated in the house words');

# --- the gate really refuses a pixel line-height and passes the reflow form ---
my $gate = "$root/scripts/charm_gate.pl";
sub run_gate {
	my (@args) = @_;
	my $cmd = join(' ', $^X, $gate, map { "'$_'" } @args);
	my $out = `$cmd 2>&1`;
	return ($? >> 8, $out);
}
sub git_in {
	my ($dir, @args) = @_;
	my $cmd = join(' ', 'git', '-C', $dir, map { "'$_'" } @args);
	my $out = `$cmd 2>&1`;
	return ($? >> 8, $out);
}
sub commit_all {
	my ($dir, $msg) = @_;
	git_in($dir, 'add', '-A');
	my ($rc, $out) = git_in($dir, 'commit', '-qm', $msg);
	die "test commit failed: $out" if $rc != 0;
	my (undef, $sha) = git_in($dir, 'rev-parse', 'HEAD');
	$sha =~ s/\s+//g;
	return $sha;
}

my $dir = tempdir(CLEANUP => 1);
git_in($dir, 'init', '-q');
git_in($dir, 'config', 'user.email', 'testing@example.invalid');
git_in($dir, 'config', 'user.name', 'Test');
make_path("$dir/qa/ui", "$dir/lib", "$dir/public/css", "$dir/templates");
write_file("$dir/qa/ui/charm_baseline.json", JSON::PP->new->utf8->canonical->pretty->encode({ version => 1, entries => [] }));
write_file("$dir/lib/Thing.pm", "package subs;\n"
	. "sub keep_me { return 'That clip was empty. Press the mic and try again.'; }\n"
	. "1;\n");
my $base = commit_all($dir, 'base');

# a new pixel line-height and fixed-height text control are refused
write_file("$dir/templates/thing.html.ep",
	"<style>\n"
	. ".thing_pill { display:inline-flex; height:24px; font-size:13px; }\n"
	. ".thing_row { line-height:18px; }\n"
	. "</style>\n");
my $bad = commit_all($dir, 'a zoom spill');
my ($rc, $out) = run_gate('--root', $dir, '--range', "$base..$bad", '--rev', $bad,
	'--today', '2027-01-01', '--json');
is($rc, 1, 'a pixel line-height and a fixed-height text control are refused by the charm gate');
my $r = eval { JSON::PP->new->utf8->decode($out) };
is(ref $r, 'HASH', 'the refusal prints JSON');
my @rules = map { $_->{'rule'} } @{ $r->{'violations'} || [] };
ok((grep { $_ eq 'zoom-line-height-unitless' } @rules), 'the refusal names the line-height rule');
ok((grep { $_ eq 'zoom-fixed-height-text' } @rules), 'the refusal names the fixed-height rule');
my ($v) = grep { $_->{'rule'} eq 'zoom-line-height-unitless' } @{ $r->{'violations'} || [] };
is($v->{'path'}, 'templates/thing.html.ep', 'the refusal names the file');
is($v->{'line'}, 3, 'and the line');
like($v->{'evidence'}, qr/line-height:18px/, 'and the evidence');
like($v->{'fix'}, qr/unitless line-height/, 'and a fix naming the unitless line-height');

# the reflow form (unitless line-height, min-height + padding, flex:0 0 auto) passes
write_file("$dir/templates/thing.html.ep",
	"<style>\n"
	. ".thing_pill { display:inline-flex; align-items:center; flex:0 0 auto; min-height:24px; padding:3px 10px; font-size:13px; line-height:1.3; }\n"
	. ".thing_row { line-height:1.35; }\n"
	. "</style>\n");
my $good = commit_all($dir, 'zoomed text reflows');
($rc, $out) = run_gate('--root', $dir, '--range', "$bad..$good", '--rev', $good,
	'--today', '2027-01-01', '--json');
is($rc, 0, 'the reflow form passes the gate');

# a changed .css file with a pixel line-height is judged too
write_file("$dir/public/css/thing.css", ".thing_text { line-height: 20px; }\n");
my $css_bad = commit_all($dir, 'a css pixel line-height');
($rc, $out) = run_gate('--root', $dir, '--range', "$good..$css_bad", '--rev', $css_bad,
	'--today', '2027-01-01', '--json');
is($rc, 1, 'a changed .css pixel line-height is refused');
$r = eval { JSON::PP->new->utf8->decode($out) };
is(($r->{'violations'}[0] || {})->{'rule'}, 'zoom-line-height-unitless', 'under the zoom reflow rule');

done_testing();
