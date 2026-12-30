#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/Sync.pm lib/JawnOS/Domain/Backup.pm lib/JawnOS/Manager/Part09.pm lib/JawnOS/Manager/Part17.pm lib/JawnOS/Domain/Loader.pm public/js/manager/websocket.js public/js/manager/websocket/01_message_handler.js public/css/manager.css
# covers:    the sync rail's OfflineState (synced/offline/pending/conflict) is derived in the jawnql leaf's UI vocabulary from the saved hub's reachability, backed-off peers (pending changes) and durable conflict records, conflicts win over offline/pending, and the state is surfaced in the backup serve message and the Manager sync/merge parts.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;
use File::Slurp qw(read_file);

require JawnOS::Domain::Sync;

ok( defined &subs::sync_offline_state, 'Domain::Sync defines sync_offline_state' );
ok( defined &subs::sync_offline_state_html, 'Domain::Sync defines sync_offline_state_html' );

{
	package FakeRows;
	sub new { my ($class, $rows) = @_; return bless { rows => $rows }, $class; }
	sub hashes { return $_[0]->{'rows'}; }
}

my $now = 1798645413883;
my @machines;
my $saved_hub = '';
my %braked;
my $conflicts = 0;

# The rail's reads (remote_machines, the saved hub, the backoff cache and the
# conflict records) come through these seams; the fixtures stand in for the
# live database so no real table is touched.
sub state_for {
	my ($opts) = @_;
	local *subs::signatorial_designer = sub { 'self' };
	local *subs::device_identity_shunned = sub { 0 };
	local *subs::rightNow = sub { $now };
	local *subs::setting_grabber = sub { $saved_hub };
	local *subs::db_select = sub { FakeRows->new(\@machines) };
	local *subs::db_query = sub {
		my ($sql, @args) = @_;
		if (defined $sql && $sql =~ /from sync_log\s+where scope = \?/i) {
			return FakeRows->new([ { c => $conflicts } ]);
		}
		if (defined $sql && $sql =~ /from cache\s+where context = \? and uuid = \?/i) {
			my $peer = $args[1];
			return FakeRows->new([ $braked{$peer} ? { server_time => $now + 60000 } : () ]);
		}
		return FakeRows->new([]);
	};
	return subs::sync_offline_state($opts);
}

# A live saved hub and no waiting changes: everything is synced.
@machines = (
	{ signatorial => 'hub1', connection => 'active' },
	{ signatorial => 'self', connection => 'active' },
);
$saved_hub = 'hub1';
my $st = state_for();
is( $st->{'code'}, 'synced', 'a live saved hub with nothing waiting reads as synced' );
is( $st->{'label'}, 'all changes synced', 'with the leaf vocabulary label' );
is( $st->{'pending'}, 0, 'no pending changes' );
is( $st->{'conflicts'}, 0, 'no conflicts' );
ok( $st->{'hub_reachable'}, 'the saved hub is reachable' );

# A saved hub that is inactive: the rail is offline.
@machines = ( { signatorial => 'hub1', connection => 'inactive' } );
$saved_hub = 'hub1';
$st = state_for();
is( $st->{'code'}, 'offline', 'an inactive saved hub reads as offline' );
is( $st->{'label'}, 'offline — no changes waiting', 'and says nothing is waiting' );
ok( !$st->{'hub_reachable'}, 'the hub is not reachable' );

# A peer holding a sync_backoff brake is a change waiting to sync.
@machines = (
	{ signatorial => 'hub1', connection => 'active' },
	{ signatorial => 'phone', connection => 'active' },
);
$saved_hub = 'hub1';
%braked = ( phone => 1 );
$st = state_for();
is( $st->{'code'}, 'pending', 'a backed-off active peer reads as pending' );
is( $st->{'pending'}, 1, 'one change waiting' );
is( $st->{'label'}, '1 change(s) waiting to sync', 'with the waiting label' );

# Conflicts win over pending and over an unreachable hub: a fork is never
# hidden behind a later successful sync.
$conflicts = 2;
$st = state_for();
is( $st->{'code'}, 'conflict', 'recorded conflicts read as conflict' );
is( $st->{'conflicts'}, 2, 'the conflict count is carried' );
is( $st->{'pending'}, 1, 'and the pending changes still show' );
is( $st->{'label'}, '2 conflict(s) to review — 1 change(s) waiting', 'with both counts in the label' );

@machines = ();
$st = state_for();
is( $st->{'code'}, 'conflict', 'conflict still wins when the hub is unreachable' );
$conflicts = 0;
%braked = ();

# No saved hub: any active peer carries the rows; none means offline.
@machines = ( { signatorial => 'peer1', connection => 'active' } );
$saved_hub = '';
$st = state_for();
is( $st->{'code'}, 'synced', 'with no saved hub an active peer is reachable' );

@machines = ( { signatorial => 'peer1', connection => 'inactive' } );
$st = state_for();
is( $st->{'code'}, 'offline', 'with no saved hub and no active peer the rail is offline' );

# Offline with changes saved on this device (the leaf's Offline{pending}).
$st = state_for({ hub_reachable => 0, pending => 3 });
is( $st->{'code'}, 'offline', 'an offline rail with waiting changes is still offline' );
is( $st->{'label'}, 'offline — 3 change(s) saved on this device', 'and says the changes are saved here' );

# The panel badge carries the stable code and escapes the label.
my $badge = subs::sync_offline_state_html({ code => 'conflict', label => '<2> conflict(s)' });
like( $badge, qr/data-state="conflict"/, 'the badge carries the stable code' );
like( $badge, qr/&lt;2&gt; conflict\(s\)/, 'the badge escapes the label' );
like( subs::sync_offline_state_html(), qr/class="sync_offline_state"/, 'the badge has its class' );

# The state is surfaced where the UI is painted: the Manager pull/merge parts
# and the backup serve message, and the domain loader maps the new subs.
my $base = read_file('lib/JawnOS/Domain/Sync.pm');
like( $base, qr/sub sync_offline_state\b/, 'Sync.pm defines the state derivation' );
like( $base, qr/sub sync_offline_state_html\b/, 'Sync.pm defines the HTML badge' );
my $backup = read_file('lib/JawnOS/Domain/Backup.pm');
like( $backup, qr/sync_offline_state_html/, 'Backup.pm shows the state while being synced' );
my $part09 = read_file('lib/JawnOS/Manager/Part09.pm');
like( $part09, qr/sync_offline_state_html/, 'the pull path shows the state in the yellow panel' );
like( $part09, qr/'offline state: ' \. \$ostate->\{'code'\}/, 'the pull path records the state as a job step' );
my $part17 = read_file('lib/JawnOS/Manager/Part17.pm');
like( $part17, qr/sync_offline_state_html/, 'the merge path shows the state in the yellow panel' );
like( $part17, qr/'offline state: ' \. \$ostate->\{'code'\}/, 'the merge path records the state as a job step' );
my $loader = read_file('lib/JawnOS/Domain/Loader.pm');
like( $loader, qr/JawnOS::Domain::Sync' for qw\([^)]*\bsync_offline_state sync_offline_state_html\b/s, 'the domain loader maps both new subs to Sync.pm' );

# The WebUI sync panel styles and renders the badge: manager.css colours the
# four data-state codes, the websocket scripts pull the badge out of the
# server's yellow message for the expanded panel and keep the dot's
# data-offline-state in step.
my $css = read_file('public/css/manager.css');
like( $css, qr/\.sync_offline_state\s*\{/, 'manager.css styles the OfflineState badge' );
for my $state (qw(synced offline pending conflict)) {
	like( $css, qr/\.sync_offline_state\[data-state="$state"\]/, "manager.css colours the $state state" );
}
my $ws = read_file('public/js/manager/websocket.js');
like( $ws, qr/function syncOfflineStateBadge\(/, 'the sync panel reads the badge out of the yellow message' );
like( $ws, qr/function syncOfflineStateCode\(/, 'the sync panel reads the stable state code' );
like( $ws, qr/var badge = syncOfflineStateBadge\(yellowCurrent\)/, 'the expanded panel takes the badge from the latest yellow message' );
like( $ws, qr/info\.html\(steps \+ now \+ badge \+ recent\)/, 'the expanded panel shows the badge beside the steps and history' );
like( $ws, qr/class="sync_offline_state" data-state=/, 'the badge keeps the server class and data-state' );
my $handler = read_file('public/js/manager/websocket/01_message_handler.js');
like( $handler, qr/syncOfflineStateCode\(yellowCurrent\)/, 'the message handler reads the state code from the yellow message' );
like( $handler, qr/attr\('data-offline-state', offline_state\)/, 'the dot carries the current offline state' );

done_testing();
