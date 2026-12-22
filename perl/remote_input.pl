package remote_input;
use strict;
use warnings;
use feature 'signatures';
use Mojo::IOLoop ();
use Time::HiRes ();
use Errno qw(EAGAIN EWOULDBLOCK);
use IO::Handle ();
BEGIN {
	require File::Basename;
	require Cwd;
	my $dir = Cwd::abs_path(File::Basename::dirname(__FILE__));
	unshift @INC, "$dir/../lib" if $dir && -d "$dir/../lib";
}
use JawnOS::Platform::Shell ();

# --- input injection --------------------------------------------------------
#
# One place for the way this machine turns a request into a real pointer or
# keyboard event. teletype.pl (the T-Deck's control channel) and Manager.pl
# (the remote_control panel) both come through here, so a backend installed for
# one works for the other and the argv mapping is tested once.
#
# X11 lets any client move the pointer and press keys, which is what xdotool
# does. Wayland *deliberately* does not: an ordinary client (or a sandboxed one)
# cannot inject input into the compositor. The compositor-independent Wayland
# route is a virtual *kernel* input device (uinput), which is what the
# xdotool-for-Wayland tools are built on:
#
#   dotool   reads actions on stdin ("key ctrl+alt+t", "type hi", "mouseto
#            0.25 0.5", "mousemove 3 -2", "buttondown left"). Closest
#            xdotool-shaped drop-in; needs access to /dev/uinput (AUR on Arch).
#   wtype    the compositor's virtual-keyboard protocol -- typing and keys only
#            (no pointer), and only where the protocol exists (wlroots: sway,
#            Hyprland; not GNOME or KDE).
#   ydotool  also uinput, but its `key` takes Linux input *keycodes*, not
#            keysyms, so key names are unsupported there; pointer and typing
#            work. It needs the ydotoold daemon (`click 0x40` is left down).
#
# Auto-detection keeps every installed backend as a fallback, so a tool that
# cannot perform one action (wtype has no pointer) does not hide another that
# can. A forced backend stays forced.
#
# The backend is chosen from the session and can be forced with the `teletype`
# setting `input_backend` (x11 | dotool | wtype | ydotool | none) or the
# JAWNOS_INPUT_BACKEND environment variable, for a compositor we have not
# covered. With nothing installed the injection is a logged no-op rather than a
# broken keystroke.

our $input_warned = 0;
our $log;
our $display_checked = 0;
# The target's own pointer and keyboard are watched while a remote session is
# open. The timestamp is the last local event, and the monitor is the running
# set of children that watch the physical X devices.
our $local_input_at = 0;
our $local_monitor;

sub set_log {
	($log) = @_;
}

sub which($cmd) {
	for my $dir ( split /:/, ($ENV{PATH} || '/usr/local/bin:/usr/bin:/bin') ) {
		return "$dir/$cmd" if -x "$dir/$cmd";
	}
	return undef;
}

sub discover_wayland_env() {
	my $runtime = $ENV{XDG_RUNTIME_DIR} || '';
	if (!length($runtime) && -d "/run/user/$<") {
		$runtime = "/run/user/$<";
	}
	return 0 unless length $runtime && -d $runtime;
	my $found = 0;
	if (!length($ENV{WAYLAND_DISPLAY} || '')) {
		for my $path ( glob("$runtime/wayland-*") ) {
			next if $path =~ /\.lock$/;
			next unless -S $path;
			$ENV{XDG_RUNTIME_DIR} = $runtime unless length($ENV{XDG_RUNTIME_DIR} || '');
			$ENV{WAYLAND_DISPLAY} = (split m{/}, $path)[-1];
			$found = 1;
			last;
		}
	}
	elsif (-S "$runtime/$ENV{WAYLAND_DISPLAY}") {
		$found = 1;
	}
	if (!length($ENV{SWAYSOCK} || '')) {
		for my $sock ( glob("$runtime/sway-ipc.*.sock") ) {
			next unless -S $sock;
			$ENV{XDG_RUNTIME_DIR} = $runtime unless length($ENV{XDG_RUNTIME_DIR} || '');
			$ENV{SWAYSOCK} = $sock;
			$found = 1;
			last;
		}
	}
	return $found;
}

sub wayland_session() {
	return 1 if ($ENV{XDG_SESSION_TYPE} || '') eq 'wayland';
	# XDG_SESSION_TYPE is set by the login session, but a manager started from a
	# service or a nested shell may only have the compositor's own socket.
	return 1 if $ENV{WAYLAND_DISPLAY} || $ENV{SWAYSOCK}
		|| $ENV{HYPRLAND_INSTANCE_SIGNATURE} || $ENV{NIRI_SOCKET};
	return 1 if discover_wayland_env();
	return 0;
}

# A manager started from a tty service (the usual JawnOS worker) has no DISPLAY.
# The owner can name one in Configure, or the injection silently fails on X11
# even though xdotool is installed. Read that once, before the backend list is
# chosen, rather than on every pointer move.
sub ensure_display() {
	return if $display_checked;
	discover_wayland_env();
	if (($ENV{DISPLAY} || '') ne '' || ($ENV{WAYLAND_DISPLAY} || '') ne '') {
		$display_checked = 1;
		return;
	}
	my $display = eval { &subs::setting_grabber({ app => 'teletype', setting => 'display' }) };
	if (!defined $display || $display eq '') {
		# A Manager worker started from a tty service has no session variables even
		# while the house is running a desktop. Discover the seat before giving up:
		# discover_wayland_env looked for a live Wayland/Sway socket above; the X0
		# socket plus the login user's authority lets xdotool inject on X11.
		$display = ':0' if -S '/tmp/.X11-unix/X0';
	}
	return unless defined $display && $display =~ /^:?\d+(?:\.\d+)?$/;
	$display_checked = 1;
	$ENV{DISPLAY} = $display =~ /^:/ ? $display : ":$display";
	my $auth = eval { &subs::setting_grabber({ app => 'teletype', setting => 'xauthority' }) };
	if ((!defined $auth || !length $auth || !-r $auth) && ($ENV{HOME} || '') ne '') {
		my $home_auth = $ENV{HOME} . '/.Xauthority';
		$auth = $home_auth if -r $home_auth;
	}
	$ENV{XAUTHORITY} = $auth if defined $auth && length $auth && -r $auth;
}

sub backends() {
	ensure_display();
	my $forced = $ENV{JAWNOS_INPUT_BACKEND}
		|| eval { &subs::setting_grabber({ app => 'teletype', setting => 'input_backend' }) };
	if ($forced && $forced ne 'auto') {
		return ('xdotool') if $forced eq 'x11' || $forced eq 'xdotool';
		return ($forced) if $forced =~ /^(dotool|wtype|ydotool|none)$/;
	}
	my @backends;
	if (wayland_session()) {
		# xdotool cannot reach native Wayland clients.
		push @backends, grep { which($_) } qw(dotool ydotool wtype);
	}
	else {
		# An X11 tool needs a display; without one xdotool is installed but every
		# call fails, which used to read as "this machine can be controlled". The
		# kernel-level backends below still work in a tty session.
		push @backends, grep { which($_) } qw(xdotool) if ($ENV{DISPLAY} || '') ne '';
		push @backends, grep { which($_) } qw(dotool ydotool wtype);
	}
	return @backends ? @backends : ('none');
}

sub backend() {
	my @backends = backends();
	return $backends[0];
}

sub can_inject() {
	return backend() eq 'none' ? 0 : 1;
}

# wtype wants modifiers as -M/-m around a -k key, so "ctrl+alt+t" becomes
# -M ctrl -M alt -k t -m alt -m ctrl.
sub wtype_key_args($spec) {
	my @parts = split /\+/, $spec;
	my $key = pop @parts;
	my @argv;
	push @argv, '-M', $_ for @parts;
	push @argv, '-k', $key;
	push @argv, '-m', $_ for reverse @parts;
	return @argv;
}

my %x_button = ( left => 1, middle => 2, right => 3 );
my %y_button = ( left => '40', middle => '42', right => '41' );
# X keysyms (what the browser sends) to the Linux key names dotool expects.
# dotool is the first Wayland backend, so a keysym left untranslated is a key
# that does nothing there (Return, Prior, bracketleft were all silent).
my %dotool_name = (
	Shift_L => 'shift', Shift_R => 'shift',
	Control_L => 'ctrl', Control_R => 'ctrl',
	Alt_L => 'alt', Alt_R => 'alt',
	Super_L => 'super', Super_R => 'super',
	Escape => 'esc', Return => 'enter', KP_Enter => 'kpenter', Tab => 'tab',
	BackSpace => 'backspace', Delete => 'delete', Insert => 'insert',
	Home => 'home', End => 'end', Prior => 'pageup', Next => 'pagedown',
	Up => 'up', Down => 'down', Left => 'left', Right => 'right', space => 'space',
	Caps_Lock => 'capslock', Menu => 'menu', Print => 'sysrq',
	Scroll_Lock => 'scrolllock', Pause => 'pause', Num_Lock => 'numlock',
	minus => 'minus', equal => 'equal', bracketleft => 'leftbrace',
	bracketright => 'rightbrace', backslash => 'backslash', semicolon => 'semicolon',
	apostrophe => 'apostrophe', grave => 'grave', comma => 'comma', period => 'dot',
	slash => 'slash', Romaji => 'romaji', yen => 'yen',
	KP_Add => 'kpplus', KP_Subtract => 'kpminus', KP_Multiply => 'kpasterisk',
	KP_Divide => 'kpslash', KP_Decimal => 'kpdot',
);
# wtype takes X modifiers by their short name, but calls Super "logo".
my %wtype_mod = map { $_ => $dotool_name{$_} } grep { /^(?:Shift|Control|Alt|Super)_/ } keys %dotool_name;
$wtype_mod{$_} = 'logo' for qw/Super_L Super_R/;

sub dotool_spec($spec) {
	return join '+', map {
		my $part = $_;
		$dotool_name{$part} // ($part =~ /^F(?:[1-9]|1[0-2])$/ ? lc $part : $part);
	} split /\+/, $spec;
}

# The argv (plus any stdin) for one action on one backend, or {} when that
# backend cannot do it. Kept separate from running it so the mapping is
# testable without touching the pointer.
sub command_for($b, $action, @args) {
	my $button = $args[0] || 'left';
	$button = 'left' unless $x_button{$button};
	if ($b eq 'xdotool') {
		my $n = $x_button{$button};
		return { argv => ['xdotool', 'mousedown', $n] } if $action eq 'mousedown';
		return { argv => ['xdotool', 'mouseup',  $n] } if $action eq 'mouseup';
		return { argv => ['xdotool', 'key',  $args[0]] } if $action eq 'key';
		return { argv => ['xdotool', 'keydown', $args[0]] } if $action eq 'keydown';
		return { argv => ['xdotool', 'keyup',   $args[0]] } if $action eq 'keyup';
		return { argv => ['xdotool', 'type', '--', $args[0]] } if $action eq 'type';
		return { argv => ['xdotool', 'mousemove', int($args[0]), int($args[1])] } if $action eq 'move';
		return { argv => ['xdotool', 'mousemove_relative', '--', int($args[0]), int($args[1])] } if $action eq 'move_rel';
		if ($action eq 'wheel') {
			my ($dy, $dx) = map { int($_ || 0) } @args;
			my @argv = ('xdotool');
			if ($dy) {
				push @argv, 'click', '--repeat', abs($dy), ($dy > 0 ? '5' : '4');
			}
			if ($dx) {
				push @argv, 'click', '--repeat', abs($dx), ($dx > 0 ? '7' : '6');
			}
			return @argv > 1 ? { argv => \@argv } : {};
		}
		return {};
	}
	if ($b eq 'dotool') {
		# dotool names the buttons and takes a *fraction* of the desktop for
		# an absolute jump; plain mousemove is relative.
		return { argv => ['dotool'], stdin => "buttondown $button\n" } if $action eq 'mousedown';
		return { argv => ['dotool'], stdin => "buttonup $button\n" } if $action eq 'mouseup';
		return { argv => ['dotool'], stdin => "key " . dotool_spec($args[0]) . "\n" } if $action eq 'key';
		if ($action eq 'keydown' || $action eq 'keyup') {
			return { argv => ['dotool'], stdin => "$action " . dotool_spec($args[0]) . "\n" };
		}
		if ($action eq 'wheel') {
			# one wheel step per line; dotool names the direction, not a button
			my ($dy, $dx) = map { int($_ || 0) } @args;
			my @lines;
			push @lines, 'wheel ' . ($dy > 0 ? 'down' : 'up') for 1 .. abs($dy);
			push @lines, 'wheel ' . ($dx > 0 ? 'right' : 'left') for 1 .. abs($dx);
			return @lines ? { argv => ['dotool'], stdin => join('', map { "$_\n" } @lines) } : {};
		}
		if ($action eq 'type') {
			my $text = $args[0];
			$text =~ s/[\r\n]+/ /g;   # one action per line on dotool's stdin
			return { argv => ['dotool'], stdin => "type $text\n" };
		}
		if ($action eq 'move') {
			my ($x, $y, $w, $h) = @args;
			return {} unless $w && $h;
			$x = 0 if $x < 0;
			$y = 0 if $y < 0;
			$x = $w if $x > $w;
			$y = $h if $y > $h;
			return { argv => ['dotool'], stdin => sprintf("mouseto %.4f %.4f\n", $x / $w, $y / $h) };
		}
		return { argv => ['dotool'], stdin => 'mousemove ' . int($args[0]) . ' ' . int($args[1]) . "\n" } if $action eq 'move_rel';
		return {};
	}
	if ($b eq 'wtype') {
		if ($action eq 'keydown' || $action eq 'keyup') {
			my $name = $args[0];
			my $mod = $wtype_mod{$name};
			return { argv => [ 'wtype', ($action eq 'keydown' ? '-M' : '-m'), $mod ] } if $mod;
			return { argv => [ 'wtype', ($action eq 'keydown' ? '-P' : '-p'), $name ] };
		}
		return { argv => ['wtype', '--', $args[0]] } if $action eq 'type';
		return { argv => [ 'wtype', wtype_key_args($args[0]) ] } if $action eq 'key';
		return {};              # wtype has no pointer control
	}
	if ($b eq 'ydotool') {
		return { argv => ['ydotool', 'type', '--', $args[0]] } if $action eq 'type';
		# 0x40 is left-button down, 0x80 left-button up (ydotool manpage);
		# the middle and right buttons count on from there.
		my $code = $y_button{$button};
		return { argv => ['ydotool', 'click', '0x' . $code] } if $action eq 'mousedown';
		return { argv => ['ydotool', 'click', sprintf('0x%02x', hex($code) + 0x40)] } if $action eq 'mouseup';
		return { argv => ['ydotool', 'mousemove', '--absolute', int($args[0]), int($args[1])] } if $action eq 'move';
		return { argv => ['ydotool', 'mousemove', int($args[0]), int($args[1])] } if $action eq 'move_rel';
		return {};              # key names need keycodes ydotool does not take
	}
	return {};
}

sub command($action, @args) {
	for my $b (backends()) {
		my $c = &command_for($b, $action, @args);
		return $c if $c->{'argv'} && @{$c->{'argv'}};
	}
	if (!$input_warned) {
		$input_warned = 1;
		$log->warn('remote input: no backend (install dotool, wtype or ydotool, or set teletype: input_backend)') if $log;
	}
	return {};
}

# Which actions the installed backends can actually perform. A backend with no
# pointer (wtype), no wheel (ydotool) or no key names (ydotool) must not read as
# ready: the panel can say what is missing instead of accepting the event and
# doing nothing on the other screen.
my %probe = (
	move     => [ move      => 100, 100, 1920, 1080 ],
	move_rel => [ move_rel  => 10, 10 ],
	button   => [ mousedown => 'left' ],
	wheel    => [ wheel     => 1, 0 ],
	key      => [ key       => 'a' ],
	keydown  => [ keydown   => 'Shift_L' ],
	type     => [ type      => 'a' ],
);

sub supports($action) {
	my $spec = $probe{$action} or return 0;
	for my $b (backends()) {
		my $c = &command_for($b, @{$spec});
		return 1 if $c->{'argv'} && @{$c->{'argv'}};
	}
	return 0;
}

sub capabilities() {
	my %caps = map { $_ => &supports($_) } sort keys %probe;
	# The panel needs one answer for "can this pointer move at all": absolute
	# positioning needs the screen size, relative deltas do not.
	$caps{'pointer'} = ($caps{'move'} || $caps{'move_rel'}) ? 1 : 0;
	return \%caps;
}

sub run_command($c) {
	return 0 unless $c->{'argv'} && @{$c->{'argv'}};
	if (defined $c->{'stdin'}) {
		open(my $fh, '|-', @{$c->{'argv'}}) or return 0;
		print {$fh} $c->{'stdin'};
		return close($fh) ? 1 : 0;
	}
	my $rc = system(@{$c->{'argv'}});
	return $rc == 0 ? 1 : 0;
}

sub inject($action, @args) {
	# Letting go of everything is two commands on xdotool (keys and buttons),
	# so it does not fit the one-command shape the rest of the actions use.
	if ($action eq 'release') {
		my $backend = backend();
		if ($backend eq 'xdotool') {
			# xdotool takes one key or button per call; a list is read as more
			# commands and the second word is rejected.
			my $ok = 1;
			for my $key (qw/Shift_L Control_L Alt_L Super_L/) {
				$ok = 0 if system('xdotool', 'keyup', $key) != 0;
			}
			for my $button (1, 2, 3) {
				$ok = 0 if system('xdotool', 'mouseup', $button) != 0;
			}
			return $ok;
		}
		if ($backend eq 'dotool') {
			open(my $fh, '|-', 'dotool') or return 0;
			print {$fh} "keyup shift\nkeyup ctrl\nkeyup alt\nkeyup super\n";
			print {$fh} "buttonup left\nbuttonup middle\nbuttonup right\n";
			return close($fh) ? 1 : 0;
		}
		for my $button (qw/left middle right/) {
			&inject('mouseup', $button);
		}
		return 1;
	}
	my $c = &command($action, @args);
	return &run_command($c);
}

# One batch resolves the backend once. backends() stats every installed tool and
# may read a setting, so asking per event made a fast pointer pay that scan for
# every move. The first backend usually serves the whole batch; one that cannot
# perform an action still falls back to the full scan, so a pointer-less backend
# (wtype) does not hide another that can move the pointer.
sub inject_via($backend, $action, @args) {
	return &inject($action, @args) unless defined $backend && length $backend && $backend ne 'none';
	return &inject($action, @args) if $action eq 'release';
	my $c = &command_for($backend, $action, @args);
	return &run_command($c) if $c->{'argv'} && @{$c->{'argv'}};
	return &inject($action, @args);
}

# One process for a whole frame. dotool reads every action from one stdin, and
# xdotool chains commands in one argv (a `type` must stand alone because it takes
# the rest of its arguments). A backend with neither shape (wtype, ydotool) keeps
# one process per action. This matters when a frame carries a click and a drag,
# or several moves a trace event kept apart, not for a single move.
sub inject_batch($backend, $actions) {
	return 0 unless defined $backend && length $backend && $backend ne 'none';
	return 0 unless ref $actions eq 'ARRAY' && @{$actions};
	if ($backend eq 'dotool') {
		my $stdin = '';
		my $count = 0;
		my $applied = 0;
		my $send = sub {
			return 0 unless $count;
			my $n = $count;
			my $ok = &run_command({ argv => ['dotool'], stdin => $stdin });
			$stdin = '';
			$count = 0;
			return $ok ? $n : 0;
		};
		foreach my $a (@{$actions}) {
			my $c = &command_for('dotool', @{$a});
			if ($c->{'stdin'}) {
				$stdin .= $c->{'stdin'};
				$count++;
				next;
			}
			$applied += $send->();
			$applied++ if &inject_via($backend, @{$a});
		}
		$applied += $send->();
		return $applied;
	}
	if ($backend eq 'xdotool') {
		my @argv = ('xdotool');
		my $count = 0;
		my $applied = 0;
		my $send = sub {
			return 0 unless $count;
			my $n = $count;
			my $ok = @argv > 1 ? &run_command({ argv => [@argv] }) : 0;
			@argv = ('xdotool');
			$count = 0;
			return $ok ? $n : 0;
		};
		foreach my $a (@{$actions}) {
			my $action = $a->[0] // '';
			my $c = &command_for('xdotool', @{$a});
			if ($c->{'argv'} && @{$c->{'argv'}} && $action ne 'type') {
				push @argv, @{$c->{'argv'}}[1 .. $#{$c->{'argv'}}];
				$count++;
				next;
			}
			$applied += $send->();
			if ($c->{'argv'} && @{$c->{'argv'}}) {
				$applied++ if &run_command($c);
			}
			else {
				$applied++ if &inject_via($backend, @{$a});
			}
		}
		$applied += $send->();
		return $applied;
	}
	my $applied = 0;
	foreach my $a (@{$actions}) {
		$applied++ if &inject_via($backend, @{$a});
	}
	return $applied;
}

# The physical pointer and keyboard devices on this X server. The virtual XTEST
# devices are where xdotool injects, so they are left out: their events are the
# remote input itself, not the person using this machine. The masters are left
# out too; the slave devices are the hardware.
sub local_devices($list = undef) {
	$list = `xinput list --short 2>/dev/null` unless defined $list;
	my @ids;
	for my $line ( split /\n/, ($list // '') ) {
		next unless $line =~ /\[slave\s+(?:pointer|keyboard)/i;
		next if $line =~ /XTEST/i;
		next if $line =~ /Virtual core/i;
		next unless $line =~ /\bid=(\d+)\b/;
		push @ids, $1;
	}
	return @ids;
}

sub local_input_active($grace = 0.35) {
	return 0 unless $local_input_at;
	return (Time::HiRes::time() - $local_input_at) < $grace ? 1 : 0;
}

# Watch the physical devices for as long as a remote control socket is open.
# `xinput test-xi2 <id>` prints one EVENT line per hardware event; the virtual
# XTEST device that xdotool writes to is not in the list, so an injected move
# never marks local activity. A Wayland session has no xinput rail and returns
# no monitor: the caller keeps the remote frames.
sub local_monitor_start() {
	if ($local_monitor) {
		$local_monitor->{'refs'}++;
		return $local_monitor;
	}
	return undef if wayland_session();
	return undef unless which('xinput');
	ensure_display();
	my @ids = local_devices();
	return undef unless @ids;
	my $reactor = eval { Mojo::IOLoop->singleton->reactor };
	return undef unless $reactor;
	my @handles;
	for my $id (@ids) {
		my $pid = open(my $fh, '-|', 'xinput', 'test-xi2', $id) or next;
		binmode $fh;
		# Read in non-blocking chunks: xinput writes several lines per hardware
		# event, and a line-at-a-time reader on a 1000 Hz mouse would spend the
		# worker's loop on the probe. io() watches both directions; watch() below
		# narrows it to readable.
		$fh->blocking(0);
		$reactor->io($fh => sub {
			my $read = sysread($fh, my $chunk, 65536);
			unless (defined $read) {
				return if $! == EAGAIN || $! == EWOULDBLOCK;
				eval { $reactor->remove($fh) };
				eval { close $fh };
				return;
			}
			if ($read == 0) {
				eval { $reactor->remove($fh) };
				eval { close $fh };
				return;
			}
			$local_input_at = Time::HiRes::time() if $chunk =~ /(?:^|\n)\s*EVENT\b/;
		});
		$reactor->watch($fh, 1, 0);
		push @handles, { fh => $fh, pid => $pid };
	}
	return undef unless @handles;
	$local_monitor = { handles => \@handles, refs => 1 };
	return $local_monitor;
}

sub local_monitor_stop($monitor = undef) {
	$monitor ||= $local_monitor;
	return 0 unless $monitor;
	if (($monitor->{'refs'} || 0) > 1) {
		$monitor->{'refs'}--;
		return 1;
	}
	my $reactor = eval { Mojo::IOLoop->singleton->reactor };
	for my $h ( @{ $monitor->{'handles'} || [] } ) {
		eval { $reactor->remove($h->{'fh'}) } if $reactor;
		kill 'TERM', $h->{'pid'} if $h->{'pid'} && $h->{'pid'} > 1;
		eval { close $h->{'fh'} };
	}
	$local_monitor = undef if $local_monitor && $local_monitor == $monitor;
	$local_input_at = 0;
	return 1;
}

# The X screen the pointer moves in. X11 answers xprop; XWayland still answers
# it on a Wayland session whose compositor has no output IPC (GNOME, KDE), and
# that is the same screen an absolute move addresses.
sub x_screen_geometry() {
	my $s = `xprop -notype -len 16 -root _NET_DESKTOP_GEOMETRY 2>/dev/null`;
	chomp $s;
	return [ $1, $2 ] if $s =~ /=\s*(\d+)\s*,\s*(\d+)/;
	if (which('xdotool')) {
		my $g = `xdotool getdisplaygeometry 2>/dev/null`;
		chomp $g;
		return [ $1, $2 ] if $g =~ /^\s*(\d+)\s+(\d+)\s*$/;
	}
	return undef;
}

# The screen the pointer is measured against. X11 answers xprop; on Wayland the
# compositor owns the outputs, so try the XWayland X screen, then sway's IPC,
# then Hyprland's, then a `teletype: screen_size` setting ("1920x1080"). The
# union of every output is used because an absolute injection addresses the
# whole virtual desktop, not just the first monitor.
sub screen_geometry() {
	discover_wayland_env();
	unless (wayland_session()) {
		my $x = x_screen_geometry();
		return $x if $x;
	}
	if (which('swaymsg')) {
		my $j = `swaymsg -t get_outputs 2>/dev/null`;
		my $outputs = eval { require Mojo::JSON; Mojo::JSON::decode_json($j) } || [];
		my ($w, $h);
		for my $o (@{$outputs}) {
			my $r = $o->{'rect'} || {};
			next unless $r->{'width'} && $r->{'height'};
			my $right  = ($r->{'x'} || 0) + $r->{'width'};
			my $bottom = ($r->{'y'} || 0) + $r->{'height'};
			$w = $right  if !defined $w || $right  > $w;
			$h = $bottom if !defined $h || $bottom > $h;
		}
		return [ $w, $h ] if $w && $h;
	}
	if (which('hyprctl')) {
		my $j = `hyprctl monitors -j 2>/dev/null`;
		my $monitors = eval { require Mojo::JSON; Mojo::JSON::decode_json($j) } || [];
		my ($w, $h);
		for my $m (@{$monitors}) {
			next unless $m->{'width'} && $m->{'height'};
			my $right  = ($m->{'x'} || 0) + $m->{'width'};
			my $bottom = ($m->{'y'} || 0) + $m->{'height'};
			$w = $right  if !defined $w || $right  > $w;
			$h = $bottom if !defined $h || $bottom > $h;
		}
		return [ $w, $h ] if $w && $h;
	}
	# GNOME and KDE do not expose an output list, but XWayland still has the X
	# screen the pointer moves in; it is the last live probe before the manual
	# setting.
	my $x = x_screen_geometry();
	return $x if $x;
	my $set = eval { &subs::setting_grabber({ app => 'teletype', setting => 'screen_size' }) };
	return [ $1, $2 ] if defined $set && $set =~ /^\s*(\d+)\s*x\s*(\d+)\s*$/;
	return undef;
}

# --- clipboard ---------------------------------------------------------------
# Text copied on the far screen has to come back to this one and the other way
# round. X11 and Wayland each have a small tool for it; when none is installed
# a paste still works by typing the text instead.
sub clipboard_read() {
	return JawnOS::Platform::Shell::clipboard_get();
}

sub clipboard_write($text) {
	return JawnOS::Platform::Shell::clipboard_set($text);
}

sub clipboard_image_read() {
	return JawnOS::Platform::Shell::clipboard_image_get();
}

sub clipboard_image_write($mime, $bytes) {
	return JawnOS::Platform::Shell::clipboard_image_set($mime, $bytes);
}

sub clipboard_paste($text) {
	if (clipboard_write($text)) {
		# the owner needs a moment to take the selection before the key arrives
		select(undef, undef, undef, 0.08);
		return inject('key', 'ctrl+v');
	}
	# no clipboard tool: type the text, which is a paste in plain form
	my $bytes = defined $text ? $text : '';
	utf8::encode($bytes) if utf8::is_utf8($bytes);
	return inject('type', $bytes);
}

1;
