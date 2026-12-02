# tests-for: lib/JawnOS/Domain/Warehouse.pm lib/JawnOS/Domain/Remote.pm lib/JawnOS/Controller/manager_misc14.pm lib/JawnOS/Manager/Part36.pm
# covers:    a spoke with no tunnel heartbeat asks the hub for its mirror roster
#           on the signed handshake, stores the pruned view locally, and stops
#           asking for a day. The Dingaling's by-address placement reads the
#           same hub mirror; before this a host that connected over the LAN
#           never learned the phone's row and rang for it every throttle.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;
use File::Temp qw(tempfile);
use Mojo::SQLite;
use Mojo::JSON qw(encode_json decode_json);

require JawnOS::Domain::Remote;

# The handshake helpers are lazy-loaded; preload the real names before a local
# stub, or the loader replaces the stub when the call reaches it.
subs::preload($_) for qw(
	remote_useragent_maker remote_machine_tunnel_processor
	remote_machine_mirrors_due signatorial_designer
);

my ($fh, $dbfile) = tempfile('jawnos-mirror-refresh-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table remote_machines (uuid text, signatorial text, hostname text, device text, pubkey text, ip text, tailnet_ip text, mirrors text, data text, server_time text)');
$db->query('create table cache (uuid text, context text, app text, server_time text, timestamp text)');

my $hub_sig = 'a' x 32;
my $phone_sig = 'b' x 32;
$db->query('insert into remote_machines (uuid, signatorial, hostname, device, pubkey, ip, tailnet_ip, mirrors, server_time) values (?,?,?,?,?,?,?,?,?)',
	'hub-u', $hub_sig, 'hub', 'server', 'hubpk', '10.20.0.20', '100.64.0.2', '', '1000');
$db->query('insert into remote_machines (uuid, signatorial, hostname, device, pubkey, ip, tailnet_ip, mirrors, data, server_time) values (?,?,?,?,?,?,?,?,?,?)',
	'phone-u', $phone_sig, 'Phone', 'mobile', 'phonepk', '192.168.1.106', '100.64.0.9', '', '{"database":"house.db","device":"mobile"}', '1001');
$db->query('insert into remote_machines (uuid, signatorial, hostname, device, pubkey, ip, mirrors, server_time) values (?,?,?,?,?,?,?,?)',
	'laptop-u', 'c' x 32, 'Laptop', 'computer', 'laptoppk', '192.168.1.123', '', '1002');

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

my $hub_row = { signatorial => $hub_sig, device => 'server', mirrors => '' };

# --- the payload the hub answers with --------------------------------------
my $payload = &subs::remote_machine_mirror_payload();
is(scalar @{$payload}, 3, 'the hub mirror payload is every roster row');
my ($phone) = grep { ($_->{'hostname'} || '') eq 'Phone' } @{$payload};
ok($phone, 'the phone is in the payload');
is($phone->{'pubkey'}, 'phonepk', 'the payload keeps the roster proof');
is($phone->{'tailnet_ip'}, '100.64.0.9', '... and the tailnet address');
ok(!exists $phone->{'data'}, 'the payload drops the login body');

# --- when to ask -----------------------------------------------------------
is(&subs::remote_machine_mirrors_due($hub_row), 1, 'a server with no mirror blob is due');
is(&subs::remote_machine_mirrors_due({ %{$hub_row}, mirrors => '[]' }), 1, 'an empty blob is due too');
is(&subs::remote_machine_mirrors_due({ signatorial => $hub_sig, device => 'computer', mirrors => '' }), 0,
	'a leaf is never asked for the union');
is(&subs::remote_machine_mirrors_due({ signatorial => 'not-a-signatorial', device => 'server', mirrors => '' }), 0,
	'a non-signatorial row is not asked');
is(&subs::remote_machine_mirrors_due({ signatorial => $hub_sig, data => { device => 'server' }, mirrors => '' }), 1,
	'the data view names the server when the column does not');
is(&subs::remote_machine_mirrors_due({ %{$hub_row}, mirrors => '[{"signatorial":"b"}]' }), 1,
	'a blob with no refresh stamp is due');

# --- storing the answer ----------------------------------------------------
my $n = &subs::remote_machine_mirrors_store($hub_row, [
	{ signatorial => $phone_sig, hostname => 'Phone', pubkey => 'phonepk',
		ip => '192.168.1.106', tailnet_ip => '100.64.0.9', data => 'secret', cookie => '[]' },
	'not-a-row',
	{ signatorial => 'c' x 32, hostname => 'Laptop' },
]);
is($n, 2, 'two valid mirror entries survive and the junk is dropped');
my $row = $db->query('select mirrors, server_time from remote_machines where signatorial = ?', $hub_sig)->hash;
my $mirrors = decode_json($row->{'mirrors'});
is(scalar @{$mirrors}, 2, 'the stored blob has the valid entries');
is($mirrors->[0]->{'pubkey'}, 'phonepk', 'the stored blob keeps the proof');
is($mirrors->[0]->{'tailnet_ip'}, '100.64.0.9', '... and the address');
ok(!exists $mirrors->[0]->{'data'}, 'the stored blob drops the login body');
ok(!exists $mirrors->[0]->{'cookie'}, '... and the session');
ok($row->{'server_time'} > 0, 'the row is stamped for the sync');
my $stamp = $db->query('select server_time from cache where context = ? and uuid = ?', 'mirror_refresh', $hub_sig)->hash;
ok($stamp && $stamp->{'server_time'}, 'the refresh stamp is a local cache row');

is(&subs::remote_machine_mirrors_due({ %{$hub_row}, mirrors => $row->{'mirrors'} }), 0,
	'a fresh stamp keeps the next pass quiet');
$db->query('update cache set server_time = ? where context = ? and uuid = ?',
	&subs::rightNow() - 25 * 60 * 60 * 1000, 'mirror_refresh', $hub_sig);
is(&subs::remote_machine_mirrors_due({ %{$hub_row}, mirrors => $row->{'mirrors'} }), 1,
	'a day later it asks again');

# --- the handshake carries the request -------------------------------------
{
	package FakeUA;
	sub new { bless { gets => [], insecure => 0 }, shift }
	sub max_response_size { $_[0] }
	sub on { $_[0] }
	sub insecure { $_[0]->{'insecure'}++; $_[0] }
	sub inactivity_timeout { $_[0] }
	sub connect_timeout { $_[0] }
	sub cookie_jar {
		my ($self, $new) = @_;
		if (defined $new) { my $old = $self->{'jar'}; $self->{'jar'} = $new; return $old }
		$self->{'jar'} ||= bless {}, 'FakeJar';
		return $self->{'jar'};
	}
	sub get {
		my ($self, $url) = @_;
		push @{$self->{'gets'}}, $url;
		return bless { result => bless({}, 'FakeRes') }, 'FakeTX';
	}
	package FakeJar;
	package FakeTX;
	sub result { $_[0]->{'result'} }
	package FakeRes;
	sub is_success { 1 }
	sub body { '{}' }
}

{
	my ($fake, $got);
	{
		no warnings 'redefine';
		local $subs::config = { domain => 'jawnos.test' };
		local *subs::remote_machine_tunnel_processor = sub { $_[0] };
		local *subs::peer_live_manager = sub { $_[0]->{'manager'} };
		local *subs::peer_secure_url = sub { ($_[1], 0) };
		local *subs::peer_tls_verify = sub { 1 };
		local *subs::signatorial_designer = sub { 'self-sig' };
		local *subs::remote_machine_mirrors_due = sub { 1 };
		local *Mojo::UserAgent::new = sub { $fake = FakeUA->new };
		$got = &subs::remote_useragent_maker({
			auth_test => 'yes',
			rm => {
				manager => 'https://10.0.0.5:45545', ip => '10.0.0.5',
				port => '45545', signatorial => $hub_sig, device => 'server',
			},
		});
	}
	like($fake->{'gets'}->[-1], qr/want_mirrors=1/,
		'the handshake asks for the hub mirror roster when due');
}
{
	my ($fake, $got);
	{
		no warnings 'redefine';
		local $subs::config = { domain => 'jawnos.test' };
		local *subs::remote_machine_tunnel_processor = sub { $_[0] };
		local *subs::peer_live_manager = sub { $_[0]->{'manager'} };
		local *subs::peer_secure_url = sub { ($_[1], 0) };
		local *subs::peer_tls_verify = sub { 1 };
		local *subs::signatorial_designer = sub { 'self-sig' };
		local *subs::remote_machine_mirrors_due = sub { 0 };
		local *Mojo::UserAgent::new = sub { $fake = FakeUA->new };
		$got = &subs::remote_useragent_maker({
			auth_test => 'yes',
			rm => {
				manager => 'https://10.0.0.5:45545', ip => '10.0.0.5',
				port => '45545', signatorial => $hub_sig, device => 'server',
			},
		});
	}
	unlike($fake->{'gets'}->[-1], qr/want_mirrors=1/,
		'and does not ask again while the blob is fresh');
}

# --- the route and the pass are wired to the helpers -----------------------
sub slurp {
	my ($path) = @_;
	open(my $in, '<', $path) or return '';
	local $/;
	my $body = <$in>;
	close $in;
	return $body;
}

my $route = slurp(root() . '/lib/JawnOS/Controller/manager_misc14.pm');
like($route, qr/want_mirrors.*device_setter.*server/s,
	'remote_auth_test answers only a server, and only when asked');
like($route, qr/remote_machine_mirror_payload/, '... with the shared mirror view');
my $pass = slurp(root() . '/lib/JawnOS/Manager/Part36.pm');
like($pass, qr/remote_machine_mirrors_store\(\$rm, \$rj->\{'mirrors'\}\)/,
	'the sync pass stores a mirror roster the handshake answers with');

done_testing();
