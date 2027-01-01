#!/usr/bin/env perl
# The help registry: plain-language descriptions of every app, feature, device
# and cross-cutting function, keyed by a topic id. The registry's prose lives in
# parts under perl/help/ (topics_*.pl) and the runtime subs live in sibling
# parts under perl/help/ (code_*.pl), all loaded below into package help.
#
# A topic is
#
#   title    - what the reader sees as the heading
#   category - 'apps' | 'features' | 'functions' | 'devices'
#   summary  - one line, used in the index and in hover enrichments
#   body     - an arrayref of paragraphs (plain text; the template escapes it)
#   steps    - an optional arrayref of how-to steps, shown as an ordered list
#   related  - an arrayref of other topic ids worth reading next
#   app      - optional: the app name whose window this topic explains, so the
#              template can offer an "Open" button
#   prompt   - optional: extra steering handed to the Help agent for this topic,
#              on top of the entry itself
#
# Help has three tiers, and only tier 1 is written by hand:
#
#   tier 1  this registry - prose for a person navigating the program. Translated
#           on demand; audited by t/11-help.t and scripts/help_audit.pl.
#   tier 2  generated - `perl scripts/agent_help.pl <app>` derives the technical
#           brief from the tree: sources, routes, tables, settings, the tests
#           that claim them, and the source files' own notes. Never hand-write a
#           tier-2 fact and never translate it: anything derivable from code is
#           derived, or it becomes a lie with a date on it. The rationale (why a
#           thing is this way) stays in the comments and docs/AGENTS-notes.md.
#   tier 3  the operator contract - capability_contract() derives each app
#           action from @gb::app_actions (the table the executor already
#           accepts) and capability_lines() renders it for the scoped prompt.
#           Only the cross-cutting policy (page, remote control, web measure)
#           is written here. Never hand-write a tier-3 derived fact: declare a
#           new action once and it appears in the contract, the brief and the
#           index. t/587 pins the derivation.
#
# The registry is deliberately data, not code: adding a topic is adding a key.
# Topics are matched case-insensitively and tolerate spaces or hyphens where the
# key has underscores, so help("Start Menu"), help("start-menu") and
# help("start_menu") all resolve.

package help;

use strict;
no warnings;
use Mojo::Util qw(xml_escape);
use Mojo::JSON ();
use Time::Local ();
our $DELAYED_SPAN;
our $MACRO_PROMPT_MAX;
our %CONTRACT_FALLBACK_STATIC;
our %DELAYED_NOT_APPOINTMENT;
our %GUIDE_SPLIT_VERB;
our %MEDIA_FILLER;
our %START_NOT_APPOINTMENT;
our %STOP_NOT_APPOINTMENT;
our %VOICE_LEGACY_EXTRA_STATIC;
our @CONTRACT_FALLBACK_ORDER;
our @QUICK_REPLY;
our @VOICE_LEGACY_EXTRA;

# The date every topic is considered vetted as of, unless it carries its own
# `verified`. The auditor compares this against the git history of the app's
# files: anything that changed since is reported as possibly stale.
our $verified_default = '2026-10-12';

# The planner's confidence floor; declared here so money_spend_plan (above the
# data planner's own section) can share the one value.
our $DATA_PLAN_CONFIDENCE_MIN;

# ---- topics: the registry itself lives in parts under perl/help/ ------------
# One assignment per topic, required in reading order. %topic is an ordinary
# hash, so the order here changes nothing but how the source reads: catalogue()
# and search() sort their own keys. Adding a topic means adding an entry to the
# part its category belongs to (apps, features, functions, devices).
our %topic = ();

our $help_parts_dir = __FILE__;
$help_parts_dir =~ s{[/\\][^/\\]+$}{} or $help_parts_dir = '.';

# help.pl calls language:: for the label accessors below; the app loads it from
# subroutines.pl, but the auditor and a few tests require help.pl on its own.
require "./perl/language.pl";

require "$help_parts_dir/help/topics_apps.pl";
require "$help_parts_dir/help/topics_web.pl";
require "$help_parts_dir/help/topics_people.pl";
require "$help_parts_dir/help/topics_business.pl";
require "$help_parts_dir/help/topics_mail.pl";
require "$help_parts_dir/help/topics_configure.pl";
require "$help_parts_dir/help/topics_features.pl";
require "$help_parts_dir/help/topics_functions.pl";
require "$help_parts_dir/help/topics_devices.pl";

# ---- live docs: values a page reads when it is drawn ------------------------
# A live doc is still ordinary help text, but it may carry a placeholder written
# {{live:name}}. Only a name in this table is filled; every value is a
# no-argument sub returning a plain string. There is deliberately no eval and no
# string interpolation here, so a token can never run code or reach anything a
# person did not add to this file by hand. A name that is not listed is left on
# the page exactly as written, so a misspelling is visible and harmless.
our $live_ollama_memo;
our %live_token = (
	version => sub {
		my $v = subs::provides('jawn_version') ? eval { &subs::jawn_version() } : undef;
		# A bare `require help.pl` (the auditor, a one-liner) has no subroutines.pl
		# loaded, so fall back to the same file the app reads.
		if (!defined $v || $v !~ /\S/) {
			$v = eval {
				my $fh;
				open $fh, '<', './VERSION' or die;
				local $/;
				<$fh>;
			};
			$v = '' unless defined $v;
			$v =~ s/\s+$//;
		}
		return (defined $v && $v =~ /\S/) ? $v : 'unknown';
	},
	machine => sub {
		my $v = eval { &subs::machine_name() };
		$v = eval { &subs::device_setter() } if !defined $v || $v !~ /\S/;
		return (defined $v && $v =~ /\S/) ? $v : 'unknown';
	},
	now => sub {
		my $ms = eval { &subs::rightNow() };
		return 'unknown' unless defined $ms && $ms =~ /^\d+$/;
		my @t = localtime(int($ms / 1000));
		return sprintf('%04d-%02d-%02d %02d:%02d:%02d',
			$t[5] + 1900, $t[4] + 1, $t[3], $t[2], $t[1], $t[0]);
	},
	ollama => sub {
		# A connect probe, not a shelled command and not a model fetch: the local
		# API is asked once a minute at most, because one help page may be drawn
		# many times in a row.
		my $now = time;
		return $live_ollama_memo->{'value'}
			if $live_ollama_memo && $live_ollama_memo->{'at'} > $now - 60;
		my $up = 0;
		eval {
			require IO::Socket::INET;
			my $sock = IO::Socket::INET->new(
				PeerHost => '127.0.0.1', PeerPort => 11434,
				Proto => 'tcp', Timeout => 0.3
			);
			if ($sock) { $up = 1; close $sock; }
		};
		my $value = $up ? 'running' : 'not running';
		$live_ollama_memo = { at => $now, value => $value };
		return $value;
	},
	models => sub {
		my @roles = qw/help_assistant eval_assistant visual_assistant
			text_to_image_assistant text_to_audio_assistant
			text_to_video_assistant coding_assistant transcription_assistant
			image_edit_assistant/;
		my $n = eval {
			my $s = &subs::settings_grabber({ app => 'mail', settings => [ @roles ] }) || {};
			scalar grep { defined $s->{$_} && $s->{$_} =~ /\S/ } @roles;
		};
		return defined $n ? "$n" : 'unknown';
	},
	languages => sub {
		my $n = eval {
			my $l = &language::translation_languages();
			ref $l eq 'ARRAY' ? scalar @{$l} : undef;
		};
		return defined $n ? "$n" : 'unknown';
	},
	topics => sub { return scalar keys %topic },
	crew => sub {
		my $n = eval {
			eval { require './perl/crew.pl' } unless defined &crew::abilities;
			return 'unavailable' unless defined &crew::abilities;
			my $a = &crew::abilities();
			return ref $a eq 'ARRAY' ? scalar @{$a}
				: ref $a eq 'HASH' ? scalar keys %{$a}
				: 'unavailable';
		};
		return (defined $n && length $n) ? $n : 'unavailable';
	},
);

# ---- live docs: runnable examples ------------------------------------------
# A topic may carry `examples`, each in one of two fixed shapes:
#
#   { open => 'app', app => 'music' }   opens that app's window
#   { configure => 'plat' }             opens Configure on that tab
#
# The tab names below are the tab ids the Configure window itself uses, so an
# example travels the same path as a press on that tab. Nothing else is
# accepted: no URL, no shell, no path.
our %example_configure_tab = (
	me    => [ 'me_settings', 'Me' ],
	enc   => [ 'restore_list', 'Enc' ],
	system => [ 'system_setting_lister', 'Sys' ],
	misc  => [ 'misc_setting', 'Misc' ],
	plat  => [ 'plat_setting', 'Plat' ],
	app   => [ 'appointment_list_grabber', 'App' ],
	dev   => [ 'device_lister', 'Dev' ],
	tun   => [ 'tunnel_lister', 'Tun' ],
	pseud => [ 'pseudonym_setting_lister', 'Pseud' ],
	store => [ 'store_setting_lister', 'Store' ],
);

# Keyboard shortcuts, keyed by the topic they belong to. Each row is
# [ keys, action ]. They live beside the prose but in one list, so an app\'s own
# Help page and the aggregated cheat sheet are always the same words. The
# desktop keys are the 'keyboard_shortcuts' entry; every other key is an app's
# own. Keep the actions in the imperative, and name keys as they are printed on
# the keyboard (Super, Ctrl, Alt, Shift).
our %shortcuts = (
	'keyboard_shortcuts' => [
		[ 'Super+Left', 'Fit the front window to the left half of the screen' ],
		[ 'Super+Right', 'Fit the front window to the right half' ],
		[ 'Super+Up', 'Maximise the front window, or restore it if it is already maximised' ],
		[ 'Super+Down', 'Minimise the front window' ],
		[ 'Super+Q', 'Close the front window' ],
		[ 'Super+Ctrl+Left / Right / Up / Down', 'Nudge the front window a little in that direction' ],
		[ 'Super+Shift', 'Open the app switcher, which shows a picture of each open window; keep Super held, press Left or Right to choose, then release Super' ],
		[ 'Ctrl+Alt', 'Open or close the start menu' ],
		[ 'Ctrl+Shift++ / Ctrl+Shift+-', 'Zoom the contents of the front window in or out (the window itself stays the same size), remembered per app' ],
		[ 'Ctrl+Shift+0', 'Reset the front window\'s zoom to 100%' ],
		[ 'F1', 'Open Help for the window in focus, or for the control under the pointer' ],
		[ 'Alt+Shift+L', 'Show or hide labels on the front window, naming each control and what it does' ],
		[ 'Enter', 'Press the highlighted button in a dialog box' ],
		[ 'Escape', 'Cancel the dialog box, or leave the mode you are in' ]
	],
	'folders' => [
		[ 'Ctrl+A', 'Select every item in the listing' ],
		[ 'Ctrl+C', 'Copy the selection' ],
		[ 'Ctrl+X', 'Cut the selection' ],
		[ 'Ctrl+V', 'Paste into the folder on screen' ],
		[ 'Ctrl+L', 'Type a path instead of browsing to it' ],
		[ 'Alt+Left', 'Go back to the folder visited before this one' ],
		[ 'Alt+Right', 'Go forward again' ],
		[ 'Enter', 'Open the selected item' ],
		[ 'F2', 'Rename the one selected item' ],
		[ 'Delete', 'Move the selection to the Recycle Bin' ],
		[ 'Shift+Delete', 'Shred the selection for good' ],
		[ 'Arrow keys', 'Walk the listing' ],
		[ 'Shift+Arrow', 'Extend the selection from the last click' ],
		[ 'Home / End', 'Jump to the first or last item' ],
		[ 'A letter or name', 'Jump to the first item whose name starts with what you type' ],
		[ 'Escape', 'Clear the selection, or stop editing the path' ]
	],
	'gallery' => [
		[ 'Left / Right', 'Show the previous or next picture in the viewer' ],
		[ 'Escape', 'Close the viewer' ]
	],
	'marker' => [
		[ 'Ctrl+S', 'Save the drawing into the portfolio, asking for the app name when none is attached' ],
		[ 'Ctrl+Z', 'Undo the last stroke' ],
		[ 'Ctrl+Shift+Z', 'Redo' ],
		[ 'Ctrl+Y', 'Redo' ],
		[ '+ or =', 'Zoom in' ],
		[ '- or _', 'Zoom out' ],
		[ '0', 'Fit the whole board in the window' ]
	],
	'design' => [
		[ 'Ctrl/Cmd+S', 'Save the design in the shared project' ],
		[ 'Ctrl/Cmd+Shift+S', 'Save the design as a project, asking for its name when it has none' ],
		[ 'Ctrl/Cmd+O', 'Open the saved design projects list' ],
		[ 'Ctrl/Cmd+N', 'Start a new design' ],
		[ 'Alt+1..4', 'Switch between the 2D sketch, 3D view, Sheet and Graph' ],
		[ 'ArrowLeft / ArrowRight', 'Move between the view tabs' ],
		[ 'Enter', 'Send the question in the AI chat prompt' ],
		[ 'Shift+Enter', 'Start a new line in the AI chat prompt' ],
		[ 'Escape', 'Close the Open project dialog' ]
	],
	'music' => [
		[ 'Space', 'Play or pause' ],
		[ 'Left', 'Previous track' ],
		[ 'Right', 'Next track' ],
		[ 'Up', 'Next chapter' ],
		[ 'Down', 'Previous chapter' ],
		[ 'F', 'Full screen the player' ],
		[ 'Arrows on an EQ band', 'Raise or lower that band; Home returns it to flat' ]
	],
	'synth' => [
		[ "A W S E D F T G Y H U J K O L P ; '", 'Play the chromatic scale from the current octave, with Keys on' ],
		[ 'Z', 'Down an octave' ],
		[ 'X', 'Up an octave' ]
	],
	'studio' => [
		[ 'Ctrl+S', 'Save the song, asking for its name first when it has none' ],
		[ 'Delete / Backspace', 'Remove the selected take' ],
		[ 'S', 'Split the selected take at the playhead' ]
	],
	'terminal' => [
		[ 'Ctrl+C', 'Interrupt the running command' ],
		[ 'Ctrl+D', 'End input' ],
		[ 'Ctrl+Z', 'Suspend the foreground job' ],
		[ 'Ctrl+L', 'Clear the screen' ],
		[ 'Tab / Shift+Tab', 'Complete forward or backward' ],
		[ 'Ctrl + a letter', 'Send that letter\'s usual control code to the shell' ],
		[ 'Up / Down in the Commands box', 'Recall an earlier or later command' ],
		[ 'Function and navigation keys', 'Sent to the running program as a terminal expects' ]
	],
	'ide' => [
		[ 'Ctrl+S', 'Save the open file, asking for a name when no file is open' ],
		[ 'Tab', 'Insert two spaces in the code editor' ]
	],
	'editor' => [
		[ 'Ctrl+S', 'Save the article' ]
	],
	'notes' => [
		[ 'Ctrl+S', 'Save the note being written, or the one open in its own editor' ],
		[ 'Enter', 'Save the note on a desk; Shift+Enter makes a new line (on a phone Enter makes the new line)' ]
	],
	'phone' => [
		[ 'Ctrl+S', 'Save the IVR flows, or the ringtone when its pane is open' ]
	],
	'chat' => [
		[ 'Enter', 'Send the message in the composer' ]
	],
	'market' => [
		[ 'Enter', 'Add the typed item, or find the typed barcode' ]
	],
	'help_app' => [
		[ 'Enter', 'Ask the Guide the question in the composer' ]
	],
	'search' => [
		[ 'Up / Down', 'Move through the results' ],
		[ 'Enter', 'Open the chosen result' ],
		[ 'Escape', 'Close the result list' ]
	]
);

# The cheat sheet's order: the desktop keys first, then the apps as a person
# would look for them. Any topic with rows but not named here follows in key
# order, so adding a new app cannot silently drop it from the sheet.
our @shortcut_order = qw(
	keyboard_shortcuts folders gallery marker design music synth studio terminal ide
	editor notes phone chat market help_app search
);

# Resolve a loose topic name to a canonical key. Case is folded and spaces or
# hyphens become underscores, so callers can be forgiving about what they pass.
sub key {
	my ($id) = @_;
	return '' unless defined $id && length $id;
	$id = lc $id;
	$id =~ s/[\s\-]+/_/g;
	$id =~ s/^_+|_+$//g;
	return $id;
}

sub get {
	my ($id) = @_;
	return $topic{ help::key($id) };
}

# ---- first run ------------------------------------------------------------
# The welcome tour is shown once per install. The flag is a settings row whose
# absence means first run; it lives in __president, one of the protected
# (machine-local) apps, so it belongs to this database rather than to a
# browser's localStorage. Reading it without a device matches any row, which is
# what keeps it per install when a person uses more than one browser.
sub welcome_seen {
	my $row = eval {
		&subs::db_query(
			'select value from settings where app = ? and setting = ? order by server_time desc limit 1',
			'__president', 'welcome_tour'
		)->hashes->[0];
	};
	return (ref $row eq 'HASH' && defined $row->{'value'} && length $row->{'value'}) ? 1 : 0;
}

sub welcome_mark {
	my $value = shift;
	$value = &subs::rightNow() unless defined $value && length $value;
	eval {
		&subs::setting_setter({
			app => '__president', setting => 'welcome_tour', value => $value,
			device => &subs::device_setter()
		});
	};
	return 1;
}

# One live value, or 'unavailable' when it cannot be read. Kept private so the
# only public way into the registry is render_live below.
sub _live_value {
	my ($name) = @_;
	my $sub = $live_token{$name};
	return 'unavailable' unless $sub;
	my $value = eval { $sub->() };
	return (defined $value && length $value) ? $value : 'unavailable';
}

# Fill the live placeholders in one piece of help text and return HTML-ready
# text. The whole string is escaped first, exactly as the template used to do;
# a recognised token is then replaced with its value, which is escaped too so a
# machine name or a version can never become markup. An unknown token is left
# verbatim. The template prints the result with <%== %> precisely because the
# escaping has already happened here.
sub render_live {
	my ($text) = @_;
	return '' unless defined $text && length $text;
	my $html = xml_escape($text);
	$html =~ s{\{\{live:([a-z][a-z0-9_]*)\}\}}{
		my $name = $1;
		exists $live_token{$name} ? xml_escape(_live_value($name)) : "{{live:$name}}"
	}ge;
	return $html;
}

# Resolve one runnable example to the values the template and help.js use, or
# undef when it is not one of the two shapes above. The label is the app's own
# topic title (a proper name) or the Configure tab's printed name, so the
# template can put the existing "Open" label in front of it.
sub example {
	my ($spec) = @_;
	return undef unless ref $spec eq 'HASH';
	if (($spec->{'open'} // '') eq 'app') {
		my $app = $spec->{'app'} // '';
		return undef unless $app =~ /^[a-z][a-z0-9_]*$/;
		return { kind => 'app', value => $app, label => ($topic{$app}{'title'} || $app) };
	}
	if (defined $spec->{'configure'}) {
		my $tab = $spec->{'configure'} // '';
		return undef unless $tab =~ /^[a-z][a-z0-9_]*$/;
		my ($id, $label) = @{ $example_configure_tab{$tab} || [ $tab, $tab ] };
		return undef unless $id =~ /^[a-z][a-z0-9_]*$/;
		return { kind => 'configure', value => $id, label => 'Configure: ' . $label };
	}
	return undef;
}

# The whole catalogue as plain records, for the index and for search.
sub catalogue {
	my @out;
	foreach my $id (sort keys %topic) {
		my $t = $topic{$id};
		push @out, {
			id => $id,
			title => $t->{'title'},
			category => $t->{'category'},
			summary => $t->{'summary'},
			app => $t->{'app'}
		};
	}
	return @out;
}

# The keyboard rows belonging to one topic, as [ keys, action ] pairs.
sub shortcuts_for {
	my ($id) = @_;
	$id = help::key($id);
	return @{ $shortcuts{$id} || [] };
}

# Every topic that carries shortcuts, in the sheet's reading order, grouped for
# the cheat sheet. $skip drops one topic (the sheet calls with its own id so the
# desktop keys are not printed twice).
sub shortcut_sheet {
	my ($skip) = @_;
	$skip = help::key($skip) if defined $skip && length $skip;
	my @ids;
	my %seen;
	foreach my $id ( @shortcut_order, sort keys %shortcuts ) {
		next if $seen{$id}++;
		next unless $shortcuts{$id} && @{ $shortcuts{$id} };
		next if defined $skip && $id eq $skip;
		next unless $topic{$id};
		push @ids, $id;
	}
	return map { {
		id => $_,
		title => $topic{$_}{'title'},
		rows => $shortcuts{$_}
	} } @ids;
}

# Simple case-insensitive substring search over the title, summary, body and
# steps.
sub search {
	my ($q) = @_;
	return () unless defined $q && length $q;
	my $needle = lc $q;
	my @out;
	foreach my $id (sort keys %topic) {
		my $t = $topic{$id};
		my $hay = join ' ', ($t->{'title'} // ''), ($t->{'summary'} // ''), @{ $t->{'body'} // [] }, @{ $t->{'steps'} // [] };
		$hay .= ' ' . join ' ', map { @{$_} } @{ $shortcuts{$id} || [] };
		if (lc($hay) =~ /\Q$needle\E/) {
			push @out, { id => $id, title => $t->{'title'}, category => $t->{'category'}, summary => $t->{'summary'}, app => $t->{'app'} };
		}
	}
	return @out;
}

# The material an AI guide should read about a topic: everything the reader can
# see here, plus any steering the topic carries.
sub briefing {
	my ($id) = @_;
	my $t = help::get($id);
	return '' unless $t;
	my @lines;
	push @lines, 'Title: ' . ($t->{'title'} // '');
	push @lines, 'Summary: ' . ($t->{'summary'} // '');
	foreach my $p ( @{ $t->{'body'} // [] } ) { push @lines, $p; }
	if (@{ $t->{'steps'} // [] }) {
		push @lines, 'Steps: ' . join(' | ', @{ $t->{'steps'} });
	}
	if (@{ $shortcuts{$id} || [] }) {
		push @lines, 'Keyboard shortcuts: ' . join('; ', map { $_->[0] . ' = ' . $_->[1] } @{ $shortcuts{$id} });
	}
	push @lines, 'Steering: ' . $t->{'prompt'} if $t->{'prompt'};
	return join "\n", @lines;
}

# ---- code-aware helpers (the auditor and the guide both use these) ---------

# The files that back a topic: any it names explicitly, plus the conventional
# spots for its app. Only paths that exist are returned, so a moved file surfaces
# as a missing one the auditor can complain about when it was listed explicitly.
sub resolve_files {
	my ($id) = @_;
	my $t = help::get($id) or return ();
	my %seen;
	my @out;
	my $add = sub {
		my $p = shift;
		return unless defined $p && length $p;
		return unless -e $p;
		return if $seen{$p}++;
		push @out, $p;
	};
	# A big script is a short index plus a folder of parts; hand the guide the
	# same rules the bundle route uses, so a hint that moved into a part is
	# still an on-screen control the inventory can see.
	my $add_source = sub {
		my $p = shift;
		return unless defined $p && length $p;
		$add->($p);
		return unless $p =~ /\.js$/;
		(my $dir = $p) =~ s{\.js$}{};
		$add->($_) foreach sort grep { -f } glob("$dir/*.js");
	};
	foreach my $p ( @{ $t->{'templates'} || [] } ) { $add_source->($p); }
	my $a = $t->{'app'};
	if ($a) {
		$add_source->($_) foreach (
			"templates/apps/$a.html.ep",
			"templates/$a.html.ep",
			"public/js/manager/$a.js",
			"public/js/$a.js",
		);
	}
	return @out;
}

# The on-screen hints a topic's files declare, taken from their `hint="..."`
# literals. Interpolated hints (the ones with <, >, { or }) are skipped: only a
# fixed label is something the auditor can match a step against. A hint stitched
# together at runtime (`hint="' + x + '"`) has no fixed label, so it is skipped
# too. This stays the smaller list the generated brief and the Guide's inventory
# read; the auditor's `controls` check reads fixed_labels below.
sub hints {
	my @files = @_;
	my %h;
	foreach my $f (@files) {
		next unless -e $f;
		open my $fh, '<', $f or next;
		local $/;
		my $body = <$fh>;
		close $fh;
		next unless defined $body;
		while ($body =~ /hint="([^"<>{}]+)"/g) {
			my $v = $1;
			next if $v =~ /^'|'$/ || $v =~ / \+ /;
			$h{$v} = 1;
		}
	}
	return sort keys %h;
}

# The fixed labels a topic's files put on screen, for the `controls` check: a
# `hint="..."` literal and a fixed label wrapped in the translation helper are
# both stable enough to verify. This is deliberately separate from hints(): the
# generated brief keeps its budget, while a control may be a visible label too.
sub fixed_labels {
	my @files = @_;
	my %h;
	foreach my $f (@files) {
		next unless -e $f;
		open my $fh, '<', $f or next;
		local $/;
		my $body = <$fh>;
		close $fh;
		next unless defined $body;
		while ($body =~ /hint="([^"<>{}]+)"/g) {
			my $v = $1;
			next if $v =~ /^'|'$/ || $v =~ / \+ /;
			$h{$v} = 1;
		}
		# A fixed string in a translation helper is a control too, whether it
		# sits in a hint or is the visible label itself. Both quote styles are
		# in the tree, so both are read; the escaped quote is put back so the
		# registry's spelling is the one a person sees.
		while ($body =~ /&subs::ui\('((?:[^'\\]|\\.)*)'\)/g) {
			(my $v = $1) =~ s/\\'/'/g;
			$h{$v} = 1;
		}
		while ($body =~ /&subs::ui\("((?:[^"\\]|\\.)*)"\)/g) {
			(my $v = $1) =~ s/\\"/"/g;
			$h{$v} = 1;
		}
		# A core page label is a language.pl key, not an English literal. The
		# topic's controls are English, so resolve the key against the English
		# catalog; the check must not depend on the machine's language.
		while ($body =~ /&subs::lang\('((?:[^'\\]|\\.)*)'\)/g) {
			my $key = $1;
			my $label = eval { &language::translate('en', $key) };
			$h{$label} = 1 if defined $label && length $label && $label ne $key;
		}
		while ($body =~ /&subs::lang\("((?:[^"\\]|\\.)*)"\)/g) {
			my $key = $1;
			my $label = eval { &language::translate('en', $key) };
			$h{$label} = 1 if defined $label && length $label && $label ne $key;
		}
		# A JavaScript file has no template helper: its on-screen text is
		# written through jawnosT, or a local helper such as codingT that
		# calls it, so a fixed literal in either is a control too. Only a .js
		# file is read this way - a jawnosT inside a template's hint is that
		# expression stitched into the attribute, not a label the template
		# itself puts on screen.
		if ($f =~ /\.js$/) {
			while ($body =~ /(?:jawnosT|codingT)\('((?:[^'\\]|\\.)*)'\)/g) {
				(my $v = $1) =~ s/\\'/'/g;
				$h{$v} = 1;
			}
			while ($body =~ /(?:jawnosT|codingT)\("((?:[^"\\]|\\.)*)"\)/g) {
				(my $v = $1) =~ s/\\"/"/g;
				$h{$v} = 1;
			}
		}
	}
	return sort keys %h;
}

# A machine-generated inventory of an app, handed to the guide alongside the
# hand-written entry. It is built from the code, so it stays current even when
# the prose lags - and the guide is told to prefer it when the two disagree.
sub inventory {
	my ($id) = @_;
	my $t = help::get($id) or return '';
	my @files = help::resolve_files($id);
	my @h = help::hints(@files);
	my $v = $t->{'verified'} || $verified_default;
	my @lines;
	push @lines, 'CURRENT UI (generated from the code - trust this over the prose if the two disagree):';
	push @lines, '  source files: ' . (@files ? join(', ', @files) : '(none resolved)');
	push @lines, '  on-screen controls (from the code): ' . (@h ? join(', ', @h) : '(none found)');
	# The settings this app's panels write, named in its own templates: the
	# roster the guide can read and set without opening the panel (the
	# setting_read/setting_write capabilities and the Misc intent).
	my %setting_seen;
	my @setting_files = @files;
	if (defined $t->{'app'} && length $t->{'app'}) {
		# A panel app keeps its sections in its own template directory
		# (Configure's live in templates/configure/), outside the topic's
		# resolved page files; its settings are part of its inventory too.
		push @setting_files, grep { -f $_ } glob('templates/' . $t->{'app'} . '/*.html.ep');
	}
	foreach my $file (@setting_files) {
		next unless -e $file;
		open my $fh, '<', $file or next;
		local $/;
		my $body = <$fh>;
		close $fh;
		next unless defined $body;
		$setting_seen{$1} = 1 while $body =~ /setting="([^"]+)"/g;
	}
	my @settings = sort keys %setting_seen;
	if (@settings) {
		push @lines, '  settings (from the code): '
			. join(', ', @settings[0 .. ($#settings > 39 ? 39 : $#settings)])
			. (@settings > 40 ? ' (and ' . (@settings - 40) . ' more)' : '');
	}
	push @lines, '  hand-written entry last vetted: ' . ($v || 'never') . '.';
	return join "\n", @lines;
}

# Check every topic against the tree. Returns a list of [severity, topic, message]
# where severity is one of 'error' (blocking), 'stale' (the code moved on), or
# 'warn'/'info' (advisory).
sub audit {
	my %ids = map { $_ => 1 } keys %topic;
	my @out;
	foreach my $id (sort keys %topic) {
		my $t = $topic{$id};
		foreach my $r ( @{ $t->{'related'} || [] } ) {
			push @out, [ 'error', $id, "related '$r' has no topic" ] unless $ids{ help::key($r) };
		}
		foreach my $p ( @{ $t->{'templates'} || [] } ) {
			push @out, [ 'error', $id, "listed template '$p' is missing" ] unless -e $p;
		}
		my @files = help::resolve_files($id);
		if ($t->{'app'} && !@files) {
			push @out, [ 'warn', $id, "no source files resolved for app '$t->{'app'}' - add a templates list" ];
		}
		if ($t->{'controls'}) {
			my %h = map { $_ => 1 } help::fixed_labels(@files);
			foreach my $c ( @{ $t->{'controls'} } ) {
				push @out, [ 'error', $id, "control '$c' is no longer an on-screen control in the app" ] unless $h{$c};
			}
		}
		my $v = $t->{'verified'} || $verified_default;
		if ($v && @files) {
			# `verified` is a day, not a moment: a commit made on the day a topic
			# was vetted does not make it stale, or a same-commit vetting could
			# never clear its own topic. Compare the commit's day against it.
			open my $fh, '-|', 'git', 'log', '--format=%cs', "--since=$v", '--', @files or next;
			my @days = <$fh>;
			close $fh;
			chomp @days;
			my @commits = grep { $_ gt $v } @days;
			push @out, [ 'stale', $id, "source changed since it was vetted on $v (" . scalar(@commits) . ' commit(s))' ] if @commits;
		}
	}
	# app templates with no topic at all
	foreach my $f ( sort glob('templates/apps/*.html.ep') ) {
		(my $base = $f) =~ s{.*/}{};
		$base =~ s{\.html\.ep$}{};
		my $found = 0;
		foreach my $id (keys %topic) { if (($topic{$id}->{'app'} || '') eq $base) { $found = 1; last; } }
		push @out, [ 'info', '(orphan)', "templates/apps/$base.html.ep has no topic" ] unless $found;
	}
	return @out;
}

# The catalogue and rules the acting guide is given. Kept here with the rest of
# the help content so the vocabulary lives in one place.
# ---- runtime (learned) verbs ----------------------------------------------
# Beyond the built-in tools, a verb can be added at runtime: one row in the
# __president/guide_verbs setting names a closed primitive and the parameters to
# run it with. A row is data, and settings already sync across the mesh, so a
# verb added on one machine is understood by all of them. The primitives are the
# only things a learned verb can do, so a runtime verb can never reach past them.
sub learned_verbs {
	my $raw = eval { &subs::setting_grabber({ app => '__president', setting => 'guide_verbs', device => 'all' }) } || '';
	my $rows = eval { Mojo::JSON::decode_json($raw) } || [];
	$rows = [] unless ref $rows eq 'ARRAY';
	my @out;
	foreach my $v ( @{$rows} ) {
		next unless ref $v eq 'HASH';
		next unless ($v->{'name'} // '') =~ /^[a-z][a-z0-9_]{1,40}$/;
		next unless ($v->{'primitive'} // '') =~ /^(?:say|open_app|set_setting|run_command|toggle|stage|find|play_music)$/;
		push @out, $v;
	}
	return \@out;
}

# A definition is listed only on the surfaces its compiled bundle declares. A
# bundle is one capability or a program over several; every capability it runs
# must carry the surface, or the executor would refuse it there. No compiled
# surfaces at all is listed nowhere: a listing the executor immediately refuses
# is worse than no listing.
sub _guide_surface_matches {
	my ($surfaces, $surface) = @_;
	return 0 unless ref $surfaces eq 'ARRAY' && @$surfaces;
	return 0 unless defined $surface && length $surface;
	return 1 if grep { $_ eq $surface } @$surfaces;
	# The voice shares the Guide's abilities: a definition or gesture declared
	# for the screen is also offered to a voice turn, and only the device's own
	# Voice controls can narrow it. The wrist is not a smaller catalogue.
	return 1 if $surface eq 'voice' && grep { $_ eq 'guide' } @$surfaces;
	return 0;
}

sub definition_visible_on {
	my ($d, $surface) = @_;
	return 0 unless defined $surface && length $surface;
	return 0 unless ref $d eq 'HASH' && ref $d->{'compiled'} eq 'HASH';
	my $compiled = $d->{'compiled'};
	my @caps = (($compiled->{'kind'} // '') eq 'program')
		? grep { ref $_ eq 'HASH' } @{ $compiled->{'capabilities'} || [] }
		: grep { ref $_ eq 'HASH' } ($compiled->{'capability'});
	return 0 unless @caps;
	foreach my $cap (@caps) {
		my $surfaces = ref $cap->{'surfaces'} eq 'ARRAY' ? $cap->{'surfaces'} : [];
		return 0 unless &_guide_surface_matches($surfaces, $surface);
	}
	return 1;
}

# The merged definitions a person approved: a compiled jawncode bundle stored in
# the synced __president/agent_definitions setting. They are not bindings (a
# binding is one closed primitive); the executor runs a definition's body terms
# in order, so it is listed only on a surface that can run one. The compiler
# already requires `guide`; `voice`, `associate` and `peer` are declared by the
# source, and a definition that declares none of the caller's surface is left
# out here rather than offered and then refused at execution.
sub definition_verb_names {
	my ($surface) = @_;
	$surface = 'guide' unless defined $surface && length $surface;
	# The allow-list needs only a name and its surfaces, so the compact Stage 1
	# snapshot answers without decoding a full spec for every definition. The
	# approved rows are read only when the snapshot is absent or empty, and a
	# full row is still checked against its compiled bundle as before.
	my $snap = &_jawncode_index_call('jawncode_index_snapshot');
	my ($rows, $compact);
	if (ref $snap eq 'HASH' && ref $snap->{'rows'} eq 'ARRAY' && @{ $snap->{'rows'} }) {
		$rows = $snap->{'rows'};
		$compact = 1;
	}
	else {
		$rows = eval { &subs::agent_tool_active_definitions() } || [];
		$rows = [] unless ref $rows eq 'ARRAY';
		$compact = 0;
	}
	return [ grep {
		ref $_ eq 'HASH' && ($_->{'name'} // '') =~ /^[a-z][a-z0-9_]{1,40}$/
			&& ($compact ? &_definition_row_visible_on($_, $surface)
				: &definition_visible_on($_, $surface))
	} @{$rows} ];
}

# A program's steps may be wrapped (fallback/optional/retry). The prompt cares
# about the capability calls inside them, so flatten the tree to those leaves;
# each leaf still carries its capability and args.
sub _definition_program_call_steps {
	my ($steps) = @_;
	my @out;
	foreach my $st (@{ ref $steps eq 'ARRAY' ? $steps : [] }) {
		next unless ref $st eq 'HASH';
		my $kind = $st->{'kind'} // '';
		if ($kind eq 'fallback') {
			push @out, &_definition_program_call_steps($st->{'steps'});
			next;
		}
		if ($kind eq 'optional' || $kind eq 'retry') {
			push @out, &_definition_program_call_steps([ $st->{'step'} ]);
			next;
		}
		push @out, $st;
	}
	return @out;
}

# A definition's prompt facts: the arguments the model may pass (its declared
# slots) and one line of words/desc. A capability's slots are the call's own
# arguments. A program binds its required slots at compile time, so only a slot
# a step left unbound is offered to the model.
sub definition_prompt_facts {
	my ($d, $surface) = @_;
	return ([], '') unless ref $d eq 'HASH';
	return ([], '') if defined $surface && length $surface
		&& !&definition_visible_on($d, $surface);
	my $compiled = $d->{'compiled'};
	return ([], '') unless ref $compiled eq 'HASH';
	# The approved row is the author's own one-line words/desc; prefer it over
	# the compiled record's step summary. A setting entry written before those
	# fields existed is enriched by agent_tool_active_definitions.
	my $row_desc = ref $d->{'desc'} eq 'ARRAY'
		? join(' ', grep { defined $_ && !ref $_ } @{ $d->{'desc'} })
		: (defined $d->{'desc'} && !ref $d->{'desc'} ? $d->{'desc'} : '');
	my $row_words = ref $d->{'words'} eq 'ARRAY'
		? join(' ', grep { defined $_ && !ref $_ } @{ $d->{'words'} })
		: (defined $d->{'words'} && !ref $d->{'words'} ? $d->{'words'} : '');
	my (@args, $desc);
	if (($compiled->{'kind'} // '') eq 'program') {
		my %caps = map { ($_->{'name'} // '') => $_ }
			grep { ref $_ eq 'HASH' } @{ $compiled->{'capabilities'} || [] };
		my %unbound;
		my @bits;
		foreach my $st (&_definition_program_call_steps($compiled->{'program'}{'steps'})) {
			next unless ref $st eq 'HASH';
			my $cap = $caps{ $st->{'capability'} // '' };
			next unless $cap;
			my $bound = ref $st->{'args'} eq 'HASH' ? $st->{'args'} : {};
			my $slots = ref $cap->{'slots'} eq 'HASH' ? $cap->{'slots'} : {};
			foreach my $k (keys %$slots) {
				$unbound{$k} = 1 unless exists $bound->{$k};
			}
			push @bits, $cap->{'desc'} || $cap->{'name'} || '';
		}
		@args = sort keys %unbound;
		my $step_desc = 'run ' . join(', then ', grep { length } @bits);
		$desc = length $row_desc ? $row_desc
			: length $row_words ? $row_words
			: $step_desc;
	}
	else {
		my $cap = $compiled->{'capability'};
		if (ref $cap eq 'HASH') {
			@args = sort keys %{ ref $cap->{'slots'} eq 'HASH' ? $cap->{'slots'} : {} };
			my $cap_desc = $cap->{'desc'} // '';
			my $cap_words = join(' ', @{ ref $cap->{'words'} eq 'ARRAY' ? $cap->{'words'} : [] });
			$desc = length $row_desc ? $row_desc
				: length $cap_desc ? $cap_desc
				: length $row_words ? $row_words
				: $cap_words;
		}
	}
	$desc = '' unless defined $desc && !ref $desc;
	$desc =~ s/\s+/ /g;
	$desc =~ s/^\s+|\s+$//g;
	$desc = 'an ability built for you, ready to run' unless length $desc;
	return (\@args, $desc);
}

# The slot schema a definition's compiled record carries, in prompt order. A
# program's schema is the union of the slots its steps leave unbound, which is
# exactly the argument list definition_prompt_facts already offers.
sub definition_slot_specs {
	my ($d, $surface) = @_;
	return [] unless ref $d eq 'HASH';
	my $compiled = $d->{'compiled'};
	return [] unless ref $compiled eq 'HASH';
	my %slots;
	if (($compiled->{'kind'} // '') eq 'program') {
		my %caps = map { ($_->{'name'} // '') => $_ }
			grep { ref $_ eq 'HASH' } @{ $compiled->{'capabilities'} || [] };
		foreach my $st (&_definition_program_call_steps($compiled->{'program'}{'steps'})) {
			next unless ref $st eq 'HASH';
			my $cap = $caps{ $st->{'capability'} // '' };
			next unless $cap;
			my $bound = ref $st->{'args'} eq 'HASH' ? $st->{'args'} : {};
			my $s = ref $cap->{'slots'} eq 'HASH' ? $cap->{'slots'} : {};
			foreach my $k (keys %$s) {
				$slots{$k} = $s->{$k} unless exists $bound->{$k};
			}
		}
	}
	else {
		my $cap = $compiled->{'capability'};
		my $s = ref $cap eq 'HASH' && ref $cap->{'slots'} eq 'HASH' ? $cap->{'slots'} : {};
		%slots = %$s;
	}
	return [ map {
		{ name => $_, %{ ref $slots{$_} eq 'HASH' ? $slots{$_} : {} } }
	} sort keys %slots ];
}

# One compact line the model can read: name:type, a closed set, a bound, a
# required marker and a default. It is the same shape the executor enforces.
sub _definition_slot_spec_text {
	my ($specs) = @_;
	return '' unless ref $specs eq 'ARRAY' && @$specs;
	my @bits;
	foreach my $s (@$specs) {
		my $bit = $s->{'name'} . ':' . ($s->{'type'} // 'string');
		if (ref $s->{'values'} eq 'ARRAY' && @{ $s->{'values'} }) {
			$bit .= ' one-of(' . join(',', map { defined $_ ? $_ : '' } @{ $s->{'values'} }) . ')';
		}
		if (defined $s->{'min'} || defined $s->{'max'}) {
			$bit .= ' ' . (defined $s->{'min'} ? $s->{'min'} : '')
				. '..' . (defined $s->{'max'} ? $s->{'max'} : '');
		}
		$bit .= ' required' if $s->{'required'};
		$bit .= ' default=' . $s->{'default'} if defined $s->{'default'};
		push @bits, $bit;
	}
	my $text = join('; ', @bits);
	return substr($text, 0, 300);
}

# The grounded input -> args pairs a definition carries, capped at three lines.
# They are shown beside the action so the model has an example, not only a
# placeholder, and the same pairs are the compiler's regression table.
sub definition_prompt_examples {
	my ($d) = @_;
	return [] unless ref $d eq 'HASH' && ref $d->{'compiled'} eq 'HASH';
	my $compiled = $d->{'compiled'};
	my @caps = ($compiled->{'kind'} // '') eq 'program'
		? grep { ref $_ eq 'HASH' } @{ $compiled->{'capabilities'} || [] }
		: (ref $compiled->{'capability'} eq 'HASH' ? ($compiled->{'capability'}) : ());
	my @out;
	foreach my $cap (@caps) {
		foreach my $ex (@{ ref $cap->{'examples'} eq 'ARRAY' ? $cap->{'examples'} : [] }) {
			next unless ref $ex eq 'HASH' && defined $ex->{'text'} && !ref $ex->{'text'};
			my $args = ref $ex->{'args'} eq 'HASH' ? $ex->{'args'} : {};
			my $json = join('', map {
				',"' . $_ . '":' . Mojo::JSON::encode_json($args->{$_})
			} sort keys %$args);
			push @out, Mojo::JSON::encode_json($ex->{'text'})
				. ' -> {"action":' . Mojo::JSON::encode_json($d->{'name'} // '') . $json . '}';
			last if @out >= 3;
		}
		last if @out >= 3;
	}
	return \@out;
}

# ---- bounded definition retrieval -------------------------------------------
# The prompt is sent on every Guide turn, and a house may have approved
# thousands of definitions. Listing every one turns each turn into a huge
# prompt, so selection is: the rows scoped to the app in front of the person,
# then the top K by the turn's own object words. When the Stage 1 index is
# present it answers both; without it the same compact rows are derived from the
# approved setting. The allow-list (definition_verb_names / live_verb_names) is
# never narrowed - an exact-named definition still runs.
our $DEFINITION_PROMPT_K = 20;
our $DEFINITION_PROMPT_TOP_K = $DEFINITION_PROMPT_K;
our $DEFINITION_RETRIEVAL_NOTICE =
	'Only abilities matching this turn are listed; call capabilities with the object words to find another.';

# The Stage 1 index is optional and lazy. A name is used only when the domain
# module that defines it has already loaded: asking subs::provides and then
# calling it would force AgentTools.pm to load, which would overwrite a caller's
# (or a test's) replacement of agent_tool_active_definitions. An index that is
# not loaded yet is the fallback, never an error, so this file lands before (or
# without) the index and a caller that supplies its own rows keeps them.
sub _jawncode_index_call {
	my ($name, @args) = @_;
	my $loaded = eval { defined &{"subs::$name"} };
	return undef unless $loaded;
	no strict 'refs';
	my $out = eval { &{"subs::$name"}(@args) };
	return undef if $@;
	return $out;
}

# A row field as one line: a string stays, a list joins, anything else is empty.
sub _definition_row_text {
	my ($v) = @_;
	return '' unless defined $v;
	return join(' ', grep { defined $_ && !ref $_ } @$v) if ref $v eq 'ARRAY';
	return '' if ref $v;
	return "$v";
}

sub _definition_row_surfaces {
	my ($row) = @_;
	return () unless ref $row eq 'HASH';
	my $s = $row->{'surfaces'};
	return grep { defined $_ && !ref $_ && length $_ } @$s if ref $s eq 'ARRAY';
	return () unless defined $s && !ref $s && length $s;
	return grep { length } split /\s+/, $s;
}

# Same rule as definition_visible_on: a row is offered only on a surface its
# compiled record declares, and a row with none is offered nowhere.
sub _definition_row_visible_on {
	my ($row, $surface) = @_;
	return 0 unless defined $surface && length $surface && ref $row eq 'HASH';
	my @s = &_definition_row_surfaces($row);
	return 0 unless @s;
	return &_guide_surface_matches(\@s, $surface) ? 1 : 0;
}

sub _definition_row_app_matches {
	my ($row_app, $app) = @_;
	return 0 unless defined $app && !ref $app && length $app;
	return 0 unless defined $row_app && !ref $row_app && length $row_app;
	return lc($row_app) eq lc($app) ? 1 : 0;
}

# A full approved row (name/source/compiled) as the compact shape the index
# returns. A program's surfaces are the intersection across its steps: that is
# exactly the set definition_visible_on accepts. The app and group come from the
# first capability; the body's app term names the app when the record has none.
sub _definition_row_compact {
	my ($d) = @_;
	return undef unless ref $d eq 'HASH' && ref $d->{'compiled'} eq 'HASH';
	my $compiled = $d->{'compiled'};
	my $kind = ($compiled->{'kind'} // '') eq 'program' ? 'program' : 'capability';
	my @caps = $kind eq 'program'
		? grep { ref $_ eq 'HASH' } @{ ref $compiled->{'capabilities'} eq 'ARRAY' ? $compiled->{'capabilities'} : [] }
		: (ref $compiled->{'capability'} eq 'HASH' ? ($compiled->{'capability'}) : ());
	return undef unless @caps;
	my @surfaces = map { $_ } &_definition_row_surfaces($caps[0]);
	foreach my $cap (@caps[1 .. $#caps]) {
		my %here = map { $_ => 1 } &_definition_row_surfaces($cap);
		@surfaces = grep { $here{$_} } @surfaces;
	}
	my $first = $caps[0];
	my $app = (defined $first->{'app'} && !ref $first->{'app'}) ? $first->{'app'} : '';
	if (!length $app) {
		foreach my $p ( @{ ref $first->{'body'} eq 'ARRAY' ? $first->{'body'} : [] } ) {
			next unless ref $p eq 'HASH' && ($p->{'prim'} // '') eq 'app';
			$app = (defined $p->{'app'} && !ref $p->{'app'}) ? $p->{'app'} : '';
			last if length $app;
		}
	}
	my $group = (defined $first->{'group'} && !ref $first->{'group'}) ? $first->{'group'} : '';
	my $words = &_definition_row_text($d->{'words'});
	$words = &_definition_row_text($first->{'words'}) unless length $words;
	my $desc = &_definition_row_text($d->{'desc'});
	$desc = &_definition_row_text($first->{'desc'}) unless length $desc;
	my %slots = map { ($_->{'name'} // '') => { %$_ } }
		grep { ref $_ eq 'HASH' && length($_->{'name'} // '') } @{ &definition_slot_specs($d, '') };
	my $name = $d->{'name'} // $first->{'name'} // '';
	return {
		name        => $name,
		uuid        => '',
		kind        => $kind,
		surfaces    => \@surfaces,
		app         => $app,
		group       => $group,
		words       => $words,
		desc        => $desc,
		slots       => \%slots,
		source_hash => '',
		spec_hash   => $d->{'spec_hash'} // '',
		updated     => 0,
		compiled    => $compiled,
		# Lowercase scoring inputs, built once here so a turn's search does not
		# re-case every row in the house.
		_name_lc    => lc($name),
		_blob       => lc(join(' ', grep { length } $name, $words, $desc, $app, $group)),
	};
}

# The fallback compacts the approved rows once per active-definitions array. The
# array is memoized (t/754 pins the same ref) unless the setting changes, so one
# entry is enough and a turn does not pay the compaction twice. Holding the
# source ref keeps its address from being reused by a later, different list.
our ($DEFINITION_COMPACT_SOURCE, $DEFINITION_COMPACT_KEY, $DEFINITION_COMPACT_ROWS);

# The definitions the prompt may choose from, filtered by surface and (when one
# is named) app. The index's snapshot is used when it exists; otherwise the
# memoized approved definitions are compacted here.
sub _definition_rows_for_prompt {
	my ($surface, $app) = @_;
	$surface = 'guide' unless defined $surface && length $surface;
	$app = '' if ref $app;
	$app = '' unless defined $app;
	my $snap = &_jawncode_index_call('jawncode_index_snapshot');
	my $rows;
	# An index with no rows is indistinguishable from an absent one: the setting
	# it reads may be empty while the caller supplies definitions (a test or a
	# migration). Fall through to the approved rows rather than listing nothing.
	if (ref $snap eq 'HASH' && ref $snap->{'rows'} eq 'ARRAY' && @{ $snap->{'rows'} }) {
		$rows = $snap->{'rows'};
	}
	else {
		my $full = eval { &subs::agent_tool_active_definitions() } || [];
		$full = [] unless ref $full eq 'ARRAY';
		my $key = "$full";
		if (!defined $DEFINITION_COMPACT_KEY || $DEFINITION_COMPACT_KEY ne $key
			|| !ref $DEFINITION_COMPACT_ROWS || @{$DEFINITION_COMPACT_ROWS} != @$full) {
			$DEFINITION_COMPACT_ROWS = [ map { &_definition_row_compact($_) } grep { ref $_ eq 'HASH' } @$full ];
			$DEFINITION_COMPACT_KEY = $key;
			$DEFINITION_COMPACT_SOURCE = $full;
		}
		$rows = $DEFINITION_COMPACT_ROWS;
	}
	my @out;
	foreach my $r ( @{ ref $rows eq 'ARRAY' ? $rows : [] } ) {
		next unless ref $r eq 'HASH';
		next unless ($r->{'name'} // '') =~ /^[a-z][a-z0-9_]{1,40}$/;
		next unless &_definition_row_visible_on($r, $surface);
		next if length $app && !&_definition_row_app_matches($r->{'app'}, $app);
		push @out, $r;
	}
	return \@out;
}

# How many of the person's object words a row carries. The name is worth more
# than a body word, so an exact name ranks first. Shared by the local search
# and the capabilities tool, so both rank alike.
sub _definition_row_score {
	my ($row, $terms) = @_;
	return 0 unless ref $row eq 'HASH' && ref $terms eq 'ARRAY';
	my $name = $row->{'_name_lc'} // lc($row->{'name'} // '');
	my $blob = $row->{'_blob'} // lc(join(' ', grep { length }
		($row->{'name'} // ''),
		&_definition_row_text($row->{'words'}),
		&_definition_row_text($row->{'desc'}),
		&_definition_row_text($row->{'app'}),
		&_definition_row_text($row->{'group'})));
	my $score = 0;
	foreach my $t (@$terms) {
		next unless defined $t && !ref $t && length $t;
		my $w = lc $t;
		if ($name eq $w) { $score += 4; next; }
		$score += 2 if length $name && index($name, $w) >= 0;
		$score += 1 if index($blob, $w) >= 0;
	}
	return $score;
}

# The compact rows retrieval may choose from. Stage 1's snapshot answers when it
# has rows; otherwise this is the memoized approved list compacted once.
sub _retrieval_rows {
	my ($surface, $app) = @_;
	return &_definition_rows_for_prompt($surface, $app);
}

# ---- recent definitions (in-process telemetry) ------------------------------
# A definition that just ran is likely to run again in the same conversation.
# Keep the last few names so a turn whose words do not match one still offers it.
# Bounded to a handful, in-process (one worker, cleared on restart), never
# persisted or synced: it is a ranking hint, never an allow-list.
our $RETRIEVAL_RECENT_MAX = 10;
our @RETRIEVAL_RECENT;

sub retrieval_note_recent {
	my ($name) = @_;
	return 0 unless defined $name && !ref $name && $name =~ /^[a-z][a-z0-9_]{1,40}$/;
	@RETRIEVAL_RECENT = grep { $_ ne $name } @RETRIEVAL_RECENT;
	unshift @RETRIEVAL_RECENT, $name;
	splice @RETRIEVAL_RECENT, $RETRIEVAL_RECENT_MAX if @RETRIEVAL_RECENT > $RETRIEVAL_RECENT_MAX;
	return 1;
}

sub retrieval_recent_names { return [ @RETRIEVAL_RECENT ] }

sub retrieval_recent_clear { @RETRIEVAL_RECENT = (); return 1 }

# The object words a turn is about. capabilities_query_plan drops filler and the
# command verb, so "start the griddle sausages" searches for griddle/sausages.
sub _retrieval_terms {
	my ($text) = @_;
	return [] unless defined $text && !ref $text && length $text;
	my $plan = &capabilities_query_plan($text);
	return [ map { lc $_ } grep { defined $_ && !ref $_ && length $_ }
		@{ $plan->{'terms'} || [] } ];
}

# How many of the turn's words a row carries. The name counts for more than a
# body word, and a row already scoped to the app in front of the person ranks
# high so it is never pushed out by a noisier match from another app.
sub _retrieval_score {
	my ($row, $terms, $app) = @_;
	my $score = &_definition_row_score($row, $terms);
	my $want = defined $app && !ref $app ? lc $app : '';
	my $row_app = lc($row->{'app'} // '');
	$score += 6 if length $want && length $row_app && $row_app eq $want;
	return $score;
}

# True when this row is scoped to the named app.
sub _retrieval_row_in_app {
	my ($row, $app) = @_;
	return 0 unless ref $row eq 'HASH';
	return &_definition_row_app_matches($row->{'app'}, $app);
}

# The top `limit` rows for these object words, best first. The Stage 1 index
# answers when present, but its `app` option is a hard filter, so the search is
# global and the named app is queried separately: app-scoped rows participate
# even when they carry none of the turn's words, and the local score still puts
# an exact app match near the top. The fallback scores the same compact rows.
sub _retrieval_search {
	my ($terms, $surface, $app, $limit) = @_;
	$terms = [] unless ref $terms eq 'ARRAY';
	@$terms = map { lc } grep { defined $_ && !ref $_ && length $_ } @$terms;
	$surface = 'guide' unless defined $surface && length $surface;
	$app = '' if ref $app;
	$app = '' unless defined $app;
	$limit = $DEFINITION_PROMPT_K
		unless defined $limit && !ref $limit && $limit =~ /^\d+$/ && $limit > 0;

	my @candidates;
	my %seen;
	my %recent = map { $_ => 1 } @RETRIEVAL_RECENT;
	my $collect = sub {
		my ($rows) = @_;
		return unless ref $rows eq 'ARRAY';
		foreach my $r (@$rows) {
			next unless ref $r eq 'HASH';
			my $name = $r->{'name'} // '';
			next unless $name =~ /^[a-z][a-z0-9_]{1,40}$/;
			next unless &_definition_row_visible_on($r, $surface);
			next if $seen{$name}++;
			push @candidates, $r;
		}
	};

	my $snap = &_jawncode_index_call('jawncode_index_snapshot');
	my $index_ready = ref $snap eq 'HASH' && ref $snap->{'rows'} eq 'ARRAY'
		&& @{ $snap->{'rows'} };
	# The index search returns only term matches, so a recent name the turn's
	# words do not carry would be absent. The snapshot's by_name map adds it
	# without a scan (the real index supplies one; a mock may omit it).
	if ($index_ready && %recent && ref $snap->{'by_name'} eq 'HASH') {
		$collect->([ map { $snap->{'by_name'}{$_} } grep { $recent{$_} } @RETRIEVAL_RECENT ]);
	}
	my $indexed = 0;
	if ($index_ready && @$terms) {
		my $global = &_jawncode_index_call('jawncode_index_search', $terms,
			{ surface => $surface, limit => $limit });
		if (ref $global eq 'ARRAY') {
			$indexed = 1;
			$collect->($global);
		}
	}
	if ($index_ready && $indexed && length $app) {
		$collect->(&_jawncode_index_call('jawncode_index_search', [],
			{ surface => $surface, app => $app, limit => $limit }));
	}
	# No usable index (absent, or a snapshot with no rows) means the approved
	# list answers; the local score is the same one the index uses.
	$collect->(&_retrieval_rows($surface, '')) unless $indexed;

	my @scored;
	if (@$terms) {
		foreach my $r (@candidates) {
			my $score = &_retrieval_score($r, $terms, $app);
			next unless $score || &_retrieval_row_in_app($r, $app)
				|| $recent{ $r->{'name'} // '' };
			push @scored, [ $score, $r ];
		}
		@scored = sort {
			$b->[0] <=> $a->[0] || ($a->[1]{'name'} // '') cmp ($b->[1]{'name'} // '')
		} @scored;
	}
	else {
		# No object words: a stable bounded subset, with the app's own rows
		# first when one is named.
		@scored = map { [ 0, $_ ] } sort {
			&_retrieval_row_in_app($b, $app) <=> &_retrieval_row_in_app($a, $app)
				|| ($a->{'name'} // '') cmp ($b->{'name'} // '')
		} @candidates;
	}
	my @ordered = @scored;
	splice @ordered, $limit if @ordered > $limit;
	# A recent name is a hint, not a match: keep it ahead of the cut so a turn
	# whose words do not carry it still lists it. Only a row already in the
	# candidate set (visible on this surface) can be promoted, and the result
	# stays bounded by limit plus the bounded recent set.
	if (@$terms && %recent) {
		my %shown = map { ($_->[1]{'name'} // '') => 1 } @ordered;
		my @hot = grep {
			$recent{ $_->[1]{'name'} // '' } && !$shown{ $_->[1]{'name'} // '' }
		} @scored;
		@ordered = (@hot, @ordered);
	}
	return [ map { $_->[1] } @ordered ];
}

# The older name is kept because a caller written before the contract landed
# still asks for it; both are the same search.
sub _definition_retrieval_search {
	return &_retrieval_search(@_);
}

# The rows a prompt turn lists: the app's own rows first, then the top K for the
# turn's words. With no object words the tail is a stable bounded subset (first K
# by name) rather than the whole house. `total` lets a caller say whether the
# shown set is the whole set.
sub _definition_prompt_selection {
	my ($surface, $app, $match_text) = @_;
	$surface = 'guide' unless defined $surface && length $surface;
	$app = '' if ref $app;
	$app = '' unless defined $app;
	my $K = $DEFINITION_PROMPT_TOP_K;
	my $all = &_definition_rows_for_prompt($surface, '');
	my (@scoped, @other);
	foreach my $r (@$all) {
		if (length $app && &_definition_row_app_matches($r->{'app'}, $app)) {
			push @scoped, $r;
		}
		else {
			push @other, $r;
		}
	}
	splice @scoped, $K if @scoped > $K;
	my %picked = map { ($_->{'name'} // '') => 1 } grep { length($_->{'name'} // '') } @scoped;
	my @terms = @{ &_retrieval_terms($match_text) };
	my @shown = @scoped;
	if (@terms) {
		my $hits = &_retrieval_search(\@terms, $surface, $app, $K);
		my $added = 0;
		foreach my $r (@$hits) {
			my $n = $r->{'name'} // '';
			next unless length $n;
			next if $picked{$n}++;
			push @shown, $r;
			last if ++$added >= $K;
		}
	}
	else {
		my @pool = sort { ($a->{'name'} // '') cmp ($b->{'name'} // '') } @other;
		splice @pool, $K if @pool > $K;
		push @shown, @pool;
	}
	return { rows => \@shown, total => scalar @$all, terms => scalar @terms };
}

# A compact row's prompt facts: the argument names from its slots and one line of
# desc/words. A full row (the fallback attaches the compiled bundle) keeps the
# richer definition_prompt_facts, including a program's unbound slots.
sub _definition_prompt_facts_compact {
	my ($row, $surface) = @_;
	return ([], '') unless ref $row eq 'HASH';
	return &definition_prompt_facts($row, $surface) if ref $row->{'compiled'} eq 'HASH';
	my $slots = $row->{'slots'};
	my @args;
	if (ref $slots eq 'HASH') {
		@args = sort keys %$slots;
	}
	elsif (ref $slots eq 'ARRAY') {
		@args = sort map {
			ref $_ eq 'HASH' ? ($_->{'name'} // '') : (defined $_ && !ref $_ ? $_ : '')
		} @$slots;
		@args = grep { length } @args;
	}
	my $desc = &_definition_row_text($row->{'desc'});
	$desc = &_definition_row_text($row->{'words'}) unless length $desc;
	$desc =~ s/\s+/ /g;
	$desc =~ s/^\s+|\s+$//g;
	$desc = 'an ability built for you, ready to run' unless length $desc;
	return (\@args, $desc);
}

# A compact row's slot schema, in the same shape _definition_slot_spec_text
# renders. A full row uses the compiled record's schema.
sub _definition_prompt_slot_specs {
	my ($row, $surface) = @_;
	return [] unless ref $row eq 'HASH';
	return &definition_slot_specs($row, $surface) if ref $row->{'compiled'} eq 'HASH';
	my $slots = $row->{'slots'};
	return [] unless ref $slots eq 'HASH';
	return [ map {
		{ name => $_, %{ ref $slots->{$_} eq 'HASH' ? $slots->{$_} : {} } }
	} sort keys %$slots ];
}

# A gesture is listed only on the surfaces its row declares. No surfaces list is
# listed nowhere; the default surface is the screen the Guide shares with the
# person, so a caller that names none still gets a consistent answer.
sub gesture_visible_on {
	my ($g, $surface) = @_;
	$surface = 'guide' unless defined $surface && length $surface;
	return 0 unless ref $g eq 'HASH' && ref $g->{'surfaces'} eq 'ARRAY';
	return &_guide_surface_matches($g->{'surfaces'}, $surface) ? 1 : 0;
}

sub gesture_verb_names {
	my ($surface, $app) = @_;
	$surface = 'guide' unless defined $surface && length $surface;
	$app = '' unless defined $app;
	my $rows = eval { &subs::agent_tool_active_gestures() } || [];
	$rows = [] unless ref $rows eq 'ARRAY';
	return [ grep {
		ref $_ eq 'HASH' && ($_->{'name'} // '') =~ /^[a-z][a-z0-9_]{1,40}$/
			&& &gesture_visible_on($_, $surface)
			&& (!length $app || &subs::agent_tool_gesture_app_matches($_->{'app'}, $app))
	} @{$rows} ];
}

# A gesture's prompt facts: one cleaned line from its desc, else its words, else
# the generic phrase, so every listed control reads as one line.
sub gesture_prompt_facts {
	my ($g) = @_;
	my $line = ref $g eq 'HASH' ? ($g->{'desc'} // '') : '';
	$line = ($g->{'words'} // '') if ref $g eq 'HASH' && !length $line;
	$line = '' if ref $line;
	$line =~ s/\s+/ /g;
	$line =~ s/^\s+|\s+$//g;
	$line = 'a learned control' unless length $line;
	# A parameterised gesture names its slots after the description, so the
	# model knows which values it may pass ("switch the seek, percent").
	if (ref $g eq 'HASH' && ref $g->{'slots'} eq 'HASH' && keys %{ $g->{'slots'} }) {
		$line .= ', ' . join(', ', sort keys %{ $g->{'slots'} });
	}
	return $line;
}

# The prompt is sent on every Guide turn. A house that has approved thousands of
# learned abilities must not turn each turn into a multi-megabyte prompt, so each
# category is listed up to this many and the rest is one line. 120 keeps the
# block inside a small local model's context while still showing a realistic
# shelf (the working range was 100-200). App actions are never capped: they are
# scoped to the one app in front of the person, so their list is already bounded.
our $ABILITY_PROMPT_CAP = 120;

sub _ability_cap_notice {
	my ($shown, $total) = @_;
	my $more = $total - $shown;
	return '' if $more <= 0;
	return '  ... and ' . $more . ' more; ask "what can you do" for the rest.';
}

# ---- guide roster (slice 3) -------------------------------------------------
# The controls the browser last enumerated for one app, harvested into the
# __president/guide_roster_<app> setting (page_agent.js). Cited in a scoped
# prompt even when the window is shut, so the Guide learns an app by seeing
# it instead of narrating inability. Mirrors the JS sanitization: lowercase,
# anything outside [a-z0-9_] becomes '_'. Bad or missing JSON is simply no
# roster - this must never break prompt assembly.
sub guide_roster_lines {
	my ($app) = @_;
	my $safe = lc($app // '');
	$safe =~ s/[^a-z0-9_]/_/g;
	return '' unless length $safe;
	my $raw = eval { &subs::setting_grabber({ app => '__president', setting => 'guide_roster_' . $safe, device => 'all' }) } || '';
	return '' unless defined $raw && length $raw;
	my $roster = eval { Mojo::JSON::decode_json($raw) };
	return '' unless ref $roster eq 'HASH' && ref $roster->{'controls'} eq 'ARRAY';
	my $clean = sub {
		my ($v, $max) = @_;
		$v = '' unless defined $v && !ref $v;
		$v = "$v";
		$v =~ s/[\r\n\t]+/ /g;
		$v =~ s/"/'/g;
		$v =~ s/^\s+//;
		$v =~ s/\s+$//;
		$v =~ s/\s+/ /g;
		return substr($v, 0, $max || 120);
	};
	my (@shown, $total);
	foreach my $c ( @{ $roster->{'controls'} } ) {
		next unless ref $c eq 'HASH';
		my $key = $clean->($c->{'key'}, 40);
		$key =~ s/\s+//g;
		my $label = $clean->($c->{'label'}, 60);
		my $type = lc $clean->($c->{'type'}, 30);
		next unless length $key || length $label;
		$total++;
		next if @shown >= 20;
		my $entry = (length $key ? $key : '?')
			. (length $label ? ' "' . $label . '"' : '')
			. (length $type ? ' (' . $type . ')' : '');
		if ($type eq 'select' && ref $c->{'options'} eq 'ARRAY') {
			my @opts = grep { length $_ }
				map { $clean->($_, 30) } @{ $c->{'options'} }[0 .. ($#{$c->{'options'}} < 7 ? $#{$c->{'options'}} : 7)];
			$entry .= ' [' . join(', ', @opts) . ']' if @opts;
		}
		push @shown, $entry;
	}
	return '' unless @shown;
	my $line = '  known controls on ' . $safe . ' (seen before): ' . join('; ', @shown);
	$line .= ' (and ' . ($total - 20) . ' more)' if $total > 20;
	return $line . "\n";
}

# The learned verbs as prompt lines, shaped like the built-in ones. An ability
# the house built and a person approved is listed beside them: it is a binding
# (a closed primitive, or an app action), or a definition whose body runs in
# order; both are exactly the shape a learned verb has. The definition block is
# retrieval-driven: the app's own rows plus the top K for this turn's words, so a
# house with thousands of approved definitions never sends them all.
sub learned_tool_lines {
	my ($with_bindings, $surface, $app, $match_text) = @_;
	$with_bindings = 1 unless defined $with_bindings;
	$surface = 'guide' unless defined $surface && length $surface;
	my $lines = '';
	my $verbs = &learned_verbs();
	my $verb_total = scalar @{$verbs};
	my @verb_show = @{$verbs};
	splice @verb_show, $ABILITY_PROMPT_CAP if @verb_show > $ABILITY_PROMPT_CAP;
	foreach my $v ( @verb_show ) {
		my @args = sort keys %{ $v->{'args'} || {} };
		my $ex = '{"action":"' . $v->{'name'} . '"' . join('', map { ',"' . $_ . '":"..."' } @args) . '}';
		my $gap = ' ' x (length($ex) < 46 ? (46 - length($ex)) : 2);
		$lines .= '  ' . $ex . $gap . ($v->{'desc'} // 'a learned command you may run') . "\n";
	}
	my $notice = &_ability_cap_notice(scalar @verb_show, $verb_total);
	$lines .= $notice . "\n" if length $notice;
	if ($with_bindings) {
		my $active = eval { &subs::agent_tool_active_bindings() };
		$active = [] unless ref $active eq 'ARRAY';
		my $bind_total = scalar @{$active};
		my @bind_show = @{$active};
		splice @bind_show, $ABILITY_PROMPT_CAP if @bind_show > $ABILITY_PROMPT_CAP;
		foreach my $v ( @bind_show ) {
			next unless ref $v eq 'HASH';
			next unless ($v->{'name'} // '') =~ /^[a-z][a-z0-9_]{1,40}$/;
			my @args = sort keys %{ $v->{'args'} || {} };
			my $ex = '{"action":"' . $v->{'name'} . '"' . join('', map { ',"' . $_ . '":"..."' } @args) . '}';
			my $gap = ' ' x (length($ex) < 46 ? (46 - length($ex)) : 2);
			$lines .= '  ' . $ex . $gap . ($v->{'desc'} // 'an ability built for you, ready to run') . "\n";
		}
		$notice = &_ability_cap_notice(scalar @bind_show, $bind_total);
		$lines .= $notice . "\n" if length $notice;
		my $selection = &_definition_prompt_selection($surface, $app, $match_text);
		my $definitions = $selection->{'rows'};
		my $def_total = $selection->{'total'};
		foreach my $d ( @{$definitions} ) {
			my ($args, $desc) = &_definition_prompt_facts_compact($d, $surface);
			my $ex = '{"action":"' . $d->{'name'} . '"' . join('', map { ',"' . $_ . '":"..."' } @{$args}) . '}';
			my $gap = ' ' x (length($ex) < 46 ? (46 - length($ex)) : 2);
			my $spec = &_definition_slot_spec_text(&_definition_prompt_slot_specs($d, $surface));
			$lines .= '  ' . $ex . $gap . $desc . (length $spec ? ' [' . $spec . ']' : '') . "\n";
			next unless ref $d->{'compiled'} eq 'HASH';
			foreach my $example ( @{ &definition_prompt_examples($d) } ) {
				$lines .= '    e.g. ' . $example . "\n";
			}
		}
		if ($def_total > scalar @{$definitions}) {
			$lines .= '  ' . $DEFINITION_RETRIEVAL_NOTICE . "\n";
		}
		my $gestures = &gesture_verb_names($surface, $app);
		my $gesture_total = scalar @{$gestures};
		my @gesture_show = @{$gestures};
		splice @gesture_show, $ABILITY_PROMPT_CAP if @gesture_show > $ABILITY_PROMPT_CAP;
		foreach my $g ( @gesture_show ) {
			my @slots = ref $g->{'slots'} eq 'HASH' ? sort keys %{ $g->{'slots'} } : ();
			my $ex = '{"action":"' . $g->{'name'} . '"'
				. join('', map { ',"' . $_ . '":"..."' } @slots) . '}';
			my $gap = ' ' x (length($ex) < 46 ? (46 - length($ex)) : 2);
			$lines .= '  ' . $ex . $gap . &gesture_prompt_facts($g) . "\n";
		}
		$notice = &_ability_cap_notice(scalar @gesture_show, $gesture_total);
		$lines .= $notice . "\n" if length $notice;
	}
	# guide roster (slice 3): controls seen on this app before, window open
	# or not - after the gesture lines, only when a roster was harvested.
	if (defined $app && length $app) {
		my $roster_lines = &guide_roster_lines($app);
		$lines .= $roster_lines if defined $roster_lines && length $roster_lines;
	}
	return $lines;
}

# The app-action bridge: the declared actions for one app, the one a name
# picks, and the lines a scoped prompt carries. The registry lives in
# perl/gb/03_engines_and_tools.pl (@gb::app_actions); this is only the lookup.
#
# A lookup runs inside the scoped prompt and the executor's refusal path, so an
# O(1) index is worth keeping. It is built lazily and rebuilt when the registry
# size moves: gb/14 assigns @gb::app_actions after help.pl may already have
# loaded, so an index built at load time would be empty. Two rows with the same
# `app/do` would overwrite in the index; the registry does not allow that and
# t/587 pins it, so the last one wins exactly as the old linear scan did.
our %APP_ACTION_INDEX;
our $APP_ACTION_INDEX_N = -1;
our %APP_ACTIONS_BY_APP;

sub _app_action_index {
	my $n = scalar @gb::app_actions;
	return if $APP_ACTION_INDEX_N == $n;
	%APP_ACTION_INDEX = ();
	%APP_ACTIONS_BY_APP = ();
	foreach my $a (@gb::app_actions) {
		next unless ref $a eq 'HASH';
		my $app = $a->{'app'} // '';
		my $do = $a->{'do'} // '';
		$APP_ACTION_INDEX{ $app . '/' . $do } = $a;
		push @{ $APP_ACTIONS_BY_APP{$app} }, $a;
	}
	$APP_ACTION_INDEX_N = $n;
	return;
}

sub app_actions {
	my ($app) = @_;
	return [] unless defined $app && length $app;
	&_app_action_index();
	my $rows = $APP_ACTIONS_BY_APP{$app};
	return $rows ? [ @{$rows} ] : [];
}

sub app_action_find {
	my ($app, $do) = @_;
	return undef unless defined $do && length $do;
	&_app_action_index();
	return $APP_ACTION_INDEX{ ($app // '') . '/' . $do };
}

# The scoped prompt's list. It names the same "do" values the executor accepts,
# so a model cannot be told about an action the server would refuse.
sub app_action_lines {
	my ($app, $allow) = @_;
	my $acts = &app_actions($app);
	$acts = [ grep { !$allow || $allow->($_) } @{$acts} ] if ref $allow eq 'CODE';
	return '' unless @{$acts};
	my @lines;
	push @lines, 'APP ACTIONS for ' . $app . ' - use {"action":"app","app":"' . $app
		. '","do":"...","params":{...}} and only these "do" values:';
	foreach my $a ( @{$acts} ) {
		my @p = sort keys %{ $a->{'params'} || {} };
		my $params = @p
			? ': params ' . join(', ', map { $_ . ' (' . ($a->{'params'}->{$_} // '') . ')' } @p)
			: '';
		my @required = sort keys %{ $a->{'required'} || {} };
		$params .= '; required: ' . join(', ', @required) if @required;
		push @lines, '  - "' . $a->{'do'} . '" (' . ($a->{'kind'} // 'read') . '): '
			. ($a->{'desc'} // '') . $params
			. (ref $a->{'applies'} eq 'ARRAY' && @{$a->{'applies'}}
				? ' [runs on ' . join(', ', @{$a->{'applies'}}) . ']' : '');
	}
	push @lines, 'A read runs at once. A write is only proposed until the person confirms it; never say it is done before the result says so. After a write, include "expect" when a read action can prove it - the executor reads the state back and reports verified or the miss. When the observation says verified, reply done; when it says unverified, it also names the value the state had - change the step to fit that instead of repeating the same action. Use only the parameter names listed above; a parameter marked required must be present, and a key that is not listed is refused.';
	return join("\n", @lines) . "\n";
}

# ---- tier 3: the operator contract -----------------------------------------
# A capability is one thing the Guide may do, with the facts needed to choose
# it: the route or function, the parameters, what it returns, the words a
# person might use, and the scope/cost/confirmation/permission it carries. The
# app-action rows are derived from @gb::app_actions, the same table the executor
# accepts, so declaring an action once is enough. The rows below are the
# cross-cutting capabilities that are not an app's own route: the page/screen
# tool, the remote-control rail and the website measurement functions. Their
# policy is hand-written; every route, function and parameter they name is
# pinned by t/587.
#
# The order is deliberate: the app's own actions first, then the general
# operator capabilities. `capability_lines` is scoped to one app; it never
# mixes in another app's actions.
our @CAPABILITY_POLICY_ORDER = qw/
	page remote_control web_measure_extract web_measure_suggest web_measure_candidates
/;

# App actions whose verb asks a model rather than reading locally. The default is
# `fast` for a read and `fast` for a write; an action that spends a model call is
# named here, in the change that declares it.
our %CAPABILITY_MODEL = ( 'handbook/plant' => 1 );

our %CAPABILITY_POLICY = (
	page => {
		source => 'page', name => 'page', kind => 'write',
		function => 'page', tool => 'page',
		params => {
			do => 'read/describe, press/click, key, fill/type, select, focus, hover or scroll (press, key, fill, type, select and scroll change the screen)',
			fields => 'for fill/type: a list of { field => "key", value => "text" } from PAGE ON SCREEN',
			target => 'for press/click, select, focus, hover or read: the control key or id from PAGE ON SCREEN or CONTROLS ON SCREEN',
			key => 'for key: the key to send, for the app\'s own shortcut',
			mods => 'for key: modifier keys, such as ctrl, alt, meta or shift',
			scope => 'for key: where the shortcut applies, such as app',
			expect => 'after an action: the state you expect to change, checked against the observation',
			attr => 'for read: the attribute to read from "target" to verify a state',
		},
		returns => 'the named field values or attribute for read, or the acknowledgement of what was pressed, keyed, set or scrolled',
		answers => [ 'fill in this form for me', 'press the save button', 'what is in the name field?', 'press space to play', 'open the menu' ],
		scope => 'local', cost => 'fast', confirm => 1,
		desc => 'work with the window the person attached or scoped you to: read/describe, press/click, key, fill/type, select, focus, hover, scroll; check the state with expect. Destructive controls refused; ctrl/alt/meta keys need confirmation; fill/type/select need page mode',
	},
	remote_control => {
		source => 'remote_control', name => 'remote_control', kind => 'write',
		route => '/manager/remote_command/send', method => 'post',
		function => 'remote_command_send',
		params => {
			remote_uuid => 'the peer machine uuid',
			machine => 'the peer in the person\'s words ("the table", "the phone") when the uuid is unknown',
			text => 'the request in the person\'s words',
			verb => 'a structured Guide verb instead of text',
			args => 'the verb\'s JSON arguments',
		},
		returns => 'the peer\'s JSON result; that machine\'s own guide ran the request there',
		answers => [ 'tell the table to play the album', 'lock the phone', 'on the tablet, open the calendar' ],
		scope => 'peer', cost => 'fast', confirm => 1, permission => 'Trusted',
		desc => 'send a command to another of the person\'s machines, which runs it with its own guide; the peer must grant the Trusted rung',
	},
	web_measure_extract => {
		source => 'web_measure', name => 'web_measure_extract', kind => 'read',
		function => 'web_measure_extract',
		params => {
			spec => 'the measure spec (path, selector, row/match/within/count, attribute, number)',
			ctx => 'the fetched page: { format, json, dom, raw }',
		},
		returns => 'one value read from the page, with used and error',
		answers => [ 'what is the price on this page?', 'read the total from this site' ],
		scope => 'local', cost => 'batch', confirm => 0,
		desc => 'extract one value from a page this machine has fetched',
	},
	web_measure_suggest => {
		source => 'web_measure', name => 'web_measure_suggest', kind => 'read',
		function => 'web_measure_suggest',
		params => {
			ctx => 'the fetched page: { format, json, dom, raw }',
			label => 'the label to look for on the page',
		},
		returns => 'candidate specs for the label, each with the value it reads',
		answers => [ 'measure the value next to this label', 'suggest a measure for the total' ],
		scope => 'local', cost => 'batch', confirm => 0,
		desc => 'suggest working measure specs for a label on a page this machine has fetched',
	},
	web_measure_candidates => {
		source => 'web_measure', name => 'web_measure_candidates', kind => 'read',
		route => '/manager/web/measure/set', method => 'post',
		function => 'web_measure_candidates',
		params => {
			dom => 'the parsed page',
			json => 'the decoded JSON document when the page is JSON',
			selector => 'the clicked element\'s CSS selector',
			index => 'which match of the selector was clicked',
		},
		returns => 'candidate specs with the value each one reads, each tested against the page',
		answers => [ 'measure the value I clicked', 'set up a measure for this page' ],
		scope => 'local', cost => 'batch', confirm => 0,
		desc => 'offer the measure specs that really read the clicked value on this page',
	},
);

# The hand-written policy rows, in order. These are the fallback and the
# emitter's source. scripts/jawncode_emit_registry.pl writes
# perl/gb/capability_policy_generated.pl from them; when that module is present
# capability_policy() reads it, and t/640 compares the two field by field in
# order. A copy is returned, so a caller cannot edit the table through the
# returned structure.
our @CAPABILITY_POLICY_GENERATED;
our $capability_policy_source = 'fallback';

{
	my $generated_file = "$help_parts_dir/gb/capability_policy_generated.pl";
	if (-f $generated_file) {
		require $generated_file;
	}
	$capability_policy_source = 'generated' if @CAPABILITY_POLICY_GENERATED;
}

sub capability_policy {
	my @rows = @CAPABILITY_POLICY_GENERATED
		? @CAPABILITY_POLICY_GENERATED
		: map { $CAPABILITY_POLICY{$_} } @CAPABILITY_POLICY_ORDER;
	return map { { %{ $_ } } } @rows;
}

# Two example questions in the person's words, derived from the action's own
# description. A policy row supplies its own, because it is policy, not derived.
sub _capability_answers {
	my ($desc) = @_;
	my $d = defined $desc && length $desc ? $desc : 'do that';
	$d =~ s/\.$//;
	return (
		'can you ' . $d . '?',
		'please ' . $d,
	);
}

# The contract for one app: its declared actions plus the cross-cutting policy.
# A capability hash carries source, name, kind, route/function, params, returns,
# answers, scope, cost, confirm, and permission only when it needs a peer rung.
sub capability_contract {
	my ($app) = @_;
	my @caps;
	if (defined $app && length $app) {
		foreach my $a ( @{ &app_actions($app) } ) {
			my $kind = (($a->{'kind'} // 'read') eq 'write') ? 'write' : 'read';
			my $do = $a->{'do'} // '';
			my $desc = (defined $a->{'desc'} && length $a->{'desc'}) ? $a->{'desc'} : $do;
			my $cap = {
				source => 'app',
				name => $app . '/' . $do,
				do => $do,
				kind => $kind,
				route => $a->{'route'},
				method => lc($a->{'method'} // ($kind eq 'read' ? 'get' : 'post')),
				params => { %{ $a->{'params'} || {} } },
				returns => $kind eq 'read'
					? 'the route\'s JSON answer, spoken as a sentence'
					: 'the route\'s JSON result after it runs; never say the write happened before it does',
				answers => [ &_capability_answers($desc) ],
				scope => 'local',
				cost => $kind eq 'read' ? 'fast'
					: ( $CAPABILITY_MODEL{ $app . '/' . $do } ? 'model' : 'fast' ),
				confirm => $kind eq 'write' ? 1 : 0,
				desc => $desc,
			};
			$cap->{'permission'} = 'Trusted' if $a->{'permission'};
			push @caps, $cap;
		}
	}
	push @caps, &capability_policy();
	return { app => ($app // ''), capabilities => \@caps };
}

# The contract as prompt text for one app. Empty when no app is named, so a
# scoped turn without a window never grows the general Guide prompt; the
# cross-cutting rows are listed for every app that does name one.
# The contract-shaped app-action block. It is the same registry as
# app_action_lines, but every example uses the six-verb shape: a read action
# names `read`, a write names `act`. The old block still serves the voice and
# the peer rail.
sub guide_contract_action_lines {
	my ($app, $allow) = @_;
	my $acts = &app_actions($app);
	$acts = [ grep { !$allow || $allow->($_) } @{$acts} ] if ref $allow eq 'CODE';
	return '' unless @{$acts};
	my @lines;
	push @lines, 'APP ACTIONS for ' . $app . ' - use {"verb":"read"|"act","app":"' . $app
		. '","do":"...","params":{...}} and only these "do" values:';
	foreach my $a ( @{$acts} ) {
		my $verb = ($a->{'kind'} // 'read') eq 'read' ? 'read' : 'act';
		my @p = sort keys %{ $a->{'params'} || {} };
		my $params = @p
			? ': params ' . join(', ', map { $_ . ' (' . ($a->{'params'}->{$_} // '') . ')' } @p)
			: '';
		my @required = sort keys %{ $a->{'required'} || {} };
		$params .= '; required: ' . join(', ', @required) if @required;
		push @lines, '  - "' . $a->{'do'} . '" (' . $verb . '): '
			. ($a->{'desc'} // '') . $params
			. (ref $a->{'applies'} eq 'ARRAY' && @{$a->{'applies'}}
				? ' [runs on ' . join(', ', @{$a->{'applies'}}) . ']' : '');
	}
	push @lines, 'A read runs at once. An act is only proposed until the person confirms it; never say it is done before the result says so. Use only the listed "do" values and parameter names; a parameter marked required must be present.';
	return join("\n", @lines) . "\n";
}

sub capability_lines {
	my ($app, $allow) = @_;
	return '' unless defined $app && length $app;
	my @caps = @{ &capability_contract($app)->{'capabilities'} || [] };
	@caps = grep { !$allow || $allow->($_, $app) } @caps if ref $allow eq 'CODE';
	return '' unless @caps;
	my @lines;
	push @lines, 'TIER 3 - OPERATOR CONTRACT for ' . $app
		. ' (what each capability does, its cost and when to ask):';
	foreach my $cap ( @caps ) {
		my @tag = (
			($cap->{'kind'} // 'read'),
			'scope ' . ($cap->{'scope'} // 'local'),
			'cost ' . ($cap->{'cost'} // 'fast'),
		);
		push @tag, 'confirm' if $cap->{'confirm'};
		push @tag, 'permission ' . $cap->{'permission'} if defined $cap->{'permission'};
		my $via = defined $cap->{'route'}
			? uc($cap->{'method'} // '') . ' ' . $cap->{'route'}
			: 'function ' . ($cap->{'function'} // $cap->{'tool'} // '');
		my @p = sort keys %{ $cap->{'params'} || {} };
		# Names only: the full parameter descriptions already ride in
		# app_action_lines, and a clock alarm has sixteen of them. The
		# structured contract keeps the descriptions; the prompt stays lean.
		my $params = @p ? join(', ', @p) : 'none';
		my $ask = join('", "', @{ $cap->{'answers'} || [] });
		my $name = $cap->{'do'} // $cap->{'name'} // $cap->{'function'} // $cap->{'source'} // '?';
		push @lines, '  - "' . $name . '" [' . join('; ', @tag) . ']: ' . ($cap->{'desc'} // '');
		push @lines, '      ' . $via . '; params: ' . $params
			. '; returns: ' . ($cap->{'returns'} // '') . '; ask: "' . $ask . '"';
	}
	push @lines, 'A read runs at once. A capability marked confirm is only proposed until the person confirms it; never say it is done before the result says so.';
	return join("\n", @lines) . "\n";
}

# The apps whose actions a turn may use. The window or topic the person opened
# is a hint, not the subject: the question's own scope and a ledger-write shape
# are added too, so the same action is reachable from the Guide, the associate
# and the voice. The front window stays first when it is the subject.
sub action_apps_for {
	my ($opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my @apps;
	my $add = sub {
		my ($app) = @_;
		return unless defined $app && length $app;
		return if grep { $_ eq $app } @apps;
		push @apps, $app;
	};
	$add->($opts->{'topic_app'});
	$add->($opts->{'context_app'});
	$add->($opts->{'app'});
	my $text = $opts->{'text'} // '';
	if (length $text) {
		my $intent = eval { &subs::voice_funnel_scope($text) };
		$add->($intent->{'app'}) if ref $intent eq 'HASH' && $intent->{'ok'};
		# The typed Guide adds the semantic candidates to the app-action blocks.
		# The voice keeps its own shorter list, so a wrist turn pays no embedding
		# call for a surface that did not ask for one.
		if ($opts->{'semantic'}) {
			my $route = eval { &subs::guide_contract_candidates($text, { memory => 0, limit => 3 }) };
			if (ref $route eq 'HASH' && $route->{'ok'}) {
				my $apps = eval { &subs::guide_contract_candidate_apps($route->{'candidates'}, 3) } || [];
				$add->($_) for @{$apps};
			}
		}
		$add->('budget') if eval { &ledger_write_intent($text) };
	}
	return \@apps;
}

# Append the app-action and tier-3 blocks for every app the turn may use. The
# Guide act path and the voice funnel share this so a capability is offered in
# the same words on every surface; the caller's allow sub is the device's own
# ceiling and nothing else is.
sub append_action_lines {
	my ($system, $apps, $opts) = @_;
	return 0 unless ref $system eq 'SCALAR';
	$opts = {} unless ref $opts eq 'HASH';
	my $action_allow = $opts->{'action_allow'};
	my $cap_allow = $opts->{'cap_allow'};
	my $contract = $opts->{'contract'} ? 1 : 0;
	my %seen;
	my $offered = 0;
	foreach my $app (@{ ref $apps eq 'ARRAY' ? $apps : [] }) {
		next unless defined $app && length $app && !$seen{$app}++;
		my $acts = $contract
			? &guide_contract_action_lines($app, $action_allow)
			: &app_action_lines($app, $action_allow);
		next unless length $acts;
		$$system .= $acts;
		if (!$contract) {
			my $cap_lines = &capability_lines($app, $cap_allow);
			$$system .= $cap_lines if length $cap_lines;
		}
		$offered = 1;
	}
	if ($offered && !$contract) {
		$$system .= "When an APP ACTIONS block is present, use only a listed \"do\" and its parameter names in \"params\". A read runs at once; a write is proposed first - call app again with \"confirmed\":1 only after the person agrees, and never say it is done before the result says so.\n";
	}
	return $offered;
}

# Every verb the guide may pick: the built-in ones plus the learned ones. Used
# for the allow-list here and by the remote channel, so both understand alike.
sub live_verb_names {
	my ($surface) = @_;
	$surface = 'guide' unless defined $surface && length $surface;
	my %names = map { $_->{'name'} => 1 } grep { !$_->{'planned'} } @gb::guide_tools;
	$names{ $_->{'name'} } = 1 for @{ &learned_verbs() };
	$names{ $_->{'name'} } = 1 for @{ &definition_verb_names($surface) };
	$names{ $_->{'name'} } = 1 for @{ &gesture_verb_names($surface) };
	return \%names;
}

# ---- the capabilities search's words ---------------------------------------
# The Guide's `capabilities` read searches the registry for the thing the person
# named. The action verb itself ("start", "open", "play") is not an ability:
# scoring on it alone matched every action whose description happened to carry
# it, so "start sausages cooking" returned the whole start-shaped catalogue
# instead of nothing. These lists drop the filler and the verb, so the caller
# only answers when an object word matches; only a plain "what can you do" (or a
# named app) lists the catalogue.
our %CAPABILITIES_FILLER = map { $_ => 1 } qw(
	the a an and or of to for in on at by with my your our me i you it is
	are was were be been do does did can could would should will shall may
	might must have has had not no yes this that these those from as if then
	than so but what which who whom how when where why all any some more most
	very just about over under into out off up down again also only own same too
);
our %CAPABILITIES_VERB = map { $_ => 1 } qw(
	start begin open play run launch show go use set turn make add stop pause
	close end finish try let get put take give bring
	leave exit enter fill change adjust increase decrease raise lower toggle
	mute unmute select click press focus hover scroll type move copy cut paste
	save write read tell say ask call send delete remove hide display check mark
	update view watch listen create
);

# A plain "what can you do" names no object and asks for the catalogue. Any
# other objectless query ("start", "open it") is not a capability question.
sub _capabilities_general_question {
	my ($flat) = @_;
	return 1 if $flat =~ /\A(?:what|which)\s+(?:can|could)\s+you\s+do(?:\s+for\s+me)?\z/;
	return 1 if $flat =~ /\Awhat\s+can\s+you\s+help\s+(?:me\s+)?with\z/;
	return 1 if $flat =~ /\A(?:what\s+are\s+your\s+(?:abilities|capabilities)|what\s+abilities\s+do\s+you\s+have|what\s+are\s+you\s+able\s+to\s+do)\z/;
	return 1 if $flat =~ /\A(?:what\s+do\s+you\s+do|what\s+is\s+possible|how\s+can\s+you\s+help(?:\s+me)?)\z/;
	return 1 if $flat =~ /\A(?:your\s+)?(?:capabilities|abilities)\z/;
	return 0;
}

# Split a capabilities query into the object words that can match a registry
# line and the action verbs that cannot. `general` is set only for a plain
# catalogue question that carries no object.
sub capabilities_query_plan {
	my ($query) = @_;
	my $flat = lc(defined $query ? "$query" : '');
	$flat =~ s/[^\p{L}\p{N}]+/ /g;
	$flat =~ s/^\s+|\s+$//g;
	my (@terms, @verbs);
	foreach my $word ( split /\s+/, $flat ) {
		next unless length($word) > 1;
		next if $word =~ /^\d+$/;
		next if $CAPABILITIES_FILLER{$word};
		if ($CAPABILITIES_VERB{$word}) { push @verbs, $word; next; }
		push @terms, $word;
	}
	return {
		terms   => \@terms,
		verbs   => \@verbs,
		flat    => $flat,
		general => (_capabilities_general_question($flat) && !@terms) ? 1 : 0,
	};
}

# The clear spend question, answered without a model. It is deliberately narrow:
# a spend word plus an explicit period. "this year" or a named current year is
# this_year; "last year" is the previous calendar year; "in the last year",
# "over the past year" and "last 12 months" are the trailing year. The vendor is
# the words after on/at/for/from; with none, the read totals all spending. An
# ambiguous vendor or a period the house does not name returns undef, so an
# unrelated "how much ..." still goes to the model.
sub money_spend_plan {
	my ($question) = @_;
	return undef unless defined $question && length $question;
	my $flat = lc "$question";
	$flat =~ s/[\x{2018}\x{2019}]/'/g;
	$flat =~ s/[^a-z0-9\s']+/ /g;
	$flat =~ s/\s+/ /g;
	$flat =~ s/^\s+|\s+$//g;
	return undef unless $flat =~ /\b(?:spend|spends|spent|spending)\b/;
	# A time-with-person question is not a spend total: "how much time have I
	# spent with Jim Eastman this year" must never plan the money read.
	return undef if $flat =~ /\bhow\s+much\s+time\b/;
	return undef if $flat =~ /\bhow\s+many\s+(?:hours?|minutes?|seconds?|days?|weeks?|months?|years?)\b/;
	return undef if $flat =~ /\btime\b.*\b(?:spend|spends|spent|spending)\b/;
	return undef if $flat =~ /\bhow\s+long\b.*\b(?:spend|spends|spent|spending)\b/;
	return undef if $flat =~ /\b(?:spend|spends|spent|spending)\b.*\bwith\b/;
	return undef if _data_plan_write_intent($flat);
	# An approved action rule is read_only by validation and answers with no
	# model. It is consulted after the write guard, like the data planner, so a
	# write-intent sentence is never preempted; the confidence floor is the same
	# one the data planner uses.
	my $rule = eval { &subs::data_plan_rule_plan($question) };
	if (ref $rule eq 'HASH' && ($rule->{'action'} // '') eq 'money'
		&& (0 + ($rule->{'confidence'} // 0)) >= $DATA_PLAN_CONFIDENCE_MIN) {
		my %answer = %{$rule};
		delete $answer{'confidence'};
		return \%answer;
	}
	my $now = eval { &subs::rightNow() };
	$now = time * 1000 unless defined $now && $now =~ /^\d+$/;
	my $zone = eval { &subs::clock_zone_house() };
	$zone = 'America/New_York' unless defined $zone && length $zone;
	my $this_year = eval { &subs::clock_zone_text($now, $zone, '%Y') };
	$this_year = (localtime(int($now / 1000)))[5] + 1900
		unless defined $this_year && $this_year =~ /^\d{4}$/;
	$this_year += 0;
	my ($period, $matched);
	if ($flat =~ /\b(in the last year|over the last year|in the past year|over the past year|in the last 12 months|in the last twelve months|over the last 12 months|last 12 months|last twelve months|the past year|past year|trailing year)\b/) {
		$period = 'trailing_year';
		$matched = $1;
	}
	elsif ($flat =~ /\blast year\b/) {
		$period = 'last_year';
		$matched = 'last year';
	}
	elsif ($flat =~ /\bthis year\b/) {
		$period = 'this_year';
		$matched = 'this year';
	}
	elsif ($flat =~ /\bcalendar year\b/) {
		$period = 'this_year';
		$matched = 'calendar year';
	}
	elsif ($flat =~ /\bin (?:the year )?(\d{4})\b/) {
		my $year = $1 + 0;
		return undef unless $year == $this_year || $year == $this_year - 1;
		$period = ($year == $this_year) ? 'this_year' : 'last_year';
		$matched = $&;
	}
	return undef unless defined $period;
	my $rest = $flat;
	$rest =~ s/\b\Q$matched\E\b/ /;
	# "last 12 months" leaves the "in the" before it behind; drop a dangling
	# connector so it is not read as part of the vendor.
	1 while $rest =~ s/\s+(?:in|the|over|of|for)\s*$//;
	my $vendor;
	if ($rest =~ /\b(?:spend|spends|spent|spending)\b\s+(?:on|at|for|from)\s+(.+)$/) {
		$vendor = $1;
	}
	elsif ($rest =~ /\b(?:on|at|for|from)\s+(.+)$/) {
		$vendor = $1;
	}
	if (defined $vendor) {
		$vendor =~ s/\b(?:the|my|our|a|an)\b//g;
		$vendor =~ s/\b(?:total|altogether|all together|overall|in total|so far)\b//g;
		$vendor =~ s/\s+(?:please|now|right now)$//;
		$vendor =~ s/\s+/ /g;
		$vendor =~ s/^\s+|\s+$//g;
		# A second preposition means the vendor is not one clear name; leave the
		# question to the model rather than reading the wrong shop.
		return undef if $vendor =~ /\b(?:on|at|for|from|in)\b/;
		my @words = grep { length } split /\s+/, $vendor;
		my %junk = map { $_ => 1 } qw(this that these those it all everything anything stuff things);
		@words = grep { !$junk{$_} } @words;
		$vendor = join(' ', @words);
		$vendor = undef unless length $vendor;
	}
	my %params = (mode => 'spend', period => $period);
	if (defined $vendor) {
		# A noun the appointment layer knows is a spending category (an app), not
		# a shop; "vendor" stays for a real shop name the ledger would match.
		my $app = _data_plan_app_from_text($vendor);
		if (defined $app && length $app) {
			$params{'app'} = $app;
		}
		else {
			$params{'vendor'} = $vendor;
		}
	}
	return { action => 'money', params => \%params };
}

# An approved binding or definition is house data the executor can already run.
# A thread's earlier refusal is not evidence about this turn, so the live
# abilities are named before the tool list and the model is told not to repeat
# that story. Definitions are retrieval-driven: the app's own rows plus the top K
# for this turn's words (`$match_text`), never the whole shelf.
sub live_ability_lines {
	my ($surface, $app, $match_text) = @_;
	$surface = 'guide' unless defined $surface && length $surface;
	my $rows = &binding_verb_names();
	my $selection = &_definition_prompt_selection($surface, $app, $match_text);
	my $defs = $selection->{'rows'};
	my $def_total = $selection->{'total'};
	my $gestures = &gesture_verb_names($surface, $app);
	return '' unless (@{$rows} || @{$defs} || @{$gestures} || $def_total);
	my @lines;
	if (@{$rows}) {
		push @lines, 'LIVE ABILITIES - approved and ready now:';
		my $total = scalar @{$rows};
		my @show = @{$rows};
		splice @show, $ABILITY_PROMPT_CAP if @show > $ABILITY_PROMPT_CAP;
		foreach my $v ( @show ) {
			my $name = $v->{'name'} // '';
			next unless length $name;
			my $words = $v->{'words'} // $v->{'desc'} // '';
			$words =~ s/\s+/ /g;
			$words =~ s/^\s+|\s+$//g;
			push @lines, '  ' . $name . (length $words ? ' - ' . substr($words, 0, 160) : '');
		}
		my $notice = &_ability_cap_notice(scalar @show, $total);
		push @lines, $notice if length $notice;
	}
	if (@{$defs}) {
		push @lines, 'READY CAPABILITIES - approved definitions; call one by name:';
		foreach my $d ( @{$defs} ) {
			my (undef, $desc) = &_definition_prompt_facts_compact($d, $surface);
			push @lines, '  ' . $d->{'name'} . (length $desc ? ' - ' . substr($desc, 0, 160) : '');
		}
		push @lines, $DEFINITION_RETRIEVAL_NOTICE if $def_total > scalar @{$defs};
	}
	elsif ($def_total) {
		push @lines, 'READY CAPABILITIES - ' . $DEFINITION_RETRIEVAL_NOTICE;
	}
	if (@{$gestures}) {
		push @lines, 'LEARNED GESTURES - approved controls; call one by name:';
		my $total = scalar @{$gestures};
		my @show = @{$gestures};
		splice @show, $ABILITY_PROMPT_CAP if @show > $ABILITY_PROMPT_CAP;
		foreach my $g ( @show ) {
			my $desc = &gesture_prompt_facts($g);
			push @lines, '  ' . $g->{'name'} . (length $desc ? ' - ' . substr($desc, 0, 160) : '');
		}
		my $notice = &_ability_cap_notice(scalar @show, $total);
		push @lines, $notice if length $notice;
	}
	push @lines, 'Use one when the newest USER line asks for it. An earlier answer that said you could not, or that the Coding agent was building it, is stale: do not repeat it, and never claim an ability is missing while it is listed here.';
	push @lines, 'A write binding is proposed first; when the person says yes, call the same action again with "confirmed":1.' if @{$rows};
	push @lines, 'A definition with a write is proposed once for the whole list; when the person confirms, its steps run in order.' if @{$defs};
	push @lines, 'A gesture is a write: it presses on the screen, so run one only when the person asks.' if @{$gestures};
	return join("\n", @lines) . "\n\n";
}

# The approved agent-tools bindings the LOCAL Guide may run. They are closed,
# synced data, never code; the local allow-list merges them by name. The remote
# channel keeps its own smaller list, so this is separate from live_verb_names.
sub binding_verb_names {
	my $rows = eval { &subs::agent_tool_active_bindings() } || [];
	$rows = [] unless ref $rows eq 'ARRAY';
	return [ grep {
		ref $_ eq 'HASH' && ($_->{'name'} // '') =~ /^[a-z][a-z0-9_]{1,40}$/
	} @{$rows} ];
}

# The person's own behavioural rules live in one synced setting (see
# Guide.pm: guide_rule_remember). The prompt carries only the rules whose match
# words are in this turn's question or the window the person has open, newest
# and most-specific first, capped in both count and size. A rule list that grows
# therefore costs nothing on a question that touches none of it.
our $GUIDE_RULES_CAP_COUNT = 6;
our $GUIDE_RULES_CAP_CHARS = 800;

# A match word counts when it stands on its own: "app" does not fire inside
# "happy", and a quoted phrase matches as one run.
sub rule_matches_text {
	my ($rule, $text) = @_;
	return 0 unless defined $text && length $text;
	my $hay = lc $text;
	foreach my $w ( @{ $rule->{'match'} || [] } ) {
		my $q = lc $w;
		next unless length $q;
		my $re = quotemeta($q);
		return 1 if $hay =~ /(?<![\p{L}\p{N}])$re(?![\p{L}\p{N}])/;
	}
	return 0;
}

# A rule may name the window it belongs to; it is offered only while that name
# is in front of the person (the question, the topic, or the attached window).
sub rule_app_matches {
	my ($rule, $text) = @_;
	my $app = $rule->{'app'} // '';
	return 1 unless length $app;
	return 0 unless defined $text && length $text;
	return index(lc $text, lc $app) >= 0 ? 1 : 0;
}

sub prompt_rules {
	my ($text) = @_;
	my @hit;
	my $pos = 0;
	foreach my $r ( @{ &subs::guide_rules_read() } ) {
		my $at = $pos++;
		next unless &rule_matches_text($r, $text);
		next unless &rule_app_matches($r, $text);
		my $specific = 0;
		foreach my $w ( @{ $r->{'match'} } ) {
			$specific++ if index(lc($text // ''), lc $w) >= 0;
		}
		push @hit, { rule => $r, specific => $specific, pos => $at };
	}
	return '' unless @hit;
	# most-specific first (more of its words are present), newest first on a tie
	@hit = sort { $b->{'specific'} <=> $a->{'specific'} || $b->{'pos'} <=> $a->{'pos'} } @hit;
	my $block = "\nRules the person asked you to follow on this turn (follow each one):\n";
	my (@lines, $chars);
	$chars = 0;
	foreach my $h ( @hit ) {
		last if scalar(@lines) >= $GUIDE_RULES_CAP_COUNT;
		my $r = $h->{'rule'};
		my $line = '- ' . $r->{'rule'};
		$line .= ' (when: ' . $r->{'when'} . ')' if length($r->{'when'} // '');
		$line .= "\n";
		last if $chars + length($line) > $GUIDE_RULES_CAP_CHARS;
		push @lines, $line;
		$chars += length $line;
	}
	return '' unless @lines;
	return $block . join('', @lines);
}

# The question's tools, for actions_prompt's $only.
#
# A 47-verb prompt on every turn spends most of its bytes on verbs the question
# cannot reach. This scores each live tool by how many of the question's own
# words it carries (its name, `words`, description, argument names and the
# window app) and hands back only the tools that scored, plus the verbs every
# turn needs. The result is a hashref for $only, or undef when the question is
# too thin to choose (no words, or nothing scored) - the caller then keeps the
# full prompt. A question with no write-intent word never carries a write tool
# unless the question names it. page rides only when the turn has a page to
# read. The process keeps a small cache keyed by surface/app/page/question, so
# a repeated question does not rescan the registry.
our %PROMPT_TOOL_STOP = map { $_ => 1 } qw(
	a an and are as at be been being but by can could did do does for from had
	has have he her him his how i if in into is it its me my no not of on or our
	she should so than that the their them then there these they this those to
	too us was we were what when where which who whom why will with would you
	your please tell show give get want need like help about over under just now
	something anything stuff thing things much many
);
our %PROMPT_TOOL_WRITE = map { $_ => 1 } qw(
	create remind schedule promote discard update undo alias unalias stop delete
	generate remote request_tool accessibility_action
);
our %PROMPT_TOOL_BASE = map { $_ => 1 } qw(
	say ask done capabilities request_tool program
);
our %PROMPT_TOOL_SET_CACHE;
our @PROMPT_TOOL_SET_CACHE_ORDER;
our $PROMPT_TOOL_SET_CACHE_MAX = 64;

sub _prompt_tool_words {
	my ($text) = @_;
	my $s = lc(defined $text ? "$text" : '');
	$s =~ s/[\x{2018}\x{2019}]/'/g;
	$s =~ s/[^a-z0-9]+/ /g;
	$s =~ s/^\s+|\s+$//g;
	return [ grep { length($_) > 1 && !$PROMPT_TOOL_STOP{$_} } split /\s+/, $s ];
}

# A question that asks for a count, a total, an average or a trend over a
# window can be answered by the general `data` action even when no single live
# tool carries it. Whole words and phrases only, so "account" is not "count"
# and "person" is not "per".
our @PROMPT_ANALYTICAL_WORDS = qw(count total average per group trend most least);
our @PROMPT_ANALYTICAL_PHRASES = (
	'how many', 'how much', 'this week', 'this month', 'this year',
	'last week', 'last month', 'last year',
);
sub _prompt_analytical {
	my ($question) = @_;
	my $norm = lc(defined $question ? "$question" : '');
	$norm =~ s/[^a-z0-9]+/ /g;
	$norm =~ s/^\s+|\s+$//g;
	return 0 unless length $norm;
	foreach my $p (@PROMPT_ANALYTICAL_PHRASES) {
		return 1 if $norm =~ /(?<![a-z0-9])\Q$p\E(?![a-z0-9])/;
	}
	foreach my $w (@PROMPT_ANALYTICAL_WORDS) {
		return 1 if $norm =~ /(?<![a-z0-9])\Q$w\E(?![a-z0-9])/;
	}
	return 0;
}

# One tool's searchable text: name, extra words, description and the argument
# names (and plain default values). Underscores are word breaks, so play_music
# answers to "music".
sub _prompt_tool_text {
	my ($t) = @_;
	my @parts = ( $t->{'name'} // '', $t->{'words'} // '', $t->{'desc'} // '' );
	my $args = $t->{'args'};
	if (ref $args eq 'HASH') {
		push @parts, keys %{$args};
		foreach my $v ( values %{$args} ) {
			next if ref $v;
			push @parts, $v;
		}
	}
	my $s = join(' ', @parts);
	$s =~ s/_/ /g;
	$s = lc $s;
	$s =~ s/[^a-z0-9]+/ /g;
	$s =~ s/^\s+|\s+$//g;
	return $s;
}

sub _prompt_named {
	my ($name, $norm) = @_;
	my $n = $name;
	$n =~ s/_/ /g;
	return 1 if index($norm, $n) >= 0;
	my @p = split /\s+/, $n;
	return 0 unless @p > 1;
	foreach my $p (@p) { return 0 if index($norm, $p) < 0 }
	return 1;
}

# A fallback for a process where the Guide domain has not loaded yet.
our $prompt_write_intent = sub {
	my ($text) = @_;
	my %write = map { $_ => 1 } qw(
		add create set delete remove pay send remind open play stop update undo buy sell confirm
		start begin book schedule make save move delay reschedule postpone
	);
	my $flat = lc(defined $text ? "$text" : '');
	$flat =~ s/[^a-z0-9\s]//g;
	foreach my $word ( split /\s+/, $flat ) {
		return 1 if $write{$word};
	}
	return 0;
};

# Is this utterance about the JawnOS browser's page, in the person's own
# words? Follow-ups drop the subject ("play episode 4", "scroll down",
# "go back"), so the browsing verbs and episode/season words count as well
# as naming the browser. A plain click/scroll can also mean the screen or
# an app page; offering the browser tool then is harmless, and the snapshot
# itself is taken only when a browser window answers.
sub browser_question_asked {
	my ($question) = @_;
	return 0 unless defined $question && length "$question";
	my $q = lc "$question";
	return 1 if $q =~ /\b(?:browser|browse|website|web\s*page|web\s*site|tab)\b/;
	return 1 if $q =~ /\b(?:click|scroll|hover|reload|fill|go\s+back|go\s+forward)\b/;
	return 1 if $q =~ /\b(?:season|series|episode)\s*\d+\b/;
	return 1 if $q =~ /\b(?:watch|play)\b[^.]{0,40}\b(?:episode|season|video|film|movie|show)\b/;
	return 1 if $q =~ /\b(?:episode|season|video|film|movie)\b[^.]{0,40}\b(?:watch|play)\b/;
	return 0;
}

# Did the previous exchange work the JawnOS browser? Scan back past the
# newest user line (the follow-up being answered) into the exchange before
# it, bounded, so "now episode 4" on a fresh turn still carries the page.
# Within a turn the newest lines are the tool/assistant steps themselves and
# are seen before any user line is crossed. Only the shape of the turn is
# read here; no page text is stored.
sub browser_transcript_asked {
	my ($transcript) = @_;
	return 0 unless ref $transcript eq 'ARRAY';
	my $crossed = 0;
	my $seen = 0;
	foreach my $m (reverse @{$transcript}) {
		next unless ref $m eq 'HASH';
		last if ++$seen > 24;
		my $role = $m->{'role'} // '';
		if ($role eq 'user') {
			last if $crossed;
			$crossed = 1;
			next;
		}
		my $content = defined $m->{'content'} ? "$m->{'content'}" : '';
		next unless length $content;
		return 1 if $content =~ /Browser page: /;
		if ($role eq 'assistant' && $content =~ /^\s*\{/) {
			return 1 if $content =~ /"action"\s*:\s*"browser"/;
			return 1 if $content =~ /"action"\s*:\s*"open_url"/
				&& $content =~ /"browser"\s*:\s*"jawnos-browse"/;
		}
	}
	return 0;
}

# Did the words name the browser itself, strongly enough to win over a
# WebUI window in front of the person? "tab" alone does not count: WebUI
# windows have tabs too.
sub browser_explicit_asked {
	my ($question) = @_;
	return 0 unless defined $question && length "$question";
	return lc("$question") =~ /\b(?:browser|browse|website|web\s*page|web\s*site)\b|jawnos[-_]?brows(?:e|er)\b/ ? 1 : 0;
}

# Is this a JawnOS browser turn, given where the person is looking? Weak
# signals (browsing verbs, a browser exchange just before) count only when
# no WebUI window is in front: a manager window app in the context, or an
# attached page/controls payload, means the follow-up belongs to that page.
# Explicit browser words always win, and so does a browser window that
# reports itself focused. This is the one place the WebUI page agent and
# the browser page are kept from both claiming the turn.
sub guide_browser_turn {
	my ($question, $transcript, $page_available, $window_app, $browser_focused) = @_;
	return 0 unless browser_transcript_asked($transcript)
		|| browser_question_asked($question);
	return 1 if browser_explicit_asked($question);
	return 1 if $browser_focused;
	my $webui_front = $page_available
		|| (defined $window_app && length "$window_app"
			&& "$window_app" !~ /^(?:jawnos[-_]?brows(?:e|er)|browse|browser)$/i);
	return $webui_front ? 0 : 1;
}

sub prompt_tool_set {
	my ($question, $surface, $app, $page_available, $browser_available) = @_;
	$surface = 'guide' unless defined $surface && length $surface;
	$app = '' unless defined $app;
	my $page = $page_available ? 1 : 0;
	# A defined fifth argument is the caller's focus decision and stands;
	# only a caller that passes nothing falls back to the words alone.
	my $browser = defined $browser_available
		? ($browser_available ? 1 : 0)
		: (browser_question_asked($question) ? 1 : 0);
	my $norm = lc(defined $question ? "$question" : '');
	$norm =~ s/[^a-z0-9]+/ /g;
	$norm =~ s/^\s+|\s+$//g;
	my $key = join('|', $surface, lc $app, $page, $browser, $norm);
	return $PROMPT_TOOL_SET_CACHE{$key}{'set'} if exists $PROMPT_TOOL_SET_CACHE{$key};
	my $set = _prompt_tool_set_build($question, $surface, $app, $page, $browser);
	push @PROMPT_TOOL_SET_CACHE_ORDER, $key;
	$PROMPT_TOOL_SET_CACHE{$key} = { set => $set };
	while (@PROMPT_TOOL_SET_CACHE_ORDER > $PROMPT_TOOL_SET_CACHE_MAX) {
		my $old = shift @PROMPT_TOOL_SET_CACHE_ORDER;
		delete $PROMPT_TOOL_SET_CACHE{$old};
	}
	return $set;
}

sub _prompt_tool_set_build {
	my ($question, $surface, $app, $page, $browser) = @_;
	$browser = 0 unless defined $browser;
	my $tokens = _prompt_tool_words($question);
	return undef unless @{$tokens};   # a question with no content keeps the full prompt
	my %set = %PROMPT_TOOL_BASE;
	$set{'consult_coding'} = 1;
	# A counted, grouped, averaged or time-ranged question may need no single
	# live tool: offer the general read too.
	my $analytical = _prompt_analytical($question) ? 1 : 0;
	$set{'data'} = 1 if $analytical;
	# A browser follow-up keeps the browser tool even when the words alone
	# score another tool higher ("play episode 4" must not narrow to music).
	$set{'browser'} = 1 if $browser;
	my $write_intent = 0;
	{
		my $ok = eval { &subs::_guide_write_intent($question); 1 };
		if ($ok) {
			$write_intent = eval { &subs::_guide_write_intent($question) } ? 1 : 0;
		}
		else {
			$write_intent = $prompt_write_intent->($question) ? 1 : 0;
		}
	}
	my $norm = lc $question;
	$norm =~ s/_/ /g;
	$norm =~ s/[^a-z0-9]+/ /g;
	$norm =~ s/^\s+|\s+$//g;
	my $app_lc = lc $app;
	$app_lc =~ s/[^a-z0-9]+/ /g;
	$app_lc =~ s/^\s+|\s+$//g;
	my @cand;
	foreach my $t ( @gb::guide_tools ) {
		next unless ref $t eq 'HASH';
		next if $t->{'planned'};
		my $name = $t->{'name'} // '';
		next unless length $name;
		next if $PROMPT_TOOL_BASE{$name};
		next if $name eq 'page' && !$page;
		my $text = _prompt_tool_text($t);
		my $ntext = $name;
		$ntext =~ s/_/ /g;
		my %nameword = map { $_ => 1 } split /\s+/, $ntext;
		my $score = 0;
		foreach my $tok ( @{$tokens} ) {
			if ($nameword{$tok}) { $score += 3 }
			elsif (length($tok) && $text =~ /(?<![a-z0-9])\Q$tok\E(?![a-z0-9])/) { $score += 1 }
		}
		if (length $app_lc) {
			$score += 2 if length($app_lc) && $text =~ /(?<![a-z0-9])\Q$app_lc\E(?![a-z0-9])/;
			$score += 1 if $name eq 'app';
		}
		next unless $score > 0;
		next if !$write_intent && $PROMPT_TOOL_WRITE{$name} && !_prompt_named($name, $norm);
		push @cand, { name => $name, score => $score };
	}
	if (!@cand) {
		# No live tool carries the question. An analytical question still
		# narrows to the general data read; anything else keeps the full
		# prompt (which offers data anyway on a non-voice surface).
		return \%set if $browser;
		return $analytical ? \%set : undef;
	}
	@cand = sort { $b->{'score'} <=> $a->{'score'} || $a->{'name'} cmp $b->{'name'} } @cand;
	return undef if $cand[0]{'score'} < 1;
	# Keep the tools that carry about half the winning signal. A unique
	# one-word match (top 1) still passes; a long list of incidental matches
	# does not crowd the prompt.
	my $floor = int($cand[0]{'score'} / 2) + 1;
	@cand = grep { $_->{'score'} >= $floor } @cand;
	my $room = 12 - scalar(keys %set);
	return undef if $room < 1;
	@cand = @cand[0 .. $room - 1] if @cand > $room;
	$set{ $_->{'name'} } = 1 foreach @cand;
	return \%set;
}

# ---- the deterministic data planner ----------------------------------------
# A high-confidence analytical question can be answered without a model: when
# the table, the metric and the period are all clear, hand DataQuery a small
# plan and let the browser run it. This is deliberately the conservative half
# of the `data` action - an unclear entity or period, a metric that needs a
# column the catalog has not confirmed, and every write stay with the model.
# Every identifier in the plan is one DataCatalog returned; an app name and a
# date are values the person already said.
#
# The public shape:
#   data_plan_question($question, %opts) -> { plan => {...}, confidence => 0..1 }
#                                        or undef.
# The caller decides the threshold; $DATA_PLAN_CONFIDENCE_MIN is the floor the
# Guide's fast path uses (0.75).
our $DATA_PLAN_CONFIDENCE_MIN = 0.75;

# Words that carry no entity. `time` is here because the duration shapes read
# it themselves before the table lookup; `app` is read as a group or a filter,
# never as a table.
our %DATA_PLAN_STOP = map { $_ => 1 } qw(
	a an the and or but if then so of in on at to from by for with without
	my our their his her its your me us them we you i he she it they
	is are was were be been being am do does did doing done have has had
	having what which who whom whose when where why how many much
	show tell give list read get find look
	this that these those there here last next
	app apps application applications
	time times spend spent
);

our %DATA_PLAN_ANALYTICAL = map { $_ => 1 } qw(
	count counts counted counting number total totals summed sum average avg
	mean per each every
);

# The activity words a person uses for a session, mapped to the SESSION app. A
# walk or a drive is an appointments row with pos='action', a start and a stop;
# the step readings inside that window are the session's steps. The reading's own
# app is its owner, never the activity.
our %DATA_PLAN_SESSION_WORD = (
	walk  => 'walk',  walks  => 'walk',  walking => 'walk',  walked => 'walk',
	drive => 'driving', drives => 'driving', driving => 'driving',
	drove => 'driving', driven => 'driving',
);

# Words that name a period rather than an activity, so "steps during the day"
# and "steps per week" stay the daily total instead of becoming an unknown
# activity. A session word above always wins.
our %DATA_PLAN_STEPS_TIME = map { $_ => 1 } qw(
	day days week weeks month months year years weekend weekends weekdays
	morning mornings afternoon afternoons evening evenings night nights
	today yesterday tomorrow
);

# A write intent is never planned: the Guide's own verbs own those, and a plan
# would be the wrong shape. Whole words and the same simple inflections the
# learned fast path recognises.
our %DATA_PLAN_WRITE = map { $_ => 1 } qw(
	add create set delete remove pay send remind open play stop update undo
	buy sell confirm make schedule cancel change edit rename move save start put
);

# Period phrases, longest first. A question naming two different periods is
# ambiguous and is left to the model. The `since …` phrases are open at the
# top: they run from their anchor through the end of today, not to a calendar
# boundary. "since christmas" is the most recent past 25 December in the house
# zone, so a question asked on 6 December 2026 counts from 25 December 2025.
our @DATA_PLAN_PERIOD = (
	[ 'since last christmas' => 'since_christmas' ],
	[ 'since christmas'      => 'since_christmas' ],
	[ 'in the last year'     => 'trailing_year' ],
	[ 'over the last year'   => 'trailing_year' ],
	[ 'in the past year'     => 'trailing_year' ],
	[ 'over the past year'   => 'trailing_year' ],
	[ 'in the last 12 months' => 'trailing_year' ],
	[ 'in the last twelve months' => 'trailing_year' ],
	[ 'over the last 12 months' => 'trailing_year' ],
	[ 'last twelve months'   => 'trailing_year' ],
	[ 'last 12 months'       => 'trailing_year' ],
	[ 'trailing year'        => 'trailing_year' ],
	[ 'the past year'        => 'trailing_year' ],
	[ 'past year'            => 'trailing_year' ],
	[ 'last week'  => 'last_week' ],
	[ 'last month' => 'last_month' ],
	[ 'last year'  => 'last_year' ],
	[ 'this week'  => 'this_week' ],
	[ 'this month' => 'this_month' ],
	[ 'this year'  => 'this_year' ],
	[ 'yesterday'  => 'yesterday' ],
	[ 'today'      => 'today' ],
);
our %DATA_PLAN_PERIOD_UNIT = (
	today      => [ 'day' ],
	yesterday  => [ 'day' ],
	this_week  => [ 'week', 1 ],
	last_week  => [ 'week', 1 ],
	this_month => [ 'month' ],
	last_month => [ 'month' ],
	this_year  => [ 'year' ],
	last_year  => [ 'year' ],
);
our %DATA_PLAN_PERIOD_PREVIOUS = map { $_ => 1 }
	qw(last_week last_month last_year yesterday);

sub _data_plan_normal {
	my ($question) = @_;
	my $s = lc(defined $question ? "$question" : '');
	$s =~ s/[\x{2018}\x{2019}]/'/g;
	$s =~ s/[^a-z0-9]+/ /g;
	$s =~ s/^\s+|\s+$//g;
	return $s;
}

sub _data_plan_write_intent {
	my ($text) = @_;
	my $flat = lc(defined $text ? "$text" : '');
	$flat =~ s/[^a-z0-9\s]//g;
	foreach my $word ( split /\s+/, $flat ) {
		next unless length $word;
		return 1 if $DATA_PLAN_WRITE{$word};
		foreach my $suffix (qw(ing ed es s)) {
			next unless $word =~ /\Q$suffix\E$/;
			my $base = substr($word, 0, length($word) - length($suffix));
			return 1 if $DATA_PLAN_WRITE{$base} || $DATA_PLAN_WRITE{$base . 'e'};
			my $doubled = $base;
			return 1 if $doubled =~ s/(.)\1$/$1/ && $DATA_PLAN_WRITE{$doubled};
			last;
		}
	}
	return 0;
}

sub _data_plan_period {
	my ($norm, $question) = @_;
	# One name can have more than one phrase ("since christmas" and "since last
	# christmas"); keep the phrase that actually matched, so the later strip
	# removes the person's own words, not the longer synonym.
	my %phrase_for;
	foreach my $pair (@DATA_PLAN_PERIOD) {
		my ($phrase, $name) = @{$pair};
		next unless $norm =~ /(?<![a-z0-9])\Q$phrase\E(?![a-z0-9])/;
		next if exists $phrase_for{$name} && length($phrase_for{$name}) >= length($phrase);
		$phrase_for{$name} = $phrase;
	}
	# "in the last year" also contains "last year"; the explicit trailing phrase
	# wins, so the question is not read as two different periods.
	delete $phrase_for{'last_year'} if $phrase_for{'trailing_year'};
	# A bare ISO date after "since" is the person's own start point. The
	# normalised text has lost the hyphens, so read the raw question. It is a
	# period only when no calendar phrase matched, so "since 2025-12-25" and
	# "this week" together stay ambiguous.
	if (!keys %phrase_for && defined $question
		&& $question =~ /(?<![A-Za-z0-9])since\s+(\d{4})[-\/](\d{1,2})[-\/](\d{1,2})(?![0-9])/) {
		my ($ys, $mos, $ds) = ($1, $2, $3);
		my ($y, $mo, $d) = (0 + $ys, 0 + $mos, 0 + $ds);
		if ($mo >= 1 && $mo <= 12 && $d >= 1 && $d <= 31) {
			my $date = sprintf('%04d-%02d-%02d', $y, $mo, $d);
			return {
				name    => 'since_date',
				# keep the digits as the person wrote them so the strip below
				# removes the same words the normaliser produced
				phrase  => 'since ' . join(' ', $ys, $mos, $ds),
				display => 'since ' . $date,
				from    => $date,
			};
		}
	}
	return undef unless keys %phrase_for == 1;
	my ($name) = keys %phrase_for;
	my $phrase = $phrase_for{$name};
	return { name => $name, phrase => $phrase, display => $phrase };
}

sub _data_plan_bounds {
	my ($unit, $now, $week_start) = @_;
	my @bounds = eval { &subs::period_bounds($unit, $now, $week_start) };
	return () unless @bounds >= 2 && defined $bounds[0] && defined $bounds[1];
	return ($bounds[0], $bounds[1]);
}

# The period's opening and closing instants, in the house zone, from the same
# calendar arithmetic the reports use. The previous period is read off this
# one's own opening instant: a second before it is inside the period that just
# ended, so month length and daylight saving stay period_bounds' business.
# A running period (today, this week, this month, this year) ends at now, not at
# the next calendar boundary, so a future-dated appointment is not already "this".
sub _data_plan_period_range {
	my ($name) = @_;
	my $now = eval { &subs::rightNow() };
	$now = time * 1000 unless defined $now && $now =~ /^\d+$/;
	# "in the last year" is a rolling window, not a calendar one: 365 days back
	# from now to now.
	return ($now - 365 * 86400000, $now) if $name eq 'trailing_year';
	my $spec = $DATA_PLAN_PERIOD_UNIT{$name} or return ();
	my ($unit, $week_start) = @{$spec};
	if ($DATA_PLAN_PERIOD_PREVIOUS{$name}) {
		my ($begin) = _data_plan_bounds($unit, $now, $week_start);
		return () unless defined $begin;
		return _data_plan_bounds($unit, $begin - 1000, $week_start);
	}
	my ($begin) = _data_plan_bounds($unit, $now, $week_start);
	return () unless defined $begin;
	return ($begin, $now);
}

sub _data_plan_date {
	my ($ms) = @_;
	return undef unless defined $ms && $ms =~ /^-?\d+$/;
	my $zone = eval { &subs::clock_zone_house() };
	$zone = 'America/New_York' unless defined $zone && length $zone;
	my $text = eval { &subs::clock_zone_text($ms, $zone, '%Y-%m-%d') };
	return (defined $text && $text =~ /^\d{4}-\d{2}-\d{2}$/) ? $text : undef;
}

# The closing date of an open "since …" period: the start of tomorrow in the
# house zone, so the whole of today is inside the range.
sub _data_plan_today_end {
	my $now = eval { &subs::rightNow() };
	$now = time * 1000 unless defined $now && $now =~ /^\d+$/;
	my (undef, $end) = _data_plan_bounds('day', $now);
	$end = $now + 86_400_000 unless defined $end;
	return _data_plan_date($end);
}

# 25 December of the most recent Christmas that has already started, in the
# house zone. Asked on 2026-12-06 this is 2025-12-25; asked on 2026-12-26 it is
# 2026-12-25. ISO date strings compare correctly as strings.
sub _data_plan_christmas_from {
	my $now = eval { &subs::rightNow() };
	$now = time * 1000 unless defined $now && $now =~ /^\d+$/;
	my $today = _data_plan_date($now) or return undef;
	my ($year) = $today =~ /^(\d{4})-/ or return undef;
	my $this = sprintf('%04d-12-25', $year);
	$year-- if $this gt $today;
	return sprintf('%04d-12-25', $year);
}

# A period's start and end the plan carries. The calendar periods before this
# one keep period_bounds' ISO dates (the previous period is a whole calendar
# period). A running period and the trailing year carry the exact instants: the
# question is about now, so a future appointment, even later today, is outside
# and every past one is inside, the same window the spend route reads. Only the
# rollup's date column is converted back to a date in _data_plan_duration.
sub _data_plan_period_dates {
	my ($period) = @_;
	return () unless ref $period eq 'HASH';
	my $name = $period->{'name'} // '';
	if ($name eq 'since_date') {
		my $to = _data_plan_today_end();
		return () unless defined $period->{'from'} && defined $to;
		return ($period->{'from'}, $to);
	}
	if ($name eq 'since_christmas') {
		my $from = _data_plan_christmas_from();
		my $to = _data_plan_today_end();
		return () unless defined $from && defined $to;
		return ($from, $to);
	}
	my ($begin, $end) = _data_plan_period_range($name);
	return () unless defined $begin && defined $end;
	# A running period ends at now. The timestamp query takes the exact
	# milliseconds; the previous calendar periods stay on ISO dates.
	my $open = $name eq 'trailing_year'
		|| $name =~ /^(?:today|this_week|this_month|this_year)$/;
	return ("$begin", "$end") if $open;
	my $from = _data_plan_date($begin);
	my $to = _data_plan_date($end);
	return () unless defined $from && defined $to;
	return ($from, $to);
}

# The filler a bare period follow-up may carry beside its period: "just this
# week's", "and last month", "what about today". They add no subject of their
# own, so the previous turn's plan is the subject.
our %DATA_PLAN_REFINEMENT_FILLER = map { $_ => 1 } qw(
	just only and or so but then now also too please ok okay
	what about how much for of in on at the a an
	same as before again it that
);

# A turn that only moves the period of the previous data question, with the
# bounds it names. Recognised by subtraction: once the period phrase and the
# connective words are gone, nothing may be left. A table, an app, a metric or
# any other content is a new question, and returns undef so the model's own plan
# stands.
sub data_plan_period_refinement {
	my ($question) = @_;
	return undef unless defined $question && length "$question";
	my $norm = _data_plan_normal($question);
	return undef unless length $norm;
	my $period = _data_plan_period($norm, $question);
	return undef unless ref $period eq 'HASH';
	my ($from, $to) = _data_plan_period_dates($period);
	return undef unless defined $from && defined $to && $from le $to;
	my $rest = $norm;
	$rest =~ s/(?<![a-z0-9])\Q$period->{'phrase'}\E(?![a-z0-9])/ /;
	my @words = grep { length($_) > 1 && !$DATA_PLAN_REFINEMENT_FILLER{$_} }
		split ' ', $rest;
	return undef if @words;
	return {
		name    => $period->{'name'},
		phrase  => $period->{'phrase'},
		display => (defined $period->{'display'} && length $period->{'display'})
			? $period->{'display'} : $period->{'phrase'},
		from    => "$from",
		to      => "$to",
	};
}

# One DataCatalog call per name; a column hit does not name an entity, and the
# winner must be a real table or house synonym and clearly ahead of the next
# table. A tie is not guessed.
#
# Two refinements keep the common questions planning on a real schema. SQLite's
# FTS shadow tables (`appointments_fts`, `_fts_config`, ...) are index furniture,
# not house data, so they never compete for an entity. And a word that names a
# table exactly ("appointments") means that table, not a longer name that merely
# contains it ("appointments_daily"), so the rollup cannot steal a count. Two
# exact names are still ambiguous and stay with the model, and the floor and the
# gap below are unchanged.
sub _data_plan_entity {
	my ($text) = @_;
	my @tokens = grep { length($_) > 1 && !$DATA_PLAN_STOP{$_} && !$DATA_PLAN_ANALYTICAL{$_} }
		split ' ', $text;
	return () unless @tokens;
	my %best;
	my %exact;
	foreach my $word (@tokens) {
		next if $word =~ /^\d+$/;
		my $hits = eval { &subs::data_catalog_search($word) };
		next unless ref $hits eq 'ARRAY';
		foreach my $hit (@{$hits}) {
			next unless ref $hit eq 'HASH';
			next if defined $hit->{'column'} && length $hit->{'column'};
			my $table = $hit->{'table'} // '';
			next unless length $table;
			next if $table =~ /_fts/i || $table =~ /^sqlite_/i;
			my $score = 0 + ($hit->{'score'} || 0);
			$best{$table} = $score if !exists $best{$table} || $score > $best{$table};
			$exact{$table} = 1 if lc($table) eq $word;
		}
	}
	return () unless %best;
	my @ranked = sort { $best{$b} <=> $best{$a} || $a cmp $b } keys %best;
	return () if $best{$ranked[0]} < 85;
	my @exact = grep { $exact{$_} } @ranked;
	return ($exact[0], $best{$exact[0]}) if @exact == 1 && $exact[0] eq $ranked[0];
	return () if @ranked > 1 && $best{$ranked[1]} > $best{$ranked[0]} - 15;
	return ($ranked[0], $best{$ranked[0]});
}

sub _data_plan_columns {
	my ($table) = @_;
	my $spec = eval { &subs::data_catalog_table($table) };
	return {} unless ref $spec eq 'HASH' && ref $spec->{'columns'} eq 'ARRAY';
	return {
		map { ($_->{'name'} // '') => 1 }
		grep { ref $_ eq 'HASH' && defined $_->{'name'} && length $_->{'name'} }
		@{ $spec->{'columns'} }
	};
}

# A named app in the question. The word before "appointments", or the word
# after "appointments in/for/from/of", when it is a real content word. A stop
# word or a metric word is not an app name.
sub _data_plan_app_word {
	my ($text) = @_;
	my $word;
	if ($text =~ /(?<![a-z0-9])([a-z][a-z0-9_-]{1,})\s+appointments?(?![a-z0-9])/) {
		$word = $1;
	}
	elsif ($text =~ /(?<![a-z0-9])appointments?\s+(?:in|for|from|of)\s+(?:the\s+)?([a-z][a-z0-9_-]{1,})/) {
		$word = $1;
	}
	return undef unless defined $word;
	return undef if $DATA_PLAN_STOP{$word} || $DATA_PLAN_ANALYTICAL{$word};
	return undef if $word =~ /^\d+$/;
	return $word;
}

sub _data_plan_this_app {
	my ($text) = @_;
	return 1 if $text =~ /(?<![a-z0-9])(?:this|current)\s+app(?![a-z0-9])/;
	return 1 if $text =~ /(?<![a-z0-9])here(?![a-z0-9])/;
	return 0;
}

sub _data_plan_app_token {
	my ($value) = @_;
	return undef unless defined $value && !ref $value;
	my $t = lc "$value";
	$t =~ s/[^a-z0-9_-]+/_/g;
	$t =~ s/^_+|_+$//g;
	return length $t ? $t : undef;
}

# The Guide's own name comparison: lowercase, articles dropped, every
# non-letter/number removed. The appointment layer's aka rows are matched this
# way, so a taught word and the app's key compare as the same name.
sub _data_plan_name_norm {
	my ($text) = @_;
	return '' unless defined $text && !ref $text && length $text;
	my $norm = eval { &subs::guide_name_normalize($text) };
	return $norm if defined $norm && length $norm;
	my $s = lc "$text";
	$s =~ s/^\s*(?:the|my|a|an)\s+//;
	$s =~ s/[^\p{L}\p{N}]+//g;
	return $s;
}

# A real appointment/app name, in the house's own spelling, or undef. Membership
# is the appointment layer's `pos` setting (subs::appointment_names), so an app
# the house knows is one the timeline can hold; a word the Guide taught as its
# aka (or a taught alias) names the same app. An unknown word returns undef, so
# the caller leaves the question to the model instead of planning a filter that
# can only read zero rows.
sub _data_plan_app_resolve {
	my ($word) = @_;
	return undef unless defined $word && !ref $word && length $word;
	my $names = eval { &subs::appointment_names() };
	return undef unless ref $names eq 'HASH' && %{$names};
	my $key = eval { &subs::unformat_name($word) };
	$key = lc $word unless defined $key && length $key;
	return $key if $key && $names->{$key};
	my $norm = _data_plan_name_norm($word);
	return undef unless length $norm;
	foreach my $app ( sort keys %{$names} ) {
		next unless length $app;
		return $app if _data_plan_name_norm($app) eq $norm;
	}
	my $aka = eval { &subs::guide_aka_read() };
	if (ref $aka eq 'HASH') {
		foreach my $app ( sort keys %{$aka} ) {
			next unless $names->{$app};
			foreach my $token ( @{ $aka->{$app} || [] } ) {
				next unless defined $token && !ref $token && length $token;
				return $app if _data_plan_name_norm($token) eq $norm;
			}
		}
	}
	my $aliases = eval { &subs::guide_aliases_read() };
	if (ref $aliases eq 'HASH' && ref $aliases->{$norm} eq 'HASH') {
		my $app = $aliases->{$norm}{'app'} // '';
		return $app if length $app && $names->{$app};
	}
	# A spoken name can arrive in another spelling: speech-to-text heard
	# "anzupgo" as "Anzuko" or "ends up go". When no exact name, aka or alias
	# matched, compare phonetic keys over the appointment names. Only the one
	# closest sound wins; a tie stays unresolved so the Guide asks instead of
	# guessing.
	if (length($word) >= 4 && length($word) <= 120) {
		my (%sound, $best);
		foreach my $app ( sort keys %{$names} ) {
			next unless length $app;
			my @alias = ($app, &subs::format_name($app));
			push @alias, @{ $aka->{$app} || [] } if ref $aka eq 'HASH';
			my $sd;
			foreach my $alias (@alias) {
				next unless defined $alias && !ref $alias && length $alias;
				my $d = eval { &subs::guide_name_sounds($alias, $word) };
				next unless defined $d;
				$sd = $d if !defined $sd || $d < $sd;
			}
			next unless defined $sd;
			$sound{$app} = $sd;
			$best = $sd if !defined $best || $sd < $best;
		}
		if (defined $best) {
			my @top = grep { $sound{$_} == $best } sort keys %sound;
			return $top[0] if @top == 1;
		}
	}
	return undef;
}

# A real app named by an inflected word: the noun may be plural ("cigarettes"),
# a gerund ("vaping") or a past tense ("programmed"). Only a candidate that the
# appointment layer already knows is returned, so a guess never invents an app.
sub _data_plan_app_resolve_word {
	my ($word) = @_;
	return undef unless defined $word && !ref $word && length $word;
	my @cand = ($word);
	push @cand, $1 . 'y' if $word =~ /(.+)ies\z/;
	push @cand, $1      if $word =~ /(.+)es\z/;
	push @cand, $1      if $word =~ /(.+)s\z/;
	if ($word =~ /(.+)ing\z/) {
		my $base = $1;
		push @cand, $base, $base . 'e';
		push @cand, $1 if $base =~ /(.+)(.)\2\z/;
	}
	if ($word =~ /(.+)ed\z/) {
		my $base = $1;
		push @cand, $base, $base . 'e', $base . 'ing';
		push @cand, $1 if $base =~ /(.+)(.)\2\z/;
	}
	my %seen;
	foreach my $cand (@cand) {
		next unless defined $cand && length $cand;
		next if $seen{$cand}++;
		my $app = _data_plan_app_resolve($cand);
		return $app if defined $app && length $app;
	}
	return undef;
}

# The first content word in a phrase that names a real app, or undef. Used for
# the tail of a "last time …" question and for the earlier line of a follow-up,
# where the app is an ordinary noun rather than the word before "appointments".
sub _data_plan_app_from_text {
	my ($text) = @_;
	return undef unless defined $text && length $text;
	my %skip = (%DATA_PLAN_STOP, %DATA_PLAN_ANALYTICAL, %DATA_PLAN_WRITE);
	$skip{$_} = 1 for qw(long been doing did spend spent for);
	my @tokens = grep { length($_) > 1 && !$skip{$_} && $_ !~ /^\d+$/ } split ' ', $text;
	foreach my $token (@tokens) {
		my $app = _data_plan_app_resolve_word($token);
		return $app if defined $app && length $app;
	}
	return undef;
}

sub _data_plan_countish {
	my ($text) = @_;
	return 1 if $text =~ /(?<![a-z0-9])how\s+many(?![a-z0-9])/;
	return 1 if $text =~ /(?<![a-z0-9])count(?:s|ed|ing)?(?![a-z0-9])/;
	return 1 if $text =~ /(?<![a-z0-9])number\s+of(?![a-z0-9])/;
	return 0;
}

sub _data_plan_time_question {
	my ($text) = @_;
	return 1 if $text =~ /(?<![a-z0-9])how\s+long(?![a-z0-9])/;
	return 1 if $text =~ /(?<![a-z0-9])how\s+much\s+time(?![a-z0-9])/;
	return 1 if $text =~ /(?<![a-z0-9])total\s+time(?![a-z0-9])/;
	return 1 if $text =~ /(?<![a-z0-9])time\s+spent(?![a-z0-9])/;
	return 0;
}

sub _data_plan_appointments {
	my ($text, $from, $to, $window_app) = @_;
	my $cols = _data_plan_columns('appointments');
	return undef unless $cols->{'timestamp'};
	my $word = _data_plan_app_word($text);
	$word = $window_app if !defined $word && defined $window_app && _data_plan_this_app($text);
	my $app;
	if (defined $word && length $word) {
		$app = _data_plan_app_resolve($word);
		return undef unless defined $app && length $app;
	}
	my @filters;
	push @filters, { column => 'app', op => '=', value => $app }
		if defined $app && length $app && $cols->{'app'};
	my @group;
	push @group, 'app'
		if $cols->{'app'} && $text =~ /(?<![a-z0-9])(?:per|by|each)\s+app(?![a-z0-9])/;
	my %plan = (
		table  => 'appointments',
		metric => 'count',
		range  => { column => 'timestamp', from => $from, to => $to },
	);
	$plan{'filters'} = \@filters if @filters;
	$plan{'group'} = \@group if @group;
	return \%plan;
}

# The app a duration question names, if any. The shape is "how much time
# <app>", "how long <app>", "total time <app>" or "time spent <app>"; one
# content word is the app, two are ambiguous and leave the question to the
# model.
sub _data_plan_duration_app {
	my ($text) = @_;
	my $t = $text;
	$t =~ s/(?<![a-z0-9])how\s+long(?![a-z0-9])/ /;
	$t =~ s/(?<![a-z0-9])how\s+much\s+time(?![a-z0-9])/ /;
	$t =~ s/(?<![a-z0-9])total\s+time(?![a-z0-9])/ /;
	$t =~ s/(?<![a-z0-9])time\s+spent(?![a-z0-9])/ /;
	$t =~ s/(?<![a-z0-9])time(?![a-z0-9])/ /;
	my %skip = (%DATA_PLAN_STOP, %DATA_PLAN_ANALYTICAL);
	$skip{'spend'} = $skip{'spent'} = $skip{'doing'} = $skip{'did'} = 1;
	$skip{'been'} = $skip{'long'} = 1;
	my @tokens = grep { length($_) > 1 && !$skip{$_} && $_ !~ /^\d+$/ }
		split ' ', $t;
	return (undef, 1) if @tokens > 1;
	return (undef, 0) unless @tokens;
	return ($tokens[0], 0);
}

sub _data_plan_duration {
	my ($text, $from, $to, $window_app) = @_;
	my $cols = _data_plan_columns('appointments_daily');
	return undef unless $cols->{'day'} && $cols->{'total_ms'};
	my ($word, $ambiguous) = _data_plan_duration_app($text);
	return undef if $ambiguous;
	$word = $window_app if !defined $word && defined $window_app && _data_plan_this_app($text);
	my $app;
	if (defined $word && length $word) {
		$app = _data_plan_app_resolve_word($word);
		return undef unless defined $app && length $app;
		return undef unless $cols->{'app'};
	}
	# The rollup's day column is a date, not an instant: a running period's
	# exact millisecond bounds become the house-zone date they fall on.
	my $day_from = ($from =~ /^\d{10,}$/) ? _data_plan_date($from) : $from;
	my $day_to   = ($to   =~ /^\d{10,}$/) ? _data_plan_date($to)   : $to;
	$day_from = $from unless defined $day_from;
	$day_to = $to unless defined $day_to;
	my %plan = (
		table  => 'appointments_daily',
		metric => 'sum',
		column => 'total_ms',
		range  => { column => 'day', from => $day_from, to => $day_to },
	);
	$plan{'filters'} = [ { column => 'app', op => '=', value => $app } ]
		if defined $app && length $app;
	return \%plan;
}

# The session a steps question names: (app, unknown). `app` is the SESSION app
# when the question says "during/on my walk" or "per walk"; `unknown` is 1 when
# it names an activity the house records no session for ("during my swim"), or
# two different ones, so the caller refuses rather than counting the whole day's
# readings as if they were the activity. A bare "I walked" names no session
# phrase and stays the daily total.
sub _data_plan_steps_session {
	my ($text) = @_;
	my (%found, $unknown);
	# "<prep> [my/our/the/a] <word>": during my walk, on a drive, in the walk.
	while ($text =~ /(?<![a-z0-9])(?:during|on|in|from|for|across|around)\s+(?:(my|our|your|the|a|an)\s+)?([a-z][a-z0-9_-]{1,})(?![a-z0-9])/g) {
		my ($det, $word) = ($1, $2);
		next if $DATA_PLAN_STOP{$word} || $DATA_PLAN_ANALYTICAL{$word};
		my $app = $DATA_PLAN_SESSION_WORD{$word};
		if (defined $app) {
			$found{$app} = 1;
			next;
		}
		# Only a possessive names an activity ("during my swim"); "during the
		# day" is a period and stays the daily total.
		next if $DATA_PLAN_STEPS_TIME{$word};
		$unknown = 1 if defined $det && $det =~ /^(?:my|our|your)$/;
	}
	# "per walk", "each drive", "every walk": a per-session rate. "a day" and
	# "a week" are periods, and an article before an unknown noun is not enough
	# to call it an activity, so only a known session word counts there.
	while ($text =~ /(?<![a-z0-9])(per|each|every|a|an)\s+([a-z][a-z0-9_-]{1,})(?![a-z0-9])/g) {
		my ($quant, $word) = ($1, $2);
		next if $DATA_PLAN_STOP{$word} || $DATA_PLAN_ANALYTICAL{$word};
		my $app = $DATA_PLAN_SESSION_WORD{$word};
		if (defined $app) {
			$found{$app} = 1;
			next;
		}
		next if $quant =~ /^(?:a|an)$/;
		next if $DATA_PLAN_STEPS_TIME{$word};
		$unknown = 1 unless %found;
	}
	my @apps = sort keys %found;
	return (undef, 1) if @apps > 1;
	return ($apps[0], 0) if @apps == 1;
	return (undef, 1) if $unknown;
	return (undef, 0);
}

# A steps question reads the person's step readings. The PERSON owns the
# readings; a walk or a drive is an ACTIVITY SESSION (appointments pos='action'
# with a stop), a time window, not the owner. "steps during my walk" therefore
# reads the `steps_per_session` view (database/schema.sql), which rolls up the
# readings inside a walk session and estimates a walk with no reading from the
# same activity's measured rate (steps_best), while "steps today" reads
# `steps_daily`, the whole person's day with walking around the house included.
# The activity word resolves to the SESSION app, never to the reading's own app.
# An average word ("on average", "a day", "per day") asks for the mean of a day's
# or a session's total; a count word asks for the period's total. The views are the catalog's
# spelling: without them (an older install that has not run the migration)
# nothing is planned and the model or the typed engine's own refusal takes the
# turn. `from`/`to` are the period's bounds, or empty for a question that names
# no period.
sub _data_plan_steps {
	my ($text, $from, $to) = @_;
	return undef unless defined $text && length $text;
	return undef unless $text =~ /(?<![a-z0-9])steps?(?![a-z0-9])/;

	my ($session_app, $unknown_activity) = _data_plan_steps_session($text);
	return undef if $unknown_activity;
	my $table = defined $session_app ? 'steps_per_session' : 'steps_daily';
	my $cols = _data_plan_columns($table);
	# A session question reads steps_best: the measured steps when the session
	# has readings, otherwise the estimate from the same activity's measured
	# rate. A view that predates the estimate still answers from measured `steps`;
	# with neither column there is no source and the model takes the turn.
	my $column = 'steps';
	if (defined $session_app) {
		return undef unless $cols->{'session_app'} && $cols->{'session_day'};
		if ($cols->{'steps_best'}) {
			$column = 'steps_best';
		}
		elsif (!$cols->{'steps'}) {
			return undef;
		}
	}
	else {
		return undef unless $cols->{'day'} && $cols->{'steps'};
	}

	my $average = $text =~ /(?<![a-z0-9])(?:average|avg|mean)(?:d|s)?(?![a-z0-9])/
		|| $text =~ /(?<![a-z0-9])(?:a|per|each|every)\s+day(?![a-z0-9])/
		|| $text =~ /(?<![a-z0-9])daily(?![a-z0-9])/;
	my $total = $text =~ /(?<![a-z0-9])(?:how\s+many|count|counts|counted|number|total|sum)(?![a-z0-9])/;
	my $metric = $average ? 'avg' : $total ? 'sum' : undef;
	return undef unless defined $metric;
	# A bare "how many steps ..." with no period may be a how-to question
	# ("how many steps are in this process"), not a step count. A total therefore
	# needs a named period; an average word is unambiguous and may cover every
	# recorded day or session.
	return undef if $metric eq 'sum'
		&& !(defined $from && defined $to && length "$from" && length "$to");
	my %plan = (
		table  => $table,
		metric => $metric,
		column => $column,
	);
	$plan{'filters'} = [ { column => 'session_app', op => '=', value => $session_app } ]
		if defined $session_app;
	# The view's day column is a date, not an instant: a running period's exact
	# millisecond bounds become the house-zone date they fall on, as the daily
	# duration read does. A session question applies the period to the session's
	# own start day, consistently with the daily read.
	if (defined $from && defined $to && !ref $from && !ref $to
		&& length "$from" && length "$to") {
		my $day_from = ($from =~ /^\d{10,}$/) ? _data_plan_date($from) : $from;
		my $day_to   = ($to   =~ /^\d{10,}$/) ? _data_plan_date($to)   : $to;
		$day_from = $from unless defined $day_from;
		$day_to = $to unless defined $day_to;
		$plan{'range'} = {
			column => defined $session_app ? 'session_day' : 'day',
			from   => "$day_from",
			to     => "$day_to",
		};
	}
	return \%plan;
}

# The app filter a plan carries, if any.
sub _data_plan_plan_app {
	my ($plan) = @_;
	return undef unless ref $plan eq 'HASH' && ref $plan->{'filters'} eq 'ARRAY';
	foreach my $filter ( @{ $plan->{'filters'} } ) {
		next unless ref $filter eq 'HASH';
		return $filter->{'value'} if ($filter->{'column'} // '') eq 'app';
	}
	return undef;
}

# Milliseconds as the house says a span: "Xh Ym" (a whole number of hours
# always shows, so "1h 0m" is honest about the unit).
sub _data_plan_duration_text {
	my ($ms) = @_;
	return '0h 0m' unless defined $ms && $ms =~ /^-?\d+(?:\.\d+)?$/;
	my $secs = int(abs($ms) / 1000);
	my $h = int($secs / 3600);
	my $m = int(($secs % 3600) / 60);
	return ($ms < 0 ? '-' : '') . $h . 'h ' . $m . 'm';
}

# Run a summed-duration plan and say the span. The whole-day path reads the
# daily rollup; the since-event path reads the raw log. A missing table, an
# unknown app or a failed read returns undef so the model takes the turn.
sub _data_plan_duration_say {
	my ($plan, $phrase) = @_;
	return undef unless ref $plan eq 'HASH';
	my $r = eval { &subs::data_query_run($plan) };
	return undef unless ref $r eq 'HASH' && $r->{'ok'};
	my $rows = ref $r->{'rows'} eq 'ARRAY' ? $r->{'rows'} : [];
	return undef unless @{$rows} && ref $rows->[0] eq 'HASH';
	my $column = ($plan->{'metric'} // '') eq 'duration' ? 'duration_ms' : 'sum_total_ms';
	my $ms = $rows->[0]{$column};
	return undef unless defined $ms && $ms =~ /^-?\d+(?:\.\d+)?$/;
	my $app = _data_plan_plan_app($plan);
	my $span = _data_plan_duration_text($ms);
	my $tail = (defined $phrase && length $phrase) ? " $phrase" : '';
	my $text = (defined $app && length $app)
		? "You spent $span on $app$tail."
		: "You spent $span$tail.";
	return { action => 'say', text => $text, final => 1 };
}

# The latest raw appointment for an app at or before now. It anchors a "since
# dinner" span; an app with no past row has no anchor and the question is left
# to the model.
sub _data_plan_latest_app_ts {
	my ($app) = @_;
	return undef unless defined $app && length $app;
	my $cols = _data_plan_columns('appointments');
	return undef unless $cols->{'app'} && $cols->{'timestamp'};
	my $now = eval { &subs::rightNow() };
	$now = time * 1000 unless defined $now && $now =~ /^\d+$/;
	my $plan = {
		table   => 'appointments',
		metric  => 'rows',
		filters => [ { column => 'app', op => '=', value => $app } ],
		range   => { column => 'timestamp', to => $now },
		order   => { column => 'timestamp', dir => 'desc' },
		limit   => 1,
	};
	my $r = eval { &subs::data_query_run($plan) };
	return undef unless ref $r eq 'HASH' && $r->{'ok'};
	my $rows = ref $r->{'rows'} eq 'ARRAY' ? $r->{'rows'} : [];
	return undef unless @{$rows} && ref $rows->[0] eq 'HASH';
	my $ts = $rows->[0]{'timestamp'};
	return undef unless defined $ts && $ts =~ /^\d+$/;
	return $ts;
}

sub _data_plan_latest_app_stop {
	my ($app) = @_;
	return undef unless defined $app && length $app;
	my $cols = _data_plan_columns('appointments');
	return undef unless $cols->{'app'} && $cols->{'timestamp'} && $cols->{'stop_timestamp'};
	my $now = eval { &subs::rightNow() };
	$now = time * 1000 unless defined $now && $now =~ /^\d+$/;
	my $plan = {
		table   => 'appointments',
		metric  => 'rows',
		filters => [ { column => 'app', op => '=', value => $app } ],
		range   => { column => 'timestamp', to => $now },
		order   => { column => 'timestamp', dir => 'desc' },
		limit   => 1,
	};
	my $r = eval { &subs::data_query_run($plan) };
	return undef unless ref $r eq 'HASH' && $r->{'ok'};
	my $rows = ref $r->{'rows'} eq 'ARRAY' ? $r->{'rows'} : [];
	return undef unless @{$rows} && ref $rows->[0] eq 'HASH';
	my $stop = $rows->[0]{'stop_timestamp'};
	return undef unless defined $stop && $stop =~ /^\d+$/ && $stop > 0 && $stop <= $now;
	return $stop;
}

# The instant the person got up: the latest stop of the sleep or laydown app
# when the house records one, otherwise the first activity today. It anchors
# "since waking up" / "since I got up", which name no single app.
sub _data_plan_wake_anchor {
	foreach my $word (qw(sleep laydown)) {
		my $app = _data_plan_app_resolve_word($word);
		next unless defined $app && length $app;
		my $stop = _data_plan_latest_app_stop($app);
		return $stop if defined $stop;
	}
	my $cols = _data_plan_columns('appointments');
	return undef unless $cols->{'timestamp'};
	my ($from) = _data_plan_period_range('today');
	return undef unless defined $from;
	my $plan = {
		table   => 'appointments',
		metric  => 'rows',
		range   => { column => 'timestamp', from => $from },
		order   => { column => 'timestamp', dir => 'asc' },
		limit   => 1,
	};
	my $r = eval { &subs::data_query_run($plan) };
	return undef unless ref $r eq 'HASH' && $r->{'ok'};
	my $rows = ref $r->{'rows'} eq 'ARRAY' ? $r->{'rows'} : [];
	return undef unless @{$rows} && ref $rows->[0] eq 'HASH';
	my $ts = $rows->[0]{'timestamp'};
	return (defined $ts && $ts =~ /^\d+$/) ? $ts : undef;
}

# "how long have I spent <with/on/doing> <app> since <event>" - the event names
# an app whose latest row is the anchor, and the raw log's own spans (timestamp
# to stop_timestamp) sum from that instant to now for the target app.

require "$help_parts_dir/help/code_01_runtime.pl";
require "$help_parts_dir/help/code_02_runtime.pl";

1;
