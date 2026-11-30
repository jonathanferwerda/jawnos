# tests-for: public/js/manager/keyboard/03_editor_switcher.js public/js/manager/studio/06_controls.js public/js/manager/studio/03_editing.js public/js/manager/marker/02_input_panel.js public/js/manager/ide.js perl/help.pl perl/help/topics_apps.pl
# covers:    Ctrl+S saves Studio, Marker and the IDE; a song, drawing or file
#            with no name yet asks for one before anything is written, and the
#            studio's plain S still splits only the bare key.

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
my $help    = read_file("$root/perl/help.pl");
my $topics  = read_file("$root/perl/help/topics_apps.pl");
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

# --- the help registry and the generated sheet say so ----------------------
my ($marker_rows) = $help =~ /'marker' => \[(.*?)'music' => \[/s;
my ($studio_rows) = $help =~ /'studio' => \[(.*?)'terminal' => \[/s;
my ($ide_rows)    = $help =~ /'ide' => \[(.*?)'notes' => \[/s;

like($marker_rows, qr/\[ 'Ctrl\+S', 'Save the drawing[^']*app name[^']*' \]/,
	'Marker lists Ctrl+S and the name question');
like($studio_rows, qr/\[ 'Ctrl\+S', 'Save the song[^']*name[^']*' \]/,
	'Studio lists Ctrl+S and the name question');
like($ide_rows, qr/\[ 'Ctrl\+S', 'Save the open file[^']*name[^']*' \]/,
	'the IDE lists Ctrl+S and the file-name question');

like($doc, qr/^\| `Ctrl\+S` \| Save the drawing into the portfolio, asking for the app name/m,
	'the cheat sheet carries the Marker row');
like($doc, qr/^\| `Ctrl\+S` \| Save the song, asking for its name/m,
	'the cheat sheet carries the Studio row');
like($doc, qr/^\| `Ctrl\+S` \| Save the open file, asking for a name/m,
	'the cheat sheet carries the IDE row');

like($topics, qr/Save puts the drawing in the portfolio beside you; Ctrl\+S saves the same way/,
	'the Marker step names Ctrl+S');
like($topics, qr/Save, or Ctrl\+S, writes the song; a song that has no name yet asks for one/,
	'the Studio body names Ctrl+S and the name question');
like($topics, qr/Save, or Ctrl\+S;[\s\S]{0,220}?asks for a file name/,
	'the IDE step names Ctrl+S and the file-name question');

done_testing();
