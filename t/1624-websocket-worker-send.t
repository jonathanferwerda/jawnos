# tests-for: perl/Websocket.pl
# covers:    the websocket worker delivers a push to the pages it holds itself
#            instead of writing the frame back into its own relay socket - a
#            large frame (the task list) blocked on that socket's buffer - while
#            a main worker keeps its direct call plus the relay, and a pty frame
#            keeps the relay path.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Temp qw(tempdir);
use File::Slurp qw(write_file);
use Mojo::JSON qw(encode_json);
use JawnOSTest;

my $dir = tempdir(CLEANUP => 1);
write_file("$dir/config.json", encode_json({ logfile => "$dir/manager.log", environment => 'production' }));

my ($direct, $relay) = (0, 0);

{
	no warnings 'redefine';
	no warnings 'once';
	local $ENV{PURPOSE} = 'websocket';
	local *subs::config_path = sub { return "$dir/config.json" };
	local *subs::home = sub { return $_[0] };
	local *subs::ws_watcher_path = sub { return "$dir/watcher" };
	local *subs::ws_legacy_tidy = sub { return 0 };
	local *subs::device_setter = sub { return 'computer' };
	local *subs::database_grabber = sub { return (undef, undef, undef) };
	local *subs::random_string_creator = sub { return 'uuid' };
	local *subs::rightNow = sub { return 1 };
	local *subs::format_name = sub { return $_[0] };
	local *subs::ws_socket_path = sub { return "$dir/ws" };
	local *subs::unix_socket_sender = sub { $relay++; return 1 };
	local *Manager::websocket_sender = sub { $direct++; return 1 };
	local *JawnOS::Transport::tcp = sub { return 0 };

	require "./perl/Websocket.pl";
	$gb::ws = { server => { 1 => {} } };
	$gb::remote_ws = {};

	$direct = 0;
	$relay = 0;
	my $ok = &Websocket::send('server', { type => 'html', content => 'x' });
	is($direct, 1, 'the websocket worker delivers the push directly');
	is($relay, 0, 'and does not write its own relay socket');
	ok($ok, 'and reports the push as taken');

	$ENV{PURPOSE} = 'main';
	$direct = 0;
	$relay = 0;
	&Websocket::send('server', { type => 'html', content => 'x' });
	is($direct, 1, 'a main worker still delivers the pages it holds itself');
	is($relay, 1, 'and sends the relay frame for the websocket worker');

	$ENV{PURPOSE} = 'websocket';
	$direct = 0;
	$relay = 0;
	&Websocket::send('server', { pty => 1, input => 'x' });
	is($direct, 0, 'a pty frame is not delivered from the relay path');
	is($relay, 1, 'a pty frame keeps the relay path');
}

done_testing();
