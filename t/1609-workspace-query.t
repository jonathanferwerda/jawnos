# tests-for: lib/JawnOS/Domain/GuideWorkspace.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Routes/manager_help.pm lib/JawnOS/Manager/Part29.pm lib/JawnOS/Domain/Ai.pm lib/JawnOS/Domain/Misc.pm lib/JawnOS/Domain/Embedded.pm lib/JawnOS/Domain/Warehouse.pm perl/gb/03_engines_and_tools.pl perl/gb/guide_tools.jawncode perl/gb/guide_tools_generated.pl public/js/manager/help.js
# covers:    the Guide's workspace_query tool: the house's desks and their
#           hosts, this screen's active desk from the browser's local payload,
#           the windows each machine's roster reports, one window found by app
#           or title, the machines and their online state, one machine's CPU,
#           RAM, battery, load and last-seen mark, hot machines, the decline of
#           per-window CPU, remote machines with their active-desk/rectangle/
#           live-picture limits, rosters and stale rosters, the saved rooms,
#           counts, a desk's host, and the window history, recent activity and
#           closings. Plus declaration, route, controller, browser branch and
#           read-verb maps, and the private-local-window skip.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempfile);
use Mojo::SQLite;
use Mojo::JSON qw(encode_json);
use Mojolicious;
use Mojo::Transaction::HTTP;
use JawnOSTest;

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require 'JawnOS/Routes.pm';
require 'JawnOS/Controller/manager_help.pm';

# ------------------------------------------------------------ fixture DB
my ($fh, $dbfile) = tempfile('jawnos-wsq-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table settings (setting text, value text, timestamp text, id integer primary key autoincrement, '
	. 'app text, server_time text, device text, browser_tab_id text, uuid text, ost text, subsetting text)');
$db->query('create table websockets (uuid text, app text, room text, timestamp text, windows text, type text, '
	. 'server_time text, browser_tab_id text)');
$db->query('create table window_events (uuid text, window_id text, browser_tab_id text, device_id text, app text, '
	. 'event text, timestamp text, server_time text, hostname text, room text, user_agent text)');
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

my $now = ts(2026, 11, 7, 12, 0, 0);   # a Saturday
local *subs::rightNow = sub { $now };

my $set_n = 0;
sub setting {
	my ($app, $name, $value) = @_;
	$set_n++;
	$db->query('insert into settings (setting, value, app, device, uuid, server_time) values (?,?,?,?,?,?)',
		$name, $value, $app, 'all', 'set-' . $set_n, $now);
}

# ------------------------------------------------------------ the house
my $me = 'sig-me';
my $laptop = 'sig-laptop';
my $phone = 'sig-phone';
setting('misc', 'workspace_desk_desk-testing', encode_json({
	id => 'desk-testing', name => 'testing', kind => 'local', host => $me,
	host_name => 'workstation', order => 1, updated => $now,
}));
setting('misc', 'workspace_desk_desk-lab', encode_json({
	id => 'desk-lab', name => 'lab', kind => 'peer', host => $laptop,
	host_name => 'laptop', order => 2, updated => $now,
}));
setting('misc', 'workspace_desk_desk-quiet', encode_json({
	id => 'desk-quiet', name => 'quiet', kind => 'local', order => 3, updated => $now,
}));
setting('misc', 'workspace_roster_desk-testing_' . $me, encode_json({
	desk => 'desk-testing', signatorial => $me, host_name => 'workstation',
	updated => $now - 60000,
	windows => [
		{ app => 'email', title => 'House Inbox', visible => 'yes', size => 'normal' },
		{ app => 'code', title => 'House Project', visible => 'no', size => 'max' },
	],
}));
setting('misc', 'workspace_roster_desk-lab_' . $me, encode_json({
	desk => 'desk-lab', signatorial => $me, host_name => 'workstation',
	updated => $now - 30000,
	windows => [ { app => 'notes', title => 'Lab notes', visible => 'yes', size => 'normal' } ],
}));
setting('misc', 'workspace_roster_desk-lab_' . $laptop, encode_json({
	desk => 'desk-lab', signatorial => $laptop, host_name => 'laptop',
	updated => $now - 20 * 60 * 1000,
	windows => [ { app => 'terminal', title => 'Build', visible => 'yes', size => 'max',
		share => 'yes', share_url => 'https://example.test/live/abc' } ],
}));
setting('misc', 'workspace_roster_desk-quiet_' . $phone, encode_json({
	desk => 'desk-quiet', signatorial => $phone, host_name => 'phone',
	updated => $now - 5 * 60 * 1000,
	windows => [ { app => 'music', title => 'Now playing', visible => 'yes', size => 'normal',
		share_url => 'https://example.test/live/abc' } ],
}));

# ------------------------------------------------------------ the machines
local *subs::levels_snapshot = sub {
	return {
		machines => [
			{
				signatorial => $me, hostname => 'workstation', device => 'linux', local => 1,
				seen => $now,
				usage => { cpu => 12, cpu_scope => '', mem => 40, mem_total_kb => 16_000_000, cores => 8 },
				battery => { percentage => 88, status => 'discharging', eta_hours => 5 },
			},
			{
				signatorial => $laptop, hostname => 'laptop', device => 'linux',
				seen => $now - 60000,
				usage => { cpu => 92, cpu_scope => 'jawnos', mem => 75, mem_total_kb => 8_000_000, cores => 4 },
				battery => { percentage => 40, status => 'discharging', pph => 12, eta_hours => 3.3 },
			},
			{
				signatorial => $phone, hostname => 'phone', device => 'android',
				seen => $now - 120000,
				usage => { cpu => undef, cpu_scope => 'jawnos', mem => 50, cores => 8 },
				battery => { percentage => 60, status => 'charging', eta_hours => 1.1 },
			},
		],
	};
};
local *subs::remote_machine_lister = sub {
	my ($data) = @_;
	return [
		{ signatorial => $laptop, uuid => 'uuid-laptop', hostname => 'laptop', device => 'linux',
			connection => 'active', status => 'connected', lan => 'yes' },
		{ signatorial => $phone, uuid => 'uuid-phone', hostname => 'phone', device => 'android',
			connection => 'active', status => 'connected' },
		{ signatorial => 'sig-tablet', uuid => 'uuid-tablet', hostname => 'tablet', device => 'android',
			connection => 'idle', status => '' },
	];
};
local *crew::advert_list = sub {
	return [
		{ signatorial => $laptop, abilities => { load1 => 6, cores => 4 }, read_at => $now },
		{ signatorial => $phone, abilities => { load1 => 0, cores => 8 }, read_at => $now },
	];
};

# ------------------------------------------------------------ the flow
my $event_n = 0;
sub event {
	my (%e) = @_;
	$event_n++;
	$db->query('insert into window_events (uuid, window_id, browser_tab_id, device_id, app, event, timestamp, '
		. 'server_time, hostname, room, user_agent) values (?,?,?,?,?,?,?,?,?,?,?)',
		'e' . $event_n, $e{'window'}, 'tab', $e{'device'} || 'dev-a', $e{'app'}, $e{'event'},
		$e{'at'}, $e{'at'}, $e{'host'} || 'workstation', '', '');
}
event(window => 'w1', app => 'email', event => 'open',  at => $now - 2 * 3600000, device => 'dev-a', host => 'workstation');
event(window => 'w1', app => 'email', event => 'close', at => $now - 1 * 3600000, device => 'dev-a', host => 'workstation');
event(window => 'w2', app => 'terminal', event => 'open', at => $now - 30 * 60000, device => 'dev-b', host => 'laptop');
event(window => 'w3', app => 'notes', event => 'close', at => $now - 10 * 60000, device => 'dev-c', host => 'workstation');

# ------------------------------------------------------------ the saved rooms
$db->query('insert into websockets (uuid, app, room, timestamp, windows, type, server_time, browser_tab_id) values (?,?,?,?,?,?,?,?)',
	'r1', 'tab', 'kitchen', $now - 3600000,
	'{"a":{"type":"window"},"b":{"type":"window"},"c":{"type":"note"}}', 'tab', $now, 'tab');
$db->query('insert into websockets (uuid, app, room, timestamp, windows, type, server_time, browser_tab_id) values (?,?,?,?,?,?,?,?)',
	'r2', 'tab', 'den', $now - 7200000, '{"d":{"type":"window"}}', 'tab', $now, 'tab');
# A row with no room is not a saved room.
$db->query('insert into websockets (uuid, app, room, timestamp, windows, type, server_time, browser_tab_id) values (?,?,?,?,?,?,?,?)',
	'r3', 'tab', undef, $now, '{}', 'tab', $now, 'tab');

my $local = encode_json({
	active => { id => 'desk-testing', name => 'testing' },
	desks => [
		{ id => 'desk-testing', name => 'testing', kind => 'local', host => $me, host_name => 'workstation' },
		{ id => 'desk-lab', name => 'lab', kind => 'peer', host => $laptop, host_name => 'laptop' },
	],
	windows => [
		{ app => 'email', title => 'Inbox', workspace => 'desk-testing', visible => 'yes', size => 'normal', activity => 'reading' },
		{ app => 'code', title => 'Scratchpad', workspace => 'desk-testing', visible => 'no', size => 'max' },
		{ app => 'vault', title => 'Private Ledger', data_private => 'yes', workspace => 'desk-testing' },
	],
});

sub qa {
	my ($extra) = @_;
	return { timestamp => $now, local => $local, %{ $extra } };
}

# ------------------------------------------------------------ the answers
sub answer {
	my ($args) = @_;
	my $r = &subs::guide_workspace_answer($args);
	return ref $r eq 'HASH' ? $r : {};
}

{
	my $r = answer({});
	ok($r->{'ok'}, 'status answers');
	like($r->{'speech'}, qr/3 desks/, 'the house desk count is spoken');
	like($r->{'speech'}, qr/4 windows reported across the house rosters/, 'the roster window count is spoken');
	like($r->{'speech'}, qr/2 saved rooms/, 'the saved room count is spoken');
	like($r->{'speech'}, qr/desk in front is local/, 'status without local declines the desk in front');
}

{
	my $r = answer(qa({ mode => 'status' }));
	ok($r->{'ok'}, 'status with local answers');
	like($r->{'speech'}, qr/This screen shows testing with 2 windows open/, 'the local desk and its open windows are spoken');
}

{
	my $r = answer({ mode => 'active' });
	ok(!$r->{'ok'}, 'active without the local payload declines');
	is($r->{'error'}, 'I can only see the house\'s desks from here; the desk in front is local to your screen.',
		'and says exactly why');
	$r = answer(qa({ mode => 'active' }));
	ok($r->{'ok'}, 'active with local answers');
	like($r->{'speech'}, qr/Your active desk is testing/, 'the active desk is named');
	like($r->{'speech'}, qr/2 windows open here/, 'its local window count is spoken');
}

{
	my $r = answer({ mode => 'desks' });
	ok($r->{'ok'}, 'desks answers');
	like($r->{'speech'}, qr/3 desks/, 'all desks are listed');
	like($r->{'speech'}, qr/testing \[desk-testing\] - host workstation/, 'a desk names its id and host');
	like($r->{'speech'}, qr/quiet \[desk-quiet\] - unclaimed/, 'an unclaimed desk says so');
}

{
	my $r = answer({ mode => 'desk', desk => 'testing' });
	ok($r->{'ok'}, 'one desk answers');
	like($r->{'speech'}, qr/Desk testing: id desk-testing; hosted by workstation/, 'the desk host is spoken');
	like($r->{'speech'}, qr/2 windows reported: Email \(House Inbox\) on workstation/, 'its roster windows are spoken');
	$r = answer({ mode => 'desk', desk => 'nope' });
	ok(!$r->{'ok'}, 'an unknown desk declines');
	like($r->{'error'}, qr/No desk matches nope/, 'and names the miss');
}

{
	my $r = answer({ mode => 'host', desk => 'lab' });
	ok($r->{'ok'}, 'host answers');
	like($r->{'speech'}, qr/Desk lab is hosted by laptop, which is online/, 'the host and online state are spoken');
	$r = answer(qa({ mode => 'host' }));
	like($r->{'speech'}, qr/Desk testing is hosted by workstation, which is this machine/, 'the local host is this machine');
	$r = answer({ mode => 'host' });
	ok(!$r->{'ok'}, 'host with no desk and no local declines');
}

{
	my $r = answer({ mode => 'windows' });
	ok($r->{'ok'}, 'house windows answer without local');
	like($r->{'speech'}, qr/Open windows: 4/, 'the whole house roster is listed');
	$r = answer(qa({ mode => 'windows' }));
	like($r->{'speech'}, qr/Open windows: 2/, 'with local the screen shows only its own windows');
	like($r->{'speech'}, qr/Email \(Inbox\)/, 'the local window is spoken');
	unlike($r->{'speech'}, qr/Private Ledger/, 'a private local window is skipped');
	$r = answer(qa({ mode => 'windows', machine => 'laptop' }));
	like($r->{'speech'}, qr/laptop reports no open windows/, 'a stale machine roster is left out of the open windows');
	unlike($r->{'speech'}, qr/Terminal \(Build\)/, 'and its stale window is not named');
	$r = answer({ mode => 'windows', desk => 'lab' });
	like($r->{'speech'}, qr/Windows on desk lab: 1/, 'a desk pools its fresh machine rosters');
	like($r->{'speech'}, qr/Notes \(Lab notes\)/, 'and leaves the stale roster out');
}

{
	my $r = answer(qa({ mode => 'window', q => 'Scratchpad' }));
	ok($r->{'ok'}, 'one local window is found');
	like($r->{'speech'}, qr/Code \(Scratchpad\)/, 'by its title');
	like($r->{'speech'}, qr/minimized/, 'and its visible state is spoken');
	$r = answer(qa({ mode => 'window', q => 'Build' }));
	like($r->{'speech'}, qr/No open window matches Build/, 'a stale roster window is not an open window');
	$r = answer(qa({ mode => 'window', q => 'Now playing' }));
	like($r->{'speech'}, qr/sharing a live picture at https:\/\/example\.test\/live\/abc/, 'a fresh share link is spoken');
	$r = answer(qa({ mode => 'window', q => 'Private' }));
	ok($r->{'ok'}, 'a private title does not match');
	like($r->{'speech'}, qr/No open window matches Private/, 'and is not invented');
	unlike($r->{'speech'}, qr/Private Ledger/, 'the private title never appears');
	$r = answer(qa({ mode => 'window' }));
	ok(!$r->{'ok'}, 'a window search with no words declines');
}

{
	my $r = answer({ mode => 'machines' });
	ok($r->{'ok'}, 'machines answers');
	like($r->{'speech'}, qr/4 machines/, 'every merged machine is listed once');
	like($r->{'speech'}, qr/tablet \(offline\)/, 'an idle peer is offline');
	like($r->{'speech'}, qr/laptop \(online\)/, 'an active peer is online');

	$r = answer({ mode => 'machine', machine => 'laptop' });
	ok($r->{'ok'}, 'one machine answers');
	like($r->{'speech'}, qr/92% CPU/, 'its CPU is spoken');
	like($r->{'speech'}, qr/75% RAM/, 'its RAM is spoken');
	like($r->{'speech'}, qr/40% battery/, 'its battery is spoken');
	like($r->{'speech'}, qr/load 6 over 4 cores/, 'its advertised load is spoken');
	like($r->{'speech'}, qr/hosts desk lab/, 'the desk it hosts is spoken');
	like($r->{'speech'}, qr/0 windows reported/, 'its window roster count is spoken');
	like($r->{'speech'}, qr/CPU counts only JawnOS processes/, 'the CPU scope is named');
	$r = answer({ mode => 'machine', machine => 'tablet' });
	like($r->{'speech'}, qr/offline/, 'the tablet is offline');
	like($r->{'speech'}, qr/load average unknown/, 'and its missing load is not called idle');
}

{
	my $r = answer({ mode => 'activity' });
	ok($r->{'ok'}, 'activity answers');
	like($r->{'speech'}, qr/Hot: laptop \(92% CPU, load 6 over 4 cores\)/, 'a hot machine is flagged');
	like($r->{'speech'}, qr/CPU for laptop counts only JawnOS processes/, 'the JawnOS-only CPU scope is explained');
	like($r->{'speech'}, qr/Load average is unknown for workstation, phone, tablet/, 'unknown load is named, never called idle');
	$r = answer({ mode => 'activity', app => 'browser' });
	ok(!$r->{'ok'}, 'per-window CPU declines');
	is($r->{'error'}, 'I can see the host\'s CPU, not one window\'s CPU; a browser window is not a process.',
		'with the honest per-window reason');
	$r = answer({ mode => 'cpu' });
	ok(!$r->{'ok'} && $r->{'error'} =~ /not one window's CPU/, 'the cpu mode alias declines too');
}

{
	my $r = answer({ mode => 'remote' });
	ok($r->{'ok'}, 'remote answers');
	like($r->{'speech'}, qr/I cannot see their active desk or exact window rectangles/, 'remote limits are spoken');
	like($r->{'speech'}, qr/a remote live picture is available only through a share link/, 'the live picture is limited to the share link');
	$r = answer({ mode => 'remote', machine => 'phone' });
	like($r->{'speech'}, qr/shares a live picture at https:\/\/example\.test\/live\/abc/, 'a supplied share link is spoken');
	like($r->{'speech'}, qr/I cannot see phone's active desk/, 'the active desk still declines');
	$r = answer({ mode => 'rectangles' });
	ok(!$r->{'ok'} && $r->{'error'} =~ /exact window rectangles/, 'rectangles decline');
	$r = answer({ mode => 'picture' });
	ok(!$r->{'ok'} && $r->{'error'} =~ /live picture unless/, 'a remote picture declines');
}

{
	my $r = answer({ mode => 'roster', machine => 'laptop' });
	ok($r->{'ok'}, 'a machine roster answers');
	like($r->{'speech'}, qr/lab on laptop: 1 window, stale, last reported 20 minutes ago/, 'a stale roster is marked');
	$r = answer({ mode => 'roster', desk => 'testing' });
	like($r->{'speech'}, qr/testing on workstation: 2 windows, reported 1 minute ago/, 'a fresh roster is not stale');
	$r = answer({ mode => 'stale' });
	ok($r->{'ok'}, 'stale answers');
	like($r->{'speech'}, qr/1 stale roster: lab on laptop \(20 minutes ago\)/, 'only the old roster is named');
	$r = answer({ mode => 'roster' });
	ok(!$r->{'ok'}, 'a roster with no machine or desk declines');
}

{
	my $r = answer({ mode => 'rooms' });
	ok($r->{'ok'}, 'rooms answer');
	like($r->{'speech'}, qr/2 saved rooms/, 'the saved rooms are counted');
	like($r->{'speech'}, qr/kitchen \(2 windows/, 'a room window count is spoken');
	like($r->{'speech'}, qr/den \(1 window/, 'a one-window room is singular');
	$r = answer({ mode => 'room', q => 'kitchen' });
	ok($r->{'ok'}, 'one room answers');
	like($r->{'speech'}, qr/Saved room kitchen: 2 windows/, 'the named room is spoken');
	$r = answer({ mode => 'room', q => 'nope' });
	ok(!$r->{'ok'}, 'an unknown room declines');
	$r = answer({ mode => 'room' });
	ok(!$r->{'ok'}, 'a room with no name declines');
}

{
	my $r = answer(qa({ mode => 'counts' }));
	ok($r->{'ok'}, 'counts answer');
	like($r->{'speech'}, qr/3 desks, 4 windows reported across the house rosters, 2 open on this screen, 4 machines, and 2 saved rooms/, 'all four counts are spoken');
}

{
	my $r = answer({ mode => 'history' });
	ok($r->{'ok'}, 'history answers in the default day');
	like($r->{'speech'}, qr/Window history in the last 24 hours: 3 spans across 2 machines/, 'the span count and machine count are spoken');
	like($r->{'speech'}, qr/Email 1, Notes 1, Terminal 1/, 'apps are grouped');
	$r = answer({ mode => 'history', since => $now - 20 * 60000 });
	like($r->{'speech'}, qr/1 span/, 'since bounds the flow');
	$r = answer({ mode => 'closed' });
	ok($r->{'ok'}, 'closed answers');
	like($r->{'speech'}, qr/2 windows closed/, 'only closed spans are listed');
	like($r->{'speech'}, qr/Email on workstation/, 'a closed window is named');
	$r = answer({ mode => 'recent' });
	ok($r->{'ok'}, 'recent answers');
	like($r->{'speech'}, qr/Recent window activity/, 'the newest flow is named');
	like($r->{'speech'}, qr/Notes on workstation closed at/, 'the newest close leads');
}

{
	my $r = answer({ mode => 'nonsense' });
	ok(!$r->{'ok'}, 'an unknown mode declines');
	like($r->{'error'}, qr/could not read that workspace question/, 'with the generic reason');
	$r = answer({ mode => 'machine' });
	ok(!$r->{'ok'}, 'machine with no name declines');
}

# A house from before the per-machine rosters keeps its desk's legacy windows.
{
	setting('misc', 'workspace_desk_desk-legacy', encode_json({
		id => 'desk-legacy', name => 'legacy', kind => 'local', updated => $now,
		windows => [ { app => 'reader', title => 'Old page', visible => 'yes', size => 'normal' } ],
	}));
	my $r = answer({ mode => 'windows', desk => 'legacy' });
	ok($r->{'ok'}, 'a legacy desk answers from its own windows');
	like($r->{'speech'}, qr/Windows on desk legacy: 1/, 'the legacy window is counted once');
	like($r->{'speech'}, qr/Reader \(Old page\)/, 'the legacy window is named');
}

# ------------------------------------------------------------ the fast path
{
	my @cases = (
		[ 'which workspace am I on',            'active',   undef ],
		[ "what's open on the laptop",          'windows',  'laptop' ],
		[ 'is the phone online',                'machine',  'phone' ],
		[ 'which machine hosts this desk',      'host',     undef ],
		[ "what's using the CPU",               'activity', undef ],
		[ 'what saved rooms',                   'rooms',    undef ],
		[ 'what did I close today',             'closed',   undef ],
	);
	foreach my $case (@cases) {
		my ($question, $mode, $machine) = @{$case};
		my $plan = &subs::guide_turn_action_rule({ question => $question });
		ok($plan && $plan->{'action'} eq 'workspace_query', "the fast rule selects the workspace read: $question");
		is($plan->{'params'}{'mode'} // '', $mode, "it carries the $mode mode: $question");
		is($plan->{'params'}{'machine'} // '', ($machine // ''), "it carries the named machine: $question")
			if defined $machine;
	}
	my $other = &subs::guide_turn_action_rule({ question => 'compose an email in my workspace' });
	ok(!$other || ($other->{'action'} // '') ne 'workspace_query',
		'a question another app owns is left to the model');
	$other = &subs::guide_turn_action_rule({ question => 'what is my workspace layout' });
	ok(!$other || ($other->{'action'} // '') ne 'workspace_query',
		'a generic workspace question is not over-matched');
}

# ------------------------------------------------------------ declaration and wiring
my ($tool) = grep { ($_->{'name'} // '') eq 'workspace_query' } @gb::guide_tools;
ok($tool, 'the runtime registry holds workspace_query');
like($tool->{'desc'} // '', qr/read-only/, 'its words call it read-only');
like($tool->{'desc'} // '', qr/Per-window CPU is not available/, 'its words decline per-window CPU');
ok($tool && ($tool->{'args'} // {})->{'since'}, 'it takes a since bound');
is(scalar @gb::guide_tools, 102, 'the guide-tool registry holds 102 rows');
is(scalar @gb::guide_tools_fallback, 102, 'the hand-written fallback keeps pace');
is(eval { &subs::voice_verb_group('workspace_query') }, 'records', 'its voice group resolves to records');

my %route = map { lc($_->[1]) . ' ' . $_->[2] => $_->[3] } @{ JawnOS::Routes->table };
is($route{'get /manager/help/workspace_query'}, 'action_37756', 'the workspace route names its action');
ok(defined &main::Manager::action_37756, 'the controller action exists');

my $controller_src = read_file('lib/JawnOS/Controller/manager_help.pm');
like($controller_src, qr/my %GUIDE_READ_VERB = map.*?workspace_query/s, 'the controller treats it as a read verb');
my $ai_src = read_file('lib/JawnOS/Domain/Ai.pm');
like($ai_src, qr/workspace_query => 'records'/, 'the voice group map names it');
like($ai_src, qr/VOICE_READ_VERB.*?workspace_query/s, 'the voice read verb list names it');

my $help_js = read_file('public/js/manager/help.js');
like($help_js, qr#/manager/help/workspace_query#, 'the browser executor calls the route');
like($help_js, qr/a\.action === 'workspace_query'/, 'the browser recognises the verb');
like($help_js, qr/data-private/, 'the browser filters private local windows');
like($help_js, qr/local: local/, 'the browser sends its local desk payload');

my $part29 = read_file('lib/JawnOS/Manager/Part29.pm');
like($part29, qr/workspace_query => \{ path => '\/manager\/help\/workspace_query'/, 'the voice path re-dispatches the same route');
like($part29, qr/workspace_query => \{ path => '[^']+', keys => \[qw\([^)]*since[^)]*local/s, 'its route keys carry since and local');
like($part29, qr/guide_program_read_verb.*?workspace_query/s, 'programs treat it as a read, no confirmation');

my $guide_src = read_file('lib/JawnOS/Domain/Guide.pm');
like($guide_src, qr/workspace_query => \{ mode => 'status' \}/, 'the fast defaults carry the status mode');
like($guide_src, qr/\$guide_fast_workspace = sub/, 'the workspace extractor is defined');
like($guide_src, qr/action eq 'workspace_query'/, 'the fast dispatch branches to it');

ok(eval { &subs::provides('guide_workspace_answer') }, 'the loader maps the answer sub');
ok(eval { &subs::provides('_guide_workspace_machines') }, 'the loader maps its helpers');

# The controller route, once with the browser's local payload and once without.
{
	my $c_app = Mojolicious->new(quiet => 1);
	my @keep_tx;
	my $controller = sub {
		my ($path) = @_;
		my $tx = Mojo::Transaction::HTTP->new;
		$tx->req->method('GET');
		$tx->req->url->path($path);
		push @keep_tx, $tx;
		return $c_app->build_controller($tx);
	};
	my $c = $controller->('/manager/help/workspace_query');
	$c->req->url->query({ mode => 'active', local => $local, timestamp => $now });
	&main::Manager::action_37756($c);
	my $body = $c->res->json;
	ok($body && $body->{'ok'}, 'the controller answers');
	like($body->{'speech'} // '', qr/Your active desk is testing/, 'with the local active desk');

	$c = $controller->('/manager/help/workspace_query');
	$c->req->url->query({ mode => 'active' });
	&main::Manager::action_37756($c);
	$body = $c->res->json;
	ok($body && !$body->{'ok'}, 'without local the controller declines rather than guessing');
	like($body->{'error'} // '', qr/desk in front is local/, 'and says why');
}

done_testing();
