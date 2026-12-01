#!/usr/bin/perl
# tests-for: lib/JawnOS/Manager/Part13.pm
# covers:    A relay proves itself by its pinned signature against the row it
#            names, not by looking like a local press. peer_row_for_request
#            resolves source_signatorial to a roster row and verifies the
#            signature against it (the studio_remote_peer_ok test); a relay
#            that cannot be proved is refused by peer_action_gate instead of
#            falling through as a "local" caller and running the action.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;

use JawnOSTest;

require(root() . '/lib/JawnOS/Manager/Part13.pm');

package FakeController;
sub new {
	my ($class, %args) = @_;
	return bless {
		stash   => $args{'stash'}   || {},
		session => $args{'session'} || {},
		params  => $args{'params'}  || {},
	}, $class;
}
sub stash {
	my ($self, $key, $value) = @_;
	$self->{'stash'}->{$key} = $value if @_ > 2;
	return $self->{'stash'}->{$key};
}
sub session {
	my ($self, $key, $value) = @_;
	$self->{'session'}->{$key} = $value if @_ > 2;
	return $self->{'session'}->{$key};
}
sub param {
	my ($self, $key, $value) = @_;
	$self->{'params'}->{$key} = $value if @_ > 2;
	return $self->{'params'}->{$key};
}

package FakeQuery;
sub new { my ($class, $rows) = @_; return bless { rows => $rows }, $class }
sub hashes { return $_[0]->{'rows'} }
sub hash { return $_[0]->{'rows'}->[0] }

package main;
no warnings 'once';

our ($VERIFY_OK, $ALLOW) = (1, 1);
my $row = {
	uuid        => 'row-uuid-0001',
	signatorial => 'a1b2c3d4e5f6a7b8a1b2c3d4e5f6a7b8',
	pubkey      => 'PEM',
	grant_scope => 'resident',
};
my $roster = [ $row ];
my $keyless = {
	uuid        => 'row-uuid-0002',
	signatorial => 'c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3c3',
	pubkey      => '',
	grant_scope => 'resident',
};

{
	no warnings 'redefine';
	local *Manager::app_peer_ok = sub { 0 };
	local *subs::db_select = sub {
		my ($table) = @_;
		return FakeQuery->new([]) unless $table eq 'remote_machines';
		return FakeQuery->new($roster);
	};
	local *subs::peer_roster_row = sub {
		my ($sig) = @_;
		return $row if defined $sig && $sig eq $row->{'signatorial'};
		return $keyless if defined $sig && $sig eq $keyless->{'signatorial'};
		return undef;
	};
	local *subs::peer_verify = sub { return $VERIFY_OK ? 1 : 0 };
	local *subs::peer_action_scope = sub { return 'resident' };
	local *subs::peer_allows = sub { return $ALLOW ? 1 : 0 };

	# peer_row_for_request: the name locates the row, the signature proves it.
	my $local = FakeController->new;
	ok(!Manager::peer_row_for_request($local), 'a local request proves no peer row');

	my $good = FakeController->new(params => { source_signatorial => $row->{'signatorial'} });
	is(Manager::peer_row_for_request($good)->{'uuid'}, $row->{'uuid'},
		'a relay naming an enrolled signatorial is proved against that row');
	is($good->stash('peer_verified_key'), $row->{'uuid'},
		'and the row it is keyed by is left on the stash');

	$VERIFY_OK = 0;
	my $bad = FakeController->new(params => { source_signatorial => $row->{'signatorial'} });
	ok(!Manager::peer_row_for_request($bad),
		'a name alone is not proof when the signature does not verify');
	$VERIFY_OK = 1;

	my $unknown = FakeController->new(params => { source_signatorial => 'deadbeefdeadbeefdeadbeefdeadbeef' });
	ok(!Manager::peer_row_for_request($unknown),
		'a signatorial no row knows proves nothing');

	# A named row with no pinned key is not proof on the privileged rail, even
	# if a signature would verify; the key must already be pinned.
	my $keyless_req = FakeController->new(params => { source_signatorial => $keyless->{'signatorial'} });
	ok(!Manager::peer_row_for_request($keyless_req),
		'a named row without a pinned key is not proof here');

	# peer_action_gate: local presses pass, unproved relays are refused.
	ok(Manager::peer_action_gate(FakeController->new, 'resident'),
		'a local press with no peer row is still allowed');
	ok(Manager::peer_action_gate(FakeController->new(params => { remote_uuid => 'some-remote' }), 'resident'),
		'a local browser viewing another machine (remote_uuid alone) is still allowed');

	ok(!Manager::peer_action_gate(FakeController->new(params => { dissemination => 'yes' }), 'resident'),
		'a relay that proved no peer is refused, not run as local');
	ok(!Manager::peer_action_gate(FakeController->new(params => { relay_id => 'abc123' }), 'resident'),
		'and so is one that only carries a gossip id');
	ok(!Manager::peer_action_gate(FakeController->new(params => { source_signatorial => 'deadbeefdeadbeefdeadbeefdeadbeef' }), 'resident'),
		'and one naming a machine no row knows');
	ok(!Manager::peer_action_gate(FakeController->new(params => { source_signatorial => $keyless->{'signatorial'} }), 'resident'),
		'and one whose named row has no pinned key');

	my $proved = FakeController->new(params => { source_signatorial => $row->{'signatorial'} });
	ok(Manager::peer_action_gate($proved, 'resident'),
		'a relay proved against its named row passes the grant check');

	$ALLOW = 0;
	my $under = FakeController->new(params => { source_signatorial => $row->{'signatorial'} });
	ok(!Manager::peer_action_gate($under, 'trusted'),
		'and a proved peer still needs the rung the action wants');
	$ALLOW = 1;

	# A non-scalar name value is not a signatorial; the guard rejects it before
	# any roster read.
	my $ref_value = FakeController->new;
	$ref_value->{'params'}->{'source_signatorial'} = [ $row->{'signatorial'} ];
	ok(!Manager::peer_row_for_request($ref_value),
		'a non-scalar name value is not trusted');
}

done_testing();
