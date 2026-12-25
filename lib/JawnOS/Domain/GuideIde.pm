package subs;

# The Guide's IDE answers: the IDE panel's own remembered record - which
# surface the window is on (Files or Agent mode), the folder the tree is
# rooted in, the files the panel has open and the one marked active, the
# folded tree's unfolded folders, every file the panel remembers (open or
# closed), and counts. Read-only and bounded.
#
# Sources are the same stored sources the panel reads, read directly and
# never through a Manager sub (t/49): the `settings` rows for app `ide`
# that `ide_opener`/`settings_grabber` reads - folder_selector (the tree's
# root), open_tabs (a JSON map of path => {status: open|closed}, written
# by /manager/ide/file_open and file_close), active_tab (the path the next
# open restores), open_folders (a JSON array of unfolded paths, written by
# folder_toggle), view (list|editor) and mode (files|agent). A file whose
# stored path ends .enc is named as sealed; its bytes are never read.
#
# There is deliberately no file-content source here: the open editor's
# buffer and its unsaved drafts live in the browser (IndexedDB), and the
# panel's settings/cache hold no copy of a file's text. So the excerpt,
# saved-versus-unsaved and editor-settings modes decline with their
# reasons instead of reading a file, and the tree's children decline
# because the panel lists them live from disk rather than storing them.
# The coding conversations/threads, the terminal, Office documents and
# Notes stay their own lanes.
#
# Writing stays with the staged ide save action through
# help::ide_intent_plan; this module never saves, creates, closes or
# deletes anything and never reads file content.

use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';

use Mojo::JSON qw(decode_json);

sub _guide_ide_clean {
	my ($v) = @_;
	$v = '' unless defined $v && !ref $v;
	$v =~ s/^\s+|\s+$//g;
	return $v;
}

sub _guide_ide_num {
	my ($v) = @_;
	return undef unless defined $v && !ref $v && "$v" =~ /^-?[0-9]+$/;
	return 0 + $v;
}

sub _guide_ide_decode_hash {
	my ($raw) = @_;
	return {} unless defined $raw && !ref $raw && length $raw;
	my $hash = eval { decode_json($raw) };
	return ref $hash eq 'HASH' ? $hash : {};
}

sub _guide_ide_decode_list {
	my ($raw) = @_;
	return [] unless defined $raw && !ref $raw && length $raw;
	my $list = eval { decode_json($raw) };
	return ref $list eq 'ARRAY' ? $list : [];
}

# The panel's settings for this app, from the same settings table
# settings_grabber reads for ide_opener. A missing row is an empty hash,
# never an error: a panel that has stored nothing has nothing open.
sub _guide_ide_settings {
	my $settings = eval { &subs::settings_grabber({ app => 'ide' }) };
	return ref $settings eq 'HASH' ? $settings : {};
}

sub _guide_ide_name {
	my ($path) = @_;
	my $text = _guide_ide_clean($path);
	return '' unless length $text;
	$text =~ s{/+$}{};
	my @parts = split m{/}, $text;
	my $name = @parts ? $parts[-1] : $text;
	$name = $text unless length $name;
	$name = substr($name, 0, 80) if length($name) > 80;
	return $name;
}

# A stored path as the person reads it: the home prefix becomes a ~.
sub _guide_ide_path_label {
	my ($path) = @_;
	my $text = _guide_ide_clean($path);
	return '' unless length $text;
	my $home = eval { &subs::home('~') };
	$home = _guide_ide_clean($home);
	$text = '~' . substr($text, length $home) if length $home && index($text, $home) == 0;
	$text = substr($text, 0, 120) if length($text) > 120;
	return $text;
}

sub _guide_ide_root {
	my ($settings) = @_;
	$settings = {} unless ref $settings eq 'HASH';
	my $root = _guide_ide_clean($settings->{'folder_selector'});
	return 'the jawnos repo' if !length $root || $root eq '.' || $root eq './' || $root eq 'jawnos';
	return _guide_ide_path_label($root);
}

sub _guide_ide_mode {
	my ($settings) = @_;
	$settings = {} unless ref $settings eq 'HASH';
	my $mode = _guide_ide_clean($settings->{'mode'});
	return $mode if $mode eq 'agent' || $mode eq 'claims' || $mode eq 'land';
	return 'files';
}

sub _guide_ide_view {
	my ($settings) = @_;
	$settings = {} unless ref $settings eq 'HASH';
	return (_guide_ide_clean($settings->{'view'}) eq 'editor') ? 'editor' : 'list';
}

# Every file the panel remembers, open or closed, with the one the panel
# marks active among the open ones. open_tabs is the record file_open and
# file_close write; a missing or unreadable value is an empty record.
sub _guide_ide_tabs {
	my $settings = _guide_ide_settings();
	my $raw = _guide_ide_decode_hash($settings->{'open_tabs'});
	my $active_path = _guide_ide_clean($settings->{'active_tab'});
	my @tabs;
	foreach my $path (keys %{$raw}) {
		my $clean_path = _guide_ide_clean($path);
		next unless length $clean_path;
		my $rec = ref $raw->{$path} eq 'HASH' ? $raw->{$path} : {};
		my $open = (_guide_ide_clean($rec->{'status'}) eq 'open') ? 1 : 0;
		push @tabs, {
			path => $clean_path,
			name => _guide_ide_name($clean_path),
			open => $open,
			sealed => ($clean_path =~ /\.enc$/i ? 1 : 0),
			active => ($open && length($active_path) && $clean_path eq $active_path) ? 1 : 0,
		};
	}
	@tabs = sort {
		($b->{'open'} <=> $a->{'open'})
			|| lc($a->{'name'}) cmp lc($b->{'name'})
			|| $a->{'path'} cmp $b->{'path'}
	} @tabs;
	return \@tabs;
}

sub _guide_ide_open_tabs {
	my ($tabs) = @_;
	$tabs = [] unless ref $tabs eq 'ARRAY';
	return [ grep { $_->{'open'} } @{$tabs} ];
}

sub _guide_ide_active_tab {
	my ($tabs) = @_;
	$tabs = [] unless ref $tabs eq 'ARRAY';
	my ($active) = grep { $_->{'active'} } @{$tabs};
	return $active;
}

sub _guide_ide_unfolded {
	my $settings = _guide_ide_settings();
	my $raw = _guide_ide_decode_list($settings->{'open_folders'});
	my @folders;
	my %seen;
	foreach my $path (@{$raw}) {
		next unless defined $path && !ref $path;
		my $clean = _guide_ide_clean($path);
		next unless length $clean;
		next if $seen{$clean}++;
		push @folders, { path => $clean, name => _guide_ide_name($clean) };
	}
	@folders = sort { lc($a->{'path'}) cmp lc($b->{'path'}) } @folders;
	return \@folders;
}

sub _guide_ide_tab_line {
	my ($tab) = @_;
	my $text = "'" . $tab->{'name'} . "'";
	$text .= ' (sealed)' if $tab->{'sealed'};
	$text .= ' (active)' if $tab->{'active'};
	return $text;
}

# Name matching over the panel's remembered files, narrowed to what
# settles safely: an exact stored path or file name wins, else every
# meaningful word of the ask must appear in the path, else one shared
# fragment. Several loose hits are ambiguous and settle nothing.
sub _guide_ide_find {
	my ($tabs, $want) = @_;
	$want = _guide_ide_clean($want);
	return (undef, 'none') unless length $want;
	$tabs = [] unless ref $tabs eq 'ARRAY';
	my $needle = lc $want;
	$needle =~ s{^['"]|['"]$}{}g;
	$needle =~ s{^~}{};
	$needle =~ s{^\./}{};

	my @exact = grep {
		lc($_->{'path'}) eq $needle
			|| lc($_->{'name'}) eq $needle
	} @{$tabs};
	return ($exact[0], 'exact') if @exact == 1;
	return (undef, 'ambiguous') if @exact > 1;
	# One character is not a name: only an exact match may settle it.
	return (undef, 'none') if length($needle) < 2;

	my %generic = map { $_ => 1 } qw(the a an my our this that file files tab tabs open
		ide editor window panel current);
	my @tokens = grep { length && !$generic{$_} } split /[\s\/]+/, $needle;
	@tokens = ($needle) unless @tokens;
	my @hits;
	foreach my $tab (@{$tabs}) {
		my $hay = lc $tab->{'path'};
		my $all = 1;
		foreach my $token (@tokens) {
			$all = 0 unless index($hay, $token) >= 0;
		}
		push @hits, $tab if $all;
	}
	return ($hits[0], 'loose') if @hits == 1;
	return (undef, 'ambiguous') if @hits > 1;

	if (length($needle) >= 3) {
		my @frag = grep { index(lc($_->{'path'}), $needle) >= 0 } @{$tabs};
		return ($frag[0], 'loose') if @frag == 1;
		return (undef, 'ambiguous') if @frag > 1;
	}
	return (undef, 'none');
}

sub _guide_ide_dropped {
	my ($mode) = @_;
	my %reason = (
		content => 'I have no copy of the editor\'s text: the open buffer lives in this browser, not in the panel\'s stored record, and I will not read a file\'s words. The tabs answer names what is open.',
		excerpt => 'I have no copy of the editor\'s text: the open buffer lives in this browser, not in the panel\'s stored record, and I will not read a file\'s words. The tabs answer names what is open.',
		buffer => 'I have no copy of the editor\'s text: the open buffer lives in this browser, not in the panel\'s stored record, and I will not read a file\'s words. The tabs answer names what is open.',
		text => 'I have no copy of the editor\'s text: the open buffer lives in this browser, not in the panel\'s stored record, and I will not read a file\'s words. The tabs answer names what is open.',
		file_content => 'I have no copy of the editor\'s text: the open buffer lives in this browser, not in the panel\'s stored record, and I will not read a file\'s words. The tabs answer names what is open.',
		unsaved => 'The IDE panel does not track saved-versus-unsaved on the server: its draft is kept in this browser, and the file on disk is what Save wrote. I cannot say whether the open file has unsaved words.',
		saved => 'The IDE panel does not track saved-versus-unsaved on the server: its draft is kept in this browser, and the file on disk is what Save wrote. I cannot say whether the open file has unsaved words.',
		dirty => 'The IDE panel does not track saved-versus-unsaved on the server: its draft is kept in this browser, and the file on disk is what Save wrote. I cannot say whether the open file has unsaved words.',
		modified => 'The IDE panel does not track saved-versus-unsaved on the server: its draft is kept in this browser, and the file on disk is what Save wrote. I cannot say whether the open file has unsaved words.',
		settings => 'The IDE has no stored editor setting for theme, wrapping or font: its colours follow the house theme, and its editor does not wrap. What it does remember is the root folder, the open tabs and the pane.',
		theme => 'The IDE has no stored editor setting for theme, wrapping or font: its colours follow the house theme, and its editor does not wrap. What it does remember is the root folder, the open tabs and the pane.',
		wrap => 'The IDE has no stored editor setting for theme, wrapping or font: its colours follow the house theme, and its editor does not wrap. What it does remember is the root folder, the open tabs and the pane.',
		font => 'The IDE has no stored editor setting for theme, wrapping or font: its colours follow the house theme, and its editor does not wrap. What it does remember is the root folder, the open tabs and the pane.',
		tree => 'The tree\'s children are listed live from disk by the panel and are not stored: I know the root folder and the folders you have unfolded, not what each one holds.',
		children => 'The tree\'s children are listed live from disk by the panel and are not stored: I know the root folder and the folders you have unfolded, not what each one holds.',
		agent => 'Coding conversations, threads, turns and runs belong to the Coding agent, not the IDE\'s stored record. The IDE answer covers the Files side: its root, open tabs and unfolded folders.',
		thread => 'Coding conversations, threads, turns and runs belong to the Coding agent, not the IDE\'s stored record. The IDE answer covers the Files side: its root, open tabs and unfolded folders.',
		conversation => 'Coding conversations, threads, turns and runs belong to the Coding agent, not the IDE\'s stored record. The IDE answer covers the Files side: its root, open tabs and unfolded folders.',
		terminal => 'The Terminal app owns shells and commands; the IDE\'s stored record holds no terminal.',
		shell => 'The Terminal app owns shells and commands; the IDE\'s stored record holds no terminal.',
		office => 'Office documents open read-only in Office; the IDE\'s text record does not hold them. Ask Office for its documents.',
		document => 'Office documents open read-only in Office; the IDE\'s text record does not hold them. Ask Office for its documents.',
		notes => 'Notes belongs to the Notes app, not the IDE\'s open-file record.',
	);
	return $reason{$mode};
}

# Answer one IDE question. $args: mode (status, tabs, tab, active, folders,
# recent, counts), name/file, q/search, count, timestamp. Returns
# {ok, speech} or {ok => 0, error}. Read-only: nothing here opens, saves,
# closes or reads a file.
sub guide_ide_answer {
	my ($args) = @_;
	$args = {} unless ref $args eq 'HASH';

	my $mode = lc _guide_ide_clean($args->{'mode'});
	$mode =~ s/\s+/_/g;
	$mode = 'status' unless length $mode;
	$mode = 'status' if $mode eq 'summary' || $mode eq 'overview' || $mode eq 'state';
	$mode = 'tabs' if $mode eq 'open' || $mode eq 'open_files' || $mode eq 'open_tabs' || $mode eq 'list' || $mode eq 'files';
	$mode = 'tab' if $mode eq 'file' || $mode eq 'open_file' || $mode eq 'one';
	$mode = 'active' if $mode eq 'current' || $mode eq 'active_file' || $mode eq 'active_tab';
	$mode = 'folders' if $mode eq 'folder' || $mode eq 'unfolded' || $mode eq 'roots' || $mode eq 'root';
	$mode = 'recent' if $mode eq 'remembered' || $mode eq 'opened' || $mode eq 'recent_files' || $mode eq 'history_files';
	$mode = 'counts' if $mode eq 'count';

	my $dropped = _guide_ide_dropped($mode);
	return { ok => 0, error => $dropped } if defined $dropped;

	my %known = map { $_ => 1 } qw(status tabs tab active folders recent counts);
	return { ok => 0, error => 'I could not read that IDE question.' } unless $known{$mode};

	my $count = _guide_ide_num($args->{'count'});
	$count = 10 unless defined $count && $count >= 1;
	$count = 20 if $count > 20;
	$count = int($count);

	my $settings = _guide_ide_settings();
	my $tabs = _guide_ide_tabs();
	my $open = _guide_ide_open_tabs($tabs);
	my $active = _guide_ide_active_tab($tabs);
	my $want = _guide_ide_clean($args->{'name'} // $args->{'file'} // $args->{'q'} // $args->{'search'} // '');

	if ($mode eq 'tab') {
		return { ok => 0, error => 'Name a file to read.' } unless length $want;
		my ($pick, $how) = _guide_ide_find($tabs, $want);
		return { ok => 0, error => 'That name matches more than one remembered file, so I will not guess which one you mean.' } if ($how // '') eq 'ambiguous';
		return { ok => 1, speech => 'No file the IDE knows matches ' . $want . '.' } unless $pick;
		my $name = "'" . $pick->{'name'} . "'";
		unless ($pick->{'open'}) {
			my $text = $name . ' is not open in the IDE; the panel remembers it as closed.';
			$text .= ' It is sealed.' if $pick->{'sealed'};
			return { ok => 1, speech => $text };
		}
		my $text = $name . ' is open in the IDE';
		$text .= ' (the active tab)' if $pick->{'active'};
		$text .= ', at ' . _guide_ide_path_label($pick->{'path'}) . '.';
		$text .= ' It is sealed.' if $pick->{'sealed'};
		return { ok => 1, speech => $text };
	}

	if ($mode eq 'active') {
		return { ok => 1, speech => 'The active IDE tab is \'' . $active->{'name'} . '\'' . ($active->{'sealed'} ? ', and it is sealed' : '') . '.' } if $active;
		my $marked = _guide_ide_clean($settings->{'active_tab'});
		return { ok => 1, speech => 'No open IDE file is marked active' . (length $marked ? '; the last active tab, ' . _guide_ide_name($marked) . ', is closed.' : '.') };
	}

	if ($mode eq 'counts') {
		my $unfolded = _guide_ide_unfolded();
		my $speech = scalar(@{$open}) . ' file' . (@{$open} == 1 ? '' : 's') . ' open'
			. ', ' . scalar(@{$tabs}) . ' remembered'
			. ' and ' . scalar(@{$unfolded}) . ' folder' . (@{$unfolded} == 1 ? '' : 's') . ' unfolded in the IDE.';
		return { ok => 1, speech => $speech };
	}

	if ($mode eq 'tabs') {
		return { ok => 1, speech => 'No files are open in the IDE.' . (@{$tabs} ? ' It remembers ' . scalar(@{$tabs}) . ' closed file' . (@{$tabs} == 1 ? '' : 's') . '.' : '') } unless @{$open};
		my @shown = @{$open}[0 .. (@{$open} < $count ? $#{$open} : $count - 1)];
		my $speech = 'Open in the IDE (' . scalar(@{$open}) . '): ' . join(', ', map { _guide_ide_tab_line($_) } @shown);
		$speech .= '; and ' . (@{$open} - $count) . ' more' if @{$open} > $count;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'folders') {
		my $unfolded = _guide_ide_unfolded();
		my $root = _guide_ide_root($settings);
		return { ok => 1, speech => 'The IDE tree is rooted at ' . $root . '; no folders are unfolded.' } unless @{$unfolded};
		my @shown = @{$unfolded}[0 .. (@{$unfolded} < $count ? $#{$unfolded} : $count - 1)];
		my $speech = 'The IDE tree is rooted at ' . $root . '; unfolded: '
			. join(', ', map { _guide_ide_path_label($_->{'path'}) } @shown);
		$speech .= '; and ' . (@{$unfolded} - $count) . ' more' if @{$unfolded} > $count;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'recent') {
		return { ok => 1, speech => 'The IDE has not opened a file yet.' } unless @{$tabs};
		my @shown = @{$tabs}[0 .. (@{$tabs} < $count ? $#{$tabs} : $count - 1)];
		my $speech = 'Files the IDE remembers (' . scalar(@{$tabs}) . '): '
			. join(', ', map {
				my @bits = ($_->{'open'} ? 'open' : 'closed');
				push @bits, 'active' if $_->{'active'};
				push @bits, 'sealed' if $_->{'sealed'};
				"'" . $_->{'name'} . "' (" . join(', ', @bits) . ')';
			} @shown);
		$speech .= '; and ' . (@{$tabs} - $count) . ' more' if @{$tabs} > $count;
		return { ok => 1, speech => $speech . '.' };
	}

	# status: the remembered window, not the editor's words.
	my %mode_word = (
		agent  => 'Agent mode (the coding conversation rail)',
		claims => 'Claims mode (the claim board)',
		land   => 'Land mode (the landing queue)',
		files  => 'Files mode',
	);
	my $ide_mode = _guide_ide_mode($settings);
	my $mode_word = $mode_word{$ide_mode} || 'Files mode';
	my @parts = ($mode_word, 'working in ' . _guide_ide_root($settings));
	push @parts, 'showing the ' . (_guide_ide_view($settings) eq 'editor' ? 'editor' : 'file list')
		if $ide_mode eq 'files';
	if (@{$open}) {
		my $line = scalar(@{$open}) . ' file' . (@{$open} == 1 ? '' : 's') . ' open';
		$line .= ' (' . $active->{'name'} . ' active)' if $active;
		push @parts, $line;
	}
	else {
		push @parts, 'no files open';
	}
	my $unfolded = _guide_ide_unfolded();
	push @parts, @{$unfolded}
		? scalar(@{$unfolded}) . ' folder' . (@{$unfolded} == 1 ? '' : 's') . ' unfolded'
		: 'no folders unfolded';
	push @parts, 'remembered record only, not the editor\'s text';
	return { ok => 1, speech => 'IDE: ' . join('; ', @parts) . '.' };
}

1;
