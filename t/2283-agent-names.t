#!/usr/bin/perl
# suite: fresh-perl
# tests-for: lib/JawnOS/Domain/AgentNames.pm lib/JawnOS/Domain/AgentTeams.pm lib/JawnOS/Domain/Peasantry.pm lib/JawnOS/Domain/Coding.pm scripts/agent_teams.pl scripts/agent_claim.pl scripts/agent_write_mcp.pl lib/JawnOS/Manager/Part29.pm docs/agent-teams.md docs/agent-write-mcp.md
# covers:    Agent names: an MCP or Coding agent gives itself a human-readable
#            name unique among active agents; the name shows in the peasantry
#            and team rosters, addresses team and claim messages, and the
#            active names are listed when an agent gets its privacy scope.
#            Domain rules, CLI name command, claim --to name, the MCP
#            jawnos_privacy_scope/jawnos_team name flow and the Coding identity
#            line, all against temp boards.

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Copy qw(copy);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use IO::Select;
use JSON::PP ();
use IPC::Open3 qw(open3);
use Symbol qw(gensym);
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
my $git = '';
for my $dir (split /:/, ($ENV{'PATH'} // '')) {
	next unless length $dir;
	if (-x "$dir/git") { $git = "$dir/git"; last; }
}
require "$root/lib/JawnOS/Domain/AgentNames.pm";
require "$root/lib/JawnOS/Domain/AgentTeams.pm";
require "$root/lib/JawnOS/Domain/Peasantry.pm";

my $JSON = JSON::PP->new->utf8->canonical;

sub put_file {
	my ($path, $content) = @_;
	open(my $fh, '>:raw', $path) or die "open $path: $!";
	print $fh $content;
	close $fh;
}

sub read_raw {
	my ($path) = @_;
	open(my $fh, '<:raw', $path) or return '';
	local $/;
	my $d = <$fh>;
	close $fh;
	return defined $d ? $d : '';
}

sub git_in {
	my ($dir, @args) = @_;
	my $old = Cwd::getcwd();
	chdir($dir) or die "chdir $dir: $!";
	my $rc = system({ $git } $git, @args);
	chdir($old);
	return $rc >> 8;
}

sub run_cmd {
	my ($cwd, $env, @cmd) = @_;
	$env = {} unless ref $env eq 'HASH';
	my @saved;
	for my $k (keys %$env) {
		push @saved, [ $k, defined $ENV{$k} ? $ENV{$k} : undef ];
		if (defined $env->{$k}) { $ENV{$k} = $env->{$k} }
		else { delete $ENV{$k} }
	}
	my $old = Cwd::getcwd();
	chdir($cwd) or die "chdir $cwd: $!";
	my $err = gensym;
	my ($in, $out);
	my $pid = eval { open3($in, $out, $err, @cmd) };
	chdir($old);
	for my $s (@saved) {
		if (defined $s->[1]) { $ENV{$s->[0]} = $s->[1] }
		else { delete $ENV{$s->[0]} }
	}
	return (-1, '', 'open3 failed: ' . $@) unless $pid;
	close $in;
	local $/;
	my $stdout = <$out> // '';
	my $stderr = <$err> // '';
	waitpid($pid, 0);
	return ($? >> 8, $stdout, $stderr);
}

# ---- domain: validation, uniqueness, active list, rename, takeover ----------
my $common = tempdir(CLEANUP => 1);
make_path("$common/agent-claims");

is(subs::agent_name_valid('Ada'), 1, 'a simple name is valid');
is(subs::agent_name_valid('Ada Lovelace'), 1, 'a spaced name is valid');
is(subs::agent_name_clean('  Ada   Lovelace '), 'Ada Lovelace', 'whitespace is trimmed and collapsed');
is(subs::agent_name_valid('all'), 0, 'reserved word all is refused');
is(subs::agent_name_valid('leader'), 0, 'reserved word leader is refused');
is(subs::agent_name_valid('bad/name'), 0, 'a slash is refused');
is(subs::agent_name_valid('bad:name'), 0, 'a colon is refused');
is(subs::agent_name_valid('bad,name'), 0, 'a comma is refused');
is(subs::agent_name_valid('9lives'), 0, 'a name starts with a letter');
is(subs::agent_name_valid('Al'), 0, 'a two-character name is refused');
is(subs::agent_name_clean(' Al '), undef, 'a short name is refused after trimming');
is(subs::agent_name_valid('Ada'), 1, 'a three-character name is valid');
my ($short, $short_err) = subs::agent_name_set($common, 'short/agent', 'Al');
ok(!$short && $short_err && $short_err =~ /3-40/, 'the short-name refusal states the 3-40 rule') or diag($short_err // 'none');
is(subs::agent_name_valid('x' x 41), 0, 'a name over 40 characters is refused');

# ---- suggestions: 300-name pool and two gender recommendations ----------------
my $scommon = tempdir(CLEANUP => 1);
make_path("$scommon/agent-claims");
my $sugg0 = subs::agent_name_suggestions($scommon);
is(scalar @{ $sugg0->{names} || [] }, 300, 'the pool offers 300 names');
is(scalar(keys %{ { map { lc($_) => 1 } @{ $sugg0->{names} } } }), 300, 'the 300 names are unique');
my @invalid_ideas = grep { !subs::agent_name_valid($_) } @{ $sugg0->{names} };
is_deeply(\@invalid_ideas, [], 'every name idea is a valid name');
my %by_name = map { $_ => 1 } @{ $sugg0->{names} };
ok($by_name{'Alejandro'} && $by_name{'Camille'} && $by_name{'Anja'} && $by_name{'Daan'},
	'the pool carries Spanish, French, German and Dutch names');
my $rec0_pair = $sugg0->{recommended} || {};
my ($rec_f0, $rec_m0) = ($rec0_pair->{female} // '', $rec0_pair->{male} // '');
ok(length $rec_f0 && length $rec_m0 && lc($rec_f0) ne lc($rec_m0),
	'two recommendations are offered, one female and one male, and they differ');
ok($by_name{$rec_f0} && $by_name{$rec_m0}, 'both recommended names come from the 300-name pool');
ok(subs::agent_name_valid($rec_f0) && subs::agent_name_valid($rec_m0), 'both recommended names are valid');
my $sugg_alpha = subs::agent_name_suggestions($scommon, seed => 'agent-alpha');
my $sugg_beta = subs::agent_name_suggestions($scommon, seed => 'agent-beta');
my $pair_alpha = join('|', map { $sugg_alpha->{recommended}{$_} // '' } qw(female male));
is($pair_alpha, join('|', map { subs::agent_name_suggestions($scommon, seed => 'agent-alpha')->{recommended}{$_} // '' } qw(female male)),
	'the same seed recommends the same pair');
isnt(join(',', @{ $sugg_alpha->{names} }), join(',', @{ $sugg_beta->{names} }),
	'different agents get a different shuffled order');
subs::agent_name_set($scommon, 'agent/a', $rec_f0);
my $sugg1 = subs::agent_name_suggestions($scommon);
isnt($sugg1->{recommended}{female}, $rec_f0, 'the female recommendation skips an active name');
ok((grep { $_ eq $sugg1->{recommended}{male} } @{ $sugg1->{names} }), 'the male recommendation comes from the pool');
my $sugg_b = subs::agent_name_suggestions($scommon, seed => 'agent/b');
my ($rec_fb, $rec_mb) = ($sugg_b->{recommended}{female}, $sugg_b->{recommended}{male});
my $sline = subs::agent_name_line($scommon, 'agent/b');
like($sline, qr/recommended names: \Q$rec_fb\E \(female\), \Q$rec_mb\E \(male\)/,
	'the identity line names the female and male recommended names');
unlike($sline, qr/name ideas: /, 'the identity line no longer dumps the 300-name idea list');
my ($set_rec, $set_err) = subs::agent_name_set($scommon, 'agent/c', $rec_fb);
ok($set_rec && !$set_err && ($set_rec->{name} // '') eq $rec_fb, 'a recommended name can be taken');
my %already = map { lc($_) => 1 } ($rec_f0, $rec_fb);
my $scount = 0;
for my $nm (@{ $sugg0->{names} }) {
	next if $already{ lc $nm }++;
	subs::agent_name_set($scommon, 'pool/agent' . (++$scount), $nm, no_park => 1);
}
my $allsugg = subs::agent_name_suggestions($scommon);
like($allsugg->{recommended}{female} // '', qr/^[A-Za-z]+-\d+$/, 'a numbered female variant is recommended when all 300 names are active');
like($allsugg->{recommended}{male} // '', qr/^[A-Za-z]+-\d+$/, 'a numbered male variant is recommended when all 300 names are active');
ok(subs::agent_name_valid($allsugg->{recommended}{female}) && subs::agent_name_valid($allsugg->{recommended}{male}),
	'both numbered recommendations are still valid names');

my ($r1, $e1) = subs::agent_name_set($common, 'mcp:zed/aaaa', 'Ada');
ok($r1 && !$e1, 'Ada takes the name for the MCP agent') or diag($e1 // '');
my ($r2, $e2) = subs::agent_name_set($common, 'coding-agent/bbbb', 'ada');
ok(!$r2 && $e2 && $e2 =~ /already used/, 'a duplicate name (case-insensitive) is refused') or diag($e2 // 'none');
my ($r3, $e3) = subs::agent_name_set($common, 'coding-agent/bbbb', 'Bramble');
ok($r3 && !$e3, 'another agent takes a fresh name') or diag($e3 // '');
my $rows = subs::agent_name_list($common);
is_deeply([ map { $_->{name} } @$rows ], [ 'Ada', 'Bramble' ], 'active names list both names in order');
is(subs::agent_name_resolve($common, 'bramble'), 'coding-agent/bbbb', 'a name resolves case-insensitively to its agent id');
is(subs::agent_name_for($common, 'mcp:zed/aaaa'), 'Ada', 'name lookup by agent id');
is(subs::agent_name_for($common, 'unknown/agent'), '', 'an unnamed agent has an empty name');

my ($r4, $e4) = subs::agent_name_set($common, 'mcp:zed/aaaa', 'Augusta');
ok($r4 && !$e4, 'an agent can rename itself') or diag($e4 // '');
is(subs::agent_name_resolve($common, 'Ada'), '', 'the old name is freed after a rename');
is(subs::agent_name_for($common, 'mcp:zed/aaaa'), 'Augusta', 'the new name is stored');
is(subs::agent_name_resolve($common, 'Augusta'), 'mcp:zed/aaaa', 'the new name resolves');

my ($old, $oerr) = subs::agent_name_set($common, 'old/agent', 'Legacy', now => 1000, no_park => 1);
ok($old && !$oerr, 'an inactive agent can take a name in the past') or diag($oerr // '');
my $taken_at = 1000 + subs::agent_name_active_secs() + 10;
my ($new, $nerr) = subs::agent_name_set($common, 'new/agent', 'Legacy', now => $taken_at);
ok($new && !$nerr, 'an inactive name is taken over') or diag($nerr // '');
is($new->{taken_from}, 'old/agent', 'the takeover names the previous holder');
my $active_rows = subs::agent_name_list($common, now => $taken_at);
is_deeply([ map { $_->{name} } @$active_rows ], [ 'Augusta', 'Bramble', 'Legacy' ],
	'active list at the later time keeps the live names and the taken-over name');
is(subs::agent_name_resolve($common, 'Legacy'), 'new/agent', 'the taken-over name resolves to the new holder');

# ---- teams: names on members, join note and addressing ----------------------
my ($team, $terr) = subs::agent_team_create($common, id => 'alpha', leader => 'mcp:zed/aaaa');
ok($team && !$terr, 'team created with a named leader') or diag($terr // '');
is($team->{members}{'mcp:zed/aaaa'}{name}, 'Augusta', 'the leader member carries the human name');

my ($added, $aerr) = subs::agent_team_add_member($common, 'alpha', 'coding-agent/bbbb');
ok($added && !$aerr, 'adding an already-named agent stores its name') or diag($aerr // '');
is($added->{members}{'coding-agent/bbbb'}{name}, 'Bramble', 'the worker member carries its name');
my $note = subs::agent_team_join_note_text('alpha', $added, 'coding-agent/bbbb');
like($note, qr/Bramble \(coding-agent\/bbbb\)/, 'the join note addresses the worker by name and id');

my ($add2, $aerr2) = subs::agent_team_add_member($common, 'alpha', 'coding-agent/cccc');
ok($add2 && !$aerr2, 'an unnamed worker can be added') or diag($aerr2 // '');
subs::agent_name_set($common, 'coding-agent/cccc', 'Cedar');
my ($reloaded) = subs::agent_team_load($common, 'alpha');
is($reloaded->{members}{'coding-agent/cccc'}{name}, 'Cedar', 'a name set after joining is shown on the roster read');

my ($m1, $me1) = subs::agent_team_send($common, 'alpha', 'mcp:zed/aaaa', 'team:alpha/Bramble', 'hello Bramble');
ok($m1 && !$me1, 'team:<id>/<name> sends to the named member') or diag($me1 // '');
is_deeply($m1->{to_agents}, ['coding-agent/bbbb'], 'the team member name resolves to the agent id');

my ($m2, $me2) = subs::agent_team_send($common, 'alpha', 'mcp:zed/aaaa', 'Bramble', 'direct hello');
ok($m2 && !$me2, 'a direct human name sends to that agent') or diag($me2 // '');
is_deeply($m2->{to_agents}, ['coding-agent/bbbb'], 'the direct name resolves to the agent id');

my ($m3, $me3) = subs::agent_team_send($common, 'alpha', 'mcp:zed/aaaa', 'team:alpha/Cedar', 'hello Cedar');
ok($m3 && !$me3, 'team:<id>/<name> resolves a name set after joining') or diag($me3 // '');
is_deeply($m3->{to_agents}, ['coding-agent/cccc'], 'the later name resolves to its agent id');

my ($m4, $me4) = subs::agent_team_send($common, 'alpha', 'mcp:zed/aaaa', 'someone-else', 'direct id');
ok($m4 && !$me4, 'a direct agent id still sends') or diag($me4 // '');
is_deeply($m4->{to_agents}, ['someone-else'], 'an unknown token is kept as a direct address');

my ($m5, $me5) = subs::agent_team_send($common, 'alpha', 'mcp:zed/aaaa', 'team:alpha/nobody', 'nobody');
ok(!$m5 && defined $me5 && $me5 =~ /not a member/, 'an unknown team member name is refused instead of sending to nobody')
	or diag($me5 // 'no message and no error');

my ($lc1, $lce1) = subs::agent_team_create($common, id => 'beta', leader => 'mcp:zed/nmain', name => 'Elmer');
ok($lc1 && !$lce1, 'a team created with a name for its leader succeeds') or diag($lce1 // '');
is($lc1->{members}{'mcp:zed/nmain'}{name}, 'Elmer', 'the creating leader member carries the given name');
is(subs::agent_name_for($common, 'mcp:zed/nmain'), 'Elmer', 'the given leader name is registered');

my ($lc2, $lce2) = subs::agent_team_create($common, id => 'gamma', leader => 'mcp:zed/nlead');
ok($lc2 && !$lce2, 'a team created by an unnamed leader succeeds') or diag($lce2 // '');
is($lc2->{members}{'mcp:zed/nlead'}{name} // '', '', 'an unnamed leader has no member name yet');

my ($ls1, $lse1) = subs::agent_team_set_leader($common, 'gamma', 'mcp:zed/nlead', name => 'Fern');
ok($ls1 && !$lse1, 'set_leader with a name succeeds') or diag($lse1 // '');
is($ls1->{members}{'mcp:zed/nlead'}{name}, 'Fern', 'set_leader stamps the given name on the leader member');

my ($la1, $lae1) = subs::agent_team_add_member($common, 'gamma', 'mcp:zed/nback');
ok($la1 && !$lae1, 'adding an unnamed member succeeds') or diag($lae1 // '');
subs::agent_name_set($common, 'mcp:zed/nback', 'Gale');
my ($ls2, $lse2) = subs::agent_team_set_leader($common, 'gamma', 'mcp:zed/nback');
ok($ls2 && !$lse2, 'set_leader for a registered member succeeds') or diag($lse2 // '');
is($ls2->{members}{'mcp:zed/nback'}{name}, 'Gale', 'set_leader backfills the registered name on an existing member');

# ---- peasantry: names on the pool record and on conscription ----------------
my ($pr, $pe) = subs::agent_peasant_register($common, agent => 'coding-agent/dddd', name => 'Dovetail');
ok($pr && !$pe, 'a peasant registers with a human name') or diag($pe // '');
is($pr->{name}, 'Dovetail', 'the pool record carries the name');
my ($plist) = subs::agent_peasant_list($common);
is((grep { ($_->{agent} // '') eq 'coding-agent/dddd' && ($_->{name} // '') eq 'Dovetail' } @$plist), 1,
	'the peasantry list shows the name');

my ($pdup, $pdup_err) = subs::agent_peasant_register($common, agent => 'coding-agent/eeee', name => 'Augusta');
ok(!$pdup && $pdup_err && $pdup_err =~ /already used/, 'a peasant cannot take an active name') or diag($pdup_err // 'none');

my ($take, $take_err) = subs::agent_peasant_take($common, 'coding-agent/dddd', 'alpha', notify => 0);
ok($take && !$take_err, 'a named peasant is conscripted') or diag($take_err // '');
is($take->{team}{members}{'coding-agent/dddd'}{name}, 'Dovetail', 'the team member keeps the pool name');

my ($back, $back_err) = subs::agent_peasant_return($common, 'coding-agent/dddd');
ok($back && !$back_err, 'the named peasant returns to the pool') or diag($back_err // '');
is($back->{peasant}{name}, 'Dovetail', 'the returned pool record keeps its name');

# ---- naming parks an unteamed agent in the peasantry at once ----------------
my $pcommon = tempdir(CLEANUP => 1);
make_path("$pcommon/agent-claims");
my ($pnr, $pne) = subs::agent_name_set($pcommon, 'mcp:zed/named1', 'Beryl');
ok($pnr && !$pne, 'a named agent takes its name') or diag($pne // '');
my $prec = subs::agent_peasant_load($pcommon, 'mcp:zed/named1');
ok(ref $prec eq 'HASH' && ($prec->{status} // '') eq 'idle',
	'a named unteamed agent is parked in the peasantry at once');
is($prec->{name} // '', 'Beryl', 'the auto-parked peasant carries the agent name');
my ($pt1, $pte1) = subs::agent_team_create($pcommon, id => 'parkteam', leader => 'mcp:zed/named2');
ok($pt1 && !$pte1, 'team created for the naming auto-park check') or diag($pte1 // '');
my ($ptn2, $ptne2) = subs::agent_name_set($pcommon, 'mcp:zed/named2', 'Caspian');
ok($ptn2 && !$ptne2, 'a team leader takes a name') or diag($ptne2 // '');
ok(!subs::agent_peasant_load($pcommon, 'mcp:zed/named2'),
	'a named team member is not parked in the peasantry');
subs::agent_name_set($pcommon, 'mcp:zed/named1', 'Beryl Renamed');
my ($plist_park) = subs::agent_peasant_list($pcommon);
is(scalar(grep { ($_->{agent} // '') eq 'mcp:zed/named1' } @$plist_park), 1,
	'a rename keeps the named agent one pool record');

# ---- CLI: name set/list/conflict, peasant register --name --------------------
my ($rc, $out, $err) = run_cmd($root, { AGENT_TEAMS_COMMON => $common },
	$^X, '-Ilib', "$root/scripts/agent_teams.pl", 'name',
	'--agent', 'coding-agent/ffff', '--name', 'Ember', '--json');
is($rc, 0, 'agent_teams.pl name rc=0') or diag("stderr=$err out=$out");
my $named = eval { $JSON->decode($out) };
is($named->{name}, 'Ember', 'the CLI sets the agent name');
like($out, qr/Ember/, 'the CLI names the agent in its answer');
ok((grep { ref $_ eq 'HASH' && ($_->{name} // '') eq 'Ember' } @{ $named->{names} || [] }),
	'the CLI answer lists the active names');

($rc, $out, $err) = run_cmd($root, { AGENT_TEAMS_COMMON => $common },
	$^X, '-Ilib', "$root/scripts/agent_teams.pl", 'name',
	'--agent', 'coding-agent/ffff', '--json');
is($rc, 0, 'agent_teams.pl name show rc=0') or diag("stderr=$err out=$out");
my $shown = eval { $JSON->decode($out) };
is($shown->{name}, 'Ember', 'the CLI shows the agent current name');
my $shown_rec = (ref $shown eq 'HASH' && ref $shown->{recommended_names} eq 'HASH') ? $shown->{recommended_names} : {};
ok(defined $shown_rec->{female} && length $shown_rec->{female}
	&& defined $shown_rec->{male} && length $shown_rec->{male}
	&& lc($shown_rec->{female}) ne lc($shown_rec->{male}),
	'the CLI name answer recommends two names, one female and one male');
ok(!exists $shown->{name_ideas}, 'the CLI name answer no longer carries 300 name ideas');
my $cli_peasant = subs::agent_peasant_load($common, 'coding-agent/ffff');
ok(ref $cli_peasant eq 'HASH' && ($cli_peasant->{status} // '') eq 'idle',
	'the CLI name command parks the named agent in the peasantry at once');

($rc, $out, $err) = run_cmd($root, { AGENT_TEAMS_COMMON => $common },
	$^X, '-Ilib', "$root/scripts/agent_teams.pl", 'name',
	'--agent', 'coding-agent/gggg', '--name', 'augusta', '--json');
is($rc, 1, 'a conflicting name is refused with exit 1');
my $refused = eval { $JSON->decode($out) };
like(($refused->{error} // ''), qr/already used/, 'the refusal says the name is already used');
like(($refused->{error} // ''), qr/augusta|Augusta/, 'the refusal names the active names');

($rc, $out, $err) = run_cmd($root, { AGENT_TEAMS_COMMON => $common },
	$^X, '-Ilib', "$root/scripts/agent_teams.pl", 'name',
	'--agent', 'coding-agent/gggg', '--name', 'bad/name', '--json');
is($rc, 1, 'an invalid name is refused');
like($out, qr/name must be/, 'the invalid name refusal explains the rule');

($rc, $out, $err) = run_cmd($root, { AGENT_TEAMS_COMMON => $common },
	$^X, '-Ilib', "$root/scripts/agent_teams.pl", 'peasant', 'register',
	'--agent', 'coding-agent/hhhh', '--name', 'Garnet', '--json');
is($rc, 0, 'peasant register --name rc=0') or diag("stderr=$err out=$out");
my $preg = eval { $JSON->decode($out) };
is($preg->{peasant}{name}, 'Garnet', 'peasant register stores the name');

($rc, $out, $err) = run_cmd($root, { AGENT_TEAMS_COMMON => $common },
	$^X, '-Ilib', "$root/scripts/agent_teams.pl", 'peasant', 'list', '--json');
is($rc, 0, 'peasant list rc=0');
like($out, qr/Garnet/, 'the peasant list text includes the name');

# ---- claim messages by human name (agent_claim.pl) --------------------------
SKIP: {
	skip 'git is required for the claim-board CLI', 7 unless length $git;
	my $claim_repo = tempdir(CLEANUP => 1);
	put_file("$claim_repo/README", "fixture\n");
	is(git_in($claim_repo, 'init', '-q'), 0, 'claim fixture repo initialised');
	my $claim_common = "$claim_repo/.git";
	my ($nr, $ne) = subs::agent_name_set($claim_common, 'coding-agent/claimname', 'Hazel');
	ok($nr && !$ne, 'Hazel is named on the claim fixture board') or diag($ne // '');

	($rc, $out, $err) = run_cmd($claim_repo, { JAWNOS_AGENT => 'mcp:zed/sender01' },
		$^X, "$root/scripts/agent_claim.pl", 'message', '--agent', 'mcp:zed/sender01',
		'--to', 'Hazel', '--text', 'hello by name', '--json');
	is($rc, 0, 'agent_claim.pl message --to <name> rc=0') or diag("stderr=$err out=$out");
	my $sent = eval { $JSON->decode($out) };
	my $msg = ref $sent eq 'HASH' ? $sent->{message} : undef;
	is($msg->{to}, 'Hazel', 'the message keeps the human name as its target');
	is_deeply($msg->{to_agents}, ['coding-agent/claimname'], 'the message resolves the name to the agent id');

	($rc, $out, $err) = run_cmd($claim_repo, {},
		$^X, "$root/scripts/agent_claim.pl", 'inbox', '--agent', 'coding-agent/claimname', '--json');
	is($rc, 0, 'the named agent inbox rc=0') or diag("stderr=$err out=$out");
	like($out, qr/hello by name/, 'the named agent receives the message in its inbox');
}

# ---- Coding identity line ---------------------------------------------------
{
	local $ENV{'JAWNOS_AGENT'};
	delete $ENV{'JAWNOS_AGENT'};
	eval { require "$root/lib/JawnOS/Domain/Coding.pm"; 1 } or diag("require Coding: $@");
	eval { require "$root/lib/JawnOS/Domain/Format.pm"; 1 } or diag("require Format: $@");
	my $cagent = 'coding-agent/cscope';
	subs::agent_name_set($common, $cagent, 'Fable');
	my $line = eval { subs::coding_agent_line('cscope', $common) } // '';
	like($line, qr/Agent identity: coding-agent\/cscope/, 'the Coding line names the agent id');
	like($line, qr/your name is "Fable"/, 'the Coding line shows the chosen name');
	like($line, qr/Active names: /, 'the Coding line lists the active names');
	like($line, qr/Fable \(coding-agent\/cscope\)/, 'the active list includes the agent own name');

	my $unnamed = eval { subs::coding_agent_line('newscope', $common) } // '';
	like($unnamed, qr/no name yet/, 'an unnamed Coding thread is told it has no name');
	like($unnamed, qr/"do":"name"/, 'the unnamed Coding line shows how to set the name');
	like($unnamed, qr/Active names: /, 'the unnamed Coding line lists the active names');
	like($unnamed, qr/Recommended names: "[^"]+" \(female\) or "[^"]+" \(male\)/,
		'the unnamed Coding line recommends a female and a male name');
	unlike($unnamed, qr/300 name ideas/, 'the unnamed Coding line no longer points at a 300-name idea list');

	# The thread title shown in the chat header: the agent's shortened name
	# (shorthand_name($name, 7)) then the thread title.
	my $escope = subs::coding_privacy_scope('cscope');
	subs::agent_name_set($common, "coding-agent/$escope", 'Franklin');
	is(subs::coding_agent_title('cscope', 'Fix the build', $common), 'Frankli: Fix the build',
		'the shown title is the shortened agent name then the thread title');
	is(subs::coding_agent_title('cscope', 'Frankli: Fix the build', $common), 'Frankli: Fix the build',
		'an already prefixed title is not prefixed twice');
	is(subs::coding_agent_title('newscope', 'Fix the build', $common), 'Fix the build',
		'an unnamed thread keeps its bare title');
	is(subs::coding_agent_title('cscope', '', $common), '', 'an empty title stays empty');
}

# ---- MCP privacy scope names flow -------------------------------------------
SKIP: {
	skip 'git is required for the MCP fixture', 37 unless length $git;
	my $tmp = tempdir(CLEANUP => 1);
	my $repo = "$tmp/jawnos";
	make_path("$repo/scripts", "$repo/lib/JawnOS/Domain");
	put_file("$repo/.gitignore", "/.worktrees/\n.shots/\n");
	put_file("$repo/README", "fixture\n");
	for my $pair ([ "$root/scripts/agent_write_mcp.pl", "$repo/scripts/agent_write_mcp.pl" ],
		[ "$root/scripts/agent_claim.pl", "$repo/scripts/agent_claim.pl" ],
		[ "$root/scripts/agent_teams.pl", "$repo/scripts/agent_teams.pl" ]) {
		copy($pair->[0], $pair->[1]) or die "copy $pair->[0]: $!";
		chmod(0755, $pair->[1]);
	}
	for my $mod (qw(AgentNames AgentTeams Peasantry PrivacyFilter ClaimMessages McpSurvey)) {
		copy("$root/lib/JawnOS/Domain/$mod.pm", "$repo/lib/JawnOS/Domain/$mod.pm")
			or die "copy $mod.pm: $!";
	}
	is(git_in($repo, 'init', '-q'), 0, 'MCP temp repo initialised');
	git_in($repo, 'config', 'user.email', 'team-mcp@example.test');
	git_in($repo, 'config', 'user.name', 'agent names test');
	git_in($repo, 'checkout', '-q', '-b', 'working');
	git_in($repo, 'add', '.');
	is(git_in($repo, 'commit', '-q', '-m', 'seed'), 0, 'MCP seed commit');
	is(git_in($repo, 'worktree', 'add', '-q', "$repo/.worktrees/task", '-b', 'agent/task'), 0, 'MCP fixture worktree');

	my @req = (
		{ jsonrpc => '2.0', id => 1, method => 'tools/list' },
		{ jsonrpc => '2.0', id => 2, method => 'tools/call',
		  params => { name => 'jawnos_privacy_scope', arguments => { id => 'scopeflow01' } } },
		{ jsonrpc => '2.0', id => 3, method => 'tools/call',
		  params => { name => 'jawnos_privacy_scope', arguments => { id => 'scopeflow01', name => 'Ada' } } },
		{ jsonrpc => '2.0', id => 4, method => 'tools/call',
		  params => { name => 'jawnos_privacy_scope', arguments => { id => 'scopeflow02' } } },
		{ jsonrpc => '2.0', id => 5, method => 'tools/call',
		  params => { name => 'jawnos_privacy_scope', arguments => { id => 'scopeflow02', name => 'ada' } } },
		{ jsonrpc => '2.0', id => 6, method => 'tools/call',
		  params => { name => 'jawnos_privacy_scope', arguments => { id => 'scopeflow02', name => 'Bramble' } } },
		{ jsonrpc => '2.0', id => 7, method => 'tools/call',
		  params => { name => 'jawnos_team', arguments => { action => 'name', name => 'Cedar', worktree => 'task', scope => 'scopeflow01' } } },
		{ jsonrpc => '2.0', id => 8, method => 'tools/call',
		  params => { name => 'jawnos_team', arguments => { action => 'create', worktree => 'task', scope => 'scopeflow03' } } },
		{ jsonrpc => '2.0', id => 9, method => 'tools/call',
		  params => { name => 'jawnos_privacy_scope', arguments => { id => 'scopeflow03', name => 'Harbor' } } },
		{ jsonrpc => '2.0', id => 10, method => 'tools/call',
		  params => { name => 'jawnos_team', arguments => { action => 'list', worktree => 'task', scope => 'scopeflow03' } } },
		{ jsonrpc => '2.0', id => 11, method => 'tools/call',
		  params => { name => 'jawnos_time', arguments => { scope => 'scopeflow03' } } },
		{ jsonrpc => '2.0', id => 12, method => 'tools/call',
		  params => { name => 'jawnos_team', arguments => { action => 'create', name => 'Juniper', worktree => 'task', scope => 'scopeflow04' } } },
		{ jsonrpc => '2.0', id => 13, method => 'tools/call',
		  params => { name => 'jawnos_time', arguments => { scope => 'scopeflow05' } } },
	);
	my @saved;
	for my $k (qw(JAWNOS_MCP_LOG_OFF JAWNOS_WHERE_DB)) {
		push @saved, [ $k, defined $ENV{$k} ? $ENV{$k} : undef ];
		if ($k eq 'JAWNOS_MCP_LOG_OFF') { $ENV{$k} = '1' } else { delete $ENV{$k} }
	}
	my $old = Cwd::getcwd();
	chdir($repo) or die "chdir $repo: $!";
	my $in;
	my $outfh = gensym();
	my $errfh = gensym();
	my $pid = open3($in, $outfh, $errfh, $^X, "$repo/scripts/agent_write_mcp.pl");
	chdir($old);
	binmode($in, ':raw');
	binmode($outfh, ':raw');
	binmode($errfh, ':raw');
	my @msgs;
	for my $r (@req) {
		my $line = JSON::PP->new->utf8->encode($r) . "\n";
		my $off = 0;
		while ($off < length $line) {
			my $n = syswrite($in, $line, length($line) - $off, $off);
			die "write mcp request: $!" unless defined $n && $n > 0;
			$off += $n;
		}
		my $buf = '';
		my $sel = IO::Select->new($outfh, $errfh);
		while ($buf !~ /\n/) {
			my @ready = $sel->can_read(20);
			die 'timed out waiting for MCP response' unless @ready;
			for my $fh (@ready) {
				my $n = sysread($fh, my $chunk, 65536);
				if (!defined $n || $n == 0) { $sel->remove($fh); next; }
				$buf .= $chunk if fileno($fh) == fileno($outfh);
			}
		}
		my $msg = eval { JSON::PP->new->utf8->decode($buf) };
		push @msgs, defined $msg ? $msg : { parse_error => "$@" };
	}
	close $in;
	waitpid($pid, 0);
	for my $s (@saved) {
		if (defined $s->[1]) { $ENV{$s->[0]} = $s->[1] }
		else { delete $ENV{$s->[0]} }
	}

	my @tools = map { $_->{name} } @{ $msgs[0]{result}{tools} // [] };
	my ($ps_tool) = grep { ($_->{name} // '') eq 'jawnos_privacy_scope' } @{ $msgs[0]{result}{tools} || [] };
	my ($team_tool) = grep { ($_->{name} // '') eq 'jawnos_team' } @{ $msgs[0]{result}{tools} || [] };
	ok(exists $ps_tool->{inputSchema}{properties}{name}, 'jawnos_privacy_scope schema offers name');
	ok((grep { $_ eq 'name' } @{ $team_tool->{inputSchema}{properties}{action}{enum} || [] }),
		'jawnos_team schema offers the name action');
	ok(exists $team_tool->{inputSchema}{properties}{name}, 'jawnos_team schema offers name');

	my $t1 = $msgs[1]{result}{content}[0]{text} // '';
	is($msgs[1]{result}{isError}, 0, 'privacy scope without a name succeeds');
	like($t1, qr/privacy scope: scopeflow01/, 'the scope is returned');
	like($t1, qr/agent name: [A-Za-z][A-Za-z-]* \(given; choose another with jawnos_privacy_scope name:/,
		'an unnamed thread is given a name automatically and told it may choose another');
	unlike($t1, qr/agent name: none yet/, 'a fresh thread no longer starts unnamed');
	like($t1, qr/active names:/, 'the privacy scope answer lists the active names');
	unlike($t1, qr/name ideas:/, 'the privacy scope answer no longer lists 300 name ideas');
	my ($t1_agent) = $t1 =~ /agent id: (\S+)/;
	my ($t1_given) = $t1 =~ /agent name: ([A-Za-z][A-Za-z-]*) \(given/;
	ok(defined $t1_given && length $t1_given, 'the given name is reported');
	like($t1, qr/\Q$t1_given\E \(.+scopeflow01\)/, 'the given name is active on the board');

	my $t2 = $msgs[2]{result}{content}[0]{text} // '';
	is($msgs[2]{result}{isError}, 0, 'setting the name succeeds') or diag($t2);
	like($t2, qr/agent name: Ada/, 'the privacy scope answer shows the chosen name');
	unlike($t2, qr/\(given;/, 'choosing a new name replaces the given one');
	my $mcp_peasant = defined $t1_agent ? subs::agent_peasant_load("$repo/.git", $t1_agent) : undef;
	ok(ref $mcp_peasant eq 'HASH' && ($mcp_peasant->{status} // '') eq 'idle' && ($mcp_peasant->{name} // '') eq 'Cedar',
		'the privacy scope naming parks the agent in the peasantry at once and a later rename updates it');

	my $t3 = $msgs[3]{result}{content}[0]{text} // '';
	is($msgs[3]{result}{isError}, 0, 'a second thread gets its scope');
	like($t3, qr/Ada \(.+scopeflow01\)/, 'the active names include the first thread name and id');
	like($t3, qr/agent name: [A-Za-z][A-Za-z-]* \(given/, 'a second thread is also given a name');
	my ($t3_given) = $t3 =~ /agent name: ([A-Za-z][A-Za-z-]*) \(given/;
	ok(defined $t3_given && lc($t3_given) ne 'ada' && (!defined $t1_given || lc($t3_given) ne lc($t1_given)),
		'the given name is free and differs from the names in use');
	like($t3, qr/\Q$t3_given\E \(.+scopeflow02\)/, 'the second given name is active on the board');

	my $t4 = $msgs[4]{result}{content}[0]{text} // '';
	is($msgs[4]{result}{isError}, 1, 'a duplicate active name is refused with an error result');
	like($t4, qr/already used/, 'the duplicate refusal says the name is used');
	like($t4, qr/active names:.*Ada/, 'the duplicate refusal lists the active names');
	my ($t4_f) = $t4 =~ /recommended names: ([A-Za-z][A-Za-z-]*) \(female\)/;
	ok(defined $t4_f && length $t4_f && lc($t4_f) ne 'ada', 'the duplicate refusal recommends a free pair');

	my $t5 = $msgs[5]{result}{content}[0]{text} // '';
	is($msgs[5]{result}{isError}, 0, 'a fresh name succeeds after the refusal') or diag($t5);
	like($t5, qr/agent name: Bramble/, 'the second thread keeps its fresh name');

	my $t6 = $msgs[6]{result}{content}[0]{text} // '';
	is($msgs[6]{result}{isError}, 0, 'jawnos_team name sets a name through MCP') or diag($t6);
	like($t6, qr/"name":"Cedar"/, 'the team name action returns the stored name');
	like($t6, qr/Cedar/, 'the team name action text names the agent');
	like($t6, qr/"recommended_names":\{/, 'the team name answer carries the recommended names');
	my ($json6) = split /\n/, $t6, 2;
	my $j6 = eval { JSON::PP->new->utf8->decode($json6) };
	my $rn6 = (ref $j6 eq 'HASH' && ref $j6->{recommended_names} eq 'HASH') ? $j6->{recommended_names} : {};
	ok(defined $rn6->{female} && length $rn6->{female}
		&& defined $rn6->{male} && length $rn6->{male}
		&& lc($rn6->{female}) ne lc($rn6->{male}),
		'the team name answer recommends one female and one male name');
	ok(!exists $j6->{name_ideas}, 'the team name answer no longer carries 300 name ideas');

	my $t7 = $msgs[7]{result}{content}[0]{text} // '';
	is($msgs[7]{result}{isError}, 0, 'an unnamed thread can create a team as its leader') or diag($t7);
	like($t7, qr/team leader name: none yet/, 'an unnamed team leader is nudged to give itself a name');
	my $teams7 = subs::agent_team_list("$repo/.git") || [];
	my ($tm7) = grep { ref $_ eq 'HASH' && defined $_->{leader} && $_->{leader} =~ m{/scopeflow03$} } @$teams7;
	my $lead7 = $tm7 ? ($tm7->{leader} // '') : '';
	my $raw7 = ($tm7 && defined $tm7->{id})
		? eval { JSON::PP->new->utf8->decode(read_raw("$repo/.git/agent-claims/teams/$tm7->{id}.json")) } : undef;
	is((ref $raw7 eq 'HASH' && ref $raw7->{members}{$lead7} eq 'HASH')
		? ($raw7->{members}{$lead7}{name} // '') : '(missing)', '', 'the unnamed leader roster member carries no name');

	my $t8 = $msgs[8]{result}{content}[0]{text} // '';
	like($t8, qr/agent name: Harbor/, 'the team leader then gives itself a name');

	my $t9 = $msgs[9]{result}{content}[0]{text} // '';
	like($t9, qr/^Harbor: /m, 'a JSON tool answer carries the acting agent name on its footer');

	my $t10 = $msgs[10]{result}{content}[0]{text} // '';
	like($t10, qr/^Harbor: /, 'a plain-text tool answer is fronted with the acting agent name');

	my $t11 = $msgs[11]{result}{content}[0]{text} // '';
	like($t11, qr/"name":"Juniper"/, 'team create with name stamps the leader member name');
	unlike($t11, qr/team leader name: none yet/, 'a leader created with a name gets no naming nudge');

	my $t12 = $msgs[12]{result}{content}[0]{text} // '';
	unlike($t12, qr/^Harbor: /, 'an unnamed thread answer carries no name prefix');
}

done_testing();
