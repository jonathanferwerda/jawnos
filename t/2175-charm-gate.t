# tests-for: scripts/charm_gate.pl scripts/land_enqueue.pl scripts/land_coordinator.pl scripts/agent_land.pl scripts/taste_gate.pl docs/AGENTS-concurrency.md qa/ui/NOTES.md docs/ferwerda-charm-roadmap.md perl/help/topics_apps.pl t/2157-jawn-oracle-taste.t t/2175-charm-gate.t
# covers:    Ferwerda Charm Slice 6: the promoted charm source gate
#            (no-flat-error-copy, no-corporate-error-copy) wired into the three
#            landing paths, its expiring baseline acceptance/expiry and findings
#            report comparator, the refusal evidence/acceptance path, the fast
#            source-only boundary (no browser probe, no sarcasm regex) and the
#            warn -> baseline -> block docs/help lifecycle.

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
my $gate = "$root/scripts/charm_gate.pl";

require JawnOS::Domain::Loader;
ok(-f $gate, 'scripts/charm_gate.pl exists');
is(system($^X, '-c', $gate), 0, 'the charm gate compiles');

my $gate_src = read_file($gate);
like($gate_src, qr/no-flat-error-copy/, 'the gate promotes the flat-error rule');
like($gate_src, qr/no-corporate-error-copy/, 'and the corporate-error rule');
like($gate_src, qr/delete-armed-not-dialog/, 'and the armed-delete rule (no delete dialog)');
like($gate_src, qr/voice_charm_eval\.pl/, 'the rest of the voice work stays advisory');
unlike($gate_src, qr/(?:oracle_probe|oracle_parity|webkit_probe|probe\.js|qtwebengine|chromium)/i,
	'the fast source gate never launches a browser or UI oracle probe');
unlike($gate_src, qr/\b(?:mumbling|hopeless|stupid|deaf)\b/i,
	'and carries no brittle sarcasm/insult regex');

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

sub baseline_doc {
	my (%entry) = @_;
	my $doc = { version => 1, entries => [] };
	return $doc unless %entry;
	my $res = subs::charm_baseline_upsert($doc, \%entry, today => '2026-12-25', reset_first_seen => 1);
	die 'test baseline refused: ' . join('; ', @{ $res->{'errors'} || [] }) unless $res->{'ok'};
	return $res->{'doc'};
}

sub write_json {
	my ($path, $doc) = @_;
	write_file($path, JSON::PP->new->utf8->canonical->pretty->encode($doc));
}

# --- a temp repository for source and diff modes ------------------------------
my $dir = tempdir(CLEANUP => 1);
git_in($dir, 'init', '-q');
git_in($dir, 'config', 'user.email', 'test@example.invalid');
git_in($dir, 'config', 'user.name', 'Test');
make_path("$dir/qa/ui", "$dir/lib");
write_json("$dir/qa/ui/charm_baseline.json", { version => 1, entries => [] });
write_file("$dir/lib/Safe.pm", "package subs;\n"
	. "sub keep_me { return 'That clip was empty. Press the mic and try again.'; }\n"
	. "1;\n");
my $base = commit_all($dir, 'base');

# --- a new flat copied line is refused with file:line, rule, evidence, accept path
write_file("$dir/lib/Safe.pm", "package subs;\n"
	. "sub keep_me { return 'That clip was empty. Press the mic and try again.'; }\n"
	. "sub flat { return 'An error occurred.'; }\n"
	. "1;\n");
my $bad = commit_all($dir, 'add flat copy');
my ($rc, $out) = run_gate('--root', $dir, '--range', "$base..$bad", '--rev', $bad,
	'--today', '2026-12-25', '--json');
is($rc, 1, 'a new flat error copy is refused');
my $r = eval { JSON::PP->new->utf8->decode($out) };
is(ref $r, 'HASH', 'the refusal prints JSON');
is($r->{'ok'}, 0, 'and says not ok');
is($r->{'new_count'}, 1, 'with one new violation');
my $v = $r->{'violations'}[0] || {};
is($v->{'path'}, 'lib/Safe.pm', 'the refusal names the file');
is($v->{'line'}, 3, 'and the line');
is($v->{'rule'}, 'no-flat-error-copy', 'and the rule');
like($v->{'evidence'}, qr/An error occurred/, 'and the evidence');
like($v->{'accept_path'}, qr/scripts\/charm_baseline\.pl add/, 'and the acceptance command');
like($v->{'accept_path'}, qr/qa\/ui\/charm_baseline\.json/, 'and the reviewed baseline path');
like($v->{'fix'}, qr/what happened|retry|text path/i, 'and a fix hint');

($rc, $out) = run_gate('--root', $dir, '--range', "$base..$bad", '--rev', $bad,
	'--today', '2026-12-25');
is($rc, 1, 'the human refusal also exits 1');
like($out, qr/lib\/Safe\.pm:3\s+no-flat-error-copy/, 'and names file:line and rule');
like($out, qr/evidence:.*An error occurred/s, 'with the evidence line');
like($out, qr/accept:.*scripts\/charm_baseline\.pl add/s, 'and the acceptance path');

# --- unchanged old copy does not block a later change -------------------------
write_file("$dir/lib/Safe.pm", "package subs;\n"
	. "sub keep_me { return 'That clip was empty. Press the mic or type it.'; }\n"
	. "sub flat { return 'An error occurred.'; }\n"
	. "1;\n");
my $tweak = commit_all($dir, 'change a safe line only');
($rc, $out) = run_gate('--root', $dir, '--range', "$bad..$tweak", '--rev', $tweak,
	'--today', '2026-12-25', '--json');
is($rc, 0, 'an unchanged old violation does not block a later change');
my $tweak_r = eval { JSON::PP->new->utf8->decode($out) };
is($tweak_r->{'ok'}, 1, 'the tweak passes');
is($tweak_r->{'new_count'}, 0, 'with no new finding');

# --- corporate copy is refused too --------------------------------------------
write_file("$dir/lib/Corp.pm", "package subs;\n"
	. "sub bad { return 'We apologize for the inconvenience.'; }\n"
	. "1;\n");
my $corp = commit_all($dir, 'add corporate copy');
($rc, $out) = run_gate('--root', $dir, '--range', "$tweak..$corp", '--rev', $corp,
	'--today', '2026-12-25', '--json');
is($rc, 1, 'corporate apology copy is refused');
my $cr = eval { JSON::PP->new->utf8->decode($out) };
is($cr->{'violations'}[0]{'rule'}, 'no-corporate-error-copy', 'under the corporate rule');
is($cr->{'violations'}[0]{'path'}, 'lib/Corp.pm', 'with the file named');

# --- accepted baseline passes; expired baseline refuses ------------------------
my $accept_file = "$dir/baseline-accept.json";
write_json($accept_file, baseline_doc(
	route => 'lib/Safe.pm', rule => 'no-flat-error-copy', count => 1,
	evidence => 'old flat copy', accepted_reason => 'legacy widget before the voice pass',
	owner => 'owner', expires => '2027-01-31',
));
($rc, $out) = run_gate('--root', $dir, '--range', "$base..$bad", '--rev', $bad,
	'--baseline', $accept_file, '--today', '2026-12-25', '--json');
is($rc, 0, 'an accepted unexpired baseline passes');
my $ar = eval { JSON::PP->new->utf8->decode($out) };
is($ar->{'ok'}, 1, 'the accepted run passes');
is($ar->{'accepted_count'}, 1, 'one accepted baseline finding');
is($ar->{'accepted'}[0]{'accepted_reason'}, 'legacy widget before the voice pass',
	'the accepted reason stays visible');
is($ar->{'new_count'}, 0, 'nothing new');

($rc, $out) = run_gate('--root', $dir, '--range', "$base..$bad", '--rev', $bad,
	'--baseline', $accept_file, '--today', '2027-02-01', '--json');
is($rc, 1, 'an expired baseline entry no longer accepts the finding');
my $er = eval { JSON::PP->new->utf8->decode($out) };
is($er->{'accepted_count'}, 0, 'nothing accepted once expired');
is($er->{'new_count'}, 1, 'the finding is new again');
is($er->{'violations'}[0]{'baseline_status'}, 'expired', 'marked as expired');
is($er->{'violations'}[0]{'expired'}, JSON::PP::true, 'with the expired flag');
like($er->{'violations'}[0]{'accept_path'}, qr/update/, 'and an update acceptance hint');

# --- an existing Oracle findings report uses the same baseline ---------------
my $findings_file = "$dir/findings.json";
write_json($findings_file, { routes => [
	{ route => '/manager', findings => [
		{ rule => 'visual_flat_palette', count => 1, detail => 'all grey', evidence => '100% neutral' },
	] },
] });
my $empty_file = "$dir/baseline-empty.json";
write_json($empty_file, { version => 1, entries => [] });
($rc, $out) = run_gate('--root', $dir, '--range', "$bad..$bad", '--rev', $bad,
	'--baseline', $empty_file, '--findings', $findings_file, '--today', '2026-12-25', '--json');
is($rc, 1, 'a new UI findings-report violation is refused');
my $fr = eval { JSON::PP->new->utf8->decode($out) };
is($fr->{'findings_source'}, $findings_file, 'the findings source is named');
is($fr->{'source_files_judged'}, 0, 'no source files were involved');
my $fv = $fr->{'violations'}[0] || {};
is($fv->{'route'}, '/manager', 'the refusal names the route');
is($fv->{'rule'}, 'visual_flat_palette', 'and the rule');
is($fv->{'evidence'}, '100% neutral', 'and the evidence');
like($fv->{'accept_path'}, qr/scripts\/charm_baseline\.pl add/, 'and the acceptance path');

my $ui_accept = "$dir/baseline-ui.json";
write_json($ui_accept, baseline_doc(
	route => '/manager', rule => 'visual_flat_palette', count => 1,
	evidence => '100% neutral', accepted_reason => 'old palette before accent pass',
	owner => 'owner', expires => '2027-01-31',
));
($rc, $out) = run_gate('--root', $dir, '--range', "$bad..$bad", '--rev', $bad,
	'--baseline', $ui_accept, '--findings', $findings_file, '--today', '2026-12-25', '--json');
is($rc, 0, 'an accepted baseline covers the UI findings report');
my $ua = eval { JSON::PP->new->utf8->decode($out) };
is($ua->{'accepted_count'}, 1, 'one accepted UI finding');

my $pages_file = "$dir/pages-findings.json";
write_json($pages_file, {
	harness => 'jawn-oracle-baselines', engine => 'jawnweb',
	pages => [
		{ key => '/manager', rules => [ 'copy_help_bloat', 'low_contrast' ], counts => {} },
	],
});
($rc, $out) = run_gate('--root', $dir, '--range', "$bad..$bad", '--rev', $bad,
	'--baseline', $empty_file, '--findings', $pages_file, '--today', '2026-12-25', '--json');
is($rc, 1, 'an oracle_baselines-shaped report blocks its unpromoted/new rules');
my $pr = eval { JSON::PP->new->utf8->decode($out) };
is(scalar(@{ $pr->{'violations'} || [] }), 2, 'both recorded page rules become violations');
is($pr->{'violations'}[0]{'route'}, '/manager', 'the page key is the route');
is($pr->{'violations'}[0]{'rule'}, 'copy_help_bloat', 'and the recorded rule is named');
is_deeply({ map { ($_ => 1) } @{ $pr->{'report_rules'} || [] } },
	{ map { ($_ => 1) } qw(copy_help_bloat focus_not_visible low_contrast visual_flat_palette) },
	'the gate lists the promoted report rules');

my $visual_accept = "$dir/baseline-visual.json";
write_json($visual_accept, baseline_doc(
	route => '/manager', rule => 'copy_help_bloat', count => 1,
	evidence => 'recorded rule copy_help_bloat', accepted_reason => 'old verbose help before the copy pass',
	owner => 'owner', expires => '2027-01-31',
));
($rc, $out) = run_gate('--root', $dir, '--range', "$bad..$bad", '--rev', $bad,
	'--baseline', $visual_accept, '--findings', $pages_file, '--today', '2026-12-25', '--json');
my $vr = eval { JSON::PP->new->utf8->decode($out) };
is($vr->{'accepted_count'}, 1, 'an accepted visual rule passes with its reason/expiry');
is($vr->{'new_count'}, 1, 'while the other new visual rule still blocks');

# --- an invalid baseline is a configuration error -----------------------------
my $invalid = "$dir/baseline-invalid.json";
write_json($invalid, { version => 1, entries => [ {
	route => '/x', rule => 'y', count => 1, evidence => 'e',
	accepted_reason => '   ', expires => '2027-01-01',
} ] });
($rc, $out) = run_gate('--root', $dir, '--baseline', $invalid, '--today', '2026-12-25', '--json',
	'lib/Safe.pm');
is($rc, 2, 'an invalid baseline exits 2');
like($out, qr/accepted reason/, 'naming the missing reason');

# --- worktree mode sees an untracked new file --------------------------------
write_file("$dir/lib/New.pm", "package subs;\nsub oops { return 'Operation failed.'; }\n1;\n");
($rc, $out) = run_gate('--root', $dir, '--worktree', '--today', '2026-12-25', '--json');
is($rc, 1, 'an untracked new source file is judged in worktree mode');
my $wr = eval { JSON::PP->new->utf8->decode($out) };
is($wr->{'violations'}[0]{'path'}, 'lib/New.pm', 'and names the new file');
unlink("$dir/lib/New.pm");
($rc, $out) = run_gate('--root', $dir, '--worktree', '--today', '2026-12-25', '--json');
is($rc, 0, 'a clean worktree passes');
like($out, qr/"ok":1/, 'with ok in the report');

# --- landing wiring and the warn -> baseline -> block lifecycle ---------------
for my $name (qw(land_enqueue.pl land_coordinator.pl agent_land.pl)) {
	my $src = read_file("$root/scripts/$name");
	like($src, qr/charm_gate\.pl/, "$name runs the charm gate");
	like($src, qr/the charm gate refused the branch/, "$name names the charm-gate refusal");
	like($src, qr/--range/, "$name judges the branch range");
	like($src, qr/--rev/, "$name judges the branch tip");
	my $ti = index($src, 'taste_gate.pl');
	my $ci = index($src, 'charm_gate.pl');
	ok($ti >= 0 && $ci > $ti, "$name runs the charm gate after the taste gate");
}

my $concurrency = read_file("$root/docs/AGENTS-concurrency.md");
like($concurrency, qr/scripts\/charm_gate\.pl/, 'AGENTS-concurrency names the charm gate');
like($concurrency, qr/no-flat-error-copy/, 'and the promoted flat rule');
like($concurrency, qr/no-corporate-error-copy/, 'and the corporate rule');
like($concurrency, qr/qa\/ui\/charm_baseline\.json/, 'and the expiring baseline');
like($concurrency, qr/never starts a\s+browser\/UI oracle probe/s,
	'and the fast source-only boundary');
like($concurrency, qr/warn ->\s+oracle report and charm review dialog -> reviewed expiring baseline -> promoted\s+source gate/s,
	'and the warn -> baseline -> block lifecycle');

my $notes = read_file("$root/qa/ui/NOTES.md");
like($notes, qr/scripts\/charm_gate\.pl/, 'NOTES names the landing charm gate');
like($notes, qr/--findings FILE/, 'and the existing-report comparator');
like($notes, qr/never a blocking regex/, 'and the advisory voice boundary');
like($notes, qr/warn ->/, 'and the lifecycle');
like(read_file("$root/docs/ferwerda-charm-roadmap.md"), qr/As built 2026-12-25: `scripts\/charm_gate\.pl`/,
	'the roadmap records Slice 6 as built');

my $help = read_file("$root/perl/help/topics_apps.pl");
like($help, qr/charm finding can raise a review dialog/, 'the IDE Claims help topic names the charm dialog');
like($help, qr/accepted in the expiring baseline/, 'and the expiring baseline status');
like($help, qr/blocked at landing until fixed or accepted/, 'and the promoted landing block');
like($help, qr/why it was accepted and when that acceptance expires/,
	'and why/when an old finding was accepted');

done_testing();
