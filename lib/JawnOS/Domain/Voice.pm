package JawnOS::Domain::Voice;

# The desktop wake listener's settings and its one small state file.
#
# The listener itself is the desktop's normal user process
# (desktop/jawnos-voice-daemon); this module does not own audio or duplicate
# it. It reads the same `voice.json` the listener watches, reads the
# `voice-state.json` the listener writes, and starts/stops the service through
# the desktop's own `jawnosctl` or its systemd --user unit. That keeps the
# Sound app and the taskbar useful over SSH (where there is no browser mic) and
# keeps one process in charge of the microphone.
#
# `input` may be a PipeWire/PulseAudio source name, an ALSA device, empty for
# the machine's default, or `engine`, which follows the audio engine's patched
# input node (the `plan.inputs` entry its status reports).

use strict;
use warnings;

use JSON::PP ();
use File::Path qw(make_path);
use File::Basename qw(dirname);
use File::Spec;
use POSIX ();

use JawnOS::Platform::Paths ();

my @MODES = (
	{ value => 'off',      label => 'Off' },
	{ value => 'hey_jawn', label => 'Hey Jawn' },
	{ value => 'jawn_do',  label => 'Jawn Do' },
	{ value => 'vad',      label => 'Any speech' },
);

my %MODE_LABEL = map { $_->{'value'} => $_->{'label'} } @MODES;

my %PREFERENCES = (auto => 1, prefer => 1, avoid => 1);

my %DEFAULTS = (
	enabled              => 0,
	mode                 => 'hey_jawn',
	cutoff               => undef,
	input                => '',
	speak                => 1,
	voice                => '',
	follow_up            => 1,
	follow_up_seconds    => 8,
	duck                 => 1,
	duck_percent         => 10,
	filter_machine       => 1,
	only_me              => 0,
	chime                => 1,
	preference           => 'auto',
	silence_ms           => 1000,
	max_utterance_ms     => 12000,
	conversation_minutes => 5,
	notify               => 1,
);

sub voice_settings_path {
	return File::Spec->catfile(JawnOS::Platform::Paths::config_dir(), 'voice.json');
}

sub voice_state_path {
	return File::Spec->catfile(JawnOS::Platform::Paths::state_dir(), 'voice-state.json');
}

sub voice_widget_pid_path {
	return File::Spec->catfile(JawnOS::Platform::Paths::state_dir(), 'voice-widget.pid');
}

sub voice_surface_path {
	return File::Spec->catfile(JawnOS::Platform::Paths::state_dir(), 'thejawn-companion-surface');
}

sub voice_widget_pid {
	my $path = voice_widget_pid_path();
	return 0 unless -f $path;
	my $pid = 0;
	eval {
		open my $fh, '<:raw', $path or die "$!\n";
		local $/;
		my $text = <$fh>;
		close $fh;
		$pid = int($text || 0);
	};
	return $pid > 0 ? $pid : 0;
}

# Where this machine shows Jawn: the in-page WebUI companion, the native
# desktop overlay, or adaptive - the page while its window is in front and
# the native overlay whenever it is not. The state file is what the desktop
# app reads before it starts the overlay; the settings row is what the page
# and menu read.
sub voice_surface {
	my $value = eval {
		&subs::setting_grabber({ app => 'health', setting => 'thejawn_companion_surface' });
	};
	return $value if defined $value && !ref $value
		&& ($value eq 'webui' || $value eq 'adaptive');
	return 'desktop';
}

sub voice_surface_mark {
	my ($surface) = @_;
	my $value = 'desktop';
	$value = $surface if defined $surface && !ref $surface
		&& ($surface eq 'webui' || $surface eq 'adaptive');
	my $path = voice_surface_path();
	eval { make_path(dirname($path)); 1 };
	my $tmp = $path . '.tmp';
	my $ok = eval {
		open my $fh, '>:raw', $tmp or die "$!\n";
		print {$fh} "$value\n";
		close $fh;
		chmod 0600, $tmp;
		rename $tmp, $path;
	};
	return $ok ? 1 : 0;
}

sub _widget_unit {
	my $xdg = $ENV{'XDG_CONFIG_HOME'};
	my $home = JawnOS::Platform::Paths::home();
	my $base = defined $xdg && length $xdg ? $xdg
		: (defined $home && length $home ? File::Spec->catdir($home, '.config') : '.config');
	return File::Spec->catfile($base, 'systemd', 'user', 'jawnos-voice-widget.service');
}

sub _widget_cli {
	my $cli = _voice_cli();
	my @dirs;
	push @dirs, dirname($cli) if length $cli;
	my $tree = JawnOS::Platform::Paths::tree_dir();
	push @dirs, File::Spec->catdir($tree, 'desktop') if defined $tree && length $tree;
	my $home = JawnOS::Platform::Paths::home();
	push @dirs, File::Spec->catdir($home, '.local', 'share', 'jawnos', 'desktop')
		if defined $home && length $home;
	for my $dir (@dirs) {
		my $path = File::Spec->catfile($dir, 'jawnos-voice-widget');
		return $path if -x $path;
	}
	return '';
}

sub _desktop_app_pid {
	my $path = File::Spec->catfile(JawnOS::Platform::Paths::state_dir(), 'desktop-app.pid');
	return 0 unless -f $path;
	my $pid = 0;
	eval {
		open my $fh, '<:raw', $path or die "$!\n";
		local $/;
		$pid = int(<$fh> || 0);
		close $fh;
	};
	return ($pid > 0 && kill 0, $pid) ? $pid : 0;
}

sub voice_widget_stop {
	if (-f _widget_unit()) {
		_run(8, 'systemctl', '--user', 'stop', 'jawnos-voice-widget.service');
	}
	my $pid = voice_widget_pid();
	return 1 unless $pid > 0 && _pid_alive($pid);
	kill 'TERM', $pid;
	for (1 .. 20) {
		return 1 unless _pid_alive($pid);
		select undef, undef, undef, 0.05;
	}
	kill 'KILL', $pid;
	return 1;
}

sub _wait_widget_running {
	my ($seconds) = @_;
	my $tries = int(($seconds || 2) * 20);
	for (1 .. $tries) {
		return 1 if voice_widget_running();
		select undef, undef, undef, 0.05;
	}
	return voice_widget_running();
}

sub voice_widget_start {
	return 1 if voice_widget_running();
	my $desktop = _desktop_app_pid();
	my $widget = _widget_cli();
	if ($desktop && $widget) {
		my $child = fork();
		if (defined $child) {
			if (!$child) {
				POSIX::setsid();
				open STDIN, '<', '/dev/null';
				open STDOUT, '>', '/dev/null';
				open STDERR, '>&STDOUT';
				exec($widget, '--desktop-pid', $desktop) or POSIX::_exit(1);
			}
			return _wait_widget_running(5.0) ? 1 : 0;
		}
	}
	if (-f _widget_unit()) {
		my ($failed) = _run(8, 'systemctl', '--user', 'start', 'jawnos-voice-widget.service');
		return 0 if $failed;
		return _wait_widget_running(5.0) ? 1 : 0;
	}
	return 0;
}

# The open manager page reports the in-app windows and the companion's ranked
# spots here. The native widget cannot see inside the page, so this file is how
# it knows the music player is under it and where its usual clear spots are.
sub voice_widget_layout_path {
	return File::Spec->catfile(JawnOS::Platform::Paths::state_dir(), 'voice-widget-layout.json');
}

# The page's layout heartbeat lives in its own tiny file: an unchanged layout
# report still proves the page is open, but the layout file itself must not be
# rewritten on every beat (the widget watches it with inotify). The widget reads
# this through the layout GET, outside the layout content.
sub voice_widget_layout_beat_path {
	return File::Spec->catfile(JawnOS::Platform::Paths::state_dir(), 'voice-widget-layout.beat');
}

sub voice_widget_layout_beat_read {
	my $path = voice_widget_layout_beat_path();
	my $beat = 0;
	eval {
		open my $fh, '<:raw', $path or die "$!\n";
		local $/;
		my $text = <$fh>;
		close $fh;
		$beat = int($text || 0);
	};
	return $beat > 0 ? $beat : 0;
}

sub voice_widget_layout_beat_save {
	my $path = voice_widget_layout_beat_path();
	eval { make_path(dirname($path)); 1 };
	my $tmp = $path . '.tmp';
	my $ok = eval {
		open my $fh, '>:raw', $tmp or die "$!\n";
		print {$fh} time();
		close $fh;
		chmod 0600, $tmp;
		rename $tmp, $path;
	};
	return $ok ? 1 : 0;
}

sub voice_widget_layout_read {
	my $data = _read_json(voice_widget_layout_path());
	return ref $data eq 'HASH' ? $data : {};
}

sub voice_widget_layout_save {
	my ($data) = @_;
	return 0 unless ref $data eq 'HASH';
	# Every accepted report, changed or unchanged, means the page is open.
	voice_widget_layout_beat_save();
	my $path = voice_widget_layout_path();
	# An unchanged layout is not rewritten: the native widget watches this file
	# with inotify, so a heartbeat that only bumps the report clock would wake
	# it for nothing. Compare everything the widget draws except that top-level
	# `at` clock; a spot's own `at` is a real position stamp and stays in.
	my $prev = voice_widget_layout_read();
	if (ref $prev eq 'HASH' && keys %$prev) {
		my $canon = JSON::PP->new->utf8->canonical;
		my %old = %$prev; delete $old{'at'};
		my %new = %$data; delete $new{'at'};
		my ($a, $b) = eval { ($canon->encode(\%old), $canon->encode(\%new)) };
		return 1 if defined $a && defined $b && $a eq $b;
	}
	eval { make_path(dirname($path)); 1 } or return 0;
	my $text = eval { JSON::PP::encode_json($data) };
	return 0 unless defined $text;
	my $tmp = $path . '.tmp';
	my $ok = eval {
		open my $fh, '>:raw', $tmp or die "$!\n";
		print $fh $text;
		close $fh;
		1;
	};
	return 0 unless $ok;
	eval { chmod 0600, $tmp; 1 };
	my $renamed = rename $tmp, $path;
	return $renamed ? 1 : 0;
}

# Adaptive alternates the page companion and the native overlay. The page keeps
# its own spot in the browser, so the overlay's report here is how a drag on the
# desktop reaches the page the next time the page takes the face back. The
# stamp is in milliseconds so the page can compare it with its own drops.
sub voice_companion_spot_path {
	return File::Spec->catfile(JawnOS::Platform::Paths::state_dir(), 'thejawn-companion-spot.json');
}

sub voice_companion_spot_read {
	my $data = _read_json(voice_companion_spot_path());
	return {} unless ref $data eq 'HASH';
	my %spot;
	foreach my $key (qw(left top at)) {
		$spot{$key} = int($data->{$key})
			if defined $data->{$key} && !ref $data->{$key}
			&& "$data->{$key}" =~ /\A-?\d{1,16}\z/;
	}
	if (defined $data->{'manual'} && !ref $data->{'manual'}
			&& ("$data->{'manual'}" eq '0' || "$data->{'manual'}" eq '1')) {
		$spot{'manual'} = int($data->{'manual'});
	}
	$spot{'surface'} = "$data->{'surface'}" if defined $data->{'surface'};
	return \%spot;
}

sub voice_companion_spot_save {
	my ($spot) = @_;
	$spot = {} unless ref $spot eq 'HASH';
	my ($left, $top) = @{$spot}{qw(left top)};
	foreach my $value ($left, $top) {
		return { ok => 0, error => 'the spot needs the face position' }
			unless defined $value && !ref $value && "$value" =~ /\A-?\d{1,6}\z/;
	}
	my $surface = (defined $spot->{'surface'} && !ref $spot->{'surface'}
		&& $spot->{'surface'} eq 'adaptive') ? 'adaptive' : 'desktop';
	my $at = int(time() * 1000);
	eval {
		require Time::HiRes;
		$at = int(Time::HiRes::time() * 1000);
		1;
	};
	# A reporter that knows when it moved sends that stamp, so a restart's
	# re-report does not read as a brand-new position to the page.
	if (defined $spot->{'at'} && !ref $spot->{'at'}
			&& "$spot->{'at'}" =~ /\A\d{1,16}\z/) {
		$at = int($spot->{'at'});
	}
	# Both surfaces report here now and then; only a newer position may replace
	# the saved one, so a late request cannot roll a drop back.
	my $current = voice_companion_spot_read();
	if (defined $current->{'at'} && $at < $current->{'at'}) {
		return { ok => 1, kept => 1 };
	}
	my %record = (
		left => int($left),
		top => int($top),
		at => $at,
		surface => $surface,
	);
	if (defined $spot->{'manual'} && !ref $spot->{'manual'}) {
		$record{'manual'} = ("$spot->{'manual'}" eq '1'
			|| "$spot->{'manual'}" eq 'true') ? 1 : 0;
	}
	return _write_json(voice_companion_spot_path(), \%record);
}

# The native floating Jawn (XFCE/GTK) writes its pid. While it is alive the
# manager page does not also show its in-page companion: one Jawn on the glass.
sub voice_widget_running {
	my $path = voice_widget_pid_path();
	return 0 unless -f $path;
	my $pid = 0;
	eval {
		open my $fh, '<:raw', $path or die "$!\n";
		local $/;
		my $text = <$fh>;
		close $fh;
		$pid = int($text || 0);
	};
	return 0 unless $pid > 0 && kill 0, $pid;
	if (open my $fh, '<:raw', "/proc/$pid/cmdline") {
		local $/;
		my $cmdline = <$fh>;
		close $fh;
		return 0 if defined $cmdline
			&& index($cmdline, 'jawnos-voice-widget') < 0
			&& index($cmdline, 'jawnos_desktop.widget') < 0;
	}
	return 1;
}

sub voice_helper_path {
	my $pin = $ENV{'JAWNOS_WAKEWORD'};
	return $pin if defined $pin && length $pin;
	return File::Spec->catfile(JawnOS::Platform::Paths::state_dir(), 'jawnos-wakeword');
}

sub _read_json {
	my ($path) = @_;
	return {} unless defined $path && -f $path;
	my $raw = eval {
		open my $fh, '<:raw', $path or die "$!\n";
		local $/;
		my $text = <$fh>;
		close $fh;
		$text;
	};
	return {} unless defined $raw && length $raw;
	my $data = eval { JSON::PP::decode_json($raw) };
	return ref $data eq 'HASH' ? $data : {};
}

sub _write_json {
	my ($path, $data) = @_;
	my $dir = dirname($path);
	make_path($dir) unless -d $dir;
	my $tmp = $path . '.tmp';
	my $json = JSON::PP->new->canonical->pretty->encode($data);
	open my $fh, '>:raw', $tmp or return { ok => 0, error => "the file could not be written: $!" };
	print {$fh} $json;
	print {$fh} "\n";
	close $fh;
	chmod 0600, $tmp;
	unless (rename $tmp, $path) {
		unlink $tmp;
		return { ok => 0, error => "the file could not be replaced: $!" };
	}
	return { ok => 1 };
}

sub voice_settings {
	my $stored = _read_json(voice_settings_path());
	my %settings = %DEFAULTS;
	foreach my $key (keys %DEFAULTS) {
		next unless exists $stored->{$key};
		$settings{$key} = $stored->{$key};
	}
	$settings{'enabled'} = $settings{'enabled'} ? 1 : 0;
	$settings{'speak'} = $settings{'speak'} ? 1 : 0;
	$settings{'follow_up'} = $settings{'follow_up'} ? 1 : 0;
	$settings{'notify'} = $settings{'notify'} ? 1 : 0;
	$settings{'duck'} = $settings{'duck'} ? 1 : 0;
	$settings{'only_me'} = $settings{'only_me'} ? 1 : 0;
	$settings{'mode'} = 'hey_jawn' unless defined $settings{'mode'}
		&& length $settings{'mode'} && exists $MODE_LABEL{$settings{'mode'}} && $settings{'mode'} ne 'off';
	$settings{'preference'} = 'auto' unless defined $settings{'preference'}
		&& !ref $settings{'preference'} && $PREFERENCES{$settings{'preference'}};
	return \%settings;
}

sub voice_state {
	my $state = _read_json(voice_state_path());
	$state->{'engine'} = {} unless ref $state->{'engine'} eq 'HASH';
	return $state;
}

# Whether the Sound app's "Only answer when it's me" gate is on. The voice
# profiles live in VoicePrint.pm; the listener setting lives here, so the gate
# reads it from one place.
sub voice_only_me {
	my $settings = voice_settings();
	return $settings->{'only_me'} ? 1 : 0;
}

sub voice_save {
	my ($changes) = @_;
	$changes = {} unless ref $changes eq 'HASH';
	my $settings = voice_settings();
	my $error;

	if (defined $changes->{'mode'} && length $changes->{'mode'}) {
		my $mode = $changes->{'mode'};
		if ($mode eq 'off') {
			$settings->{'enabled'} = 0;
		}
		elsif (exists $MODE_LABEL{$mode}) {
			$settings->{'enabled'} = 1;
			$settings->{'mode'} = $mode;
		}
		else {
			$error = "unknown wake mode '$mode'";
		}
	}
	if (exists $changes->{'input'}) {
		my $input = $changes->{'input'};
		$input = '' unless defined $input;
		$input = "$input";
		$error = 'the microphone name is too long' if length($input) > 240;
		$settings->{'input'} = $input unless $error;
	}
	if (exists $changes->{'cutoff'}) {
		my $cutoff = $changes->{'cutoff'};
		if (!defined $cutoff || $cutoff eq '') {
			$settings->{'cutoff'} = undef;
		}
		elsif ($cutoff =~ /\A(?:0(?:\.\d+)?|1(?:\.0+)?)\z/ && $cutoff > 0 && $cutoff < 1) {
			$settings->{'cutoff'} = 0 + $cutoff;
		}
		else {
			$error = 'the cutoff must be between 0 and 1';
		}
	}
	if (exists $changes->{'enabled'}) {
		$settings->{'enabled'} = $changes->{'enabled'} ? 1 : 0;
	}
	foreach my $flag (qw(speak follow_up notify duck chime filter_machine only_me)) {
		next unless exists $changes->{$flag};
		$settings->{$flag} = $changes->{$flag} ? 1 : 0;
	}
	if (exists $changes->{'duck_percent'}) {
		my $percent = $changes->{'duck_percent'};
		if (defined $percent && $percent =~ /\A\d{1,3}\z/ && $percent >= 0 && $percent <= 100) {
			$settings->{'duck_percent'} = 0 + $percent;
		}
		else {
			$error = 'the ducking volume must be 0 to 100';
		}
	}
	if (exists $changes->{'voice'}) {
		my $voice = defined $changes->{'voice'} ? "$changes->{'voice'}" : '';
		$error = 'the voice name is too long' if length($voice) > 200;
		$settings->{'voice'} = $voice unless $error;
	}
	if (exists $changes->{'preference'}) {
		my $preference = defined $changes->{'preference'} ? lc "$changes->{'preference'}" : 'auto';
		$preference =~ s/^\s+|\s+$//g;
		if ($PREFERENCES{$preference}) {
			$settings->{'preference'} = $preference;
		}
		else {
			$error = 'the preference must be automatic, prefer or avoid';
		}
	}
	return { ok => 0, error => $error } if $error;
	my $saved = _write_json(voice_settings_path(), $settings);
	return $saved unless $saved->{'ok'};
	return { ok => 1, settings => $settings };
}

sub voice_modes {
	return [ map { { %$_ } } @MODES ];
}

# The shared companion spec: the canned openers, the wardrobe order and the
# six size boxes. The WebUI, the desktop widget and the phone overlay all read
# one of the readings below and keep a same-shaped fallback for the moment
# before the first fetch lands, so the words and the order live here; a wording
# or wardrobe change is one edit, not three. `t/1631` fails if a fallback drifts.
my %COMPANION_GREETINGS = (
	tired   => [ 'Hey.', 'Hey. Quiet out.', 'Hey. Still here.' ],
	morning => [ 'Morning!', 'Morning. Good to see you.',
		'Morning! What are we doing today?', 'Hey, morning.' ],
	day     => [ 'Hey there.', 'Hey. What is on your mind?', 'Hello!',
		'Hey there. I am here.', 'Hi - what is on your mind?' ],
	evening => [ 'Evening!', 'Evening. Good to see you.', 'Hey, evening.' ],
);

my @COMPANION_OUTFITS = qw(plain sweater doctor cap scarf suit jeans
	leather_jacket top_hat ballcap toque cowboy_hat hoodie);

# A phone's boxes are one step down from the desktop's, so Medium is the old
# Small there. Both are CSS pixels (dp), the units the manager page uses.
my %COMPANION_SIZES = (
	desktop => { small => [ 56, 67 ], medium => [ 72, 86 ], large => [ 96, 115 ],
		xl => [ 128, 154 ], gigantic => [ 192, 230 ], humungous => [ 256, 307 ] },
	mobile  => { small => [ 44, 53 ], medium => [ 56, 67 ], large => [ 72, 86 ],
		xl => [ 96, 115 ], gigantic => [ 128, 154 ], humungous => [ 160, 192 ] },
);

sub voice_companion_greetings {
	return { map { $_ => [ @{ $COMPANION_GREETINGS{$_} } ] } keys %COMPANION_GREETINGS };
}

sub voice_companion_outfits {
	return [ @COMPANION_OUTFITS ];
}

sub voice_companion_sizes {
	my ($kind) = @_;
	my $key = (defined $kind && $kind eq 'mobile') ? 'mobile' : 'desktop';
	my $table = $COMPANION_SIZES{$key};
	return { map { $_ => [ @{ $table->{$_} } ] } keys %{$table} };
}

# One context menu for both Jawns: the page companion and the native floating
# widget render these rows in this order, and each surface maps an `id` to its
# own action. Keeping the labels and the order here is the whole point -- a
# row added for one surface shows up on the other without a second list.
#
# `kind` is `radio` (a checked choice) or `item` (a command). The clients fill
# in the current check mark (the page and the widget each know their own
# position), so the server never has to guess a local spot. `listening` lets a
# surface label the toggle the same way the other one does.
sub voice_companion_menu {
	my $listening = 0;
	eval { $listening = voice_status({ inputs => [] })->{'listening'} ? 1 : 0; };
	# The Character submenu's rows are the Guide's own cast list, so the menu
	# and the Intelligence pill can never offer different characters. The
	# top-level `character` is the stored choice (Shuffle names itself), which
	# each surface uses to title the submenu and tick the current row.
	my $character = 'jawn';
	eval { require JawnOS::Domain::GuideCharacters; 1 };
	eval {
		$character = &subs::guide_character_normalize(&subs::guide_character_setting('guide_character'));
		$character = 'jawn' unless defined $character && !ref $character && length $character;
	};
	my $characters = eval { &subs::guide_characters_list() };
	$characters = [ { id => 'jawn', name => 'Jawn' }, { id => 'shuffle', name => 'Shuffle' } ]
		unless ref $characters eq 'ARRAY' && @{$characters};
	my @character_items = map {
		{ id => 'character:' . $_->{'id'}, label => $_->{'name'}, kind => 'radio' }
	} grep { ref $_ eq 'HASH' && defined $_->{'id'} && !ref $_->{'id'} && length $_->{'id'}
		&& defined $_->{'name'} && !ref $_->{'name'} && length $_->{'name'} } @{$characters};
	return {
		ok => 1,
		listening => $listening,
		surface => voice_surface(),
		character => $character,
		groups => [
			{
				head => 'Activity',
				submenu => 1,
				items => [
					{ id => 'status:active', label => 'Active', kind => 'radio' },
					{ id => 'status:calm',   label => 'Calm',   kind => 'radio' },
					{ id => 'status:idle',   label => 'Idle',   kind => 'radio' },
				],
			},
			{
				head => 'Size',
				submenu => 1,
				items => [
					{ id => 'size:small',     label => 'Small',       kind => 'radio' },
					{ id => 'size:medium',    label => 'Medium',      kind => 'radio' },
					{ id => 'size:large',     label => 'Large',       kind => 'radio' },
					{ id => 'size:xl',        label => 'Extra large', kind => 'radio' },
					{ id => 'size:gigantic',  label => 'Gigantic',    kind => 'radio' },
					{ id => 'size:humungous', label => 'Humungous',   kind => 'radio' },
				],
			},
			{
				head => 'Character',
				submenu => 1,
				items => \@character_items,
			},
			{
				head => 'Jawn',
				items => [
					{ id => 'surface:webui',    label => 'WebUI Jawn', kind => 'radio' },
					{ id => 'surface:desktop',  label => 'Desktop overlay', kind => 'radio' },
					{ id => 'surface:adaptive', label => 'Adaptive', kind => 'radio' },
				],
			},
			{
				head => 'Position',
				items => [
					{ id => 'position:pin', label => 'Set as number 1 position', kind => 'radio' },
				],
			},
			{
				head => undef,
				items => [
					{ id => 'chat:open', label => 'Chat', kind => 'item' },
					{ id => 'outfit:next', label => 'Change outfit', kind => 'item' },
					{ id => 'listen:toggle',
					  label => $listening ? 'Stop listening' : 'Start listening',
					  kind => 'item' },
					{ id => 'open:webui',   label => 'Open WebUI', kind => 'item' },
					{ id => 'open:desktop', label => 'Open Desktop', kind => 'item' },
					{ id => 'quit:jawn', label => 'Quit the floating Jawn', kind => 'item' },
				],
			},
		],
	};
}

sub _pid_alive {
	my ($pid) = @_;
	return 0 unless defined $pid && $pid =~ /\A[1-9][0-9]*\z/;
	return 0 unless kill 0, $pid;
	# A reused pid is not the listener; its command line names it.
	if (open my $fh, '<:raw', "/proc/$pid/cmdline") {
		local $/;
		my $cmdline = <$fh>;
		close $fh;
		return 0 if defined $cmdline
			&& index($cmdline, 'jawnos-voice') < 0
			&& index($cmdline, 'jawnos_desktop.voice') < 0;
	}
	return 1;
}

sub _input_rows {
	my ($opt) = @_;
	my $devices = $opt->{'inputs'};
	if (ref $devices ne 'ARRAY') {
		eval { require JawnOS::Domain::Sound; 1 } or undef;
		my $reading = eval { JawnOS::Domain::Sound::sound_devices() };
		$devices = (ref $reading eq 'HASH' && ref $reading->{'inputs'} eq 'ARRAY')
			? $reading->{'inputs'} : [];
	}
	my @rows = (
		{ value => '', label => 'System default' },
		{ value => 'engine', label => "The engine's input" },
	);
	foreach my $device ( @{$devices} ) {
		next unless ref $device eq 'HASH';
		my $id = $device->{'id'};
		next unless defined $id && length "$id";
		push @rows, {
			value => "$id",
			label => $device->{'name'} ? "$device->{'name'}" : "$id",
		};
	}
	return \@rows;
}

sub voice_status {
	my ($opt) = @_;
	$opt = {} unless ref $opt eq 'HASH';
	my $android = voice_android_active();
	my $settings = voice_settings();
	my $state = voice_state();
	my $running = $state->{'running'} ? 1 : 0;
	$running = 0 if $running && !$android && defined $state->{'pid'} && !_pid_alive($state->{'pid'});
	my $listening = ($running && $settings->{'enabled'} && $state->{'gate_ready'}) ? 1 : 0;
	my $input_rows = _input_rows($opt);
	my $engine = $state->{'engine'};
	$engine = {} unless ref $engine eq 'HASH';
	my $input = $state->{'input'};
	$input = '' unless defined $input;
	my $input_label = $settings->{'input'} eq 'engine'
		? ($engine->{'patching'}
			? "The engine's input" . ($engine->{'input'} ? " ($engine->{'input'})" : '')
			: "The engine's input (no patch; system default)")
		: ($settings->{'input'} ? $settings->{'input'} : 'System default');
	if ($settings->{'input'} ne 'engine') {
		foreach my $row ( @{$input_rows} ) {
			if ("$row->{'value'}" eq "$settings->{'input'}") {
				$input_label = $row->{'label'};
				last;
			}
		}
	}
	my $error = defined $state->{'error'} ? "$state->{'error'}" : '';
	my $error_at = $state->{'error_at'} ? 0 + $state->{'error_at'} : 0;
	# The ring stays red for a few seconds after a failed listen or an error,
	# then settles back to the armed listening colour on its own.
	my $failed = (length($error) && (!$error_at || time() - $error_at <= 5)) ? 1 : 0;
	return {
		ok => 1,
		enabled => $settings->{'enabled'} ? 1 : 0,
		running => $running,
		listening => $listening,
		failed => $failed,
		error_at => $error_at,
		mode => $settings->{'mode'},
		mode_label => $MODE_LABEL{$settings->{'mode'}} || $settings->{'mode'},
		input => $input,
		input_setting => $settings->{'input'},
		input_label => $input_label,
		inputs => $input_rows,
		modes => voice_modes(),
		cutoff => $settings->{'cutoff'},
		speak => $settings->{'speak'} ? 1 : 0,
		follow_up => $settings->{'follow_up'} ? 1 : 0,
		duck => $settings->{'duck'} ? 1 : 0,
		duck_percent => $settings->{'duck_percent'},
		filter_machine => $settings->{'filter_machine'} ? 1 : 0,
		only_me => $settings->{'only_me'} ? 1 : 0,
		chime => $settings->{'chime'} ? 1 : 0,
		preference => $settings->{'preference'},
		gate_ready => $state->{'gate_ready'} ? 1 : 0,
		capturing => $state->{'capturing'} ? 1 : 0,
		busy => $state->{'busy'} ? 1 : 0,
		speaking => $state->{'speaking'} ? 1 : 0,
		widget_running => voice_widget_running() ? 1 : 0,
		# The last spot the floating widget reported. The page adopts it when
		# adaptive hands the face back, so both surfaces keep one place.
		widget_spot => voice_companion_spot_read(),
		surface => voice_surface(),
		built => ($android || -x voice_helper_path()) ? 1 : 0,
		helper => voice_helper_path(),
		android => $android ? 1 : 0,
		last_wake => $state->{'last_wake'} || 0,
		last_heard => defined $state->{'last_heard'} ? "$state->{'last_heard'}" : '',
		last_reply => defined $state->{'last_reply'} ? "$state->{'last_reply'}" : '',
		prob => $state->{'prob'} || 0,
		error => $error,
		updated => $state->{'updated'} || 0,
		engine => {
			ok => $engine->{'ok'} ? 1 : 0,
			input => defined $engine->{'input'} ? "$engine->{'input'}" : '',
			patching => $engine->{'patching'} ? 1 : 0,
			mode => defined $engine->{'mode'} ? "$engine->{'mode'}" : '',
			inputs => $engine->{'inputs'} || 0,
			error => defined $engine->{'error'} ? "$engine->{'error'}" : '',
		},
		# The companion spec every surface draws from (see voice_companion_*).
		greetings => voice_companion_greetings(),
		outfits => voice_companion_outfits(),
		sizes => voice_companion_sizes('desktop'),
		sizes_mobile => voice_companion_sizes('mobile'),
	};
}

sub _voice_cli {
	my $home = JawnOS::Platform::Paths::home();
	my $tree = JawnOS::Platform::Paths::tree_dir();
	my @candidates = (
		$ENV{'JAWNOSCTL'},
		defined $home ? File::Spec->catfile($home, '.local', 'share', 'jawnos', 'desktop', 'jawnosctl') : undef,
		defined $tree ? File::Spec->catfile($tree, 'desktop', 'jawnosctl') : undef,
		defined $tree ? File::Spec->catfile($tree, 'jawnosctl') : undef,
		JawnOS::Platform::Paths::tool_path('jawnosctl'),
	);
	foreach my $path (@candidates) {
		next unless defined $path && length $path;
		return $path if -x $path;
	}
	return '';
}

sub _voice_unit {
	my $xdg = $ENV{'XDG_CONFIG_HOME'};
	my $home = JawnOS::Platform::Paths::home();
	my $base = defined $xdg && length $xdg ? $xdg
		: (defined $home && length $home ? File::Spec->catdir($home, '.config') : '.config');
	return File::Spec->catfile($base, 'systemd', 'user', 'jawnos-voice.service');
}

sub _run {
	my ($timeout, @cmd) = @_;
	my $rc;
	my $ok = eval {
		local $SIG{ALRM} = sub { die "timeout\n" };
		alarm $timeout;
		$rc = system(@cmd);
		alarm 0;
		1;
	};
	alarm 0;
	return (1, 'timed out') unless $ok;
	return (0, '') if $rc == 0;
	my $code = $rc > 0 ? ($rc >> 8) : 255;
	my $why = length $! ? "$!" : '';
	return (1, "exited $code" . (length $why ? " ($why)" : ''));
}

# The phone's wake listener is the Android app's own foreground service; the
# same Sound settings drive it through the app's exported receiver, and its
# state file is the one voice_status reads. JAWNOS_VOICE_ANDROID/AM exist for
# the tests and an unusual install, matching ChirpAudio's phone path.
sub voice_android_am_path {
	my $env = $ENV{'JAWNOS_VOICE_AM'};
	return $env if defined $env && length $env;
	return '/system/bin/am';
}

sub voice_android_active {
	my $flag = $ENV{'JAWNOS_VOICE_ANDROID'};
	return 1 if defined $flag && $flag =~ /^(?:1|on|yes|true)$/i;
	return 0 if defined $flag && $flag =~ /^(?:0|off|no|false)$/i;
	return 0 unless -x '/system/bin/am';
	my $pkg = eval { &subs::app_package() } || '';
	return 0 unless length $pkg;
	return (-d "/data/data/$pkg") ? 1 : 0;
}

sub _voice_android_broadcast {
	my ($op, $extras) = @_;
	my $am = voice_android_am_path();
	return 0 unless defined $am && length $am;
	my $action = eval { &subs::app_action('JAWN_WAKE_WORD') } || 'com.jawnos.app.JAWN_WAKE_WORD';
	my $component = eval { &subs::app_component('JawnWakeReceiver') } || 'com.jawnos/.app.JawnWakeReceiver';
	my @argv = ($am, 'broadcast', '--user', '0', '-a', $action, '-n', $component, '--es', 'op', $op);
	push @argv, @{ (ref $extras eq 'ARRAY' ? $extras : []) };
	my $pid = fork();
	return 0 unless defined $pid;
	if (!$pid) {
		# Android's am fails when its stdin is a terminal; the jobs inherit
		# the master's PTY, so detach stdin as well as the output files.
		open(STDIN, '<', File::Spec->devnull());
		open(STDOUT, '>', File::Spec->devnull());
		open(STDERR, '>&', \*STDOUT);
		{ no warnings 'exec'; exec { $argv[0] } @argv; }
		exit 127;
	}
	waitpid($pid, 0);
	return (($? >> 8) == 0) ? 1 : 0;
}

sub _voice_android_state_read {
	my $state = voice_state();
	return $state if ref $state eq 'HASH';
	return {};
}

sub _voice_android_wait_state {
	my ($want_running, $timeout_ms) = @_;
	$timeout_ms = 4000 unless defined $timeout_ms && $timeout_ms =~ /^\d+$/;
	my $deadline = time() + ($timeout_ms / 1000);
	while (time() < $deadline) {
		my $state = _voice_android_state_read();
		my $running = $state->{'running'} ? 1 : 0;
		if ($want_running && defined $state->{'error'} && length $state->{'error'}) {
			return { ok => 0, error => "$state->{'error'}" };
		}
		if ($want_running ? $running : !$running) {
			return { ok => 1, state => $state };
		}
		select(undef, undef, undef, 0.05);
	}
	return { ok => 0, error => $want_running
		? 'the Android wake listener did not start'
		: 'the Android wake listener did not stop' };
}

sub _voice_android_start {
	my ($settings) = @_;
	$settings ||= voice_settings();
	my @extras = (
		'--es', 'mode', $settings->{'mode'},
		'--es', 'preference', $settings->{'preference'} || 'auto',
		'--es', 'state', voice_state_path(),
		'--es', 'config', voice_settings_path(),
	);
	push @extras, ('--es', 'cutoff', "$settings->{'cutoff'}") if defined $settings->{'cutoff'};
	my $ok = _voice_android_broadcast('start', \@extras);
	return { ok => 0, error => 'the Android wake listener did not answer' } unless $ok;
	my $waited = _voice_android_wait_state(1, 4000);
	return $waited unless $waited->{'ok'};
	return { ok => 1, via => 'android' };
}

sub _voice_android_stop {
	my $settings = voice_settings();
	my $ok = _voice_android_broadcast('stop', [
		'--es', 'state', voice_state_path(),
		'--es', 'mode', $settings->{'mode'},
		'--es', 'preference', $settings->{'preference'},
	]);
	return { ok => 0, error => 'the Android wake listener did not answer' } unless $ok;
	my $waited = _voice_android_wait_state(0, 2000);
	return { ok => 1, via => 'android' };
}

sub _voice_start {
	my $unit = _voice_unit();
	if (-f $unit) {
		_run(8, 'systemctl', '--user', 'enable', '--no-block', 'jawnos-voice.service');
		my ($failed) = _run(8, 'systemctl', '--user', 'start', '--no-block', 'jawnos-voice.service');
		return { ok => 1, via => 'systemd' } unless $failed;
	}
	my $cli = _voice_cli();
	return { ok => 0, error => 'the desktop listener is not installed; run jawnosctl voice enable' }
		unless length $cli;
	my ($failed, $why) = _run(15, $cli, 'voice', 'enable');
	return { ok => 0, error => "the listener could not start ($why)" } if $failed;
	return { ok => 1, via => 'jawnosctl' };
}

sub _voice_stop {
	my $cli = _voice_cli();
	if (length $cli) {
		my ($failed, $why) = _run(15, $cli, 'voice', 'disable');
		return { ok => 0, error => "the listener could not stop ($why)" } if $failed;
		return { ok => 1, via => 'jawnosctl' };
	}
	my $unit = _voice_unit();
	if (-f $unit) {
		my ($failed) = _run(8, 'systemctl', '--user', 'disable', '--now', 'jawnos-voice.service');
		return { ok => 1, via => 'systemd' } unless $failed;
	}
	my $state = voice_state();
	if (_pid_alive($state->{'pid'})) {
		kill 15, $state->{'pid'};
		return { ok => 1, via => 'signal' };
	}
	return { ok => 1, via => 'already stopped' };
}

sub _voice_test {
	my $cli = _voice_cli();
	return { ok => 0, error => 'jawnosctl is not installed on this machine' }
		unless length $cli;
	my $pid = open my $fh, '-|';
	return { ok => 0, error => "the microphone test could not run: $!" } unless defined $pid;
	if (!$pid) {
		exec($cli, 'voice', 'test', '--seconds', '4') or exit 127;
	}
	my $output = '';
	my $ok = eval {
		local $SIG{ALRM} = sub { die "timeout\n" };
		alarm 15;
		local $/;
		$output = <$fh>;
		alarm 0;
		1;
	};
	alarm 0;
	close $fh;
	$output = '' unless defined $output;
	my ($peak, $wakes) = $output =~ /peak score over\s+\d+s:\s*(\d+)\/255\s+wakes:\s*(\d+)/;
	my $failed = $? >> 8;
	return {
		ok => (!$ok || $failed) ? 0 : 1,
		error => !$ok ? 'the microphone test timed out'
			: ($failed ? 'the microphone test failed' : ''),
		peak => defined $peak ? 0 + $peak : undef,
		wakes => defined $wakes ? 0 + $wakes : undef,
		output => $output,
	};
}

sub voice_control {
	my ($action, $changes) = @_;
	$action = 'save' unless defined $action && length $action;
	$changes = {} unless ref $changes eq 'HASH';
	my $android = voice_android_active();
	my $status = voice_status($changes);

	if ($action eq 'test') {
		return { ok => 0, error => 'the microphone test runs on the computer' } if $android;
		return _voice_test();
	}
	if ($action eq 'build') {
		return { ok => 1, built => 1 } if $android;
		my $cli = _voice_cli();
		return { ok => 0, error => 'jawnosctl is not installed' } unless length $cli;
		my ($failed, $why) = _run(300, $cli, 'voice', 'build');
		return { ok => 0, error => "the gate did not build ($why)" } if $failed;
		return { ok => 1, built => (-x voice_helper_path()) ? 1 : 0 };
	}
	if ($action eq 'disable' || $action eq 'stop') {
		$changes = { %$changes, mode => 'off' };
	}
	if ($action eq 'enable' || $action eq 'start') {
		$changes = { %$changes, enabled => 1 };
	}
	my $saved = voice_save($changes);
	return $saved unless $saved->{'ok'};
	my $settings = $saved->{'settings'};
	my $result = { ok => 1, settings => $settings };
	if ($android) {
		if (!$settings->{'enabled'}) {
			my $stopped = _voice_android_stop();
			return { %$result, %$stopped };
		}
		my $started = _voice_android_start($settings);
		return { %$result, %$started } unless $started->{'ok'};
		$result->{'via'} = 'android';
		return $result;
	}
	if ($settings->{'enabled'} && !-x voice_helper_path()) {
		return {
			ok => 0,
			error => 'the wake-word gate is not built; run jawnosctl voice build',
			settings => $settings,
		};
	}
	my $running = voice_status($changes)->{'running'};
	if (!$settings->{'enabled'}) {
		$result = { %$result, %{ _voice_stop() } };
		return $result;
	}
	if (!$running) {
		my $started = _voice_start();
		return $started unless $started->{'ok'};
		$result->{'via'} = $started->{'via'};
	}
	return $result;
}

1;
