# tests-for: public/js/manager/keyboard/03_editor_switcher.js public/js/manager/studio/06_controls.js public/js/manager/studio/03_editing.js public/js/manager/marker/02_input_panel.js public/js/manager/ide.js public/js/manager/editor.js public/js/manager/notes.js public/js/manager/phone.js perl/help.pl perl/help/topics_apps.pl perl/help/topics_people.pl perl/help/topics_web.pl
# covers:    Ctrl+S saves Studio, Marker, the IDE, the magazine Editor, Notes
#            and Phone; a song, drawing or file with no name yet asks for one
#            before anything is written, and the studio's plain S still splits
#            only the bare key.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource qw(repo_root);

my $root = repo_root();
my $keys    = read_file("$root/public/js/manager/keyboard/03_editor_switcher.js");
my $studio  = read_file("$root/public/js/manager/studio/06_controls.js");
my $editing = read_file("$root/public/js/manager/studio/03_editing.js");
my $marker  = read_file("$root/public/js/manager/marker/02_input_panel.js");
my $ide     = read_file("$root/public/js/manager/ide.js");
my $editor  = read_file("$root/public/js/manager/editor.js");
my $notes   = read_file("$root/public/js/manager/notes.js");
my $phone   = read_file("$root/public/js/manager/phone.js");
my $help    = read_file("$root/perl/help.pl");
my $topics  = read_file("$root/perl/help/topics_apps.pl");
my $people  = read_file("$root/perl/help/topics_people.pl");
my $web     = read_file("$root/perl/help/topics_web.pl");
my $doc     = read_file("$root/docs/KEYBOARD-SHORTCUTS.md");

# --- one Ctrl+S dispatcher, before the app shortcuts ------------------------
like($keys, qr/function workspaceSaveShortcut\(e\) \{/,
	'the keyboard app owns one save shortcut');
like($keys, qr/if \(!\(e\.ctrlKey \|\| e\.metaKey\) \|\| e\.altKey \|\| e\.shiftKey\) \{ return false; \}/,
	'the press is Ctrl or Command plus S, with no other modifier');
like($keys, qr/\(e\.key \|\| ''\)\.toLowerCase\(\) != 's'/,
	'it reads the key, not the layout');
like($keys, qr/if \(\$\('\.dialog_box:visible'\)\.length\) \{ return false; \}/,
	'a dialog already on screen keeps the press');
like($keys, qr/app == 'studio' && typeof studioSave == 'function'/,
	'Studio is answered by studioSave');
like($keys, qr/app == 'marker' && typeof markerSaveShortcut == 'function'/,
	'Marker has its own save shortcut');
like($keys, qr/app == 'ide' && typeof ideSave == 'function'/,
	'the IDE is answered by ideSave');
like($keys, qr/app == 'editor' && typeof editorSaveShortcut == 'function'/,
	'the magazine Editor has its own save shortcut');
like($keys, qr/app == 'notes' && typeof notesSaveShortcut == 'function'/,
	'Notes has its own save shortcut');
like($keys, qr/app == 'phone' && typeof phoneSaveShortcut == 'function'/,
	'Phone has its own save shortcut');
like($keys, qr/app == 'studio'[\s\S]{0,120}?e\.preventDefault\(\);[\s\S]{0,80}?studioSave\(\);/,
	'the browser save dialog is stopped before the song is written');
like($keys, qr/\$\(document\)\.on\('keydown', function\(e\) \{[\s\S]{0,500}?workspaceSaveShortcut\(e\)[\s\S]{0,120}?markerShortcut\(e\)/,
	'the save runs before the marker key handler');

# --- Studio: Save asks for the song's name ---------------------------------
like($studio, qr/jawnosPrompt\(jawnosT\('Song name'\), '', function \(typed\)/,
	'a nameless song asks for its name');
like($studio, qr/\$\('#studio'\)\.attr\('name', typed\);[\s\S]{0,80}?studioSave\(\);/,
	'the answer names the song and the save carries on');
unlike($studio, qr/\$\('#studio_name'\)\.attr\('type','text'\)\.focus\(\)/,
	'Save no longer reveals the hidden name field');

# --- Studio: the bare S splits, Ctrl+S does not ----------------------------
like($editing, qr/\$\(document\)\.on\('keydown', function \(e\) \{[\s\S]{0,320}?if \(e\.ctrlKey \|\| e\.metaKey\) \{ return; \}[\s\S]{0,220}?e\.key == 's'/,
	'the split handler ignores a modified S so Ctrl+S never splits a take');

# --- Marker: save under the app it sits over, or ask for one ----------------
like($marker, qr/function markerPortfolioSave\(app\) \{/,
	'the portfolio save takes the app it files under');
like($marker, qr/\$\(document\)\.on\('click', '\.save_marker', function\(\) \{\s*\n\s*markerPortfolioSave\(topWindow\('marker'\)\);/,
	'the Save button still files under the app behind Marker');
like($marker, qr/function markerSaveShortcut\(\) \{/,
	'Ctrl+S has its own marker entry');
like($marker, qr/var app = topWindow\('marker'\);[\s\S]{0,80}?if \(app\) \{ markerPortfolioSave\(app\); return; \}/,
	'an attached app saves straight away');
like($marker, qr/jawnosPrompt\(jawnosT\('App name'\), '', function \(name\)/,
	'with no app attached it asks for a name');
like($marker, qr/if \(!name\) \{ return; \}[\s\S]{0,80}?markerPortfolioSave\(name\);/,
	'the answer is the name the drawing is filed under');

# --- IDE: save the open file, or ask for a file name -----------------------
like($ide, qr/function ideSave\(button\) \{/,
	'the editor has one save entry');
like($ide, qr/function ideSaveFile\(file, content, done\) \{/,
	'the write is shared by both paths');
like($ide, qr/jawnosPrompt\(jawnosT\('File name'\), '', function \(name\)/,
	'with no file open it asks for a file name');
like($ide, qr/var path = idecwd \+ '\/' \+ name;/,
	'the name lands in the folder on screen');
like($ide, qr/ideSaveFile\(path, content, function\(\) \{[\s\S]{0,140}?ideFileOpen\(\{ file: path, location: idecwd \}\);/,
	'the new file is written and then opened in a tab');
like($ide, qr/\$\(document\)\.on\('click', '#ide_save', function\(\) \{\s*\n\s*ideSave\(\$\(this\)\);/,
	'the Save button comes through the same entry');
unlike($ide, qr/data: \{ timestamp, timestamp,/,
	'the duplicated timestamp key is gone');

# --- Editor: Ctrl+S is the Save button --------------------------------------
like($editor, qr/function editorSaveShortcut\(\) \{\s*\n\s*\$\('#editor_save'\)\.trigger\('click'\);\s*\n\}/,
	'the magazine Editor saves through its own Save button');

# --- Notes: save the note in hand -------------------------------------------
like($notes, qr/function notesSaveShortcut\(\) \{/,
	'Notes has one save shortcut');
like($notes, qr/typeof notesEditUuid !== 'undefined' && notesEditUuid[\s\S]{0,100}?\$\('#notes_edit_save'\)\.trigger\('click'\)/,
	'an open note saves through its own editor');
like($notes, qr/\$\('#notes_save'\)\.trigger\('click'\);/,
	'otherwise the composer saves');

# --- Phone: save the pane on screen -----------------------------------------
like($phone, qr/function phoneSaveShortcut\(\) \{/,
	'Phone has one save shortcut');
like($phone, qr/var ivr = \$\('#phone_app #phone_ivr_save'\);[\s\S]{0,120}?ivr\.is\(':visible'\)\) \{ ivr\.trigger\('click'\); return; \}/,
	'the IVR flows save while that pane is on screen');
like($phone, qr/var ringtone = \$\('#phone_app #phone_ringtone_save'\);[\s\S]{0,120}?ringtone\.trigger\('click'\);/,
	'the ringtone saves when its pane is the one open');

# --- the help registry and the generated sheet say so ----------------------
my ($marker_rows) = $help =~ /'marker' => \[(.*?)'music' => \[/s;
my ($studio_rows) = $help =~ /'studio' => \[(.*?)'terminal' => \[/s;
my ($ide_rows)    = $help =~ /'ide' => \[(.*?)'editor' => \[/s;
my ($editor_rows) = $help =~ /'editor' => \[(.*?)'notes' => \[/s;
my ($notes_rows)  = $help =~ /'notes' => \[(.*?)'phone' => \[/s;
my ($phone_rows)  = $help =~ /'phone' => \[(.*?)'chat' => \[/s;

like($marker_rows, qr/\[ 'Ctrl\+S', 'Save the drawing[^']*app name[^']*' \]/,
	'Marker lists Ctrl+S and the name question');
like($studio_rows, qr/\[ 'Ctrl\+S', 'Save the song[^']*name[^']*' \]/,
	'Studio lists Ctrl+S and the name question');
like($ide_rows, qr/\[ 'Ctrl\+S', 'Save the open file[^']*name[^']*' \]/,
	'the IDE lists Ctrl+S and the file-name question');
like($editor_rows, qr/\[ 'Ctrl\+S', 'Save the article' \]/,
	'the Editor lists Ctrl+S');
like($notes_rows, qr/\[ 'Ctrl\+S', 'Save the note being written[^']*' \]/,
	'Notes lists Ctrl+S');
like($phone_rows, qr/\[ 'Ctrl\+S', 'Save the IVR flows[^']*' \]/,
	'Phone lists Ctrl+S');

like($doc, qr/^\| `Ctrl\+S` \| Save the drawing into the portfolio, asking for the app name/m,
	'the cheat sheet carries the Marker row');
like($doc, qr/^\| `Ctrl\+S` \| Save the song, asking for its name/m,
	'the cheat sheet carries the Studio row');
like($doc, qr/^\| `Ctrl\+S` \| Save the open file, asking for a name/m,
	'the cheat sheet carries the IDE row');
like($doc, qr/^\| `Ctrl\+S` \| Save the article \|$/m,
	'the cheat sheet carries the Editor row');
like($doc, qr/^\| `Ctrl\+S` \| Save the note being written/m,
	'the cheat sheet carries the Notes row');
like($doc, qr/^\| `Ctrl\+S` \| Save the IVR flows/m,
	'the cheat sheet carries the Phone row');

like($topics, qr/Save puts the drawing in the portfolio beside you; Ctrl\+S saves the same way/,
	'the Marker step names Ctrl+S');
like($topics, qr/Save, or Ctrl\+S, writes the song; a song that has no name yet asks for one/,
	'the Studio body names Ctrl+S and the name question');
like($topics, qr/Save, or Ctrl\+S;[\s\S]{0,220}?asks for a file name/,
	'the IDE step names Ctrl+S and the file-name question');
like($topics, qr/Save, or Ctrl\+S, writes the article/,
	'the Editor body names Ctrl+S');
like($people, qr/press Save \(or Ctrl\+S\) to write it/,
	'the Notes body names Ctrl+S');
like($web, qr/Save, or Ctrl\+S, puts the flows and the routing in place/,
	'the Phone IVR body names Ctrl+S');
like($web, qr/Save, or Ctrl\+S, keeps it on this phone/,
	'the Phone ringtone body names Ctrl+S');

done_testing();
