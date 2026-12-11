# tests-for: public/js/manager/display.js public/js/manager/display/01_device_picker.js public/js/manager/display/02_wallpaper.js public/js/manager/display/03_screensaver.js public/js/manager/display/04_zoom.js public/js/manager/display/05_restore.js public/js/manager/relational.js
# covers:    Display and Relational keep their view in a slot keyed by the
#            `.wind` id and query the DOM through that window. The display
#            settings/catalog, the machine list, and the construct graph and
#            its links stay shared server truth.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $display = read_file("$root/public/js/manager/display.js");
my $picker = read_file("$root/public/js/manager/display/01_device_picker.js");
my $wallpaper = read_file("$root/public/js/manager/display/02_wallpaper.js");
my $restore = read_file("$root/public/js/manager/display/05_restore.js");
my $relational = read_file("$root/public/js/manager/relational.js");

# --- Display -----------------------------------------------------------------
like($display, qr/var displayWindows = \{\};/, 'Display keeps one view slot per window');
like($display, qr/function displayView\(win\)/, 'resolved by its own slot');
like($display, qr/var id = w\.length \? \(w\.attr\('id'\) \|\| ''\) : '';/, 'the slot is keyed by the .wind id');
like($display, qr/function displaySelect\(win, selector\)/, 'every lookup goes through the window');
like($display, qr/w\[0\]\.querySelectorAll\(selector\)/, 'inner ids are queried inside that window');
like($display, qr/st\.device = root\.attr\('data-current'\)/, 'the selected device is the window\'s');
like($display, qr/root\.off\('scroll\.display'\).*\.on\('scroll\.display'/, 'the scroll is remembered per window');
like($wallpaper, qr/st\.openGroups/, 'the open wallpaper groups are the window\'s');
like($picker, qr/var s = displayView\(self\);/, 'a tab press resolves its window');
like($picker, qr/st\.remote = null;/, 'the chosen remote is the window\'s');
like($display, qr/the settings are the server's per-device rows/, 'the shared settings are named in a comment');
like($display, qr/shared page-wide/, 'the shared machine list is named');
like($restore, qr/\$\(\x27\.wind\[app="display"\]\x27\)\.each/, 'a restored Display binds each window');

# --- Relational --------------------------------------------------------------
like($relational, qr/var relationalWindows = \{\};/, 'Relational keeps one view slot per window');
like($relational, qr/function relationalView\(win\)/, 'resolved by its own slot');
like($relational, qr/var id = w\.length \? \(w\.attr\('id'\) \|\| ''\) : '';/, 'keyed by the .wind id');
like($relational, qr/function relationalSelect\(win, selector\)/, 'every lookup goes through the window');
like($relational, qr/w\[0\]\.querySelectorAll\(selector\)/, 'inner ids are queried inside that window');
like($relational, qr/st\.activeType = \$\(this\)\.attr\('data-type'\)/, 'the chosen type is the window\'s');
like($relational, qr/st\.search = \$\(this\)\.val\(\)/, 'the search is the window\'s');
like($relational, qr/st\.detailsOpen/, 'the open details panel is the window\'s');
like($relational, qr/cards\.scrollTop\(st\.libraryScroll \|\| 0\)/, 'the library scroll is the window\'s');
like($relational, qr/relationalSelect\(w, \x27#relational_workspace\x27\)/, 'the board is painted into the window it belongs to');
unlike($relational, qr/\$\(\x27#relational_workspace\x27\)/, 'the board is never queried by the document id');
like($relational, qr/the construct graph and its links are server records/, 'the shared graph is named in a comment');

done_testing();
