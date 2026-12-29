#!/usr/bin/perl
# tests-for: scripts/agent_jobs.pl scripts/agent_claim.pl lib/JawnOS/Domain/ClaimMessages.pm scripts/roadmap_slices.pl
# covers:    board text encoding (UTF-8 argv must not double-encode into
#            mojibake, stored mojibake reads repaired and repair-encoding
#            rewrites it), and estimate/actual/ETA calibration on jobs
#            (parse, record on complete, median actual/estimate factor,
#            suggested ETAs and a roadmap's remaining ETA)

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path getcwd);
use File::Path qw(make_path);
use File::Slurp qw(write_file read_file);
use File::Temp qw(tempdir);
use FindBin;
use IPC::Open3 qw(open3);
use JSON::PP ();
use Symbol qw(gensym);
use Test::More;

my $root         = abs_path("$FindBin::Bin/..");
my $jobs_script  = "$root/scripts/agent_jobs.pl";
my $claim_script = "$root/scripts/agent_claim.pl";
my $JSON         = JSON::PP->new->utf8;

sub sh {
	delete local $ENV{'GIT_DIR'};
	delete local $ENV{'GIT_WORK_TREE'};
	delete local $ENV{'GIT_INDEX_FILE'};
	delete local $ENV{'GIT_OBJECT_DIRECTORY'};
	delete local $ENV{'GIT_COMMON_DIR'};
	delete local $ENV{'JAWNOS_CLAIM_TTL'};
	delete local $ENV{'JAWNOS_AGENT'};
	my @cmd = @_;
	my $err = gensym;
	my ($in, $out);
	my $pid = open3($in, $out, $err, @cmd);
	close $in;
	local $/;
	my $o = <$out> // '';
	my $e = <$err> // '';
	waitpid($pid, 0);
	return ($? >> 8, $o . $e);
}

sub perl_cmd {
	my ($dir, $script, @args) = @_;
	my $cwd = getcwd();
	chdir $dir or die "chdir $dir: $!";
	my ($code, $out) = sh($^X, $script, @args);
	chdir $cwd or die "chdir back to $cwd: $!";
	return ($code, $out);
}

sub job_cmd   { my ($dir, @args) = @_; perl_cmd($dir, $jobs_script, @args); }
sub claim_cmd { my ($dir, @args) = @_; perl_cmd($dir, $claim_script, @args); }

sub decode_json {
	my ($text) = @_;
	return $JSON->decode($text);
}

sub json_file {
	my ($path) = @_;
	my $text = read_file($path);
	return decode_json($text);
}

sub write_job_file {
	my ($dir, $id, $job) = @_;
	$job->{'id'} = $id;
	write_file("$dir/$id.json", $JSON->encode($job));
}

my $dir  = tempdir(CLEANUP => 1);
my $repo = "$dir/repo";
make_path($repo);
$repo = abs_path($repo);

my ($rc) = sh('git', 'init', '-q', '-b', 'working', $repo);
is($rc, 0, 'fixture repo initialised');
sh('git', '-C', $repo, 'config', 'user.email', '[PII_EMAIL_ADDRESS]');
sh('git', '-C', $repo, 'config', 'user.name', 'eta test');
write_file("$repo/README", "base\n");
sh('git', '-C', $repo, 'add', '.');
sh('git', '-C', $repo, 'commit', '-q', '-m', 'base');

my $claims_dir = "$repo/.git/agent-claims";
my $jobs_dir   = "$claims_dir/jobs";
make_path($jobs_dir);
make_path("$claims_dir/messages");

my $em = "\x{2014}";
my $sect = "\x{A7}";
my $good_title = "jawnql $em sealed ${sect}1 caf\x{E9}";
my $bad_title  = "Legacy " . chr(0xE2) . chr(0x20AC) . chr(0x201D) . " broken " . chr(0xC2) . chr(0xA7) . "2";
my $fixed_title = "Legacy $em broken ${sect}2";
my $bad_ctrl = "Dash " . chr(0xE2) . chr(0x80) . chr(0x94) . " here";
my $fixed_ctrl = "Dash $em here";
my $now = time;

# --- argv text is stored as characters, not double-encoded mojibake -----
my ($code, $out) = job_cmd($repo, 'post', '--json', '--agent', 'tester',
	'--title', $good_title, '--body', "body $em text", '--label', 'slice', '--estimate', '2h');
is($code, 0, 'post with unicode title and estimate works') or diag($out);
my $posted = decode_json($out);
is($posted->{'job'}{'title'}, $good_title, 'title round-trips through argv and JSON');
is($posted->{'job'}{'estimate_s'}, 7200, 'estimate 2h stored as seconds');
my $stored = json_file("$jobs_dir/$posted->{'job'}{'id'}.json");
is($stored->{'title'}, $good_title, 'stored title is the real text, not mojibake');
is($stored->{'body'}, "body $em text", 'stored body is the real text');

# --- estimate parsing ------------------------------------------------------
($code, $out) = job_cmd($repo, 'post', '--json', '--agent', 'tester',
	'--title', 'range estimate', '--estimate', '5-7d');
is(decode_json($out)->{'job'}{'estimate_s'}, 6 * 86400, 'range 5-7d takes its midpoint');
($code, $out) = job_cmd($repo, 'post', '--json', '--agent', 'tester',
	'--title', 'combined estimate', '--estimate', '1w2d');
is(decode_json($out)->{'job'}{'estimate_s'}, 9 * 86400, 'combined 1w2d parses');
($code, $out) = job_cmd($repo, 'post', '--json', '--agent', 'tester',
	'--title', 'bad estimate', '--estimate', 'soon');
isnt($code, 0, 'an unparsable estimate is refused');

# --- actual_s recorded on complete -----------------------------------------
my $timed_id = $posted->{'job'}{'id'};
($code, $out) = job_cmd($repo, 'take', '--json', '--agent', 'tester', '--id', $timed_id);
is($code, 0, 'take sets the claim clock') or diag($out);
my $timed = json_file("$jobs_dir/$timed_id.json");
$timed->{'claimed_at'} = $now - 5400;
$timed->{'first_claimed_at'} = $now - 20000;
write_job_file($jobs_dir, $timed_id, $timed);
($code, $out) = job_cmd($repo, 'complete', '--json', '--agent', 'tester', '--id', $timed_id);
is($code, 0, 'complete works') or diag($out);
my $done_job = json_file("$jobs_dir/$timed_id.json");
ok($done_job->{'actual_s'} >= 20000 && $done_job->{'actual_s'} < 20000 + 120,
	'actual_s measures from the first claim, not a later re-take') or diag("actual_s=$done_job->{'actual_s'}");

# --- calibration samples: ratios 2.0 and 1.5 beside the timed job (~0.75) --
write_job_file($jobs_dir, '00000090', {
	title => 'sample two', labels => ['slice'], paths => [], status => 'done',
	estimate_s => 3600, claimed_at => $now - 7200, completed_at => $now, created_at => $now - 9000,
	created_by => 'tester',
});
write_job_file($jobs_dir, '00000091', {
	title => 'sample three', labels => ['slice'], paths => [], status => 'done',
	estimate_s => 7200, claimed_at => $now - 10800, completed_at => $now, created_at => $now - 12000,
	created_by => 'tester',
});

# A poisoned sample: claimed moments before completing, ratio ~0.008.
# It must not enter the calibration (or drag the factor toward zero).
write_job_file($jobs_dir, '00000089', {
	title => 'poison sample', labels => ['slice'], paths => [], status => 'done',
	estimate_s => 7200, claimed_at => $now - 60, completed_at => $now, created_at => $now - 9000,
	created_by => 'tester',
});

# --- roadmap ETA rolls up its open slices ----------------------------------
($code, $out) = job_cmd($repo, 'post', '--json', '--agent', 'tester',
	'--title', 'a roadmap', '--label', 'roadmap');
my $roadmap_id = decode_json($out)->{'job'}{'id'};
($code, $out) = job_cmd($repo, 'post', '--json', '--agent', 'tester',
	'--title', 'a slice', '--label', 'slice', '--parent', $roadmap_id, '--estimate', '4h');
my $slice_id = decode_json($out)->{'job'}{'id'};

($code, $out) = job_cmd($repo, 'eta', '--json');
is($code, 0, 'eta --json works') or diag($out);
my $eta = decode_json($out);
is($eta->{'calibration'}{'samples'}, 3, 'calibration counts the three done samples (poison excluded)');
is($eta->{'calibration'}{'factor'}, 2, 'median actual/estimate is the learned factor');
is($eta->{'calibration'}{'by_label'}{'slice'}{'factor'}, 2, 'per-label factor agrees');
my ($slice_eta) = grep { $_->{'id'} eq $slice_id } @{ $eta->{'jobs'} };
is($slice_eta->{'eta_suggested_s'}, 28800, 'suggested ETA is estimate times the factor');
is($slice_eta->{'eta_factor_source'}, 'label:slice', 'factor source names the cohort');

($code, $out) = job_cmd($repo, 'eta', '--json', '--id', $roadmap_id);
my $road_eta = decode_json($out);
is($road_eta->{'job'}{'eta_remaining_s'}, 28800, 'roadmap remaining ETA sums its slices');

($code, $out) = job_cmd($repo, 'list', '--json', '--status', 'all');
my $list = decode_json($out);
is($list->{'calibration'}{'factor'}, 2, 'list --json carries the calibration');
my ($listed_slice) = grep { $_->{'id'} eq $slice_id } @{ $list->{'jobs'} };
is($listed_slice->{'eta_suggested_s'}, 28800, 'list jobs carry suggested ETAs');

($code, $out) = job_cmd($repo, 'tree', '--json', '--id', $roadmap_id);
my $tree = decode_json($out);
is($tree->{'job'}{'eta_remaining_s'}, 28800, 'tree root carries the remaining ETA');

# --- stored mojibake reads repaired; repair-encoding rewrites it -----------
write_job_file($jobs_dir, '00000092', {
	title => $bad_title, labels => [], paths => [], status => 'open', created_at => $now,
	created_by => 'tester',
});
write_job_file($jobs_dir, '00000093', {
	title => $bad_ctrl, labels => [], paths => [], status => 'open', created_at => $now,
	created_by => 'tester',
});
($code, $out) = job_cmd($repo, 'list', '--json', '--status', 'open');
is($code, 0, 'list works over legacy mojibake') or diag($out);
unlike($out, qr/Wide character in print/, 'job list prints wide titles without a wide-character warning');
my $hout;
($code, $hout) = job_cmd($repo, 'list', '--status', 'open');
is($code, 0, 'human job list works over wide text') or diag($hout);
unlike($hout, qr/Wide character in print/, 'human job list prints wide titles without a wide-character warning');
my ($legacy) = grep { $_->{'id'} eq '00000092' } @{ decode_json($out)->{'jobs'} };
is($legacy->{'title'}, $fixed_title, 'list output repairs the stored mojibake');
my ($legacy_ctrl) = grep { $_->{'id'} eq '00000093' } @{ decode_json($out)->{'jobs'} };
is($legacy_ctrl->{'title'}, $fixed_ctrl, 'list output repairs Latin-1-control mojibake');

($code, $out) = job_cmd($repo, 'repair-encoding', '--json');
is($code, 0, 'repair-encoding works') or diag($out);
is(json_file("$jobs_dir/00000092.json")->{'title'}, $fixed_title, 'repair rewrites the stored file');
is(json_file("$jobs_dir/00000093.json")->{'title'}, $fixed_ctrl, 'repair rewrites Latin-1-control mojibake');
is(json_file("$jobs_dir/$timed_id.json")->{'title'}, $good_title, 'correctly stored text is untouched');

# --- claims and messages: same encoding story ------------------------------
($code, $out) = claim_cmd($repo, 'claim', '--json', '--agent', 'tester',
	'--goal', "goal $em work", '--paths', 't/zz-eta-fixture.t');
is($code, 0, 'claim with unicode goal works') or diag($out);
my $claim = decode_json($out);
my $claim_id = $claim->{'claim'}{'id'} // $claim->{'id'};
ok(length($claim_id), 'claim id returned') or diag($out);

($code, $out) = claim_cmd($repo, 'message', '--json', '--agent', 'tester',
	'--to', $claim_id, '--text', "note $em here");
is($code, 0, 'message with unicode text works') or diag($out);
my $msg = decode_json($out);
my $msg_id = $msg->{'message'}{'id'} // $msg->{'id'} // $msg->{'note'}{'id'};
my $msg_file = "$claims_dir/messages/$msg_id.json";
is(json_file($msg_file)->{'text'}, "note $em here", 'stored message text is not mojibake');

# Legacy mojibake in a claim goal and a message body.
write_job_file($claims_dir, '00000077', {
	id => '00000077', agent => 'tester', task => 'legacy', goal => $bad_title,
	paths => [], worktree => $repo, branch => 'working',
	started => $now, updated => $now,
});
write_job_file("$claims_dir/messages", '00000088', {
	id => '00000088', from => 'tester', to => 'tester', text => $bad_title,
	priority => 'normal', created_at => $now,
});

($code, $out) = claim_cmd($repo, 'list', '--json', '--agent', 'tester');
is($code, 0, 'claim list works over legacy mojibake') or diag($out);
unlike($out, qr/Wide character in print/, 'claim list prints wide goals without a wide-character warning');
my $board = decode_json($out);
my @goals = map { $_->{'goal'} } grep { ref $_ eq 'HASH' }
	@{ (ref $board->{'active'} eq 'ARRAY') ? $board->{'active'} : [] },
	@{ (ref $board->{'claims'} eq 'ARRAY') ? $board->{'claims'} : [] };
ok((grep { $_ eq $fixed_title } @goals), 'claim list output repairs the mojibake goal')
	or diag('goals: ' . join(' | ', @goals));

($code, $out) = claim_cmd($repo, 'inbox', '--json', '--agent', 'tester', '--all');
is($code, 0, 'inbox works over legacy mojibake') or diag($out);
my $inbox = decode_json($out);
my @texts = map { $_->{'text'} } grep { ref $_ eq 'HASH' } @{ (ref $inbox->{'messages'} eq 'ARRAY') ? $inbox->{'messages'} : [] };
ok((grep { $_ eq $fixed_title } @texts), 'inbox output repairs the mojibake message')
	or diag('texts: ' . join(' | ', @texts));

($code, $out) = claim_cmd($repo, 'repair-encoding', '--json');
is($code, 0, 'claim repair-encoding works') or diag($out);
is(json_file("$claims_dir/00000077.json")->{'goal'}, $fixed_title, 'claim file rewritten clean');
is(json_file("$claims_dir/messages/00000088.json")->{'text'}, $fixed_title, 'message file rewritten clean');
is(json_file("$claims_dir/$claim_id.json")->{'goal'}, "goal $em work", 'correct claim goal untouched');

# --- the notification reader repairs too ------------------------------------
my $ok_require = eval { require "$root/lib/JawnOS/Domain/ClaimMessages.pm"; 1 };
ok($ok_require, 'ClaimMessages loads standalone') or diag($@);
if ($ok_require) {
	is(&subs::claim_message_fix_mojibake($bad_title), $fixed_title, 'mojibake repair is exact');
	is(&subs::claim_message_fix_mojibake($bad_ctrl), $fixed_ctrl, 'Latin-1-control mojibake repair is exact');
	is(&subs::claim_message_fix_mojibake($good_title), $good_title, 'correct text is left alone');
	my $legacy_msg = "$dir/legacy_message.json";
	write_file($legacy_msg, $JSON->encode({ id => '88', text => $bad_title }));
	my $read = &subs::claim_message_read_cached($legacy_msg);
	is($read->{'text'}, $fixed_title, 'cached message read repairs stored mojibake');
}

# --- the board build itself survives Unicode text ---------------------------
# The signature digest used to die ("Wide character in subroutine entry")
# on a character string, taking the whole board down with it.
subs::preload(qw(intelligence_claim_board));
my $built = eval {
	&subs::intelligence_claim_board(raw => {
		ok => 1, ttl => 43200, claims => [{
			id => '00000001', agent => 'tester', task => 't', goal => $bad_title,
			paths => [], worktree => $repo, started => $now, updated => $now,
		}], jobs => [{
			id => '00000002', title => $good_title, status => 'open', labels => [], paths => [],
		}],
	});
};
ok(!$@, 'board build does not die on wide characters') or diag($@);
if ($built) {
	is($built->{'ok'}, 1, 'built board is ok');
	ok(length($built->{'signature'} // ''), 'built board carries a signature');
	is($built->{'active'}[0]{'goal'}, $fixed_title, 'board goal text is repaired');
	is($built->{'jobs'}[0]{'title'}, $good_title, 'board job title keeps its Unicode');
}

done_testing();
