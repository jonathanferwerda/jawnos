# tests-for: lib/JawnOS/Domain/Pay2.pm lib/JawnOS/Controller/manager_misc2.pm lib/JawnOS/Routes/manager_misc2.pm perl/help.pl lib/JawnOS/Domain/Target.pm
# covers:    The house volume relay behind POST /manager/volume/set. The route
#            accepts a level, a delta and a leading plus, and refuses a value
#            that is not a number. The relay reads a delta against the current
#            level, applies a direct level, and when this machine's sink did not
#            take the write (no mixer, or a refused set) falls back to the active
#            peers that do have one instead of failing a "self" tap. With no
#            peer it returns a named error ("no mixer" or "the volume could not
#            be set"). A repeated id is a no-op. The delta rule is unchanged: a
#            delta with no current level is never resolved locally, only
#            forwarded.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../lib", "t/lib";
use Test::More;
use File::Temp qw(tempfile);
use Mojo::SQLite;
use Mojo::Collection;
use Mojolicious;
use Mojo::Transaction::HTTP;
use JawnOSTest;

require 'JawnOS/Controller/manager_misc2.pm';
require './perl/help.pl';

# --- a stand-in peer agent ---------------------------------------------------
{
	package FakeUA;
	sub new {
		my ($class, %arg) = @_;
		return bless { posted => [], ok => exists $arg{'ok'} ? $arg{'ok'} : 1 }, $class;
	}
	sub connect_timeout    { return $_[0] }
	sub inactivity_timeout { return $_[0] }
	sub insecure           { return $_[0] }
	sub post {
		my ($self, $url, $how, $form) = @_;
		push @{$self->{'posted'}}, { url => $url, form => { %{$form || {}} } };
		return FakeTx->new($self->{'ok'});
	}
}
{
	package FakeTx;
	sub new { return bless { ok => $_[1] }, $_[0] }
	sub result { return FakeRes->new($_[0]->{'ok'}) }
}
{
	package FakeRes;
	sub new { return bless { ok => $_[1] }, $_[0] }
	sub is_success { return $_[0]->{'ok'} ? 1 : 0 }
}

# --- a throwaway cache table for the id claim --------------------------------
my ($fh, $dbfile) = tempfile('jawnos-volume-679-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table cache (uuid text unique, context text, app text, '
	. 'server_time text, timestamp text, device text)');
my @st = stat($dbfile);
$gb::database_holder = {
	server_time => &subs::rightNow(),
	database    => $dbfile,
	db          => $db,
	dbh         => $db->dbh,
	sql         => $sql,
	pid         => $$,
	dev         => $st[0],
	ino         => $st[1],
};
$subs::say_quiet = 1;

# Load the real module before shadowing its primitives.
subs::preload('volume_relay');

{
	no warnings 'redefine';
	my @set;
	my @roster;
	my $get_level = 40;
	my $set_ok = 1;
	my $ua;

	local *subs::clock_system_volume_get = sub { return $get_level };
	local *subs::clock_system_volume_set = sub { push @set, $_[0]; return $set_ok };
	local *subs::signatorial_designer = sub { return 'me-sig' };
	local *subs::remote_machine_lister = sub {
		my $args = shift || {};
		my @rows = @roster;
		@rows = grep { ($_->{'connection'} || '') eq $args->{'connection'} } @rows if $args->{'connection'};
		@rows = grep { ($_->{'signatorial'} || '') eq $args->{'signatorial'} } @rows if $args->{'signatorial'};
		return [ @rows ];
	};
	local *subs::remote_useragent_maker = sub { return { ua => $ua, manager => 'https://192.168.1.123:45545' } };
	# The real subprocessor forks; run the fan-out inline so the test can read it.
	local *subs::subprocessor = sub { my ($sub) = @_; $sub->() if $sub; return 1 };


	# --- a delta ------------------------------------------------------------
	@set = ();
	@roster = ();
	$get_level = 40;
	$set_ok = 1;
	my $r = subs::volume_relay({ id => 'delta-1', to => 'self', data => { delta => 10 } }, {});
	is($r->{'ok'}, 1, 'a delta is applied');
	is_deeply(\@set, [50], 'against the level the room is on now');
	is($r->{'volume'}, 50, 'and the result carries the new level');

	# --- a direct level -----------------------------------------------------
	@set = ();
	$r = subs::volume_relay({ id => 'direct-1', to => 'self', data => { volume => 55 } }, {});
	is($r->{'ok'}, 1, 'a direct level is applied');
	is_deeply(\@set, [55], 'with the level as given');

	# --- a delta for the house, with a peer ---------------------------------
	@set = ();
	@roster = (
		{ signatorial => 'peer-a', hostname => 'Laptop', connection => 'active',
		  manager => 'https://192.168.1.123:45545' },
	);
	$ua = FakeUA->new;
	$r = subs::volume_relay({ id => 'all-1', to => 'all', data => { delta => 10 } }, {});
	is($r->{'ok'}, 1, 'an all-target delta applies locally and forwards');
	is_deeply($r->{'forwarded'}, ['peer-a'], 'to the active peer');
	is($ua->{'posted'}[0]->{'form'}{'volume'}, 50, 'the peer gets the resolved level');

	# --- a local failure, with a peer: fall back to the house ---------------
	# No mixer on this machine: the delta cannot be resolved here, but a peer
	# with a sink can. The tap must not stop at "no mixer".
	@set = ();
	$ua = FakeUA->new;
	$get_level = undef;
	$set_ok = 0;
	$r = subs::volume_relay({ id => 'self-nomixer-peer', to => 'self', data => { delta => 5 } }, {});
	is($r->{'ok'}, 1, 'a self target with no mixer forwards to the house');
	is($r->{'fellback'}, 'all', 'and reports the house fallback');
	is_deeply($r->{'forwarded'}, ['peer-a'], 'to the peer with a sink');
	is_deeply(\@set, [], 'nothing is set on the machine without a mixer');
	ok(!exists $r->{'error'}, 'and no error is reported');
	is($ua->{'posted'}[0]->{'form'}{'delta'}, 5, 'the unresolved delta is forwarded as it came');
	ok(!exists $ua->{'posted'}[0]->{'form'}{'volume'}, 'not as a guessed level');

	# A sink that is present but refuses the write also falls back, carrying the
	# level it resolved here.
	@set = ();
	$ua = FakeUA->new;
	$get_level = 40;
	$set_ok = 0;
	$r = subs::volume_relay({ id => 'self-refused-peer', to => 'self', data => { delta => 5 } }, {});
	is($r->{'ok'}, 1, 'a refused local set still reaches the house');
	is_deeply(\@set, [45], 'the local set was attempted');
	is($ua->{'posted'}[0]->{'form'}{'volume'}, 45, 'and the peer gets the resolved level');

	# --- a local failure, no peer: a named error ----------------------------
	@set = ();
	@roster = ();
	$ua = FakeUA->new;
	$get_level = undef;
	$set_ok = 0;
	$r = subs::volume_relay({ id => 'self-nomixer-1', to => 'self', data => { delta => 5 } }, {});
	is($r->{'ok'}, 0, 'a delta with no mixer and no peer fails');
	is($r->{'error'}, 'no mixer', 'and names the cause');
	is_deeply(\@set, [], 'nothing is set');

	@set = ();
	$get_level = 40;
	$set_ok = 0;
	$r = subs::volume_relay({ id => 'self-refused-1', to => 'self', data => { delta => 5 } }, {});
	is($r->{'ok'}, 0, 'a refused local set with no peer fails');
	is($r->{'error'}, 'the volume could not be set', 'and says the set failed, not "no mixer"');

	# --- a duplicate id -----------------------------------------------------
	@set = ();
	@roster = ();
	$get_level = 40;
	$set_ok = 1;
	$r = subs::volume_relay({ id => 'same-tap', to => 'self', data => { delta => 5 } }, {});
	is($r->{'ok'}, 1, 'the first copy applies');
	my $again = subs::volume_relay({ id => 'same-tap', to => 'self', data => { delta => 5 } }, {});
	is($again->{'duplicate'}, 1, 'the same id is a duplicate');
	is_deeply(\@set, [45], 'the sink moved only once');

	# --- the route: accepts volume, delta and a leading plus, refuses text --
	my $captured;
	local *subs::volume_relay = sub { $captured = $_[0]; return { ok => 1, volume => 40 } };
	sub call_volume {
		my (%params) = @_;
		my $app = Mojolicious->new(quiet => 1);
		my $tx = Mojo::Transaction::HTTP->new;
		$tx->req->method('POST');
		$tx->req->url->path('/manager/volume/set');
		$tx->req->headers->content_type('application/x-www-form-urlencoded');
		$tx->req->body(join('&', map { $_ . '=' . $params{$_} } sort keys %params));
		my $c = $app->build_controller($tx);
		Manager::action_45412($c);
		return ($c->res->json, $captured);
	}

	my ($res, $relay) = call_volume(delta => '%2B10', target => 'self');
	is($res->{'ok'}, 1, 'delta=+10 is accepted');
	is($relay->{'data'}{'delta'}, '10', 'the leading plus is stripped before the relay');
	is($relay->{'to'}, 'self', 'the target still reaches the relay');

	($res, $relay) = call_volume(volume => '31', target => 'self');
	is($res->{'ok'}, 1, 'volume=31 is accepted');
	is($relay->{'data'}{'volume'}, '31', 'the level reaches the relay');

	($res, $relay) = call_volume(volume => '%2B40', target => 'all');
	is($res->{'ok'}, 1, 'volume=+40 is accepted');
	is($relay->{'data'}{'volume'}, '40', 'and normalized');

	($res, $relay) = call_volume(delta => '-10');
	is($res->{'ok'}, 1, 'a negative delta still works');
	is($relay->{'data'}{'delta'}, '-10', 'and is unchanged');

	($res, $relay) = call_volume(delta => 'abc');
	is($res->{'ok'}, 0, 'a non-numeric delta is refused');
	like($res->{'error'}, qr/level or a change/, 'with the route\'s own error');

}

# --- a target that cannot run the action is left out ---------------------
# The volume action declares applies computer/server/mobile; a microcontroller
# peer has no mixer and must be named, not sent a write it cannot take.
{
	no warnings 'redefine';
	my $ua = FakeUA->new;
	my @roster = (
		{ signatorial => 'peer-deck', hostname => 'Deck', device => 'microcontroller',
		  connection => 'active', manager => 'https://192.168.1.123:45545' },
		{ signatorial => 'peer-pc', hostname => 'Laptop', device => 'computer',
		  connection => 'active', manager => 'https://192.168.1.123:45545' },
	);
	local *subs::clock_system_volume_get = sub { 40 };
	local *subs::clock_system_volume_set = sub { 1 };
	local *subs::signatorial_designer = sub { 'me-sig' };
	local *subs::remote_machine_lister = sub { [ @roster ] };
	local *subs::remote_useragent_maker = sub { { ua => $ua, manager => 'https://192.168.1.123:45545' } };
	local *subs::subprocessor = sub { my ($s) = @_; $s->() if $s; return 1 };
	my $r = subs::volume_relay({ id => 'applies-1', to => 'all', data => { volume => 60 } }, {});
	is_deeply($r->{'forwarded'}, ['peer-pc'], 'a microcontroller peer is not sent a mixer write');
	is(scalar(grep { ($_->{'reason'} // '') eq 'not_applicable' } @{ $r->{'skipped'} || [] }), 1,
		'and the deck is named as skipped');
}

done_testing();
