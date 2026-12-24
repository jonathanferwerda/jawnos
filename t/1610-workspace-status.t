# tests-for: lib/JawnOS/Domain/Misc.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_misc13.pm lib/JawnOS/Routes/manager_misc13.pm public/js/manager/shell_workspaces.js
# covers:    The switcher's workspace health read and the roster privacy filter:
#            GET /manager/shell/workspace_status (action_45306), the domain
#            helper and its loader entry, desks joined to their host machine and
#            window count, machines merged from the levels snapshot and the peer
#            lister with usage/battery/seen/load_known/stale, this machine's own
#            row, the same saved rooms as the rooms route, and the client roster
#            refusing a private window (data-private, body private mode/place and
#            a generic fingerprint unlock) while carrying data-activity.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $routes = read_file("$root/lib/JawnOS/Routes/manager_misc13.pm");
my $ctrl13 = read_file("$root/lib/JawnOS/Controller/manager_misc13.pm");
my $misc = read_file("$root/lib/JawnOS/Domain/Misc.pm");
my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
my $js = read_file("$root/public/js/manager/shell_workspaces.js");

sub has {
	my ($src, $text) = @_;
	return index($src // '', $text) >= 0;
}

my ($helper) = $misc =~ /sub\s+workspace_status_read\s*\{(.*?)\n\}/s;
ok(defined $helper && length $helper, 'Domain::Misc defines workspace_status_read');

my ($roster) = $js =~ /function\s+jawnosWorkspaceRoster\(deskId\)\s*\{(.*?)\n\}/s;
ok(defined $roster && length $roster, 'the client still defines jawnosWorkspaceRoster');

# --- the route and its action ------------------------------------------------
like($routes,
	qr/\[\s*45306\s*,\s*'get'\s*,\s*'\/manager\/shell\/workspace_status'\s*,\s*'action_45306'\s*\]/,
	'workspace status is GET /manager/shell/workspace_status as action_45306');
like($ctrl13, qr/sub action_45306 \{\s*my \$c = shift;/,
	'and the controller defines action_45306');

# --- the route asks for fresh levels, the helper does not --------------------
like($ctrl13,
	qr/sub action_45306 \{[\s\S]*?&subs::levels_fast_request\(\);[\s\S]*?workspace_status_read\(\)/,
	'the route sets the fast levels stamp before it reads the status');
ok(has($ctrl13, q!{ ok => 1, %{ &subs::workspace_status_read() } }!),
	'and answers ok with the helper fields spread at the top level');
ok(!has($helper, 'levels_fast_request'),
	'but the helper itself never asks for a fast pass');

# --- the helper assembles desks, machines, local and rooms -------------------
ok(has($helper, '&workspace_house_read()'), 'the helper reads the house desks');
ok(has($helper, '&levels_snapshot()'), 'and the levels snapshot');
ok(has($helper, q!&subs::remote_machine_lister({ self => 'no', mirrors => 'none' })!),
	'merging the peer lister without self or mirrors');
ok(has($helper, q!workspace_house_read()!),
	'the desks stay the house read output');
ok(has($helper, q!$desk->{'host_machine'} = $host_machine;!),
	'each desk carries the matching machine row as host_machine');
ok(has($helper, q[$desk->{'host_online'} = (!length($host) || $host eq $me) ? 1]),
	'and host_online from that machine (our own host always online)');
ok(has($helper, q!$desk->{'window_count'} = $window_count->($desk);!),
	'and a window count');
ok(has($helper, q!return if grep { $_ == $list } @seen_list;!),
	'a host roster already copied into windows is not counted twice');
ok(has($helper, q{if (!@{$rosters}) { $add->($desk->{'windows'}); }}),
	'the legacy windows are counted only when no machine roster exists');
ok(has($helper, q!$add->($desk->{'windows'});!), 'the legacy windows are counted');
ok(has($helper, q!my $stale_cut = $now - 15 * 60 * 1000;!), 'a stale roster cutoff is set');
ok(has($helper, q!$updated < $stale_cut!), 'and a stale roster is left out of the window count');
ok(has($helper, q!$add->($roster->{'windows'});!), 'and every machine roster is counted');

# --- the machine row merges the health fields --------------------------------
ok(has($helper, 'load_known'), 'a machine carries load_known');
ok(has($helper, 'stale'), 'and stale');
ok(has($helper, q!qw/cpu cpu_scope mem cores/!), 'usage keeps cpu, cpu_scope, mem and cores');
ok(has($helper, q!qw/percentage status pph eta_hours eta_kind/!),
	'battery keeps percentage, status, pph and the two eta fields');
ok(has($helper, q!seen        => 0 + $seen,!), 'seen is a numeric stamp');
ok(has($helper, q{$load_known = (defined $load && !ref $load && $load > 0) ? 1 : 0;}),
	'a missing or zero load1 is unknown, not idle');

# --- rooms are the rooms route's rows ----------------------------------------
ok(has($helper, q!select room, timestamp, windows from websockets where app = ? and room is not null order by timestamp desc limit 80!),
	'rooms use the same newest-first query as the rooms route');
ok(has($helper, q!push @rooms, { name => $name, timestamp => 0 + ($row->{'timestamp'} || 0), windows => $count };!),
	'with one row per room name and a window count');

# --- the loader maps the helper to Domain::Misc ------------------------------
like($loader, qr/JawnOS::Domain::Misc' for qw\([^)]*\bworkspace_status_read\b/,
	'and the loader maps workspace_status_read to Domain::Misc');

# --- the client never writes a private window into the house-wide roster -----
ok(defined $roster, 'the roster body is readable');
like($roster, qr/data-private'\) === 'yes'/,
	'a window marked data-private is skipped');
like($roster, qr/data-private-mode/,
	'and private mode is checked');
like($roster, qr/data-private-place/,
	'and private place is checked');
like($roster, qr/\[unlock\]/,
	'a generic fingerprint unlock is honoured without naming the app');
my $private_at = index($roster, "data-private'");
my $entry_at = index($roster, "var app = win.attr('app')");
ok($private_at >= 0 && $entry_at > $private_at,
	'the privacy check runs before the app, ids, title and icon are read');
ok(has($roster, q!activity: win.attr('data-activity') || ''!),
	'a roster entry carries the generic data-activity field');
ok(has($roster, q!section: jawnosWorkspaceWindowSection(win, app)!),
	'and the current sub-screen so a region live view can find its screen');
ok(has($ctrl13, q!qw/key terminal_id window_id title icon visible size section share share_url activity/!),
	'and the roster write keeps activity and section beside the other window fields');
ok(has($helper, q!uuid        => ($rm->{'uuid'} || ''),!), 'a machine row keeps the peer uuid the Manager press needs');
ok(has($helper, q!manager     => ($rm->{'manager'} || ''),!), 'and the Manager address');

done_testing();
