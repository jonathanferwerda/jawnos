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
GetOptions(
	'status'      => \$opt_status,
	'window'      => \$opt_window,
	'read'        => \$opt_read,
	'selftest'    => \$opt_selftest,
	'help|h'      => \$opt_help,
	'fixture=s'   => \$opt_fixture,
	'timeout=i'   => \$opt_timeout,
	'max-nodes=i' => \$opt_max_nodes,
	'display=s'   => \$opt_display,
) or do {
	print STDERR "usage: perl scripts/desktop_x11.pl [--status|--window|--read|--selftest] [--fixture PATH] [--timeout SEC]\n";
	exit 2;
};
if ($opt_help) {
	print <<'USAGE';
usage: perl scripts/desktop_x11.pl [options]

  --status          report X11 tool availability and display
  --window          read the active window's identity and geometry
  --read            read the active window plus OCR text and node boxes (default)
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
	my %out = ( class => '', app => '', title => '', pid => 0 );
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
		push @{ $slot->{'words'} }, [ $word, $text_text ];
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
			push @nodes, {
				id => $id, role => 'text', name => $label, text => $label,
				left => $left, top => $top, right => $right, bottom => $bottom,
				source => 'ocr',
			};
		}
	}
	my $text = join("\n", @text_lines);
	$text = substr($text, 0, 8000) . '…' if length($text) > 8000;
	return (\@nodes, \@text_lines, $text);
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
	return live_window_info();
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
		$info = live_window_info();
		return $info if !$info->{'ok'};
		my ($got, $err, $mode) = live_ocr_tsv($info, $timeout);
		if (!defined $got) {
			my %out = %{$info};
			$out{'ok'} = 0;
			$out{'error'} = $err || 'OCR did not run.';
			return \%out;
		}
		$tsv = $got;
		$capture = $mode || 'window';
	}
	my $offset_left = $capture eq 'root' ? 0 : ($info->{'window'}->{'left'} // 0);
	my $offset_top = $capture eq 'root' ? 0 : ($info->{'window'}->{'top'} // 0);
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

sub live_status {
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
	my $props = parse_xprop("WM_CLASS(STRING) = \"chromium\", \"Chromium\"\n_NET_WM_NAME(UTF8_STRING) = \"Facebook - Chromium\"\n_NET_WM_PID(CARDINAL) = 4321\n");
	$check->('xprop properties parse', $props->{'class'} eq 'chromium' && $props->{'app'} eq 'Chromium'
		&& $props->{'title'} eq 'Facebook - Chromium' && $props->{'pid'} == 4321);
	$check->('active window id parses', parse_active_window_id("_NET_ACTIVE_WINDOW(WINDOW): window id # 0x1400007\n") == 0x1400007);
	my $screen = parse_screen_size("1920 1080\n");
	$check->('screen size parses', $screen && $screen->{'width'} == 1920 && $screen->{'height'} == 1080);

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
if ($opt_window) {
	say_json(do_window_only());
	exit 0;
}
say_json(do_read());
exit 0;
