package subs;

# The Guide's workspace answers: the house's desks, the windows each machine
# says it has open, the machines themselves and their health, the saved rooms
# the console keeps, and the window flow the house recorded. Read-only and
# bounded.
#
# Sources, read directly because a Domain sub may not call a Manager sub (t/49):
# - subs::workspace_house_read (the house's per-desk settings rows and the
#   per-machine `rosters` the switcher pools);
# - subs::levels_snapshot (each machine's CPU, CPU scope, RAM, cores, battery,
#   PPH/ETA and `seen` mark; the cached levels row the System card renders);
# - subs::remote_machine_lister({ self => 'no', mirrors => 'none' }) (the peer
#   rows' online/device/name facts, merged by signatorial);
# - eval { &crew::advert_list() } (a peer's advertised `load1`, when one is
#   fresh; a missing or zero load is unknown, never idle);
# - subs::window_events_spans (the open/close flow the clothesline draws);
# - subs::db_query on `websockets` (`app = 'tab'`, `room is not null`), the same
#   read action_45301 serves as the console's saved rooms.
#
# What this cannot know, and says so:
# - per-window CPU. The host has a CPU reading; a browser window is not a
#   process, so no window carries its own CPU here.
# - another machine's active desk. The desk in front is local to that screen;
#   only this browser's own `local` payload names the active desk it is showing.
# - exact remote rectangles and a remote live picture. A roster names windows,
#   not their boxes; a live picture exists only when a roster row carries a
#   `share_url`.
#
# Privacy: a local window marked private (data-private, private or data_private
# yes) is skipped before it can be counted or spoken, and its title is never
# invented. The browser also filters private windows before sending the local
# payload; this module does not trust that alone.
#
# The controller route is GET /manager/help/workspace_query (action_37756); the
# voice fast path is $guide_fast_workspace in Guide.pm. Nothing here writes,
# stages or invokes a route.

use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';

use Mojo::JSON qw(decode_json);

sub _guide_workspace_clean {
	my ($v) = @_;
	$v = '' unless defined $v && !ref $v;
	$v =~ s/^\s+|\s+$//g;
	$v =~ s/\s+/ /g;
	return $v;
}

sub _guide_workspace_num {
	my ($v) = @_;
	return undef unless defined $v && !ref $v && "$v" =~ /^-?[0-9]+(?:\.[0-9]+)?$/;
	return 0 + $v;
}

sub _guide_workspace_when {
	my ($ms) = @_;
	return '' unless defined $ms && !ref $ms && "$ms" =~ /^[0-9]+$/ && $ms > 0;
	$ms *= 1000 if $ms < 100000000000;
	my $when = localtime(int($ms / 1000))->strftime('%b %d, %Y at %I:%M %p');
	$when =~ s/ at 0(\d)/ at $1/;
	return $when;
}

sub _guide_workspace_short_when {
	my ($ms) = @_;
	return '' unless defined $ms && !ref $ms && "$ms" =~ /^[0-9]+$/ && $ms > 0;
	$ms *= 1000 if $ms < 100000000000;
	my $when = localtime(int($ms / 1000))->strftime('%I:%M %p');
	$when =~ s/^0(\d)/$1/;
	return $when;
}

sub _guide_workspace_age {
	my ($seconds) = @_;
	return '' unless defined $seconds;
	$seconds = int($seconds);
	$seconds = 0 if $seconds < 0;
	return 'just now' if $seconds < 60;
	return '1 minute ago' if $seconds < 120;
	return int($seconds / 60) . ' minutes ago' if $seconds < 3600;
	my $hours = int($seconds / 3600);
	return $hours . ($hours == 1 ? ' hour ago' : ' hours ago') if $seconds < 86400;
	my $days = int($seconds / 86400);
	return $days . ($days == 1 ? ' day ago' : ' days ago');
}

sub _guide_workspace_since {
	my ($ms, $now) = @_;
	$now ||= &subs::rightNow();
	return '' unless defined $ms && $ms > 0;
	return _guide_workspace_age(($now - $ms) / 1000);
}

sub _guide_workspace_house {
	my $house = eval { &subs::workspace_house_read() };
	return {} unless ref $house eq 'HASH';
	return $house;
}

sub _guide_workspace_desks {
	my $house = _guide_workspace_house();
	return ref $house->{'workspaces'} eq 'ARRAY' ? $house->{'workspaces'} : [];
}

sub _guide_workspace_desk_name {
	my ($desk) = @_;
	return 'a desk' unless ref $desk eq 'HASH';
	my $name = _guide_workspace_clean($desk->{'name'} // '');
	return $name if length $name;
	my $id = _guide_workspace_clean($desk->{'id'} // '');
	return $id if length $id;
	return 'a desk';
}

sub _guide_workspace_desk_id {
	my ($desk) = @_;
	return '' unless ref $desk eq 'HASH';
	return _guide_workspace_clean($desk->{'id'} // '');
}

sub _guide_workspace_rosters {
	my ($desk) = @_;
	return [] unless ref $desk eq 'HASH';
	my $rosters = ref $desk->{'rosters'} eq 'ARRAY' ? $desk->{'rosters'} : [];
	return $rosters if @{ $rosters };
	# A house from before the per-machine rosters keeps its desk's legacy
	# `windows` array. workspace_house_read fills that from the host's roster
	# when one exists, so reading it only when no roster exists avoids counting
	# the same windows twice.
	my $windows = ref $desk->{'windows'} eq 'ARRAY' ? $desk->{'windows'} : [];
	return [] unless @{ $windows };
	return [ {
		signatorial => _guide_workspace_clean($desk->{'host'} // ''),
		name        => _guide_workspace_clean($desk->{'host_name'} // ''),
		windows     => $windows,
		updated     => _guide_workspace_num($desk->{'updated'}),
		legacy      => 1,
	} ];
}

sub _guide_workspace_windows {
	my ($roster) = @_;
	return [] unless ref $roster eq 'HASH';
	return ref $roster->{'windows'} eq 'ARRAY' ? $roster->{'windows'} : [];
}

# A roster not reported within fifteen minutes is stale: its machine may be
# asleep or its page gone, so its windows are not open windows now. It remains
# readable as a roster and is named by the stale mode.
sub _guide_workspace_roster_stale {
	my ($roster) = @_;
	return 0 unless ref $roster eq 'HASH';
	my $updated = _guide_workspace_num($roster->{'updated'});
	return 0 unless defined $updated && $updated > 0;
	return ((&subs::rightNow() - $updated) > 15 * 60 * 1000) ? 1 : 0;
}

sub _guide_workspace_live_rosters {
	my ($desk) = @_;
	return [ grep { ref $_ eq 'HASH' && !_guide_workspace_roster_stale($_) } @{ _guide_workspace_rosters($desk) } ];
}

sub _guide_workspace_private {
	my ($window) = @_;
	return 0 unless ref $window eq 'HASH';
	foreach my $key (qw(private data_private data-private)) {
		my $v = $window->{$key};
		next unless defined $v && !ref $v;
		return 1 if lc(_guide_workspace_clean($v)) =~ /^(?:yes|1|true|on)$/;
	}
	return 0;
}

# The browser's own view: the desk in front, the desks it knows and the windows
# open there. The payload may arrive as a decoded hash or the JSON the browser
# posts. Private windows are dropped here, before any mode can count or name
# them.
sub _guide_workspace_local {
	my ($args) = @_;
	$args = {} unless ref $args eq 'HASH';
	my $local = $args->{'local'};
	if (defined $local && !ref $local) {
		$local = eval { decode_json($local) };
	}
	return undef unless ref $local eq 'HASH';
	my @windows = grep { ref $_ eq 'HASH' && !_guide_workspace_private($_) }
		@{ ref $local->{'windows'} eq 'ARRAY' ? $local->{'windows'} : [] };
	my %copy = %{$local};
	$copy{'windows'} = \@windows;
	return \%copy;
}

sub _guide_workspace_local_active {
	my ($local) = @_;
	return undef unless ref $local eq 'HASH';
	my $active = $local->{'active'};
	return $active if ref $active eq 'HASH';
	return undef;
}

sub _guide_workspace_local_desk_id {
	my ($local) = @_;
	my $active = _guide_workspace_local_active($local);
	return '' unless $active;
	return _guide_workspace_clean($active->{'id'} // '');
}

sub _guide_workspace_declines_local {
	return 'I can only see the house\'s desks from here; the desk in front is local to your screen.';
}

sub _guide_workspace_declines_window_cpu {
	return 'I can see the host\'s CPU, not one window\'s CPU; a browser window is not a process.';
}

sub _guide_workspace_declines_remote_active {
	return 'I cannot see another machine\'s active desk: the desk in front is local to that screen, and only a browser that supplies its own desk can name it.';
}

sub _guide_workspace_declines_rectangles {
	return 'I cannot see another machine\'s exact window rectangles: its roster names the windows, not where they sit on that screen.';
}

sub _guide_workspace_declines_picture {
	return 'I cannot see a remote machine\'s live picture unless its roster carries a share link.';
}

# ---- machines -------------------------------------------------------------

sub _guide_workspace_machine_names {
	my ($m) = @_;
	return () unless ref $m eq 'HASH';
	my @names = ($m->{'name'}, $m->{'hostname'}, $m->{'device'}, $m->{'signatorial'}, $m->{'uuid'});
	push @names, values %{ $m->{'names'} } if ref $m->{'names'} eq 'HASH';
	my @out;
	my %seen;
	foreach my $n (@names) {
		$n = _guide_workspace_clean($n);
		next unless length $n;
		next if $seen{lc $n}++;
		push @out, $n;
	}
	return @out;
}

sub _guide_workspace_machine_hit {
	my ($m, $word, $exact) = @_;
	my $w = lc _guide_workspace_clean($word);
	return 0 unless length $w;
	foreach my $n (_guide_workspace_machine_names($m)) {
		my $l = lc $n;
		return 1 if $exact ? $l eq $w : index($l, $w) >= 0;
	}
	return 0;
}

sub _guide_workspace_machine_matches {
	my ($machines, $word) = @_;
	my @list = grep { ref $_ eq 'HASH' } @{ ref $machines eq 'ARRAY' ? $machines : [] };
	my @exact = grep { _guide_workspace_machine_hit($_, $word, 1) } @list;
	return @exact if @exact;
	return grep { _guide_workspace_machine_hit($_, $word, 0) } @list;
}

sub _guide_workspace_machines {
	my ($desks) = @_;
	$desks = [] unless ref $desks eq 'ARRAY';
	my $now = &subs::rightNow();
	my %by;
	my @order;

	my $key_for = sub {
		my ($row) = @_;
		my $sig = _guide_workspace_clean($row->{'signatorial'} // '');
		my $uuid = _guide_workspace_clean($row->{'uuid'} // '');
		my $name = lc _guide_workspace_clean($row->{'hostname'} // $row->{'device'} // '');
		return "sig:$sig" if length $sig;
		return "uuid:$uuid" if length $uuid;
		return "name:$name" if length $name;
		return '';
	};

	my $add = sub {
		my ($row, $origin) = @_;
		return unless ref $row eq 'HASH';
		my $key = $key_for->($row);
		return unless length $key;
		my $m = $by{$key};
		unless ($m) {
			$m = {
				key => $key, signatorial => '', uuid => '', name => '', hostname => '',
				device => '', names => {}, desks => [], local => 0, online => 0,
				seen => undef, load1 => undef, cpu => undef, cpu_scope => '',
				mem => undef, mem_total_kb => undef, cores => undef, battery => undef,
				source => '',
			};
			$by{$key} = $m;
			push @order, $key;
		}
		$m->{'source'} = $origin if !length $m->{'source'};
		my $sig = _guide_workspace_clean($row->{'signatorial'} // '');
		$m->{'signatorial'} = $sig if length $sig;
		my $uuid = _guide_workspace_clean($row->{'uuid'} // '');
		$m->{'uuid'} = $uuid if length $uuid;
		my $name = _guide_workspace_clean($row->{'hostname'} // '');
		$m->{'hostname'} = $name if length $name;
		my $device = _guide_workspace_clean($row->{'device'} // '');
		$m->{'device'} = $device if length $device;
		$m->{'names'}{$name} = $name if length $name;
		$m->{'names'}{$device} = $device if length $device;
		$m->{'local'} = 1 if $row->{'local'};
		my $seen = _guide_workspace_num($row->{'seen'});
		$m->{'seen'} = $seen if defined $seen && $seen > 0;

		my $usage = ref $row->{'usage'} eq 'HASH' ? $row->{'usage'} : {};
		my $cpu = _guide_workspace_num($usage->{'cpu'});
		$m->{'cpu'} = $cpu if defined $cpu;
		my $scope = _guide_workspace_clean($usage->{'cpu_scope'} // '');
		$m->{'cpu_scope'} = $scope if length $scope;
		my $mem = _guide_workspace_num($usage->{'mem'});
		$m->{'mem'} = $mem if defined $mem;
		my $total = _guide_workspace_num($usage->{'mem_total_kb'});
		$m->{'mem_total_kb'} = $total if defined $total;
		my $cores = _guide_workspace_num($usage->{'cores'});
		$m->{'cores'} = $cores if defined $cores && $cores > 0;

		if (ref $row->{'battery'} eq 'HASH') {
			my %battery = %{ $row->{'battery'} };
			$m->{'battery'} = \%battery;
		}

		if ($origin eq 'levels') {
			my $online = 0;
			if ($row->{'local'}) {
				$online = 1;
			}
			elsif ($row->{'stale'}) {
				$online = 0;
			}
			elsif (defined $m->{'seen'} && $m->{'seen'} > 0) {
				$online = ($now - $m->{'seen'} <= 15 * 60 * 1000) ? 1 : 0;
			}
			else {
				$online = 1;
			}
			$m->{'online'} = 1 if $online;
		}
		elsif ($origin eq 'lister') {
			my $online = (($row->{'connection'} || '') eq 'active'
				|| ($row->{'status'} || '') eq 'connected'
				|| ($row->{'lan'} || '') eq 'yes') ? 1 : 0;
			$m->{'online'} = 1 if $online;
		}
	};

	my $levels = eval { &subs::levels_snapshot() };
	if (ref $levels eq 'HASH' && ref $levels->{'machines'} eq 'ARRAY') {
		$add->($_, 'levels') foreach @{ $levels->{'machines'} };
	}
	my $listed = eval { &subs::remote_machine_lister({ self => 'no', mirrors => 'none' }) };
	if (ref $listed eq 'ARRAY') {
		$add->($_, 'lister') foreach @{ $listed };
	}

	# A peer's advertised load, when its advert is fresh. Zero and undefined are
	# unknown: a quiet machine is not the same as a machine that did not say.
	my $adverts = eval { &crew::advert_list() };
	if (ref $adverts eq 'ARRAY') {
		foreach my $advert (@{ $adverts }) {
			next unless ref $advert eq 'HASH';
			my $sig = _guide_workspace_clean($advert->{'signatorial'} // '');
			next unless length $sig;
			my $abilities = ref $advert->{'abilities'} eq 'HASH' ? $advert->{'abilities'} : {};
			my $load = _guide_workspace_num($abilities->{'load1'});
			next unless defined $load && $load > 0;
			foreach my $m (values %by) {
				next unless _guide_workspace_clean($m->{'signatorial'} // '') eq $sig;
				$m->{'load1'} = $load;
				last;
			}
		}
	}

	# A desk names its host even when no peer row or levels row carries it: keep
	# a placeholder so host/online answers stay honest rather than inventing one.
	foreach my $desk (@{ $desks }) {
		next unless ref $desk eq 'HASH';
		my $host = _guide_workspace_clean($desk->{'host'} // '');
		next unless length $host;
		my ($m) = grep {
			_guide_workspace_clean($_->{'signatorial'} // '') eq $host
				|| _guide_workspace_clean($_->{'uuid'} // '') eq $host
		} values %by;
		unless ($m) {
			my $key = "host:$host";
			$m = {
				key => $key, signatorial => $host, uuid => '', name => '', hostname => '',
				device => '', names => {}, desks => [], local => 0, online => 0,
				seen => undef, load1 => undef, cpu => undef, cpu_scope => '',
				mem => undef, mem_total_kb => undef, cores => undef, battery => undef,
				source => 'desk',
			};
			$by{$key} = $m;
			push @order, $key;
		}
		my $host_name = _guide_workspace_clean($desk->{'host_name'} // '');
		$m->{'hostname'} = $host_name if length $host_name;
		$m->{'names'}{$host_name} = $host_name if length $host_name;
		my $label = _guide_workspace_desk_name($desk);
		push @{ $m->{'desks'} }, $label unless grep { $_ eq $label } @{ $m->{'desks'} };
	}

	my @out = map { $by{$_} } @order;
	foreach my $m (@out) {
		my $name = _guide_workspace_clean($m->{'hostname'} // '');
		$name = _guide_workspace_clean($m->{'device'} // '') unless length $name;
		$name = $m->{'local'} ? 'this machine' : $m->{'signatorial'} unless length $name;
		$m->{'name'} = $name;
	}
	return \@out;
}

sub _guide_workspace_online_word {
	my ($m) = @_;
	return 'online' unless ref $m eq 'HASH';
	return 'this machine' if $m->{'local'};
	return $m->{'online'} ? 'online' : 'offline';
}

sub _guide_workspace_is_hot {
	my ($m) = @_;
	return 0 unless ref $m eq 'HASH';
	my $cpu = _guide_workspace_num($m->{'cpu'});
	return 1 if defined $cpu && $cpu >= 80;
	my $load = _guide_workspace_num($m->{'load1'});
	my $cores = _guide_workspace_num($m->{'cores'});
	return 1 if defined $load && $load > 0 && defined $cores && $cores > 0 && $load > $cores;
	return 0;
}

sub _guide_workspace_machine_line {
	my ($m) = @_;
	return 'a machine' unless ref $m eq 'HASH';
	my @parts;
	my $name = _guide_workspace_clean($m->{'name'} // '');
	$name = 'a machine' unless length $name;
	my $line = $name . ' (' . _guide_workspace_online_word($m) . ')';
	my $cpu = _guide_workspace_num($m->{'cpu'});
	push @parts, int($cpu) . '% CPU' if defined $cpu;
	my $mem = _guide_workspace_num($m->{'mem'});
	push @parts, int($mem) . '% RAM' if defined $mem;
	if (ref $m->{'battery'} eq 'HASH') {
		my $pct = _guide_workspace_num($m->{'battery'}{'percentage'} // $m->{'battery'}{'battery'});
		if (defined $pct) {
			my $status = _guide_workspace_clean($m->{'battery'}{'status'} // '');
			push @parts, int($pct) . '% battery' . (length $status ? " ($status)" : '');
		}
	}
	my $load = _guide_workspace_num($m->{'load1'});
	my $cores = _guide_workspace_num($m->{'cores'});
	if (defined $load && $load > 0) {
		push @parts, 'load ' . $load . (defined $cores && $cores > 0 ? ' over ' . int($cores) . ' cores' : '');
	}
	push @parts, 'hot' if _guide_workspace_is_hot($m);
	return $line . (@parts ? ': ' . join(', ', @parts) : '');
}

# ---- windows --------------------------------------------------------------

sub _guide_workspace_window_label {
	my ($w) = @_;
	return 'a window' unless ref $w eq 'HASH';
	my $app = _guide_workspace_clean($w->{'app'} // '');
	my $title = _guide_workspace_clean($w->{'title'} // '');
	$app = ucfirst $app;
	my $label = length $app ? $app : 'A window';
	$label .= ' (' . $title . ')' if length $title;
	return $label;
}

sub _guide_workspace_window_hit {
	my ($w, $word) = @_;
	my $q = lc _guide_workspace_clean($word);
	return 0 unless length $q;
	return 1 if index(lc(_guide_workspace_clean($w->{'app'} // '')), $q) >= 0;
	return 1 if index(lc(_guide_workspace_clean($w->{'title'} // '')), $q) >= 0;
	return 0;
}

# Every window the house's rosters report, optionally for one machine, tagged
# with the desk and machine that reported it.
sub _guide_workspace_all_windows {
	my ($desks, $machine_sig) = @_;
	$desks = [] unless ref $desks eq 'ARRAY';
	my $sig = lc _guide_workspace_clean($machine_sig // '');
	my @out;
	foreach my $desk (@{ $desks }) {
		next unless ref $desk eq 'HASH';
		my $desk_id = _guide_workspace_desk_id($desk);
		my $desk_name = _guide_workspace_desk_name($desk);
		foreach my $roster (@{ _guide_workspace_live_rosters($desk) }) {
			next unless ref $roster eq 'HASH';
			my $roster_sig = lc _guide_workspace_clean($roster->{'signatorial'} // '');
			next if length $sig && $roster_sig ne $sig;
			my $machine_name = _guide_workspace_clean($roster->{'name'} // '');
			foreach my $window (@{ _guide_workspace_windows($roster) }) {
				next unless ref $window eq 'HASH';
				next if _guide_workspace_private($window);
				push @out, {
					%{ $window },
					desk_id => $desk_id,
					desk_name => $desk_name,
					machine_sig => $roster_sig,
					machine_name => $machine_name,
					source => 'roster',
				};
			}
		}
	}
	return \@out;
}

sub _guide_workspace_local_window_list {
	my ($local, $desks) = @_;
	$desks = [] unless ref $desks eq 'ARRAY';
	return [] unless ref $local eq 'HASH';
	my $active = _guide_workspace_local_active($local);
	my $active_id = $active ? _guide_workspace_clean($active->{'id'} // '') : '';
	my $desk_name = $active ? _guide_workspace_clean($active->{'name'} // '') : '';
	my ($desk) = grep {
		ref $_ eq 'HASH' && _guide_workspace_desk_id($_) eq $active_id
	} @{ $desks };
	$desk_name = _guide_workspace_desk_name($desk)
		if length $active_id && !length $desk_name && $desk;
	my @out;
	foreach my $window (@{ ref $local->{'windows'} eq 'ARRAY' ? $local->{'windows'} : [] }) {
		next unless ref $window eq 'HASH';
		next if _guide_workspace_private($window);
		push @out, {
			%{ $window },
			desk_id => $active_id,
			desk_name => $desk_name,
			machine_name => 'this machine',
			source => 'local',
		};
	}
	return \@out;
}

sub _guide_workspace_window_detail {
	my ($window) = @_;
	return 'a window' unless ref $window eq 'HASH';
	my @parts;
	push @parts, _guide_workspace_window_label($window);
	push @parts, 'on desk ' . _guide_workspace_clean($window->{'desk_name'} // '') if length _guide_workspace_clean($window->{'desk_name'} // '');
	push @parts, 'reported by ' . _guide_workspace_clean($window->{'machine_name'} // '') if length _guide_workspace_clean($window->{'machine_name'} // '') && ($window->{'source'} // '') ne 'local';
	my $visible = lc _guide_workspace_clean($window->{'visible'} // '');
	push @parts, $visible eq 'no' ? 'minimized' : 'on screen' if $visible eq 'no' || $visible eq 'yes';
	my $size = lc _guide_workspace_clean($window->{'size'} // '');
	push @parts, $size eq 'max' ? 'maximized' : 'in a normal frame' if $size eq 'max' || $size eq 'normal';
	my $share = _guide_workspace_clean($window->{'share_url'} // '');
	push @parts, 'sharing a live picture at ' . $share if length $share;
	return join(', ', @parts);
}

# ---- saved rooms ----------------------------------------------------------

sub _guide_workspace_rooms {
	my $q = eval {
		&subs::db_query(
			q{select room, timestamp, windows from websockets where app = ? and room is not null order by timestamp desc limit 80},
			'tab',
		);
	};
	return [] unless $q;
	my %seen;
	my @rooms;
	foreach my $row ( @{ $q->hashes } ) {
		my $name = _guide_workspace_clean($row->{'room'} // '');
		next unless length $name && !$seen{$name}++;
		my $windows = eval { decode_json($row->{'windows'} // '') } || {};
		my $count = 0;
		foreach my $w ( values %{ ref $windows eq 'HASH' ? $windows : {} } ) {
			$count++ if ref $w eq 'HASH' && ($w->{'type'} || '') eq 'window';
		}
		push @rooms, { name => $name, timestamp => 0 + ($row->{'timestamp'} || 0), windows => $count };
	}
	return \@rooms;
}

sub _guide_workspace_room_matches {
	my ($rooms, $word) = @_;
	my $w = lc _guide_workspace_clean($word);
	return () unless length $w;
	my @exact = grep { lc(_guide_workspace_clean($_->{'name'} // '')) eq $w } @{ $rooms };
	return @exact if @exact;
	return grep { index(lc(_guide_workspace_clean($_->{'name'} // '')), $w) >= 0 } @{ $rooms };
}

# ---- time bounds ----------------------------------------------------------

sub _guide_workspace_bounds {
	my ($args) = @_;
	$args = {} unless ref $args eq 'HASH';
	my $now = &subs::rightNow();
	my $to = _guide_workspace_num($args->{'timestamp'});
	$to = $now unless defined $to && $to > 0;
	$to *= 1000 if $to > 0 && $to < 100000000000;
	my $since = _guide_workspace_num($args->{'since'});
	if (defined $since && $since > 0) {
		$since *= 1000 if $since < 100000000000;
		return ($since, $to, 'since ' . _guide_workspace_when($since));
	}
	return ($to - 24 * 60 * 60 * 1000, $to, 'in the last 24 hours');
}

sub _guide_workspace_spans {
	my ($args) = @_;
	my ($from, $to) = _guide_workspace_bounds($args);
	my $read = eval { &subs::window_events_spans(from => $from, to => $to, limit => 2000) };
	return { spans => [], count => 0 } unless ref $read eq 'HASH';
	return $read;
}

sub _guide_workspace_span_time {
	my ($span) = @_;
	return '' unless ref $span eq 'HASH';
	return $span->{'closed'} if defined $span->{'closed'};
	return $span->{'opened'} if defined $span->{'opened'};
	return '';
}

sub _guide_workspace_span_line {
	my ($span) = @_;
	return 'a window' unless ref $span eq 'HASH';
	my $app = _guide_workspace_clean($span->{'app'} // '');
	$app = ucfirst $app;
	$app = 'A window' unless length $app;
	my $machine = _guide_workspace_clean($span->{'hostname'} // '');
	my $line = $app . (length $machine ? ' on ' . $machine : '');
	if (defined $span->{'opened'} && defined $span->{'closed'}) {
		$line .= ' opened at ' . _guide_workspace_short_when($span->{'opened'})
			. ' and closed at ' . _guide_workspace_short_when($span->{'closed'});
		my $ms = $span->{'duration_ms'};
		if (defined $ms && $ms >= 0) {
			$line .= ' (' . _guide_workspace_duration($ms) . ')';
		}
	}
	elsif (defined $span->{'opened'}) {
		$line .= ' opened at ' . _guide_workspace_short_when($span->{'opened'}) . ' and is still open';
	}
	elsif (defined $span->{'closed'}) {
		$line .= ' closed at ' . _guide_workspace_short_when($span->{'closed'}) . ' (its open was before this range)';
	}
	return $line;
}

sub _guide_workspace_duration {
	my ($ms) = @_;
	return '' unless defined $ms && $ms >= 0;
	my $seconds = int($ms / 1000);
	return 'under a minute' if $seconds < 60;
	my $minutes = int($seconds / 60);
	return $minutes . ($minutes == 1 ? ' minute' : ' minutes') if $minutes < 60;
	my $hours = int($minutes / 60);
	my $rest = $minutes % 60;
	return $hours . ($hours == 1 ? ' hour' : ' hours') . ($rest ? ' ' . $rest . ' minutes' : '');
}

sub _guide_workspace_stale_rosters {
	my ($desks) = @_;
	$desks = [] unless ref $desks eq 'ARRAY';
	my $now = &subs::rightNow();
	my @rows;
	foreach my $desk (@{ $desks }) {
		next unless ref $desk eq 'HASH';
		my $desk_name = _guide_workspace_desk_name($desk);
		foreach my $roster (@{ _guide_workspace_rosters($desk) }) {
			next unless ref $roster eq 'HASH';
			my $updated = _guide_workspace_num($roster->{'updated'});
			next unless defined $updated && $updated > 0;
			my $age = ($now - $updated) / 1000;
			next unless $age > 15 * 60;
			push @rows, {
				desk => $desk_name,
				machine => _guide_workspace_clean($roster->{'name'} // $roster->{'signatorial'} // 'a machine'),
				updated => $updated,
				age => $age,
			};
		}
	}
	return @rows;
}

# ---- the answer -----------------------------------------------------------

# Answer one workspace question. $args: mode (status, desks, desk, active,
# windows, window, machines, machine, activity, remote, roster, stale, rooms,
# room, counts, host, history, recent, closed), desk, machine, app, q, search,
# count, timestamp, since, local. Returns {ok, speech} or {ok => 0, error}.
sub guide_workspace_answer {
	my ($args) = @_;
	$args = {} unless ref $args eq 'HASH';

	my $mode = lc _guide_workspace_clean($args->{'mode'});
	$mode =~ s/\s+/_/g;
	$mode = 'status' unless length $mode;
	$mode = 'status'   if $mode eq 'summary' || $mode eq 'overview' || $mode eq 'workspace';
	$mode = 'desks'    if $mode eq 'workspaces' || $mode eq 'desk_list';
	$mode = 'active'   if $mode eq 'current' || $mode eq 'front' || $mode eq 'current_desk';
	$mode = 'windows'  if $mode eq 'open_windows' || $mode eq 'window_list';
	$mode = 'machines' if $mode eq 'computers' || $mode eq 'machine_list';
	$mode = 'rooms'    if $mode eq 'saved_rooms';
	$mode = 'closed'   if $mode eq 'closed_today' || $mode eq 'closed_windows';
	$mode = 'activity' if $mode eq 'usage' || $mode eq 'cpu_usage' || $mode eq 'health';
	$mode = 'stale'    if $mode eq 'stale_rosters';

	my $window_cpu = $mode =~ /^(?:cpu|window_cpu|per_window_cpu|process|processes|process_cpu|window_usage|usage_per_window)$/;
	return { ok => 0, error => _guide_workspace_declines_window_cpu() } if $window_cpu;

	my $rectangles = $mode =~ /^(?:rectangles?|bounds|geometry|window_bounds|positions?|screens?)$/;
	return { ok => 0, error => _guide_workspace_declines_rectangles() } if $rectangles;
	my $picture = $mode =~ /^(?:picture|pictures|screenshot|screen_shot|live|live_picture|remote_screen|stream)$/;
	return { ok => 0, error => _guide_workspace_declines_picture() } if $picture;

	my %known = map { $_ => 1 } qw(status desks desk active windows window machines machine activity remote roster stale rooms room counts host history recent closed);
	return { ok => 0, error => 'I could not read that workspace question.' } unless $known{$mode};

	my $desk_word = _guide_workspace_clean($args->{'desk'} // '');
	my $machine_word = _guide_workspace_clean($args->{'machine'} // '');
	my $query = _guide_workspace_clean($args->{'q'} // '');
	$query = _guide_workspace_clean($args->{'search'} // '') unless length $query;
	$query = _guide_workspace_clean($args->{'app'} // '') unless length $query;
	my $count = _guide_workspace_num($args->{'count'});
	$count = 5 unless defined $count && $count > 0;
	$count = 50 if $count > 50;

	my $desks = _guide_workspace_desks();
	my $local = _guide_workspace_local($args);
	my $machines = _guide_workspace_machines($desks);
	my $local_windows = _guide_workspace_local_window_list($local, $desks);
	my $house_windows = _guide_workspace_all_windows($desks);

	if ($mode eq 'status') {
		my @parts;
		push @parts, scalar(@{ $desks }) . ' desk' . (@{ $desks } == 1 ? '' : 's');
		my $online = scalar grep { $_->{'online'} || $_->{'local'} } @{ $machines };
		push @parts, $online . ' of ' . scalar(@{ $machines }) . ' machine' . (@{ $machines } == 1 ? '' : 's') . ' online';
		push @parts, scalar(@{ $house_windows }) . ' window' . (@{ $house_windows } == 1 ? '' : 's') . ' reported across the house rosters';
		my $rooms = _guide_workspace_rooms();
		push @parts, scalar(@{ $rooms }) . ' saved room' . (@{ $rooms } == 1 ? '' : 's');
		my $speech = 'Workspaces: ' . join(', ', @parts) . '.';
		my $active = _guide_workspace_local_active($local);
		if ($active) {
			my $name = _guide_workspace_clean($active->{'name'} // $active->{'id'} // '');
			$speech .= ' This screen shows ' . $name . ' with ' . scalar(@{ $local_windows }) . ' window' . (@{ $local_windows } == 1 ? '' : 's') . ' open.' if length $name;
		}
		else {
			$speech .= ' ' . _guide_workspace_declines_local();
		}
		return { ok => 1, speech => $speech };
	}

	if ($mode eq 'desks') {
		return { ok => 1, speech => 'No desks are saved in the house yet.' } unless @{ $desks };
		my $local_active = _guide_workspace_local_desk_id($local);
		my @spoken;
		foreach my $desk (@{ $desks }) {
			next unless ref $desk eq 'HASH';
			my $id = _guide_workspace_desk_id($desk);
			my $name = _guide_workspace_desk_name($desk);
			my @bits;
			push @bits, 'this screen\'s desk' if length $local_active && $id eq $local_active;
			my $host = _guide_workspace_clean($desk->{'host'} // '');
			push @bits, 'host ' . _guide_workspace_clean($desk->{'host_name'} || $host) if length $host || length _guide_workspace_clean($desk->{'host_name'} // '');
			push @bits, 'unclaimed' unless length $host;
			my @rosters = @{ _guide_workspace_live_rosters($desk) };
			my $windows = 0;
			$windows += scalar @{ _guide_workspace_windows($_) } foreach @rosters;
			push @bits, $windows . ' window' . ($windows == 1 ? '' : 's') . ' reported';
			push @spoken, $name . (length $id ? ' [' . $id . ']' : '') . (@bits ? ' - ' . join(', ', @bits) : '');
		}
		return { ok => 1, speech => scalar(@{ $desks }) . ' desk' . (@{ $desks } == 1 ? '' : 's') . ': ' . join('; ', @spoken) . '.' };
	}

	if ($mode eq 'desk' || $mode eq 'host') {
		my $desk;
		if (length $desk_word) {
			my @hits = _guide_workspace_desk_matches($desks, $desk_word);
			return { ok => 0, error => 'More than one desk matches ' . $desk_word . ': ' . join(', ', map { _guide_workspace_desk_name($_) } @hits) . '.' } if @hits > 1;
			$desk = $hits[0];
			return { ok => 0, error => 'No desk matches ' . $desk_word . '.' } unless $desk;
		}
		elsif ($mode eq 'host') {
			my $active = _guide_workspace_local_active($local);
			my $active_id = $active ? _guide_workspace_clean($active->{'id'} // '') : '';
			($desk) = grep { ref $_ eq 'HASH' && _guide_workspace_desk_id($_) eq $active_id } @{ $desks } if length $active_id;
			return { ok => 0, error => _guide_workspace_declines_local() } unless $desk;
		}
		else {
			return { ok => 0, error => 'Name the desk to read.' };
		}

		if ($mode eq 'host') {
			my $name = _guide_workspace_desk_name($desk);
			my $host = _guide_workspace_clean($desk->{'host'} // '');
			return { ok => 1, speech => 'Desk ' . $name . ' names no host, so it is unclaimed.' } unless length $host;
			my $host_name = _guide_workspace_clean($desk->{'host_name'} // '');
			my ($machine) = _guide_workspace_machine_matches($machines, length $host_name ? $host_name : $host);
			my $label = length $host_name ? $host_name : $host;
			if ($machine) {
				my $online = _guide_workspace_online_word($machine);
				return { ok => 1, speech => 'Desk ' . $name . ' is hosted by ' . $label . ', which is ' . $online . '.' };
			}
			return { ok => 1, speech => 'Desk ' . $name . ' is hosted by ' . $label . ', which I do not see among the machines I know.' };
		}

		my $name = _guide_workspace_desk_name($desk);
		my $id = _guide_workspace_desk_id($desk);
		my $host = _guide_workspace_clean($desk->{'host'} // '');
		my $host_name = _guide_workspace_clean($desk->{'host_name'} // '');
		my @parts;
		push @parts, 'id ' . $id if length $id;
		if (length $host) {
			push @parts, 'hosted by ' . (length $host_name ? $host_name : $host);
		}
		else {
			push @parts, 'unclaimed';
		}
		my @windows;
		foreach my $roster (@{ _guide_workspace_live_rosters($desk) }) {
			next unless ref $roster eq 'HASH';
			my $machine = _guide_workspace_clean($roster->{'name'} // '');
			foreach my $window (@{ _guide_workspace_windows($roster) }) {
				next unless ref $window eq 'HASH';
				next if _guide_workspace_private($window);
				push @windows, length $machine ? _guide_workspace_window_label($window) . ' on ' . $machine : _guide_workspace_window_label($window);
			}
		}
		if (@windows) {
			push @parts, scalar(@windows) . ' window' . (@windows == 1 ? '' : 's') . ' reported: ' . join(', ', @windows[0 .. (@windows > 12 ? 11 : $#windows)]);
			push @parts, (@windows - 12) . ' more' if @windows > 12;
		}
		else {
			push @parts, 'no windows are reported';
		}
		return { ok => 1, speech => 'Desk ' . $name . ': ' . join('; ', @parts) . '.' };
	}

	if ($mode eq 'active') {
		if (length $machine_word) {
			return { ok => 0, error => _guide_workspace_declines_remote_active() };
		}
		my $active = _guide_workspace_local_active($local);
		return { ok => 0, error => _guide_workspace_declines_local() } unless $active;
		my $name = _guide_workspace_clean($active->{'name'} // '');
		my $id = _guide_workspace_clean($active->{'id'} // '');
		my @parts;
		push @parts, 'Your active desk is ' . (length $name ? $name : $id);
		push @parts, 'id ' . $id if length $id && length $name;
		push @parts, scalar(@{ $local_windows }) . ' window' . (@{ $local_windows } == 1 ? '' : 's') . ' open here';
		return { ok => 1, speech => join('; ', @parts) . '.' };
	}

	if ($mode eq 'windows') {
		my $sig = '';
		my $machine_name = '';
		if (length $machine_word) {
			my @hits = _guide_workspace_machine_matches($machines, $machine_word);
			return { ok => 0, error => 'More than one machine matches ' . $machine_word . '.' } if @hits > 1;
			my $machine = $hits[0];
			return { ok => 0, error => 'No machine matches ' . $machine_word . '.' } unless $machine;
			$sig = $machine->{'signatorial'};
			$machine_name = $machine->{'name'};
		}
		my @windows;
		if (length $sig) {
			@windows = @{ _guide_workspace_all_windows($desks, $sig) };
		}
		elsif (length $desk_word) {
			my @hits = _guide_workspace_desk_matches($desks, $desk_word);
			return { ok => 0, error => 'More than one desk matches ' . $desk_word . '.' } if @hits > 1;
			my $desk = $hits[0];
			return { ok => 0, error => 'No desk matches ' . $desk_word . '.' } unless $desk;
			foreach my $roster (@{ _guide_workspace_live_rosters($desk) }) {
				next unless ref $roster eq 'HASH';
				my $machine = _guide_workspace_clean($roster->{'name'} // '');
				foreach my $window (@{ _guide_workspace_windows($roster) }) {
					next unless ref $window eq 'HASH';
					next if _guide_workspace_private($window);
					push @windows, { %{ $window }, desk_name => _guide_workspace_desk_name($desk), machine_name => $machine, source => 'roster' };
				}
			}
			if (@{ $local_windows } && _guide_workspace_local_desk_id($local) eq _guide_workspace_desk_id($desk)) {
				@windows = @{ $local_windows };
			}
		}
		elsif ($local) {
			@windows = @{ $local_windows };
		}
		else {
			@windows = @{ $house_windows };
		}
		return { ok => 1, speech => (length $machine_name ? $machine_name : 'The house') . ' reports no open windows.' } unless @windows;
		my @spoken = map { _guide_workspace_window_detail($_) } @windows[0 .. (@windows > $count ? $count - 1 : $#windows)];
		my $speech = (length $machine_name ? 'Windows on ' . $machine_name : length $desk_word ? 'Windows on desk ' . $desk_word : 'Open windows')
			. ': ' . scalar(@windows) . ' - ' . join('; ', @spoken);
		$speech .= '; and ' . (@windows - $count) . ' more' if @windows > $count;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'window') {
		return { ok => 0, error => 'Name the app or window title to look for.' } unless length $query;
		my @pool;
		my $sig = '';
		my $machine_name = '';
		if (length $machine_word) {
			my @hits = _guide_workspace_machine_matches($machines, $machine_word);
			return { ok => 0, error => 'No machine matches ' . $machine_word . '.' } unless @hits;
			return { ok => 0, error => 'More than one machine matches ' . $machine_word . '.' } if @hits > 1;
			$sig = $hits[0]->{'signatorial'};
			$machine_name = $hits[0]->{'name'};
			@pool = @{ _guide_workspace_all_windows($desks, $sig) };
		}
		else {
			@pool = (@{ $local_windows }, @{ $house_windows });
		}
		my @hits;
		my %seen;
		foreach my $window (@pool) {
			next unless _guide_workspace_window_hit($window, $query);
			my $key = ($window->{'source'} // '') . '|' . ($window->{'desk_id'} // '') . '|' . ($window->{'machine_sig'} // '') . '|' . ($window->{'app'} // '') . '|' . ($window->{'title'} // '');
			next if $seen{$key}++;
			push @hits, $window;
			last if @hits >= 20;
		}
		return { ok => 1, speech => 'No open window matches ' . $query . '.' . (length $machine_name ? ' ' . $machine_name . '\'s roster has no such window.' : '') } unless @hits;
		my $where = length $machine_name ? ' on ' . $machine_name : '';
		if (@hits == 1) {
			return { ok => 1, speech => 'I found ' . _guide_workspace_window_detail($hits[0]) . '.' };
		}
		my @spoken = map { _guide_workspace_window_detail($_) } @hits[0 .. (@hits > $count ? $count - 1 : $#hits)];
		my $speech = scalar(@hits) . ' open window' . (@hits == 1 ? '' : 's') . ' match ' . $query . $where . ': ' . join('; ', @spoken);
		$speech .= '; and ' . (@hits - $count) . ' more' if @hits > $count;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'machines') {
		return { ok => 1, speech => 'I do not know of any machines in the house yet.' } unless @{ $machines };
		my @spoken = map { _guide_workspace_machine_line($_) } @{ $machines };
		return { ok => 1, speech => scalar(@{ $machines }) . ' machine' . (@{ $machines } == 1 ? '' : 's') . ': ' . join('; ', @spoken) . '.' };
	}

	if ($mode eq 'machine') {
		return { ok => 0, error => 'Name the machine to read.' } unless length $machine_word;
		my @hits = _guide_workspace_machine_matches($machines, $machine_word);
		return { ok => 0, error => 'No machine matches ' . $machine_word . '.' } unless @hits;
		return { ok => 0, error => 'More than one machine matches ' . $machine_word . ': ' . join(', ', map { $_->{'name'} } @hits) . '.' } if @hits > 1;
		my $m = $hits[0];
		my @parts;
		push @parts, _guide_workspace_machine_line($m);
		push @parts, 'device ' . $m->{'device'} if length _guide_workspace_clean($m->{'device'} // '');
		push @parts, 'hosts desk' . (@{ $m->{'desks'} } == 1 ? ' ' : 's ') . join(', ', @{ $m->{'desks'} }) if @{ $m->{'desks'} };
		my @windows = @{ _guide_workspace_all_windows($desks, $m->{'signatorial'}) };
		push @parts, scalar(@windows) . ' window' . (@windows == 1 ? '' : 's') . ' reported';
		if (defined $m->{'seen'} && $m->{'seen'} > 0) {
			push @parts, 'last seen ' . _guide_workspace_since($m->{'seen'});
		}
		my $cpu_scope = _guide_workspace_clean($m->{'cpu_scope'} // '');
		push @parts, 'CPU counts only JawnOS processes' if $cpu_scope eq 'jawnos';
		my $load = _guide_workspace_num($m->{'load1'});
		push @parts, 'load average unknown' unless defined $load && $load > 0;
		return { ok => 1, speech => 'Machine ' . $m->{'name'} . ': ' . join('; ', @parts) . '.' };
	}

	if ($mode eq 'activity') {
		if (length _guide_workspace_clean($args->{'app'} // '') || length _guide_workspace_clean($args->{'window'} // '')) {
			return { ok => 0, error => _guide_workspace_declines_window_cpu() };
		}
		return { ok => 1, speech => 'I have no machine health readings in the house yet.' } unless @{ $machines };
		my @spoken = map { _guide_workspace_machine_line($_) } @{ $machines };
		my $speech = 'Machine activity: ' . join('; ', @spoken) . '.';
		my @hot = grep { _guide_workspace_is_hot($_) } @{ $machines };
		if (@hot) {
			$speech .= ' Hot: ' . join(', ', map {
				my $m = $_;
				my @why;
				my $cpu = _guide_workspace_num($m->{'cpu'});
				push @why, int($cpu) . '% CPU' if defined $cpu && $cpu >= 80;
				my $load = _guide_workspace_num($m->{'load1'});
				my $cores = _guide_workspace_num($m->{'cores'});
				push @why, 'load ' . $load . (defined $cores && $cores > 0 ? ' over ' . int($cores) . ' cores' : '') if defined $load && defined $cores && $cores > 0 && $load > $cores;
				$m->{'name'} . ' (' . join(', ', @why) . ')';
			} @hot) . '.';
		}
		my @scoped = grep { _guide_workspace_clean($_->{'cpu_scope'} // '') eq 'jawnos' && defined _guide_workspace_num($_->{'cpu'}) } @{ $machines };
		if (@scoped) {
			$speech .= ' CPU for ' . join(', ', map { $_->{'name'} } @scoped) . ' counts only JawnOS processes.';
		}
		my @unknown = grep {
			my $load = _guide_workspace_num($_->{'load1'});
			!defined $load || $load <= 0;
		} @{ $machines };
		if (@unknown) {
			$speech .= ' Load average is unknown for ' . join(', ', map { $_->{'name'} } @unknown) . '; a missing or zero load is not idle.';
		}
		return { ok => 1, speech => $speech };
	}

	if ($mode eq 'remote') {
		my @remote = grep { !$_->{'local'} } @{ $machines };
		return { ok => 1, speech => 'I know of no other machines in the house right now.' } unless @remote;
		my $m;
		if (length $machine_word) {
			my @hits = _guide_workspace_machine_matches(\@remote, $machine_word);
			return { ok => 0, error => 'No remote machine matches ' . $machine_word . '.' } unless @hits;
			return { ok => 0, error => 'More than one remote machine matches ' . $machine_word . '.' } if @hits > 1;
			$m = $hits[0];
		}
		my @targets = $m ? ($m) : @remote;
		my @spoken;
		my $shared_any = 0;
		foreach my $target (@targets) {
			my @windows = @{ _guide_workspace_all_windows($desks, $target->{'signatorial'}) };
			my @shared = grep { length _guide_workspace_clean($_->{'share_url'} // '') } @windows;
			my $line = $target->{'name'} . ' is ' . _guide_workspace_online_word($target);
			$line .= ', hosts ' . join(', ', @{ $target->{'desks'} }) if @{ $target->{'desks'} };
			$line .= ', and reports ' . scalar(@windows) . ' window' . (@windows == 1 ? '' : 's');
			push @spoken, $line;
			if (@shared) {
				$shared_any = 1;
				my @urls = map { _guide_workspace_clean($_->{'share_url'}) } @shared;
				push @spoken, $target->{'name'} . ' shares a live picture at ' . join(', ', @urls);
			}
		}
		my $who = $m ? $m->{'name'} . '\'s' : 'their';
		my $speech = join('; ', @spoken) . '. I cannot see ' . $who . ' active desk or exact window rectangles';
		$speech .= $shared_any
			? '; a remote live picture is available only through a share link.'
			: ', or a live picture unless a roster carries a share link.';
		$speech =~ s/\.\././g;
		return { ok => 1, speech => $speech };
	}

	if ($mode eq 'roster') {
		my @rows;
		if (length $machine_word) {
			my @hits = _guide_workspace_machine_matches($machines, $machine_word);
			return { ok => 0, error => 'No machine matches ' . $machine_word . '.' } unless @hits;
			return { ok => 0, error => 'More than one machine matches ' . $machine_word . '.' } if @hits > 1;
			my $sig = $hits[0]->{'signatorial'};
			foreach my $desk (@{ $desks }) {
				next unless ref $desk eq 'HASH';
				foreach my $roster (@{ _guide_workspace_rosters($desk) }) {
					next unless ref $roster eq 'HASH';
					next unless _guide_workspace_clean($roster->{'signatorial'} // '') eq $sig;
					push @rows, { desk => _guide_workspace_desk_name($desk), roster => $roster };
				}
			}
		}
		elsif (length $desk_word) {
			my @hits = _guide_workspace_desk_matches($desks, $desk_word);
			return { ok => 0, error => 'No desk matches ' . $desk_word . '.' } unless @hits;
			return { ok => 0, error => 'More than one desk matches ' . $desk_word . '.' } if @hits > 1;
			foreach my $roster (@{ _guide_workspace_rosters($hits[0]) }) {
				next unless ref $roster eq 'HASH';
				push @rows, { desk => _guide_workspace_desk_name($hits[0]), roster => $roster };
			}
		}
		else {
			return { ok => 0, error => 'Name the machine or desk to read its roster.' };
		}
		return { ok => 1, speech => 'No roster is saved for that machine or desk.' } unless @rows;
		my @spoken = map {
			my $r = $_->{'roster'};
			my $name = _guide_workspace_clean($r->{'name'} // $r->{'signatorial'} // 'a machine');
			my $windows = scalar @{ _guide_workspace_windows($r) };
			my $updated = _guide_workspace_num($r->{'updated'});
			my $age = defined $updated && $updated > 0 ? _guide_workspace_since($updated) : 'no report time';
			my $stale = defined $updated && $updated > 0 && (&subs::rightNow() - $updated) > 15 * 60 * 1000;
			$_->{'desk'} . ' on ' . $name . ': ' . $windows . ' window' . ($windows == 1 ? '' : 's')
				. ', ' . ($stale ? 'stale, last reported ' : 'reported ') . $age;
		} @rows;
		return { ok => 1, speech => 'Rosters: ' . join('; ', @spoken) . '.' };
	}

	if ($mode eq 'stale') {
		my @stale = _guide_workspace_stale_rosters($desks);
		return { ok => 1, speech => 'No roster is stale; every saved roster was reported in the last 15 minutes.' } unless @stale;
		my @spoken = map { $_->{'desk'} . ' on ' . $_->{'machine'} . ' (' . _guide_workspace_age($_->{'age'}) . ')' } @stale;
		return { ok => 1, speech => scalar(@stale) . ' stale roster' . (@stale == 1 ? '' : 's') . ': ' . join(', ', @spoken) . '.' };
	}

	if ($mode eq 'rooms' || $mode eq 'room') {
		my $rooms = _guide_workspace_rooms();
		return { ok => 1, speech => 'No saved rooms are kept yet.' } unless @{ $rooms };
		if ($mode eq 'room') {
			return { ok => 0, error => 'Name the saved room to read.' } unless length $query;
			my @hits = _guide_workspace_room_matches($rooms, $query);
			return { ok => 0, error => 'No saved room matches ' . $query . '.' } unless @hits;
			return { ok => 0, error => 'More than one saved room matches ' . $query . '.' } if @hits > 1;
			my $room = $hits[0];
			my $when = _guide_workspace_when($room->{'timestamp'});
			return { ok => 1, speech => 'Saved room ' . $room->{'name'} . ': ' . $room->{'windows'} . ' window' . ($room->{'windows'} == 1 ? '' : 's') . (length $when ? ', saved ' . $when : '') . '.' };
		}
		my @spoken = map {
			$_->{'name'} . ' (' . $_->{'windows'} . ' window' . ($_->{'windows'} == 1 ? '' : 's')
				. (length _guide_workspace_when($_->{'timestamp'}) ? ', saved ' . _guide_workspace_short_when($_->{'timestamp'}) : '') . ')'
		} @{ $rooms };
		return { ok => 1, speech => scalar(@{ $rooms }) . ' saved room' . (@{ $rooms } == 1 ? '' : 's') . ': ' . join(', ', @spoken) . '.' };
	}

	if ($mode eq 'counts') {
		my $rooms = _guide_workspace_rooms();
		my $house_count = scalar @{ $house_windows };
		my $speech = 'Workspaces: ' . scalar(@{ $desks }) . ' desk' . (@{ $desks } == 1 ? '' : 's')
			. ', ' . $house_count . ' window' . ($house_count == 1 ? '' : 's') . ' reported across the house rosters'
			. ', ' . scalar(@{ $local_windows }) . ' open on this screen'
			. ', ' . scalar(@{ $machines }) . ' machine' . (@{ $machines } == 1 ? '' : 's')
			. ', and ' . scalar(@{ $rooms }) . ' saved room' . (@{ $rooms } == 1 ? '' : 's');
		return { ok => 1, speech => ucfirst($speech) . '.' };
	}

	# history, recent, closed: the window flow the house recorded.
	my ($from, $to, $label) = _guide_workspace_bounds($args);
	my $read = _guide_workspace_spans($args);
	my @spans = @{ ref $read->{'spans'} eq 'ARRAY' ? $read->{'spans'} : [] };
	my $sig = '';
	my $machine_name = '';
	if (length $machine_word) {
		my @hits = _guide_workspace_machine_matches($machines, $machine_word);
		return { ok => 0, error => 'No machine matches ' . $machine_word . '.' } unless @hits;
		return { ok => 0, error => 'More than one machine matches ' . $machine_word . '.' } if @hits > 1;
		$sig = lc _guide_workspace_clean($hits[0]->{'signatorial'} // '');
		$machine_name = $hits[0]->{'name'};
	}
	if (length $sig) {
		@spans = grep { lc _guide_workspace_clean($_->{'device_id'} // '') eq $sig
			|| lc _guide_workspace_clean($_->{'hostname'} // '') eq $sig } @spans;
	}
	if ($mode eq 'closed') {
		@spans = grep { defined $_->{'closed'} } @spans;
		@spans = sort { ($b->{'closed'} // 0) <=> ($a->{'closed'} // 0) } @spans;
	}
	elsif ($mode eq 'recent') {
		@spans = sort { (_guide_workspace_span_time($b) // 0) <=> (_guide_workspace_span_time($a) // 0) } @spans;
	}
	else {
		@spans = sort { (_guide_workspace_span_time($a) // 0) <=> (_guide_workspace_span_time($b) // 0) } @spans;
	}
	my $where = length $machine_name ? ' on ' . $machine_name : '';
	if (!@spans) {
		return { ok => 1, speech => 'No window ' . ($mode eq 'closed' ? 'closings' : $mode eq 'recent' ? 'activity' : 'history') . $where . ' is recorded ' . $label . '.' };
	}
	my @shown = @spans[0 .. (@spans > $count ? $count - 1 : $#spans)];
	my @spoken = map { _guide_workspace_span_line($_) } @shown;
	my $speech;
	if ($mode eq 'closed') {
		$speech = scalar(@spans) . ' window' . (@spans == 1 ? '' : 's') . ' closed' . $where . ' ' . $label . ': ' . join('; ', @spoken);
	}
	elsif ($mode eq 'recent') {
		$speech = 'Recent window activity' . $where . ' ' . $label . ': ' . join('; ', @spoken);
	}
	else {
		my %apps;
		my %machines;
		foreach my $span (@spans) {
			my $app = _guide_workspace_clean($span->{'app'} // '');
			$apps{$app}++ if length $app;
			my $machine = _guide_workspace_clean($span->{'hostname'} // '');
			$machines{$machine}++ if length $machine;
		}
		$speech = 'Window history' . $where . ' ' . $label . ': ' . scalar(@spans) . ' span' . (@spans == 1 ? '' : 's')
			. (keys %machines ? ' across ' . scalar(keys %machines) . ' machine' . (keys %machines == 1 ? '' : 's') : '')
			. (keys %apps ? ' - ' . join(', ', map { ucfirst($_) . ' ' . $apps{$_} } sort keys %apps) : '')
			. '. ' . join('; ', @spoken);
	}
	$speech .= '; and ' . (@spans - $count) . ' more' if @spans > $count;
	return { ok => 1, speech => $speech . '.' };
}

sub _guide_workspace_desk_matches {
	my ($desks, $word) = @_;
	my $w = lc _guide_workspace_clean($word);
	return () unless length $w;
	my @exact = grep {
		ref $_ eq 'HASH'
			&& (lc(_guide_workspace_clean($_->{'id'} // '')) eq $w
				|| lc(_guide_workspace_clean($_->{'name'} // '')) eq $w
				|| lc(_guide_workspace_clean($_->{'host'} // '')) eq $w
				|| lc(_guide_workspace_clean($_->{'host_name'} // '')) eq $w)
	} @{ ref $desks eq 'ARRAY' ? $desks : [] };
	return @exact if @exact;
	return grep {
		ref $_ eq 'HASH'
			&& (index(lc(_guide_workspace_clean($_->{'id'} // '')), $w) >= 0
				|| index(lc(_guide_workspace_clean($_->{'name'} // '')), $w) >= 0
				|| index(lc(_guide_workspace_clean($_->{'host_name'} // '')), $w) >= 0)
	} @{ ref $desks eq 'ARRAY' ? $desks : [] };
}

1;
