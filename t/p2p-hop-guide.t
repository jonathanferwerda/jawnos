# tests-for: lib/JawnOS/Manager/Part28.pm lib/JawnOS/Manager/Part36.pm lib/JawnOS/Manager/Part10.pm lib/JawnOS/Domain/Remote.pm perl/help/topics_web.pl docs/voice-inputs.md
# covers:    The hop fallback for the Guide's remote commands and the
#            ping/handshake: remote_command_send walks the measured route plan
#            and asks another house machine to relay when no direct route
#            answers, remote_machine_online proves a relay-only peer, and the
#            reconnector handshake falls back to the relay.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use JSON::PP qw(encode_json);
use RepoSource;
use JawnOSTest;

subs::preload(qw(remote_machine_lister remote_relay_routes relay_refused
	peer_hop_call peer_manager_remember signatorial_designer
	peer_presence_probe peer_retry_ok));

require "$FindBin::Bin/../lib/JawnOS/Manager/Part28.pm";
require "$FindBin::Bin/../lib/JawnOS/Manager/Part36.pm";

{
	package HopCmdHeaders;
	sub new { my ($class, $h) = @_; return bless { h => $h || {} }, $class; }
	sub header { my ($s, $k) = @_; return $s->{'h'}->{$k}; }
	package HopCmdRes;
	sub new { my ($class, %a) = @_; return bless \%a, $class; }
	sub is_success { return $_[0]->{'success'} // 1; }
	sub code { return $_[0]->{'code'} // 200; }
	sub body { return $_[0]->{'body'} // ''; }
	sub headers { return HopCmdHeaders->new($_[0]->{'headers'} || {}); }
	package HopCmdTx;
	sub new { my ($class, $res) = @_; return bless { res => $res }, $class; }
	sub result { return $_[0]->{'res'}; }
	package HopCmdUA;
	sub new { my ($class, @plan) = @_; return bless { plan => \@plan, urls => [] }, $class; }
	sub inactivity_timeout { return $_[0]; }
	sub request_timeout { return $_[0]; }
	sub post {
		my ($s, $url) = @_;
		push @{ $s->{'urls'} }, $url;
		my $res = shift @{ $s->{'plan'} };
		return HopCmdTx->new($res);
	}
	package main;
}

my $phone = {
	uuid        => 'u-phone',
	signatorial => 'sig-phone',
	hostname    => 'Phone',
	manager     => 'https://100.64.0.9:45545',
};

my (@remembered, @hop_calls);
{
	no warnings qw(redefine once);
	local *subs::remote_machine_lister = sub { return { %{$phone} } };
	local *subs::remote_relay_routes = sub { return ('https://100.64.0.9:45545', 'https://192.168.1.89:45545') };
	local *subs::signatorial_designer = sub { return 'me-sig' };
	local *subs::peer_manager_remember = sub { push @remembered, $_[1]; return 1 };
	local *subs::peer_hop_call = sub {
		push @hop_calls, { path => $_[1]->{'path'}, params => $_[1]->{'params'} };
		return (HopCmdRes->new(success => 1, body => encode_json({ ok => 1, observation => 'Playing Elliott Smith' })), 'hub-sig', 'https://hub', '');
	};
	my $ua = HopCmdUA->new(
		HopCmdRes->new(success => 0, code => 503, body => 'no'),
		HopCmdRes->new(success => 1, body => encode_json({ ok => 1, observation => 'Playing Elliott Smith' })),
	);
	local *Manager::remote_useragent_maker = sub { my ($data) = @_; my $rm = $data->{'rm'} || {}; $rm->{'ua'} = $ua; return $rm; };
	my $r = Manager::remote_command_send({ uuid => 'u-phone', text => 'open music and play Elliott Smith' });
	is($r->{'ok'}, 1, 'the Guide remote command falls back to the next measured route');
	is($r->{'observation'}, 'Playing Elliott Smith', 'and returns the peer command answer');
	is_deeply($ua->{'urls'}, [ 'https://100.64.0.9:45545/manager/remote_command', 'https://192.168.1.89:45545/manager/remote_command' ],
		'both direct routes were tried before giving up');
	is_deeply(\@remembered, [ 'https://192.168.1.89:45545' ], 'the answering direct route is remembered');
	is(scalar @hop_calls, 0, 'no relay was needed when a direct route answered');
}

{
	no warnings qw(redefine once);
	local *subs::remote_machine_lister = sub { return { %{$phone} } };
	local *subs::remote_relay_routes = sub { return ('https://100.64.0.9:45545') };
	local *subs::signatorial_designer = sub { return 'me-sig' };
	local *subs::peer_manager_remember = sub { push @remembered, $_[1]; return 1 };
	local *subs::peer_hop_call = sub {
		push @hop_calls, { path => $_[1]->{'path'}, params => $_[1]->{'params'} };
		return (HopCmdRes->new(success => 1, body => encode_json({ ok => 1, observation => 'Playing Elliott Smith' })), 'hub-sig', 'https://hub', '');
	};
	@remembered = ();
	@hop_calls = ();
	my $ua = HopCmdUA->new(HopCmdRes->new(success => 0, code => 503, body => 'no'));
	local *Manager::remote_useragent_maker = sub { my ($data) = @_; my $rm = $data->{'rm'} || {}; $rm->{'ua'} = $ua; return $rm; };
	my $r = Manager::remote_command_send({ uuid => 'u-phone', text => 'open music and play Elliott Smith' });
	is($r->{'ok'}, 1, 'a relay-only peer still runs the Guide remote command');
	is($r->{'observation'}, 'Playing Elliott Smith', 'with the target answer passed back');
	is(scalar @hop_calls, 1, 'one relay hop was asked');
	is($hop_calls[0]->{'path'}, '/manager/remote_command', 'for the remote_command path');
	is($hop_calls[0]->{'params'}->{'text'}, 'open music and play Elliott Smith', 'carrying the words');
	is_deeply(\@remembered, [], 'a relay url is never remembered as the manager');
}

{
	no warnings qw(redefine once);
	my $rm = { %{$phone}, manager => 'https://100.64.0.9:45545' };
	my @probe_calls;
	local *subs::peer_presence_probe = sub { push @probe_calls, 1; return { ok => 0 } };
	local *subs::peer_hop_call = sub {
		push @hop_calls, { path => $_[1]->{'path'} };
		return (HopCmdRes->new(success => 1, body => '{"ok":1}'), 'hub-sig', 'https://hub', '');
	};
	local *subs::peer_retry_ok = sub { return 1 };
	@hop_calls = ();
	my $online = Manager::remote_machine_online({ rm => $rm, signatorial => 'sig-phone', port => 45545 });
	is($online, 1, 'a peer reachable only through a relay probes online');
	is($rm->{'relay_hop'}, 'hub-sig', 'and records the relay that proved it');
	is($hop_calls[0]->{'path'}, '/manager/health', 'through the signed health route');
}

my $remote_src = read_file(repo_root() . '/lib/JawnOS/Domain/Remote.pm');
like($remote_src, qr/peer_hop_call\(\$rm, \{ method => 'GET', path => \$path_query/, 'the reconnector handshake falls back to the hop');
like($remote_src, qr/peer_hop_call\(/, 'the handshake uses the shared hop helper');
my $part10 = read_file(repo_root() . '/lib/JawnOS/Manager/Part10.pm');
like($part10, qr/peer_hop_call\(\$rm, \{ method => 'GET', path => \$path_query/, 'the manual upgrade handshake falls back to the hop');
my $part28 = read_file(repo_root() . '/lib/JawnOS/Manager/Part28.pm');
like($part28, qr/sub remote_command_send\b.*?remote_relay_routes.*?peer_hop_call/s,
	'the Guide remote command walks the measured routes and then the hop');
my $help = read_file(repo_root() . '/perl/help/topics_web.pl');
like($help, qr/Guide.*same route walk and relay fallback/s, 'the Help topic explains the Guide route fallback');
my $voice = read_file(repo_root() . '/docs/voice-inputs.md');
like($voice, qr/Guide.*route plan and relay fallback/s, 'and the voice doc says the same');

done_testing();
