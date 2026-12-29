# tests-for: lib/JawnOS/Domain/GuideIde.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Routes/manager_help.pm lib/JawnOS/Manager/Part29.pm lib/JawnOS/Domain/Ai.pm perl/gb/03_engines_and_tools.pl perl/gb/guide_tools.jawncode perl/gb/guide_tools_generated.pl public/js/manager/help.js perl/help.pl
# covers:    the Guide's ide_query tool: the IDE panel's own remembered
#           record - the Files/Agent mode and pane, the tree's root, the
#           open tabs with the active one, one named open or remembered
#           file (a sealed file named sealed), the unfolded folders, the
#           files the panel remembers and counts - and the readings that
#           decline with their reasons (the editor's text/buffer/excerpt,
#           saved-versus-unsaved state, editor theme/wrap/font, the tree's
#           children, coding threads, the terminal, Office documents and
#           Notes). Commands are asserted at the plan layer only:
#           help::ide_intent_plan detects the save shape but declines every
#           save until the browser buffer handoff exists (the editor's full
#           text cannot reach ide/save through the one-line, 500-character
#           content gate), so an unnamed or ambiguous ask, a closed/unknown
#           name, save-as, save-all and save-and-close all decline. The TODO
#           block names perl/help.pl:6187 and the missing handoff. Nothing
#           reads, saves or overwrites a file: the fixture is a temp database
#           and a temp file, and the save route handler is stubbed to count a
#           call that must be zero.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use RepoSource;
use Test::More;
use File::Temp qw(tempfile);
use Mojo::SQLite;
use Mojo::JSON qw(encode_json);
use JawnOSTest;

my ($fh, $dbfile) = tempfile('jawnos-ideq-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table settings (setting text, value text, timestamp text, id integer primary key autoincrement, app text, server_time text, device text, browser_tab_id text, uuid text, ost text, subsetting text)');
$db->query('create table cache (timestamp text, server_time text, app text, context text, warranty text, subcontext text, device text, uuid text, ost text, data blob)');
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
require 'JawnOS/Domain/Clock.pm';
local *subs::clock_zone_house = sub { 'UTC' };

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require 'JawnOS/Routes.pm';
require 'JawnOS/Controller/manager_help.pm';

my $now = ts(2026, 11, 7, 12, 0, 0);
local *subs::rightNow = sub { $now };
local *Manager::help_app_visible = sub { 1 };

my $device = &subs::device_setter();
my $home = &subs::home('~');
my $readme = "$home/README.md";
my $app_js = "$home/src/app.js";
my $sealed = "$home/secret.key.enc";
my $closed = "$home/old/notes.txt";

sub setting {
	my ($key, $value) = @_;
	$db->query('insert into settings (setting, value, app, device, uuid, server_time) values (?,?,?,?,?,?)',
		$key, $value, 'ide', $device, 'ide-' . $key, $now);
}

sub setting_set {
	my ($key, $value) = @_;
	$db->query('update settings set value = ? where app = ? and setting = ?', $value, 'ide', $key);
}

my $tabs = {
	$readme => { status => 'open' },
	$app_js => { status => 'open' },
	$sealed => { status => 'open' },
	$closed => { status => 'closed' },
};
setting('folder_selector', 'jawnos');
setting('mode', 'files');
setting('view', 'editor');
setting('active_tab', $readme);
setting('open_tabs', encode_json($tabs));
setting('open_folders', encode_json([ "$home/src", "$home/old" ]));

# A temp file the save plan names but never reads or writes.
open my $temp_fh, '>:encoding(UTF-8)', $readme or die $!;
print $temp_fh "fixture text\n";
close $temp_fh;

sub qa {
	my ($extra) = @_;
	return &subs::guide_ide_answer({ timestamp => $now, %{ $extra || {} } });
}

# ------------------------------------------------------------ the open tabs and one file
{
	my $r = qa({ mode => 'tabs' });
	like($r->{'speech'}, qr/^Open in the IDE \(3\): 'app\.js', 'README\.md' \(active\), 'secret\.key\.enc' \(sealed\)\.$/,
		'the open tabs name each file, the active one and the sealed one');
	for my $alias (qw(open open_files open_tabs)) {
		$r = qa({ mode => $alias });
		like($r->{'speech'}, qr/^Open in the IDE \(3\)/, "the open tabs answer through '$alias'");
	}

	$r = qa({ mode => 'tab', name => 'README.md' });
	like($r->{'speech'}, qr/^'README\.md' is open in the IDE \(the active tab\), at /,
		'one file names the active tab and its path');
	$r = qa({ mode => 'file', name => 'app.js' });
	like($r->{'speech'}, qr/^'app\.js' is open in the IDE/, 'the file alias reads one open file');
	$r = qa({ mode => 'tab', name => 'secret.key.enc' });
	like($r->{'speech'}, qr/is open in the IDE.*It is sealed\.$/, 'a sealed open file is named sealed');
	$r = qa({ mode => 'tab', name => 'notes' });
	like($r->{'speech'}, qr/^'notes\.txt' is not open in the IDE; the panel remembers it as closed\.$/,
		'a remembered closed file is not claimed open');
	$r = qa({ mode => 'tab', name => 'zzz' });
	like($r->{'speech'}, qr/^No file the IDE knows matches zzz\.$/, 'an unknown file says so');
	$r = qa({ mode => 'tab', name => 'x' });
	like($r->{'speech'}, qr/^No file the IDE knows matches x\.$/, 'one character is not a loose name');
	$r = qa({ mode => 'tab' });
	ok($r && !$r->{'ok'}, 'one file with no name declines');
	like($r->{'error'} // '', qr/Name a file/, 'a nameless file read says what is missing');

	$r = qa({ mode => 'active' });
	like($r->{'speech'}, qr/^The active IDE tab is 'README\.md'\.$/, 'the active tab reads by its name');
	$r = qa({ mode => 'active', count => '1' });
	like($r->{'speech'}, qr/README\.md/, 'the active tab tolerates a count');
}

# ------------------------------------------------------------ the root, the unfolded folders, the recents
{
	my $r = qa({ mode => 'folders' });
	like($r->{'speech'}, qr/^The IDE tree is rooted at the jawnos repo; unfolded: /, 'the tree leads with its root');
	like($r->{'speech'}, qr{~\/old, ~\/src}, 'the unfolded folders are listed');
	for my $alias (qw(folder unfolded roots)) {
		$r = qa({ mode => $alias });
		like($r->{'speech'}, qr/^The IDE tree is rooted at the jawnos repo/, "the tree answers through '$alias'");
	}

	$r = qa({ mode => 'recent' });
	like($r->{'speech'}, qr/^Files the IDE remembers \(4\):/, 'the remembered list counts every file');
	like($r->{'speech'}, qr/'README\.md' \(open, active\)/, 'a remembered active file says so');
	like($r->{'speech'}, qr/'secret\.key\.enc' \(open, sealed\)/, 'a remembered sealed file says so');
	like($r->{'speech'}, qr/'notes\.txt' \(closed\)/, 'a remembered closed file says so');
	$r = qa({ mode => 'remembered', count => '2' });
	like($r->{'speech'}, qr/\(4\):.*and 2 more\.$/, 'a count caps the remembered list');

	$r = qa({ mode => 'counts' });
	like($r->{'speech'}, qr/^3 files open, 4 remembered and 2 folders unfolded in the IDE\.$/, 'counts carry the three groups');
}

# ------------------------------------------------------------ the status and the modes
{
	my $r = qa({ mode => 'status' });
	like($r->{'speech'}, qr/^IDE: Files mode; working in the jawnos repo; showing the editor; 3 files open \(README\.md active\); 2 folders unfolded; remembered record only/,
		'the status sums the remembered window');
	for my $alias (qw(summary overview state)) {
		$r = qa({ mode => $alias });
		like($r->{'speech'}, qr/^IDE: Files mode/, "the status answers through '$alias'");
	}
	$r = qa({});
	like($r->{'speech'}, qr/^IDE: Files mode/, 'an empty mode answers the status');

	setting_set('mode', 'agent');
	setting_set('view', 'list');
	setting_set('open_folders', '[]');
	$r = qa({ mode => 'status' });
	like($r->{'speech'}, qr/^IDE: Agent mode \(the coding conversation rail\); working in the jawnos repo; 3 files open/,
		'agent mode reads as the conversation rail');
	unlike($r->{'speech'}, qr/showing the editor/, 'agent mode names no files pane');
	$r = qa({ mode => 'folders' });
	like($r->{'speech'}, qr/no folders are unfolded\.$/, 'an empty tree says no folders are unfolded');

	setting_set('mode', 'files');
	setting_set('view', 'list');
	$r = qa({ mode => 'status' });
	like($r->{'speech'}, qr/showing the file list/, 'the pane follows the view setting');

	setting_set('mode', 'claims');
	$r = qa({ mode => 'status' });
	like($r->{'speech'}, qr/^IDE: Claims mode \(the claim board\); working in the jawnos repo/,
		'claims mode reads as the claim board');
	unlike($r->{'speech'}, qr/showing the editor/, 'claims mode names no files pane');

	setting_set('mode', 'land');
	$r = qa({ mode => 'status' });
	like($r->{'speech'}, qr/^IDE: Claims mode \(the claim board\); working in the jawnos repo/,
		'the legacy land mode reads as Claims mode, since Land is a Claims subpill');
	unlike($r->{'speech'}, qr/showing the editor/, 'legacy land mode names no files pane');

	setting_set('mode', 'files');

	setting_set('open_tabs', '{}');
	setting_set('active_tab', $readme);
	$r = qa({ mode => 'tabs' });
	like($r->{'speech'}, qr/^No files are open in the IDE\.$/, 'no open tabs says so');
	$r = qa({ mode => 'active' });
	like($r->{'speech'}, qr/^No open IDE file is marked active; the last active tab, README\.md, is closed\.$/,
		'a closed active tab is not claimed active');
	$r = qa({ mode => 'recent' });
	like($r->{'speech'}, qr/^The IDE has not opened a file yet\.$/, 'no remembered files says so');
	$r = qa({ mode => 'counts' });
	like($r->{'speech'}, qr/^0 files open, 0 remembered and 0 folders unfolded/, 'empty counts read zero');
	$r = qa({ mode => 'tab', name => 'README.md' });
	like($r->{'speech'}, qr/^No file the IDE knows matches README\.md\.$/, 'an empty record matches nothing');
	setting_set('open_tabs', encode_json($tabs));
	setting_set('open_folders', encode_json([ "$home/src", "$home/old" ]));
}

# ------------------------------------------------------------ the readings that decline
{
	my %dropped = (
		content => qr/no copy of the editor's text/i,
		excerpt => qr/no copy of the editor's text/i,
		buffer  => qr/no copy of the editor's text/i,
		unsaved => qr/does not track saved-versus-unsaved/i,
		saved   => qr/does not track saved-versus-unsaved/i,
		settings => qr/no stored editor setting/i,
		theme   => qr/no stored editor setting/i,
		wrap    => qr/no stored editor setting/i,
		font    => qr/no stored editor setting/i,
		tree    => qr/listed live from disk/i,
		children => qr/listed live from disk/i,
		agent   => qr/belong to the Coding agent/i,
		thread  => qr/belong to the Coding agent/i,
		terminal => qr/Terminal app owns shells/i,
		office  => qr/open read-only in Office/i,
		notes   => qr/belongs to the Notes app/i,
	);
	foreach my $mode (sort keys %dropped) {
		my $r = qa({ mode => $mode });
		ok($r && !$r->{'ok'}, "the $mode mode declines");
		like($r->{'error'} // '', $dropped{$mode}, "the $mode decline gives its reason");
	}
	my $r = qa({ mode => 'teleport' });
	ok($r && !$r->{'ok'}, 'an unknown mode declines');
	like($r->{'error'} // '', qr/could not read that IDE question/, 'an unknown mode says it could not read it');
}

# ------------------------------------------------------------ declaration, route and wiring
{
	my $tools = read_file('perl/gb/guide_tools.jawncode');
	like($tools, qr/\(define-capability \(ide_query\)/, 'the jawncode source declares ide_query');
	my $fallback = read_file('perl/gb/03_engines_and_tools.pl');
	like($fallback, qr/name => 'ide_query'/, 'the fallback row declares ide_query');
	my $generated = read_file('perl/gb/guide_tools_generated.pl');
	like($generated, qr/'ide_query'/, 'the generated module carries ide_query');
	my $routes = read_file('lib/JawnOS/Routes/manager_help.pm');
	like($routes, qr{\[37753, 'get', '/manager/help/ide_query', 'action_37753'\]}, 'the route is 37753');
	my $controller = read_file('lib/JawnOS/Controller/manager_help.pm');
	like($controller, qr/sub action_37753/, 'the controller carries action_37753');
	like($controller, qr/ide_query/, 'the controller read-verb map names ide_query');
	like($controller, qr/&help::ide_intent_plan\(\$question\)|help::guide_intent_plan\(/, 'the controller asks the shared intent chain');
	my $help_pm = help_source();
	like($help_pm, qr/&ide_intent_plan\(\$question\)/, 'the shared intent chain asks the ide plan');
	my $js = read_file('public/js/manager/help.js');
	like($js, qr/ide_query/, 'the browser branch names ide_query');
	like($js, qr{/manager/help/ide_query}, 'the browser fetches the ide route');
	my $part29 = read_file('lib/JawnOS/Manager/Part29.pm');
	like($part29, qr/ide_query => \{ path => '\/manager\/help\/ide_query'/, 'the program read-route carries ide_query');
	my $ai = read_file('lib/JawnOS/Domain/Ai.pm');
	like($ai, qr/ide_query => 'records'/, 'the voice read verbs carry ide_query');
	my $module = read_file('lib/JawnOS/Domain/GuideIde.pm');
	like($module, qr/settings_grabber\(\{ app => 'ide' \}\)/, 'the module reads the panel settings directly');
	unlike($module, qr/Manager::|read_file\s*\(|ide_file_open\s*\(|ide_opener\s*\(|file_open\s*\(/, 'the module calls no Manager sub and reads no file');
	my $loader = read_file('lib/JawnOS/Domain/Loader.pm');
	like($loader, qr/'JawnOS::Domain::GuideIde'/, 'the loader maps GuideIde');
	my ($tool) = grep { ($_->{'name'} // '') eq 'ide_query' } @gb::guide_tools;
	ok($tool && ref $tool->{'args'} eq 'HASH', 'the live registry carries ide_query with args');
	like($tool->{'example'} // '', qr/"action":"ide_query"/, 'the live row carries an example');
	is(scalar @gb::guide_tools, 102, 'the registry now holds 102 tools');
}

# ------------------------------------------------------------ commands: staged plan layer only
{
	my $save_calls = 0;
	local *Manager::action_31008 = sub { $save_calls++; return undef };
	open my $before_fh, '<:encoding(UTF-8)', $readme or die $!;
	my $before_text = do { local $/; <$before_fh> };
	close $before_fh;

	setting_set('open_tabs', encode_json({ $readme => { status => 'open' } }));
	# Every save declines until the browser buffer handoff exists; the
	# detection still settles the file, but the plan returns nothing.
	ok(!help::ide_intent_plan('save the file'), 'save the file declines with exactly one file open');
	ok(!help::ide_intent_plan('save it'), 'save it declines with exactly one file open');
	ok(!help::ide_intent_plan('Please save it.'), 'a polite save it declines');
	ok(!help::ide_intent_plan('Save README.md.'), 'a named open file declines for now');
	ok(!help::ide_intent_plan('save readme'), 'a loose open name declines for now');
	TODO: {
		local $TODO = 'browser buffer handoff not built (perl/help.pl:6187 ide_intent_plan returns undef)';
		ok(help::ide_intent_plan('save the file'), 'save stages only with a browser buffer handoff (not built)');
	}

	for my $decline (
		'save it as a copy',
		'save everything',
		'save all',
		'save and close',
		'save the file and restart',
		'save notes',
		'save the zzz file',
		'open README.md',
		'close the file',
		'what files are open',
	) {
		ok(!help::ide_intent_plan($decline), "the plan declines: $decline");
	}

	setting_set('open_tabs', encode_json($tabs));
	ok(!help::ide_intent_plan('save the file'), 'an unnamed save declines with three files open');
	ok(!help::ide_intent_plan('save it'), 'save it declines with three files open');
	ok(!help::ide_intent_plan('save app.js'), 'a named open file declines with several open too');
	ok(!help::ide_intent_plan('save notes'), 'a closed remembered file is not saved');
	ok(!help::ide_intent_plan('save secret.key.enc'), 'a sealed file is not staged for a text save');

	is($save_calls, 0, 'no save route handler ran');
	open my $after_fh, '<:encoding(UTF-8)', $readme or die $!;
	my $after_text = do { local $/; <$after_fh> };
	close $after_fh;
	is($after_text, $before_text, 'the fixture file was not written');

	require './perl/gb/11_voice_actions_system.pl';
	my %declared = map { ($_->{'app'} // '') . '/' . ($_->{'do'} // '') => $_ } @gb::app_actions;
	ok($declared{'ide/save'}, 'ide/save is a declared app action');
	is($declared{'ide/save'}{'kind'} // '', 'write', 'ide/save is a write, so it needs confirmation');
	like($declared{'ide/save'}{'confirm'} // '', qr/save that file/, 'the declared action carries its confirmation');
}

sub read_file {
	my ($path) = @_;
	open my $fh2, '<:encoding(UTF-8)', "$FindBin::Bin/../$path" or die "$path: $!";
	local $/;
	my $text = <$fh2>;
	close $fh2;
	return $text;
}

done_testing();
