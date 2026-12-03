# tests-for: lib/JawnOS/Controller/manager_agent_tools.pm lib/JawnOS/Routes/manager_agent_tools.pm lib/JawnOS/Domain/AgentTools.pm lib/JawnOS/Domain/Remote.pm
# covers:    The build and merge relay: a proposal for another machine is sent
#            over the signed rail, the peer proves the caller and the name, and
#            only the named machine runs the Coding agent or the verified apply.
#            A binding merges here because it is data, not a repo change.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JSON::PP qw(encode_json);

my $root = "$FindBin::Bin/..";
require "$root/lib/JawnOS/Controller/manager_agent_tools.pm";

package FakeATController;
sub new {
	my ($class, %params) = @_;
	return bless { params => { %params }, json => undef, code => 0 }, $class;
}
sub param { return $_[0]->{params}{ $_[1] }; }
sub render { my ($self, %args) = @_; $self->{json} = $args{'json'}; return; }
sub rendered { my ($self, $code) = @_; $self->{code} = $code; return; }

package FakeQuery;
sub new { my ($class, $rows) = @_; return bless { rows => $rows }, $class; }
sub hashes { return $_[0]->{rows}; }

package main;

my (%CALLS, %ROWS, %FLAGS);

local *subs::signatorial_designer = sub { return 'selfsign' };
local *subs::machine_hostname = sub { return 'selfhost' };
local *subs::db_select = sub {
	my ($table, $cols, $where) = @_;
	if ($table eq 'remote_machines') {
		my $sign = $where && $where->{'signatorial'};
		return FakeQuery->new([
			$sign ? { signatorial => $sign, uuid => 'devuuid', connection => 'active', pubkey => 'KEY' } : (),
		]);
	}
	return FakeQuery->new([]);
};
local *subs::agent_tool_get = sub { return $ROWS{ $_[0] }; };
local *subs::agent_tool_transition = sub {
	my ($uuid, $to, $actor, $extra) = @_;
	$CALLS{'transition'} = [ $uuid, $to, $actor, $extra ];
	return { ok => 1, status => $to };
};
local *subs::agent_tool_build = sub { $CALLS{'build'} = 1; return { ok => 1 }; };
local *subs::agent_tool_merge = sub {
	my ($uuid, $opts) = @_;
	$CALLS{'merge'} = [ $uuid, $opts ];
	return { ok => 1, version => '1.0.1', device => $opts->{'device'} };
};
local *subs::remote_relay_request = sub {
	my ($c, $extra) = @_;
	$CALLS{'relay'} = $extra;
	return encode_json({
		ok => 1, status => 'building', builder => $extra->{'params'}->{'device'}, version => '1.0.1',
	});
};
local *subs::subprocessor = sub {
	my ($sub, $opts) = @_;
	$CALLS{'subprocessor'} = 1;
	return 1;
};
local *subs::peer_verify = sub { return $FLAGS{'verify'} ? 1 : 0; };
local *subs::peer_allows = sub { return $FLAGS{'allows'} ? 1 : 0; };

# ---- a build on another machine relays the work ------------------------
{
	%CALLS = ();
	my $c = FakeATController->new(uuid => 'tool1', device => 'devsign');
	Manager::action_86202($c);
	is_deeply($CALLS{'relay'}->{'params'},
		{ action => 'build', uuid => 'tool1', device => 'devsign', source_signatorial => 'selfsign' },
		'the build relays the action, the id, the machine and the caller');
	is($CALLS{'relay'}->{'url'}, '/manager/agent_tools/relay', 'to the peer relay route');
	is($CALLS{'relay'}->{'remote_uuid'}, 'devuuid', 'to the machine roster uuid');
	ok($CALLS{'transition'}, 'the row is claimed building before the request');
	ok(!$CALLS{'subprocessor'}, 'nothing is built on this machine');
	is($c->{'json'}->{'status'}, 'building', 'the panel is told the build is in flight');
}

# ---- a build on this machine is local ----------------------------------
{
	%CALLS = ();
	my $c = FakeATController->new(uuid => 'tool1', device => 'selfsign');
	Manager::action_86202($c);
	ok($CALLS{'subprocessor'}, 'a local build schedules the Coding agent');
	ok(!$CALLS{'relay'}, 'and does not relay');
	is($c->{'json'}->{'status'}, 'building', 'the local build answers building');
}

# ---- a patch merge on another machine relays ---------------------------
{
	%CALLS = ();
	%ROWS = ( tool2 => { kind => 'patch', status => 'approved' } );
	my $c = FakeATController->new(uuid => 'tool2', device => 'devsign');
	Manager::action_86205($c);
	is($CALLS{'relay'}->{'params'}->{'action'}, 'merge', 'a patch merge relays');
	ok(!$CALLS{'merge'}, 'and does not apply here');
}

# ---- a binding merges here, whatever the picker says -------------------
{
	%CALLS = ();
	%ROWS = ( tool3 => { kind => 'binding', status => 'approved' } );
	my $c = FakeATController->new(uuid => 'tool3', device => 'devsign');
	Manager::action_86205($c);
	ok($CALLS{'merge'}, 'a binding merges locally');
	ok(!$CALLS{'relay'}, 'and never needs a repo');
}

# ---- the relay route refuses an unproved peer --------------------------
{
	%FLAGS = ( verify => 0, allows => 1 );
	%CALLS = ();
	%ROWS = ( tool1 => { kind => 'patch', status => 'proposed' } );
	my $c = FakeATController->new(
		source_signatorial => 'devsign', uuid => 'tool1', action => 'build', device => 'selfsign',
	);
	Manager::action_86207($c);
	is($c->{'code'}, 403, 'an unsigned relay is refused');
}

# ---- a proved peer may not ask another machine's name ------------------
{
	%FLAGS = ( verify => 1, allows => 1 );
	%CALLS = ();
	%ROWS = ( tool1 => { kind => 'patch', status => 'proposed' } );
	my $c = FakeATController->new(
		source_signatorial => 'devsign', uuid => 'tool1', action => 'build', device => 'othersign',
	);
	Manager::action_86207($c);
	is($c->{'json'}->{'error'}, 'this is not the machine the request named',
		'the named machine must be this one');
}

# ---- a proved peer builds here -----------------------------------------
{
	%FLAGS = ( verify => 1, allows => 1 );
	%CALLS = ();
	%ROWS = ( tool1 => { kind => 'patch', status => 'proposed' } );
	my $c = FakeATController->new(
		source_signatorial => 'devsign', uuid => 'tool1', action => 'build', device => 'selfsign',
	);
	Manager::action_86207($c);
	ok($CALLS{'subprocessor'}, 'a signed, named build schedules here');
	is($c->{'json'}->{'builder'}, 'selfsign', 'and names the builder');
}

# ---- a proved peer merges here -----------------------------------------
{
	%FLAGS = ( verify => 1, allows => 1 );
	%CALLS = ();
	%ROWS = ( tool2 => { kind => 'patch', status => 'approved' } );
	my $c = FakeATController->new(
		source_signatorial => 'devsign', uuid => 'tool2', action => 'merge', device => 'selfsign',
	);
	Manager::action_86207($c);
	ok($CALLS{'merge'}, 'a signed, named merge applies here');
	is($CALLS{'merge'}->[1]->{'device'}, 'selfsign', 'on this machine');
	is($c->{'json'}->{'version'}, '1.0.1', 'and returns the applied version');
}

done_testing();
