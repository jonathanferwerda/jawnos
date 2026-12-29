# tests-for: lib/JawnOS/Routes/manager_reading.pm lib/JawnOS/Controller/manager_reading.pm templates/apps/reading.html.ep public/js/reading.js perl/help/topics_apps.pl lib/JawnOS/Domain/Reading.pm perl/gb/02_labels_and_collectives.pl public/js/manager/manager/05_start_menu.js public/js/manager/windows/01_storage.js
# covers:    the Reading start-menu app registration - route rows + controller
#            actions, @NAMES and JS bundle wiring, the start-menu media tile
#            wired to its app window (known_appts, icon map, toggle click,
#            readingInit on window open), the reader window shell, the
#            shelf/open/progress/close client, and the home-extractor drift
#            checks (help wording, no dead pdf.js client-extract branch, PDF
#            placeholder kept).

use strict;
use warnings;
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
sub slurp { my ($p) = @_; my $f = "$root/$p"; return -f $f ? read_file($f) : ''; }

my $routes     = slurp('lib/JawnOS/Routes/manager_reading.pm');
my $controller = slurp('lib/JawnOS/Controller/manager_reading.pm');
my $names      = slurp('lib/JawnOS/Routes.pm');
my $bundle     = slurp('lib/JawnOS/Manager/Core1_tables_hooks.pm');
my $menu       = slurp('templates/start_menu/start_menu.html.ep');
my $template   = slurp('templates/apps/reading.html.ep');
my $js         = slurp('public/js/reading.js');
my $known      = slurp('perl/gb/02_labels_and_collectives.pl');
my $menu_js    = slurp('public/js/manager/manager/05_start_menu.js');
my $windows_js = slurp('public/js/manager/windows/01_storage.js');

# --- route part ---------------------------------------------------------------
like($routes, qr/package JawnOS::Routes::manager_reading/, 'routes package');
like($routes, qr/\[48001,\s*'get',\s*'\/manager\/reading',\s*'action_48001'\]/, 'page route 48001');
like($routes, qr/\[48002,\s*'get',\s*'\/manager\/reading\/shelf'/, 'shelf route 48002');
like($routes, qr/\[48003,\s*'post',\s*'\/manager\/reading\/open'/, 'open route 48003');
like($routes, qr/\[48004,\s*'post',\s*'\/manager\/reading\/progress'/, 'progress route 48004');
like($routes, qr/\[48005,\s*'post',\s*'\/manager\/reading\/close'/, 'close route 48005');
like($routes, qr/action_4800[1-5]/, 'action names referenced');

# --- controller part ----------------------------------------------------------
like($controller, qr/package Manager;/, 'controller is package Manager');
for my $a (48001 .. 48005) {
	like($controller, qr/sub action_$a\b/, "controller defines action_$a");
}
like($controller, qr/reading_shelf/, 'shelf action calls reading_shelf');
like($controller, qr/reading_book_open/, 'open action calls reading_book_open');
like($controller, qr/reading_progress_save/, 'progress action calls reading_progress_save');
like($controller, qr/reading_session_stop/, 'close action calls reading_session_stop');
like($controller, qr/window_maker/, 'page action opens the app window');
like($controller, qr/app\s*=>\s*'reading'/, 'window_maker app is reading');

# --- registration --------------------------------------------------------------
like($names, qr/manager_reading/, 'manager_reading is in Routes @NAMES');
like($bundle, qr{/js/reading\.js}, 'reading.js is in the manager bundle');
like($menu, qr/id="reading_toggle"/, 'start menu has the reading tile');
like($menu, qr/hint="Reading"/, 'reading tile is labelled Reading');
like($menu, qr/category="media"/, 'reading tile is in the media category');

# --- window shell --------------------------------------------------------------
like($template, qr/id="reading"/, 'reading root element');
like($template, qr/id="reading_shelf"/, 'shelf container');
like($template, qr/id="reading_content"/, 'reader content container');
like($template, qr/id="reading_chapters"/, 'chapter dropdown');
like($template, qr/&subs::ui\('Reading'\)/, 'translatable Reading title');

# --- client --------------------------------------------------------------------
like($js, qr{/manager/reading/shelf}, 'js loads the shelf');
like($js, qr{/manager/reading/open}, 'js opens a book');
like($js, qr{/manager/reading/progress}, 'js saves progress');
like($js, qr{/manager/reading/close}, 'js closes the session');
like($js, qr/sendBeacon/, 'exit uses a reliable beacon stop');
like($js, qr/touchstart|touchend/, 'swipe touch handling');
like($js, qr/reading_chapters|fillChapters/, 'chapter dropdown wiring');
like($js, qr/bookmark/i, 'bookmark action');
like($js, qr/getSelection|clipboard/, 'copy excerpt support');

# --- start-menu tile wired to the app window (job 622 live check) -------------
like($known, qr/reading\s*=>\s*\{\s*icon\s*=>\s*'\/images\/decipherable\/file\.png'\s*\}/, 'reading is in gb::known_appts (jawnos_builtin_apps)');
like($menu_js, qr/reading_toggle:\s*'reading'/, 'reading_toggle is in startMenuIconApps');
like($js, qr/jQuery\(document\)\.on\('click',\s*'#reading_toggle'/, 'reading toggle click opens the window');
like($js, qr/appWindowOpener\('reading'/, 'toggle uses appWindowOpener for reading');
like($js, qr/window\.readingInit\s*=\s*init/, 'readingInit is exposed for window open');
like($js, qr/root\._readingBound\s*=\s*true/, 'init binds listeners on the current window root (re-binds after a DOM re-render)');
like($windows_js, qr/i == 'reading'[\s\S]{0,160}?readingInit\(\)/, 'app window opener initializes reading after render');

# --- home-extractor drift (no browser pdf.js to the reader) -------------------
my $help   = slurp('perl/help/topics_apps.pl');
my $domain = slurp('lib/JawnOS/Domain/Reading.pm');
my ($reading_topic) = $help =~ /(\$topic\{'reading'\}\s*=\s*\{.*?\n\t\};)/s;
ok(defined $reading_topic, 'Reading help topic found');
like($reading_topic, qr/PDF text is extracted on the House/, 'help says PDF text is extracted on the House');
unlike($reading_topic, qr/pdf\.js/i, 'Reading help no longer claims a pdf.js reader');
unlike($js, qr/client_extract\s*===\s*'pdfjs'/, 'no dead pdf.js client-extract branch');
like($js, qr/if \(res\.format === 'pdf' && !state\.chapters\.length\) \{/, 'PDF-without-text-layer placeholder branch kept');
like($js, qr/Your place and Reading time are still recorded/, 'placeholder still records place and Reading time');
like($domain, qr/JawnOS::PDF::Text reader/, 'domain header names the home PDF reader');
unlike($domain, qr/public\/js\/office\/vendor\/pdf\.js/, 'domain header no longer points at browser pdf.js');
unlike($domain, qr/client_extract/, 'domain drops the dead client_extract field');

done_testing();
