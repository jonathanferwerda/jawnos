#!/usr/bin/perl
# suite: fresh-perl
# tests-for: lib/JawnOS/Domain/AgentNames.pm lib/JawnOS/Domain/Loader.pm scripts/agent_teams.pl docs/agent-teams.md docs/AGENTS-concurrency.md
# covers:    Agent name expiry: the active window is one hour and only live
#            board presence keeps a name active (an unexpired peasant lease, a
#            non-stale team member, or a claim pulse inside its lease);
#            agent_name_prune removes inactive records and force prune keeps
#            only live names, exposed by agent_teams.pl name prune [--force].

use strict;
use warnings;

use Cwd qw(abs_path);
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use FindBin;
use IPC::Open3 qw(open3);
use JSON::PP ();
use Symbol qw(gensym);
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
require "$root/lib/JawnOS/Domain/AgentNames.pm";

my $JSON = JSON::PP->new->utf8->canonical;

sub put_file {
	my ($path, $content) = @_;
	open(my $fh, '>:raw', $path) or die "open $path: $!";
	print $fh $content;
	close $fh;
}

sub fresh_board {
	my $common = tempdir(CLEANUP => 1);
	make_path("$common/agent-claims/peasants", "$common/agent-claims/teams");
	return $common;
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

is(subs::agent_name_active_secs(), 3600, 'the name active window is one hour');

# ---- an expired peasant lease does not keep a name active -------------------
{
	my $common = fresh_board();
	my ($r, $e) = subs::agent_name_set($common, 'mcp:zed/old', 'Old', now => 10000, no_park => 1);
	ok($r && !$e, 'a name is set for the old agent') or diag($e // '');
	put_file("$common/agent-claims/peasants/old.json", $JSON->encode({
		agent => 'mcp:zed/old', name => 'Old', status => 'idle',
		lease_ttl => 1800, lease_until => 10010, last_seen => 10000,
		parked_at => 10000, updated_at => 10000,
	}));
	my $rows = subs::agent_name_list($common, now => 14000);
	ok(!grep({ lc($_->{name}) eq 'old' } @$rows),
		'an expired peasant lease does not keep the name active past the one-hour window');
	my ($take, $terr) = subs::agent_name_set($common, 'mcp:zed/new', 'Old', now => 14000, no_park => 1);
	ok($take && !$terr && ($take->{taken_from} // '') eq 'mcp:zed/old',
		'the expired name can be taken over') or diag($terr // '');
}

# ---- a stale claim pulse does not keep a name active; a live one does -------
{
	my $common = fresh_board();
	subs::agent_name_set($common, 'mcp:zed/claimold', 'ClaimOld', now => 10000, no_park => 1);
	put_file("$common/agent-claims/00000001.json", $JSON->encode({
		id => '00000001', agent => 'mcp:zed/claimold', phase => 'working',
		updated => 14000, pulse => 12000, lease_ttl => 1800,
	}));
	my $rows = subs::agent_name_list($common, now => 14000);
	ok(!grep({ lc($_->{name}) eq 'claimold' } @$rows),
		'a claim whose pulse stopped past its lease does not keep the name active');
}
{
	my $common = fresh_board();
	subs::agent_name_set($common, 'mcp:zed/claimlive', 'ClaimLive', now => 10000, no_park => 1);
	put_file("$common/agent-claims/00000002.json", $JSON->encode({
		id => '00000002', agent => 'mcp:zed/claimlive', phase => 'working',
		updated => 14000, pulse => 13990, lease_ttl => 1800,
	}));
	my $rows = subs::agent_name_list($common, now => 14000);
	ok(scalar(grep { lc($_->{name}) eq 'claimlive' } @$rows),
		'a claim pulse inside its lease keeps the name active');
}

# ---- prune removes inactive names; force keeps only live board presence -----
{
	my $common = fresh_board();
	subs::agent_name_set($common, 'mcp:zed/recent', 'Recent', now => 14000, no_park => 1);
	subs::agent_name_set($common, 'mcp:zed/gone', 'Gone', now => 10000, no_park => 1);
	subs::agent_name_set($common, 'mcp:zed/kept', 'Kept', now => 10000, no_park => 1);
	put_file("$common/agent-claims/peasants/kept.json", $JSON->encode({
		agent => 'mcp:zed/kept', name => 'Kept', status => 'idle',
		lease_ttl => 1800, lease_until => 15000, last_seen => 14000,
		parked_at => 14000, updated_at => 14000,
	}));
	my ($removed, $err) = subs::agent_name_prune($common, now => 14000);
	ok(ref $removed eq 'ARRAY' && !$err, 'the default prune runs') or diag($err // '');
	is_deeply([ sort @{ $removed || [] } ], ['Gone'],
		'the default prune removes only names past the active window without live presence');
	my ($forced, $ferr) = subs::agent_name_prune($common, now => 14000, force => 1);
	ok(ref $forced eq 'ARRAY' && !$ferr, 'the force prune runs') or diag($ferr // '');
	is_deeply([ sort @{ $forced || [] } ], ['Recent'],
		'force prune removes recent names with no live board presence');
	my $rows = subs::agent_name_list($common, now => 14000, all => 1);
	is_deeply([ sort map { $_->{name} } @$rows ], ['Kept'],
		'the name with a live peasant lease survives the force prune');
}

# ---- CLI name prune --force -------------------------------------------------
{
	my $common = fresh_board();
	subs::agent_name_set($common, 'mcp:zed/cli-gone', 'CliGone', now => time() - 7200, no_park => 1);
	my ($rc, $out, $err) = run_cmd($root, { AGENT_TEAMS_COMMON => $common },
		$^X, "$root/scripts/agent_teams.pl", 'name', 'prune', '--force', '--json');
	is($rc, 0, 'agent_teams.pl name prune --force exits 0') or diag($err // '');
	my $j = eval { $JSON->decode($out // '') };
	ok(ref $j eq 'HASH' && $j->{'ok'}, 'the prune prints the JSON result')
		or diag($out // '');
	is_deeply([ sort @{ $j->{'removed'} || [] } ], ['CliGone'],
		'the CLI removes the absent name');
	my ($rc2, $out2) = run_cmd($root, { AGENT_TEAMS_COMMON => $common },
		$^X, "$root/scripts/agent_teams.pl", 'name', 'prune', '--force', '--name', 'Nope', '--json');
	isnt($rc2, 0, 'name prune refuses a --name combination');
}

done_testing();
