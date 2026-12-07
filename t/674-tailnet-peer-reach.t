# tests-for: lib/JawnOS/Domain/Warehouse.pm lib/JawnOS/Controller/manager_misc13.pm lib/JawnOS/Domain/Loader.pm
# covers:    the inbound half of the tailnet check. A self-connection proves
#            only that the app's engine answers itself; a peer's dial-back is
#            what proves a peer can reach this machine. The watcher asks a peer
#            (tailnet_peer_reach), and the peer runs the probe behind
#            /manager/health?probe=yes, dialling the caller's own roster address
#            and never one the caller hands over.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;
use RepoSource;

my $root = repo_root();
require "$root/lib/JawnOS/Controller/manager_misc13.pm";

subs::preload(qw(tailnet_peer_reach tailnet_reach_probe));

# A response as the peer's UA hands it back.
{ package FakeRes;
  sub new { my ($class, $body) = @_; return bless { body => $body }, $class }
  sub is_success { return 1 }
  sub body { return $_[0]->{'body'} }
}
{ package FakeTx;
  sub new { my ($class, $body) = @_; return bless { body => $body }, $class }
  sub result {
      my ($self) = @_;
      return undef unless defined $self->{'body'};
      return FakeRes->new($self->{'body'});
  }
}
# A peer UA: each get() consumes the next scripted body. An undef body is a
# peer that did not answer.
{ package FakeUA;
  sub new { my ($class, $answers) = @_; return bless { answers => $answers, urls => [], at => 0 }, $class }
  sub connect_timeout { return $_[0] }
  sub inactivity_timeout { return $_[0] }
  sub request_timeout { return $_[0] }
  sub get {
      my ($self, $url) = @_;
      push @{ $self->{'urls'} }, $url;
      my $body = $self->{'answers'}->[ $self->{'at'}++ ];
      return FakeTx->new($body);
  }
}
{ package FakeRows;
  sub new { my ($class, $rows) = @_; return bless { rows => $rows }, $class }
  sub hashes { return $_[0]->{'rows'} }
}
{ package FakeCtrl;
  sub new { my ($class, %arg) = @_; return bless { params => $arg{'params'} || {}, json => undef, code => 0 }, $class }
  sub param {
      my ($self, $key, $value) = @_;
      if (@_ > 2) { $self->{'params'}->{$key} = $value; return; }
      return $self->{'params'}->{$key};
  }
  sub render { my ($self, %arg) = @_; $self->{'json'} = $arg{'json'}; return }
  sub rendered { my ($self, $code) = @_; $self->{'code'} = $code; return }
  sub stash { return undef }
}

# ------------------------------------------------ the probe, for real ----
{
	require IO::Socket::INET;
	my $server = IO::Socket::INET->new(
		LocalAddr => '127.0.0.1', LocalPort => 0,
		Proto => 'tcp', Listen => 5, ReuseAddr => 1,
	) or die "cannot listen: $!";
	my $port = $server->sockport;
	is(subs::tailnet_reach_probe('127.0.0.1', $port), 1, 'a listener proves the address is live');
	close $server;
	is(subs::tailnet_reach_probe('127.0.0.1', $port), 0, 'a closed port does not');
}

# ------------------------------------------- asking a peer to dial back ----
my $me = sub { return 'me' };

{
	my $ua = FakeUA->new([ '{"reach_tailnet":0}' ]);
	local *subs::signatorial_designer = $me;
	local *subs::db_select = sub {
		return FakeRows->new([
			{ connection => 'active', signatorial => 'peer1', manager => 'https://peer1:45545', port => 45545 },
		]);
	};
	local *subs::peer_useragent = sub {
		my ($rm) = @_;
		return ($ua, { manager => $rm->{'manager'} });
	};
	is(subs::tailnet_peer_reach('100.64.0.9', 45545), 0, 'a peer that cannot reach the address says 0');
	is(scalar @{ $ua->{'urls'} }, 1, 'the peer was asked once');
	like($ua->{'urls'}->[0], qr{/manager/health\?signatorial=me&probe=yes\z},
		'on the health route with the probe flag');
}

{
	# An older peer answers without reach_tailnet; a later peer may still say.
	my $ua = FakeUA->new([ '{"ok":1}', '{"reach_tailnet":1}' ]);
	local *subs::signatorial_designer = $me;
	local *subs::db_select = sub {
		return FakeRows->new([
			{ connection => 'active', signatorial => 'peer1', manager => 'https://peer1:45545' },
			{ connection => 'active', signatorial => 'peer2', manager => 'https://peer2:45545' },
		]);
	};
	local *subs::peer_useragent = sub {
		my ($rm) = @_;
		return ($ua, { manager => $rm->{'manager'} });
	};
	is(subs::tailnet_peer_reach('100.64.0.9', 45545), 1, 'a peer that reaches it says 1');
	is(scalar @{ $ua->{'urls'} }, 2, 'a peer without the field is passed over');
}

{
	# -1 means the peer has no usable address for the caller: not a verdict.
	my $ua = FakeUA->new([ '{"reach_tailnet":-1}', '{"ok":1}' ]);
	local *subs::signatorial_designer = $me;
	local *subs::db_select = sub {
		return FakeRows->new([
			{ connection => 'active', signatorial => 'peer1', manager => 'https://peer1:45545' },
			{ connection => 'active', signatorial => 'peer2', manager => 'https://peer2:45545' },
		]);
	};
	local *subs::peer_useragent = sub {
		my ($rm) = @_;
		return ($ua, { manager => $rm->{'manager'} });
	};
	is(subs::tailnet_peer_reach('100.64.0.9', 45545), undef, 'when no peer can say, the answer is unknown');
}

{
	# Only a 100.64/10 literal is asked about: a damaged row cannot redirect
	# the question at an arbitrary address.
	my $asked = 0;
	local *subs::signatorial_designer = $me;
	local *subs::db_select = sub { $asked++; return FakeRows->new([]) };
	is(subs::tailnet_peer_reach('192.168.1.9', 45545), undef, 'a non-tailnet address is not asked about');
	is($asked, 0, 'and no peer is called');
}

{
	my $ua = FakeUA->new([ '{"reach_tailnet":1}' ]);
	local *subs::signatorial_designer = $me;
	local *subs::db_select = sub {
		return FakeRows->new([
			{ connection => 'inactive', signatorial => 'peer1', manager => 'https://peer1:45545' },
		]);
	};
	local *subs::peer_useragent = sub { die 'an inactive peer must not be asked' };
	is(subs::tailnet_peer_reach('100.64.0.9', 45545), undef, 'an inactive peer is not asked');
}

# --------------------------------------- the peer answers the health route ----
my @probed;
my $probe = sub { push @probed, [ @_ ]; return 1 };
my $health = sub {
	return (
		sub { return 1 },                       # health_allowed
		sub { return { ok => 1 } },              # health_report
	);
};
{
	my ($allowed, $report) = $health->();
	my $c = FakeCtrl->new(params => { signatorial => 'peer1', probe => 'yes' });
	local *Manager::health_allowed = $allowed;
	local *Manager::health_report = $report;
	local *subs::levels_peer_announced = sub { return 1 };
	local *subs::db_select = sub {
		return FakeRows->new([
			{ signatorial => 'peer1', pubkey => 'KEY', tailnet_ip => '100.64.0.9', port => 45545 },
		]);
	};
	local *subs::peer_verify = sub { return 1 };
	local *subs::tailnet_reach_probe = $probe;
	@probed = ();
	Manager::action_45064($c);
	is($c->{'json'}->{'reach_tailnet'}, 1, 'the health read reports the caller reachable');
	is($c->{'json'}->{'reach_tailnet_ip'}, '100.64.0.9', 'and names the address it dialled');
	is_deeply(\@probed, [ [ '100.64.0.9', 45545 ] ], 'the probe dials the caller roster address and port');
}
{
	my ($allowed, $report) = $health->();
	my $c = FakeCtrl->new(params => { signatorial => 'peer1' });
	local *Manager::health_allowed = $allowed;
	local *Manager::health_report = $report;
	local *subs::levels_peer_announced = sub { return 1 };
	local *subs::db_select = sub { return FakeRows->new([]) };
	local *subs::peer_verify = sub { return 1 };
	local *subs::tailnet_reach_probe = $probe;
	@probed = ();
	Manager::action_45064($c);
	ok(!exists $c->{'json'}->{'reach_tailnet'}, 'a plain health read does not probe');
	is(scalar @probed, 0, 'and nothing is dialled');
}
{
	my ($allowed, $report) = $health->();
	my $c = FakeCtrl->new(params => { signatorial => 'peer1', probe => 'yes' });
	local *Manager::health_allowed = $allowed;
	local *Manager::health_report = $report;
	local *subs::levels_peer_announced = sub { return 1 };
	local *subs::db_select = sub {
		return FakeRows->new([ { signatorial => 'peer1', pubkey => 'KEY', tailnet_ip => '100.64.0.9' } ]);
	};
	local *subs::peer_verify = sub { return 0 };
	local *subs::tailnet_reach_probe = $probe;
	@probed = ();
	Manager::action_45064($c);
	ok(!exists $c->{'json'}->{'reach_tailnet'}, 'an unproved caller cannot ask for a probe');
	is(scalar @probed, 0, 'and nothing is dialled');
}
{
	my ($allowed, $report) = $health->();
	my $c = FakeCtrl->new(params => { signatorial => 'peer1', probe => 'yes' });
	local *Manager::health_allowed = $allowed;
	local *Manager::health_report = $report;
	local *subs::levels_peer_announced = sub { return 1 };
	local *subs::db_select = sub {
		return FakeRows->new([
			{ signatorial => 'peer1', pubkey => 'KEY', tailnet_ip => '', ip => '192.168.1.9', port => 45545 },
		]);
	};
	local *subs::peer_verify = sub { return 1 };
	local *subs::tailnet_reach_probe = $probe;
	@probed = ();
	Manager::action_45064($c);
	is($c->{'json'}->{'reach_tailnet'}, -1, 'a caller with no tailnet address is not a verdict');
	is(scalar @probed, 0, 'and nothing is dialled');
}
{
	# The row's ip column can carry the tailnet literal even when tailnet_ip is
	# empty; the probe uses it rather than giving up.
	my ($allowed, $report) = $health->();
	my $c = FakeCtrl->new(params => { signatorial => 'peer1', probe => 'yes' });
	local *Manager::health_allowed = $allowed;
	local *Manager::health_report = $report;
	local *subs::levels_peer_announced = sub { return 1 };
	local *subs::db_select = sub {
		return FakeRows->new([
			{ signatorial => 'peer1', pubkey => 'KEY', tailnet_ip => '', ip => '100.64.0.9', port => 45545 },
		]);
	};
	local *subs::peer_verify = sub { return 1 };
	local *subs::tailnet_reach_probe = $probe;
	@probed = ();
	Manager::action_45064($c);
	is($c->{'json'}->{'reach_tailnet'}, 1, 'the ip column is used when tailnet_ip is empty');
	is_deeply(\@probed, [ [ '100.64.0.9', 45545 ] ], 'and the same probe runs');
}

done_testing();
