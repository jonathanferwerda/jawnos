#!/usr/bin/perl
# Accessibility reader for Linux desktops, the counterpart to the phone's
# Android accessibility service. It reads the focused window's accessible tree
# through the desktop AT-SPI2 accessibility bus (python3 + gi/Atspi when
# installed, otherwise gdbus), flattens the visible text lines and prints one
# JSON object on stdout. It never writes screen text to a file and never dies on
# a missing bus, tool or dependency.
#
#   perl scripts/accessibility_linux.pl --probe [--package APP] [--config-json JSON]
#   perl scripts/accessibility_linux.pl --snapshot [--package APP] [--mode MODE]
#   perl scripts/accessibility_linux.pl --active
#   perl scripts/accessibility_linux.pl --status
#   perl scripts/accessibility_linux.pl --fixture PATH [--config-json JSON] [--probe|--snapshot|--active]
#   perl scripts/accessibility_linux.pl --selftest
#
# The configuration has the same JSON shape the Android service reads, keyed by
# this machine's signatorial in the house settings blob:
#   { enabled, capture_text, screenshot_fallback, debounce_ms, max_nodes,
#     keep_snapshots, apps => [ { package, label, mode, account } ],
#     paused, blocked_packages => [...], redact_fields => [...] }
# A probe/snapshot returns:
#   { ok, service_connected, package, app, window_title, line_count, text }
# plus nodes (visible nodes with an id, role, label and screen bounds) and
# window_bounds when the reader could measure them, and paused/blocked/redacted/
# mode/at when they apply. The fixture input is a
# node tree in the same shape the live reader produces: a hash with role, name,
# text, description, visible and children => [ ... ] (wrapped in { app,
# package, window_title, tree } or used directly).
use strict;
use warnings;
use utf8;
use FindBin;
use lib "$FindBin::Bin/../lib";
use Getopt::Long qw(GetOptions);
use Digest::MD5 qw(md5_hex);
use JSON::PP ();
use IPC::Open3 ();
use IO::Select;
use Symbol qw(gensym);
use Time::HiRes qw(time);

binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');
chdir "$FindBin::Bin/.." or do {
	print JSON::PP->new->canonical->encode({ ok => 0, service_connected => 0, error => "cannot find the jawnos root: $!" }), "\n";
	exit 1;
};

my ($opt_probe, $opt_snapshot, $opt_status, $opt_selftest, $opt_help);
my ($opt_active, $opt_obstacles);
my ($opt_fixture, $opt_config, $opt_config_json, $opt_device, $opt_db);
my ($opt_package, $opt_mode, $opt_max_nodes, $opt_max_depth, $opt_max_line, $opt_timeout);
GetOptions(
	'probe'                    => \$opt_probe,
	'active'                   => \$opt_active,
	'obstacles'                => \$opt_obstacles,
	'snapshot'                 => \$opt_snapshot,
	'status'                   => \$opt_status,
	'selftest'                 => \$opt_selftest,
	'help|h'                   => \$opt_help,
	'fixture=s'                => \$opt_fixture,
	'config=s'                 => \$opt_config,
	'config-json=s'            => \$opt_config_json,
	'device=s'                 => \$opt_device,
	'db=s'                     => \$opt_db,
	'package|app=s'            => \$opt_package,
	'mode=s'                   => \$opt_mode,
	'max-nodes=i'              => \$opt_max_nodes,
	'max-depth=i'              => \$opt_max_depth,
	'max-line=i'               => \$opt_max_line,
	'timeout=i'                => \$opt_timeout,
) or do {
	print STDERR "usage: perl scripts/accessibility_linux.pl [--probe|--snapshot|--active|--status|--selftest] [--fixture PATH] [--config-json JSON] [--package APP] [--mode MODE]\n";
	exit 2;
};
if ($opt_help) {
	print <<'USAGE';
usage: perl scripts/accessibility_linux.pl [options]

  --probe              read the focused window (the default action)
  --active             read the focused app, title, and browser URL
  --obstacles          list visible controls/text bounds (geometry and role only)
  --snapshot           read a tracked app from this machine's house settings
  --status             report whether the AT-SPI2 bus and helper are available
  --fixture PATH       read a JSON fixture tree instead of the live desktop
  --config FILE        read the config JSON from a file ('-' reads stdin)
  --config-json JSON   read the config JSON from the command line
  --device SIG         this machine's signatorial (defaults to its identity file)
  --db PATH            house database (default database/jawnos.db)
  --package APP        only probe this app/package; for --snapshot, pick it
  --mode MODE          snapshot mode (ledger, transcript, selection, probe)
  --max-nodes N        cap visited accessible nodes (default from config, 400)
  --max-depth N        cap tree depth (default 40)
  --max-line N         cap characters per line (default 1000)
  --timeout SECONDS    timeout for each live helper call (default 8)
  --selftest           run the built-in flattening/privacy checks
  --help               this text
USAGE
	exit 0;
}

my $DEFAULT_MAX_DEPTH = 40;
my $DEFAULT_MAX_LINE  = 1000;
my $DEFAULT_MAX_LINES = 1000;
my $DEFAULT_MAX_CHARS = 120000;

sub json_encoder {
	return JSON::PP->new->canonical->allow_nonref;
}

sub say_json {
	my ($value) = @_;
	print json_encoder()->encode($value), "\n";
}

sub trim {
	my ($s) = @_;
	return '' unless defined $s && !ref $s;
	$s =~ s/^\s+|\s+$//g;
	return $s;
}

sub truthy {
	my ($v) = @_;
	return 0 unless defined $v;
	if (ref $v) {
		return (JSON::PP::is_bool($v) && !$v) ? 0 : 1;
	}
	my $w = lc trim($v);
	return 0 if $w eq '' || $w eq '0' || $w eq 'false' || $w eq 'no' || $w eq 'off';
	return 1;
}

sub string_or_empty {
	my ($v) = @_;
	return '' unless defined $v && !ref $v;
	return "$v";
}

sub read_file_text {
	my ($path) = @_;
	return '' unless defined $path && length $path && -f $path;
	open my $fh, '<:encoding(UTF-8)', $path or return '';
	local $/;
	my $text = <$fh>;
	close $fh;
	return defined $text ? $text : '';
}

sub read_stdin_text {
	local $/;
	my $text = <STDIN>;
	return defined $text ? $text : '';
}

# --- configuration -----------------------------------------------------------

sub config_defaults {
	return {
		enabled             => 1,
		capture_text        => 1,
		screenshot_fallback => 0,
		debounce_ms         => 600,
		max_nodes           => 400,
		keep_snapshots      => 10,
		apps                => [],
		paused              => 0,
		blocked_packages    => [],
		redact_fields       => [],
	};
}

sub list_value {
	my ($v) = @_;
	return [] unless defined $v;
	if (ref $v eq 'ARRAY') {
		return [ grep { defined $_ && !ref $_ && length trim($_) } map { trim($_) } @{$v} ];
	}
	return [] if ref $v;
	my $s = trim($v);
	return [] unless length $s;
	return [ grep { length } map { trim($_) } split /[\s,;]+/, $s ];
}

sub normalize_config {
	my ($raw) = @_;
	my $base = config_defaults();
	return $base unless ref $raw eq 'HASH';
	my %cfg = %{$base};
	foreach my $key ( keys %{$raw} ) {
		$cfg{$key} = $raw->{$key};
	}
	$cfg{'enabled'}             = truthy($raw->{'enabled'})             ? 1 : 0 if exists $raw->{'enabled'};
	$cfg{'capture_text'}        = truthy($raw->{'capture_text'})        ? 1 : 0 if exists $raw->{'capture_text'};
	$cfg{'screenshot_fallback'} = truthy($raw->{'screenshot_fallback'}) ? 1 : 0 if exists $raw->{'screenshot_fallback'};
	$cfg{'paused'}              = truthy($raw->{'paused'})              ? 1 : 0 if exists $raw->{'paused'};
	my $max_nodes = defined $raw->{'max_nodes'} && !ref $raw->{'max_nodes'} && $raw->{'max_nodes'} =~ /^\s*\d+\s*$/ ? int($raw->{'max_nodes'}) : 400;
	$max_nodes = 50 if $max_nodes < 50;
	$max_nodes = 2000 if $max_nodes > 2000;
	$cfg{'max_nodes'} = $max_nodes;
	$cfg{'blocked_packages'} = list_value($raw->{'blocked_packages'});
	$cfg{'redact_fields'}    = list_value($raw->{'redact_fields'});
	$cfg{'apps'} = ref $raw->{'apps'} eq 'ARRAY' ? $raw->{'apps'} : [];
	return \%cfg;
}

sub signatorial_for_machine {
	return $opt_device if defined $opt_device && length $opt_device;
	my $env = $ENV{'JAWNOS_SIGNATORIAL'} || '';
	return $env if $env =~ /^[0-9a-f]{16,64}$/i;
	for my $file ( (defined $ENV{'HOME'} ? "$ENV{'HOME'}/.jawnos_signatorial_id" : ''), './database/.jawnos_signatorial_id' ) {
		next unless length $file && -e $file;
		my $id = trim(read_file_text($file));
		return lc $id if $id =~ /^[0-9a-f]{16,64}$/i;
	}
	return '';
}

sub house_config_for {
	my ($device) = @_;
	my $db_path = defined $opt_db && length $opt_db ? $opt_db : 'database/jawnos.db';
	return undef unless -f $db_path;
	return undef unless eval { require JawnOS::DB; 1 };
	my $dbh = eval { JawnOS::DB->new(dbfile => $db_path)->dbh };
	return undef unless $dbh;
	$dbh->{RaiseError} = 0;
	$dbh->{PrintError} = 0;
	$dbh->do('PRAGMA busy_timeout = 2000');
	my $rows = eval {
		$dbh->selectall_arrayref(
			"select value from settings where app = '__president' and setting = 'accessibility'"
			. ' order by server_time desc, timestamp desc',
			{ Slice => {} }
		);
	} || [];
	eval { $dbh->disconnect };
	foreach my $row ( @{$rows} ) {
		my $blob = eval { JSON::PP::decode_json($row->{'value'} // '') };
		next unless ref $blob eq 'HASH';
		if (defined $device && length $device && ref $blob->{$device} eq 'HASH') {
			return $blob->{$device};
		}
	}
	return undef;
}

sub resolve_config {
	my ($device) = @_;
	if (defined $opt_config_json) {
		my $data = eval { JSON::PP::decode_json($opt_config_json) };
		return normalize_config($data);
	}
	if (defined $opt_config && length $opt_config) {
		my $text = $opt_config eq '-' ? read_stdin_text() : read_file_text($opt_config);
		my $data = eval { JSON::PP::decode_json($text) };
		return normalize_config($data);
	}
	my $house = house_config_for($device);
	return normalize_config($house) if ref $house eq 'HASH';
	return normalize_config(undef);
}

sub package_blocked {
	my ($cfg, $package) = @_;
	my $pkg = lc trim($package);
	return 0 unless length $pkg;
	for my $blocked ( @{ ref $cfg->{'blocked_packages'} eq 'ARRAY' ? $cfg->{'blocked_packages'} : [] } ) {
		my $b = lc trim($blocked);
		next unless length $b;
		return 1 if $pkg eq $b || $pkg =~ /^\Q$b\E(?:[.\/]|$)/;
	}
	return 0;
}

# --- flattening an accessible tree ------------------------------------------

sub flatten_tree {
	my ($root, $cfg, $limits) = @_;
	$limits ||= {};
	my $max_nodes = defined $limits->{'max_nodes'} ? int($limits->{'max_nodes'})
		: (ref $cfg eq 'HASH' ? int($cfg->{'max_nodes'} || 400) : 400);
	$max_nodes = 1 if $max_nodes < 1;
	my $max_depth = defined $limits->{'max_depth'} ? int($limits->{'max_depth'}) : $DEFAULT_MAX_DEPTH;
	my $max_line = defined $limits->{'max_line'} ? int($limits->{'max_line'}) : $DEFAULT_MAX_LINE;
	$max_line = 20 if $max_line < 20;
	my $max_lines = defined $limits->{'max_lines'} ? int($limits->{'max_lines'}) : $DEFAULT_MAX_LINES;
	my $max_chars = defined $limits->{'max_chars'} ? int($limits->{'max_chars'}) : $DEFAULT_MAX_CHARS;
	my %redact = map { lc($_) => 1 } grep { length } @{ ref $cfg eq 'HASH' && ref $cfg->{'redact_fields'} eq 'ARRAY' ? $cfg->{'redact_fields'} : [] };
	my (@lines, %seen);
	my ($visited, $total_chars, $truncated) = (0, 0, 0);

	my $visit;
	$visit = sub {
		my ($node, $depth) = @_;
		return if $visited >= $max_nodes || $depth > $max_depth || @lines >= $max_lines || $truncated;
		return unless ref $node eq 'HASH';
		$visited++;

		my $visible = 1;
		$visible = 0 if exists $node->{'visible'} && !truthy($node->{'visible'});
		$visible = 0 if exists $node->{'showing'} && !truthy($node->{'showing'});
		if (ref $node->{'state'} eq 'HASH') {
			$visible = 0 if exists $node->{'state'}->{'showing'} && !truthy($node->{'state'}->{'showing'});
			$visible = 0 if truthy($node->{'state'}->{'hidden'}) || truthy($node->{'state'}->{'invisible'});
		}
		elsif (ref $node->{'state'} eq 'ARRAY') {
			my %st = map { lc($_) => 1 } @{ $node->{'state'} };
			$visible = 0 if $st{'hidden'} || $st{'invisible'};
		}

		my $role = lc trim(defined $node->{'role'} ? $node->{'role'} : ($node->{'role_name'} // ''));
		my $name = trim(defined $node->{'name'} ? $node->{'name'} : ($node->{'label'} // ''));
		my $desc = trim(defined $node->{'description'} ? $node->{'description'} : ($node->{'desc'} // ''));
		my $secure = ($role =~ /^(?:password|password[ _-]?text|protected[ _-]?text|passwd)$/)
			|| truthy($node->{'secure'}) || truthy($node->{'password'});
		my $redacted = $secure;
		if (!$redacted && scalar keys %redact) {
			my $hay = lc($name . ' ' . (defined $node->{'label'} ? $node->{'label'} : ''));
			for my $field ( keys %redact ) {
				if (length $field && index($hay, $field) >= 0) { $redacted = 1; last; }
			}
		}
		# A secure or redacted field and its descendants are never flattened.
		return if $redacted;
		return if !$visible;

		my @values;
		my $text = $node->{'text'};
		if (ref $text eq 'ARRAY') {
			push @values, map { string_or_empty($_) } @{$text};
		}
		elsif (defined $text && !ref $text && length $text) {
			push @values, "$text";
		}
		if (length $name) { push @values, $name; }
		elsif (length $desc) { push @values, $desc; }

		foreach my $value ( @values ) {
			my @parts = split /\r?\n/, $value;
			foreach my $part ( @parts ) {
				my $line = trim($part);
				$line =~ s/\s+/ /g;
				next unless length $line;
				$line = substr($line, 0, $max_line) if length($line) > $max_line;
				next if $seen{$line}++;
				if (@lines >= $max_lines || $total_chars + length($line) + (@lines ? 1 : 0) > $max_chars) {
					$truncated = 1;
					last;
				}
				push @lines, $line;
				$total_chars += length($line) + (@lines > 1 ? 1 : 0);
			}
			last if $truncated;
		}
		return if $truncated || @lines >= $max_lines;

		if (ref $node->{'children'} eq 'ARRAY') {
			foreach my $child ( @{ $node->{'children'} } ) {
				last if $visited >= $max_nodes || @lines >= $max_lines || $truncated;
				$visit->($child, $depth + 1);
			}
		}
	};
	if (ref $root eq 'HASH') {
		$visit->($root, 0);
	}
	return (\@lines, { visited => $visited, truncated => $truncated ? 1 : 0 });
}

# The visible nodes an action can name: each carries a stable id derived from
# its role, label and screen rectangle, its bounds and the role. The id is not
# a secret and not a pointer; it changes when the node moves or its words
# change, so a stale id fails closed instead of clicking the wrong thing.
sub collect_nodes {
	my ($root, $cfg, $limits) = @_;
	$limits ||= {};
	my $max_nodes = defined $limits->{'max_nodes'} ? int($limits->{'max_nodes'})
		: (ref $cfg eq 'HASH' ? int($cfg->{'max_nodes'} || 400) : 400);
	$max_nodes = 1 if $max_nodes < 1;
	my $max_out = defined $limits->{'max_out'} ? int($limits->{'max_out'}) : 80;
	$max_out = 1 if $max_out < 1;
	my $max_depth = defined $limits->{'max_depth'} ? int($limits->{'max_depth'}) : $DEFAULT_MAX_DEPTH;
	my %redact = map { lc($_) => 1 } grep { length } @{ ref $cfg eq 'HASH' && ref $cfg->{'redact_fields'} eq 'ARRAY' ? $cfg->{'redact_fields'} : [] };
	my (@nodes, %seen, $window_bounds);
	my $visited = 0;
	my $box_of = sub {
		my ($node) = @_;
		my $ext = $node->{'extents'};
		my ($x, $y, $w, $h);
		if (ref $ext eq 'ARRAY' && @{$ext} >= 4) {
			($x, $y, $w, $h) = map { 0 + $_ } @{$ext}[0 .. 3];
		}
		elsif (ref $ext eq 'HASH') {
			$x = 0 + ($ext->{'x'} // $ext->{'left'} // 0);
			$y = 0 + ($ext->{'y'} // $ext->{'top'} // 0);
			$w = 0 + ($ext->{'width'} // $ext->{'w'} // 0);
			$h = 0 + ($ext->{'height'} // $ext->{'h'} // 0);
		}
		elsif (defined $node->{'left'} && defined $node->{'top'} && defined $node->{'right'} && defined $node->{'bottom'}) {
			$x = 0 + $node->{'left'};
			$y = 0 + $node->{'top'};
			$w = 0 + $node->{'right'} - $x;
			$h = 0 + $node->{'bottom'} - $y;
		}
		return undef unless defined $x && defined $w && $w >= 4 && $h >= 4;
		return [ int($x), int($y), int($w), int($h) ];
	};
	my $visit;
	$visit = sub {
		my ($node, $depth) = @_;
		return if $visited >= $max_nodes || $depth > $max_depth;
		return unless ref $node eq 'HASH';
		$visited++;
		my $visible = 1;
		$visible = 0 if exists $node->{'visible'} && !truthy($node->{'visible'});
		$visible = 0 if exists $node->{'showing'} && !truthy($node->{'showing'});
		if (ref $node->{'state'} eq 'HASH') {
			$visible = 0 if exists $node->{'state'}->{'showing'} && !truthy($node->{'state'}->{'showing'});
			$visible = 0 if truthy($node->{'state'}->{'hidden'}) || truthy($node->{'state'}->{'invisible'});
		}
		elsif (ref $node->{'state'} eq 'ARRAY') {
			my %st = map { lc($_) => 1 } @{ $node->{'state'} };
			$visible = 0 if $st{'hidden'} || $st{'invisible'};
		}
		my $role = lc trim(defined $node->{'role'} ? $node->{'role'} : ($node->{'role_name'} // ''));
		my $name = trim(defined $node->{'name'} ? $node->{'name'} : ($node->{'label'} // ''));
		my $desc = trim(defined $node->{'description'} ? $node->{'description'} : ($node->{'desc'} // ''));
		my $secure = ($role =~ /^(?:password|password[ _-]?text|protected[ _-]?text|passwd)$/)
			|| truthy($node->{'secure'}) || truthy($node->{'password'});
		my $redacted = $secure;
		if (!$redacted && scalar keys %redact) {
			my $hay = lc($name . ' ' . (defined $node->{'label'} ? $node->{'label'} : ''));
			for my $field ( keys %redact ) {
				if (length $field && index($hay, $field) >= 0) { $redacted = 1; last; }
			}
		}
		return if $redacted || !$visible;
		my $text = defined $node->{'text'} && !ref $node->{'text'} ? trim("$node->{'text'}") : '';
		$text =~ s/\s+/ /g;
		my $box = $box_of->($node);
		if ($depth == 0 && $box) {
			$window_bounds = [ $box->[0], $box->[1], $box->[0] + $box->[2], $box->[1] + $box->[3] ];
		}
		my $label = length $name ? $name : (length $desc ? $desc : $text);
		$label = substr($label, 0, 120) if length($label) > 120;
		if ($box && (length $label || length $role)) {
			my $key = join("\x1f", $role, $name, $desc, $text, @{$box});
			utf8::encode($key) if utf8::is_utf8($key);
			my $id = 'd' . substr(md5_hex($key), 0, 8);
			if (!$seen{$id}++ && @nodes < $max_out) {
				push @nodes, {
					id => $id, role => $role, name => substr($name, 0, 120),
					desc => substr($desc, 0, 120), text => substr($text, 0, 120),
					left => $box->[0], top => $box->[1],
					right => $box->[0] + $box->[2], bottom => $box->[1] + $box->[3],
				};
			}
		}
		return if @nodes >= $max_out;
		if (ref $node->{'children'} eq 'ARRAY') {
			foreach my $child ( @{ $node->{'children'} } ) {
				last if $visited >= $max_nodes || @nodes >= $max_out;
				$visit->($child, $depth + 1);
			}
		}
	};
	$visit->($root, 0) if ref $root eq 'HASH';
	return (\@nodes, $window_bounds);
}

# --- live AT-SPI2 readers ---------------------------------------------------

# Run a command without a shell, reading both pipes at once and killing it at
# the deadline. Output is capped so a runaway helper cannot exhaust memory.
sub run_capture {
	my ($seconds, @cmd) = @_;
	$seconds = 8 unless defined $seconds && $seconds > 0;
	my $err = gensym();
	my ($in, $out);
	my $pid = eval { IPC::Open3::open3($in, $out, $err, @cmd) };
	return { ok => 0, error => 'could not run ' . ($cmd[0] // 'helper') . ': ' . ($@ || 'open failed') } unless $pid;
	close $in;
	my $select = IO::Select->new($out, $err);
	my ($stdout, $stderr, $capped) = ('', '', 0);
	my $cap = 262144;
	my $deadline = time + $seconds;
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
				if (length($stdout) > $cap) { $stdout = substr($stdout, 0, $cap); $capped = 1; }
			}
			else {
				$stderr .= $chunk;
				$stderr = substr($stderr, 0, 65536) if length($stderr) > 65536;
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
		ok        => 1,
		stdout    => $stdout,
		stderr    => $stderr,
		status    => $status,
		timed_out => $timed_out,
		capped    => $capped,
	};
}

my $PYTHON_PROBE = <<'PY';
import sys, json
try:
    import gi
    gi.require_version('Atspi', '2.0')
    from gi.repository import Atspi
except Exception as exc:
    print(json.dumps({"dependency_missing": "gi/Atspi", "detail": str(exc)}))
    sys.exit(42)

max_nodes = int(sys.argv[1]) if len(sys.argv) > 1 else 400
max_depth = int(sys.argv[2]) if len(sys.argv) > 2 else 40
want_package = sys.argv[3] if len(sys.argv) > 3 else ''

def text_of(value):
    if value is None:
        return ''
    return str(value)

def safe_call(fn, default=None):
    try:
        return fn()
    except Exception:
        return default

def node_visible(acc):
    try:
        ss = acc.get_state_set()
        if ss is None:
            return True
        if hasattr(Atspi.StateType, 'SHOWING'):
            return bool(ss.contains(Atspi.StateType.SHOWING))
        return True
    except Exception:
        return True

def is_window_active(acc):
    try:
        ss = acc.get_state_set()
        if ss is None:
            return False
        active = getattr(Atspi.StateType, 'ACTIVE', None)
        focused = getattr(Atspi.StateType, 'FOCUSED', None)
        return bool((active is not None and ss.contains(active)) or (focused is not None and ss.contains(focused)))
    except Exception:
        return False

def children_of(acc, limit=64):
    out = []
    try:
        count = acc.get_child_count()
    except Exception:
        return out
    for i in range(min(count, limit)):
        child = safe_call(lambda i=i: acc.get_child(i))
        if child is not None:
            out.append(child)
    return out

def extents(acc):
    try:
        rect = Atspi.Component.get_extents(acc, Atspi.CoordType.SCREEN)
    except Exception:
        try:
            rect = acc.get_extents(Atspi.CoordType.SCREEN)
        except Exception:
            return None
    try:
        if isinstance(rect, (tuple, list)):
            x, y, w, h = rect[:4]
        else:
            x = getattr(rect, 'x')
            y = getattr(rect, 'y')
            w = getattr(rect, 'width', getattr(rect, 'w', None))
            h = getattr(rect, 'height', getattr(rect, 'h', None))
        if w is None or h is None:
            return None
        if w < 1 or h < 1:
            return None
        return [int(x), int(y), int(w), int(h)]
    except Exception:
        return None

def walk(acc, depth, counter):
    if counter[0] >= max_nodes or depth > max_depth:
        return None
    counter[0] += 1
    node = {
        'role': text_of(safe_call(lambda: acc.get_role_name(), '')),
        'name': text_of(safe_call(lambda: acc.get_name(), '')),
        'description': text_of(safe_call(lambda: acc.get_description(), '')),
        'visible': node_visible(acc),
    }
    rect = extents(acc)
    if rect is not None:
        node['extents'] = rect
    try:
        if hasattr(Atspi, 'Text'):
            count = Atspi.Text.get_character_count(acc)
            if count and count > 0:
                value = Atspi.Text.get_text(acc, 0, min(count, 4000))
                if value:
                    node['text'] = text_of(value)
    except Exception:
        pass
    if depth < max_depth and counter[0] < max_nodes:
        for child in children_of(acc):
            if counter[0] >= max_nodes:
                break
            built = walk(child, depth + 1, counter)
            if built is not None:
                node.setdefault('children', []).append(built)
    return node

def main():
    desktop = safe_call(lambda: Atspi.get_desktop(0))
    if desktop is None:
        print(json.dumps({"ok": 0, "service_connected": 0, "error": "AT-SPI2 accessibility bus is not available (no desktop)"}))
        return
    apps = children_of(desktop, 128)
    chosen_app = None
    chosen_window = None
    if want_package:
        want = want_package.lower()
        for app in apps:
            name = text_of(safe_call(lambda app=app: app.get_name(), '')).lower()
            if name == want or want in name:
                chosen_app = app
                chosen_window = children_of(app)[0] if children_of(app) else app
                break
    if chosen_app is None:
        for app in apps:
            for window in children_of(app):
                if is_window_active(window):
                    chosen_app, chosen_window = app, window
                    break
            if chosen_window is not None:
                break
    if chosen_app is None:
        for app in apps:
            wins = children_of(app)
            if wins:
                chosen_app, chosen_window = app, wins[0]
                break
    if chosen_app is None:
        print(json.dumps({"ok": 0, "service_connected": 1, "error": "No accessible application window is open."}))
        return
    app_name = text_of(safe_call(lambda: chosen_app.get_name(), ''))
    win_name = text_of(safe_call(lambda: chosen_window.get_name(), '')) or app_name
    tree = walk(chosen_window, 0, [0])
    print(json.dumps({
        "ok": 1,
        "service_connected": 1,
        "dependency": "python3-gi/Atspi",
        "app": app_name,
        "package": want_package or app_name,
        "window_title": win_name,
        "tree": tree,
    }))

try:
    main()
except Exception as exc:
    print(json.dumps({"ok": 0, "service_connected": 0, "error": "AT-SPI2 read failed: " + str(exc)}))
PY

my $PYTHON_STATUS = <<'PY';
import sys, json
try:
    import gi
    gi.require_version('Atspi', '2.0')
    from gi.repository import Atspi
except Exception as exc:
    print(json.dumps({"dependency_missing": "gi/Atspi", "detail": str(exc)}))
    sys.exit(42)
try:
    desktop = Atspi.get_desktop(0)
    if desktop is None:
        raise RuntimeError("Atspi returned no desktop")
    print(json.dumps({"ok": 1, "service_connected": 1, "dependency": "python3-gi/Atspi"}))
except Exception as exc:
    print(json.dumps({"ok": 0, "service_connected": 0, "available": 1,
                      "dependency": "python3-gi/Atspi",
                      "error": "AT-SPI2 accessibility bus is not available: " + str(exc)}))
PY

sub python_reader {
	my ($code, $timeout, @args) = @_;
	my $cap = run_capture($timeout, 'python3', '-c', $code, @args);
	return { ok => 0, service_connected => 0, error => $cap->{'error'} } unless $cap->{'ok'};
	if ($cap->{'timed_out'}) {
		return { ok => 0, service_connected => 0, error => 'The AT-SPI2 reader timed out.' };
	}
	my $data = eval { JSON::PP::decode_json($cap->{'stdout'} // '') };
	return { ok => 0, service_connected => 0, error => 'The AT-SPI2 reader returned no valid JSON.' } unless ref $data eq 'HASH';
	return $data;
}

# --- gdbus fallback ---------------------------------------------------------

sub gdbus_unescape {
	my ($s) = @_;
	return '' unless defined $s;
	$s =~ s/\\(.)/$1 eq 'n' ? "\n" : $1/ge;
	return $s;
}

sub gdbus_call {
	my ($address, $dest, $path, $method, $timeout, @args) = @_;
	my @cmd = ('gdbus', 'call');
	push @cmd, '--address', $address if defined $address && length $address;
	push @cmd, '--dest', $dest, '--object-path', $path, '--method', $method, '--timeout', int($timeout || 2);
	push @cmd, @args;
	return run_capture($timeout || 2, @cmd);
}

sub gdbus_string {
	my ($out) = @_;
	return '' unless defined $out;
	return '' if $out =~ /\@s\s*\[\s*\]/;
	if ($out =~ /\(\s*'((?:[^'\\]|\\.)*)'/s) {
		return gdbus_unescape($1);
	}
	return '';
}

sub gdbus_pairs {
	my ($out) = @_;
	my @pairs;
	return \@pairs unless defined $out;
	while ($out =~ /\(\s*'((?:[^'\\]|\\.)*)'\s*,\s*'((?:[^'\\]|\\.)*)'\s*\)/sg) {
		push @pairs, [ gdbus_unescape($1), gdbus_unescape($2) ];
	}
	return \@pairs;
}

sub gdbus_state {
	my ($out) = @_;
	my %state;
	return \%state unless defined $out;
	my ($bracket) = $out =~ /\[([^\]]*)\]/s;
	if (defined $bracket) {
		%state = map { $_ => 1 } ($bracket =~ /(\d+)/g);
	}
	return \%state;
}

sub gdbus_bus_address {
	my ($timeout) = @_;
	my $cap = run_capture($timeout || 3, 'gdbus', 'call', '--session',
		'--dest', 'org.a11y.Bus', '--object-path', '/org/a11y/bus',
		'--method', 'org.a11y.Bus.GetAddress', '--timeout', int($timeout || 3));
	return (undef, $cap->{'error'}) unless $cap->{'ok'};
	if ($cap->{'timed_out'}) { return (undef, 'the session bus address lookup timed out'); }
	my $address = '';
	if (($cap->{'stdout'} // '') =~ /\(\s*'([^']+)'/) { $address = $1; }
	if (!length $address) {
		my $err = trim($cap->{'stderr'} // '');
		return (undef, length $err ? $err : 'the session bus did not return the accessibility bus address');
	}
	return ($address, undef);
}

sub gdbus_field {
	my ($address, $dest, $path, $method, $timeout) = @_;
	my $cap = gdbus_call($address, $dest, $path, $method, $timeout);
	return '' unless $cap->{'ok'} && !$cap->{'timed_out'};
	return gdbus_string($cap->{'stdout'});
}

sub gdbus_children {
	my ($address, $dest, $path, $timeout) = @_;
	my $cap = gdbus_call($address, $dest, $path, 'org.a11y.atspi.Accessible.GetChildren', $timeout);
	return [] unless $cap->{'ok'} && !$cap->{'timed_out'};
	return gdbus_pairs($cap->{'stdout'});
}

sub gdbus_tree {
	my ($address, $want_package, $max_nodes, $max_depth, $timeout) = @_;
	my $registry = 'org.a11y.atspi.Registry';
	my $root_path = '/org/a11y/atspi/accessible/root';
	my $apps = gdbus_children($address, $registry, $root_path, $timeout);
	my ($chosen_app, $chosen_window, $chosen_name);
	my $want = lc trim($want_package);
	foreach my $app ( @{$apps} ) {
		my ($bus, $path) = @{$app};
		my $dest = length($bus) ? $bus : $registry;
		my $name = gdbus_field($address, $dest, $path, 'org.a11y.atspi.Accessible.GetName', $timeout);
		my $wins = gdbus_children($address, $dest, $path, $timeout);
		if (length $want) {
			my $lname = lc $name;
			if ($lname eq $want || index($lname, $want) >= 0) {
				$chosen_app = [ $dest, $path, $name ];
				$chosen_window = @{$wins} ? [ $wins->[0][0] || $dest, $wins->[0][1], $name ] : [ $dest, $path, $name ];
				$chosen_name = $name;
				last;
			}
		}
		if (!$chosen_window) {
			foreach my $win ( @{$wins} ) {
				my ($wbus, $wpath) = @{$win};
				my $wdest = length($wbus) ? $wbus : $dest;
				my $cap = gdbus_call($address, $wdest, $wpath, 'org.a11y.atspi.Accessible.GetState', $timeout);
				my $state = ($cap->{'ok'} && !$cap->{'timed_out'}) ? gdbus_state($cap->{'stdout'}) : {};
				if ($state->{1} || $state->{12} || $state->{24}) {
					$chosen_app = [ $dest, $path, $name ];
					$chosen_window = [ $wdest, $wpath, $name ];
					$chosen_name = $name;
					last;
				}
			}
		}
		last if length $want && $chosen_window;
	}
	unless ($chosen_window) {
		foreach my $app ( @{$apps} ) {
			my ($bus, $path) = @{$app};
			my $dest = length($bus) ? $bus : $registry;
			my $wins = gdbus_children($address, $dest, $path, $timeout);
			next unless @{$wins};
			my $name = gdbus_field($address, $dest, $path, 'org.a11y.atspi.Accessible.GetName', $timeout);
			my ($wbus, $wpath) = @{ $wins->[0] };
			$chosen_app = [ $dest, $path, $name ];
			$chosen_window = [ length($wbus) ? $wbus : $dest, $wpath, $name ];
			$chosen_name = $name;
			last;
		}
	}
	unless ($chosen_window) {
		return { ok => 0, service_connected => 1, dependency => 'gdbus', error => 'No accessible application window is open.' };
	}

	my $visited = 0;
	my $walk;
	$walk = sub {
		my ($dest, $path, $depth) = @_;
		return undef if $visited >= $max_nodes || $depth > $max_depth;
		$visited++;
		my $role = gdbus_field($address, $dest, $path, 'org.a11y.atspi.Accessible.GetRoleName', $timeout);
		my $name = gdbus_field($address, $dest, $path, 'org.a11y.atspi.Accessible.GetName', $timeout);
		my $desc = gdbus_field($address, $dest, $path, 'org.a11y.atspi.Accessible.GetDescription', $timeout);
		my $node = { role => $role, name => $name, description => $desc, visible => 1 };
		if ($role =~ /^(?:label|text|entry|password text|password_text|paragraph|heading|link|button|check box|radio button|toggle button|menu item|combo box|list item|table cell|tree item|alert|status bar|tool tip)$/i) {
			my $cap = gdbus_call($address, $dest, $path, 'org.a11y.atspi.Text.GetText', $timeout, '0', '4096');
			if ($cap->{'ok'} && !$cap->{'timed_out'}) {
				my $text = gdbus_string($cap->{'stdout'});
				$node->{'text'} = $text if length $text;
			}
		}
		if ($depth < $max_depth && $visited < $max_nodes) {
			my $kids = gdbus_children($address, $dest, $path, $timeout);
			foreach my $kid ( @{$kids} ) {
				last if $visited >= $max_nodes;
				my ($kbus, $kpath) = @{$kid};
				my $child = $walk->(length($kbus) ? $kbus : $dest, $kpath, $depth + 1);
				push @{ $node->{'children'} }, $child if $child;
			}
		}
		return $node;
	};
	my $tree = $walk->($chosen_window->[0], $chosen_window->[1], 0);
	my $win_title = gdbus_field($address, $chosen_window->[0], $chosen_window->[1], 'org.a11y.atspi.Accessible.GetName', $timeout);
	$win_title = $chosen_name unless length $win_title;
	return {
		ok                => 1,
		service_connected => 1,
		dependency        => 'gdbus',
		app               => $chosen_name,
		package           => length($want_package) ? $want_package : $chosen_name,
		window_title      => $win_title,
		tree              => $tree,
	};
}

sub live_status {
	my ($timeout) = @_;
	my $py = python_reader($PYTHON_STATUS, $timeout || 3);
	if ($py->{'ok'}) {
		return { ok => 1, service_connected => 1, available => 1, dependency => $py->{'dependency'} || 'python3-gi/Atspi' };
	}
	if (!$py->{'dependency_missing'}) {
		my %out = ( ok => 0, service_connected => 0, available => 1, dependency => $py->{'dependency'} || 'python3-gi/Atspi', error => $py->{'error'} || 'AT-SPI2 accessibility bus is not available.' );
		return \%out;
	}
	# gi/Atspi is absent: fall back to gdbus.
	my ($address, $err) = gdbus_bus_address($timeout || 3);
	if (!defined $address) {
		my $msg = trim($err // '');
		my $no_gdbus = $msg =~ /could not run gdbus|No such file|not found/i ? 1 : 0;
		$msg = 'gdbus is not installed or the session bus is not available' unless length $msg;
		return {
			ok                => 0,
			service_connected => 0,
			available         => ($no_gdbus ? 0 : 1),
			dependency        => 'gdbus',
			error             => 'AT-SPI2 accessibility bus is not available: ' . $msg,
		};
	}
	my $cap = gdbus_call($address, 'org.a11y.atspi.Registry', '/org/a11y/atspi/accessible/root',
		'org.a11y.atspi.Accessible.GetChildren', $timeout || 3);
	if (!$cap->{'ok'} || $cap->{'timed_out'}) {
		return {
			ok => 0, service_connected => 0, available => 1, dependency => 'gdbus',
			error => 'AT-SPI2 accessibility bus is not available: ' . trim($cap->{'stderr'} || $cap->{'error'} || 'the accessibility bus did not answer'),
		};
	}
	return { ok => 1, service_connected => 1, available => 1, dependency => 'gdbus' };
}

sub live_probe {
	my ($target_package, $max_nodes, $max_depth, $timeout) = @_;
	my $py = python_reader($PYTHON_PROBE, $timeout || 8, $max_nodes, $max_depth, $target_package // '');
	if ($py->{'ok'}) {
		$py->{'dependency'} ||= 'python3-gi/Atspi';
		return $py;
	}
	if (!$py->{'dependency_missing'}) {
		return {
			ok                => 0,
			service_connected => $py->{'service_connected'} ? 1 : 0,
			available         => 1,
			dependency        => $py->{'dependency'} || 'python3-gi/Atspi',
			error             => $py->{'error'} || 'AT-SPI2 accessibility bus is not available.',
		};
	}
	# gi/Atspi is absent: walk the accessibility bus with gdbus.
	my ($address, $err) = gdbus_bus_address($timeout || 8);
	if (!defined $address) {
		my $msg = trim($err // '');
		my $no_gdbus = $msg =~ /could not run gdbus|No such file|not found/i ? 1 : 0;
		$msg = 'gdbus is not installed or the session bus is not available' unless length $msg;
		return {
			ok                => 0,
			service_connected => 0,
			available         => ($no_gdbus ? 0 : 1),
			dependency        => 'gdbus',
			error             => 'AT-SPI2 accessibility bus is not available: ' . $msg,
		};
	}
	my $tree = gdbus_tree($address, $target_package, $max_nodes, $max_depth, $timeout || 8);
	$tree->{'available'} = 1 unless exists $tree->{'available'};
	return $tree;
}

# --- reading through the fixture or live desktop ----------------------------

sub load_fixture {
	my ($path) = @_;
	my $text = read_file_text($path);
	my $data = eval { JSON::PP::decode_json($text) };
	return undef unless ref $data eq 'HASH';
	my $tree = ref $data->{'tree'} eq 'HASH' ? $data->{'tree'}
		: ref $data->{'root'} eq 'HASH' ? $data->{'root'}
		: $data;
	my %info = (
		ok                => truthy(exists $data->{'ok'} ? $data->{'ok'} : 1) ? 1 : 0,
		service_connected => truthy(exists $data->{'service_connected'} ? $data->{'service_connected'} : 1) ? 1 : 0,
		app               => string_or_empty($data->{'app'} // $data->{'package'}),
		package           => string_or_empty($data->{'package'} // $data->{'app'}),
		window_title      => string_or_empty($data->{'window_title'} // $data->{'title'}),
		tree              => $tree,
		dependency        => string_or_empty($data->{'dependency'} // 'fixture'),
	);
	$info{'error'} = string_or_empty($data->{'error'}) if defined $data->{'error'};
	return \%info;
}

sub pick_tracked_app {
	my ($cfg, $wanted_package, $wanted_mode) = @_;
	my @apps = grep { ref $_ eq 'HASH' && length trim($_->{'package'} // '') } @{ ref $cfg->{'apps'} eq 'ARRAY' ? $cfg->{'apps'} : [] };
	if (defined $wanted_package && length trim($wanted_package)) {
		my $want = lc trim($wanted_package);
		my ($found) = grep { lc trim($_->{'package'}) eq $want } @apps;
		return $found if $found;
		return { package => trim($wanted_package), label => trim($wanted_package), mode => ($wanted_mode || 'probe') };
	}
	if (defined $wanted_mode && length trim($wanted_mode)) {
		my $want_mode = lc trim($wanted_mode);
		my ($found) = grep { lc(trim($_->{'mode'} // '')) eq $want_mode } @apps;
		return $found if $found;
	}
	return $apps[0];
}

sub empty_result {
	my ($ctx, $extra) = @_;
	my %out = (
		ok                => 1,
		service_connected => $ctx->{'connected'} ? 1 : 0,
		package           => $ctx->{'package'} // '',
		app               => $ctx->{'app'} // $ctx->{'package'} // '',
		window_title      => $ctx->{'window_title'} // '',
		line_count        => 0,
		text              => '',
	);
	$out{$_} = $extra->{$_} for keys %{$extra || {}};
	return \%out;
}

sub perform_read {
	my ($mode, $opts) = @_;
	$opts ||= {};
	my $device = signatorial_for_machine();
	my $cfg = resolve_config($device);
	my $timeout = defined $opt_timeout && $opt_timeout > 0 ? $opt_timeout : 8;
	my $max_nodes = defined $opt_max_nodes ? $opt_max_nodes : $cfg->{'max_nodes'};
	my $max_depth = defined $opt_max_depth ? $opt_max_depth : $DEFAULT_MAX_DEPTH;
	my $max_line = defined $opt_max_line ? $opt_max_line : $DEFAULT_MAX_LINE;

	my $wanted_package = defined $opts->{'package'} && length trim($opts->{'package'}) ? trim($opts->{'package'}) : '';
	my $wanted_mode = defined $opts->{'mode'} && length trim($opts->{'mode'}) ? trim($opts->{'mode'}) : '';
	my $entry;
	if ($mode eq 'snapshot') {
		$entry = pick_tracked_app($cfg, $wanted_package, $wanted_mode);
		unless ($entry) {
			return { ok => 0, service_connected => 0, error => 'No tracked app is configured for this machine.' };
		}
		$wanted_package = trim($entry->{'package'});
		$wanted_mode = trim($entry->{'mode'}) if !length($wanted_mode) && defined $entry->{'mode'};
	}

	if (!$cfg->{'enabled'}) {
		my $r = empty_result({ package => $wanted_package, app => $wanted_package, connected => 0 }, { disabled => 1 });
		$r->{'error'} = 'The accessibility service is disabled in this machine\'s settings.';
		return $r;
	}
	if ($cfg->{'paused'}) {
		return empty_result({ package => $wanted_package, app => $wanted_package, connected => 0 }, { paused => 1 });
	}
	if (length($wanted_package) && package_blocked($cfg, $wanted_package)) {
		return empty_result({ package => $wanted_package, app => $wanted_package, connected => 1 }, { blocked => 1 });
	}

	my $info;
	if (defined $opt_fixture && length $opt_fixture) {
		$info = load_fixture($opt_fixture);
		unless ($info) {
			return { ok => 0, service_connected => 0, error => 'The accessibility fixture could not be read.' };
		}
	}
	else {
		$info = live_probe($wanted_package, $max_nodes, $max_depth, $timeout);
	}
	unless ($info->{'ok'}) {
		my %out = (
			ok                => 0,
			service_connected => $info->{'service_connected'} ? 1 : 0,
			error             => $info->{'error'} || 'The AT-SPI2 accessibility tree could not be read.',
		);
		$out{'available'}  = $info->{'available'}  if exists $info->{'available'};
		$out{'dependency'} = $info->{'dependency'} if exists $info->{'dependency'};
		$out{'paused'}     = 1                     if exists $info->{'paused'};
		return \%out;
	}

	my $pkg = length($wanted_package) ? $wanted_package : ($info->{'package'} || '');
	if (length($pkg) && package_blocked($cfg, $pkg)) {
		return empty_result({
			package => $pkg,
			app => $info->{'app'} || $pkg,
			window_title => '',
			connected => 1,
		}, { blocked => 1 });
	}
	if (package_blocked($cfg, $info->{'app'} || '')) {
		return empty_result({
			package => $pkg,
			app => $info->{'app'} || $pkg,
			window_title => '',
			connected => 1,
		}, { blocked => 1 });
	}

	my ($lines, $stats) = flatten_tree($info->{'tree'}, $cfg, {
		max_nodes => $max_nodes,
		max_depth => $max_depth,
		max_line  => $max_line,
	});
	my ($nodes, $window_bounds) = collect_nodes($info->{'tree'}, $cfg, {
		max_nodes => $max_nodes,
		max_depth => $max_depth,
	});
	my %out = (
		ok                => 1,
		service_connected => 1,
		package           => $pkg,
		app               => $info->{'app'} || $pkg,
		window_title      => $info->{'window_title'} || '',
		line_count        => scalar @{$lines},
		text              => join("\n", @{$lines}),
	);
	$out{'nodes'} = $nodes if ref $nodes eq 'ARRAY' && @{$nodes};
	$out{'window_bounds'} = $window_bounds if ref $window_bounds eq 'ARRAY' && @{$window_bounds} >= 4;
	$out{'mode'} = $wanted_mode if length $wanted_mode;
	$out{'at'} = int(time() * 1000) if $mode eq 'snapshot';
	$out{'dependency'} = $info->{'dependency'} if defined $info->{'dependency'};
	$out{'node_count'} = $stats->{'visited'} if $stats;
	$out{'truncated'} = 1 if $stats && $stats->{'truncated'};
	return \%out;
}

# --- active window, title and browser URL ----------------------------------
# The usage watcher needs the focused app and, when it is a browser, the page
# URL so the manager's domain -> app map can keep an appointment running. The
# address bar is the reliable cross-browser source: Firefox names it "Search
# with ... or enter address", Chromium "Address and search bar". A page field
# that happens to be named "Location" is only considered when the focused app
# is a known browser and its text looks like an http(s) URL or bare host.

sub is_browser_app_name {
	my ($name) = @_;
	my $key = lc trim($name);
	return 0 unless length $key;
	my %browser = map { $_ => 1 } qw(
		firefox librewolf waterfox tor-browser mullvad-browser
		chromium chrome google-chrome google-chrome-stable
		brave brave-browser microsoft-edge msedge vivaldi vivaldi-stable
		opera epiphany gnome-web falkon qutebrowser webkit2gtk
	);
	return 1 if $browser{$key};
	return 1 if $key =~ /(?:firefox|chromium|chrome|brave|vivaldi|opera|webkit)/;
	return 0;
}

sub url_looks_like {
	my ($value) = @_;
	my $text = trim($value);
	return '' unless length $text;
	return '' if $text =~ /\s/;
	return $text if $text =~ m{^https?://[^\s]+$}i;
	return '' if $text =~ /^[a-z][a-z0-9+.-]*:/i;
	if ($text =~ m{^(?:localhost|\[[0-9a-fA-F:]+\]|[A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?\.[A-Za-z]{2,})(?::\d+)?(?:[/?#].*)?$}) {
		return 'https://' . $text;
	}
	return '';
}

sub url_candidate_label {
	my ($name, $desc) = @_;
	my $hay = lc trim($name . ' ' . $desc);
	return 0 unless length $hay;
	return 1 if $hay =~ /\b(?:address|location|url)\b/ && $hay =~ /\b(?:bar|box|field|entry)\b/;
	return 1 if $hay =~ /\b(?:enter|type)\s+(?:a\s+|an\s+|the\s+)?(?:address|url|web address)\b/;
	return 1 if $hay =~ /\bsearch\b.*\benter\b.*\baddress\b/;
	return 1 if $hay =~ /^\s*(?:address|location|url)\s*$/;
	return 0;
}

sub node_url_values {
	my ($node) = @_;
	my @values;
	foreach my $field ( qw(url uri href) ) {
		my $value = $node->{$field};
		push @values, $value if defined $value && !ref $value && length trim($value);
	}
	if (ref $node->{'attributes'} eq 'HASH') {
		foreach my $field ( qw(url uri href) ) {
			my $value = $node->{'attributes'}->{$field};
			push @values, $value if defined $value && !ref $value && length trim($value);
		}
	}
	return @values;
}

sub node_text_values {
	my ($node) = @_;
	my $text = $node->{'text'};
	return map { string_or_empty($_) } @{$text} if ref $text eq 'ARRAY';
	return (string_or_empty($text)) if defined $text && !ref $text && length $text;
	return ();
}

sub node_showing {
	my ($node) = @_;
	return 0 if exists $node->{'visible'} && !truthy($node->{'visible'});
	return 0 if exists $node->{'showing'} && !truthy($node->{'showing'});
	if (ref $node->{'state'} eq 'HASH') {
		return 0 if exists $node->{'state'}->{'showing'} && !truthy($node->{'state'}->{'showing'});
		return 0 if truthy($node->{'state'}->{'hidden'}) || truthy($node->{'state'}->{'invisible'});
	}
	elsif (ref $node->{'state'} eq 'ARRAY') {
		my %state = map { lc($_) => 1 } @{ $node->{'state'} };
		return 0 if $state{'hidden'} || $state{'invisible'};
	}
	return 1;
}

sub url_from_tree {
	my ($root, $cfg, $budget) = @_;
	$budget = 1200 unless defined $budget && $budget > 0;
	my %redact = map { lc($_) => 1 } grep { length } @{ ref $cfg eq 'HASH' && ref $cfg->{'redact_fields'} eq 'ARRAY' ? $cfg->{'redact_fields'} : [] };
	my @queue = ($root);
	while (@queue && $budget-- > 0) {
		my $node = shift @queue;
		next unless ref $node eq 'HASH';
		next unless node_showing($node);
		my $role = lc trim(defined $node->{'role'} ? $node->{'role'} : ($node->{'role_name'} // ''));
		next if $role =~ /^(?:password|password[ _-]?text|protected[ _-]?text|passwd)$/;
		# An explicit URL on the node (a web document or a fixture) wins.
		foreach my $value ( node_url_values($node) ) {
			my $url = url_looks_like($value);
			return $url if length $url;
		}
		my $name = trim(defined $node->{'name'} ? $node->{'name'} : ($node->{'label'} // ''));
		my $desc = trim(defined $node->{'description'} ? $node->{'description'} : ($node->{'desc'} // ''));
		my $hay = lc($name . ' ' . $desc);
		my $redacted = 0;
		for my $field ( keys %redact ) {
			if (length $field && index($hay, $field) >= 0) { $redacted = 1; last; }
		}
		if (!$redacted && url_candidate_label($name, $desc)) {
			foreach my $value ( node_text_values($node) ) {
				my $url = url_looks_like($value);
				return $url if length $url;
			}
		}
		if (ref $node->{'children'} eq 'ARRAY') {
			push @queue, grep { ref $_ eq 'HASH' } @{ $node->{'children'} };
		}
	}
	return '';
}

my $PYTHON_OBSTACLES = <<'PYSCRIPT';
import sys, json
from collections import deque
try:
    import gi
    gi.require_version('Atspi', '2.0')
    from gi.repository import Atspi
except Exception as exc:
    print(json.dumps({"dependency_missing": "gi/Atspi", "detail": str(exc)}))
    sys.exit(42)

max_nodes = int(sys.argv[1]) if len(sys.argv) > 1 else 400
per_window = int(sys.argv[2]) if len(sys.argv) > 2 else 120
CONTROL = set(["button", "push button", "toggle button", "check box", "radio button", "checkbox", "radio", "switch", "link", "menu item", "check menu item", "radio menu item", "menu item check", "menu item radio", "combo box", "combo", "list item", "tree item", "tab", "page tab", "page tab list", "tab list", "entry", "text entry", "password text", "spin button", "slider", "scroll bar", "menu", "menu bar", "tool bar", "tool bar item", "check menu", "radio menu", "column header", "row header", "table column header", "table row header", "color chooser", "date editor", "dial", "font chooser"])
TEXT = set(["label", "text", "paragraph", "heading", "caption", "static", "static text", "status bar", "tool tip", "table cell", "tree cell", "list cell", "image", "icon"])

def clean_role(value):
    return ' '.join(str(value or '').replace('_', ' ').replace('-', ' ').lower().split())

def kind_for(role):
    r = clean_role(role)
    if r in CONTROL:
        return 'control'
    if r in TEXT:
        return 'text'
    return ''

def showing(acc):
    try:
        ss = acc.get_state_set()
        if ss is None:
            return True
        state = getattr(Atspi.StateType, 'SHOWING', None)
        return True if state is None else bool(ss.contains(state))
    except Exception:
        return False

def children(acc, limit=64):
    out = []
    try:
        count = int(acc.get_child_count())
    except Exception:
        return out
    for i in range(min(count, limit)):
        try:
            child = acc.get_child(i)
        except Exception:
            child = None
        if child is not None:
            out.append(child)
    return out

def extents(acc):
    try:
        rect = Atspi.Component.get_extents(acc, Atspi.CoordType.SCREEN)
    except Exception:
        try:
            rect = acc.get_extents(Atspi.CoordType.SCREEN)
        except Exception:
            return None
    try:
        if isinstance(rect, (tuple, list)):
            x, y, w, h = rect[:4]
        else:
            x = getattr(rect, 'x')
            y = getattr(rect, 'y')
            w = getattr(rect, 'width', getattr(rect, 'w', None))
            h = getattr(rect, 'height', getattr(rect, 'h', None))
        if w is None or h is None:
            return None
        return float(x), float(y), float(x) + float(w), float(y) + float(h)
    except Exception:
        return None

out = []
used = 0
try:
    desktop = Atspi.get_desktop(0)
except Exception:
    desktop = None
if desktop is None:
    print(json.dumps({"ok": 0, "service_connected": 0, "obstacles": [], "error": "AT-SPI2 accessibility bus is not available (no desktop)"}))
    sys.exit(0)
for app in children(desktop, 64):
    try:
        app_name = str(app.get_name() or '')
    except Exception:
        app_name = ''
    if 'jawnos' in app_name.lower() and 'browse' not in app_name.lower():
        continue
    for win in children(app, 32):
        if used >= max_nodes:
            break
        if not showing(win):
            continue
        branches = children(win)
        window_used = 0
        for index, branch in enumerate(branches):
            if used >= max_nodes or window_used >= per_window:
                break
            remaining = per_window - window_used
            left = max(1, len(branches) - index)
            budget = min(remaining, max(1, remaining // left))
            queue = deque([(branch, 1)])
            local = 0
            while queue and local < budget and used < max_nodes:
                acc, depth = queue.popleft()
                used += 1
                window_used += 1
                local += 1
                try:
                    role = str(acc.get_role_name() or '')
                except Exception:
                    role = ''
                if kind_for(role) and showing(acc):
                    rect = extents(acc)
                    if rect and rect[2] - rect[0] >= 4 and rect[3] - rect[1] >= 4:
                        out.append({"left": rect[0], "top": rect[1], "right": rect[2], "bottom": rect[3], "role": role, "app": app_name})
                if depth < 20 and local < budget and used < max_nodes:
                    for child in children(acc):
                        queue.append((child, depth + 1))
print(json.dumps({"ok": 1, "service_connected": 1, "dependency": "python3-gi/Atspi", "obstacles": out}))
PYSCRIPT

sub gdbus_obstacles {
	my ($address, $max_nodes, $timeout) = @_;
	my $registry = 'org.a11y.atspi.Registry';
	my $root_path = '/org/a11y/atspi/accessible/root';
	my $apps = gdbus_children($address, $registry, $root_path, $timeout);
	my @out;
	my $used = 0;
	my @control = ('button', 'push button', 'toggle button', 'check box', 'radio button', 'checkbox', 'radio', 'switch', 'link', 'menu item', 'check menu item', 'radio menu item', 'menu item check', 'menu item radio', 'combo box', 'combo', 'list item', 'tree item', 'tab', 'page tab', 'page tab list', 'tab list', 'entry', 'text entry', 'password text', 'spin button', 'slider', 'scroll bar', 'menu', 'menu bar', 'tool bar', 'tool bar item', 'check menu', 'radio menu', 'column header', 'row header', 'table column header', 'table row header', 'color chooser', 'date editor', 'dial', 'font chooser');
	my @text = ('label', 'text', 'paragraph', 'heading', 'caption', 'static', 'static text', 'status bar', 'tool tip', 'table cell', 'tree cell', 'list cell', 'image', 'icon');
	my %control = map { $_ => 1 } @control;
	my %text = map { $_ => 1 } @text;
	my $kind_for = sub {
		my $r = lc trim($_[0] // '');
		$r =~ s/[_-]+/ /g;
		$r =~ s/\s+/ /g;
		return 'control' if $control{$r};
		return 'text' if $text{$r};
		return '';
	};
	foreach my $app ( @{$apps} ) {
		last if $used >= $max_nodes;
		my ($bus, $path) = @{$app};
		my $dest = length($bus) ? $bus : $registry;
		my $name = gdbus_field($address, $dest, $path, 'org.a11y.atspi.Accessible.GetName', $timeout);
		next if lc($name) =~ /jawnos/ && lc($name) !~ /browse/;
		my $wins = gdbus_children($address, $dest, $path, $timeout);
		foreach my $win ( @{$wins} ) {
			last if $used >= $max_nodes;
			my ($wbus, $wpath) = @{$win};
			my $wdest = length($wbus) ? $wbus : $dest;
			my $wcap = gdbus_call($address, $wdest, $wpath, 'org.a11y.atspi.Accessible.GetState', $timeout);
			my $wstate = ($wcap->{'ok'} && !$wcap->{'timed_out'}) ? gdbus_state($wcap->{'stdout'}) : {};
			next unless !%{$wstate} || $wstate->{24} || $wstate->{1} || $wstate->{12};
			my @stack = ([ $wdest, $wpath, 0 ]);
			my $local = 0;
			while (@stack && $local < 120 && $used < $max_nodes) {
				my ($dest2, $path2, $depth) = @{ pop @stack };
				$used++;
				$local++;
				my $role = gdbus_field($address, $dest2, $path2, 'org.a11y.atspi.Accessible.GetRoleName', $timeout);
				my $kind = $kind_for->($role);
				if (length $kind) {
					my $scap = gdbus_call($address, $dest2, $path2, 'org.a11y.atspi.Accessible.GetState', $timeout);
					my $state = ($scap->{'ok'} && !$scap->{'timed_out'}) ? gdbus_state($scap->{'stdout'}) : {};
					if (!%{$state} || $state->{24} || $state->{1} || $state->{12}) {
						my $ecap = gdbus_call($address, $dest2, $path2, 'org.a11y.atspi.Component.GetExtents', $timeout, '0');
						if ($ecap->{'ok'} && !$ecap->{'timed_out'}) {
							my @num = (($ecap->{'stdout'} // '') =~ /(-?\d+)/g);
							if (@num >= 4) {
								my ($x, $y, $w, $h) = @num[0..3];
								if ($w >= 4 && $h >= 4) {
									push @out, {
										left => $x + 0, top => $y + 0,
										right => $x + $w, bottom => $y + $h,
										role => $role, app => $name,
									};
								}
							}
						}
					}
				}
				if ($depth < 20 && $local < 120 && $used < $max_nodes) {
					my $kids = gdbus_children($address, $dest2, $path2, $timeout);
					foreach my $kid ( @{$kids} ) {
						my ($kbus, $kpath) = @{$kid};
						push @stack, [ length($kbus) ? $kbus : $dest2, $kpath, $depth + 1 ];
					}
				}
			}
		}
	}
	return \@out;
}

sub perform_obstacles {
	my $device = signatorial_for_machine();
	my $cfg = resolve_config($device);
	my $at = int(time() * 1000);
	my $timeout = defined $opt_timeout && $opt_timeout > 0 ? $opt_timeout : 3;
	my $max_nodes = defined $opt_max_nodes && $opt_max_nodes > 0 ? $opt_max_nodes : 420;
	if (!$cfg->{'enabled'}) {
		return { ok => 1, service_connected => 0, obstacles => [], disabled => 1, at => $at };
	}
	if ($cfg->{'paused'}) {
		return { ok => 1, service_connected => 0, obstacles => [], paused => 1, at => $at };
	}
	my $py = python_reader($PYTHON_OBSTACLES, $timeout, $max_nodes, 120);
	if ($py->{'ok'} && ref $py->{'obstacles'} eq 'ARRAY') {
		$py->{'at'} = $at;
		return $py;
	}
	if (!$py->{'dependency_missing'}) {
		return {
			ok => 0, service_connected => $py->{'service_connected'} ? 1 : 0,
			obstacles => [], at => $at,
			error => $py->{'error'} || 'The AT-SPI2 accessibility tree could not be read.',
		};
	}
	my ($address, $err) = gdbus_bus_address($timeout);
	if (!defined $address) {
		return {
			ok => 0, service_connected => 0, obstacles => [], at => $at,
			dependency => 'gdbus',
			error => 'AT-SPI2 accessibility bus is not available: ' . trim($err // ''),
		};
	}
	my $obstacles = gdbus_obstacles($address, $max_nodes, $timeout);
	return {
		ok => 1, service_connected => 1, dependency => 'gdbus',
		obstacles => $obstacles, at => $at,
	};
}

sub perform_active {
	my $device = signatorial_for_machine();
	my $cfg = resolve_config($device);
	my $at = int(time() * 1000);
	my $timeout = defined $opt_timeout && $opt_timeout > 0 ? $opt_timeout : 8;
	my $max_nodes = defined $opt_max_nodes ? $opt_max_nodes : $cfg->{'max_nodes'};
	$max_nodes = 600 if !defined $max_nodes || $max_nodes < 600;
	my $max_depth = defined $opt_max_depth ? $opt_max_depth : $DEFAULT_MAX_DEPTH;
	if (!$cfg->{'enabled'}) {
		return { ok => 1, service_connected => 0, disabled => 1, url => '', at => $at };
	}
	if ($cfg->{'paused'}) {
		return { ok => 1, service_connected => 0, paused => 1, url => '', at => $at };
	}
	my $info;
	if (defined $opt_fixture && length $opt_fixture) {
		$info = load_fixture($opt_fixture);
		return { ok => 0, service_connected => 0, error => 'The accessibility fixture could not be read.', at => $at }
			unless $info;
	}
	else {
		$info = live_probe('', $max_nodes, $max_depth, $timeout);
	}
	unless ($info->{'ok'}) {
		my %out = (
			ok                => 0,
			service_connected => $info->{'service_connected'} ? 1 : 0,
			error             => $info->{'error'} || 'The AT-SPI2 accessibility tree could not be read.',
			at                => $at,
		);
		$out{'available'}  = $info->{'available'}  if exists $info->{'available'};
		$out{'dependency'} = $info->{'dependency'} if exists $info->{'dependency'};
		return \%out;
	}
	my $pkg = $info->{'package'} || '';
	my $app = $info->{'app'} || $pkg;
	my %out = (
		ok                => 1,
		service_connected => 1,
		package           => $pkg,
		app               => $app,
		window_title      => $info->{'window_title'} || '',
		browser           => (is_browser_app_name($app) || is_browser_app_name($pkg)) ? 1 : 0,
		url               => '',
		at                => $at,
	);
	$out{'dependency'} = $info->{'dependency'} if defined $info->{'dependency'};
	if (length($pkg) && package_blocked($cfg, $pkg)) {
		$out{'blocked'} = 1;
		return \%out;
	}
	if (length($app) && package_blocked($cfg, $app)) {
		$out{'blocked'} = 1;
		return \%out;
	}
	if ($out{'browser'}) {
		my $url = url_from_tree($info->{'tree'}, $cfg, 1200);
		if (length $url) {
			$out{'url'} = $url;
			$out{'url_source'} = 'address_bar';
		}
	}
	return \%out;
}

# --- selftest ---------------------------------------------------------------

sub run_selftest {
	my (@fail, $checks);
	my $check = sub {
		my ($name, $ok) = @_;
		$checks++;
		push @fail, $name unless $ok;
	};
	my $cfg = normalize_config({ max_nodes => 50, redact_fields => ['Social Insurance Number'] });
	$cfg->{'blocked_packages'} = ['com.example.bank'];
	$cfg->{'paused'} = 0;

	my $tree = {
		role => 'frame', name => 'Test Window', visible => 1, children => [
			{ role => 'label', name => 'Hello', visible => 1 },
			{ role => 'label', name => 'Hello', visible => 1 },
			{ role => 'label', name => 'Hidden line', visible => 0 },
			{ role => 'password text', name => 'secret password', visible => 1 },
			{ role => 'entry', name => 'Social Insurance Number', text => '123-456-789', visible => 1 },
			{ role => 'text', text => "Second line\nThird line", visible => 1 },
			{ role => 'text', name => 'Line long enough to be truncated', visible => 1 },
		],
	};
	my ($lines, $stats) = flatten_tree($tree, $cfg, { max_nodes => 50, max_depth => 10, max_line => 20 });
	my $joined = join '|', @{$lines};
	$check->('basic lines', (grep { $_ eq 'Hello' } @{$lines}) == 1);
	$check->('duplicate removed', $joined =~ /Hello\|Hello/ ? 0 : 1);
	$check->('hidden skipped', $joined !~ /Hidden line/);
	$check->('password skipped', $joined !~ /secret password/);
	$check->('redacted field skipped', $joined !~ /123-456-789/);
	$check->('multiline split', $joined =~ /Second line/ && $joined =~ /Third line/);
	$check->('line length capped', !grep({ length $_ > 20 } @{$lines}));
	$check->('visited counted', $stats->{'visited'} > 0);

	my $deep = { role => 'frame', name => 'root', children => [ { role => 'label', name => 'one', children => [ { role => 'label', name => 'two', children => [ { role => 'label', name => 'three' } ] } ] } ] };
	my ($depth_lines) = flatten_tree($deep, $cfg, { max_nodes => 50, max_depth => 1, max_line => 100 });
	$check->('depth cap', join('|', @{$depth_lines}) eq 'root|one');

	my $wide = { role => 'frame', name => 'root', children => [ map { { role => 'label', name => "line $_" } } 1..30 ] };
	my ($cap_lines, $cap_stats) = flatten_tree($wide, $cfg, { max_nodes => 5, max_depth => 5, max_line => 100 });
	$check->('node cap', scalar(@{$cap_lines}) <= 5 && $cap_stats->{'visited'} == 5);

	my $paused = normalize_config({ paused => 'true' });
	$check->('paused parses', $paused->{'paused'} == 1);
	$check->('blocked package exact', package_blocked($cfg, 'com.example.bank') == 1);
	$check->('blocked package suffix', package_blocked($cfg, 'com.example.bank.mobile') == 1);
	$check->('blocked package other', package_blocked($cfg, 'com.example.other') == 0);

	$check->('bare host becomes https', url_looks_like('example.com/checkout') eq 'https://example.com/checkout');
	$check->('https kept', url_looks_like('https://example.com/a?b=1') eq 'https://example.com/a?b=1');
	$check->('prose is not a URL', url_looks_like('Search the web') eq '');
	$check->('about scheme refused', url_looks_like('about:blank') eq '');
	$check->('browser name', is_browser_app_name('Firefox') && is_browser_app_name('google-chrome'));
	$check->('non-browser name', !is_browser_app_name('org.gnome.Terminal'));
	my $browser_tree = {
		role => 'frame', name => 'Example — Firefox', visible => 1, children => [
			{ role => 'entry', name => 'Search with Google or enter address', text => 'https://example.com/page', visible => 1 },
			{ role => 'document web', name => 'Example', visible => 1 },
		],
	};
	$check->('address bar read', url_from_tree($browser_tree, $cfg, 100) eq 'https://example.com/page');
	my $hidden_bar = {
		role => 'frame', name => 'Example — Firefox', visible => 1, children => [
			{ role => 'entry', name => 'Address and search bar', text => 'https://hidden.example/', visible => 0 },
		],
	};
	$check->('hidden bar skipped', url_from_tree($hidden_bar, $cfg, 100) eq '');
	my $redacted_bar = {
		role => 'frame', name => 'Example — Firefox', visible => 1, children => [
			{ role => 'entry', name => 'Address and search bar Social Insurance Number', text => 'https://secret.example/', visible => 1 },
		],
	};
	$check->('redacted bar skipped', url_from_tree($redacted_bar, $cfg, 100) eq '');

	my $json = json_encoder()->encode({
		ok => scalar(@fail) ? 0 : 1,
		selftest => 1,
		checks => $checks + 0,
		failed => \@fail,
	});
	print $json, "\n";
	return scalar(@fail) ? 1 : 0;
}

if ($opt_selftest) {
	exit(run_selftest());
}

if ($opt_status) {
	my $status = live_status(defined $opt_timeout && $opt_timeout > 0 ? $opt_timeout : 3);
	$status->{'ok'} = truthy($status->{'ok'}) ? 1 : 0;
	$status->{'service_connected'} = truthy($status->{'service_connected'}) ? 1 : 0;
	$status->{'available'} = truthy($status->{'available'}) ? 1 : 0 if exists $status->{'available'};
	say_json($status);
	exit 0;
}

if ($opt_obstacles) {
	my $obstacles = perform_obstacles();
	$obstacles->{'ok'} = truthy($obstacles->{'ok'}) ? 1 : 0;
	$obstacles->{'service_connected'} = truthy($obstacles->{'service_connected'}) ? 1 : 0
		if exists $obstacles->{'service_connected'};
	$obstacles->{'obstacles'} = [] unless ref $obstacles->{'obstacles'} eq 'ARRAY';
	say_json($obstacles);
	exit 0;
}

if ($opt_active) {
	my $active = perform_active();
	$active->{'ok'} = truthy($active->{'ok'}) ? 1 : 0;
	$active->{'service_connected'} = truthy($active->{'service_connected'}) ? 1 : 0
		if exists $active->{'service_connected'};
	$active->{'browser'} = truthy($active->{'browser'}) ? 1 : 0 if exists $active->{'browser'};
	say_json($active);
	exit 0;
}

my $mode = $opt_snapshot ? 'snapshot' : 'probe';
my %opts = (
	package => $opt_package,
	mode    => $opt_mode,
);
my $result = perform_read($mode, \%opts);
$result->{'ok'} = truthy($result->{'ok'}) ? 1 : 0;
$result->{'service_connected'} = truthy($result->{'service_connected'}) ? 1 : 0;
say_json($result);
exit 0;
