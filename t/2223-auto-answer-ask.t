#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/Coding2.pm lib/JawnOS/Domain/Coding.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/Intelligence.pm perl/gb/03_engines_and_tools.pl perl/gb/coding_tools.jawncode perl/gb/coding_tools_generated.pl perl/help/topics_apps.pl docs/agent-teams.md
# covers:    auto-answer for coding ask questions: a standing rule, the asking
#            agent's recommendation or the oracle settles a routine question
#            without a notification; an unsettled or oracle-vetoed question
#            waits for the person; continuous Play starts no new agent while a
#            job is paused on a question.
#
# suite: fresh-perl
use strict;
use warnings;
use utf8;

use Cwd qw(abs_path);
use File::Slurp qw(read_file);
use FindBin;
use lib "$FindBin::Bin/../lib";
use Test::More;
use JSON::PP ();
use JSON::PP ();

my $root = abs_path("$FindBin::Bin/..");
chdir $root or die "cannot chdir to $root: $!";
require JawnOS::Domain::Coding;
require JawnOS::Domain::Loader;
no warnings 'redefine';

my @OPTS = (
	{ key => 'working', label => 'working' },
	{ key => 'main', label => 'main' },
);

# ---- the recommendation decides a routine question --------------------------
my $a = subs::coding_ask_auto_answer('slice-1', 'Which branch should I land into?', \@OPTS, 'working');
is(ref $a, 'HASH', 'a recommendation auto-answers a routine question') or diag('no auto answer');
is($a->{key}, 'working', 'the recommendation is the chosen key');
like($a->{why} // '', qr/recommendation/, 'the reason names the recommendation');

my $none = subs::coding_ask_auto_answer('slice-1', 'Which branch?', \@OPTS, '');
is($none, undef, 'no recommendation and no rule leaves the question for the person');
my $bad = subs::coding_ask_auto_answer('slice-1', 'Which branch?', \@OPTS, 'not-an-option');
is($bad, undef, 'an unoffered recommendation is ignored');

# ---- the oracle turns a sacred/risky answer away ----------------------------
my $veto = subs::coding_ask_auto_answer('slice-1', 'Which main branch should I force-push?', \@OPTS, 'main');
is($veto, undef, 'the oracle vetoes a recommendation about main / force-push');
my $money = subs::coding_ask_auto_answer('slice-1', 'Should I refund the payment?', \@OPTS, 'working');
is($money, undef, 'the oracle vetoes a money decision');

# A caller may supply the oracle seam: ok true allows, false vetoes.
my $ok_call = subs::coding_ask_auto_answer('slice-1', 'Which branch?', \@OPTS, 'working', oracle_call => sub { { ok => 1 } });
is(ref $ok_call, 'HASH', 'the oracle seam allowing auto-answers');
my $no_call = subs::coding_ask_auto_answer('slice-1', 'Which branch?', \@OPTS, 'working', oracle_call => sub { { ok => 0, why => 'too close to call' } });
is($no_call, undef, 'the oracle seam vetoing leaves the question for the person');

# ---- a standing rule beats the recommendation -------------------------------
{
	local *subs::setting_grabber = sub {
		my ($o) = @_;
		return JSON::PP::encode_json([ { match => ['land into'], answer => 'main', why => 'always land into main' } ])
			if ref $o eq 'HASH' && ($o->{setting} // '') eq 'coding_ask_rules';
		return '';
	};
	local *subs::setting_setter = sub { 1 };
	local *subs::guide_rules_read = sub { [] };
	my $r = subs::coding_ask_auto_answer('slice-1', 'Which branch should I land into?', \@OPTS, 'working');
	is(ref $r, 'HASH', 'a standing rule auto-answers') or diag('no rule answer');
	is($r->{key}, 'main', 'the standing rule wins over the recommendation');
	like($r->{why} // '', qr/standing rule/, 'the reason names the standing rule');
	my $miss = subs::coding_ask_auto_answer('slice-1', 'Which color?', \@OPTS, '');
	is($miss, undef, 'a question matching no rule is left for the person');
}

# ---- a guide rule naming "answer <key>" is a standing rule too --------------
{
	local *subs::setting_grabber = sub { '' };
	local *subs::guide_rules_read = sub {
		[ { match => ['land into'], rule => 'For land questions answer main', app => '', when => '' } ]
	};
	my $g = subs::coding_ask_auto_answer('slice-1', 'Which branch should I land into?', \@OPTS, '');
	is(ref $g, 'HASH', 'a guide rule naming the answer is a standing rule');
	is($g->{key}, 'main', 'the guide rule answer is taken');
}

# ---- coding_await_choice auto-answers without a notification ----------------
{
	my @notified;
	my $saved;
	local *subs::rightNow = sub { 1000 };
	local *subs::coding_run_state_load = sub { { state => 'active', steps => [] } };
	local *subs::coding_run_state_save = sub { my ($id, $s) = @_; $saved = { %{$s} }; 1 };
	local *subs::coding_run_push = sub { 1 };
	local *subs::coding_verdict_set = sub { 1 };
	local *subs::coding_verdict_take = sub { '' };
	local *subs::coding_await_resume = sub { my ($id, $c) = @_; $saved->{'resumed'} = $c; 1 };
	local *subs::notification_sender = sub { push @notified, $_[0]; 1 };
	local *subs::notification_event_uuid = sub { 'notevent-' . ('a' x 32) };
	local *subs::setting_setter = sub { 1 };
	local *subs::setting_grabber = sub { '' };
	local *subs::guide_rules_read = sub { [] };
	local $subs::coding_approve_poll = 0;
	local $subs::coding_approve_timeout = 30;

	my $ans = subs::coding_await_choice(77, 'slice-77', 'Which branch should I land into?', \@OPTS, undef, undef, 'working');
	is($ans, 'working', 'an auto-answered question returns the recommendation');
	is(scalar(@notified), 0, 'no notification is posted for an auto-answer');
	is($saved->{pending_question}{auto_key}, 'working', 'the run state records the auto answer key');
	like($saved->{pending_question}{auto} // '', qr/recommendation/, 'the run state records why it was answered');
	is($saved->{resumed}, 'slice-77', 'the run resumed on the auto answer');
}

# ---- an oracle-vetoed question still notifies and waits ---------------------
{
	my @notified;
	local *subs::rightNow = sub { 1000 };
	local *subs::coding_run_state_load = sub { { state => 'active', steps => [] } };
	local *subs::coding_run_state_save = sub { 1 };
	local *subs::coding_run_push = sub { 1 };
	local *subs::coding_verdict_set = sub { 1 };
	local *subs::coding_verdict_take = sub { 'choice:working' };
	local *subs::coding_await_resume = sub { 1 };
	local *subs::notification_sender = sub { push @notified, $_[0]; 1 };
	local *subs::notification_event_uuid = sub { 'notevent-' . ('b' x 32) };
	local *subs::setting_setter = sub { 1 };
	local *subs::setting_grabber = sub { '' };
	local *subs::guide_rules_read = sub { [] };
	local $subs::coding_approve_poll = 0;
	local $subs::coding_approve_timeout = 30;
	my $ans = subs::coding_await_choice(78, 'slice-78', 'Should I force-push main?', \@OPTS, undef, undef, 'main');
	is($ans, 'working', 'a vetoed question waits and takes the person answer');
	is(scalar(@notified), 1, 'a vetoed question posts the notification');
}

# ---- continuous Play pauses while a job waits on a question -----------------
{
	use File::Path qw(make_path);
	use File::Temp qw(tempdir);
	my $common = tempdir(CLEANUP => 1);
	make_path("$common/agent-claims/teams", "$common/agent-claims/jobs");
	my $JSON = JSON::PP->new->utf8->canonical;
	for my $n (1 .. 2) {
		my $id = sprintf('%08d', 700 + $n);
		open(my $fh, '>', "$common/agent-claims/jobs/$id.json") or die $!;
		print $fh $JSON->encode({ id => $id, title => "job $n", status => 'open' });
		close $fh;
	}
	my ($t, $e) = subs::agent_team_create($common, id => 'pause', leader => 'lead-p');
	subs::agent_team_add_member($common, 'pause', 'worker-p', role => 'worker');
	subs::intelligence_claim_team_queue('pause', '00000701', common => $common);
	subs::intelligence_claim_team_queue('pause', '00000702', common => $common);
	subs::agent_team_play_set($common, 'pause', active => 1, concurrency => 1, until => time() + 3600, started_at => time());
	subs::agent_team_queue_mark($common, 'pause', '00000701', state => 'started', thread => 'slice-00000701');

	my @started;
	{
		local *subs::coding_run_current = sub {
			my ($conv) = @_;
			return { run => 1, state => 'awaiting_approval', pending_question => { question => 'Which?', options => [ @OPTS ] } }
				if ($conv // '') eq 'slice-00000701';
			return { run => 0, state => 'none' };
		};
		local *subs::coding_run_state_load = sub {
			my ($id) = @_;
			return { state => 'awaiting_approval', pending_question => { question => 'Which?', options => [ @OPTS ] } } if ($id // '') eq '1';
			return {};
		};
		local *subs::intelligence_claim_thread_start = sub { push @started, $_[0]; return { ok => 1, id => $_[0], conversation => 'slice-' . $_[0] } };
		local *subs::agent_team_load = sub { return ({}, '') };
		my $tick = subs::intelligence_team_play_tick(common => $common);
		is(ref $tick, 'HASH', 'the play tick answered') or diag($tick // '');
		is(scalar(@started), 0, 'no new job starts while a job waits on a question');
		is(scalar(@{ $tick->{paused} || [] }), 1, 'the paused team is reported');
		is($tick->{paused}[0]{conversation}, 'slice-00000701', 'the paused conversation is named');
		is(scalar(@{ $tick->{filled} || [] }), 0, 'the team was not refilled');
	}
}

# ---- pins -------------------------------------------------------------------
my $intel = read_file("$root/lib/JawnOS/Domain/Intelligence.pm");
like($intel, qr/sub _team_play_question_wait\b/, 'the play tick has a question-wait check');
like($intel, qr/push \@paused, \{ team => \$tid/, 'a paused team is reported, not refilled');
my $coding2 = read_file("$root/lib/JawnOS/Domain/Coding2.pm");
like($coding2, qr/sub coding_ask_auto_answer\b/, 'Coding2.pm defines coding_ask_auto_answer');
like($coding2, qr/sub coding_ask_oracle\b/, 'Coding2.pm defines coding_ask_oracle');
like($coding2, qr/sub coding_ask_rule_match\b/, 'Coding2.pm defines coding_ask_rule_match');
like($coding2, qr/my \$auto = &coding_ask_auto_answer\(/, 'coding_await_choice consults the auto-answer');
like($coding2, qr/\$action->\{'recommend'\}/, 'the run loop passes the ask recommend key');
my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/coding_ask_auto_answer/, 'Loader maps coding_ask_auto_answer');
like($loader, qr/coding_ask_oracle/, 'Loader maps coding_ask_oracle');
like($loader, qr/_team_play_question_wait/, 'Loader maps _team_play_question_wait');
my $gb = read_file("$root/perl/gb/03_engines_and_tools.pl");
like($gb, qr/"recommend"/, 'the ask tool row names recommend');
my $coding = read_file("$root/lib/JawnOS/Domain/Coding.pm");
like($coding, qr/pending_question =>/, 'the run view carries pending_question');
my $help = read_file("$root/perl/help/topics_apps.pl");
like($help, qr/standing rule|recommend/, 'the help topic mentions the auto-answer rule');
my $docs = read_file("$root/docs/agent-teams.md");
like($docs, qr/coding_ask_auto_answer/, 'docs/agent-teams.md records the auto-answer');

done_testing();
