# tests-for: scripts/where.pl lib/JawnOS/Routes/ perl/help/
# covers:    the point locator's core lookups: a helper, a domain sub,
#            --terse and --context, and routes by action, path and split service

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use IPC::Open3 qw(open3);
use Symbol qw(gensym);
use Test::More;

# scripts/where.pl prints file:line for one name, so an agent can find a helper
# without reading the 611-line Index.pm or grepping nine parts. These checks pin
# the three lookups an agent actually asks for (helper, domain sub, route), the
# terse and context switches, and the routes a split service registers.

my $root   = "$FindBin::Bin/..";
my $script = "$root/scripts/where.pl";

# The locator records every lookup in the live database. A test that runs it must
# not write into the house ledger; the one test that checks the row turns this off
# for itself and points JAWNOS_WHERE_DB at a fixture.
local $ENV{'JAWNOS_WHERE_LOG_OFF'} = 1;

sub where {
	my @args = @_;
	my $err  = gensym;
	my $pid  = open3(my $in, my $out, $err, $^X, $script, @args);
	close $in;
	local $/;
	my $stdout = <$out> // '';
	my $stderr = <$err> // '';
	waitpid($pid, 0);
	return ($? >> 8, $stdout, $stderr);
}

# --- a Manager helper -------------------------------------------------------
{
	my ($code, $out) = where('guide_find_target');
	is($code, 0, 'a helper resolves');
	like($out, qr{^Manager::guide_find_target\tlib/JawnOS/Manager/Part29\.pm:(\d+)$}m,
		'named with its part and line');

	my ($line) = $out =~ /:(\d+)$/m;
	my @src = split /\n/, read_file("$root/lib/JawnOS/Manager/Part29.pm");
	like($src[$line - 1], qr/^\s*sub\s+guide_find_target\b/,
		'the line is the sub, not an approximation');
}

# --- a domain sub, with and without its package -----------------------------
for my $name (qw(subs::path_name path_name)) {
	my ($code, $out) = where($name);
	is($code, 0, "$name resolves");
	like($out, qr{lib/JawnOS/Domain/Format\.pm:\d+}, "$name is in Format.pm");
}

# --- a Rust function in the engine, with an outline ---------------------------
{
	my ($code, $out) = where('captures_wanted');
	is($code, 0, 'a Rust function resolves');
	like($out, qr{^captures_wanted\tengine/src/socket\.rs:\d+$}m,
		'named with its file and line');
	(undef, $out) = where('--outline', 'engine/src/socket.rs');
	like($out, qr{^\d+\tfn captures_wanted$}m, '--outline lists a Rust fn');
}

# --- the merged Android app: Java, Kotlin and C++ in android/ ----------------
{
	my ($code, $out) = where('JawnRuntime');
	is($code, 0, 'a Java class in android/ resolves');
	like($out, qr{^JawnRuntime\tandroid/app/src/main/java/com/jawnos/app/JawnRuntime\.java:\d+$}m,
		'named with its file and line');
	my ($jline) = $out =~ /JawnRuntime\.java:(\d+)/;
	my @jsrc = split /\n/, read_file("$root/android/app/src/main/java/com/jawnos/app/JawnRuntime.java");
	like($jsrc[$jline - 1], qr/\bclass\s+JawnRuntime\b/, 'the line is the declaration, not a mention');

	($code, $out) = where('isSupported');
	is($code, 0, 'a Java method in android/ resolves');
	like($out, qr{^isSupported\tandroid/app/src/main/java/com/jawnos/app/JawnRuntime\.java:\d+$}m,
		'named with its method line');

	(undef, $out) = where('--outline', 'android/app/src/main/java/com/jawnos/app/JawnRuntime.java');
	like($out, qr{^\d+\tclass JawnRuntime$}m, '--outline lists a Java class');
	like($out, qr{^\d+\tmethod isSupported$}m, 'and a Java method');
}

# --- --terse keeps only file:line ------------------------------------------
{
	my ($code, $out) = where('--terse', 'path_name');
	is($code, 0, 'terse resolves');
	like($out, qr{^lib/JawnOS/Domain/Format\.pm:\d+\n\z}, 'and prints nothing else');
}

# --- --context shows the lines under the sub -------------------------------
{
	my (undef, $out) = where('--context', 2, 'guide_find_target');
	like($out, qr/\$app = &subs::unformat_name/,
		'the first body lines come with the hit');
}

# --- a route, by action and by path ---------------------------------------
{
	my (undef, $out) = where('action_7408');
	like($out, qr{^Manager::action_7408\tlib/JawnOS/Controller/js_misc\.pm:\d+$}m,
		'a route action resolves to its controller');
	like($out, qr{get /js/manager/app\.js -> action_7408}, 'and names its route');

	(undef, $out) = where('/js/manager/app.js');
	like($out, qr{^route\tlib/JawnOS/Routes/js_misc\.pm:\d+\tget /js/manager/app\.js -> action_7408$}m,
		'a route path resolves to the row');
	like($out, qr{^  action\tlib/JawnOS/Controller/js_misc\.pm:\d+$}m,
		'and to the action body');

	# /watch/* is registered by the watch service, not by the route table.
	(undef, $out) = where('/watch/volume');
	like($out, qr{^route\tperl/watch\.pl:(\d+)\tpost /watch/volume$}m,
		'a route a service registers resolves to that service');
	my ($watch_line) = $out =~ /^route\tperl\/watch\.pl:(\d+)\t/m;
	my @watch = split /\n/, read_file("$root/perl/watch.pl");
	like($watch[$watch_line - 1], qr{^\s*post\s+'/watch/volume'},
		'and the line is the registration, not the call site');

	my ($unregistered) = where('/watch/nothing_here');
	is($unregistered, 1, 'a path no service registers is still a miss');
}

# --- a route a split service registers, and the router form ----------------
{
	# The music service is a directory of parts, not one perl/Music.pl: these
	# routes are registered in perl/Music/ and were invisible while the service
	# scan listed only perl/*.pl. The parts also use the router form
	# (`->routes->post(...)`), which a bare `post '...'` scan misses.
	my (undef, $out) = where('/music/search');
	like($out, qr{^route\tperl/Music/08_music_routes\.pl:(\d+)\tpost /music/search$}m,
		'a route in a split service directory resolves');
	my ($line) = $out =~ /^route\tperl\/Music\/08_music_routes\.pl:(\d+)\t/m;
	my @src = split /\n/, read_file("$root/perl/Music/08_music_routes.pl");
	like($src[$line - 1], qr{^\s*Manager::app->routes->post\('/music/search'},
		'and the line is the registration, not a call site');

	(undef, $out) = where('/music/window');
	like($out, qr{^route\tperl/Music/08_music_routes\.pl:\d+\tpost /music/window$}m,
		'a second route in the same part resolves');

	(undef, $out) = where('/music/audio');
	like($out, qr{^route\tperl/Music/08_music_routes\.pl:\d+\tget /music/audio$}m,
		'a GET route in the split part resolves');

	# The same router form in a top-level service.
	(undef, $out) = where('/manager/music');
	like($out, qr{^route\tperl/Music\.pl:(\d+)\tget /manager/music$}m,
		'the router form in perl/Music.pl resolves');

	(undef, $out) = where('/play');
	like($out, qr{^route\tperl/Music\.pl:\d+\tget /play$}m,
		'and so does /play');

	my ($miss) = where('/music/nothing_here');
	is($miss, 1, 'a path no part registers is still a miss');
}
# --- the persistent serve worker answers argv lists over a socket -----------
{
	require IO::Socket::UNIX;
	require JSON::PP;
	require POSIX;
	my $dir = tempdir(CLEANUP => 1);
	my $sock = "$dir/where.sock";
	my $pid = fork();
	if (!defined $pid) {
		fail('fork for the where serve worker');
	}
	elsif (!$pid) {
		exec($^X, $script, '--serve', '--socket', $sock) or POSIX::_exit(127);
	}
	if (defined $pid && $pid) {
		my $deadline = time() + 20;
		while (time() < $deadline) {
			last if -S $sock;
			select(undef, undef, undef, 0.05);
		}
		ok(-S $sock, 'where --serve binds its socket');
		my $json = JSON::PP->new->utf8->canonical;
		my $ask = sub {
			my ($argv) = @_;
			my $fh = IO::Socket::UNIX->new(Peer => $sock) or return {};
			binmode($fh, ':raw');
			print $fh $json->encode({ argv => $argv }), "\n";
			my $line = <$fh>;
			close $fh;
			return eval { $json->decode($line // '') } || {};
		};
		my $r1 = $ask->(['--terse', 'path_name']);
		is($r1->{code}, 0, 'the serve worker resolves a domain sub');
		like($r1->{out} // '', qr{^lib/JawnOS/Domain/Format\.pm:\d+\n\z},
			'and returns the terse line the CLI would print');
		my $r2 = $ask->(['guide_find_target']);
		is($r2->{code}, 0, 'a second request on the same worker resolves');
		like($r2->{out} // '', qr{^Manager::guide_find_target\tlib/JawnOS/Manager/Part29\.pm:\d+$}m,
			'with the named helper answer');
		my $r3 = $ask->(['--no-log', 'no_such_symbol_xyz_9147']);
		is($r3->{code}, 1, 'a miss returns 1');
		like($r3->{err} // '', qr/no no_such_symbol_xyz_9147 in the tree/, 'and carries the miss warning');
		kill 'TERM', $pid;
		waitpid($pid, 0);
	}
}

done_testing();
