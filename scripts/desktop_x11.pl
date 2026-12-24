#!/usr/bin/perl
# OS-level X11 desktop reader for the Guide.
#
# It reads the focused X11 window with xprop/xdotool, captures that window with
# ImageMagick import, runs tesseract OCR, and prints one JSON object: the window
# identity and geometry plus text lines and node boxes in screen coordinates.
# This works for any X client (Chromium, Firefox, a native app) without asking
# the application for an accessibility tree. Pointer and keyboard actions stay
# in perl/remote_input.pl (xdotool on X11); Wayland will use its own backend
# behind the same JSON shape.
#
#   perl scripts/desktop_x11.pl --status
#   perl scripts/desktop_x11.pl --window
#   perl scripts/desktop_x11.pl --read [--timeout SEC] [--max-nodes N]
#   perl scripts/desktop_x11.pl --fixture PATH [--window|--read]
#   perl scripts/desktop_x11.pl --selftest
#
# The fixture is a JSON object with a `window` hash (id, app, class, title, pid,
# left, top, width, height), optional `screen` ({width,height}) and, for --read,
# an `ocr_tsv` string in tesseract's TSV format. It produces the same JSON the
# live reader produces, so the parser and node boxes are tested without a
# display.
use strict;
use warnings;
use utf8;
use FindBin;
use Getopt::Long qw(GetOptions);
use Digest::MD5 qw(md5_hex);
use File::Temp ();
use IPC::Open3 ();
use IO::Select;
use IO::Socket::UNIX ();
use JSON::PP ();
use Symbol qw(gensym);
use Time::HiRes qw(time);

binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');
chdir "$FindBin::Bin/.." or do {
	print JSON::PP->new->canonical->encode({ ok => 0, backend => 'x11', error => "cannot find the jawnos root: $!" }), "\n";
	exit 1;
};

our ($opt_status, $opt_window, $opt_read, $opt_selftest, $opt_help);
our ($opt_fixture, $opt_timeout, $opt_max_nodes, $opt_display);
our ($opt_windows, $opt_act, $opt_target);
GetOptions(
	'status'      => \$opt_status,
	'window'      => \$opt_window,
	'read'        => \$opt_read,
	'windows'     => \$opt_windows,
	'act=s'       => \$opt_act,
	'target=s'    => \$opt_target,
	'selftest'    => \$opt_selftest,
	'help|h'      => \$opt_help,
	'fixture=s'   => \$opt_fixture,
	'timeout=i'   => \$opt_timeout,
	'max-nodes=i' => \$opt_max_nodes,
	'display=s'   => \$opt_display,
) or do {
	print STDERR "usage: perl scripts/desktop_x11.pl [--status|--window|--windows|--read|--act ACTION --target TEXT|--selftest] [--fixture PATH] [--timeout SEC]\n";
	exit 2;
};
if ($opt_help) {
	print <<'USAGE';
usage: perl scripts/desktop_x11.pl [options]

  --status          report X11 tool availability and display
  --window          read the active window's identity and geometry
  --windows         list the X11 client windows (identity, title, bounds, active, minimized)
  --read            read the active window plus OCR text and node boxes (default)
  --act ACTION      minimize, maximize, unmaximize, restore, activate or close_window a window (with --target)
  --target TEXT     an app name, class, title or window id; empty or that/this/it means the active window
  --fixture PATH    read a JSON fixture instead of the live X11 display
  --timeout SEC     timeout for each helper command (default 10)
  --max-nodes N     cap OCR nodes returned (default 120)
  --display DISPLAY X display (defaults to DISPLAY, then :0 when present)
  --selftest        run the built-in parser and grouping checks
  --help            this text
USAGE
	exit 0;
}

my $DEFAULT_TIMEOUT = 10;
my $MAX_OCR_BYTES = 524288;

sub trim {
	my ($s) = @_;
	return '' unless defined $s && !ref $s;
	$s =~ s/^\s+|\s+$//g;
	return $s;
}

sub say_json {
	my ($value) = @_;
	print JSON::PP->new->utf8->canonical->allow_nonref->encode($value), "\n";
}

sub which {
	my ($name) = @_;
	return '' unless defined $name && length $name;
	for my $dir ( split /:/, ($ENV{'PATH'} || '/usr/local/bin:/usr/bin:/bin') ) {
		next unless length $dir;
		return "$dir/$name" if -f "$dir/$name" && -x "$dir/$name";
	}
	return '';
}

# Resolve a display the same way remote_input.pl does: the environment first,
# then the X0 socket and the login user's authority, because a Manager worker
# started from a service often has no DISPLAY.
sub resolve_display {
	my $want = trim($opt_display // '');
	$want = trim($ENV{'DISPLAY'} // '') unless length $want;
	unless (length $want) {
		if (-S '/tmp/.X11-unix/X0') {
			$want = ':0';
		}
	}
	if (length $want && !length($ENV{'DISPLAY'} // '')) {
		$ENV{'DISPLAY'} = $want;
	}
	if (length $want && !length($ENV{'XAUTHORITY'} // '')) {
		my $home = $ENV{'HOME'} // '';
		if (length $home && -r "$home/.Xauthority") {
			$ENV{'XAUTHORITY'} = "$home/.Xauthority";
		}
	}
	return $want;
}

# --- Sway backend -----------------------------------------------------------
# Under Sway there is no X11 window manager to ask: the compositor's own tree
# and swaymsg answer, grim captures, and tesseract reads the picture. The
# Manager worker often has only XDG_RUNTIME_DIR in its environment, so find
# the session socket/display there before calling swaymsg or grim.
sub resolve_sway_session {
	my $uid = $<;
	my $runtime = trim($ENV{'XDG_RUNTIME_DIR'} // '');
	$runtime = "/run/user/$uid" if !length($runtime) && -d "/run/user/$uid";
	if (length $runtime) {
		$ENV{'XDG_RUNTIME_DIR'} = $runtime unless length($ENV{'XDG_RUNTIME_DIR'} // '');
		if (!length($ENV{'SWAYSOCK'} // '')) {
			for my $sock ( glob("$runtime/sway-ipc.*.sock") ) {
				next unless -S $sock;
				$ENV{'SWAYSOCK'} = $sock;
				last;
			}
		}
		if (!length($ENV{'WAYLAND_DISPLAY'} // '')) {
			for my $path ( glob("$runtime/wayland-*") ) {
				next if $path =~ /\.lock$/;
				next unless -S $path;
				$ENV{'WAYLAND_DISPLAY'} = (split m{/}, $path)[-1];
				last;
			}
		}
	}
	return length($ENV{'SWAYSOCK'} // '') ? 1 : 0;
}

sub resolve_compositor_socket {
	my $explicit = trim($ENV{'JAWNOS_COMPOSITOR_SOCKET'} // '');
	return $explicit if length $explicit && -S $explicit;
	my $uid = $<;
	my $runtime = trim($ENV{'XDG_RUNTIME_DIR'} // '');
	$runtime = "/run/user/$uid" if !length($runtime) && -d "/run/user/$uid";
	if (length $runtime) {
		$ENV{'XDG_RUNTIME_DIR'} = $runtime unless length($ENV{'XDG_RUNTIME_DIR'} // '');
		my $path = "$runtime/jawnos-compositor.sock";
		return $path if -S $path;
	}
	return '';
}

sub desktop_backend {
	my $want = lc trim($ENV{'JAWNOS_DESKTOP_BACKEND'} // '');
	return 'x11' if $want eq 'x11';
	return 'jawnos' if $want eq 'jawnos' && length resolve_compositor_socket();
	return 'sway' if $want eq 'sway' && resolve_sway_session();
	return 'jawnos' if !length($want) && length resolve_compositor_socket();
	if (length which('swaymsg')) {
		if (resolve_sway_session()) {
			my $desk = lc($ENV{'XDG_CURRENT_DESKTOP'} // '');
			my $way = trim($ENV{'WAYLAND_DISPLAY'} // '');
			return 'sway' if $desk =~ /sway/ || length $way;
		}
	}
	return 'x11';
}

my %SWAY_SKIP_APPS = map { $_ => 1 } qw(
	jawnos-voice-widget jawnos-voice jawnos-shell jawnos-session
);

# One get_tree answer as the window list --windows/--act use (same row shape
# as the X11 reader). Leaf con/floating_con nodes with an app id or X11 class
# are windows; the desktop ornament and bar are skipped.
sub parse_sway_windows {
	my ($tree) = @_;
	my (@rows, $active_id);
	$active_id = 0;
	my $walk;
	$walk = sub {
		my ($node) = @_;
		return unless ref $node eq 'HASH';
		my $type = $node->{'type'} // '';
		if ($type eq 'con' || $type eq 'floating_con') {
			my $id = int($node->{'id'} // 0);
			my $app_id = trim($node->{'app_id'} // '');
			my $props = ref $node->{'window_properties'} eq 'HASH' ? $node->{'window_properties'} : {};
			my $klass = trim($props->{'class'} // '');
			my $instance = trim($props->{'instance'} // '');
			my $key = length $app_id ? $app_id : (length $klass ? $klass : $instance);
			my $rect = ref $node->{'rect'} eq 'HASH' ? $node->{'rect'} : {};
			my ($l, $t, $w, $h) = map { int($rect->{$_} // 0) } qw(x y width height);
			if ($id && length($key) && !$SWAY_SKIP_APPS{$key} && $w > 0 && $h > 0) {
				my $focused = $node->{'focused'} ? 1 : 0;
				my $visible = exists $node->{'visible'} ? ($node->{'visible'} ? 1 : 0) : 1;
				# Sway keeps scratchpad_state on a window after scratchpad show,
				# so hidden (another workspace / the scratchpad) is the visible bit.
				my $minimized = $visible ? 0 : 1;
				my $floating = ($type eq 'floating_con' || ($node->{'floating'} // '') =~ /on$/) ? 1 : 0;
				push @rows, {
					id => $id,
					app => length $app_id ? $app_id : (length $klass ? $klass : $instance),
					class => length $klass ? $klass : (length $instance ? $instance : $app_id),
					title => trim($node->{'name'} // ''),
					pid => int($node->{'pid'} // 0),
					active => $focused,
					minimized => $minimized,
					floating => $floating,
					window => {
						id => $id, left => $l, top => $t, width => $w, height => $h,
						right => $l + $w, bottom => $t + $h,
					},
					window_bounds => [ $l, $t, $l + $w, $t + $h ],
				};
				$active_id = $id if $focused;
			}
		}
		for my $k (qw(nodes floating_nodes)) {
			my $children = $node->{$k};
			next unless ref $children eq 'ARRAY';
			$walk->($_) for @{$children};
		}
	};
	$walk->($tree);
	return (\@rows, $active_id);
}

sub parse_sway_outputs {
	my ($outputs) = @_;
	return undef unless ref $outputs eq 'ARRAY';
	my $fallback;
	for my $o ( @{$outputs} ) {
		next unless ref $o eq 'HASH';
		my $rect = ref $o->{'rect'} eq 'HASH' ? $o->{'rect'} : {};
		my ($w, $h) = (int($rect->{'width'} // 0), int($rect->{'height'} // 0));
		next unless $w > 0 && $h > 0;
		my $screen = { width => $w, height => $h };
		return $screen if $o->{'focused'} || $o->{'active'};
		$fallback ||= $screen;
	}
	return $fallback;
}

my %SWAY_WINDOW_ACTION = (
	activate => 'focus',
	close_window => 'kill',
	minimize => 'move scratchpad',
	maximize => 'fullscreen enable',
	unmaximize => 'fullscreen disable',
);

sub sway_action_command {
	my ($act, $wid, $minimized) = @_;
	my $cmd = $act eq 'restore'
		? ($minimized ? 'scratchpad show' : 'focus')
		: $SWAY_WINDOW_ACTION{$act};
	return undef unless defined $cmd && int($wid) > 0;
	return '[con_id=' . int($wid) . '] ' . $cmd;
}

# --- JawnOS compositor backend --------------------------------------------
# When the JawnOS compositor is running, its user-only window socket answers
# the same window list and actions the Sway backend gets from swaymsg. Screen
# capture snapshots the window's scene tree (subsurfaces and popups included)
# as a PPM for tesseract.
my %COMPOSITOR_SKIP_APPS = map { $_ => 1 } qw(
	jawnos-voice-widget jawnos-voice jawnos-shell jawnos-session
);

sub parse_compositor_windows {
	my ($payload) = @_;
	my (@rows, $active_id, $screen);
	$active_id = 0;
	return (\@rows, $active_id, $screen) unless ref $payload eq 'HASH';
	my $active_desk = int($payload->{'active_desk'} // 0);
	my $usable = ref $payload->{'usable'} eq 'ARRAY' ? $payload->{'usable'} : [];
	my ($sw, $sh) = (int($usable->[2] // 0), int($usable->[3] // 0));
	$screen = { width => $sw, height => $sh } if $sw > 0 && $sh > 0;
	my $wins = ref $payload->{'windows'} eq 'ARRAY' ? $payload->{'windows'} : [];
	for my $w ( @{$wins} ) {
		next unless ref $w eq 'HASH';
		my $kind = (($w->{'kind'} // '') eq 'page') ? 'page' : 'native';
		my $id = $kind eq 'page' ? trim($w->{'id'} // '') : int($w->{'id'} // 0);
		my $app = trim($w->{'app'} // '');
		next unless length($id) && $id ne '0' && length $app && !$COMPOSITOR_SKIP_APPS{$app};
		my ($l, $t, $ww, $hh) = map { int($w->{$_} // 0) } qw(x y w h);
		next unless $ww > 0 && $hh > 0;
		my $focused = $w->{'focused'} ? 1 : 0;
		my $desk = int($w->{'desk'} // $active_desk);
		my $minimized = $kind eq 'page'
			? (!$w->{'visible'} ? 1 : 0)
			: ((!$w->{'mapped'} || $w->{'minimized'}
				|| ($active_desk && $desk && $desk != $active_desk)) ? 1 : 0);
		push @rows, {
			id => $id,
			kind => $kind,
			($kind eq 'page' ? (page_id => $id) : ()),
			app => $app,
			class => $app,
			title => trim($w->{'name'} // $w->{'title'} // ''),
			pid => 0,
			active => $focused,
			minimized => $minimized,
			fullscreen => $w->{'fullscreen'} ? 1 : 0,
			visible => ($kind eq 'page'
				? ($w->{'visible'} ? 1 : 0)
				: ($minimized ? 0 : 1)),
			surface => ($w->{'surface'} ? 1 : 0),
			occluded => ($w->{'occluded'} ? 1 : 0),
			floating => $w->{'floating'} ? 1 : 0,
			window => {
				id => $id, left => $l, top => $t, width => $ww, height => $hh,
				right => $l + $ww, bottom => $t + $hh,
			},
			window_bounds => [ $l, $t, $l + $ww, $t + $hh ],
		};
		$active_id = $id if $focused;
	}
	return (\@rows, $active_id, $screen);
}

sub compositor_action_command {
	my ($act, $wid, $minimized, $kind, $fullscreen) = @_;
	$kind ||= 'native';
	if ($kind eq 'page') {
		my $id = trim($wid // '');
		return undef unless length $id;
		return "page-focus $id"
			if $act eq 'activate' || $act eq 'focus';
		return ($minimized ? "page-action $id minimize" : "page-focus $id")
			if $act eq 'restore';
		return "page-action $id close" if $act eq 'close_window';
		return "page-action $id minimize" if $act eq 'minimize';
		return $fullscreen ? '' : "page-action $id fullscreen"
			if $act eq 'maximize';
		return $fullscreen ? "page-action $id fullscreen" : ''
			if $act eq 'unmaximize';
		return undef;
	}
	my $id = int($wid // 0);
	return undef unless $id > 0;
	return "focus $id" if $act eq 'activate';
	return "close $id" if $act eq 'close_window';
	return "minimize $id" if $act eq 'minimize';
	return $minimized ? "minimize $id 0" : "focus $id" if $act eq 'restore';
	return $fullscreen ? '' : "fullscreen $id" if $act eq 'maximize';
	return $fullscreen ? "fullscreen $id" : '' if $act eq 'unmaximize';
	return undef;
}

sub compositor_reply {
	my ($line) = @_;
	my $data = eval { JSON::PP->new->utf8->decode($line) };
	return { ok => 0, error => 'The JawnOS compositor returned invalid JSON.' }
		unless ref $data eq 'HASH';
	return { ok => 0, error => trim($data->{'error'} // '')
			|| 'The JawnOS compositor refused the request.' }
		unless ($data->{'ok'} // 0);
	return { ok => 1, data => $data };
}

sub compositor_request {
	my ($command, $timeout) = @_;
	my $path = resolve_compositor_socket();
	return { ok => 0, error => 'No JawnOS compositor socket is available.' }
		unless length $path;
	my $sock = IO::Socket::UNIX->new(Peer => $path);
	return { ok => 0, error => 'Could not connect to the JawnOS compositor socket.' }
		unless $sock;
	$sock->autoflush(1);
	print $sock "$command\n";
	my $wait = defined $timeout && $timeout > 0 ? $timeout : $DEFAULT_TIMEOUT;
	my $select = IO::Select->new($sock);
	my $line = $select->can_read($wait) ? (<$sock> // '') : '';
	close $sock;
	return { ok => 0, error => 'The JawnOS compositor did not answer.' }
		unless length $line;
	return compositor_reply($line);
}

sub run_capture {
	my ($timeout, @cmd) = @_;
	$timeout = $DEFAULT_TIMEOUT unless defined $timeout && $timeout > 0;
	my $err = gensym();
	my ($in, $out);
	my $pid = eval { IPC::Open3::open3($in, $out, $err, @cmd) };
	return { ok => 0, error => 'could not start ' . ($cmd[0] // 'helper') . ': ' . ($@ || 'open failed') }
		unless $pid;
	close $in;
	my $select = IO::Select->new($out, $err);
	my ($stdout, $stderr, $capped) = ('', '', 0);
	my $deadline = time + $timeout;
	while ($select->count) {
		my $left = $deadline - time;
		last if $left <= 0;
		my @ready = $select->can_read($left > 0.2 ? 0.2 : $left);
		foreach my $fh ( @ready ) {
			my $chunk;
			my $n = sysread($fh, $chunk, 65536);
			if (!defined $n || !$n) { $select->remove($fh); next; }
			if ($fh == $out) {
				$stdout .= $chunk;
				if (length($stdout) > $MAX_OCR_BYTES) {
					$stdout = substr($stdout, 0, $MAX_OCR_BYTES);
					$capped = 1;
				}
			}
			else {
				$stderr .= $chunk;
				$stderr = substr($stderr, 0, 4096) if length($stderr) > 4096;
			}
		}
	}
	my $timed_out = 0;
	if ($select->count) {
		$timed_out = 1;
		kill 'TERM', $pid;
		kill 'KILL', $pid;
	}
	close $out;
	close $err;
	waitpid($pid, 0);
	my $status = $? == -1 ? 127 : ($? & 127 ? 128 + ($? & 127) : ($? >> 8));
	return {
		ok => 1, stdout => $stdout, stderr => $stderr,
		status => $status, timed_out => $timed_out, capped => $capped,
	};
}

sub parse_geometry {
	my ($text) = @_;
	my %fields;
	for my $line ( split /\n/, (defined $text ? $text : '') ) {
		$line = trim($line);
		next unless length $line;
		if ($line =~ /^([A-Za-z0-9_ -]+?)\s*[:=]\s*(.*)$/) {
			my ($key, $value) = (lc trim($1), trim($2));
			$fields{$key} = $value;
		}
	}
	my %alias = (
		left   => [ 'absolute upper-left x', 'x', 'left' ],
		top    => [ 'absolute upper-left y', 'y', 'top' ],
		width  => [ 'width', 'w' ],
		height => [ 'height', 'h' ],
	);
	my %out;
	for my $name ( keys %alias ) {
		for my $key ( @{ $alias{$name} } ) {
			next unless exists $fields{$key};
			$out{$name} = int($fields{$key}) if $fields{$key} =~ /^-?\d+$/;
			last;
		}
	}
	return undef unless defined $out{'left'} && defined $out{'top'}
		&& defined $out{'width'} && defined $out{'height'};
	return undef if $out{'width'} <= 0 || $out{'height'} <= 0;
	return \%out;
}

sub parse_xprop {
	my ($text) = @_;
	my %out = ( class => '', app => '', title => '', pid => 0, state => [], types => [] );
	for my $line ( split /\n/, (defined $text ? $text : '') ) {
		$line = trim($line);
		next unless length $line;
		next unless $line =~ /^([A-Za-z0-9_]+)(?:\([^)]*\))?\s*=\s*(.*)$/;
		my ($name, $raw) = ($1, trim($2));
		if ($name eq 'WM_CLASS') {
			my @quoted;
			while ($raw =~ /"((?:[^"\\]|\\.)*)"/g) {
				my $v = $1;
				$v =~ s/\\"/"/g;
				$v =~ s/\\\\/\\/g;
				push @quoted, $v;
			}
			$out{'class'} = $quoted[0] if @quoted;
			$out{'app'} = $quoted[-1] if @quoted;
			$out{'app'} = $raw unless @quoted;
		}
		elsif ($name eq '_NET_WM_NAME' || $name eq 'WM_NAME') {
			if (!length $out{'title'}) {
				my ($v) = $raw =~ /"((?:[^"\\]|\\.)*)"/;
				$v = $raw unless defined $v;
				$v =~ s/\\"/"/g if defined $v;
				$v =~ s/\\\\/\\/g if defined $v;
				$out{'title'} = $v;
			}
		}
		elsif ($name eq '_NET_WM_PID') {
			$out{'pid'} = int($1) if $raw =~ /^(\d+)/;
		}
		elsif ($name eq '_NET_WM_STATE') {
			$out{'state'} = [ grep { length } map { trim($_) } split /,/, $raw ];
		}
		elsif ($name eq '_NET_WM_WINDOW_TYPE') {
			$out{'types'} = [ grep { length } map { trim($_) } split /,/, $raw ];
		}
	}
	return \%out;
}

sub parse_active_window_id {
	my ($text) = @_;
	my $raw = defined $text ? $text : '';
	my $id = '';
	if ($raw =~ /window id #\s*(0x[0-9a-fA-F]+|\d+)/) {
		$id = $1;
	}
	elsif ($raw =~ /^\s*(0x[0-9a-fA-F]+|\d+)\s*$/) {
		$id = $1;
	}
	return 0 unless length $id;
	return $id =~ /^0x/i ? hex($id) : int($id);
}

sub parse_screen_size {
	my ($text) = @_;
	my $raw = defined $text ? $text : '';
	if ($raw =~ /^\s*(\d+)\s+(\d+)\s*$/) {
		return { width => int($1), height => int($2) };
	}
	if ($raw =~ /dimensions:\s*(\d+)x(\d+)/i) {
		return { width => int($1), height => int($2) };
	}
	return undef;
}

# Group tesseract TSV words into line nodes in screen coordinates. Each node's
# id is a hash of its text and rectangle, so a stale id fails closed if the
# screen moved instead of clicking the wrong place.
sub parse_ocr_tsv {
	my ($tsv, $left_offset, $top_offset, $max_nodes) = @_;
	$left_offset ||= 0;
	$top_offset ||= 0;
	$max_nodes ||= 120;
	my %lines;
	my $order = 0;
	for my $row ( split /\r?\n/, (defined $tsv ? $tsv : '') ) {
		next unless length $row;
		my @f = split /\t/, $row, -1;
		next unless @f >= 12;
		next unless $f[0] =~ /^\d+$/ && $f[0] == 5;
		my ($block, $par, $line, $word) = map { int($_ || 0) } @f[2 .. 5];
		my ($x, $y, $w, $h) = map { int($_ || 0) } @f[6 .. 9];
		my $conf = $f[10] =~ /^-?\d+(?:\.\d+)?$/ ? $f[10] + 0 : 0;
		my $text_text = trim(join("\t", @f[11 .. $#f]));
		next unless length $text_text;
		next if $conf < 20;
		next if $w < 2 || $h < 2;
		my $key = join(':', $block, $par, $line);
		my $slot = $lines{$key} ||= {
			order => $order++,
			words => [],
			left => $x, top => $y, right => $x + $w, bottom => $y + $h,
		};
		push @{ $slot->{'words'} }, [ $word, $text_text, $x, $y, $w, $h ];
		$slot->{'left'} = $x if $x < $slot->{'left'};
		$slot->{'top'} = $y if $y < $slot->{'top'};
		$slot->{'right'} = $x + $w if $x + $w > $slot->{'right'};
		$slot->{'bottom'} = $y + $h if $y + $h > $slot->{'bottom'};
	}
	my @ordered = sort {
		$lines{$a}->{'top'} <=> $lines{$b}->{'top'}
			|| $lines{$a}->{'left'} <=> $lines{$b}->{'left'}
			|| $lines{$a}->{'order'} <=> $lines{$b}->{'order'}
	} keys %lines;
	my (@nodes, @text_lines, %seen);
	for my $key ( @ordered ) {
		my $slot = $lines{$key};
		my $words = $slot->{'words'};
		@$words = sort { $a->[0] <=> $b->[0] } @$words;
		my $label = trim(join(' ', map { $_->[1] } @$words));
		next unless length $label;
		my $left = $slot->{'left'} + $left_offset;
		my $top = $slot->{'top'} + $top_offset;
		my $right = $slot->{'right'} + $left_offset;
		my $bottom = $slot->{'bottom'} + $top_offset;
		my $md5_input = join("\x1f", 'text', $label, $left, $top, $right, $bottom);
		utf8::encode($md5_input) if utf8::is_utf8($md5_input);
		my $id = 'x' . substr(md5_hex($md5_input), 0, 8);
		next if $seen{$id}++;
		push @text_lines, $label;
		if (@nodes < $max_nodes) {
			my @word_boxes = map {
				{
					text => $_->[1],
					left => $_->[2] + $left_offset,
					top => $_->[3] + $top_offset,
					right => $_->[2] + $_->[4] + $left_offset,
					bottom => $_->[3] + $_->[5] + $top_offset,
				}
			} @$words;
			push @nodes, {
				id => $id, role => 'text', name => $label, text => $label,
				left => $left, top => $top, right => $right, bottom => $bottom,
				words => \@word_boxes,
				source => 'ocr',
			};
		}
	}
	my $text = join("\n", @text_lines);
	$text = substr($text, 0, 8000) . '…' if length($text) > 8000;
	return (\@nodes, \@text_lines, $text);
}

sub parse_client_list {
	my ($text) = @_;
	my $raw = defined $text ? $text : '';
	if ($raw =~ /=\s*(.*)$/s) { $raw = $1; }
	my @ids;
	for my $tok ( $raw =~ /0x[0-9a-fA-F]+|\d+/g ) {
		my $id = $tok =~ /^0x/i ? hex($tok) : int($tok);
		push @ids, $id if $id > 0;
	}
	return @ids;
}

my %WINDOW_ACTIVE_WORD = map { $_ => 1 } qw(
	that this it active current focus focused window
	active_window current_window this_window that_window focused_window front
);

sub match_window {
	my ($windows, $target, $active_id) = @_;
	my $t = lc trim($target // '');
	$t =~ s/\s+(?:please|now|thanks|thank\s+you)$//;
	1 while $t =~ s/^on\s+// || $t =~ s/^(?:the|a|an|my)\s+//;
	$t =~ s/\s+window$// if $t =~ /\s/;
	# The speech-to-text ear writes these names its own way.
	$t =~ s/\b(?:john|jon|jawn)\s+os\b/jawnos/g;
	$t =~ s/\b(?:z|zed|zee|said)\s+editor\b/zed/g;
	$t =~ s/^(?:said|sed)$/zed/;
	$t = trim($t);
	my @list = ref $windows eq 'ARRAY' ? @{$windows} : ();
	unless (length $t) {
		$t = 'that';
	}
	if ($WINDOW_ACTIVE_WORD{$t}) {
		my ($win) = grep { ref $_ eq 'HASH' && $_->{'active'} } @list;
		return { window => $win } if $win;
		return { error => 'no_active_window' };
	}
	if ($t =~ /^(0x[0-9a-f]+|\d+)$/i) {
		my $want_id = $1 =~ /^0x/i ? hex($1) : int($1);
		my ($win) = grep { ref $_ eq 'HASH' && int($_->{'id'} || 0) == $want_id } @list;
		return $win ? { window => $win } : { error => 'window_not_found' };
	}
	{ my ($by_id) = grep { ref $_ eq 'HASH' && ('' . ($_->{'id'} // '')) eq $t } @list;
		return { window => $by_id } if $by_id; }
	my @tokens = grep { length $_ >= 2 } ($t =~ /[a-z0-9]+/g);
	my @scored;
	for my $i ( 0 .. $#list ) {
		my $w = $list[$i];
		next unless ref $w eq 'HASH';
		my %f = (
			app => lc($w->{'app'} // ''),
			class => lc($w->{'class'} // ''),
			title => lc($w->{'title'} // ''),
		);
		my $score = 0;
		for my $value ( values %f ) {
			next unless length $value;
			if ($value eq $t) { $score = 100; last; }
			if (index($value, $t) >= 0 || index($t, $value) >= 0) {
				my $s = 80 + length($value);
				$score = $s if $s > $score;
			}
		}
		if (!$score && @tokens) {
			my $best = 0;
			for my $value ( values %f ) {
				next unless length $value;
				my $hits = 0;
				for my $tok ( @tokens ) { $hits++ if index($value, $tok) >= 0; }
				next unless $hits;
				my $s = 50 * $hits / scalar(@tokens);
				$s += 5 if $hits == scalar(@tokens);
				$best = $s if $s > $best;
			}
			$score = $best;
		}
		next if $score < 45;
		push @scored, [ $score, ($w->{'active'} ? 1 : 0), $i, $w ];
	}
	return { error => 'window_not_found' } unless @scored;
	@scored = sort { $b->[0] <=> $a->[0] || $b->[1] <=> $a->[1] || $b->[2] <=> $a->[2] } @scored;
	return { window => $scored[0]->[3] };
}

sub fixture_windows {
	my ($data) = @_;
	my $raw_list;
	if (ref $data->{'windows'} eq 'ARRAY') { $raw_list = $data->{'windows'}; }
	elsif (ref $data->{'window'} eq 'HASH') {
		$raw_list = [ { %{ $data->{'window'} }, active => 1 } ];
	}
	else { $raw_list = []; }
	my @out;
	for my $raw ( @{$raw_list} ) {
		next unless ref $raw eq 'HASH';
		my $id = int($raw->{'id'} // 0);
		next unless $id;
		my $left = int($raw->{'left'} // 0);
		my $top = int($raw->{'top'} // 0);
		my $width = int($raw->{'width'} // 0);
		my $height = int($raw->{'height'} // 0);
		next unless $width > 0 && $height > 0;
		my @state = ref $raw->{'state'} eq 'ARRAY' ? @{ $raw->{'state'} } : ();
		my $minimized = $raw->{'minimized'} ? 1 : grep { $_ eq '_NET_WM_STATE_HIDDEN' } @state;
		push @out, {
			id => $id, app => $raw->{'app'} // '', class => $raw->{'class'} // '',
			title => $raw->{'title'} // $raw->{'window_title'} // '',
			pid => int($raw->{'pid'} // 0),
			active => $raw->{'active'} ? 1 : 0,
			minimized => $minimized ? 1 : 0,
			window => {
				id => $id, left => $left, top => $top, width => $width, height => $height,
				right => $left + $width, bottom => $top + $height,
			},
			window_bounds => [ $left, $top, $left + $width, $top + $height ],
		};
	}
	return \@out;
}

sub live_windows {
	my $display = resolve_display();
	return { ok => 0, backend => 'x11', supported => 0, error => 'No X11 display is available on this machine.' }
		unless length $display;
	my $xdotool = which('xdotool');
	my $xprop = which('xprop');
	my @missing;
	push @missing, 'xdotool' unless length $xdotool;
	push @missing, 'xprop' unless length $xprop;
	return { ok => 0, backend => 'x11', supported => 0, error => 'Missing X11 readers: ' . join(', ', @missing) . '.' }
		if @missing;
	my $timeout = defined $opt_timeout && $opt_timeout > 0 ? $opt_timeout : $DEFAULT_TIMEOUT;
	my $active_run = run_capture($timeout, $xdotool, 'getactivewindow');
	my $active_id = 0;
	if ($active_run->{'ok'} && !$active_run->{'timed_out'} && ($active_run->{'status'} || 0) == 0) {
		$active_id = parse_active_window_id($active_run->{'stdout'});
	}
	unless ($active_id) {
		my $root = run_capture($timeout, $xprop, '-root', '_NET_ACTIVE_WINDOW');
		$active_id = parse_active_window_id($root->{'stdout'}) if $root->{'ok'};
	}
	my @ids;
	for my $prop_name ( '_NET_CLIENT_LIST_STACKING', '_NET_CLIENT_LIST' ) {
		my $run = run_capture($timeout, $xprop, '-root', $prop_name);
		@ids = parse_client_list($run->{'stdout'}) if $run->{'ok'};
		last if @ids;
	}
	my (@wins, %seen);
	for my $wid ( @ids ) {
		next if $seen{$wid}++;
		last if @wins >= 128;
		my $prop_run = run_capture($timeout, $xprop, '-id', $wid,
			'WM_CLASS', '_NET_WM_NAME', 'WM_NAME', '_NET_WM_PID', '_NET_WM_STATE', '_NET_WM_WINDOW_TYPE');
		my $props = parse_xprop($prop_run->{'stdout'});
		my $skip_type = 0;
		foreach my $type ( @{ $props->{'types'} || [] } ) {
			if ($type =~ /_NET_WM_WINDOW_TYPE_(?:DESKTOP|DOCK|TOOLBAR|MENU|UTILITY|SPLASH|NOTIFICATION|POPUP_MENU|DROPDOWN_MENU|TOOLTIP|COMBO|DND)$/) {
				$skip_type = 1;
				last;
			}
		}
		next if $skip_type;
		my $geo_run = run_capture($timeout, $xdotool, 'getwindowgeometry', '--shell', $wid);
		my $geo = parse_geometry($geo_run->{'stdout'});
		next unless $geo;
		next if $geo->{'width'} < 20 || $geo->{'height'} < 20;
		my $minimized = grep { $_ eq '_NET_WM_STATE_HIDDEN' } @{ $props->{'state'} || [] };
		my $focused = grep { $_ eq '_NET_WM_STATE_FOCUSED' } @{ $props->{'state'} || [] };
		my $active = ($active_id && $wid == $active_id) || $focused ? 1 : 0;
		push @wins, {
			id => $wid, app => $props->{'app'} // '', class => $props->{'class'} // '',
			title => $props->{'title'} // '', pid => int($props->{'pid'} || 0),
			active => $active, minimized => $minimized ? 1 : 0,
			window => {
				id => $wid, left => $geo->{'left'}, top => $geo->{'top'},
				width => $geo->{'width'}, height => $geo->{'height'},
				right => $geo->{'left'} + $geo->{'width'}, bottom => $geo->{'top'} + $geo->{'height'},
			},
			window_bounds => [ $geo->{'left'}, $geo->{'top'},
				$geo->{'left'} + $geo->{'width'}, $geo->{'top'} + $geo->{'height'} ],
		};
	}
	my $screen_run = run_capture($timeout, $xdotool, 'getdisplaygeometry');
	my $screen = parse_screen_size($screen_run->{'stdout'});
	return {
		ok => 1, backend => 'x11', service_connected => 1,
		active_window_id => $active_id, windows => \@wins,
		(defined $screen ? (screen => $screen) : ()),
	};
}

sub sway_run_json {
	my ($args, $timeout) = @_;
	my $swaymsg = which('swaymsg');
	return { ok => 0, error => 'swaymsg is not installed.' } unless length $swaymsg;
	my $run = run_capture($timeout, $swaymsg, @{$args});
	if (!$run->{'ok'} || $run->{'timed_out'} || ($run->{'status'} || 0) != 0) {
		return { ok => 0, error => trim($run->{'stderr'} || $run->{'error'} || 'swaymsg failed') };
	}
	my $data = eval { JSON::PP->new->utf8->decode($run->{'stdout'} // '') };
	return { ok => 0, error => 'swaymsg returned invalid JSON.' } unless defined $data;
	return { ok => 1, data => $data };
}

sub live_sway_windows {
	resolve_sway_session();
	unless (length which('swaymsg')) {
		return { ok => 0, backend => 'sway', supported => 0, error => 'swaymsg is not installed.' };
	}
	my $timeout = defined $opt_timeout && $opt_timeout > 0 ? $opt_timeout : $DEFAULT_TIMEOUT;
	my $tree = sway_run_json([ '-t', 'get_tree' ], $timeout);
	unless ($tree->{'ok'}) {
		return { ok => 0, backend => 'sway', supported => length($ENV{'SWAYSOCK'} // '') ? 1 : 0,
			error => $tree->{'error'} || 'The Sway tree did not answer.' };
	}
	my $outs = sway_run_json([ '-t', 'get_outputs' ], $timeout);
	my $screen = $outs->{'ok'} ? parse_sway_outputs($outs->{'data'}) : undef;
	my ($rows, $active) = parse_sway_windows($tree->{'data'});
	return {
		ok => 1, backend => 'sway', service_connected => 1,
		active_window_id => $active || 0, windows => $rows,
		(defined $screen ? (screen => $screen) : ()),
	};
}

sub live_sway_window_info {
	resolve_sway_session();
	unless (length which('swaymsg')) {
		return { ok => 0, backend => 'sway', supported => 0, error => 'swaymsg is not installed.' };
	}
	my $display = trim($ENV{'WAYLAND_DISPLAY'} // '') || 'sway';
	my $timeout = defined $opt_timeout && $opt_timeout > 0 ? $opt_timeout : $DEFAULT_TIMEOUT;
	my $tree = sway_run_json([ '-t', 'get_tree' ], $timeout);
	unless ($tree->{'ok'}) {
		return { ok => 0, backend => 'sway', supported => 1, display => $display,
			error => $tree->{'error'} || 'The Sway tree did not answer.' };
	}
	my $outs = sway_run_json([ '-t', 'get_outputs' ], $timeout);
	my $screen = $outs->{'ok'} ? parse_sway_outputs($outs->{'data'}) : undef;
	my ($rows, $active) = parse_sway_windows($tree->{'data'});
	my ($win) = grep { int($_->{'id'} // 0) == int($active || 0) } @{$rows};
	return { ok => 0, backend => 'sway', supported => 1, display => $display, error => 'no_active_window' }
		unless $win;
	return {
		ok => 1, backend => 'sway', supported => 1, service_connected => 1, display => $display,
		window_id => $win->{'id'}, package => $win->{'class'}, class => $win->{'class'},
		app => $win->{'app'}, window_title => $win->{'title'}, pid => $win->{'pid'},
		window => $win->{'window'}, window_bounds => $win->{'window_bounds'},
		screen => $screen || { width => 0, height => 0 },
	};
}

sub live_sway_ocr_tsv {
	my ($info, $timeout) = @_;
	my $grim = which('grim');
	my $tesseract = which('tesseract');
	my @missing;
	push @missing, 'grim' unless length $grim;
	push @missing, 'tesseract' unless length $tesseract;
	return (undef, 'Missing Sway screen readers: ' . join(', ', @missing) . '.', '') if @missing;
	resolve_sway_session();
	my $tmp = File::Temp->newdir(CLEANUP => 1);
	my $png = "$tmp/window.png";
	my $w = ref $info->{'window'} eq 'HASH' ? $info->{'window'} : {};
	my ($l, $t, $ww, $hh) = map { int($w->{$_} // 0) } qw(left top width height);
	my $screen = ref $info->{'screen'} eq 'HASH' ? $info->{'screen'} : {};
	my ($sw, $sh) = (int($screen->{'width'} // 0), int($screen->{'height'} // 0));
	if ($ww > 0 && $hh > 0 && $sw > 0 && $sh > 0) {
		$l = 0 if $l < 0;
		$t = 0 if $t < 0;
		$ww = $sw - $l if $l + $ww > $sw;
		$hh = $sh - $t if $t + $hh > $sh;
	}
	my $mode = 'window';
	my ($shot_ok, $why) = (0, '');
	if ($ww > 0 && $hh > 0) {
		my $geom = "$l,$t ${ww}x${hh}";
		my $shot = run_capture($timeout, $grim, '-g', $geom, $png);
		$shot_ok = ($shot->{'ok'} && !$shot->{'timed_out'} && ($shot->{'status'} || 0) == 0 && -s $png) ? 1 : 0;
		$why = trim($shot->{'stderr'} || $shot->{'error'} || 'grim did not write an image') unless $shot_ok;
	}
	unless ($shot_ok) {
		my $shot = run_capture($timeout, $grim, $png);
		if (!$shot->{'ok'} || $shot->{'timed_out'} || ($shot->{'status'} || 0) != 0 || !-s $png) {
			return (undef, 'Sway screen capture failed: '
				. ($why || trim($shot->{'stderr'} || $shot->{'error'} || 'grim did not write an image')), '');
		}
		$mode = 'root';
	}
	my $ocr = run_capture($timeout + 10, $tesseract, $png, 'stdout', '--psm', '11', 'tsv');
	if (!$ocr->{'ok'} || $ocr->{'timed_out'} || (($ocr->{'status'} || 0) != 0 && !length($ocr->{'stdout'} // ''))) {
		return (undef, 'Tesseract OCR failed: ' . trim($ocr->{'stderr'} || $ocr->{'error'} || 'timed out'), '');
	}
	return ($ocr->{'stdout'}, '', $mode);
}

sub live_compositor_windows {
	my $timeout = defined $opt_timeout && $opt_timeout > 0 ? $opt_timeout : $DEFAULT_TIMEOUT;
	my $res = compositor_request('list', $timeout);
	unless ($res->{'ok'}) {
		return { ok => 0, backend => 'jawnos', supported => 1,
			error => $res->{'error'} || 'The JawnOS compositor did not answer.' };
	}
	my ($rows, $active, $screen) = parse_compositor_windows($res->{'data'});
	return {
		ok => 1, backend => 'jawnos', service_connected => 1,
		active_window_id => $active || 0, windows => $rows,
		(defined $screen ? (screen => $screen) : ()),
	};
}

sub live_compositor_window_info {
	my $timeout = defined $opt_timeout && $opt_timeout > 0 ? $opt_timeout : $DEFAULT_TIMEOUT;
	my $display = trim($ENV{'WAYLAND_DISPLAY'} // '') || 'jawnos';
	my $res = compositor_request('list', $timeout);
	unless ($res->{'ok'}) {
		return { ok => 0, backend => 'jawnos', supported => 1, display => $display,
			error => $res->{'error'} || 'The JawnOS compositor did not answer.' };
	}
	my ($rows, $active, $screen) = parse_compositor_windows($res->{'data'});
	my ($win) = grep { ('' . ($_->{'id'} // '')) eq ('' . ($active // '')) } @{$rows};
	return { ok => 0, backend => 'jawnos', supported => 1, display => $display,
		error => 'no_active_window' } unless $win;
	return {
		ok => 1, backend => 'jawnos', supported => 1, service_connected => 1,
		display => $display, window_id => $win->{'id'}, kind => $win->{'kind'} || 'native',
		surface => $win->{'surface'} || 0, occluded => $win->{'occluded'} || 0,
		visible => $win->{'visible'} || 0,
		package => $win->{'class'}, class => $win->{'class'},
		app => $win->{'app'}, window_title => $win->{'title'}, pid => $win->{'pid'},
		window => $win->{'window'}, window_bounds => $win->{'window_bounds'},
		screen => $screen || { width => 0, height => 0 },
	};
}

sub live_compositor_ocr_tsv {
	my ($info, $timeout) = @_;
	my $tesseract = which('tesseract');
	return (undef, 'tesseract is not installed.', '') unless length $tesseract;
	my $wid = defined $info->{'window_id'} ? trim($info->{'window_id'}) : '';
	return (undef, 'No active window to capture.', '') unless length $wid && $wid ne '0';
	my $run_timeout = defined $timeout && $timeout > 0 ? $timeout : $DEFAULT_TIMEOUT;
	my $tmp = File::Temp->newdir(CLEANUP => 1);
	my $ppm = "$tmp/window.ppm";
	my $is_page = (($info->{'kind'} // '') eq 'page');
	my $snap = compositor_request(
		$is_page ? "page-snapshot $wid $ppm" : "snapshot $wid $ppm",
		$run_timeout);
	if (!$snap->{'ok'} || !($snap->{'data'}->{'ok'} // 0)) {
		my $why = $snap->{'error'} || $snap->{'data'}->{'error'}
			|| 'the compositor did not capture the window';
		return (undef, 'JawnOS compositor capture failed: ' . $why, '');
	}
	my $snap_data = $snap->{'data'};
	if (ref $snap_data eq 'HASH') {
		$info->{'capture_x'} = int($snap_data->{'x'})
			if defined $snap_data->{'x'} && $snap_data->{'x'} =~ /^-?\d+$/;
		$info->{'capture_y'} = int($snap_data->{'y'})
			if defined $snap_data->{'y'} && $snap_data->{'y'} =~ /^-?\d+$/;
	}
	return (undef, 'The JawnOS compositor wrote no snapshot image.', '')
		unless -s $ppm;
	my $ocr = run_capture($run_timeout + 10, $tesseract, $ppm, 'stdout', '--psm', '11', 'tsv');
	if (!$ocr->{'ok'} || $ocr->{'timed_out'}
			|| (($ocr->{'status'} || 0) != 0 && !length($ocr->{'stdout'} // ''))) {
		return (undef, 'Tesseract OCR failed: '
			. trim($ocr->{'stderr'} || $ocr->{'error'} || 'timed out'), '');
	}
	return ($ocr->{'stdout'}, '', 'window');
}

sub do_act_compositor {
	my ($act) = @_;
	my $timeout = defined $opt_timeout && $opt_timeout > 0 ? $opt_timeout : $DEFAULT_TIMEOUT;
	my $res = compositor_request('list', $timeout);
	unless ($res->{'ok'}) {
		return { ok => 0, backend => 'jawnos', action => $act,
			error => $res->{'error'} || 'The JawnOS compositor did not answer.' };
	}
	my ($rows, $active) = parse_compositor_windows($res->{'data'});
	my $target = trim($opt_target // '');
	my $picked = match_window($rows, $target, $active);
	unless ($picked->{'window'}) {
		my $err = $picked->{'error'} || 'window_not_found';
		my $msg = $err eq 'no_active_window' ? 'There is no active window to act on.'
			: 'I could not find a window matching "' . $target . '".';
		return { ok => 0, backend => 'jawnos', error => $msg, action => $act, target => $target };
	}
	my $win = $picked->{'window'};
	my $command = compositor_action_command($act,
		$win->{'kind'} eq 'page' ? $win->{'id'} : int($win->{'id'}),
		$win->{'minimized'}, $win->{'kind'}, $win->{'fullscreen'});
	unless (defined $command) {
		return { ok => 0, backend => 'jawnos', action => $act, target => $target,
			window => $win, error => 'I do not know that window action.' };
	}
	if (!length $command) {
		return { ok => 1, backend => 'jawnos', action => $act, target => $target,
			window => $win, commands => [], ran => 0 };
	}
	my $run = compositor_request($command, $timeout);
	if (!$run->{'ok'} || !($run->{'data'}->{'ok'} // 0)) {
		my $why = $run->{'error'} || ($run->{'data'}->{'error'} // 'the compositor refused the command');
		return { ok => 0, backend => 'jawnos', action => $act, target => $target,
			window => $win, error => 'The window action failed: ' . $why };
	}
	return { ok => 1, backend => 'jawnos', action => $act, target => $target,
		window => $win, commands => [ [ 'jawnos-compositor-ipc', $command ] ], ran => 1 };
}

sub do_act_sway {
	my ($act) = @_;
	resolve_sway_session();
	my $swaymsg = which('swaymsg');
	return { ok => 0, backend => 'sway', action => $act, error => 'swaymsg is not installed.' }
		unless length $swaymsg;
	my $timeout = defined $opt_timeout && $opt_timeout > 0 ? $opt_timeout : $DEFAULT_TIMEOUT;
	my $tree = sway_run_json([ '-t', 'get_tree' ], $timeout);
	unless ($tree->{'ok'}) {
		return { ok => 0, backend => 'sway', action => $act, error => $tree->{'error'} || 'The Sway tree did not answer.' };
	}
	my ($rows, $active) = parse_sway_windows($tree->{'data'});
	my $target = trim($opt_target // '');
	my $picked = match_window($rows, $target, $active);
	unless ($picked->{'window'}) {
		my $err = $picked->{'error'} || 'window_not_found';
		my $msg = $err eq 'no_active_window' ? 'There is no active window to act on.'
			: 'I could not find a window matching "' . $target . '".';
		return { ok => 0, backend => 'sway', error => $msg, action => $act, target => $target };
	}
	my $win = $picked->{'window'};
	my $command = sway_action_command($act, int($win->{'id'}), $win->{'minimized'});
	unless (defined $command) {
		return { ok => 0, backend => 'sway', action => $act, target => $target, window => $win,
			error => 'I do not know that window action.' };
	}
	my $run = run_capture($timeout, $swaymsg, '-t', 'command', $command);
	if (!$run->{'ok'} || $run->{'timed_out'} || ($run->{'status'} || 0) != 0) {
		my $why = trim($run->{'stderr'} || $run->{'error'} || 'swaymsg failed');
		return { ok => 0, backend => 'sway', action => $act, target => $target, window => $win,
			error => 'The window action failed: ' . $why };
	}
	my $reply = eval { JSON::PP->new->utf8->decode($run->{'stdout'} // '') };
	if (ref $reply eq 'ARRAY') {
		for my $r ( @{$reply} ) {
			next unless ref $r eq 'HASH';
			next unless exists $r->{'success'} && !$r->{'success'};
			return { ok => 0, backend => 'sway', action => $act, target => $target, window => $win,
				error => 'The window action failed: swaymsg refused the command.' };
		}
	}
	return { ok => 1, backend => 'sway', action => $act, target => $target, window => $win,
		commands => [ [ 'swaymsg', '-t', 'command', $command ] ], ran => 1 };
}

sub do_windows {
	if (defined $opt_fixture && length $opt_fixture) {
		my $loaded = load_fixture($opt_fixture);
		return $loaded if !$loaded->{'ok'};
		my $wins = fixture_windows($loaded->{'data'});
		my ($active) = map { $_->{'id'} } grep { $_->{'active'} } @{$wins};
		my $fixture_screen = ref $loaded->{'data'} eq 'HASH' && ref $loaded->{'data'}{'screen'} eq 'HASH'
			? parse_screen_size("$loaded->{'data'}{'screen'}{'width'} $loaded->{'data'}{'screen'}{'height'}")
			: undef;
		return {
			ok => 1, backend => 'x11', active_window_id => ($active || 0), windows => $wins,
			(defined $fixture_screen ? (screen => $fixture_screen) : ()),
		};
	}
	my $backend = desktop_backend();
	return $backend eq 'jawnos' ? live_compositor_windows()
		: $backend eq 'sway' ? live_sway_windows() : live_windows();
}

sub wm_state_plans {
	my ($act, $wid) = @_;
	my @plans;
	my $helper = 'scripts/x11_wm_state.py';
	my $py = which('python3');
	if (length $py && -f $helper) {
		push @plans, [ [ 'python3', $helper, $wid, $act ] ];
	}
	if ($act eq 'maximize') {
		# Fallback when the EWMH helper or Python is unavailable: fill the X
		# screen and raise, which every window manager accepts.
		push @plans, [
			[ 'xdotool', 'windowsize', '--sync', $wid, '100%', '100%' ],
			[ 'xdotool', 'windowmove', '--sync', $wid, '0', '0' ],
			[ 'xdotool', 'windowraise', $wid ],
		];
	}
	return @plans;
}

sub do_act {
	my $act = lc trim($opt_act // '');
	$act = 'minimize' if $act eq 'minimise';
	$act = 'maximize' if $act =~ /^(?:maximise|maximize_window|max)$/;
	$act = 'unmaximize' if $act =~ /^(?:unmaximise|unmaximize_window|demaximize|remove_maximized)$/;
	$act = 'restore' if $act =~ /^(?:unminimize|restore_window|unhide)$/;
	$act = 'activate' if $act =~ /^(?:focus|bring_to_front|raise)$/;
	$act = 'close_window' if $act =~ /^(?:close|closewindow)$/;
	my %allowed = map { $_ => 1 } qw(minimize maximize unmaximize restore activate close_window);
	return { ok => 0, backend => 'x11', error => 'I do not know that window action.' } unless $allowed{$act};
	my ($list, $active_id, $fixture_mode);
	if (defined $opt_fixture && length $opt_fixture) {
		my $loaded = load_fixture($opt_fixture);
		return $loaded if !$loaded->{'ok'};
		$list = fixture_windows($loaded->{'data'});
		my ($active) = map { $_->{'id'} } grep { $_->{'active'} } @{$list};
		$active_id = $active || 0;
		$fixture_mode = 1;
	}
	else {
		my $backend = desktop_backend();
		return do_act_compositor($act) if $backend eq 'jawnos';
		return do_act_sway($act) if $backend eq 'sway';
		my $r = live_windows();
		return $r if !$r->{'ok'};
		$list = $r->{'windows'};
		$active_id = $r->{'active_window_id'};
	}
	my $target = trim($opt_target // '');
	my $picked = match_window($list, $target, $active_id);
	unless ($picked->{'window'}) {
		my $err = $picked->{'error'} || 'window_not_found';
		my $msg = $err eq 'no_active_window' ? 'There is no active window to act on.'
			: 'I could not find a window matching "' . $target . '".';
		return { ok => 0, backend => 'x11', error => $msg, action => $act, target => $target };
	}
	my $win = $picked->{'window'};
	my $wid = int($win->{'id'});
	my $timeout = defined $opt_timeout && $opt_timeout > 0 ? $opt_timeout : $DEFAULT_TIMEOUT;
	if ($act eq 'maximize' || $act eq 'unmaximize') {
		my @plans = wm_state_plans($act, $wid);
		return { ok => 0, backend => 'x11', action => $act, target => $target, window => $win,
			error => 'No EWMH window-state helper is available to ' . $act . ' a window.' }
			unless @plans;
		if ($fixture_mode) {
			return { ok => 1, backend => 'x11', fixture => 1, action => $act, target => $target,
				window => $win, commands => $plans[0] };
		}
		my $why = '';
		foreach my $plan ( @plans ) {
			my $ok = 1;
			foreach my $cmd ( @{$plan} ) {
				my $run = run_capture($timeout, @{$cmd});
				if (!$run->{'ok'} || $run->{'timed_out'} || ($run->{'status'} || 0) != 0) {
					$ok = 0;
					$why = trim($run->{'stderr'} || $run->{'error'} || 'the helper failed');
					last;
				}
			}
			if ($ok) {
				return { ok => 1, backend => 'x11', action => $act, target => $target, window => $win,
					commands => $plan, ran => 1 };
			}
		}
		return { ok => 0, backend => 'x11', action => $act, target => $target, window => $win,
			error => 'The window action failed: ' . $why };
	}
	my @steps;
	if ($act eq 'minimize') { @steps = ( [ 'windowminimize', $wid ] ); }
	elsif ($act eq 'restore') { @steps = ( [ 'windowmap', $wid ], [ 'windowraise', $wid ], [ 'windowactivate', $wid ] ); }
	elsif ($act eq 'activate') { @steps = ( [ 'windowraise', $wid ], [ 'windowactivate', $wid ] ); }
	elsif ($act eq 'close_window') { @steps = ( [ 'windowclose', $wid ] ); }
	my $xdotool = which('xdotool');
	my @commands = map { [ 'xdotool', @{$_} ] } @steps;
	if ($fixture_mode) {
		return { ok => 1, backend => 'x11', fixture => 1, action => $act, target => $target,
			window => $win, commands => \@commands };
	}
	return { ok => 0, backend => 'x11', error => 'xdotool is not installed.' } unless length $xdotool;
	foreach my $step ( @steps ) {
		my @argv = ( $xdotool, @{$step} );
		my $run = run_capture($timeout, @argv);
		if (!$run->{'ok'} || $run->{'timed_out'} || ($run->{'status'} || 0) != 0) {
			my $why = trim($run->{'stderr'} || $run->{'error'} || 'xdotool failed');
			return { ok => 0, backend => 'x11', action => $act, target => $target, window => $win,
				error => 'The window action failed: ' . $why };
		}
	}
	return { ok => 1, backend => 'x11', action => $act, target => $target, window => $win,
		commands => \@commands, ran => 1 };
}

sub live_window_info {
	my $display = resolve_display();
	return { ok => 0, backend => 'x11', supported => 0, error => 'No X11 display is available on this machine.' }
		unless length $display;
	my $xdotool = which('xdotool');
	my $xprop = which('xprop');
	my @missing;
	push @missing, 'xdotool' unless length $xdotool;
	push @missing, 'xprop' unless length $xprop;
	return { ok => 0, backend => 'x11', supported => 0, error => 'Missing X11 readers: ' . join(', ', @missing) . '.' }
		if @missing;
	my $timeout = defined $opt_timeout && $opt_timeout > 0 ? $opt_timeout : $DEFAULT_TIMEOUT;

	my $active = run_capture($timeout, $xdotool, 'getactivewindow');
	my $wid = 0;
	if ($active->{'ok'} && !$active->{'timed_out'} && ($active->{'status'} || 0) == 0) {
		$wid = parse_active_window_id($active->{'stdout'});
	}
	unless ($wid) {
		my $root = run_capture($timeout, $xprop, '-root', '_NET_ACTIVE_WINDOW');
		$wid = parse_active_window_id($root->{'stdout'}) if $root->{'ok'};
	}
	return { ok => 0, backend => 'x11', supported => 1, display => $display, error => 'no_active_window' }
		unless $wid;

	my $geo_run = run_capture($timeout, $xdotool, 'getwindowgeometry', '--shell', $wid);
	my $geo = parse_geometry($geo_run->{'stdout'});
	unless ($geo) {
		my $xw = which('xwininfo');
		if (length $xw) {
			my $xw_run = run_capture($timeout, $xw, '-id', $wid);
			$geo = parse_geometry($xw_run->{'stdout'});
		}
	}
	return { ok => 0, backend => 'x11', supported => 1, display => $display, error => 'no_active_window' }
		unless $geo;

	my $prop_run = run_capture($timeout, $xprop, '-id', $wid, 'WM_CLASS', '_NET_WM_NAME', 'WM_NAME', '_NET_WM_PID');
	my $props = parse_xprop($prop_run->{'stdout'});
	my $screen_run = run_capture($timeout, $xdotool, 'getdisplaygeometry');
	my $screen = parse_screen_size($screen_run->{'stdout'}) || { width => 0, height => 0 };

	my $left = $geo->{'left'};
	my $top = $geo->{'top'};
	my $width = $geo->{'width'};
	my $height = $geo->{'height'};
	return {
		ok => 1, backend => 'x11', supported => 1, service_connected => 1, display => $display,
		window_id => $wid, package => $props->{'class'}, class => $props->{'class'},
		app => $props->{'app'} || $props->{'class'}, window_title => $props->{'title'},
		pid => $props->{'pid'},
		window => {
			id => $wid, left => $left, top => $top, width => $width, height => $height,
			right => $left + $width, bottom => $top + $height,
		},
		window_bounds => [ $left, $top, $left + $width, $top + $height ],
		screen => $screen,
	};
}

sub live_ocr_tsv {
	my ($info, $timeout) = @_;
	my $import = which('import') || which('magick');
	my $tesseract = which('tesseract');
	my @missing;
	push @missing, 'import' unless length $import;
	push @missing, 'tesseract' unless length $tesseract;
	return (undef, 'Missing X11 screen readers: ' . join(', ', @missing) . '.', '')
		if @missing;
	my $tmp = File::Temp->newdir(CLEANUP => 1);
	my $png = "$tmp/window.png";
	my @import_cmd = $import =~ /magick$/ ? ($import, 'import') : ($import);
	push @import_cmd, '-window', $info->{'window_id'}, $png;
	my $shot = run_capture($timeout, @import_cmd);
	if (!$shot->{'ok'} || $shot->{'timed_out'} || ($shot->{'status'} || 0) != 0 || !-s $png) {
		# A compositor or reparented window can refuse the window capture; the
		# root display is the OS-level fallback and OCR coordinates stay absolute.
		my @root_cmd = $import =~ /magick$/ ? ($import, 'import') : ($import);
		push @root_cmd, '-window', 'root', $png;
		my $root = run_capture($timeout, @root_cmd);
		if (!$root->{'ok'} || $root->{'timed_out'} || ($root->{'status'} || 0) != 0 || !-s $png) {
			return (undef, 'X11 screen capture failed: ' . trim($shot->{'stderr'} || $shot->{'error'} || 'import did not write an image'), '');
		}
		return (undef, '', 'root');
	}
	my $ocr = run_capture($timeout + 10, $tesseract, $png, 'stdout', '--psm', '11', 'tsv');
	if (!$ocr->{'ok'} || $ocr->{'timed_out'} || (($ocr->{'status'} || 0) != 0 && !length($ocr->{'stdout'} // ''))) {
		return (undef, 'Tesseract OCR failed: ' . trim($ocr->{'stderr'} || $ocr->{'error'} || 'timed out'), '');
	}
	return ($ocr->{'stdout'}, '', 'window');
}

sub load_fixture {
	my ($path) = @_;
	open(my $fh, '<:encoding(UTF-8)', $path) or
		return { ok => 0, backend => 'x11', error => 'The X11 fixture could not be read.' };
	local $/;
	my $raw = <$fh>;
	close $fh;
	my $data = eval { JSON::PP::decode_json($raw // '') };
	return { ok => 0, backend => 'x11', error => 'The X11 fixture is not valid JSON.' }
		unless ref $data eq 'HASH';
	my $win = ref $data->{'window'} eq 'HASH' ? $data->{'window'} : {};
	if (!%{$win} && ref $data->{'windows'} eq 'ARRAY') {
		my ($first) = grep { ref $_ eq 'HASH' } @{ $data->{'windows'} };
		$win = $first if $first;
	}
	my $left = int($win->{'left'} // 0);
	my $top = int($win->{'top'} // 0);
	my $width = int($win->{'width'} // 0);
	my $height = int($win->{'height'} // 0);
	return { ok => 0, backend => 'x11', error => 'The X11 fixture window has no size.' }
		unless $width > 0 && $height > 0;
	my $screen = ref $data->{'screen'} eq 'HASH' ? $data->{'screen'} : { width => 1920, height => 1080 };
	my $info = {
		ok => 1, backend => 'x11', supported => 1, service_connected => 1,
		display => $data->{'display'} // ':0',
		window_id => int($win->{'id'} // 1),
		package => $win->{'class'} // $win->{'package'} // '',
		class => $win->{'class'} // $win->{'package'} // '',
		app => $win->{'app'} // $win->{'class'} // '',
		window_title => $win->{'title'} // $win->{'window_title'} // '',
		pid => int($win->{'pid'} // 0),
		window => {
			id => int($win->{'id'} // 1), left => $left, top => $top,
			width => $width, height => $height,
			right => $left + $width, bottom => $top + $height,
		},
		window_bounds => [ $left, $top, $left + $width, $top + $height ],
		screen => { width => int($screen->{'width'} // 1920), height => int($screen->{'height'} // 1080) },
	};
	return { ok => 1, info => $info, data => $data };
}

sub do_window_only {
	if (defined $opt_fixture && length $opt_fixture) {
		my $loaded = load_fixture($opt_fixture);
		return $loaded->{'ok'} ? $loaded->{'info'} : $loaded;
	}
	my $backend = desktop_backend();
	return $backend eq 'jawnos' ? live_compositor_window_info()
		: $backend eq 'sway' ? live_sway_window_info() : live_window_info();
}

sub do_read {
	my $timeout = defined $opt_timeout && $opt_timeout > 0 ? $opt_timeout : $DEFAULT_TIMEOUT;
	my ($info, $tsv, $capture);
	if (defined $opt_fixture && length $opt_fixture) {
		my $loaded = load_fixture($opt_fixture);
		return $loaded if !$loaded->{'ok'};
		$info = $loaded->{'info'};
		my $data = $loaded->{'data'};
		$tsv = defined $data->{'ocr_tsv'} && !ref $data->{'ocr_tsv'} ? "$data->{'ocr_tsv'}" : '';
		$capture = 'fixture';
	}
	else {
		my $backend = desktop_backend();
		my $sway = $backend eq 'sway';
		$info = $backend eq 'jawnos' ? live_compositor_window_info()
			: $sway ? live_sway_window_info() : live_window_info();
		return $info if !$info->{'ok'};
		my ($got, $err, $mode) = $backend eq 'jawnos'
			? live_compositor_ocr_tsv($info, $timeout)
			: $sway ? live_sway_ocr_tsv($info, $timeout)
			: live_ocr_tsv($info, $timeout);
		if (!defined $got) {
			my %out = %{$info};
			$out{'ok'} = 0;
			$out{'error'} = $err || 'OCR did not run.';
			return \%out;
		}
		$tsv = $got;
		$capture = $mode || 'window';
	}
	my $offset_left = $capture eq 'root' ? 0 : (defined $info->{'capture_x'}
		? int($info->{'capture_x'}) : ($info->{'window'}->{'left'} // 0));
	my $offset_top = $capture eq 'root' ? 0 : (defined $info->{'capture_y'}
		? int($info->{'capture_y'}) : ($info->{'window'}->{'top'} // 0));
	my $max_nodes = defined $opt_max_nodes && $opt_max_nodes > 0 ? int($opt_max_nodes) : 120;
	$max_nodes = 400 if $max_nodes > 400;
	my ($nodes, $lines, $text) = parse_ocr_tsv($tsv, $offset_left, $offset_top, $max_nodes);
	my %out = %{$info};
	$out{'capture'} = $capture;
	$out{'line_count'} = scalar @{$lines};
	$out{'text'} = $text;
	$out{'nodes'} = $nodes;
	return \%out;
}

sub compositor_status_fields {
	my ($payload) = @_;
	return () unless ref $payload eq 'HASH';
	my @fields;
	my $active = int($payload->{'active_desk'} // 0);
	push @fields, active_desk => $active if $active > 0;
	my $usable = $payload->{'usable'};
	if (ref $usable eq 'ARRAY' && @{$usable} >= 4) {
		push @fields, usable => [ map { int($usable->[$_]) } 0 .. 3 ];
	}
	push @fields, page_surfaces => ($payload->{'page_surfaces'} ? 1 : 0);
	my $wins = ref $payload->{'windows'} eq 'ARRAY' ? $payload->{'windows'} : [];
	my $pages = grep { ref($_) eq 'HASH' && (($_->{'kind'} // '') eq 'page') } @{$wins};
	push @fields, window_count => scalar(@{$wins}), page_windows => $pages;
	return @fields;
}

sub live_status {
	if (desktop_backend() eq 'jawnos') {
		my $path = resolve_compositor_socket();
		my $available = length $path ? 1 : 0;
		my @extra;
		if ($available) {
			my $res = compositor_request('status', 2);
			@extra = compositor_status_fields($res->{'data'})
				if $res->{'ok'};
		}
		return {
			ok => $available ? 1 : 0,
			backend => 'jawnos',
			supported => 1,
			available => $available,
			display => trim($ENV{'WAYLAND_DISPLAY'} // '') || 'jawnos',
			socket => $path,
			tools => { 'jawnos-compositor-ipc' => $available },
			missing => $available ? [] : [ 'jawnos-compositor.sock' ],
			@extra,
			($available ? () : (error => 'No JawnOS compositor socket is available on this machine.')),
		};
	}
	if (desktop_backend() eq 'sway') {
		resolve_sway_session();
		my %tools;
		for my $tool (qw(swaymsg grim tesseract)) {
			$tools{$tool} = which($tool) ? 1 : 0;
		}
		my @missing = grep { !$tools{$_} } qw(swaymsg grim tesseract);
		my $display = trim($ENV{'WAYLAND_DISPLAY'} // '') || 'sway';
		my $socket = trim($ENV{'SWAYSOCK'} // '');
		my $available = (!@missing && length $socket) ? 1 : 0;
		return {
			ok => $available ? 1 : 0,
			backend => 'sway',
			supported => 1,
			available => $available,
			display => $display,
			tools => \%tools,
			missing => \@missing,
			(@missing ? (error => 'Missing Sway screen tools: ' . join(', ', @missing) . '.') : ()),
			((!@missing && !length $socket) ? (error => 'No Sway session socket is available on this machine.') : ()),
		};
	}
	my $display = resolve_display();
	my %tools;
	for my $tool (qw(xdotool xprop xwininfo import magick tesseract)) {
		$tools{$tool} = which($tool) ? 1 : 0;
	}
	my @missing = grep { !$tools{$_} } qw(xdotool xprop import tesseract);
	my $available = length($display) && !@missing ? 1 : 0;
	return {
		ok => $available ? 1 : 0,
		backend => 'x11',
		supported => length($display) ? 1 : 0,
		available => $available,
		display => $display,
		tools => \%tools,
		missing => \@missing,
		(length($display) ? () : (error => 'No X11 display is available on this machine.')),
		(@missing && length($display) ? (error => 'Missing X11 screen tools: ' . join(', ', @missing) . '.') : ()),
	};
}

sub run_selftest {
	my @checks;
	my $check = sub {
		my ($name, $ok) = @_;
		push @checks, { name => $name, ok => $ok ? 1 : 0 };
		return $ok;
	};
	my $geo = parse_geometry("X=100\nY=200\nWIDTH=800\nHEIGHT=600\nSCREEN=0\n");
	$check->('xdotool geometry parses', $geo && $geo->{'left'} == 100 && $geo->{'top'} == 200
		&& $geo->{'width'} == 800 && $geo->{'height'} == 600);
	my $xw = parse_geometry("  Absolute upper-left X:  14\n  Absolute upper-left Y:  36\n  Width:  900\n  Height: 700\n");
	$check->('xwininfo geometry parses', $xw && $xw->{'left'} == 14 && $xw->{'width'} == 900);
	my $props = parse_xprop("WM_CLASS(STRING) = \"chromium\", \"Chromium\"\n_NET_WM_NAME(UTF8_STRING) = \"Facebook - Chromium\"\n_NET_WM_PID(CARDINAL) = 4321\n_NET_WM_STATE(ATOM) = _NET_WM_STATE_HIDDEN, _NET_WM_STATE_FOCUSED\n");
	$check->('xprop properties parse', $props->{'class'} eq 'chromium' && $props->{'app'} eq 'Chromium'
		&& $props->{'title'} eq 'Facebook - Chromium' && $props->{'pid'} == 4321);
	$check->('xprop state parses', (grep { $_ eq '_NET_WM_STATE_HIDDEN' } @{ $props->{'state'} || [] }) ? 1 : 0);
	my @clients = parse_client_list("_NET_CLIENT_LIST_STACKING(WINDOW): window id # 0x1400007, 0x1600003\n");
	$check->('client list parses', @clients == 2 && $clients[0] == 0x1400007 && $clients[1] == 0x1600003);
	my $wins = [
		{ id => 10, app => 'Chromium', class => 'chromium', title => 'Inbox - Chromium', active => 0 },
		{ id => 20, app => 'Zed', class => 'zed', title => 'jawnos — Zed', active => 1 },
	];
	my $zed = match_window($wins, 'zed', 20);
	$check->('window matches by app name', $zed->{'window'} && $zed->{'window'}{'id'} == 20);
	my $that = match_window($wins, 'that', 20);
	$check->('that names the active window', $that->{'window'} && $that->{'window'}{'id'} == 20);
	my $none = match_window($wins, 'gimp', 20);
	$check->('an unknown window does not match', $none->{'error'} && $none->{'error'} eq 'window_not_found');
	$check->('active window id parses', parse_active_window_id("_NET_ACTIVE_WINDOW(WINDOW): window id # 0x1400007\n") == 0x1400007);
	my $screen = parse_screen_size("1920 1080\n");
	$check->('screen size parses', $screen && $screen->{'width'} == 1920 && $screen->{'height'} == 1080);

	# Sway: one get_tree answer becomes the same window rows, and an action
	# becomes a swaymsg criteria command.
	my $sway_tree = {
		type => 'root',
		nodes => [
			{ type => 'output', name => 'DP-3', nodes => [
				{ type => 'workspace', name => '1', nodes => [
					{ type => 'con', id => 101, app_id => 'jawnos', name => 'JawnOS', pid => 1,
					  rect => { x => 0, y => 30, width => 1366, height => 738 }, focused => 0, visible => 1,
					  scratchpad_state => 'none' },
					{ type => 'floating_con', id => 102, app_id => 'blueman-manager', name => 'Bluetooth Devices',
					  pid => 2, rect => { x => 333, y => 149, width => 700, height => 500 }, focused => 1, visible => 1,
					  scratchpad_state => 'none' },
					{ type => 'con', id => 103, app_id => 'jawnos-voice-widget', name => 'Jawn', pid => 3,
					  rect => { x => 900, y => 400, width => 110, height => 125 }, focused => 0, visible => 1 },
				] },
			] },
			{ type => 'output', name => '__i3', nodes => [
				{ type => 'workspace', name => '__i3_scratch', nodes => [
					{ type => 'con', id => 104, app_id => 'foot', name => 'scratch foot', pid => 4,
					  rect => { x => 0, y => 0, width => 800, height => 500 }, visible => 0,
					  scratchpad_state => 'fresh' },
				] },
			] },
		],
	};
	my ($srows, $sactive) = parse_sway_windows($sway_tree);
	$check->('Sway tree windows parse', scalar(@{$srows}) == 3 && $sactive == 102);
	my ($sblueman) = grep { $_->{'id'} == 102 } @{$srows};
	$check->('Sway window fields and bounds', $sblueman && $sblueman->{'app'} eq 'blueman-manager'
		&& $sblueman->{'title'} eq 'Bluetooth Devices' && $sblueman->{'active'} == 1
		&& $sblueman->{'minimized'} == 0
		&& join(',', @{ $sblueman->{'window_bounds'} }) eq '333,149,1033,649');
	my ($sscratch) = grep { $_->{'id'} == 104 } @{$srows};
	$check->('Sway scratchpad window is listed as minimized', $sscratch && $sscratch->{'minimized'} == 1);
	my $souts = [
		{ name => 'DP-3', focused => 1, active => 0, rect => { x => 0, y => 0, width => 1366, height => 768 } },
	];
	my $sscreen = parse_sway_outputs($souts);
	$check->('Sway output screen size parses', $sscreen && $sscreen->{'width'} == 1366 && $sscreen->{'height'} == 768);
	$check->('Sway actions map to swaymsg commands',
		sway_action_command('minimize', 102, 0) eq '[con_id=102] move scratchpad'
			&& sway_action_command('maximize', 102, 0) eq '[con_id=102] fullscreen enable'
			&& sway_action_command('restore', 104, 1) eq '[con_id=104] scratchpad show'
			&& sway_action_command('activate', 102, 0) eq '[con_id=102] focus');

	# JawnOS compositor: the IPC list answer becomes the same window rows.
	my ($cwin, $cactive_id, $cscreen2) = parse_compositor_windows({
		active_desk => 1, usable => [ 0, 30, 1280, 690 ],
		windows => [
			{ id => 201, app => 'jawnos', name => 'JawnOS', x => 0, y => 30, w => 1280, h => 690,
			  focused => 0, floating => JSON::PP::false, minimized => JSON::PP::false,
			  mapped => JSON::PP::true, desk => 1 },
			{ id => 202, app => 'foot', name => '~/jawnos - foot', x => 192, y => 108, w => 896, h => 504,
			  focused => JSON::PP::true, floating => JSON::PP::true, minimized => JSON::PP::false,
			  mapped => JSON::PP::true, desk => 1 },
			{ id => 203, app => 'jawnos-shell', name => 'JawnOS', x => 0, y => 0, w => 1280, h => 30,
			  focused => JSON::PP::false, floating => JSON::PP::false, minimized => JSON::PP::false,
			  mapped => JSON::PP::true, desk => 1 },
			{ id => 204, app => 'zed', name => 'jawnos', x => 50, y => 60, w => 600, h => 400,
			  focused => JSON::PP::false, floating => JSON::PP::true, minimized => JSON::PP::false,
			  fullscreen => JSON::PP::true, mapped => JSON::PP::true, desk => 2 },
		],
	});
	$check->('Compositor windows parse', scalar(@{$cwin}) == 3 && $cwin->[1]{'id'} == 202
		&& $cwin->[1]{'app'} eq 'foot' && $cwin->[1]{'floating'} == 1);
	$check->('Compositor off-desk window is minimized', $cwin->[2]{'id'} == 204 && $cwin->[2]{'minimized'} == 1);
	$check->('Compositor fullscreen state is parsed', $cwin->[2]{'fullscreen'} == 1 && $cwin->[1]{'fullscreen'} == 0);
	$check->('Compositor actions map to IPC commands',
		compositor_action_command('minimize', 202, 0) eq 'minimize 202'
			&& compositor_action_command('restore', 204, 1) eq 'minimize 204 0'
			&& compositor_action_command('activate', 202, 0) eq 'focus 202'
			&& compositor_action_command('close_window', 202, 0) eq 'close 202');
	$check->('Compositor maximize and unmaximize are idempotent',
		compositor_action_command('maximize', 202, 0, 'native', 0) eq 'fullscreen 202'
			&& compositor_action_command('maximize', 202, 0, 'native', 1) eq ''
			&& compositor_action_command('unmaximize', 202, 0, 'native', 1) eq 'fullscreen 202'
			&& compositor_action_command('unmaximize', 202, 0, 'native', 0) eq '');
	$check->('Compositor page actions queue their page controls',
		compositor_action_command('close_window', 'window_a', 0, 'page') eq 'page-action window_a close'
			&& compositor_action_command('minimize', 'window_a', 0, 'page') eq 'page-action window_a minimize'
			&& compositor_action_command('maximize', 'window_a', 0, 'page', 0) eq 'page-action window_a fullscreen'
			&& compositor_action_command('maximize', 'window_a', 0, 'page', 1) eq ''
			&& compositor_action_command('unmaximize', 'window_a', 0, 'page', 1) eq 'page-action window_a fullscreen'
			&& compositor_action_command('unmaximize', 'window_a', 0, 'page', 0) eq ''
			&& compositor_action_command('restore', 'window_a', 1, 'page') eq 'page-action window_a minimize'
			&& compositor_action_command('restore', 'window_a', 0, 'page') eq 'page-focus window_a');
	my ($pwin) = parse_compositor_windows({
		active_desk => 1, usable => [ 0, 0, 800, 600 ],
		windows => [
			{ kind => 'page', id => 'window_9', app => 'mail', name => 'Inbox',
			  x => 10, y => 20, w => 300, h => 200, focused => JSON::PP::true,
			  visible => JSON::PP::true, surface => JSON::PP::true,
			  fullscreen => JSON::PP::true,
			  occluded => JSON::PP::false, desk => 1, stack => 5 },
		],
	});
	$check->('Compositor page rows carry surface, visibility and occlusion',
		@{$pwin} == 1 && $pwin->[0]{'id'} eq 'window_9'
			&& $pwin->[0]{'kind'} eq 'page' && $pwin->[0]{'surface'} == 1
			&& $pwin->[0]{'visible'} == 1 && $pwin->[0]{'occluded'} == 0
			&& $pwin->[0]{'fullscreen'} == 1);
	my %status_fields = compositor_status_fields({
		ok => JSON::PP::true, active_desk => 2, page_surfaces => JSON::PP::true,
		usable => [ 0, 30, 1366, 738 ],
		windows => [ { kind => 'native', id => 1 }, { kind => 'page', id => 'window_9' } ],
	});
	$check->('Compositor status fields parse',
		($status_fields{'active_desk'} // 0) == 2
			&& ($status_fields{'page_surfaces'} // 0) == 1
			&& join(',', @{ $status_fields{'usable'} || [] }) eq '0,30,1366,738'
			&& ($status_fields{'window_count'} // 0) == 2
			&& ($status_fields{'page_windows'} // 0) == 1);
	my $reply_err = compositor_reply('{"ok":false,"error":"session is locked"}');
	$check->('Compositor JSON error replies stay errors',
		!$reply_err->{'ok'} && ($reply_err->{'error'} // '') eq 'session is locked');
	my $reply_ok = compositor_reply('{"ok":true,"active_desk":1}');
	$check->('Compositor JSON success replies parse',
		$reply_ok->{'ok'} && ref($reply_ok->{'data'}) eq 'HASH');

	my $tsv = join("\n",
		"level\tpage_num\tblock_num\tpar_num\tline_num\tword_num\tleft\ttop\twidth\theight\tconf\ttext",
		"5\t1\t1\t1\t1\t1\t10\t20\t60\t20\t95\tSign",
		"5\t1\t1\t1\t1\t2\t75\t20\t30\t20\t91\tin",
		"5\t1\t1\t1\t2\t1\t10\t50\t120\t20\t88\tPicture from Joe",
		"5\t1\t1\t1\t3\t1\t10\t80\t10\t10\t5\tnoise",
	) . "\n";
	my ($nodes, $lines, $text) = parse_ocr_tsv($tsv, 100, 50, 20);
	$check->('OCR TSV groups lines', @{$lines} == 2 && $lines->[0] eq 'Sign in' && $lines->[1] eq 'Picture from Joe');
	$check->('low-confidence OCR is dropped', !(grep { $_ eq 'noise' } @{$lines}));
	$check->('OCR node coordinates include the window offset',
		@{$nodes} == 2 && $nodes->[0]{'left'} == 110 && $nodes->[0]{'top'} == 70
			&& $nodes->[0]{'right'} == 205 && $nodes->[0]{'bottom'} == 90);
	$check->('OCR node id is stable', $nodes->[0]{'id'} =~ /^x[0-9a-f]{8}$/);
	$check->('OCR text joins the lines', $text eq "Sign in\nPicture from Joe");
	my ($nodes2) = parse_ocr_tsv($tsv, 100, 50, 20);
	$check->('the same screen gives the same node id', $nodes2->[0]{'id'} eq $nodes->[0]{'id'});

	my @failed = map { $_->{'name'} } grep { !$_->{'ok'} } @checks;
	say_json({ ok => @failed ? 0 : 1, backend => 'x11', checks => scalar @checks, failed => \@failed });
	exit(@failed ? 1 : 0);
}

if ($opt_selftest) {
	run_selftest();
}
if ($opt_status) {
	say_json(live_status());
	exit 0;
}
if ($opt_windows) {
	say_json(do_windows());
	exit 0;
}
if (defined $opt_act && length $opt_act) {
	say_json(do_act());
	exit 0;
}
if ($opt_window) {
	say_json(do_window_only());
	exit 0;
}
say_json(do_read());
exit 0;
