# tests-for: lib/JawnOS/Controller/manager_misc13.pm lib/JawnOS/Routes/manager_misc13.pm lib/JawnOS/Domain/Misc.pm lib/JawnOS/Domain/Loader.pm templates/layouts/manager.html.ep
# covers:    The workspace roster's two manager routes and the per-desk store:
#            the house read assembled from one house-wide settings row per desk
#            (`workspace_desk_<id>`), the per-desk write with its field
#            whitelist, host compare-and-set, tombstone removal and 40-desk cap,
#            the domain helper and its loader entry, the page embedding it, and
#            the machines list naming each peer's signatorial and LAN-reachable
#            online state, and the per-machine roster write and its per-desk
#            assembly, the forget tombstone and the live roster push. Static: the files are read, no server is booted; the
#            one live check is the sync predicate the store relies on.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;
use RepoSource;

my $root = repo_root();
my $routes13 = read_file("$root/lib/JawnOS/Routes/manager_misc13.pm");
my $ctrl13 = read_file("$root/lib/JawnOS/Controller/manager_misc13.pm");
like($ctrl13, qr/primary.*bar-taskbar-main.*bar-dock-main/s,
	'the desk host names its own primary taskbar and dock');
my $misc = read_file("$root/lib/JawnOS/Domain/Misc.pm");
my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
my $layout = read_file("$root/templates/layouts/manager.html.ep");

# Exact source text, without interpolating the source's own `$` names.
sub has {
	my ($src, $text) = @_;
	return index($src // '', $text) >= 0;
}

# --- the two rows are registered with the ids and actions they answer --------
like($routes13,
	qr/\[\s*45303\s*,\s*'get'\s*,\s*'\/manager\/shell\/workspace_house'\s*,\s*'action_45303'\s*\]/,
	'the house read is registered as GET /manager/shell/workspace_house');
like($routes13,
	qr/\[\s*45304\s*,\s*'post'\s*,\s*'\/manager\/shell\/workspace_desk'\s*,\s*'action_45304'\s*\]/,
	'and the desk write as POST /manager/shell/workspace_desk');

# --- the controller defines both actions ------------------------------------
like($ctrl13, qr/sub action_45303 \{\s*my \$c = shift;/, 'the house read has its action');
like($ctrl13, qr/sub action_45304 \{\s*my \$c = shift;/, 'the desk write has its action');

# --- the house read asks the per-desk helper --------------------------------
like($ctrl13, qr/sub action_45303 \{[\s\S]*?house => &subs::workspace_house_read\(\)/,
	'the house read answers with the per-desk helper');

# --- the domain helper and its loader entry ---------------------------------
like($misc, qr/^\s*sub\s+workspace_house_read\b/m,
	'Domain::Misc defines workspace_house_read');
ok(has($misc, q!setting like 'workspace\_desk\_%' escape '\'!),
	'the helper selects the per-desk rows and escapes the underscore');
ok(has($misc, q!next unless ref $desk eq 'HASH'!),
	'a malformed row is skipped, not fatal');
ok(has($misc, q!if ($desk->{'removed'}) {!),
	'a removed desk is a tombstone and is not returned as a desk');
ok(has($misc, q!setting => 'workspace_house', device => 'all'!),
	'and the legacy whole-house document is read once for migration');
ok(has($misc, q!version => 1, workspaces => \@desks!),
	'the helper returns one version and the assembled desks');
ok(has($misc, q!push @removed, $id;!),
	'and collects the tombstoned ids');
ok(has($misc, q!removed => [ sort @removed ]!),
	'returning them beside the workspaces');
like($loader, qr/JawnOS::Domain::Misc' for qw\([^)]*\bworkspace_house_read\b/,
	'and the loader maps it to Domain::Misc');

# --- the page embeds the helper, not the legacy misc setting ----------------
ok(has($layout, q!house_workspace: <%== $bar_house_workspace %>!),
	'the page embeds the house workspaces from the helper');
ok(!has($layout, q!&subs::misc_setting('workspace_house')!),
	'and no longer reads the legacy single-document row');

# --- the desk write stores one row per desk ---------------------------------
ok(has($ctrl13, q!my $setting = 'workspace_desk_' . $id;!),
	'a desk lives in its own workspace_desk_<id> row');
ok(has($ctrl13, q!setting_setter({ app => 'misc', setting => $setting, device => 'all', value => encode_json($clean) })!),
	'and is written house-wide to that row');

# --- the posted desk is decoded and validated -------------------------------
like($ctrl13, qr/decode_json\(\$c->param\('desk'\)/, 'the write decodes the posted desk');
like($ctrl13, qr/unless \(ref \$desk eq 'HASH'\) \{[\s\S]*?status => 400/s,
	'a desk that is not an object is refused with 400');
like($ctrl13, qr/unless \(defined \$id && !ref \$id && length\(\$id\) && length\(\$id\) <= 80\)/,
	'an id is required and at most 80 characters');

# --- every stored field is clipped and whitelisted --------------------------
ok(has($ctrl13, q!foreach my $field ( qw/name host host_name/ )!),
	'name, host and host_name are kept, each clipped to 80');
ok(has($ctrl13, q!$clean{'kind'} = (defined $kind && $kind =~ /^(?:local|room|peer)$/) ? $kind : 'local';!),
	'kind is one of local, room or peer, defaulting to local');
ok(has($ctrl13, q!my $order = $number->($desk->{'order'});!),
	'order is read through the numeric clip');
ok(has($ctrl13, q!$clean{'order'} = int($order);!),
	'and stored as an integer');
ok(has($ctrl13, q!$clean{'updated'} = defined $updated ? int($updated) : 0;!),
	'the cleaned desk carries the numeric updated stamp');
ok(!has($ctrl13, q!$clean{'removed'}!),
	'the cleaned desk carries no removed flag');
ok(has($ctrl13, q!last if @bars >= 20;!),
	'at most 20 bars are kept');
ok(has($ctrl13, q!$bkind =~ /^(?:taskbar|dock)$/!),
	'a bar keeps only taskbar or dock as its kind');
ok(has($ctrl13, q!$mode =~ /^(?:edge|floating)$/!),
	'and only edge or floating as its mode');
ok(has($ctrl13, q!$edge =~ /^(?:bottom|top|left|right|hidden)$/!),
	'with a known edge');
ok(has($ctrl13, q!$align =~ /^(?:left|center|right)$/!),
	'and a known anchor');
ok(has($ctrl13, q!foreach my $axis ( qw/x y w h/ )!),
	'a bar keeps numeric x, y, w and h');
ok(has($ctrl13, q!last if @windows >= 100;!),
	'at most 100 windows are kept');
ok(has($ctrl13, q!qw/key terminal_id window_id title visible size/!),
	'only the roster window fields are kept');
ok(has($ctrl13, q!next unless defined $app && length $app;!),
	'and an entry without an app is dropped');
ok(has($ctrl13, q!$clip->($w->{'app'}, 80)!),
	'app is clipped to 80 characters');
ok(has($ctrl13, q!foreach my $field ( qw/room peer/ )!),
	'room and peer are kept as scalar maps');
ok(has($ctrl13, q!$clip->($map->{$key}, 200)!),
	'each map value clipped to 200');
ok(has($ctrl13, q!last if keys(%keep) >= 20;!),
	'room and peer keep at most 20 keys');
ok(has($ctrl13, q!next if length($key) > 40;!),
	'and drop a key longer than 40 characters');

# --- takeover is compare-and-set on the desk's host -------------------------
ok(has($ctrl13, q!if (defined $c->param('expected_host'))!),
	'the write reads an optional expected_host');
ok(has($ctrl13, q!if ($stored && defined $stored->{'host'} && $stored->{'host'} ne $expected) {!),
	'and refuses when the stored host differs from the expected one');
ok(has($ctrl13, q!ok => 0, conflict => 1, host => $stored->{'host'}!),
	'answering with the stored host and writing nothing');

# --- removal checks the host and leaves a tombstone -------------------------
ok(has($ctrl13, q!$stored_host eq '' || $stored_host eq $signatorial!),
	'an empty host or the posted signatorial may remove the desk');
ok(has($ctrl13, q!error => 'not the host'!),
	'another host is refused');
ok(has($ctrl13, q!removed => 1,!), 'a removal writes a tombstone desk');
ok(has($ctrl13, q!host => $signatorial,!), 'with the remover as its host so the tombstone syncs');
ok(has($ctrl13, q!if ($stored && $stored->{'removed'}) {!),
	'a normal write refuses a stored tombstone');
ok(has($ctrl13, q!error => 'removed'!),
	'and answers that the desk was removed');

# --- the stamp is numeric and the desk cap holds ----------------------------
ok(has($ctrl13, q!$clean->{'updated'} = 0 + &subs::rightNow();!),
	'the desk updated stamp is numeric, not a string');
ok(has($ctrl13, q!updated => 0 + &subs::rightNow(),!),
	'and so is the tombstone updated stamp');
ok(has($ctrl13, q!error => 'too many desks'!),
	'a new desk beyond the assembled house of 40 is refused');
ok(has($ctrl13, q!render(json => { ok => 1, updated => $clean->{'updated'} })!),
	'the answer names the new stamp');

# --- the machines list carries the peer signatorial and LAN state -----------
ok(has($ctrl13, q!signatorial => ($rm->{'signatorial'} || '')!),
	'each machine row names its signatorial so a desk host can match it');
ok(has($ctrl13, q!($rm->{'lan'} || '') eq 'yes'!),
	'a peer the lister sees on the LAN counts as online');

# --- the sync predicate already treats a per-desk row as house-wide ---------
ok(subs::setting_house_row_shared('misc', 'workspace_desk_desk-a', 'all'),
	'a per-desk row with device all is house data the sync may merge');
ok(!subs::setting_house_row_shared('misc', 'workspace_desk_desk-a', 'computer'),
	'but only when it names the whole house');

# --- the per-machine roster route -------------------------------------------
like($routes13,
	qr/\[\s*45305\s*,\s*'post'\s*,\s*'\/manager\/shell\/workspace_roster'\s*,\s*'action_45305'\s*\]/,
	'the roster write is POST /manager/shell/workspace_roster');
like($ctrl13, qr/sub action_45305 \{\s*my \$c = shift;/, 'the roster write has its action');

# --- the roster write validates its params ----------------------------------
ok(has($ctrl13, q!length($desk) && length($desk) <= 80!),
	'a roster desk id is 1 to 80 characters');
ok(has($ctrl13, q!length($signatorial) && length($signatorial) <= 80!),
	'and so is its signatorial');
ok(has($ctrl13, q!unless (ref $windows eq 'ARRAY')!),
	'windows must be a JSON array; an empty array is accepted');

# --- each roster window is clipped and whitelisted --------------------------
ok(has($ctrl13, q!qw/key terminal_id window_id title icon visible size section share share_url activity/!),
	'only the roster window fields are kept, including the generic activity and section');
like($ctrl13, qr{url => '/manager/shell/workspace_roster',\s*type => 'post',\s*dissemination => 'yes'},
	'the roster write relays the roster to the other machines at once');
ok(has($ctrl13, q{unless (($peer_rm && $peer_rm->{'pubkey'} && &subs::peer_verify($c, $peer_rm)) || &app_peer_ok($c))}),
	'and a relayed roster must prove the signed peer caller');

ok(has($ctrl13, q!my $limit = ($field eq 'share' || $field eq 'share_url') ? 500 : 80;!),
	'share and share_url keep 500 characters, the rest 80');
ok(has($ctrl13, q!last if @clean >= 100;!), 'at most 100 roster windows are kept');
ok(has($ctrl13, q!next unless defined $app && length $app;!),
	'and an entry without an app is dropped');

# --- one house row per desk and machine -------------------------------------
ok(has($ctrl13, q!my $setting = 'workspace_roster_' . $desk . '_' . $signatorial;!),
	'a roster lives in its own workspace_roster_<desk>_<signatorial> row');
ok(has($ctrl13, q!setting_setter({ app => 'misc', setting => $setting, device => 'all', value => encode_json($value) })!),
	'and is written house-wide to that row');
ok(has($ctrl13, q!updated     => 0 + &subs::rightNow(),!),
	'the roster updated stamp is numeric');
ok(has($ctrl13, q!windows     => \@clean,!), 'the row stores the cleaned windows array');

# --- the house read assembles the rosters by desk ---------------------------
ok(has($misc, q!setting like 'workspace\_roster\_%' escape '\'!),
	'the helper selects the per-machine rosters with the same escape');
ok(has($misc, q!my $rosters = $by_desk{"$id"};!),
	'a roster attaches only to a desk the house already knows');
ok(has($misc, q!$desk->{'rosters'} = $rosters;!), 'a known desk carries its rosters');
ok(has($misc, q!($a->{'name'} // '') cmp ($b->{'name'} // '')!),
	'rosters sort by name');
ok(has($misc, q!or ($a->{'signatorial'} // '') cmp ($b->{'signatorial'} // '')!),
	'then by signatorial');
ok(has($misc, q!$desk->{'windows'} = $roster->{'windows'};!),
	'the desk windows is the roster whose machine is the desk host');

# --- a desk write without windows preserves the stored one -------------------
ok(has($ctrl13, q~if (!exists $desk->{'windows'} && $stored && ref $stored->{'windows'} eq 'ARRAY') {~),
	'a desk write without a windows key preserves the stored legacy roster');
ok(has($ctrl13, q!$clean->{'windows'} = $stored->{'windows'};!),
	'copying it onto the cleaned desk rather than erasing it');

# --- host and host_name accept '' (release) as well as a rehost -------------
ok(has($ctrl13, q!$clean{$field} = $v if defined $v;!),
	'host and host_name are kept whenever defined, including the empty string');
ok(!has($ctrl13, q!$clean{$field} = $v if defined $v && length $v;!),
	'so no length gate drops an empty host that releases the desk');

# --- a roster row is house-wide too -----------------------------------------
ok(subs::setting_house_row_shared('misc', 'workspace_roster_desk-a_peer', 'all'),
	'a per-machine roster row is house data the sync may merge');
ok(!subs::setting_house_row_shared('misc', 'workspace_roster_desk-a_peer', 'computer'),
	'but only when it names the whole house');

# --- a roster forget is a tombstone and pushes the change -------------------
ok(has($ctrl13, q!my $remove = $c->param('remove');!),
	'the roster write reads an optional remove flag');
ok(has($ctrl13, q{my $removed = (defined $remove && !ref $remove && $remove) ? 1 : 0;}),
	'and treats it as a boolean');
ok(has($ctrl13, q!unless ($removed) {!),
	'a forget skips the windows payload');
like($ctrl13, qr/host_name\s*=>\s*\$host_name,\s*removed\s*=>\s*1,/,
	'a forget writes a roster tombstone instead of deleting the row');
ok(has($misc, q!next if $roster->{'removed'};!),
	'the helper skips a forgotten roster, so it cannot pool windows or host the desk');
like($ctrl13,
	qr/&Websocket::send\('server', \{\s*type\s*=>\s*'workspace_roster',/,
	'the write broadcasts the roster change through the server sender');
ok(has($ctrl13, q!windows     => $removed ? [] : \@clean,!),
	'the frame carries the cleaned windows, or none for a forget');
ok(has($ctrl13, q!removed     => $removed,!),
	'and names the remove state');

done_testing();
