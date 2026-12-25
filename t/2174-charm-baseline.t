# tests-for: scripts/charm_baseline.pl qa/ui/charm_baseline.json qa/ui/NOTES.md lib/JawnOS/Domain/Charm.pm lib/JawnOS/Domain/Loader.pm public/js/manager/charm_review.js lib/JawnOS/Controller/manager_intelligence.pm docs/ferwerda-charm-roadmap.md t/2168-ferwerda-charm-feedback.t t/2174-charm-baseline.t
# covers:    Ferwerda Charm Slice 5: the reviewed per-route/rule baseline store,
#            explicit add/update (first_seen preserved, blank/permanent reasons
#            refused, expiry validated), the fingerprint, the advisory comparator
#            (new / accepted_baseline / fixed / expired, charm violations, score
#            and trend) that never writes or auto-accepts, the review dialog's
#            baseline status and the claim/job feedback message.

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path);
use Digest::SHA qw(sha256_hex);
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use FindBin;
use JSON::PP ();
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
my $script = "$root/scripts/charm_baseline.pl";
my $seed = "$root/qa/ui/charm_baseline.json";

require JawnOS::Domain::Loader;
ok(-f $script, 'scripts/charm_baseline.pl exists');
is(system($^X, '-c', $script), 0, 'the baseline CLI compiles');

for my $sub (qw(charm_finding_fingerprint charm_baseline_date_valid charm_baseline_entry_validate
	charm_baseline_validate_doc charm_baseline_upsert charm_baseline_compare)) {
	ok(subs::provides($sub), "the loader maps $sub");
}

sub decode_file {
	my ($path) = @_;
	my $raw = read_file($path);
	return JSON::PP->new->utf8->decode($raw);
}

sub run_cli {
	my (@args) = @_;
	my $cmd = join(' ', $^X, $script, map { "'$_'" } @args);
	my $out = `$cmd 2>&1`;
	return ($? >> 8, $out);
}

sub entry {
	my (%p) = @_;
	my %e = (
		route => '/manager', rule => 'visual_flat_palette', count => 1,
		evidence => 'all grey', accepted_reason => 'old baseline finding',
		owner => 'owner', expires => '2027-01-31',
		first_seen => '2026-12-01', updated => '2026-12-01',
		%p,
	);
	$e{'fingerprint'} = subs::charm_finding_fingerprint(\%e) unless length($e{'fingerprint'} // '');
	return \%e;
}

# --- the seed baseline is explicit and empty ---------------------------------
my $seed_doc = decode_file($seed);
is(ref $seed_doc, 'HASH', 'the seed baseline is a JSON object');
is($seed_doc->{'version'}, 1, 'the seed baseline is version 1');
is_deeply($seed_doc->{'entries'}, [], 'the seed accepts no violations yet');
is_deeply(subs::charm_baseline_validate_doc($seed_doc), [], 'the seed baseline validates');

# --- the fingerprint and entry validation ------------------------------------
is(subs::charm_finding_fingerprint({ route => '/manager', rule => 'copy_help_bloat' }),
	subs::charm_finding_fingerprint({ route => ' /manager ', rule => 'copy_help_bloat ' }),
	'the fingerprint ignores surrounding whitespace');
isnt(subs::charm_finding_fingerprint({ route => '/manager', rule => 'copy_help_bloat' }),
	subs::charm_finding_fingerprint({ route => '/manager/notes', rule => 'copy_help_bloat' }),
	'a different route is a different fingerprint');
isnt(subs::charm_finding_fingerprint({ route => '/manager', rule => 'copy_help_bloat' }),
	subs::charm_finding_fingerprint({ route => '/manager', rule => 'visual_flat_palette' }),
	'a different rule is a different fingerprint');
ok(subs::charm_baseline_date_valid('2027-01-31'), 'a real date is valid');
ok(!subs::charm_baseline_date_valid('2027-02-31'), 'an impossible date is refused');
ok(!subs::charm_baseline_date_valid('next week'), 'a non-date is refused');

my $errs = subs::charm_baseline_entry_validate(entry(accepted_reason => '   '));
ok(grep({ /accepted reason/ } @$errs), 'a blank accepted reason is refused');
$errs = subs::charm_baseline_entry_validate(entry(expires => '', owner => ''));
ok(grep({ /permanent baseline entry needs owner context/ } @$errs),
	'a permanent entry without owner context is refused');
$errs = subs::charm_baseline_entry_validate(entry(expires => '2027-02-31'));
ok(grep({ /expires must be a YYYY-MM-DD/ } @$errs), 'a bad expiry is refused');
$errs = subs::charm_baseline_entry_validate(entry(evidence => ''));
ok(grep({ /needs evidence/ } @$errs), 'an entry without evidence is refused');
$errs = subs::charm_baseline_entry_validate(entry(fingerprint => 'deadbeef'));
ok(grep({ /fingerprint does not match/ } @$errs), 'a mismatched fingerprint is refused');

# --- upsert add/update behavior, preserving first_seen -----------------------
my $doc = { version => 1, entries => [] };
my $add = subs::charm_baseline_upsert($doc,
	entry(route => '/manager/notes', rule => 'copy_help_bloat', count => 3,
		accepted_reason => 'legacy help', expires => '2027-01-31',
		first_seen => '', updated => ''),
	today => '2026-12-25');
ok($add->{'ok'}, 'a valid entry is added');
is($add->{'action'}, 'added', 'as an added action');
is($add->{'entry'}{'first_seen'}, '2026-12-25', 'first_seen defaults to today');
is($add->{'entry'}{'fingerprint'},
	subs::charm_finding_fingerprint({ route => '/manager/notes', rule => 'copy_help_bloat' }),
	'and carries the computed fingerprint');
my $update = subs::charm_baseline_upsert($add->{'doc'},
	entry(route => '/manager/notes', rule => 'copy_help_bloat', count => 2,
		accepted_reason => 'help shortened', expires => '2027-02-28',
		first_seen => '', updated => ''),
	today => '2026-12-28');
ok($update->{'ok'}, 'the same route/rule updates in place');
is($update->{'action'}, 'updated', 'as an updated action');
is(scalar @{ $update->{'doc'}{'entries'} }, 1, 'without adding a duplicate row');
is($update->{'entry'}{'first_seen'}, '2026-12-25', 'the original first_seen is preserved');
is($update->{'entry'}{'count'}, 2, 'the count is updated');
is($update->{'entry'}{'accepted_reason'}, 'help shortened', 'the reason is updated');
is($update->{'entry'}{'updated'}, '2026-12-28', 'and updated names the update day');

# --- document validation -------------------------------------------------------
my $bad_doc = { version => 1, entries => [ entry(accepted_reason => '' ), entry() ] };
my $doc_errs = subs::charm_baseline_validate_doc($bad_doc);
ok(grep({ /accepted reason/ } @$doc_errs), 'validate_doc catches a blank reason');
my $dup_doc = { version => 1, entries => [ entry(), entry() ] };
ok(grep({ /duplicates fingerprint/ } @{ subs::charm_baseline_validate_doc($dup_doc) }),
	'validate_doc catches duplicate fingerprints');
ok(grep({ /version must be 1/ } @{ subs::charm_baseline_validate_doc({ entries => [] }) }),
	'validate_doc requires version 1');

# --- the comparator: new, accepted_baseline, fixed, expired -----------------
my $base_doc = {
	version => 1,
	entries => [
		entry(route => '/manager', rule => 'visual_flat_palette', count => 2,
			accepted_reason => 'old palette before accent pass', expires => '2027-01-31'),
		entry(route => '/manager/old', rule => 'copy_help_bloat', count => 1,
			accepted_reason => 'old help that was rewritten', expires => '2027-01-31'),
		entry(route => '/manager/legacy', rule => 'overflow', count => 1,
			accepted_reason => 'expired acceptance', expires => '2026-12-01'),
	],
};
my $before = JSON::PP->new->canonical->encode($base_doc);
my $report = subs::charm_baseline_compare($base_doc, [
	{ route => '/manager', rule => 'visual_flat_palette', count => 3, detail => 'grey page' },
	{ route => '/manager/notes', rule => 'copy_help_bloat', count => 1, detail => 'long help' },
	{ route => '/manager/legacy', rule => 'overflow', count => 1, detail => 'wide page' },
], today => '2026-12-25');
is(JSON::PP->new->canonical->encode($base_doc), $before,
	'the comparator never mutates the baseline');
ok($report->{'advisory'}, 'the comparator report is advisory');

my %new_by = map { (($_->{'route'} . ' ' . $_->{'rule'}) => $_) } @{ $report->{'new'} };
is($new_by{'/manager/notes copy_help_bloat'}{'count'}, 1, 'an unbasketed finding is new');
is($new_by{'/manager visual_flat_palette'}{'count'}, 1, 'the excess above the baseline count is new');
is($new_by{'/manager visual_flat_palette'}{'baseline_status'}, 'excess', 'the excess row says so');
is($new_by{'/manager/legacy overflow'}{'count'}, 1, 'a finding over an expired entry is new');
is($new_by{'/manager/legacy overflow'}{'expired'}, JSON::PP::true, 'and is marked expired');
is($new_by{'/manager/legacy overflow'}{'baseline_status'}, 'expired', 'with the expired status');
is($report->{'new_count'}, 3, 'three new violations');

my ($accepted) = @{ $report->{'accepted'} };
is($accepted->{'route'}, '/manager', 'the covered baseline finding is accepted');
is($accepted->{'rule'}, 'visual_flat_palette', 'with its rule');
is($accepted->{'count'}, 2, 'only the covered two are accepted');
is($accepted->{'accepted_reason'}, 'old palette before accent pass', 'the accepted reason travels with it');
is($accepted->{'expires'}, '2027-01-31', 'and so does the expiry');
is($accepted->{'baseline_status'}, 'accepted', 'with the accepted status');
is($report->{'accepted_count'}, 2, 'two accepted baseline violations');

my ($fixed) = @{ $report->{'fixed'} };
is($fixed->{'route'}, '/manager/old', 'a gone baseline finding is fixed');
is($fixed->{'rule'}, 'copy_help_bloat', 'named by route and rule');
is($fixed->{'count'}, 1, 'with the fixed count');
is($fixed->{'baseline_status'}, 'fixed', 'and the fixed status');
is($report->{'fixed_count'}, 1, 'one fixed variant');
is(scalar @{ $report->{'expired'} }, 1, 'one expired baseline entry is listed');
is($report->{'expired'}[0],
	subs::charm_finding_fingerprint({ route => '/manager/legacy', rule => 'overflow' }),
	'by its fingerprint');
is($report->{'charm_violations'}, 5, 'current charm violations total the findings');
is($report->{'accepted_count'} + $report->{'new_count'}, $report->{'charm_violations'},
	'accepted and new add up to the current violations');
is($report->{'baseline_count'}, 3, 'the baseline count includes only unexpired entries');
is($report->{'trend'}{'baseline'}, 3, 'the trend starts from the unexpired baseline');
is($report->{'trend'}{'current'}, 5, 'and ends at current violations');
is($report->{'trend'}{'delta'}, 2, 'with the delta');
is($report->{'trend'}{'direction'}, 'up', 'and a direction');
is($report->{'score'}, 66, 'score is 100 - 10 * new - 2 * accepted');
like($report->{'score_formula'}, qr/100 - 10 \* new_count - 2 \* accepted_count/, 'with its formula');

# --- CLI add/update/check/list/compare and never auto-accept -----------------
my $dir = tempdir(CLEANUP => 1);
my $b = "$dir/baseline.json";
write_file($b, JSON::PP->new->utf8->encode({ version => 1, entries => [] }));

my ($rc, $out) = run_cli('add', '--baseline', $b, '--route', '/manager/notes',
	'--rule', 'copy_help_bloat', '--count', '3', '--evidence', 'four paragraphs per input',
	'--reason', 'legacy help needs a rewrite', '--owner', 'owner', '--expires', '2027-01-31',
	'--today', '2026-12-25', '--json');
is($rc, 0, 'add exits 0 for a reviewed entry');
my $added = eval { JSON::PP->new->utf8->decode($out) };
is($added->{'action'}, 'added', 'add reports the action');
is($added->{'entry'}{'first_seen'}, '2026-12-25', 'add stamps first_seen');
is($added->{'entry'}{'fingerprint'},
	subs::charm_finding_fingerprint({ route => '/manager/notes', rule => 'copy_help_bloat' }),
	'add stores the fingerprint');

my $before_bad = read_file($b);
($rc, $out) = run_cli('add', '--baseline', $b, '--route', '/manager/other', '--rule', 'x',
	'--count', '1', '--evidence', 'e', '--reason', '   ', '--owner', 'owner', '--expires', '2027-01-31',
	'--today', '2026-12-25', '--json');
is($rc, 1, 'add refuses a blank reason');
like($out, qr/accepted reason/, 'naming the missing reason');
is(read_file($b), $before_bad, 'and leaves the baseline file untouched');

($rc, $out) = run_cli('add', '--baseline', $b, '--route', '/manager/other', '--rule', 'x',
	'--count', '1', '--evidence', 'e', '--reason', 'ok', '--expires', '', '--owner', '',
	'--today', '2026-12-25', '--json');
is($rc, 1, 'add refuses a permanent entry without owner context');

($rc, $out) = run_cli('update', '--baseline', $b, '--route', '/manager/notes',
	'--rule', 'copy_help_bloat', '--count', '2', '--reason', 'shortened to one line',
	'--today', '2026-12-28', '--json');
is($rc, 0, 'update exits 0');
my $upd = eval { JSON::PP->new->utf8->decode($out) };
is($upd->{'action'}, 'updated', 'update reports updated');
is($upd->{'entry'}{'count'}, 2, 'the count changed');
is($upd->{'entry'}{'first_seen'}, '2026-12-25', 'first_seen stayed');
is($upd->{'entry'}{'updated'}, '2026-12-28', 'updated moved');

my $f = "$dir/findings.json";
write_file($f, JSON::PP->new->utf8->encode({ routes => [
	{ route => '/manager/notes', findings => [
		{ rule => 'copy_help_bloat', count => 2, detail => 'two paragraphs' },
		{ rule => 'visual_flat_palette', count => 1, detail => 'all grey' },
	] },
] }));
my $baseline_before_compare = read_file($b);
($rc, $out) = run_cli('compare', '--baseline', $b, '--findings', $f,
	'--today', '2026-12-25', '--json');
is($rc, 0, 'compare exits 0');
my $cmp = eval { JSON::PP->new->utf8->decode($out) };
is($cmp->{'ok'}, 1, 'compare reports ok');
is($cmp->{'accepted_count'}, 2, 'the baseline covers the help bloat');
is($cmp->{'new_count'}, 1, 'the palette finding is new');
is(scalar @{ $cmp->{'accepted'} }, 1, 'one accepted bucket row');
is(scalar @{ $cmp->{'new'} }, 1, 'one new bucket row');
is($cmp->{'fixed_count'}, 0, 'nothing fixed');
is(read_file($b), $baseline_before_compare,
	'compare never writes the baseline and never auto-accepts the new finding');

($rc, $out) = run_cli('compare', '--baseline', $b, '--findings', $f,
	'--today', '2027-02-01', '--json');
is($rc, 0, 'compare over an expired entry exits 0');
my $expired_cmp = eval { JSON::PP->new->utf8->decode($out) };
is($expired_cmp->{'accepted_count'}, 0, 'an expired baseline accepts nothing');
is($expired_cmp->{'new_count'}, 3, 'both current findings are new');
is(scalar @{ $expired_cmp->{'expired'} }, 1, 'the expired entry is listed');

($rc, $out) = run_cli('list', '--baseline', $b, '--today', '2026-12-25', '--json');
is($rc, 0, 'list exits 0');
my $listed = eval { JSON::PP->new->utf8->decode($out) };
is($listed->{'entries'}[0]{'expired'}, JSON::PP::false, 'a live entry is not expired');
($rc, $out) = run_cli('check', '--baseline', $b, '--json');
is($rc, 0, 'check passes a valid baseline');
($rc, $out) = run_cli('check', '--baseline', $seed, '--json');
is($rc, 0, 'check passes the seed baseline');
write_file("$dir/bad.json", JSON::PP->new->utf8->encode({ version => 1,
	entries => [ { route => '/x', rule => 'y', count => 1, evidence => 'e', accepted_reason => '', expires => '2027-01-01' } ] }));
($rc, $out) = run_cli('check', '--baseline', "$dir/bad.json", '--json');
is($rc, 1, 'check fails a blank reason baseline');

# --- review dialog and claim/job feedback carry the baseline status ----------
my $js = read_file("$root/public/js/manager/charm_review.js");
like($js, qr/charm_review_baseline/, 'the review dialog renders a baseline block');
like($js, qr/data-baseline-status=/, 'and tags the form with the baseline status');
like($js, qr/Accepted baseline/, 'naming an accepted baseline');
like($js, qr/Baseline expired/, 'an expired baseline');
like($js, qr/New finding/, 'and a new finding');
like($js, qr/baseline_status: form\.find\('\[name=baseline_status\]'\)\.val\(\)/,
	'the dialog sends the baseline status with feedback');
like($js, qr/baseline_reason/, 'and the accepted reason');
like($js, qr/baseline_expires/, 'and the expiry');

my $controller = read_file("$root/lib/JawnOS/Controller/manager_intelligence.pm");
like($controller, qr/baseline_status baseline_reason baseline_expires baseline_count/,
	'the feedback route accepts the baseline status fields');
like($controller, qr/baseline_status baseline_reason baseline_expires\b/,
	'and the notify route carries them too');

my ($fhash, $ferrs) = subs::charm_feedback_validate(
	to => '00000020', assessment => 'not_charm', rule => 'visual_flat_palette',
	route => '/manager', reason => 'Still grey.',
	baseline_status => 'accepted', baseline_reason => 'old palette before accent pass',
	baseline_expires => '2027-01-31', baseline_count => '2',
);
is_deeply($ferrs, [], 'feedback with baseline context validates');
is($fhash->{'baseline_status'}, 'accepted', 'the baseline status is kept');
my $msg = subs::charm_feedback_message_text($fhash);
like($msg, qr/Baseline: accepted \(expires 2027-01-31\) \(count 2\)/,
	'the feedback message carries the status, expiry and count');
like($msg, qr/Baseline reason: old palette before accent pass/,
	'and the accepted reason');

my (@sent_payload);
my $nr = subs::charm_review_notify({
	rule => 'visual_flat_palette', route => '/manager', detail => 'all grey',
	baseline_status => 'accepted', baseline_reason => 'old palette', baseline_expires => '2027-01-31',
}, sender => sub { push @sent_payload, $_[1]; return 1; });
is($nr->{'ok'}, 1, 'a notification with baseline context is sent');
is($sent_payload[0]{'charm_review'}{'baseline_status'}, 'accepted', 'the frame carries the baseline status');
is($sent_payload[0]{'charm_review'}{'baseline_expires'}, '2027-01-31', 'and its expiry');

# --- docs keep the baseline/comparator contract ------------------------------
my $notes = read_file("$root/qa/ui/NOTES.md");
like($notes, qr/scripts\/charm_baseline\.pl/, 'NOTES names the baseline script');
like($notes, qr/never auto-accept/i, 'NOTES says new findings are never auto-accepted');
like($notes, qr/accepted_baseline/, 'and names the comparator statuses');
like($notes, qr/score = 100 - 10/, 'and the score formula');
like(read_file("$root/docs/ferwerda-charm-roadmap.md"), qr/Slice 5/,
	'the roadmap records Slice 5');

done_testing();
