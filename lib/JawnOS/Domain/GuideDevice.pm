package subs;

# GuideDevice: the Guide's screen and browser commands on the desktop and the
# phone. The phone talks to the Android accessibility bridge and the Android
# open.url bridge; the desktop reads the focused window through
# scripts/accessibility_linux.pl (AT-SPI2) and injects pointer or keyboard
# actions through perl/remote_input.pl (xdotool on X11, dotool/ydotool/wtype on
# Wayland). Screen text and node lists are volatile context: nothing here
# stores a snapshot, a node list or an address in a setting or a log.
#
# Loaded on demand by lib/JawnOS/Domain/Loader.pm.

use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'experimental::args_array_with_signatures';
no warnings 'uninitialized';

my $clean = sub {
	my ($v, $max) = @_;
	$v = defined $v && !ref $v ? "$v" : '';
	$v =~ s/[\r\n\t]+/ /g;
	$v =~ s/^\s+|\s+$//g;
	$v =~ s/\s+/ /g;
	$v = substr($v, 0, $max) if defined $max && length($v) > $max;
	return $v;
};

my $is_mobile = sub {
	my $d = eval { &subs::device_setter() };
	$d = 'computer' unless defined $d && !ref $d && length $d;
	return lc($d) eq 'mobile' ? 1 : 0;
};

# A web address only: http or https, a real host and no control characters.
# A bare host with a dot is taken as https; a scheme this Guide does not open
# (file:, javascript:, data:) is refused before anything runs.
my $normalize_url = sub {
	my ($raw) = @_;
	my $u = $clean->($raw, 2000);
	return (undef, 'Which address should I open?') unless length $u;
	return (undef, 'That address is too long to open.') if length($u) > 1800;
	if ($u =~ m{^[A-Za-z][A-Za-z0-9+.-]*:}) {
		return (undef, 'I can only open an http or https address.')
			unless $u =~ m{^https?://}i;
	}
	else {
		return (undef, 'That does not look like a web address.')
			unless $u =~ /\.[A-Za-z0-9-]/ && $u !~ /\s/;
		$u = 'https://' . $u;
	}
	my ($scheme, $rest) = $u =~ m{^(https?)://(.+)$}i or
		return (undef, 'That does not look like a web address.');
	my ($authority) = split m{[/?#]}, $rest, 2;
	return (undef, 'That does not look like a web address.')
		unless defined $authority && length $authority
			&& $authority =~ /^[A-Za-z0-9.\[\]:-]+$/;
	return (undef, 'That does not look like a web address.')
		unless $authority =~ /[A-Za-z0-9]/;
	return (lc($scheme) . '://' . $rest, '');
};

# Open a URL in chromium (or the named browser) on the desktop, or through the
# phone's own open.url bridge on Android.
sub guide_device_open_url($args = undef) {
	$args = {} unless ref $args eq 'HASH';
	my $raw = defined $args->{'url'} && !ref $args->{'url'} ? "$args->{'url'}"
		: defined $args->{'address'} && !ref $args->{'address'} ? "$args->{'address'}"
		: defined $args->{'text'} && !ref $args->{'text'} ? "$args->{'text'}" : '';
	my $browser = $clean->($args->{'browser'} // $args->{'app'}, 60);
	$browser = '' if $browser =~ /^(?:default|system|browser|internet|web)$/i;
	my ($url, $why) = $normalize_url->($raw);
	unless (defined $url) {
		my $msg = $why || 'Which address should I open?';
		return { ok => 0, error => $msg, speech => $msg };
	}
	if ($is_mobile->()) {
		my $res = eval { &subs::device_call('open.url', { url => $url }, 4) };
		if (!defined $res || ref $res ne 'HASH') {
			my $msg = 'The phone bridge did not answer.';
			return { ok => 0, error => $msg, speech => $msg };
		}
		my $err = $res->{'error'} // '';
		$err = '' if ref $err;
		my $ok = (exists $res->{'ok'} && !$res->{'ok'}) ? 0 : 1;
		if (!$ok || length $err) {
			my $msg = length $err ? "$err" : 'The phone could not open that address.';
			$msg .= '.' if length $msg && $msg !~ /[.!?]$/;
			return { ok => 0, error => $msg, speech => $msg };
		}
		return { ok => 1, url => $url, target => 'phone',
			speech => 'Opened ' . $url . ' on the phone.' };
	}
	my $ok = eval {
		require JawnOS::Platform::Shell;
		JawnOS::Platform::Shell::open_url_in($browser, $url);
	};
	$ok = $ok ? 1 : 0;
	unless ($ok) {
		my $msg = length $browser
			? ('I could not open ' . $browser . ' on this machine; it may not be installed.')
			: 'I could not open a browser on this machine.';
		return { ok => 0, error => $msg, speech => $msg };
	}
	my $where = length $browser ? (' in ' . $browser) : '';
	return { ok => 1, url => $url, browser => $browser, target => 'desktop',
		speech => 'Opened ' . $url . $where . '.' };
}

my $node_label = sub {
	my ($n) = @_;
	my $name = $clean->($n->{'name'} // $n->{'label'}, 100);
	my $desc = $clean->($n->{'desc'} // $n->{'description'} // $n->{'content_description'} // $n->{'content_desc'}, 100);
	my $text = $clean->($n->{'text'}, 100);
	my $label = $name;
	$label = $desc if !length $label && length $desc;
	$label = $text if !length $label && length $text;
	return $label;
};

my $node_lines = sub {
	my ($nodes, $max_lines) = @_;
	$max_lines ||= 60;
	my (@lines, %seen);
	return \@lines unless ref $nodes eq 'ARRAY';
	foreach my $n ( @{$nodes} ) {
		next unless ref $n eq 'HASH';
		my $id = $clean->($n->{'id'} // $n->{'resource_id'}, 40);
		my $role = $clean->($n->{'role'}, 30);
		my $label = $node_label->($n);
		next unless length $id && (length $label || length $role);
		my $line = '[' . $id . ']';
		$line .= ' ' . $role if length $role;
		$line .= ' "' . $label . '"' if length $label;
		next if $seen{$line}++;
		push @lines, $line;
		last if @lines >= $max_lines;
	}
	return \@lines;
};

my $desktop_probe = sub {
	my $probe = eval { &subs::accessibility_linux_probe({}) };
	$probe = { ok => 0, error => 'The desktop accessibility reader did not answer.' }
		unless ref $probe eq 'HASH';
	return $probe;
};

my $desktop_summary = sub {
	my ($ctx) = @_;
	$ctx ||= {};
	my $app = $clean->($ctx->{'app'}, 80);
	my $title = $clean->($ctx->{'window_title'}, 120);
	my $out = "On the desktop's screen";
	$out .= ': ' . $title if length $title;
	$out .= ' (' . $app . ')' if length $app && $app ne $title;
	$out .= '.';
	my $lines = $ctx->{'line_count'};
	$out .= ' ' . $lines . ' line' . ($lines == 1 ? '' : 's') . ' visible.'
		if defined $lines && !ref $lines && "$lines" =~ /^\d+$/;
	my $text = defined $ctx->{'text'} && !ref $ctx->{'text'} ? "$ctx->{'text'}" : '';
	$text =~ s/\r\n?/\n/g;
	$text =~ s/^\s+|\s+$//g;
	$text = substr($text, 0, 4000) . '…' if length($text) > 4000;
	$out .= "\n" . $text if length $text;
	my $nlines = $node_lines->($ctx->{'nodes'}, 60);
	if (@{$nlines}) {
		$out .= "\nScreen nodes (use the id as the action target):\n" . join("\n", @{$nlines});
	}
	return $out;
};

# Read the active window's visible text and node ids. The phone returns its
# context with node ids from the Android accessibility service; the desktop
# runs scripts/accessibility_linux.pl, whose probe includes the focused
# window's nodes with bounds. Volatile: callers keep the summary for one
# answer only.
sub guide_device_screen_read($args = undef) {
	$args = {} unless ref $args eq 'HASH';
	if ($is_mobile->()) {
		my $r = eval { &subs::accessibility_screen_context($args) };
		$r = { ok => 0, error => 'Android bridge did not answer' } unless ref $r eq 'HASH';
		if (!$r->{'ok'}) {
			my $msg = eval { &subs::accessibility_error_message($r->{'error'}) }
				|| 'The accessibility service is not available on this machine.';
			return { ok => 0, error => $msg, speech => $msg };
		}
		my $summary = eval { &subs::accessibility_screen_context_summary($r->{'context'}) }
			|| 'The phone screen was read but had no readable text.';
		return { ok => 1, target => 'phone', context => $r->{'context'},
			speech => $summary, summary => $summary, volatile => 1 };
	}
	my $probe = $desktop_probe->();
	if (!$probe->{'ok'} || !$probe->{'service_connected'}) {
		my $msg = $clean->($probe->{'error'}, 300);
		$msg = 'The desktop accessibility service is not available.' unless length $msg;
		return { ok => 0, error => $msg, speech => $msg };
	}
	my $ctx = {
		package => $probe->{'package'} // '',
		app => $probe->{'app'} // '',
		window_title => $probe->{'window_title'} // '',
		line_count => $probe->{'line_count'},
		text => $probe->{'text'} // '',
		nodes => ref $probe->{'nodes'} eq 'ARRAY' ? $probe->{'nodes'} : [],
		(ref $probe->{'window_bounds'} eq 'ARRAY' ? (window_bounds => $probe->{'window_bounds'}) : ()),
	};
	my $summary = $desktop_summary->($ctx);
	return { ok => 1, target => 'desktop', context => $ctx,
		speech => $summary, summary => $summary, volatile => 1 };
}

my $load_remote_input = sub {
	return 1 if defined &remote_input::inject_batch;
	my $ok = eval { require './perl/remote_input.pl'; 1 };
	return $ok ? 1 : 0;
};

my $screen_geometry = sub {
	$load_remote_input->();
	my $g = eval { &remote_input::screen_geometry() };
	return (ref $g eq 'ARRAY' && $g->[0] && $g->[1] && $g->[0] > 0 && $g->[1] > 0)
		? [ int($g->[0]), int($g->[1]) ] : [ 1920, 1080 ];
};

my $inject_batch = sub {
	my ($batch) = @_;
	return (0, 'The desktop input helper is not loaded.') unless $load_remote_input->();
	my $backend = eval { &remote_input::backend() };
	unless (defined $backend && length $backend && $backend ne 'none') {
		return (0, 'I cannot control the pointer or keyboard on this machine (install xdotool for X11, or dotool/ydotool for Wayland).');
	}
	my $n = eval { &remote_input::inject_batch($backend, $batch) };
	$n = 0 unless defined $n && $n > 0;
	return ($n, $n ? '' : 'The desktop did not accept the input.');
};

my $find_desktop_node = sub {
	my ($probe, $id) = @_;
	my $nodes = ref $probe->{'nodes'} eq 'ARRAY' ? $probe->{'nodes'} : [];
	foreach my $n ( @{$nodes} ) {
		next unless ref $n eq 'HASH';
		my $nid = $clean->($n->{'id'} // $n->{'resource_id'}, 80);
		return $n if length $nid && $nid eq $id;
	}
	return undef;
};

my $node_center = sub {
	my ($node, $geo) = @_;
	my %box;
	foreach my $k (qw(left top right bottom)) {
		my $v = $node->{$k};
		return undef unless defined $v && !ref $v && $v =~ /^-?\d+(?:\.\d+)?$/;
		$box{$k} = $v + 0;
	}
	return undef unless $box{'right'} > $box{'left'} && $box{'bottom'} > $box{'top'};
	my ($w, $h) = @{$geo};
	my $cx = int(($box{'left'} + $box{'right'}) / 2);
	my $cy = int(($box{'top'} + $box{'bottom'}) / 2);
	$cx = 0 if $cx < 0;
	$cy = 0 if $cy < 0;
	$cx = $w - 1 if $cx >= $w;
	$cy = $h - 1 if $cy >= $h;
	return ($cx, $cy);
};

# Act on the screen after validation and the confirmation hold. On the phone
# this is the Android accessibility action; on the desktop it injects the
# pointer or keyboard through remote_input (scroll at the focused window's
# centre, click at the centre of the node whose id came from screen_context,
# and type after focusing a named node when one is given).
sub guide_device_screen_action($args = undef) {
	$args = {} unless ref $args eq 'HASH';
	my $act = lc($clean->($args->{'action'}, 40));
	if ($is_mobile->()) {
		my $r = eval { &subs::accessibility_action($args) };
		$r = { ok => 0, error => 'Android bridge did not answer' } unless ref $r eq 'HASH';
		return $r;
	}
	return { ok => 0, error => 'unsupported_action' }
		unless $act =~ /^(?:click|set_text|scroll_forward|scroll_backward)$/;
	my $geo = $screen_geometry->();
	my ($batch, $matched);
	if ($act eq 'scroll_forward' || $act eq 'scroll_backward') {
		my $probe = $desktop_probe->();
		my ($cx, $cy) = (int($geo->[0] / 2), int($geo->[1] / 2));
		if ($probe->{'ok'} && ref $probe->{'window_bounds'} eq 'ARRAY') {
			my $wb = $probe->{'window_bounds'};
			if (@{$wb} >= 4 && $wb->[2] > $wb->[0] && $wb->[3] > $wb->[1]) {
				$cx = int(($wb->[0] + $wb->[2]) / 2);
				$cy = int(($wb->[1] + $wb->[3]) / 2);
			}
		}
		my $dy = $act eq 'scroll_forward' ? 3 : -3;
		$batch = [ [ 'move', $cx, $cy, $geo->[0], $geo->[1] ], [ 'wheel', $dy, 0 ] ];
	}
	elsif ($act eq 'click') {
		my $id = $clean->($args->{'resource_id'}, 80);
		return { ok => 0, error => 'missing_resource_id' } unless length $id;
		my $probe = $desktop_probe->();
		unless ($probe->{'ok'} && $probe->{'service_connected'}) {
			my $msg = $clean->($probe->{'error'}, 300) || 'The desktop accessibility service is not available.';
			$msg = 'The desktop accessibility service is not available.' unless $msg =~ /\s/;
			return { ok => 0, error => $msg };
		}
		my $node = $find_desktop_node->($probe, $id);
		return { ok => 0, error => 'That screen node is no longer on the desktop.' } unless $node;
		my ($cx, $cy) = $node_center->($node, $geo);
		return { ok => 0, error => 'That screen node has no clickable bounds.' } unless defined $cx;
		$matched = $id;
		$batch = [
			[ 'move', $cx, $cy, $geo->[0], $geo->[1] ],
			[ 'mousedown', 'left' ], [ 'mouseup', 'left' ],
		];
	}
	elsif ($act eq 'set_text') {
		my $text = defined $args->{'text'} && !ref $args->{'text'} ? "$args->{'text'}" : '';
		my @b;
		my $id = $clean->($args->{'resource_id'}, 80);
		if (length $id) {
			my $probe = $desktop_probe->();
			if ($probe->{'ok'} && $probe->{'service_connected'}) {
				my $node = $find_desktop_node->($probe, $id);
				if ($node) {
					my ($cx, $cy) = $node_center->($node, $geo);
					if (defined $cx) {
						push @b, [ 'move', $cx, $cy, $geo->[0], $geo->[1] ],
							[ 'mousedown', 'left' ], [ 'mouseup', 'left' ];
						$matched = $id;
					}
				}
			}
		}
		push @b, [ 'type', $text ];
		$batch = \@b;
	}
	my ($n, $err) = $inject_batch->($batch);
	return { ok => 0, error => $err } if length $err;
	return {
		ok => 1, action => $act, applied => $n,
		(length($matched // '') ? (matched => $matched) : ()),
	};
}

1;
