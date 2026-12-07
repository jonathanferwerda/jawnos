# tests-for: lib/JawnOS/Domain/Remote.pm lib/JawnOS/Domain/Loader.pm
# covers:    a relayed request the peer answered with a gate, denial or login
#            page is a refusal, not a delivery - the page is named, both the
#            manual and the browser relay try the next route, and the request
#            relay logs the miss instead of counting a 200 page as a success.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;
use RepoSource;

my $root = repo_root();
require "$root/lib/JawnOS/Domain/Remote.pm";

# A response as the relay's UA hands it back: a status and a body.
{ package RelayRes;
  sub new { my ($class, %args) = @_; return bless { %args }, $class }
  sub is_success { return $_[0]->{'success'} // 1 }
  sub code { return $_[0]->{'code'} }
  sub body { return $_[0]->{'body'} }
}

sub refused { return subs::relay_refused(RelayRes->new(@_)) }

ok(subs::provides('relay_refused'), 'the refusal test is a domain function the loader maps');

# --------------------------------------------------------------- the answer
is(subs::relay_refused(undef), '', 'no response is not a refusal');
is(subs::relay_refused(RelayRes->new(body => '{"ok":1}')), '', 'a JSON answer is a delivery');
is(subs::relay_refused(RelayRes->new(body => '')), '', 'an empty answer is a delivery (close, ping)');
is(refused(success => 0, code => 403, body => '{"error":"no"}'),
	'HTTP 403', 'a non-success status is a refusal');
is(refused(body => '<html><head><title>x</title></head><body><div id="app_required">open in the app</div></body></html>'),
	'the app-required page', 'the app gate is named');
is(refused(body => '<img class="denial_image" src="data:png;base64,AA"><style>html{background:#123}</style>'),
	'the denial page', 'the scope denial is named even as a fragment');
is(refused(body => "<!DOCTYPE html>\n<html><body>the gate</body></html>"),
	'the login gate', 'the login gate is named');
is(refused(body => '{"ok":1}'), '', 'and a normal JSON answer stays a delivery');

# ------------------------------------------------------------- the callers
my $source = read_file("$root/lib/JawnOS/Domain/Remote.pm");
my @uses = ($source =~ /&relay_refused\(/g);
cmp_ok(scalar @uses, '>=', 3, 'the manual relay, the POST relay and the GET relay all ask');

# The manual relay must not mark a refused route answered; it records the page
# as the failure and tries the next address.
my $manual_at = index($source, "my \$refused = &relay_refused(\$response);");
my $manual_answered = index($source, "\$answered = \$route;", $manual_at);
ok($manual_at >= 0 && $manual_answered > $manual_at,
	'the manual relay records the refusal before it would mark the route answered');
like($source, qr/\$failure = \$refused;/, 'and carries the page as the failure reason');

# The browser relay was a single POST to the stored manager, so one dead route
# (a stale tailnet address) dropped the change with no fallback and no line.
# It now walks the same routes the manual relay does and remembers the answer.
like($source, qr/my \@routes = &remote_relay_routes\(\$rm\);/,
	'the request relay walks every known route');
like($source, qr/\$failure = \$this_refused;/,
	'a refused route is a dead route, not a delivery');
like($source, qr/&subs::peer_manager_remember\(\$rm, \$answered\)/,
	'the answering route is remembered');
like($source, qr/' failed: ' \. \$failure/,
	'a request that reaches no route names the reason');

# A refusal is still named when every route refuses - the normal channel has no
# other way to say the peer did not take the change.
like($source, qr/refused the request \(' \. \$refused \. '\)/,
	'the request relay names the refusing peer and the page');

# The terminal log keeps thirty entries and the address-directory relay fills
# them within minutes, so a relay failure written only there is evicted before
# anyone reads it. Every relay log line also goes to the manager log, which is
# the durable surface.
my @manager_logs = ($source =~ /\$log->info\(\$line\)/g);
cmp_ok(scalar @manager_logs, '>=', 3, 'every relay failure also reaches the manager log');
my @terminal_logs = ($source =~ /&subs::log_writer\(\$line\)/g);
cmp_ok(scalar @terminal_logs, '>=', 3, 'and stays in the terminal log');

# --------------------------------------------------- the route walk, in place
# A fake transport: `post` records the route and answers per the plan. A route
# that should not answer can die (a transport error) or return no result.
{ package FakeRes;
  sub new { my ($class, %args) = @_; return bless { %args }, $class }
  sub is_success { return $_[0]->{'success'} // 1 }
  sub code { return $_[0]->{'code'} // 200 }
  sub body { return $_[0]->{'body'} }
}
{ package FakeTx;
  sub new { my ($class, %args) = @_; return bless { %args }, $class }
  sub result {
      my ($self) = @_;
      die "connect timed out\n" if $self->{'die'};
      return undef if $self->{'no_answer'};
      return FakeRes->new(%{ $self->{'res'} || {} });
  }
}
{ package FakeUA;
  sub new { my ($class, %args) = @_; return bless { %args, urls => [] }, $class }
  sub connect_timeout { my ($self, $value) = @_; $self->{'ct'} = $value if @_ > 1; return $self->{'ct'} }
  sub post {
      my ($self, $url, @rest) = @_;
      push @{ $self->{'urls'} }, $url;
      return FakeTx->new(%{ $self->{'plan'}->{$url} || {} });
  }
}
{ package FakeLog;
  sub new { my ($class) = @_; return bless { lines => [] }, $class }
  sub info { my ($self, $line) = @_; push @{ $self->{'lines'} }, $line }
}
{ package FakeURL;
  sub new { my ($class, %args) = @_; return bless { %args }, $class }
  sub path { return $_[0]->{'path'} }
}
{ package FakeParams;
  sub new { return bless {}, shift }
  sub to_hash { return {} }
  sub pairs { return [] }
}
{ package FakeReq;
  sub new { return bless { method => 'POST', url => FakeURL->new(path => '/manager/reset'), body => FakeParams->new, query => FakeParams->new }, shift }
  sub method { return $_[0]->{'method'} }
  sub url { return $_[0]->{'url'} }
  sub body_params { return $_[0]->{'body'} }
  sub query_params { return $_[0]->{'query'} }
}
{ package FakeCtrl;
  sub new { return bless { params => {} }, shift }
  sub param {
      my ($self, $key, $value) = @_;
      if (@_ > 2) { $self->{'params'}->{$key} = $value; return; }
      return $self->{'params'}->{$key};
  }
  sub req { return $_[0]->{'req'} ||= FakeReq->new }
}

# Run one broadcast relay against a fake peer. Returns the UA (its urls), the
# routes remembered, and the log lines the relay wrote.
sub run_broadcast {
	my ($plan) = @_;
	my $tailnet = 'https://100.64.0.3:45545';
	my $lan = 'https://192.168.1.123:45545';
	my $ua = FakeUA->new(plan => $plan);
	my $rm = {
		signatorial => 'peersig', hostname => 'Laptop', manager => $tailnet,
		ip => '100.64.0.3', ua => $ua, additions => '[]',
	};
	my (@remembered, @logged);
	my $flog = FakeLog->new;
	local *subs::signatorial_designer = sub { return 'selfsig' };
	local *subs::rightNow = sub { return 1 };
	local *subs::random_string_creator = sub { return 'relayid' };
	local *subs::relay_fresh = sub { return 1 };
	local *subs::db_query = sub { return FakeRows->new([ $rm ]) };
	local *subs::remote_useragent_maker = sub { return $_[0]->{'rm'} };
	local *subs::remote_relay_routes = sub { return ($tailnet, $lan) };
	local *subs::peer_manager_remember = sub { push @remembered, $_[1]; return 1 };
	local *subs::log_writer = sub { push @logged, $_[0] };
	local $subs::log = $flog;
	subs::remote_relay_request(FakeCtrl->new, { dissemination => 'yes' });
	return ($ua, \@remembered, \@logged, $flog);
}
{ package FakeRows;
  sub new { my ($class, $rows) = @_; return bless { rows => $rows }, $class }
  sub hashes { return $_[0]->{'rows'} }
}

{ # A dead stored route (the stale tailnet address) must fall through to the
  # address the peer advertises, and the one that answered is remembered.
	my ($ua, $remembered, $logged) = run_broadcast({
		'https://100.64.0.3:45545/manager/reset' => { die => 1 },
		'https://192.168.1.123:45545/manager/reset' => { res => { body => '{"ok":1}' } },
	});
	is_deeply($ua->{'urls'},
		[ 'https://100.64.0.3:45545/manager/reset', 'https://192.168.1.123:45545/manager/reset' ],
		'a dead stored route is followed by the LAN route');
	is_deeply($remembered, [ 'https://192.168.1.123:45545' ],
		'the answering route is remembered');
	is_deeply($logged, [], 'a delivered relay logs no failure');
}

{ # A gate page answers 200 but the route never ran: it is not a delivery, so
  # the next address is tried.
	my ($ua, $remembered, $logged) = run_broadcast({
		'https://100.64.0.3:45545/manager/reset' => { res => { body => "<!DOCTYPE html>\n<html>gate</html>" } },
		'https://192.168.1.123:45545/manager/reset' => { res => { body => '{"ok":1}' } },
	});
	is_deeply($ua->{'urls'},
		[ 'https://100.64.0.3:45545/manager/reset', 'https://192.168.1.123:45545/manager/reset' ],
		'a refusal is not a delivery, so the next route is tried');
	is_deeply($remembered, [ 'https://192.168.1.123:45545' ],
		'and the answering route is remembered');
	is_deeply($logged, [], 'a refusal that a later route rescues is not logged');
}

{ # When no route answers, the loss is named once for the peer and the path.
	my ($ua, $remembered, $logged) = run_broadcast({
		'https://100.64.0.3:45545/manager/reset' => { no_answer => 1 },
		'https://192.168.1.123:45545/manager/reset' => { die => 1 },
	});
	is(scalar @{ $ua->{'urls'} }, 2, 'every route was tried');
	is_deeply($remembered, [], 'nothing is remembered when nothing answers');
	is(scalar @{$logged}, 1, 'an undelivered relay logs one failure');
	like($logged->[0], qr/^relay: Laptop \/manager\/reset failed: /,
		'naming the peer, the path and the reason');
}

{ # The stored manager answering is the normal case: no other route is probed
  # and the row is not rewritten on every relay.
	my ($ua, $remembered, $logged) = run_broadcast({
		'https://100.64.0.3:45545/manager/reset' => { res => { body => '{"ok":1}' } },
		'https://192.168.1.123:45545/manager/reset' => { res => { body => '{"ok":1}' } },
	});
	is_deeply($ua->{'urls'}, [ 'https://100.64.0.3:45545/manager/reset' ],
		'a healthy stored route is the only one tried');
	is_deeply($remembered, [], 'and the row is not rewritten');
	is_deeply($logged, [], 'and nothing is logged');
}

done_testing();
