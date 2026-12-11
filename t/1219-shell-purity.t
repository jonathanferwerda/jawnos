# tests-for: public/js/manager/manager.js public/js/manager/windows.js
# tests-for: public/js/manager/windows/*.js public/js/manager/taskbar*.js
# tests-for: public/js/manager/lazy.js public/js/manager/notifications_toast.js
# tests-for: public/js/manager/shell_layout.js public/js/manager/shell_workspaces.js
# tests-for: public/js/universal.js public/js/universal/*.js
# tests-for: public/js/manager/websocket.js public/js/manager/websocket/*.js
# tests-for: public/js/manager/soft_keyboard.js public/js/manager/soft_keyboard/*.js
# tests-for: public/js/manager/desk.js public/js/manager/dialog.js public/js/manager/texture.js
# tests-for: public/js/manager/clothesline.js public/js/manager/stored.js public/js/manager/screen_sources.js
# tests-for: public/js/manager/game_session.js public/js/manager/keyboard.js public/js/manager/keyboard/01_side_dock.js
# tests-for: public/js/manager/remote_input.js public/js/manager/text_editor_variables.js
# tests-for: public/js/manager/printer_common.js public/js/manager/backgroundprinter.js
# tests-for: public/js/manager/window_share_host.js public/js/pm.js
# covers:    The shell boundary from docs/refresh-roadmap.md. A shell file may
#            not name an app's symbols: a thejawn/assistant identifier, an
#            app-namespace DOM selector (.office_view, #gallery) or an
#            app-namespace code identifier (musicToggle, music_data) is a
#            boundary leak. Comments are stripped before the scan, so a comment
#            that mentions a feature never trips the gate. %ALLOWED records the
#            existing shell responsibilities the window manager, taskbar and
#            console router genuinely own, each with a reason. Anything else
#            fails naming its file:line:text.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";

# The shell boundary (docs/refresh-roadmap.md, scripts/refresh_rate.pl). The
# split folders stay shell; keyboard/01_side_dock.js is the one shell part in an
# otherwise app folder. A new shell file belongs here and in the tests-for
# header above.
my @SHELL_FILES = qw(
	public/js/manager/manager.js
	public/js/manager/windows.js
	public/js/manager/lazy.js
	public/js/manager/notifications_toast.js
	public/js/manager/shell_layout.js
	public/js/manager/shell_workspaces.js
	public/js/universal.js
	public/js/manager/websocket.js
	public/js/manager/soft_keyboard.js
	public/js/manager/desk.js
	public/js/manager/dialog.js
	public/js/manager/texture.js
	public/js/manager/clothesline.js
	public/js/manager/stored.js
	public/js/manager/screen_sources.js
	public/js/manager/game_session.js
	public/js/manager/keyboard.js
	public/js/manager/keyboard/01_side_dock.js
	public/js/manager/remote_input.js
	public/js/manager/text_editor_variables.js
	public/js/manager/printer_common.js
	public/js/manager/backgroundprinter.js
	public/js/manager/window_share_host.js
	public/js/pm.js
);
my @SHELL_GLOBS = qw(
	public/js/manager/windows/*.js
	public/js/manager/taskbar*.js
	public/js/manager/websocket/*.js
	public/js/manager/soft_keyboard/*.js
	public/js/universal/*.js
);

# The app namespaces. A shell file must not grow a selector, data attribute or
# function name for any of these.
my @APP_NAMESPACES = qw(
	music office health studio stage store budget people notes tasks warehouse
	market measures travel weather power sound network phone ide editor gallery
	clock coding agents embedded inventory security transaction attributes
	controllers folders
);

# file -> [ qr/symbol/, 'why the shell owns it' ]
#
# Keep the matcher against the symbol (not the line) and the reason one line.
# An entry that permits a thejawn* symbol is never honoured: the companion is a
# feature, not shell.
my %ALLOWED = (
	'public/js/manager/manager.js' => [
		[ qr/\Aassistant(?:_view|_question|GrowInput)?\z/, 'the associate tile: restored panel, input grower and selector' ],
	],
	'public/js/manager/windows.js' => [
		[ qr/\Aassistant(?:_view|_header|_question|GrowInput)?\z/, 'the window manager treats an associate as a tile member' ],
		[ qr/\A(?:inventory_details|store_list|store_setting_lister)\z/, 'window-storage key -> app alias table' ],
		[ qr/\A\.folders_dialog_title\z/, 'shared dialog title selector (folders markup)' ],
		[ qr/\A\.budget_current_information\z/, 'budget window restore anchor' ],
		[ qr/\A\.notes\z/, 'notes textarea class restored into a window' ],
		[ qr/\A(?:budgetLight|budgetLightRestore)\z/, 'budget window open/close lifecycle (guarded)' ],
		[ qr/\Aweather(?:Load|Bind)\z/, 'weather window restore reload (guarded)' ],
		[ qr/\AtransactionStorageRetriever\z/, 'transaction window restore (guarded)' ],
	],
	'public/js/manager/windows/00_store.js' => [
		[ qr/\Amusic_fullscreen(?:_gesture)?\z/, 'fullscreen gesture is owned by the window manager' ],
	],
	'public/js/manager/windows/01_storage.js' => [
		[ qr/\A\.budget_current_information\z/, 'budget window restore anchor' ],
		[ qr/\A(?:musicData|editor_article)\z/, 'window-storage payload keys for music and editor' ],
		[ qr/\A(?:embeddedDevicesOpener|storeOpener|warehouseInitializer|marketOpener|measuresOpener|budgetInit|budgetLight|budgetLightRestore|studioInit|foldersOpener|weatherMaker|healthMaker|powerOpener|soundOpener|stageOpener|travelViewer|musicInit|editorInit|ideTabPopulator)\z/, 'window restore dispatches to each app opener (pre-existing)' ],
	],
	'public/js/manager/windows/02_fit.js' => [
		[ qr/\Aassistant_view\z/, 'fit and measure the associate tile' ],
		[ qr/\A\.studio_window_grip\z/, 'studio window drag handle (pre-existing)' ],
	],
	'public/js/manager/windows/03_stack.js' => [
		[ qr/\AtravelMap\z/, 'window teardown destroys the travel map (guarded)' ],
		[ qr/\A\.transaction_autocomplete\z/, 'transaction autocomplete lives in the window' ],
	],
	'public/js/manager/windows/06_emerge.js' => [
		[ qr/\Aphone_plan\z/, 'phone emerge cascade geometry local' ],
		[ qr/\A\.budget_current_information\z/, 'emerge anchor on a budget window' ],
	],
	'public/js/manager/taskbar.js' => [
		[ qr/\Aclock_html\z/, 'clock widget caches its own markup' ],
	],
	'public/js/manager/taskbar_edit.js' => [
		[ qr/\Aclock_at\z/, 'clock widget position in the start-menu order' ],
		[ qr/\Aassistant\z/, '#assistant is the start-menu button id' ],
	],
	'public/js/manager/taskbar_power.js' => [
		[ qr/\Apower_status\z/, 'power widget status URL' ],
	],
	'public/js/manager/taskbar_sound.js' => [
		[ qr/\Asound_[A-Za-z0-9_]+\z/, 'sound widget labels, levels and selectors' ],
		[ qr/\A#sound_section_remote\z/, 'sound widget section id' ],
		[ qr/\Amusic(?:TransportLocal|TransportStateLocal|_mounted)\z/, 'sound widget mounts the music remote (guarded)' ],
	],
	'public/js/universal/03_unlock_requests_media_locks.js' => [
		[ qr/\A(?:galleryFetch|galleryUnlockRemember|foldersOpener|healthFetch)\z/, 'unlock refresh calls the media app own reload (guarded)' ],
		[ qr/\A#(?:gallery|gallery_grid|gallery_albums|folders|music|music_padlock|health)\z/, 'unlock marks the media app page' ],
	],
	'public/js/manager/websocket.js' => [
		[ qr/\A#network_panel_controller\z/, 'network panel visibility check' ],
		[ qr/\Amusic(?:AppointmentWriter|_data)\z/, 'music state passes through the sync payload' ],
	],
	'public/js/manager/websocket/00_console_router.js' => [
		[ qr/\Aassistant_content\z/, 'console router addresses the associate content pane' ],
		[ qr/\A(?:music[A-Z][A-Za-z0-9_]*|studioRemote[A-Za-z0-9_]*|market[A-Z][A-Za-z0-9_]*|notesReload|notesCategoriesReload|travelViewer|foldersOpener)\z/, 'remote console dispatches to guarded feature handlers' ],
		[ qr/\A#(?:notes_edit_view|gallery|music|music_padlock|security_private_padlock|folders)\z/, 'console router addresses feature DOM' ],
		[ qr/\A#?embedded_ota_uploader_[a-z_]+\z/, 'console command table names the embedded OTA uploader ids' ],
		[ qr/\A\.(?:sound|measures_pv)\z/, 'console router addresses feature DOM' ],
	],
	'public/js/manager/websocket/01_message_handler.js' => [
		[ qr/\A(?:coding_run|coding_conversation|musicVolumeSet|musicVolumeSetLocal|musicVolumeApply|budgetLight)\z/, 'message handler passes feature state through (guarded)' ],
		[ qr/\A#(?:network_app|music_volume)\z/, 'feature panel and volume inputs' ],
		[ qr/\A\.budget_(?:current_information|light)\z/, 'budget colour sync anchor' ],
	],
	'public/js/manager/websocket/02_heartbeat_and_reload.js' => [
		[ qr/\A(?:musicData|music_data)\z/, 'heartbeat carries the music state' ],
		[ qr/\A#music_volume\z/, 'heartbeat restores the music volume input' ],
	],
	'public/js/manager/desk.js' => [
		[ qr/\A(?:#folders|\.folders_(?:file|context)|folders(?:Draggable|SelectionSync|ShowHidden|_[a-z_]+))\z/, 'the desk renders the folders surface (pre-existing)' ],
	],
	'public/js/manager/dialog.js' => [
		[ qr/\A\.?office_notice_[a-z_]+\z/, 'shared dialog renders the office file notice (pre-existing)' ],
		[ qr/\A\.folders_dialog_header\z/, 'shared dialog header used by folders (pre-existing)' ],
	],
	'public/js/manager/stored.js' => [
		[ qr/\A\.notes\z/, 'notes textarea class restored into a window' ],
	],
	'public/js/manager/keyboard.js' => [
		[ qr/\A\.folders_dialog_title\z/, 'keyboard help names the shared folders dialog title' ],
	],
	'public/js/manager/printer_common.js' => [
		[ qr/\Aclock_(?:in_bar|stamp|stationary)\z/, 'not the Clock app: print-time variables and clock-anchor calls' ],
	],
);

my $APP_RE = join '|', @APP_NAMESPACES;

# The reference shapes. A thejawn/assistant identifier is unconditional (the
# feature names are too specific to be prose); an app namespace must be a DOM
# selector, a snake identifier or a camelCase identifier, never a bare word or
# a quoted app name. A dot after a word character (db.transaction) is a member
# call, not a selector.
my $REFERENCE_RE = qr{
	\b(?:thejawn|assistant)[A-Za-z0-9_]*
	| (?<![\w\$])[.#](?:$APP_RE)(?:[_-][A-Za-z0-9_-]*)?\b
	| \b(?:$APP_RE)(?:_[A-Za-z0-9_]+|[A-Z][A-Za-z0-9_]*)
}x;

# Remove // and /* */ comments but keep newlines, so a reported line number is
# the source line. Deliberately not a full lexer: a string containing /* would
# confuse it, and `://` in a URL is preserved so an endpoint keeps its path.
sub shell_purity_strip {
	my ($src) = @_;
	my ($out, $state, $i, $n) = ('', 'code', 0, length $src);
	while ($i < $n) {
		my $c  = substr($src, $i, 1);
		my $c2 = substr($src, $i, 2);
		if ($state eq 'code') {
			if ($c2 eq '/*') { $state = 'block'; $i += 2; next; }
			if ($c2 eq '//' && !($i && substr($src, $i - 1, 1) eq ':')) {
				$state = 'line'; $i += 2; next;
			}
			$out .= $c; $i++;
		}
		elsif ($state eq 'line') {
			if ($c eq "\n") { $out .= "\n"; $state = 'code'; }
			$i++;
		}
		else {
			if ($c2 eq '*/') { $state = 'code'; $i += 2; next; }
			$out .= "\n" if $c eq "\n";
			$i++;
		}
	}
	return $out;
}

sub shell_purity_reason {
	my ($file, $symbol) = @_;
	# The companion is a feature, not shell: no allowlist row may rescue it.
	return undef if $symbol =~ /\Athejawn/i;
	for my $row ( @{ $ALLOWED{$file} || [] } ) {
		return $row->[1] if $symbol =~ $row->[0];
	}
	return undef;
}

# Return every unallowed reference as { file, line, text, symbol }.
sub shell_purity_scan {
	my ($src, $file) = @_;
	my $clean = shell_purity_strip($src);
	my @bad;
	my $line_no = 0;
	for my $line ( split /\n/, $clean, -1 ) {
		$line_no++;
		while ($line =~ /$REFERENCE_RE/g) {
			my $symbol = $&;
			next if defined shell_purity_reason($file, $symbol);
			push @bad, {
				file   => $file,
				line   => $line_no,
				text   => $line,
				symbol => $symbol,
			};
		}
	}
	return @bad;
}

# --- the files the gate covers ---------------------------------------------
my @files = @SHELL_FILES;
for my $glob (@SHELL_GLOBS) {
	push @files, map { s{\A\Q$root/\E}{}r } sort glob("$root/$glob");
}
my %seen;
@files = grep { !$seen{$_}++ } @files;

my @missing = grep { !-e "$root/$_" } @files;
is(scalar @missing, 0, 'every shell file the gate names exists')
	or diag "missing: $_" for @missing;
@files = grep { -e "$root/$_" } @files;

# --- the live tree ----------------------------------------------------------
my @violations;
for my $file (@files) {
	my $src = read_file("$root/$file");
	push @violations, shell_purity_scan($src, $file);
}

ok(
	!@violations,
	'the shell names no app symbol outside %ALLOWED'
) or diag join "\n", map {
	sprintf "%s:%d: %s\n  -> move it to the feature or add it to %%ALLOWED with a reason (matched %s)",
		$_->{file}, $_->{line}, $_->{text}, $_->{symbol};
} @violations;

# --- the allowlist itself ---------------------------------------------------
my @companion_allowed;
for my $file (sort keys %ALLOWED) {
	for my $row ( @{ $ALLOWED{$file} } ) {
		push @companion_allowed, $file if 'thejawnCompanionAvoid' =~ $row->[0];
	}
}
is(scalar @companion_allowed, 0, 'no thejawn symbol is allowlisted: the companion is a feature')
	or diag "allowed in: $_" for @companion_allowed;

# --- the gate proves itself -------------------------------------------------
{
	my $base = read_file("$root/public/js/manager/texture.js");
	my $injected = $base . "\nthejawnCompanionAvoid();\n";
	my @bad = shell_purity_scan($injected, 'public/js/manager/texture.js');
	ok(@bad, 'a new thejawn call in a shell file fails the gate');
	my @lines = split /\n/, $injected, -1;
	my ($want) = grep { $lines[$_] =~ /thejawnCompanionAvoid/ } 0 .. $#lines;
	is($bad[0]{line}, $want + 1, 'the failure line points at the new call');
	like($bad[0]{text}, qr/thejawnCompanionAvoid/, 'the failure names the offending line');
	like($bad[0]{symbol}, qr/\AthejawnCompanionAvoid\z/, 'the failure names the offending symbol');
}
{
	my $base = read_file("$root/public/js/manager/texture.js");
	my @bad = shell_purity_scan($base . "\n\$('.office_view').hide();\n", 'public/js/manager/texture.js');
	ok(@bad, 'an unallowlisted office selector in a shell file fails the gate');
	is($bad[0]{symbol}, '.office_view', 'the failure names the selector');
}
{
	my @bad = shell_purity_scan(
		"// thejawnCompanionAvoid();\n/* .office_view and musicToggle */\nvar ok = 1;\n",
		'public/js/manager/manager.js',
	);
	is(scalar @bad, 0, 'comments and block comments never trip the gate');
}
{
	my @bad = shell_purity_scan(
		"\$('.assistant_view'); jawnosLoadApp('assistant'); assistantGrowInput(el);\n",
		'public/js/manager/manager.js',
	);
	is(scalar @bad, 0, 'an allowlisted shell responsibility still passes');
}

done_testing();
