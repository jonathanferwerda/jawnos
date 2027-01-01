# tests-for: templates/design.html.ep public/js/manager/design.js public/js/manager/design/00_shell.js public/js/manager/design/07_projects.js lib/JawnOS/Controller/manager_design.pm lib/JawnOS/Routes/manager_design.pm lib/JawnOS/Routes.pm lib/JawnOS/Manager/Core1_tables_hooks.pm perl/gb/02_labels_and_collectives.pl templates/start_menu/start_menu.html.ep perl/help/topics_apps.pl docs/roadmap.md
# covers:    Design slice 1a: the Design app page shell (template, route, controller, JS shell,
#            lazy maps, start-menu icon, registry and help topic) against the shared project record.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

# The Design app shell (slice 1a). The Design document and the shared Marker
# session record belong to slice 1b (lib/JawnOS/Domain/Design.pm); this pins
# the page, the routes and controller that call the shared subs::design_* API,
# the lazy chunk maps, the start-menu toggle and the help topic.

my $root = repo_root();
my $template = read_file("$root/templates/design.html.ep");
my $index = read_file("$root/public/js/manager/design.js");
my $shell = read_file("$root/public/js/manager/design/00_shell.js");
my $controller = read_file("$root/lib/JawnOS/Controller/manager_design.pm");
my $routes = read_file("$root/lib/JawnOS/Routes/manager_design.pm");
my $routes_pm = read_file("$root/lib/JawnOS/Routes.pm");
my $hooks = read_file("$root/lib/JawnOS/Manager/Core1_tables_hooks.pm");
my $registry = read_file("$root/perl/gb/02_labels_and_collectives.pl");
my $start_menu = read_file("$root/templates/start_menu/start_menu.html.ep");
my $help = read_file("$root/perl/help/topics_apps.pl");

# --- the page: name, unit, pack, views, save and the handoff back ------------
like($template, qr/<div id="design" class="design">/, 'the Design page has its root element');
like($template, qr/id="design_name"/, 'the header carries the design name');
like($template, qr/id="design_units"/, 'the header carries the unit dropdown');
like($template, qr/\@\{ \$units \|\| \[ 'mm', 'cm', 'in' \] \}/, 'the unit dropdown offers mm, cm and in');
like($template, qr/id="design_pack"/, 'the header carries the pack selector');
# The pack selector offers the declared pack ids (the sewing pack's id is
# 'sewing', not 'pattern') and every option value has its packs/<id>.js part.
my ($pack_list) = $template =~ /foreach my \$p \(qw\/([^\/]+)\/\)/;
my @pack_ids = split /\s+/, ($pack_list // '');
is_deeply(\@pack_ids, [qw(house board network sewing vehicle)], 'the pack selector offers the declared pack ids');
unlike($template, qr/\bpattern\b/, 'the pack selector does not offer an unregistered pattern pack id');
for my $id (@pack_ids) {
	ok(-f "$root/public/js/manager/design/packs/$id.js", "the pack option $id has its JS part packs/$id.js");
}
like($template, qr/hint="Save this design"/, 'the Save button says what it saves');
like($template, qr/id="design_new"[^>]*hint="Start a new design"/, 'the New button starts a new design');
like($template, qr/id="design_open_drawing"[^>]*hint="Open as drawing"/, 'the Open as drawing button names the handoff back to Marker');
like($template, qr/id="design_view3d"/, 'the 3D view placeholder exists');
like($template, qr/id="design_sheet"/, 'the Sheet view placeholder exists');
like($template, qr/id="design_graph"/, 'the Graph view placeholder exists');
like($template, qr/id="design_underlay"/, 'the raster underlay has its own canvas');
like($template, qr/id="design_sketch_canvas"/, 'the sketch canvas sits over the underlay');
like($template, qr/id="design_session"/, 'the page carries the shared project session');
like($template, qr/var designStart = <%== encode_json\(\$document\) %>;/, 'the starting document is handed to the script');

# --- the JS shell: one lazy chunk, an init, a save and the pack contract ----
like($index, qr/\/\* \[\[js-split\]\]/, 'design.js carries the js-split manifest');
like($index, qr/00_shell\.js/, 'the manifest names the shell part');
like($index, qr/function designDefaultDoc/, 'the index defines the v1 fallback document');
like($shell, qr/function designInit\(\)/, 'the shell defines designInit');
like($shell, qr/function designOpen\(/, 'the shell defines designOpen for other apps');
like($shell, qr/function designPackRegister\(/, 'a pack registers itself through designPackRegister');
like($shell, qr/var jawnosDesignPacks = \{\};/, 'the pack registry global matches the pack contract');
like($shell, qr/function registerDesignPack\(name, def\)/, 'the contract registerDesignPack entry exists');
like($shell, qr/function designPackLoad\(/, 'a pack script loads on demand from design/packs/');
like($shell, qr/url: '\/manager\/design\/document'/, 'the shell reads the shared document route');
like($shell, qr/url: '\/manager\/design\/save'/, 'the shell posts to the save route');
like($shell, qr/session_uuid: designSession\(\)/, 'the save carries the session uuid');
like($shell, qr/document: JSON\.stringify\(doc\)/, 'the save carries the document JSON');
like($shell, qr/url: '\/manager\/design\/packs'/, 'the shell fetches the pack contract');
like($shell, qr/'\/manager\/marker\?session='/ , 'Open as drawing returns to Marker on the same session');
like($shell, qr/script\.src = '\/js\/three\.min\.js'/, 'three.js is loaded from the 3D view');
like($shell, qr/function designView3dOpen\(\)/, 'the 3D view is opened lazily');
like($shell, qr/\$\(document\)\.on\('click', '#design_toggle'/, 'the chunk owns the #design_toggle handler');
like($shell, qr/jawnosLoadApp\('design'/, 'designOpen loads the chunk lazily');
like($shell, qr/designState\.doc = loaded\.document/, 'the loaded document replaces the state');

# --- the controller and routes call the shared domain API --------------------
for my $action (qw/action_44890 action_44891 action_44892 action_44893/) {
	like($controller, qr/\bsub\s+\Q$action\E\b/, "the controller defines $action");
}
like($controller, qr/&subs::design_document_v1\(\)/, 'the page asks the domain for a fresh document');
like($controller, qr/&subs::design_load\(\$session\)/, 'the document route reads the shared record');
like($controller, qr/&subs::design_save\(\$session, \$doc\)/, 'the save route stores the document');
like($controller, qr/&subs::design_pack_contract\(\)/, 'the packs route serves the pack contract');
like($controller, qr/&Manager::window_maker\(\{ [^}]*app => 'design'/, 'the page opens inside a Manager window');
like($routes, qr/\[44890, 'get', '\/manager\/design', 'action_44890'\]/, 'the page route is registered');
like($routes, qr/\[44891, 'get', '\/manager\/design\/document', 'action_44891'\]/, 'the document route is registered');
like($routes, qr/\[44892, 'post', '\/manager\/design\/save', 'action_44892'\]/, 'the save route is registered');
like($routes, qr/\[44893, 'get', '\/manager\/design\/packs', 'action_44893'\]/, 'the packs route is registered');
like($routes, qr/\[44894, 'post', '\/manager\/design\/kernel', 'action_44894'\]/, 'the analysis kernel dispatcher route is registered');
like($controller, qr/\bsub\s+action_44894\b/, 'the controller defines the kernel dispatcher');
like($controller, qr/op => registry \| params \|/, 'the kernel dispatcher documents its ops');
like($routes_pm, qr/\bmanager_design\b/, 'manager_design is listed in @NAMES');
like($template, qr/use Mojo::JSON qw\/encode_json\//, 'the template encodes the starting document');

# --- the lazy maps, registry and start-menu icon ----------------------------
my ($apps_block) = $hooks =~ /our %manager_app_scripts = \((.*?)\n\);/s;
like($apps_block // '', qr/\bdesign\s*=>\s*\[qw\(\/js\/manager\/design\.js\)\]/, 'design is a lazy app chunk');
my ($bundle_block) = $hooks =~ /our \@manager_bundle_files = qw\((.*?)\);/s;
like($bundle_block // '', qr{/js/manager/design\.js}, 'design.js is a bundle entry');
my ($entry_block) = $hooks =~ /our %manager_app_entry = \((.*?)\n\);/s;
like($entry_block // '', qr/\bdesign\s*=>\s*\[qw\([^)]*designInit[^)]*\)\]/, 'designInit is an entry stub');
my ($toggle_block) = $hooks =~ /our %manager_toggle_apps = \((.*?)\n\);/s;
like($toggle_block // '', qr/\bdesign_toggle\s*=>\s*'design'/, 'design_toggle lazy-loads the design chunk');
like($registry, qr/\bdesign\s*=>\s*\{ icon => "\/images\/decipherable\/palette\.png" \}/, 'known_appts registers the design app');
like($start_menu, qr/id="design_toggle"[^\n]*hint="Design"/, 'the start menu has the Design icon');

# --- the help topic names the app and every control is on screen ------------
my ($topic) = $help =~ /(\$topic\{'design'\} = \{.*?\n\t\};\n)/s;
ok(defined $topic, 'the Design help topic exists');
like($topic // '', qr/app => 'design'/, 'the Design topic is the design app page');
like($topic // '', qr/title => 'Design'/, 'the Design topic is titled Design');
like($topic // '', qr/summary => '[^']+'/, 'the Design topic has a summary');
like($topic // '', qr/body => \[/, 'the Design topic has a body');
like($topic // '', qr/verified => '2026-12-31'/, 'the Design topic records when it was verified');

my ($controls) = ($topic // '') =~ /controls => \[ (.*?) \]/s;
my @controls = ($controls // '') =~ /'([^']+)'/g;
ok(scalar(@controls) >= 5, 'the Design topic names its controls');
my %on_screen = map { $_ => 1 } (
	($template =~ /hint="([^"<>{}]+)"/g),
	($template =~ /&subs::ui\('((?:[^'\\]|\\.)*)'\)/g),
);
my @missing = grep { !$on_screen{$_} } @controls;
is_deeply(\@missing, [], 'every control the Design topic names is a fixed label on screen');

# --- the layout rework and project library (job 00001228) --------------------
like($template, qr/id="design_rail_right"/, 'the right project rail exists');
like($template, qr/id="design_chat"/, 'the bottom AI chat dock exists');
like($template, qr/id="design_consultant_log"/, 'the chat dock carries a chat log');
like($template, qr/id="design_project_save"/, 'the template carries Save project');
like($template, qr/id="design_project_open"/, 'the template carries Open project');
like($template, qr/id="design_projects_dialog"/, 'the template carries the Studio-style Open dialog');
like($index, qr/07_projects\.js/, 'the manifest names the projects part');
my $proj_js = read_file("$root/public/js/manager/design/07_projects.js");
like($proj_js, qr{/manager/design/project/save}, 'the projects part posts to the project save route');
like($proj_js, qr{/manager/design/project/load}, 'the projects part opens a saved project');


done_testing();
