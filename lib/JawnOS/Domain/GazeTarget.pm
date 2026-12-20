package subs;

# GazeTarget: a short, in-memory look at where the person's eyes were when
# they spoke, resolved to one window on their screen. The page keeps only a
# few recent samples in memory and forwards them with a Guide turn; the server
# hit-tests them against the local window rectangles, votes, and hands the
# Guide one hint line. Nothing here is stored, logged or used as a control
# target: it is a hint from the eyes, like the voice speaker line.
#
# Loaded on demand by lib/JawnOS/Domain/Loader.pm.

use strict;
use warnings;
use utf8;
no warnings 'uninitialized';

use JSON::PP ();

my $GAZE_MAX_SAMPLES = 16;
my $GAZE_MIN_SAMPLES = 3;
my $GAZE_WIN_RATIO = 0.6;

my $gaze_clean = sub {
	my ($v, $max) = @_;
	$v = defined $v && !ref $v ? "$v" : '';
	$v =~ s/[\x00-\x1f\x7f]+/ /g;
	$v =~ s/^\s+|\s+$//g;
	$v =~ s/\s+/ /g;
	$v = substr($v, 0, $max) if defined $max && length($v) > $max;
	return $v;
};

my $gaze_num = sub {
	my ($v) = @_;
	return undef if !defined $v || ref $v;
	return undef unless "$v" =~ /^-?(?:\d+(?:\.\d+)?|\.\d+)(?:[eE][-+]?\d+)?$/;
	my $n = 0 + $v;
	return undef if $n != $n || $n > 1e9 || $n < -1e9;
	return $n;
};

# Parse the optional `gaze` parameter a page may send with a Guide turn. Its
# body is {"samples":[{"nx":0.42,"ny":0.31}, ...]} in full-screen fractions,
# capped and clamped, plus an optional "display":{"width","height"} naming the
# device-pixel frame those fractions span (the slice-2 shape; absent from a
# slice-1 body). A bad body is the empty hash, so a forged or oversized value
# changes nothing.
sub gaze_target_meta_from_json {
	my ($json) = @_;
	return {} unless defined $json && !ref $json && length $json;
	my $data = eval { JSON::PP::decode_json($json) };
	return {} unless ref $data eq 'HASH';
	my $raw = $data->{'samples'};
	return {} unless ref $raw eq 'ARRAY';
	my @samples;
	foreach my $item (@{$raw}) {
		last if @samples >= $GAZE_MAX_SAMPLES;
		next unless ref $item eq 'HASH';
		my $nx = $gaze_num->($item->{'nx'});
		my $ny = $gaze_num->($item->{'ny'});
		next unless defined $nx && defined $ny;
		$nx = 0 if $nx < 0;
		$nx = 1 if $nx > 1;
		$ny = 0 if $ny < 0;
		$ny = 1 if $ny > 1;
		push @samples, {
			nx => 0 + sprintf('%.4f', $nx),
			ny => 0 + sprintf('%.4f', $ny),
		};
	}
	return {} unless @samples;
	my $out = { samples => \@samples };
	# The full-screen frame the fractions were measured against. Optional and
	# bounded; an unknown key or a bad size is dropped, never fatal.
	my $display = ref $data->{'display'} eq 'HASH' ? $data->{'display'} : undef;
	if ($display) {
		my $dw = $gaze_num->($display->{'width'});
		my $dh = $gaze_num->($display->{'height'});
		if (defined $dw && defined $dh && $dw > 0 && $dh > 0) {
			$out->{'display'} = {
				width  => int($dw > 16384 ? 16384 : $dw),
				height => int($dh > 16384 ? 16384 : $dh),
			};
		}
	}
	return $out;
}

sub _gaze_window_bounds {
	my ($w) = @_;
	my $arr = $w->{'window_bounds'};
	if (ref $arr eq 'ARRAY' && @{$arr} == 4) {
		my ($l, $t, $r, $b) = map { $gaze_num->($_) } @{$arr};
		return ($l, $t, $r, $b)
			if defined $l && defined $t && defined $r && defined $b && $r > $l && $b > $t;
	}
	my $box = ref $w->{'window'} eq 'HASH' ? $w->{'window'} : $w;
	my $l = $gaze_num->($box->{'left'});
	my $t = $gaze_num->($box->{'top'});
	my $r = $gaze_num->($box->{'right'});
	my $b = $gaze_num->($box->{'bottom'});
	return ($l, $t, $r, $b)
		if defined $l && defined $t && defined $r && defined $b && $r > $l && $b > $t;
	my $width = $gaze_num->($box->{'width'});
	my $height = $gaze_num->($box->{'height'});
	return (undef) unless defined $l && defined $t && defined $width && defined $height;
	$r = $l + $width;
	$b = $t + $height;
	return (undef) unless $r > $l && $b > $t;
	return ($l, $t, $r, $b);
}

sub _gaze_median {
	my ($nums) = @_;
	my @v = sort { $a <=> $b } @{$nums || []};
	return 0 unless @v;
	my $m = int(@v / 2);
	return (@v % 2) ? $v[$m] : (($v[$m - 1] + $v[$m]) / 2);
}

# Pure gaze-to-window resolver. $args:
#   samples => [ { nx, ny }, ... ]   screen fractions, 0..1 over the FULL
#                                    display, never the WebUI window
#   windows => [ { id, title, app, active, minimized, private,
#                  window_bounds => [left, top, right, bottom] (screen pixels) } ]
#   screen  => { width, height }     screen pixels; when the gaze body carries
#                                    the page's full-screen frame, callers pass
#                                    that instead so both sides divide by the
#                                    same extents (a scaled display would
#                                    otherwise shift every fraction)
# Returns { ok => 1, window => {...}, votes, samples, confidence, percent,
# median => [nx, ny] } when one window owns most samples and the lead is clear;
# otherwise { ok => 0, reason => 'no_samples' | 'too_few_samples' | 'no_screen'
# | 'no_windows' | 'outside' | 'ambiguous' }. The window list is in stacking
# order bottom to top, so the last window containing a sample is the one on top.
sub gaze_target_resolve {
	my ($args) = @_;
	$args = {} unless ref $args eq 'HASH';
	my $raw_samples = ref $args->{'samples'} eq 'ARRAY' ? $args->{'samples'} : [];
	my @points;
	foreach my $s (@{$raw_samples}) {
		next unless ref $s eq 'HASH';
		my $nx = $gaze_num->($s->{'nx'});
		my $ny = $gaze_num->($s->{'ny'});
		next unless defined $nx && defined $ny;
		$nx = 0 if $nx < 0;
		$nx = 1 if $nx > 1;
		$ny = 0 if $ny < 0;
		$ny = 1 if $ny > 1;
		push @points, [ $nx, $ny ];
	}
	return { ok => 0, reason => 'no_samples', samples => 0 } unless @points;
	return { ok => 0, reason => 'too_few_samples', samples => scalar @points }
		if @points < $GAZE_MIN_SAMPLES;
	my $screen = ref $args->{'screen'} eq 'HASH' ? $args->{'screen'} : {};
	my $sw = $gaze_num->($screen->{'width'});
	my $sh = $gaze_num->($screen->{'height'});
	return { ok => 0, reason => 'no_screen', samples => scalar @points }
		unless defined $sw && $sh && $sw > 0 && $sh > 0;
	my $raw_windows = ref $args->{'windows'} eq 'ARRAY' ? $args->{'windows'} : [];
	my @windows;
	my $index = 0;
	foreach my $w (@{$raw_windows}) {
		my $order = $index++;
		next unless ref $w eq 'HASH';
		next if $w->{'minimized'};
		next if $w->{'private'};
		my ($l, $t, $r, $b) = _gaze_window_bounds($w);
		next unless defined $l;
		my $fl = $l / $sw;
		my $ft = $t / $sh;
		my $fr = $r / $sw;
		my $fb = $b / $sh;
		$fl = 0 if $fl < 0;
		$ft = 0 if $ft < 0;
		$fr = 1 if $fr > 1;
		$fb = 1 if $fb > 1;
		next unless $fr > $fl && $fb > $ft;
		my $id = $gaze_clean->($w->{'id'} // '', 80);
		push @windows, {
			key => length $id ? ('id:' . $id) : ('ix:' . $order),
			order => $order,
			id => (defined $w->{'id'} && !ref $w->{'id'} ? $w->{'id'} : ''),
			title => $gaze_clean->($w->{'title'} // '', 120),
			app => $gaze_clean->($w->{'app'} // '', 80),
			active => $w->{'active'} ? 1 : 0,
			left => $fl,
			top => $ft,
			right => $fr,
			bottom => $fb,
		};
	}
	return { ok => 0, reason => 'no_windows', samples => scalar @points } unless @windows;
	my (%votes, %hits, $outside);
	foreach my $p (@points) {
		my ($nx, $ny) = @{$p};
		my $hit;
		foreach my $w (@windows) {
			next unless $nx >= $w->{'left'} && $nx <= $w->{'right'}
				&& $ny >= $w->{'top'} && $ny <= $w->{'bottom'};
			$hit = $w;
		}
		if (!$hit) {
			$outside++;
			next;
		}
		$votes{$hit->{'key'}}++;
		push @{ $hits{$hit->{'key'}} }, $p;
	}
	my $total = scalar @points;
	my @ranked = sort {
		($votes{$b->{'key'}} || 0) <=> ($votes{$a->{'key'}} || 0)
			|| $b->{'order'} <=> $a->{'order'}
	} @windows;
	my $top = $ranked[0];
	my $win = $top ? ($votes{$top->{'key'}} || 0) : 0;
	return { ok => 0, reason => 'outside', samples => $total, outside => $outside }
		unless $win;
	my $second = 0;
	foreach my $w (@windows) {
		next if $w->{'key'} eq $top->{'key'};
		my $v = $votes{$w->{'key'}} || 0;
		$second = $v if $v > $second;
	}
	my $conf = $win / $total;
	if ($win < 2 || $conf < $GAZE_WIN_RATIO || $win == $second) {
		return {
			ok => 0, reason => 'ambiguous', samples => $total,
			votes => $win, second => $second,
			best => $top->{'title'} || $top->{'app'} || '',
		};
	}
	my @pts = @{ $hits{$top->{'key'}} || [] };
	my $mx = _gaze_median([ map { $_->[0] } @pts ]);
	my $my = _gaze_median([ map { $_->[1] } @pts ]);
	return {
		ok => 1,
		window => {
			id => $top->{'id'},
			title => $top->{'title'},
			app => $top->{'app'},
			active => $top->{'active'},
			bounds => [ map { 0 + sprintf('%.4f', $_) } $top->{'left'}, $top->{'top'}, $top->{'right'}, $top->{'bottom'} ],
		},
		votes => $win,
		samples => $total,
		outside => $outside || 0,
		confidence => 0 + sprintf('%.4f', $conf),
		percent => int(0.5 + 100 * $conf),
		median => [ 0 + sprintf('%.4f', $mx), 0 + sprintf('%.4f', $my) ],
	};
}

# Narrow a successful resolution to the few scalars the prompt and the turn
# meta carry: no raw window list, no rectangle, no sample log.
sub gaze_target_window_meta {
	my ($res) = @_;
	return {} unless ref $res eq 'HASH' && $res->{'ok'} && ref $res->{'window'} eq 'HASH';
	my $w = $res->{'window'};
	my $title = $gaze_clean->($w->{'title'} // '', 120);
	my $app = $gaze_clean->($w->{'app'} // '', 80);
	return {} unless length $title || length $app;
	my $percent = $gaze_num->($res->{'percent'});
	$percent = int(0.5 + 100 * $gaze_num->($res->{'confidence'})) unless defined $percent;
	my $samples = $gaze_num->($res->{'samples'});
	my $votes = $gaze_num->($res->{'votes'});
	return {
		title => $title,
		app => $app,
		(defined $w->{'id'} && !ref $w->{'id'} && length "$w->{'id'}"
			? (id => $gaze_clean->($w->{'id'}, 80)) : ()),
		active => $w->{'active'} ? 1 : 0,
		percent => int($percent + 0.5),
		samples => int($samples || 0),
		votes => int($votes || 0),
	};
}

# The one line the Guide's prompt gets. Only a confident vote writes a line;
# a missing, ambiguous or empty window is silence, not a guess.
sub gaze_target_prompt {
	my ($meta) = @_;
	my $g = (ref $meta eq 'HASH' && ref $meta->{'gaze_window'} eq 'HASH')
		? $meta->{'gaze_window'} : undef;
	return '' unless $g;
	my $title = $gaze_clean->($g->{'title'}, 120);
	my $app = $gaze_clean->($g->{'app'}, 80);
	return '' unless length $title || length $app;
	my $percent = $gaze_num->($g->{'percent'});
	my $samples = $gaze_num->($g->{'samples'});
	my $what = length $title ? ('the "' . $title . '" window') : 'a window';
	$what .= ' (' . $app . ')' if length $app && $app ne $title;
	my $line = 'When they spoke their eyes were mostly on ' . $what;
	if (defined $percent) {
		$line .= ' (';
		$line .= int($samples) . ' samples, ' if defined $samples && $samples > 0;
		$line .= int($percent + 0.5) . '%';
		$line .= ')';
	}
	$line .= '. Treat that as a hint from where they were looking, not proof: '
		. 'if the words name a different window, trust the words.' . "\n";
	return $line;
}

# Whether the machine has eye tracking on (the same machine row with the
# house-wide fallback Desk and the gaze route read).
sub gaze_target_enabled {
	my $value = eval { &subs::setting_grabber({ app => 'health', setting => 'eye_tracking' }) };
	$value = eval { &subs::setting_grabber({ app => 'health', setting => 'eye_tracking', device => 'all' }) }
		unless defined $value && !ref $value && length $value;
	return (defined $value && !ref $value && $value eq 'on') ? 1 : 0;
}

# The full-screen frame the fractions span. The window list's own screen size
# wins whenever it is usable (it comes from the X11 display the rectangles were
# read against); only when the list reports none does the page's frame apply —
# the body's optional display first, then the caller-supplied frame from the
# gaze post's frame_w/frame_h. A bad or missing size on either side never makes
# the resolver guess.
sub gaze_target_screen_frame {
	my ($meta, $opts, $list) = @_;
	my $ls = ref $list eq 'HASH' ? $list->{'screen'} : undef;
	if (ref $ls eq 'HASH') {
		my $w = $gaze_num->($ls->{'width'});
		my $h = $gaze_num->($ls->{'height'});
		return $ls if defined $w && defined $h && $w > 0 && $h > 0;
	}
	foreach my $cand ($meta->{'display'}, (ref $opts eq 'HASH' ? $opts->{'frame'} : undef)) {
		next unless ref $cand eq 'HASH';
		my $w = $gaze_num->($cand->{'width'});
		my $h = $gaze_num->($cand->{'height'});
		return { width => $w, height => $h } if defined $w && defined $h && $w > 0 && $h > 0;
	}
	return $list->{'screen'};
}

# The whole turn-side step: parse the page's gaze log, honour the switch, ask
# the local screen for its windows, resolve and return the compact hint hash.
# Any missing piece answers the empty hash, so the prompt is unchanged.
# $opts may carry the gaze route's frame as { frame => { width, height } } (the
# full-screen extents the page measured, from its `frame_w`/`frame_h` post); a
# body that names its own display wins over it.
sub gaze_target_turn_context {
	my ($json, $opts) = @_;
	$opts = {} unless ref $opts eq 'HASH';
	my $meta = gaze_target_meta_from_json($json);
	return {} unless ref $meta->{'samples'} eq 'ARRAY' && @{ $meta->{'samples'} };
	my $enabled = exists $opts->{'enabled'} ? $opts->{'enabled'} : gaze_target_enabled();
	return {} unless $enabled;
	my $list = exists $opts->{'windows'}
		? $opts->{'windows'}
		: eval { &subs::guide_device_window_list() };
	return {} unless ref $list eq 'HASH' && $list->{'ok'};
	my $res = gaze_target_resolve({
		samples => $meta->{'samples'},
		windows => $list->{'windows'},
		# Gaze fractions always span the full screen. When the page reported the
		# frame it measured against (its body's display, or the gaze route's
		# frame), hit-test on those extents rather than the server's own reading
		# of the display; that keeps a scaled desktop's CSS versus device pixels
		# from pointing at a neighbouring window.
		screen => gaze_target_screen_frame($meta, $opts, $list),
	});
	return {} unless ref $res eq 'HASH' && $res->{'ok'};
	return gaze_target_window_meta($res);
}

1;
