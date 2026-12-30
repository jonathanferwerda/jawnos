# tests-for: scripts/where.pl lib/JawnOS/Routes/ perl/help/
# covers:    route and service resolution, help topics and --topics, the topic
#            that covers a file, a parent-only route, and the local agents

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

# --- a router registration is not a client call ----------------------------
{
	my $tmp = tempdir(CLEANUP => 1);
	make_path("$tmp/perl/Music");
	write_file("$tmp/perl/Music/routes.pl", <<'PL');
package probe;
Manager::app->routes->get('/probe/route' => sub { });
my $res = $ua->get('/probe/client');
PL

	my ($code, $out) = where('--root', $tmp, '/probe/route');
	is($code, 0, 'a router registration in a nested service resolves');
	like($out, qr{^route\tperl/Music/routes\.pl:2\tget /probe/route$}m,
		'to the part and line');

	my ($client) = where('--root', $tmp, '/probe/client');
	is($client, 1, "a client's ->get is not a route registration");
}

# --- a help topic, by name --------------------------------------------------
{
	my ($code, $out) = where('gallery');
	is($code, 0, 'a help topic resolves');
	like($out, qr{^help::gallery\tperl/help/topics_apps\.pl:\d+$}m,
		'with the part it is defined in');
	like($out, qr/^  app: gallery$/m, 'and the app it explains');

	my ($start) = $out =~ /^help::gallery\t\S+:(\d+)$/m;
	my ($end)   = $out =~ /^  end: (\d+)$/m;
	ok($start && $end && $end > $start, 'the topic carries a usable end line');
	my ($file) = $out =~ /^help::gallery\t(\S+):\d+$/m;
	my @src = split /\n/, read_file("$root/$file");
	like(join("\n", @src[$start - 1 .. $end - 1]), qr/^\$topic\{'gallery'\}\s*=\s*\{/m,
		'and start..end contains the topic opener');
	like($out, qr/^  bytes: \d+$/m, 'with its byte size');

	(undef, $out) = where('start menu');
	like($out, qr/^help::start_menu\t/m, 'a spaced name resolves like help() does');
}

# --- a route that is only a parent of routes --------------------------------
{
	my ($code, $out) = where('/manager/transaction');
	is($code, 0, 'a parent path resolves through its children');
	like($out, qr{^near route\tlib/JawnOS/Routes/manager_transaction2\.pm:\d+\tpost /manager/transaction/record -> action_16986$}m,
		'with the child route');

	my ($none) = where('/manager/nothing_under_here');
	is($none, 1, 'a path with no children is still a miss');
}

# --- a local agent is a concept, not a symbol --------------------------------
{
	my ($code, $out) = where('guide');
	is($code, 0, 'the Guide resolves');
	like($out, qr/^agent::guide\thelp app\t/m, 'named as the help app');
	like($out, qr{^route\tlib/JawnOS/Routes/manager_help\.pm:\d+\tpost /manager/help/ask -> action_\d+$}m,
		'with the route the Guide answers on');
	like($out, qr{^subs::evaluation_model_call\tlib/JawnOS/Domain/Ai2\.pm:\d+$}m,
		'and the shared model wire');
	like($out, qr{^actions_prompt\tperl/help/code_02_runtime\.pl:\d+$}m,
		'and the rules in the help rules file, not just the comments that mention it');

	my ($ccode, $cout) = where('coding');
	is($ccode, 0, 'the Coding agent resolves');
	like($cout, qr{^Manager::coding_execute\tlib/JawnOS/Manager/Part\d+\.pm:\d+$}m,
		'with its executor');
	like($cout, qr{coding_chat\.html\.ep}, 'and the page it lives in');
}

# --- a guessed name is a phrase the source spells apart ---------------------
{
	my ($code, $out) = where('code_sync');
	is($code, 0, 'a two-word guess resolves');
	like($out, qr{^  lib/JawnOS/Manager/[A-Za-z0-9_]+\.pm:\d+:.*code sync}mi,
		'finding the spaced spelling in a comment');

	(undef, $out) = where('app_gate');
	like($out, qr{^  lib/JawnOS/Manager/[A-Za-z0-9_]+\.pm:\d+:.*app gate}mi,
		'with the words written apart');
	unlike($out, qr/our \(\$APP, \$ws_live_window/,
		'and skipping the generated `our (...)` line that holds the words by accident');

	(undef, $out) = where('crew_advert');
	# The phrase is spelled apart in comments all over lib/; the job row in
	# perl/jobs.pl has to survive them and the mention cap.
	like($out, qr{^  perl/(?:jobs|crew)\.pl:\d+:.*crew advert}mi,
		'and a phrase that is a job name in the source');
}

# --- a file, and the topic that covers it -----------------------------------
{
	my ($code, $out) = where('templates/apps/gallery.html.ep');
	is($code, 0, 'a template resolves to its topic');
	like($out, qr/^named by help::gallery\t/m, 'through the topic that lists it');

	# tasks has a topic but no templates list entry: the app field is the index.
	(undef, $out) = where('templates/apps/tasks.html.ep');
	like($out, qr/^app help::tasks\t/m, 'and through the app field when no list names it');

	(undef, $out) = where('public/js/manager/chat.js');
	like($out, qr/help::chat/, 'an app script resolves the same way');
}

# --- --topics is the whole registry, one line each --------------------------
{
	my ($code, $out) = where('--topics');
	is($code, 0, '--topics lists the registry');
	my @lines = grep { length } split /\n/, $out;
	cmp_ok(scalar @lines, '>=', 70, 'every topic is listed');
	is(scalar(grep { !/^help::[a-z0-9_]+\tperl\/help\/topics_\w+\.pl:\d+$/ } @lines), 0,
		'each line is a topic and its definition line');
}

# --- --topics PATTERN narrows the registry ---------------------------------
{
	my ($code, $out) = where('--topics', 'gallery');
	is($code, 0, 'a filtered --topics exits 0');
	my @lines = grep { length } split /\n/, $out;
	is(scalar @lines, 1, 'only the matching topic is printed');
	like($lines[0], qr{^help::gallery\tperl/help/topics_\w+\.pl:\d+$},
		'in the same one-line format');

	(undef, $out) = where('--topics', 'start menu');
	like($out, qr{^help::start_menu\t}m, 'a spaced pattern folds like a topic name');

	($code, $out) = where('--topics', 'no_such_topic_anywhere');
	is($code, 1, 'a filter that matches nothing exits 1');
	is($out, '', 'and prints nothing');
	my (undef, undef, $empty_err) = where('--topics', 'no_such_topic_anywhere');
	like($empty_err, qr/no help topic matches no_such_topic_anywhere/,
		'and says so, because an empty answer reads as a topic that does not exist');
}

# --- a plural path finds the routes that carry its word ----------------------
{
	my $tmp = tempdir(CLEANUP => 1);
	make_path("$tmp/lib/JawnOS/Routes");
	write_file("$tmp/lib/JawnOS/Routes/probe.pm", <<'PM');
our @probe_routes = (
	[100, 'get', '/probe/wellness/appointments', 'action_100'],
	[101, 'post', '/probe/appointment/writer', 'action_101'],
	[102, 'get', '/probe/unrelated', 'action_102'],
);
PM
	my ($code, $out) = where('--root', $tmp, '/probe/appointments');
	is($code, 0, 'a plural path resolves through the routes that carry its word');
	like($out, qr{^near route\tlib/JawnOS/Routes/probe\.pm:\d+\tget /probe/wellness/appointments -> action_100$}m,
		'the route with the exact word comes first');
	like($out, qr{^near route\tlib/JawnOS/Routes/probe\.pm:\d+\tpost /probe/appointment/writer -> action_101$}m,
		'and the singular sibling');
	unlike($out, qr{/probe/unrelated}, 'an unrelated route stays out');

	my ($miss) = where('--root', $tmp, '/probe/nothing_here');
	is($miss, 1, 'a path with no shared word is still a miss');
}

# --- a bare filename answers with the file, not the comments that name it ---
{
	my ($code, $out) = where('watch.pl');
	is($code, 0, 'a bare filename resolves');
	like($out, qr{^file\tperl/watch\.pl$}m, 'to the file itself');

	(undef, $out) = where('SystemMix.pm');
	like($out, qr{^file\tlib/JawnOS/Audio/SystemMix\.pm$}m,
		'a lib file resolves by its basename');

	(undef, $out) = where('gallery.html.ep');
	like($out, qr{^file\ttemplates/apps/gallery\.html\.ep$}m,
		'a template resolves by its full basename');
	like($out, qr{^named by help::gallery\t}m, 'with the topic that names it');

	my ($miss) = where('nothing.xyz');
	is($miss, 1, 'an unknown extension still falls through to a miss');
}

# --- a package name answers with the file that declares it -------------------
{
	my ($code, $out) = where('SystemMix');
	is($code, 0, 'a bare package last segment resolves');
	like($out, qr{^package\tJawnOS::Audio::SystemMix\tlib/JawnOS/Audio/SystemMix\.pm$}m,
		'to the file that declares the package');

	(undef, $out) = where('Audio::Engine');
	like($out, qr{^package\tJawnOS::Audio::Engine\tlib/JawnOS/Audio/Engine\.pm$}m,
		'a package suffix resolves to its file');

	(undef, $out) = where('JawnOS::Audio::SystemMix');
	like($out, qr{^package\tJawnOS::Audio::SystemMix\tlib/JawnOS/Audio/SystemMix\.pm$}m,
		'and the full name resolves the same way');

	(undef, $out) = where('Engine');
	like($out, qr{^near package\tJawnOS::Audio::Engine\tlib/JawnOS/Audio/Engine\.pm$}m,
		'an ambiguous last segment offers the audio engine');
	like($out, qr{^near package\tJawnOS::Video::Engine\tlib/JawnOS/Video/Engine\.pm$}m,
		'and the video engine');

	(undef, $out) = where('subs');
	unlike($out, qr{^(?:near )?package\t},
		'a package spread over many files is not answered');

	my ($miss) = where('No::Such::Package');
	is($miss, 1, 'a package that does not exist is still a miss');
}

done_testing();
