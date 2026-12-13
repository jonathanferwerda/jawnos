# tests-for: lib/JawnOS/Domain/VoiceFunnel.pm lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/GuideIde.pm perl/help.pl
# covers:    the fast path for IDE questions: the open tabs, the active tab,
#           the tree's root and unfolded folders, the remembered files, the
#           status and counts settle without the model in the watch funnel,
#           the Guide's deterministic rule and its learned fast path - while
#           the parser declines coding agent threads/turns, the terminal,
#           Office documents, the Folders app's listings, Notes, the
#           editor's text/buffer, saved-versus-unsaved state, editor
#           theme/wrap/font, the tree's children and every command (the
#           staged ide save plan owns the save shapes). No file is read,
#           saved or overwritten: the fixture is a temp database only.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Temp qw(tempfile);
use Mojo::SQLite;
use Mojo::JSON qw(encode_json);
use JawnOSTest;

my ($fh, $dbfile) = tempfile('jawnos-idefp-XXXXXX', TMPDIR => 1, UNLINK => 1);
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
my $tabs = {
	$readme => { status => 'open' },
	"$home/src/app.js" => { status => 'open' },
	"$home/old/notes.txt" => { status => 'closed' },
};
my $n = 0;
sub setting {
	my ($key, $value) = @_;
	$db->query('insert into settings (setting, value, app, device, uuid, server_time) values (?,?,?,?,?,?)',
		$key, $value, 'ide', $device, 'ide-fp-' . (++$n), $now);
}
setting('folder_selector', 'jawnos');
setting('mode', 'files');
setting('view', 'editor');
setting('active_tab', $readme);
setting('open_tabs', encode_json($tabs));
setting('open_folders', encode_json([ "$home/src" ]));

sub fast { my ($t) = @_; return eval { &subs::voice_funnel_fast($t, {}) } }
sub params { my ($t) = @_; return eval { &subs::_voice_funnel_ide_params($t, {}) } }
sub rule { my ($t) = @_; return eval { &subs::guide_turn_action_rule({ question => $t }) } }
sub learned { my ($t) = @_; return eval { &subs::_guide_fast_params('ide_query', $t, {}) } }

# ------------------------------------------------------------ claimed reads
my @claimed = (
	[ 'What files are open in the IDE?', 'tabs', qr/^Open in the IDE \(2\): 'app\.js', 'README\.md' \(active\)/ ],
	[ 'Which tabs are open?', 'tabs', qr/^Open in the IDE \(2\)/ ],
	[ "What's open in the editor?", 'tabs', qr/^Open in the IDE \(2\)/ ],
	[ 'What is the IDE status?', 'status', qr/^IDE: Files mode; working in the jawnos repo/ ],
	[ 'Which file is active in the IDE?', 'active', qr/^The active IDE tab is 'README\.md'\.$/ ],
	[ 'What folders are unfolded in the IDE?', 'folders', qr/^The IDE tree is rooted at the jawnos repo; unfolded:/ ],
	[ 'What folder is the IDE working in?', 'folders', qr/^The IDE tree is rooted at the jawnos repo/ ],
	[ 'What files has the IDE opened?', 'recent', qr/^Files the IDE remembers \(3\)/ ],
	[ 'How many files are open in the IDE?', 'counts', qr/^2 files open, 3 remembered and 1 folder unfolded/ ],
	[ 'Is README.md open in the IDE?', 'tab', qr/^'README\.md' is open in the IDE \(the active tab\)/ ],
	[ 'What mode is the IDE in?', 'status', qr/^IDE: Files mode/ ],
	[ 'What files are open?', 'tabs', qr/^Open in the IDE \(2\)/ ],
	[ 'Which file is open in the editor?', 'tabs', qr/^Open in the IDE \(2\)/ ],
	[ 'Is the file open?', 'tabs', qr/^Open in the IDE \(2\)/ ],
	[ 'Which folders are open in the tree?', 'folders', qr/^The IDE tree is rooted at the jawnos repo/ ],
);

foreach my $case (@claimed) {
	my ($text, $mode, $expect) = @{$case};
	my $p = params($text);
	ok($p && ref $p eq 'HASH', "params settle: $text");
	is($p->{'mode'} // '', $mode, "params mode is $mode: $text");
	my $r = fast($text);
	ok($r && ($r->{'kind'} // '') eq 'ide_query', "the funnel handles it as ide_query: $text");
	like($r->{'speech'} // '', $expect, "the funnel answers from the remembered record: $text");
	my $g = rule($text);
	ok($g && ($g->{'action'} // '') eq 'ide_query', "the Guide rule settles it as ide_query: $text");
	my $l = learned($text);
	ok($l && ref $l eq 'HASH', "the learned fast path settles it: $text");
}

# ------------------------------------------------------------ the seams decline
{
	my %declines = (
		'What is the coding agent doing?' => 'the coding agent',
		'List my coding threads.' => 'coding threads',
		'How many tokens did the run use?' => 'a coding run',
		'Steer the agent.' => 'steering the agent',
		'Run a command in the terminal.' => 'the terminal',
		'What is in the shell?' => 'a shell',
		'List my office documents.' => 'office documents',
		'Open the PDF.' => 'a PDF',
		'List my folders.' => 'the Folders app listing',
		'What folders does the folders app have?' => 'the Folders app',
		'Show the folder jobs.' => 'folder jobs',
		'What notes do I have?' => 'Notes',
		'What does README.md say?' => 'file text',
		'Read the file.' => 'reading a file',
		'Show me the buffer.' => 'the editor buffer',
		'Is the file saved?' => 'saved state',
		'Any unsaved changes?' => 'unsaved state',
		'What theme does the editor use?' => 'the editor theme',
		'Does the editor wrap lines?' => 'editor wrapping',
		'What font does the editor use?' => 'the editor font',
		"What's in the folder?" => 'the tree children',
		'List the files in the folder.' => 'a folder listing',
		'Show me the tree.' => 'the tree',
		'Open notes.txt.' => 'an open command',
		'Close the tab.' => 'a close command',
		'Save the file.' => 'a save command',
		'Delete the file.' => 'a delete command',
		'Create a new file.' => 'a create command',
		'What files are open in the folder?' => 'a folder listing',
	);
	foreach my $text (sort keys %declines) {
		my $p = params($text);
		ok(!$p, "the IDE parser declines " . $declines{$text} . ": $text");
	}

	# Mail still owns its own folder listing and counts.
	my $folders = eval { &subs::_voice_funnel_email_params('List my folders.', {}) };
	ok($folders && ref $folders eq 'HASH', 'mail keeps its own folder listing words');
	# Coding keeps the coding-agent shapes the IDE lane declines.
	my $coding = eval { &subs::_voice_funnel_ide_params('What is the coding agent doing?', {}) };
	ok(!$coding, 'the IDE lane leaves the coding agent to Coding');
}

# ------------------------------------------------------------ the read modes and their declines
{
	my $r = &subs::guide_ide_answer({ mode => 'content' });
	ok($r && !$r->{'ok'}, 'a direct content read declines');
	like($r->{'error'} // '', qr/no copy of the editor's text/i, 'the content decline says why');
	$r = &subs::guide_ide_answer({ mode => 'tree' });
	ok($r && !$r->{'ok'}, 'a direct tree-children read declines');
	like($r->{'error'} // '', qr/listed live from disk/i, 'the tree decline says why');
}

done_testing();
