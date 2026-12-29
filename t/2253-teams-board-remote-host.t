#!/usr/bin/perl
# tests-for: lib/JawnOS/Controller/manager_intelligence.pm lib/JawnOS/Controller/manager_agent_host.pm docs/agent-teams.md docs/roadmap-slices.md docs/AGENTS-concurrency.md
# covers:    IDE Claims -> Teams on a laptop whose claim board is relayed from
#            its coding host. A local team write (Add team, Add worker, move,
#            delete, Play, report, feedback) creates files the relayed board
#            never shows, so every Teams-board action forwards to the host that
#            owns the board over POST /manager/agent/host/claims with no_relay,
#            and the host dispatches the operation back to the same controller
#            action.

use strict;
use warnings;

use FindBin;
use File::Slurp qw(read_file);
use Mojo::Parameters;
use Test::More;

my $root = "$FindBin::Bin/..";
chdir $root or die "cannot chdir to $root: $!";

require './lib/JawnOS/Controller/manager_intelligence.pm';

my $ctrl_src  = read_file("$root/lib/JawnOS/Controller/manager_intelligence.pm");
my $host_src  = read_file("$root/lib/JawnOS/Controller/manager_agent_host.pm");
my $docs      = read_file("$root/docs/agent-teams.md");
my $roadmap   = read_file("$root/docs/roadmap-slices.md");

package FakeReq;
sub new {
	my ($class, $query) = @_;
	return bless { params => Mojo::Parameters->new($query || '') }, $class;
}
sub params { return $_[0]->{'params'}; }

package FakeController;
sub new {
	my ($class, $query) = @_;
	return bless { req => FakeReq->new($query), out => undef, status => undef }, $class;
}
sub param {
	my ($self, $name) = @_;
	return $self->{'req'}->params->param($name);
}
sub req { return $_[0]->{'req'}; }
sub render {
	my ($self, %a) = @_;
	$self->{'out'} = $a{'json'};
	$self->{'status'} = $a{'status'};
	return 1;
}
sub out { return $_[0]->{'out'}; }
sub status { return $_[0]->{'status'}; }

package main;

ok(Manager->can('_claims_team_forward'), 'the controller defines the Teams-board forward helper');

my @calls;
{
	no warnings 'redefine';
	local *subs::intelligence_claim_remote_host = sub { return 'devhost' };
	local *subs::agent_host_forward = sub {
		my ($host, $method, $path, $form) = @_;
		push @calls, { host => $host, method => $method, path => $path, form => $form };
		return { ok => 1, team => 'web7', roster => { id => 'web7' } };
	};
	my $c = FakeController->new('leader=alice&team=web7&root_job=00000560&signatorial=laptop');
	my $handled = Manager::_claims_team_forward($c, 'team_create');
	is($handled, 1, 'the Teams action is forwarded when this checkout has no claim board');
	is($calls[0]{'host'}, 'devhost', 'the forward names the coding host that owns the board');
	is($calls[0]{'method'}, 'post', 'the forward is posted on the signed host rail');
	is($calls[0]{'path'}, '/manager/agent/host/claims', 'the forward uses the host claims route');
	is($calls[0]{'form'}{'op'}, 'team_create', 'the forward names the operation');
	is($calls[0]{'form'}{'leader'}, 'alice', 'the leader field travels');
	is($calls[0]{'form'}{'team'}, 'web7', 'the team field travels');
	is($calls[0]{'form'}{'root_job'}, '00000560', 'every form field travels');
	is($calls[0]{'form'}{'no_relay'}, 1, 'the relayed action cannot bounce back');
	ok(!exists $calls[0]{'form'}{'signatorial'}, 'the peer signature is not sent as an action field');
	is($c->status, 200, 'the peer answer is rendered with its status');
	is_deeply($c->out, { ok => 1, team => 'web7', roster => { id => 'web7' } },
		'the peer JSON answer is passed through unchanged');
}

# no_relay keeps a relayed request on the host local; a local board never forwards.
{
	no warnings 'redefine';
	my $forwarded = 0;
	local *subs::intelligence_claim_remote_host = sub { return 'devhost' };
	local *subs::agent_host_forward = sub { $forwarded++; return { ok => 1 } };
	my $c = FakeController->new('leader=alice&no_relay=1');
	is(Manager::_claims_team_forward($c, 'team_create'), 0, 'a relayed request with no_relay stays local');
	is($forwarded, 0, 'the host does not forward the action back');
	is($c->out, undef, 'no reply is rendered when the request is handled locally');

	local *subs::intelligence_claim_remote_host = sub { return '' };
	my $local = FakeController->new('leader=alice');
	is(Manager::_claims_team_forward($local, 'team_create'), 0, 'a checkout that owns the board handles the action locally');
	is($forwarded, 0, 'nothing is forwarded when the local board owns the claims');
}

# A refusal from the peer travels back with its reason and a 400 status.
{
	no warnings 'redefine';
	local *subs::intelligence_claim_remote_host = sub { return 'devhost' };
	local *subs::agent_host_forward = sub { return { ok => 0, error => 'team id is invalid' } };
	my $c = FakeController->new('leader=&team=web8');
	is(Manager::_claims_team_forward($c, 'team_create'), 1, 'the refusal is still handled by the forward');
	is($c->out->{'ok'}, 0, 'the refusal says not ok');
	is($c->out->{'error'}, 'team id is invalid', 'the peer refusal is passed through');
	is($c->status, 400, 'a refusal renders as 400');
}

# A transport error becomes a normal refusal rather than a hang.
{
	no warnings 'redefine';
	local *subs::intelligence_claim_remote_host = sub { return 'devhost' };
	local *subs::agent_host_forward = sub { return { error => 'the peer did not answer' } };
	my $c = FakeController->new('leader=alice');
	is(Manager::_claims_team_forward($c, 'team_create'), 1, 'the failed forward answers the browser');
	is($c->out->{'ok'}, 0, 'a transport failure is refused');
	like($c->out->{'error'} // '', qr/peer did not answer/, 'the transport reason is passed through');
	is($c->status, 400, 'a transport failure renders as 400');
}

# Every Teams-board action forwards with its own operation name, and the host
# maps that operation back to the same action.
my @ops = (
	['team_assign',      '92024'],
	['team_return',      '92025'],
	['team_move',        '92026'],
	['team_leader',      '92027'],
	['team_create',      '92029'],
	['peasant_register', '92030'],
	['peasant_remove',   '92033'],
	['team_delete',      '92032'],
	['team_close',       '92034'],
	['team_close_check', '92045'],
	['team_assign_job',  '92035'],
	['team_assignment',  '92036'],
	['teams_list',       '92037'],
	['team_queue',       '92038'],
	['team_play',        '92039'],
	['team_stop',        '92040'],
	['team_prompt',      '92044'],
	['claim_report',     '92041'],
	['feedback_job',     '92042'],
	['feedback_status',  '92043'],
);
for my $pair (@ops) {
	my ($op, $line) = @{$pair};
	like($ctrl_src,
		qr/sub action_$line \{\n\tmy \$c = shift;\n\treturn if _claims_team_forward\(\$c, '\Q$op\E'\);/,
		"action_$line forwards the $op operation");
	like($host_src, qr/\b\Q$op\E\s*=>\s*'action_$line'/,
		"the host claims route dispatches $op to action_$line");
	ok(Manager->can("action_$line"), "action_$line is defined for the host dispatch");
}

like($ctrl_src, qr/\$c->req->params->pairs/, 'the forward copies every request form field');
like($ctrl_src, qr/intelligence_claim_remote_host/, 'the forward finds the host that owns the claim board');
like($host_src, qr/Manager->can\(\$action\)/, 'the host resolves the team operation to its controller action');

like($docs, qr/Teams-board actions land on the coding host/,
	'docs/agent-teams.md describes the Teams-board relay');
like($roadmap, qr/Teams-board actions travel the same signed relay rail/,
	'docs/roadmap-slices.md records the Teams-board relay');

# A refusal must answer once: rendering a second time aborts the response, so the
# relayed peer request waits until its 10s inactivity timeout.
like($ctrl_src,
	qr/if \(!\$roster \|\| \(defined \$err && length \$err\)\) \{\n\t\t\$c->render\(json => \{ ok => 0, error => \(\$err \|\| 'could not create the team'\) \}, status => 400\);\n\t\treturn;\n\t\}/,
	'an add-team refusal returns after rendering once');
like($ctrl_src,
	qr/if \(!\$roster \|\| \(defined \$err && length \$err\)\) \{\n\t\t\$c->render\(json => \{ ok => 0, error => \(\$err \|\| 'could not delete the team'\) \}, status => 400\);\n\t\treturn;\n\t\}/,
	'a delete-team refusal returns after rendering once');
unlike($ctrl_src, qr/\$c->render\(json => \{ ok => 0, error => '[^']*', status => 400\)\n\t\t(?:unless|if) /,
	'no Teams-board refusal renders and then falls through to a second render');

done_testing();
