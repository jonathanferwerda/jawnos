# tests-for: public/css/universal.css public/css/manager.css public/css/store.css templates/pseudonyms.html.ep templates/apps/health.html.ep public/js/manager/manager/04_search.js
# covers:    every in-input search list wears the window's frame and one flat
#            row face, so the global search, the start menu, the Store and the
#            Health app read as the same surface.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();

my $universal  = read_file("$root/public/css/universal.css");
my $manager    = read_file("$root/public/css/manager.css");
my $store      = read_file("$root/public/css/store.css");
my $pseudonyms = read_file("$root/templates/pseudonyms.html.ep");
my $health     = read_file("$root/templates/apps/health.html.ep");
my $search_js  = read_file("$root/public/js/manager/manager/04_search.js");

# --- the shared face is the window's frame -----------------------------------
my ($drop_selector, $drop_body) = $universal =~ /([^{}]*#search_results[^{}]*)\{([^{}]*)\}/s;
ok(defined $drop_body, 'the shared dropdown face is in universal.css');
like($drop_body // '', qr/border-style:\s*solid/, 'it is a solid frame');
like($drop_body // '', qr/border-width:\s*var\(--window_border/, 'its width is the window border width');
like($drop_body // '', qr/border-color:\s*var\(--window_border_colour/, 'its colour is the window border colour');
like($drop_body // '', qr/border-radius:\s*var\(--window_radius/, 'its corners are the window radius');
like($drop_body // '', qr/background-color:\s*var\(--panel\)/, 'it sits on the panel');
like($drop_body // '', qr/box-shadow:/, 'it lifts off the page');
like($drop_body // '', qr/overflow-y:\s*auto/, 'and scrolls');

for my $id (qw(search_results start_menu_search_results customer_search_results store_register_results store_register_customer_results store_floor_customer_results health_search_results)) {
	like($drop_selector // '', qr/#\Q$id\E\b/, "the shared face includes #$id");
}

# --- the shared row face -----------------------------------------------------
my ($row_selector, $row_body) = $universal =~ /([^{}]*\.manager_search_result[^{}]*)\{([^{}]*)\}/s;
ok(defined $row_body, 'the shared row face is in universal.css');
like($row_body // '', qr/display:\s*flex/, 'a row is a flex line');
like($row_body // '', qr/align-items:\s*center/, 'centred on its own line');
like($row_body // '', qr/padding:\s*7px 10px/, 'with the shared padding');
like($row_body // '', qr/border:\s*0/, 'and no card border');
like($row_body // '', qr/border-color:\s*transparent/, 'a button row keeps its structural edge invisible');
like($row_body // '', qr/background-color:\s*transparent/, 'on a flat background');
like($row_body // '', qr/cursor:\s*var\(--jawnos-cursor-pointer/, 'its pointer follows the cursor set');
for my $class (qw(manager_search_result cx_result store_register_result store_register_customer_result health_search_result)) {
	like($row_selector // '', qr/\.\Q$class\E\b/, "the shared row face includes .$class");
}
my ($selected_selector, $selected_body) = $universal =~ /([^{}]*\.manager_search_result:hover[^{}]*)\{([^{}]*)\}/s;
like($selected_body // '', qr/var\(--accent-soft/, 'hover and the keyboard choice share the soft accent fill');
like($selected_body // '', qr/border-color:\s*transparent/, 'and keep the button row\'s edge invisible');
like($selected_selector // '', qr/\.health_search_result\.health_search_on/, 'Health\'s picked row joins that fill');

# --- the dock search keeps its box, not its face -----------------------------
my ($pseudo_style) = $pseudonyms =~ /<div id="search_results" class="search_results" style="([^"]*)"/;
ok(defined $pseudo_style, 'the dock search keeps its id and class');
unlike($pseudo_style // '', qr/\bborder\b/, 'the inline style no longer sets a border');
unlike($pseudo_style // '', qr/border-radius/, 'or a corner radius');
for my $kept (qw(height:200px font-size:22px position:fixed display:none bottom:55px right:173px)) {
	like($pseudo_style // '', qr/\Q$kept\E/, "it keeps $kept");
}

# --- the app rules let the shared face through -------------------------------
my ($start_menu_rule) = $manager =~ /(#start_menu_search_results\s*\{[^}]*\})/s;
ok(defined $start_menu_rule, 'the start menu keeps its own #start_menu_search_results rule');
like($start_menu_rule // '', qr/overflow-y:\s*auto/, 'and its scrolling');
unlike($start_menu_rule // '', qr/\bborder:/, 'without a face of its own');
unlike($start_menu_rule // '', qr/background-color/, 'or its own background');

my ($customer_rule) = $store =~ /(#customer_search_results\s*\{[^}]*\})/s;
ok(defined $customer_rule, 'the Store customer dropdown keeps its placement');
like($customer_rule // '', qr/position:\s*absolute/, 'still placed over the ribbon');
unlike($customer_rule // '', qr/\bborder:/, 'but no longer draws its own border');
unlike($customer_rule // '', qr/box-shadow/, 'or its own shadow');

my ($item_rule) = $store =~ /(\.store_register_result\s*\{[^}]*\})/s;
ok(defined $item_rule, 'the Register item row keeps its own layout');
like($item_rule // '', qr/justify-content:\s*space-between/, 'name on the left, price on the right');
like($item_rule // '', qr/min-height:\s*52px/, 'and its touch height');
unlike($item_rule // '', qr/\bborder:/, 'with the card border gone');
unlike($item_rule // '', qr/padding:/, 'and its padding left to the shared row');

my ($cx_rule) = $store =~ /(\.store_register_customer_result\s*\{[^}]*\})/s;
ok(defined $cx_rule, 'the customer row keeps its own sizing');
like($cx_rule // '', qr/min-height:\s*48px/, 'including its touch height');
unlike($cx_rule // '', qr/\bborder:/, 'without a card border');
unlike($cx_rule // '', qr/background-color/, 'or a card fill');

my ($health_rule) = $health =~ /(#health \.health_search_result\s*\{[^}]*\})/s;
ok(defined $health_rule, 'Health keeps its own row sizing');
like($health_rule // '', qr/font-size:\s*14px/, 'a 14px row');
unlike($health_rule // '', qr/\bpadding:/, 'but not its own padding');
unlike($health_rule // '', qr/\bborder/, 'or a border');
unlike($health_rule // '', qr/background/, 'or a fill');
unlike($health, qr/#health \.health_search_result:hover/, 'and the old teal hover is gone');

# --- the placement script leaves the border to CSS ---------------------------
unlike($search_js, qr/'border-width'\s*:/, 'the search placement no longer writes a border width');
unlike($search_js, qr/\b3px\b/, 'and no hard-coded 3px remains');

done_testing();
