#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/AgentTeamsAssign.pm lib/JawnOS/Domain/AgentTeams.pm lib/JawnOS/Domain/Peasantry.pm lib/JawnOS/Domain/Loader.pm scripts/agent_teams.pl scripts/agent_write_mcp.pl lib/JawnOS/Manager/Part29.pm perl/gb/03_engines_and_tools.pl perl/gb/coding_tools.jawncode perl/gb/coding_tools_generated.pl docs/agent-teams.md docs/agent-write-mcp.md
# covers:    The team job board: a leader posts and advertises ready slices,
#            idle loitering agents see the board and grab an available job
#            atomically (joining the team when new), the leader cycle keeps
#            the board populated and advertises waiting members, a manual
#            assign still works and takes the job off the board, the peasant
#            await and the lead status digest surface available board jobs,
#            and the CLI/MCP/Coding team verb expose the board action.
#
# suite: fresh-perl
# The pool and team helpers take the shared board lock; run in a clean interpreter.

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path);
use File::Path qw(make_path);
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use FindBin;
use JSON::PP ();
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
chdir $root or die "cannot chdir to $root: $!";
use lib "$root/lib";
require "$root/lib/JawnOS/Domain/AgentTeams.pm";
require "$root/lib/JawnOS/Domain/AgentTeamsAssign.pm";
require "$root/lib/JawnOS/Domain/Peasantry.pm";
require "$root/lib/JawnOS/Domain/AgentNames.pm";

my $JSON = JSON::PP->new->utf8->canonical;
my $common = tempdir(CLEANUP => 1);
my $base = "$common/agent-claims";
make_path("$base/jobs");

sub write_json {
	my ($path, $data) = @_;
	open(my $fh, '>:raw', $path) or die "cannot write $path: $!";
	print $fh $JSON->encode($data);
	close $fh;
	return $path;
}

# roadmap root + slices for team board-team
write_json("$base/jobs/00000900.json", { id => '00000900', title => 'board roadmap', status => 'open', labels => [ 'roadmap' ], task => 'board-roadmap' });
write_json("$base/jobs/00000910.json", { id => '00000910', title => 'slice ten', status => 'open', parent_id => '00000900', labels => [ 'slice' ], order => 1, paths => [ 'lib/Ten.pm' ], estimate => '2h' });
write_json("$base/jobs/00000911.json", { id => '00000911', title => 'slice eleven', status => 'open', parent_id => '00000900', labels => [ 'slice' ], order => 2, paths => [ 'lib/Eleven.pm' ] });
write_json("$base/jobs/00000912.json", { id => '00000912', title => 'slice twelve', status => 'open', parent_id => '00000900', labels => [ 'slice' ], order => 3 });
write_json("$base/jobs/00000917.json", { id => '00000917', title => 'slice seventeen', status => 'open', parent_id => '00000900', labels => [ 'slice' ], order => 4 });
write_json("$base/jobs/00000916.json", { id => '00000916', title => 'blocked slice', status => 'open', parent_id => '00000900', labels => [ 'slice' ], order => 5, depends_on => [ '00000917' ] });
write_json("$base/jobs/00000913.json", { id => '00000913', title => 'claimed slice', status => 'claimed', claimed_by => 'other-agent', parent_id => '00000900', labels => [ 'slice' ], order => 4 });
write_json("$base/jobs/00000914.json", { id => '00000914', title => 'done slice', status => 'done', parent_id => '00000900', labels => [ 'slice' ], order => 5 });
write_json("$base/jobs/00000915.json", { id => '00000915', title => 'other task slice', status => 'open', parent_id => '00000999', labels => [ 'slice' ] });
write_json("$base/jobs/00000920.json", { id => '00000920', title => 'explicit job', status => 'open', paths => [ 'lib/Explicit.pm' ] });
write_json("$base/jobs/00000921.json", { id => '00000921', title => 'withdrawn job', status => 'open' });

my ($team) = subs::agent_team_create($common, id => 'board-team', leader => 'lead-b', root_job => '00000900');
ok(ref $team eq 'HASH', 'board-team created');
subs::agent_team_add_member($common, 'board-team', 'wait-b', role => 'worker', name => 'Wait Bee');

# ---- post: one open job, refuse done/claimed/missing ------------------------
my ($post, $perr) = subs::agent_team_board_post($common, 'board-team', '00000910', from => 'lead-b', advertise => 0);
ok(ref $post eq 'HASH' && !$perr, 'post one open job') or diag($perr // '');
is($post->{'posted'}, 1, 'the entry is new');
my ($roster) = subs::agent_team_load($common, 'board-team');
my ($entry) = grep { ($_->{'job'} // '') eq '00000910' } @{ $roster->{'board'} || [] };
ok($entry && $entry->{'state'} eq 'open' && $entry->{'posted_by'} eq 'lead-b', 'the roster board carries the open entry');
my ($p_done, $p_done_err) = subs::agent_team_board_post($common, 'board-team', '00000914', advertise => 0);
ok(!defined $p_done && ($p_done_err // '') =~ /done/, 'post refuses a done job');
my ($p_claim, $p_claim_err) = subs::agent_team_board_post($common, 'board-team', '00000913', advertise => 0);
ok(!defined $p_claim && ($p_claim_err // '') =~ /claimed/, 'post refuses a claimed job');
my ($p_miss, $p_miss_err) = subs::agent_team_board_post($common, 'board-team', '00000998', advertise => 0);
ok(!defined $p_miss && ($p_miss_err // '') =~ /no job/, 'post refuses a missing job');

# ---- publish: every ready slice; blocked/claimed/done/other excluded --------
my ($pub, $puberr) = subs::agent_team_board_publish($common, 'board-team', from => 'lead-b', advertise => 0);
ok(ref $pub eq 'HASH' && !$puberr, 'publish ready slices') or diag($puberr // '');
is_deeply([ sort @{ $pub->{'posted'} || [] } ], [ '00000911', '00000912', '00000917' ], 'publish added the ready slices not already posted');
my ($list, $lerr) = subs::agent_team_board_list($common, team => 'board-team');
ok(ref $list eq 'HASH' && !$lerr, 'board list answers') or diag($lerr // '');
my @ids = map { $_->{'job'} } @{ $list->{'jobs'} || [] };
is_deeply([ sort @ids ], [ '00000910', '00000911', '00000912', '00000917' ], 'only the available slices are listed');
is($list->{'available_count'}, 4, 'four available jobs');
my ($row10) = grep { $_->{'job'} eq '00000910' } @{ $list->{'jobs'} || [] };
is($row10->{'title'}, 'slice ten', 'the row carries the job title');
is($row10->{'estimate'}, '2h', 'and the estimate');
is_deeply($row10->{'paths'}, [ 'lib/Ten.pm' ], 'and the paths');
my ($list_all) = subs::agent_team_board_list($common, team => 'board-team', all => 1);
ok(scalar(@{ $list_all->{'jobs'} || [] }) >= 3, 'board list all includes unavailable entries');
my ($claimed_row) = grep { $_->{'job'} eq '00000913' } @{ $list_all->{'jobs'} || [] };
ok(!$claimed_row, 'a claimed slice is never posted on the board');

# ---- advertise: a 'board' note to the waiting member -------------------------
my ($adv, $aerr) = subs::agent_team_board_advertise($common, 'board-team', from => 'lead-b');
ok(ref $adv eq 'HASH' && !$aerr, 'advertise answers') or diag($aerr // '');
is($adv->{'advertised'}, 1, 'the board is advertised');
is($adv->{'sent_count'}, 1, 'one waiting member is messaged');
ok(grep({ ($_->{'agent'} // '') eq 'wait-b' } @{ $adv->{'sent'} || [] }), 'wait-b receives the advertisement');
like($adv->{'text'} // '', qr/jawnos_team action:"board" op:"grab"/, 'the text names the grab verb');
my @mails = subs::agent_team_scan_mail($common, 'board-team', 'wait-b');
my ($bm) = grep { ($_->{'type'} // '') eq 'board' } @mails;
ok($bm, 'wait-b has a board team note in its mailbox');
like($bm->{'text'} // '', qr/job 00000910: slice ten/, 'the note lists the available jobs');
my ($adv2) = subs::agent_team_board_advertise($common, 'board-team', from => 'lead-b', throttle => 60);
is($adv2->{'throttled'}, 1, 'a repeated advertisement inside the throttle is skipped');

# ---- manual assign still works and takes the job off the board --------------
my ($as, $ase) = subs::agent_team_assign_job($common, 'board-team', from => 'lead-b', worker => 'wait-b', job => '00000910', text => 'manual assign');
ok(ref $as eq 'HASH' && !$ase, 'manual assign still works') or diag($ase // '');
my ($list2) = subs::agent_team_board_list($common, team => 'board-team');
ok(!grep({ $_->{'job'} eq '00000910' } @{ $list2->{'jobs'} || [] }), 'the manually assigned job leaves the available board');
my ($list2_all) = subs::agent_team_board_list($common, team => 'board-team', all => 1);
my ($taken_row) = grep { $_->{'job'} eq '00000910' } @{ $list2_all->{'jobs'} || [] };
ok($taken_row && !$taken_row->{'available'}, 'the manual assign marks the board entry taken');

# ---- grab: an idle pool peasant grabs a job, joins the team, second grab fails
my ($pg) = subs::agent_peasant_register($common, agent => 'grab-b', name => 'Grab Bee');
subs::agent_peasant_loiter_mark($common, 'grab-b');
my ($grab, $gerr) = subs::agent_team_board_grab($common, 'board-team', '00000911', 'grab-b');
ok(ref $grab eq 'HASH' && $grab->{'grabbed'}, $gerr || 'grab-b grabbed slice eleven') or diag($gerr // '');
is($grab->{'team'}, 'board-team', 'the grab names the team');
is($grab->{'job'}, '00000911', 'and the job');
is($grab->{'joined'}, 1, 'the pool peasant joined the team');
ok(length($grab->{'corr'} // ''), 'the grab carries a correlation id');
my ($r2) = subs::agent_team_load($common, 'board-team');
ok(ref $r2->{'members'}{'grab-b'} eq 'HASH', 'grab-b is on the team roster');
my ($a2) = grep { ($_->{'job'} // '') eq '00000911' && ($_->{'worker'} // '') eq 'grab-b' } values %{ $r2->{'assignments'} || {} };
ok($a2 && lc($a2->{'state'} // '') eq 'queued', 'the grab became a queued team assignment');
ok(!subs::agent_peasant_load($common, 'grab-b')->{'loitering'}, 'the grabbed worker is no longer loitering');
my ($grab2, $gerr2) = subs::agent_team_board_grab($common, 'board-team', '00000911', 'grab-b2');
ok(!defined $grab2 && ($gerr2 // '') =~ /not available/, 'a second grab of the same job is refused');
my ($list3) = subs::agent_team_board_list($common, team => 'board-team');
is_deeply([ map { $_->{'job'} } @{ $list3->{'jobs'} || [] } ], [ '00000912', '00000917' ], 'the untouched ready slices stay available');

# ---- grab with no job takes the first available board job --------------------
write_json("$base/jobs/00000922.json", { id => '00000922', title => 'grabbable job', status => 'open' });
my ($p22) = subs::agent_team_board_post($common, 'board-team', '00000922', from => 'lead-b', advertise => 0);
ok(ref $p22 eq 'HASH', 'post a second available job');
my ($g_none, $gn_err) = subs::agent_team_board_grab($common, 'board-team', undef, 'grab-b2');
ok(ref $g_none eq 'HASH' && $g_none->{'grabbed'}, 'grab with no job takes an available board job') or diag($gn_err // '');
ok(grep({ $g_none->{'job'} eq $_ } qw(00000912 00000917 00000922)), 'the grab names one of the available board jobs');

# ---- explicit post and withdraw ---------------------------------------------
my ($p20) = subs::agent_team_board_post($common, 'board-team', '00000920', from => 'lead-b', advertise => 0);
ok(ref $p20 eq 'HASH', 'post an off-tree job');
my ($w20, $w20e) = subs::agent_team_board_withdraw($common, 'board-team', '00000920');
ok(ref $w20 eq 'HASH' && !$w20e && $w20->{'withdrawn'}, 'withdraw the posted job') or diag($w20e // '');
my ($list4) = subs::agent_team_board_list($common, team => 'board-team');
ok(!grep({ $_->{'job'} eq '00000920' } @{ $list4->{'jobs'} || [] }), 'a withdrawn job leaves the board');
my ($g20, $g20e) = subs::agent_team_board_grab($common, 'board-team', '00000920', 'grab-b3');
ok(!defined $g20 && ($g20e // '') =~ /not available/, 'a withdrawn job cannot be grabbed');

# ---- leader cycle keeps the board populated and advertises waiting members ---
write_json("$base/jobs/00000930.json", { id => '00000930', title => 'cycle roadmap', status => 'open', labels => [ 'roadmap' ], task => 'cycle-roadmap' });
write_json("$base/jobs/00000931.json", { id => '00000931', title => 'cycle slice one', status => 'open', parent_id => '00000930', labels => [ 'slice' ], order => 1 });
write_json("$base/jobs/00000932.json", { id => '00000932', title => 'cycle slice two', status => 'open', parent_id => '00000930', labels => [ 'slice' ], order => 2 });
my ($cteam) = subs::agent_team_create($common, id => 'cycle-team', leader => 'lead-c', root_job => '00000930');
subs::agent_peasant_register($common, agent => 'cyc-p1', name => 'Cyc One');
subs::agent_peasant_take($common, 'cyc-p1', 'cycle-team', from => 'lead-c', notify => 0);
subs::agent_peasant_loiter_mark($common, 'cyc-p1');
subs::agent_peasant_register($common, agent => 'cyc-p2', name => 'Cyc Two');
subs::agent_peasant_take($common, 'cyc-p2', 'cycle-team', from => 'lead-c', notify => 0);
my ($cy, $cyerr) = subs::agent_team_leader_cycle($common, 'cycle-team', from => 'lead-c', advertise_throttle => 0);
ok(ref $cy eq 'HASH' && !$cyerr, 'leader cycle answers') or diag($cyerr // '');
is($cy->{'assigned_count'}, 1, 'the cycle assigned one loitering member');
is_scalar_present($cy->{'posted'}, '00000931', 'the cycle published the ready slice one on the board');
is_scalar_present($cy->{'posted'}, '00000932', 'the cycle published the ready slice two on the board');
ok(scalar(@{ $cy->{'board'} || [] }) >= 1, 'the cycle reports available board jobs');
is_scalar_present([ map { $_->{'job'} } @{ (subs::agent_team_board_list($common, team => 'cycle-team'))[0]{'jobs'} || [] } ],
	'00000932', 'the unassigned ready slice stays available on the board');
my @cmails = subs::agent_team_scan_mail($common, 'cycle-team', 'cyc-p2');
ok(grep({ ($_->{'type'} // '') eq 'board' } @cmails), 'the waiting member receives the board advertisement');

# ---- lead status digest names the board (or the empty-board hint) ------------
my ($st) = subs::agent_team_lead_status($common, 'cycle-team', agent => 'lead-c');
ok($st && $st->{'board_count'} >= 1, 'lead status carries the available board jobs');
like($st->{'text'} // '', qr/job board: \d+ available \(job 00000932/, 'the digest names the available board job');
my ($st2) = subs::agent_team_lead_status($common, 'board-team', agent => 'lead-b');
like($st2->{'text'} // '', qr/job board:/, 'the digest always has a job board line');

# ---- peasant await wakes on an available board job ---------------------------
subs::agent_peasant_register($common, agent => 'await-b', name => 'Await Bee');
my ($aw, $awe) = subs::agent_peasant_await($common, 'await-b', wait => 1, context_pct => 10);
ok(ref $aw eq 'HASH' && !$awe, 'peasant await answers') or diag($awe // '');
is($aw->{'woken'}, 'board', 'the await wakes on an available board job');
ok(ref $aw->{'jobs'} eq 'ARRAY' && @{ $aw->{'jobs'} } >= 1, 'the answer carries the available jobs');
ok($aw->{'loitering'}, 'a board-woken peasant stays loitering until it grabs one');

# ---- Loader, docs and surface pins -------------------------------------------
require "$root/lib/JawnOS/Domain/Loader.pm";
for my $name (qw(agent_team_board_post agent_team_board_publish agent_team_board_advertise
	agent_team_board_list agent_team_board_available agent_team_board_grab
	agent_team_board_withdraw agent_team_board_mark_taken)) {
	ok(subs::provides($name), "Loader maps $name");
}
my $cli = read_file("$root/scripts/agent_teams.pl");
like($cli, qr/board list \[--id T\]/, 'the CLI documents board list');
like($cli, qr/board grab/, 'the CLI documents board grab');
like($cli, qr/elsif \(\$cmd eq 'board'\)/, 'the CLI implements the board command');
my $mcp = read_file("$root/scripts/agent_write_mcp.pl");
like($mcp, qr/'cycle','peasant','feedback','board'/, 'the MCP jawnos_team action enum offers board');
like($mcp, qr/\$do eq 'board'/, 'the MCP team tool handles board');
like($mcp, qr/loiter_team_board_available/, 'the MCP job-loiter checks the team job board');
like($mcp, qr/op:"grab"/, 'the MCP job-loiter points at board grab');
my $part29 = read_file("$root/lib/JawnOS/Manager/Part29.pm");
like($part29, qr/heartbeat reap cycle peasant feedback board/, 'the Coding team verb accepts board');
like($part29, qr/\$do eq 'board'/, 'the Coding team verb handles board');
like(read_file("$root/docs/agent-teams.md"), qr/agent_team_board_grab/, 'docs name the grab helper');
like(read_file("$root/docs/agent-teams.md"), qr/agent_teams\.pl board/, 'docs name the board CLI');
like(read_file("$root/docs/agent-write-mcp.md"), qr/action:"board" op:"grab"|`board` is the team job board/, 'the MCP docs describe the board');
my $tools = read_file("$root/perl/gb/03_engines_and_tools.pl");
like($tools, qr/reap, cycle, board, peasant or feedback/, 'the Coding team tool description lists board');

sub is_scalar_present {
	my ($list, $want, $name) = @_;
	my ($found) = grep { defined $_ && "$_" eq $want } @{ ref $list eq 'ARRAY' ? $list : [] };
	ok($found, $name);
}

done_testing();
