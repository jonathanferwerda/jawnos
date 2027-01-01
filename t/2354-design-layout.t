#!/usr/bin/env perl
# tests-for: templates/design.html.ep public/css/manager.css public/js/manager/design.js public/js/manager/design/00_shell.js public/js/manager/design/06_consultant.js public/js/manager/design/07_projects.js public/js/manager/design/04_analysis.js public/js/manager/design/05_library.js public/js/manager/design/02_ingest.js perl/help/topics_apps.pl docs/design-roadmap.md
# covers:    Design app layout rework (job 00001228): Marker-style left/right rails
#            with CSS, the 2D/3D centre stage, the AI chat dock at the bottom
#            with a visible chat log, right-rail analysis/library panels, rail
#            folding, and the help topic words for the new layout.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";

my $template = read_file("$root/templates/design.html.ep");
my $css = read_file("$root/public/css/manager.css");
my $manifest = read_file("$root/public/js/manager/design.js");
my $shell = read_file("$root/public/js/manager/design/00_shell.js");
my $consultant = read_file("$root/public/js/manager/design/06_consultant.js");
my $projects = read_file("$root/public/js/manager/design/07_projects.js");
my $analysis = read_file("$root/public/js/manager/design/04_analysis.js");
my $library = read_file("$root/public/js/manager/design/05_library.js");
my $ingest = read_file("$root/public/js/manager/design/02_ingest.js");
my $help = read_file("$root/perl/help/topics_apps.pl");
my $roadmap = read_file("$root/docs/design-roadmap.md");

# --- template: two side rails and the centre stage ---------------------------
like($template, qr/id="design_workbench"/, 'the template has the workbench wrapper');
like($template, qr/id="design_rail" class="design_rail design_rail_left"/, 'the left tools rail exists');
like($template, qr/id="design_rail_right" class="design_rail design_rail_right"/, 'the right project rail exists');
unlike($template, qr/id="design_bar"/, 'the old mashup top design bar is gone');
like($template, qr/id="design_toolbox_hide"/, 'the left rail has a hide toggle');
like($template, qr/id="design_toolbox_show"/, 'the left rail has a show toggle');
like($template, qr/id="design_rail_right_hide"/, 'the right rail has a hide toggle');
like($template, qr/id="design_rail_right_show"/, 'the right rail has a show toggle');
like($template, qr/group="sketch"/, 'the left rail holds the Sketch group');
like($template, qr/group="layers"/, 'the left rail holds the Layers group');
like($template, qr/group="project"/, 'the right rail holds the Project group');
like($template, qr/group="projects"/, 'the right rail holds the Projects group');
like($template, qr/id="design_center"/, 'the centre column exists');
like($template, qr/id="design_stage"/, 'the centre stage exists');
like($template, qr/id="design_view_bar"/, 'the centre stage has the view tabs');
for my $view (qw(sketch view3d sheet graph)) {
	like($template, qr/class="button design_view[^"]*" view="\Q$view\E"/, "the view tab for $view sits on the stage bar");
}
like($template, qr/id="design_sketch_view"/, 'the 2D sketch viewport is in the stage');
like($template, qr/id="design_view3d"/, 'the 3D viewport is in the stage');
like($template, qr/id="design_underlay"/, 'the underlay canvas is in the stage');
like($template, qr/id="design_sketch_canvas"/, 'the sketch canvas is in the stage');
my $stage_at = index($template, 'id="design_stage"');
my $chat_at = index($template, 'id="design_chat"');
ok($stage_at >= 0 && $chat_at > $stage_at, 'the AI chat dock comes after the stage, at the bottom');
like($template, qr/id="design_center".*?id="design_stage".*?id="design_chat"/s, 'the stage and the chat dock are both in the centre column');

# --- template: the bottom AI chat panel with a log --------------------------
like($template, qr/id="design_chat" class="design_chat" role="region"/, 'the chat dock is a region');
like($template, qr/id="design_consultant_log"/, 'the chat dock carries a chat log');
like($template, qr/class="design_chat_log"/, 'the log has the chat log class');
like($template, qr/id="design_consultant_prompt"/, 'the chat dock carries the prompt box');
like($template, qr/hint="Ask the consultant for a plan"/, 'the chat dock has an Ask button');
like($template, qr/hint="Undo the last applied operation"/, 'the chat dock has an Undo button');
like($template, qr/id="design_consultant_plan"/, 'the chat dock carries the plan area');
like($template, qr/id="design_consultant_status"/, 'the chat dock carries the status line');

# --- template: the project group and Open dialog ----------------------------
like($template, qr/id="design_name"/, 'the right rail carries the design name');
like($template, qr/id="design_units"/, 'the right rail carries the unit dropdown');
like($template, qr/id="design_pack"/, 'the right rail carries the pack dropdown');
like($template, qr/id="design_save"[^>]*hint="Save this design"/, 'the right rail carries Save');
like($template, qr/id="design_new"[^>]*hint="Start a new design"/, 'the right rail carries New');
like($template, qr/id="design_project_save"[^>]*hint="Save this design as a project"/, 'the right rail carries Save project');
like($template, qr/id="design_project_open"[^>]*hint="Open a saved design project"/, 'the right rail carries Open project');
like($template, qr/id="design_open_drawing"[^>]*hint="Open as drawing"/, 'the right rail keeps Open as drawing');
like($template, qr/id="design_projects_dialog"[^>]*role="dialog"/, 'the Open project dialog is a dialog');
like($template, qr/id="design_projects_close"[^>]*hint="Close this list"/, 'the dialog has a Close button');
like($template, qr/id="design_projects_list"/, 'the dialog has a project list');

# --- CSS: Marker-style rails, stage, chat dock, dialog ----------------------
like($css, qr/\/\* ---- Design ---/, 'manager.css has the Design section');
like($css, qr/#design button:focus-visible/, 'the Design rails keep a visible keyboard focus ring');
like($css, qr/#design_projects_dialog button:focus-visible/, 'the project dialog keeps a visible keyboard focus ring');
like($css, qr/\.design_chat_time \{ display: block; font-size: 10px/, 'chat rows carry a quiet timestamp line');
for my $rule (qw(
	.design_workbench
	.design_rail_left
	.design_rail_right
	.design_center
	.design_stage
	.design_view_bar
	.design_chat
	.design_chat_log
	.design_chat_row
	.design_dialog
	.design_project_row
)) {
	like($css, qr/\Q$rule\E/, "manager.css styles $rule");
}
like($css, qr/\.design_rail\[data-hidden="yes"\] \{ display: none; \}/, 'a hidden rail is display none');
like($css, qr/\.design_group\[data-open="no"\] > \.design_group_body \{ display: none; \}/, 'a folded group is closed before the script runs');

# --- JS: rail placement, chat log, projects, manifest -----------------------
like($analysis, qr/#design_rail_right/, 'the analysis panel mounts in the right rail');
like($library, qr/#design_rail_right/, 'the part library panel mounts in the right rail');
like($ingest, qr/getElementById\('design_rail'\)/, 'the underlay/trace panel stays in the left tools rail');
unlike($ingest, qr/window\.prompt\s*\(/, 'the underlay edit uses the house prompt, not window.prompt');
like($ingest, qr/jawnosPrompt\(/, 'the underlay correction opens jawnosPrompt');
unlike($consultant, qr/getElementById\('design_rail'\)/, 'the consultant no longer mounts in a side rail');
unlike($consultant, qr/rail\.insertAdjacentHTML/, 'the consultant injects no rail fold');
like($consultant, qr/function designConsultantLog\(/, 'the consultant defines a chat log row writer');
like($consultant, qr/design_chat_row/, 'the chat log renders chat rows');
like($consultant, qr/design_consultant_log/, 'the chat log targets the bottom dock log');
like($consultant, qr/designConsultantLog\('ask'/, 'the asked prompt is logged');
like($consultant, qr/designConsultantLog\('plan'/, 'applied and undone operations are logged');
like($consultant, qr{/manager/design/consultant}, 'the consultant still posts to the consultant route');
like($shell, qr/designProjectSet\(''\)/, 'New clears the current design project');
like($projects, qr/function designRailToggle\(/, 'the projects part folds the rails');
like($projects, qr/function designRailsApply\(/, 'the projects part applies saved rail state');
like($projects, qr/design_rail_hidden_/, 'the rail fold state is kept in localStorage');
like($projects, qr/id="design_projects_dialog"|design_projects_dialog/, 'the projects part wires the Open dialog');
like($projects, qr/localStorage\.getItem\('design_rail_hidden_/, 'the projects part reads the saved rail state');
like($manifest, qr/07_projects\.js/, 'the manifest names 07_projects.js');
like($manifest, qr/06_consultant\.js - the consultant chat dock at the bottom/, 'the manifest describes the bottom chat dock');

# --- help topic: the new layout words ---------------------------------------
my ($topic) = $help =~ /(\$topic\{'design'\} = \{.*?\n\t\};\n)/s;
ok(defined $topic, 'the Design help topic exists');
like($topic // '', qr/left Tools rail/, 'the help topic names the left tools rail');
like($topic // '', qr/right Project rail/, 'the help topic names the right project rail');
like($topic // '', qr/AI chat panel docked at the bottom/, 'the help topic names the bottom AI chat panel');
like($topic // '', qr/chat log/, 'the help topic names the chat log');
like($topic // '', qr/kept with the design/, 'the help topic says the chat log is kept with the design');
like($topic // '', qr/Save project/, 'the help topic names Save project');
like($topic // '', qr/Open project/, 'the help topic names Open project');
my ($controls) = ($topic // '') =~ /controls => \[ (.*?) \]/s;
my @controls = ($controls // '') =~ /'([^']+)'/g;
my %on_screen = map { $_ => 1 } (
	($template =~ /hint="([^"<>{}]+)"/g),
	($template =~ /&subs::ui\('((?:[^'\\]|\\.)*)'\)/g),
);
my @missing = grep { !$on_screen{$_} } @controls;
is_deeply(\@missing, [], 'every control the Design topic names is a fixed label on screen');

# --- roadmap names the layout rework ----------------------------------------
like($roadmap, qr/Layout and projects/, 'the design roadmap records the layout and projects rework');
like($roadmap, qr/two-rail|Toolbar|Tools rail/s, 'the roadmap describes the two-rail layout');

# --- keyboard and focus-visible accessibility charm polish ------------------
like($template, qr/id="design_toolbox_hide"[^\n]*aria-controls="design_rail"[^\n]*aria-expanded="true"/, 'the left rail hide button names its controlled rail');
like($template, qr/id="design_toolbox_show"[^\n]*aria-controls="design_rail"[^\n]*aria-expanded="false"/, 'the left rail show button names its controlled rail');
like($template, qr/id="design_rail_right_hide"[^\n]*aria-controls="design_rail_right"[^\n]*aria-expanded="true"/, 'the right rail hide button names its controlled rail');
like($template, qr/id="design_rail_right_show"[^\n]*aria-controls="design_rail_right"[^\n]*aria-expanded="false"/, 'the right rail show button names its controlled rail');
like($template, qr/view="sketch" role="tab" aria-selected="true" aria-controls="design_sketch_view"/, 'the sketch tab is a selected ARIA tab');
like($template, qr/view="view3d" role="tab" aria-selected="false" aria-controls="design_view3d"/, 'the 3D tab is an ARIA tab');
like($template, qr/view="sheet" role="tab" aria-selected="false" aria-controls="design_sheet"/, 'the Sheet tab is an ARIA tab');
like($template, qr/view="graph" role="tab" aria-selected="false" aria-controls="design_graph"/, 'the Graph tab is an ARIA tab');
my $tab_count = () = $template =~ /role="tab"/g;
is($tab_count, 4, 'all four view tabs carry the tab role');
for my $n (1 .. 4) {
	like($template, qr/aria-keyshortcuts="Alt\+$n"/, "the stage bar names the Alt+$n view shortcut");
}
my $panel_count = () = $template =~ /role="tabpanel"/g;
cmp_ok($panel_count, '>=', 4, 'the four view panels are tabpanels');
like($template, qr/id="design_consultant_log"[^>]*role="log"/, 'the chat log is an ARIA log region');
like($template, qr/id="design_consultant_log"[^>]*aria-live="polite"/, 'the chat log keeps aria-live');
like($template, qr/id="design_consultant_prompt"[^\n]*aria-label="/, 'the chat prompt carries an accessible name');
like($template, qr/id="design_project_open"[^>]*aria-expanded="false"[^>]*aria-controls="design_projects_dialog"/, 'Open project names the dialog it opens');
like($template, qr/id="design_project_open"[^>]*aria-haspopup="dialog"/, 'Open project announces a dialog');
like($template, qr/id="design_projects_dialog"[^>]*aria-labelledby="design_projects_title"/, 'the dialog is labelled by its title');
like($template, qr/id="design_projects_dialog"[^>]*aria-hidden="true"/, 'the closed dialog starts aria-hidden');
like($template, qr/id="design_projects_title"/, 'the dialog title has an id');
like($template, qr/id="design_save"[^>]*aria-keyshortcuts="Control\+S Meta\+S"/, 'Save advertises Ctrl/Cmd+S');
like($template, qr/id="design_project_save"[^>]*aria-keyshortcuts="Control\+Shift\+S Meta\+Shift\+S"/, 'Save project advertises Ctrl/Cmd+Shift+S');
like($template, qr/id="design_project_open"[^>]*aria-keyshortcuts="Control\+O Meta\+O"/, 'Open project advertises Ctrl/Cmd+O');
like($template, qr/id="design_new"[^>]*aria-keyshortcuts="Control\+N Meta\+N"/, 'New advertises Ctrl/Cmd+N');

like($css, qr/\.design_rail_head \{[^}]*position: sticky/, 'the rail heads stick while the rail scrolls');
like($css, qr/\.design_view_bar \.design_view\.selected \{[^}]*var\(--accent/, 'the active view tab uses the theme accent');
unlike($css, qr/background: #2b4a6f/, 'the ask row drops the hard-coded dark blue plate');
unlike($css, qr/background: #4a2424/, 'the error row drops the hard-coded dark red plate');
like($css, qr/\.design_chat_row \{[^}]*color: var\(--ink/, 'chat rows use the theme ink for contrast');
like($css, qr/\.design_chat_row\.error \{[^}]*border-left-color: #b42318/, 'the error row keeps a clear accent edge');
like($css, qr/\.design_chat_row\.ask \{[^}]*border-left-color: var\(--accent/, 'the ask row uses the theme accent edge');
like($css, qr/#design \.design_chat_log:focus-visible/, 'the chat log has a visible focus ring');
like($css, qr/\@media \(prefers-reduced-motion: reduce\)/, 'the Design styles respect prefers-reduced-motion');
like($css, qr/transition: none !important/, 'reduced motion turns transitions off');

like($shell, qr/function designShortcutAllowed\(/, 'the shell scopes shortcuts to the Design app');
like($shell, qr/function designTypingField\(/, 'the shell protects typing fields from single-key shortcuts');
like($shell, qr/key === 's'/, 'the shell handles the Save shortcut');
like($shell, qr/e\.shiftKey/, 'the shell distinguishes Save project with Shift');
like($shell, qr/designProjectSave\(\)/, 'Ctrl+Shift+S calls Save project');
like($shell, qr/key === 'o'/, 'the shell handles the Open project shortcut');
like($shell, qr/designProjectsDialogShow\(\)/, 'Ctrl+O opens the project dialog');
like($shell, qr/key === 'n'/, 'the shell handles the New shortcut');
like($shell, qr/designNew\(\)/, 'Ctrl+N starts a new design');
like($shell, qr/\^\[1-4\]\$/, 'the shell handles the Alt+1..4 view shortcuts');
like($shell, qr/'sketch', 'view3d', 'sheet', 'graph'/, 'the shortcuts map to the four views');
like($shell, qr/ArrowLeft/, 'the view tab bar handles ArrowLeft');
like($shell, qr/ArrowRight/, 'the view tab bar handles ArrowRight');
like($shell, qr/attr\('aria-selected', 'false'\)/, 'switching a view clears aria-selected on the other tabs');
like($shell, qr/attr\('aria-selected', 'true'\)/, 'switching a view marks the chosen tab aria-selected');
like($consultant, qr/keydown', '#design_consultant_prompt'/, 'the chat prompt handles Enter to ask');
like($consultant, qr/e\.key === 'Enter' \&\& !e\.shiftKey/, 'Enter sends and Shift+Enter keeps a newline');
like($consultant, qr/designConsultantAsk\(\)/, 'Enter runs designConsultantAsk');
like($projects, qr/returnFocus/, 'the project dialog remembers where focus returns');
like($projects, qr/aria-hidden', 'false'/, 'opening the dialog clears aria-hidden');
like($projects, qr/aria-hidden', 'true'/, 'closing the dialog sets aria-hidden');
like($projects, qr/e\.key === 'Tab'/, 'the project dialog traps Tab');
like($projects, qr/e\.shiftKey \&\& document\.activeElement === first/, 'Shift+Tab wraps from the first control to the last');
like($projects, qr/e\.key === 'ArrowDown'/, 'the project dialog handles ArrowDown');
like($projects, qr/e\.key === 'ArrowUp'/, 'the project dialog handles ArrowUp');
like($projects, qr/e\.key === 'Home'/, 'the project dialog handles Home');
like($projects, qr/e\.key === 'End'/, 'the project dialog handles End');
like($projects, qr/back\.focus\(\)|trigger\.focus\(\)/, 'closing the dialog restores focus to Open project');
like($projects, qr/aria-expanded', left \? 'false' : 'true'/, 'the left rail toggle reflects aria-expanded');
like($projects, qr/aria-expanded', right \? 'false' : 'true'/, 'the right rail toggle reflects aria-expanded');
like($projects, qr/design_toolbox_show'\)\.focus\(\)/, 'hiding a rail moves focus to its show button');

like($topic // '', qr/Keyboard and screen reader operation/, 'the help topic describes keyboard and screen reader use');
like($topic // '', qr/Ctrl\+S saves/, 'the help topic names Ctrl+S');
like($topic // '', qr/Ctrl\+Shift\+S saves the project/, 'the help topic names Ctrl+Shift+S');
like($topic // '', qr/Ctrl\+O opens the project dialog/, 'the help topic names Ctrl+O');
like($topic // '', qr/Ctrl\+N starts a new design/, 'the help topic names Ctrl+N');
like($topic // '', qr/Alt\+1 to Alt\+4/, 'the help topic names the view shortcuts');
like($topic // '', qr/Enter asks the consultant/, 'the help topic says Enter asks in the chat');
like($topic // '', qr/Shift\+Enter adds a new line/, 'the help topic says Shift+Enter adds a line');
like($topic // '', qr/Escape closes the Open project dialog/, 'the help topic names Escape');
like($topic // '', qr/arrow keys move through the project list/, 'the help topic names the dialog arrow navigation');
like($roadmap, qr/Keyboard and accessibility charm polish/, 'the design roadmap records the accessibility polish');
like($roadmap, qr/'design' row lists the same keys \(job 00001263\)/, 'the design roadmap records the landed keyboard_shortcuts row');
my $help_pl = read_file("$root/perl/help.pl");
like($help_pl, qr/'design' => \[\s*\[ 'Ctrl\/Cmd\+S', 'Save the design in the shared project' \]/, 'the help registry has the design shortcut row');
like($help_pl, qr/\[ 'Ctrl\/Cmd\+Shift\+S', 'Save the design as a project/, 'the design shortcut row lists Save project');
like($help_pl, qr/\[ 'Ctrl\/Cmd\+O', 'Open the saved design projects list' \]/, 'the design shortcut row lists Open project');
like($help_pl, qr/\[ 'Ctrl\/Cmd\+N', 'Start a new design' \]/, 'the design shortcut row lists New');
like($help_pl, qr/\[ 'Alt\+1\.\.4', 'Switch between the 2D sketch, 3D view, Sheet and Graph' \]/, 'the design shortcut row lists the view shortcuts');
like($help_pl, qr/\[ 'ArrowLeft \/ ArrowRight', 'Move between the view tabs' \]/, 'the design shortcut row lists tab navigation');
like($help_pl, qr/\[ 'Enter', 'Send the question in the AI chat prompt' \]/, 'the design shortcut row lists chat Enter');
like($help_pl, qr/\[ 'Shift\+Enter', 'Start a new line in the AI chat prompt' \]/, 'the design shortcut row lists chat Shift+Enter');
like($help_pl, qr/\[ 'Escape', 'Close the Open project dialog' \]/, 'the design shortcut row lists Escape');
like($help_pl, qr/marker design music synth studio terminal ide/, 'the shortcut order places design beside marker');
my $sheet = read_file("$root/docs/KEYBOARD-SHORTCUTS.md");
like($sheet, qr/^## Design$/m, 'the generated shortcut sheet has the Design section');
like($sheet, qr/\| `Ctrl\/Cmd\+S` \| Save the design in the shared project \|/, 'the sheet lists Design Save');
like($sheet, qr/\| `Escape` \| Close the Open project dialog \|/, 'the sheet lists Design Escape');

# --- node syntax for the new JS parts ---------------------------------------
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
SKIP: {
	skip 'node is not installed', 3 unless defined $node && length $node && -x $node;
	for my $part ('public/js/manager/design/06_consultant.js', 'public/js/manager/design/07_projects.js', 'public/js/manager/design/00_shell.js') {
		my $err = `$node --check '$root/$part' 2>&1`;
		is($?, 0, "node --check passes on $part") or diag($err);
	}
}

done_testing();
