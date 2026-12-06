package Manager;

# manager_proxy: the routes behind the Embedded app's Proxies pill. A proxy is
# a plate-shaped place plus a narrow button snapshot; the storage and matching
# live in Domain::Proxy, and these actions only read the form and answer JSON.

use strict;
use warnings;
use utf8;
use Mojo::JSON qw(decode_json encode_json);
use Mojo::Util qw(url_escape);

# The device's current operator door. The row is written by whichever machine
# ran Now Me, with that machine's device class, so read the newest row by
# chip rather than filtering to this machine's class.
sub proxy_door_read {
	my ($edt, $chip_id) = @_;
	return {} unless defined $edt && length $edt && defined $chip_id && length $chip_id;
	my $raw = &subs::embedded_operator_door($edt, $chip_id);
	my $door = eval { decode_json($raw || '') } || {};
	return ref $door eq 'HASH' ? $door : {};
}

# The place a new proxy is anchored to: the machine's fresh fix, else the
# house's own plate. A person setting up at home without a GPS fix still gets
# a sensible circle instead of an error.
sub proxy_here_point {
	my $here = &travel_here_position();
	if (ref $here eq 'HASH' && defined $here->{'latitude'} && $here->{'latitude'} ne '') {
		$here->{'source'} = 'fix';
		return $here;
	}
	my $plate = eval { decode_json(&subs::setting_grabber({ app => 'me', setting => 'home_plate' }) || '') } || {};
	if (ref $plate eq 'HASH' && defined $plate->{'latitude'} && $plate->{'latitude'} ne '') {
		return { latitude => $plate->{'latitude'}, longitude => $plate->{'longitude'}, label => 'Home', source => 'home' };
	}
	return undef;
}

sub proxy_scope {
	my ($value) = @_;
	$value = 200 unless defined $value && $value =~ /^\d+$/;
	$value = 10 if $value < 10;
	$value = 5000 if $value > 5000;
	return $value;
}

sub proxy_public {
	my ($proxy) = @_;
	return undef unless ref $proxy eq 'HASH';
	my %out = %{$proxy};
	$out{'slot_count'} = ref $proxy->{'slots'} eq 'HASH' ? scalar keys %{$proxy->{'slots'}} : 0;
	$out{'area_count'} = ref $proxy->{'areas'} eq 'ARRAY' ? scalar @{$proxy->{'areas'}} : 0;
	delete $out{'slots'};
	return \%out;
}

# GET /manager/embedded/proxies
sub action_99810 {
	my $c = shift;
	my $edt = $c->param('edt') || 'watch';
	my $chip_id = $c->param('chip_id');
	my $scope = proxy_scope($c->param('scope'));
	my $proxies = &subs::proxy_read($chip_id);
	my $here = proxy_here_point();
	my $list = &subs::proxy_list(
		$proxies,
		(ref $here eq 'HASH' ? $here->{'latitude'} : undef),
		(ref $here eq 'HASH' ? $here->{'longitude'} : undef),
		$scope
	);
	my $door = proxy_door_read($edt, $chip_id);
	$c->render(json => {
		ok => 1,
		edt => $edt,
		chip_id => $chip_id,
		scope => $scope,
		here => $here,
		follow => ($door->{'__specs'}->{'proxy_follow'} || 'off'),
		current => ($door->{'__specs'}->{'proxy_current'} || ''),
		near => [ map { proxy_public($_) } @{ $list->{'near'} } ],
		far => [ map { proxy_public($_) } @{ $list->{'far'} } ],
		fallback => ($list->{'fallback'} ? proxy_public($list->{'fallback'}) : undef),
		count => scalar @{$proxies}
	});
}

# POST /manager/embedded/proxy/save
sub action_99811 {
	my $c = shift;
	my $edt = $c->param('edt') || 'watch';
	my $chip_id = $c->param('chip_id');
	return $c->render(json => { error => 'Choose a device first' }) unless defined $chip_id && length $chip_id;
	my $uuid = $c->param('uuid');
	my $name = $c->param('name');
	my $scope = proxy_scope($c->param('scope'));
	my $fallback = $c->param('fallback') ? 1 : 0;
	my $door = proxy_door_read($edt, $chip_id);
	my $snapshot = &subs::proxy_snapshot($door, $edt);
	my $proxies = &subs::proxy_read($chip_id);
	my $proxy;
	if (defined $uuid && length $uuid) {
		$proxy = &subs::proxy_find($proxies, $uuid);
		return $c->render(json => { error => 'That proxy is no longer here' }) unless $proxy;
	}
	elsif (defined $name && length $name) {
		# Saving the same name again updates that place instead of piling up
		# duplicates: the name is how a person names a place, not a new id.
		($proxy) = grep { lc($_->{'name'} || '') eq lc($name) } @{$proxies};
	}
	if (!$proxy) {
		$proxy = {
			uuid => &subs::random_string_creator(22),
			timestamp => &subs::rightNow(),
			edt => $edt,
			chip_id => $chip_id,
			areas => []
		};
		push @{$proxies}, $proxy;
	}
	$proxy->{'edt'} = $edt;
	$proxy->{'slots'} = $snapshot->{'slots'};
	$proxy->{'room_count'} = $snapshot->{'room_count'} if defined $snapshot->{'room_count'};
	$proxy->{'name'} = $name if defined $name && length $name;
	$proxy->{'fallback'} = $fallback;
	if ($fallback) {
		$proxy->{'areas'} = [];
		foreach my $other ( @{$proxies} ) {
			next if $other == $proxy;
			$other->{'fallback'} = 0 if $other->{'fallback'};
		}
	}
	elsif (!defined $uuid || !length $uuid || !scalar @{ $proxy->{'areas'} || [] }) {
		my $here = proxy_here_point();
		return $c->render(json => { error => 'I do not know where you are yet; set the place from the map or wait for a fix' })
			unless $here;
		$proxy->{'areas'} = [ {
			shape => 'circle',
			lat => 0 + $here->{'latitude'},
			lon => 0 + $here->{'longitude'},
			radius_m => $scope
		} ];
	}
	$proxy->{'name'} = 'Proxy ' . scalar @{$proxies} unless defined $proxy->{'name'} && length $proxy->{'name'};
	&subs::proxy_normalize($proxy);
	&subs::proxy_write($chip_id, $proxies);
	$door->{'__specs'} = {} unless ref $door->{'__specs'} eq 'HASH';
	$door->{'__specs'}->{'proxy_current'} = $proxy->{'uuid'};
	$door->{'__specs'}->{'proxy_manual_until'} = &subs::rightNow() + (10 * 60 * 1000);
	&subs::setting_setter({
		app => $edt, setting => 'operator_door', subsetting => $chip_id,
		value => encode_json($door)
	});
	$c->render(json => { ok => 1, proxy => proxy_public($proxy) });
}

# POST /manager/embedded/proxy/load
sub action_99812 {
	my $c = shift;
	my $edt = $c->param('edt') || 'watch';
	my $chip_id = $c->param('chip_id');
	my $uuid = $c->param('uuid');
	my $proxies = &subs::proxy_read($chip_id);
	my $proxy = &subs::proxy_find($proxies, $uuid);
	return $c->render(json => { error => 'That proxy is no longer here' }) unless $proxy;
	my $door = proxy_door_read($edt, $chip_id);
	&subs::proxy_apply($door, $proxy, $edt);
	$door->{'__specs'} = {} unless ref $door->{'__specs'} eq 'HASH';
	$door->{'__specs'}->{'proxy_current'} = $proxy->{'uuid'};
	$door->{'__specs'}->{'proxy_manual_until'} = &subs::rightNow() + (10 * 60 * 1000);
	&subs::setting_setter({
		app => $edt, setting => 'operator_door', subsetting => $chip_id,
		value => encode_json($door)
	});
	my $pushed = eval {
		&now_me({
			edt => $edt, chip_id => $chip_id,
			timestamp => &subs::rightNow(), keep_pairing => 1
		});
	};
	$pushed = '' unless defined $pushed;
	$c->render(json => {
		ok => 1,
		uuid => $proxy->{'uuid'},
		name => $proxy->{'name'},
		pushed => (ref $pushed ? 'http' : "$pushed")
	});
}

# POST /manager/embedded/proxy/here
sub action_99813 {
	my $c = shift;
	my $chip_id = $c->param('chip_id');
	my $uuid = $c->param('uuid');
	my $proxies = &subs::proxy_read($chip_id);
	my $proxy = &subs::proxy_find($proxies, $uuid);
	return $c->render(json => { error => 'That proxy is no longer here' }) unless $proxy;
	my $here = proxy_here_point();
	return $c->render(json => { error => 'I do not know where you are yet' })
		unless $here && defined $here->{'latitude'} && $here->{'latitude'} ne '';
	&subs::proxy_move_to($proxy, 0 + $here->{'latitude'}, 0 + $here->{'longitude'});
	$proxy->{'timestamp'} = &subs::rightNow();
	&subs::proxy_normalize($proxy);
	&subs::proxy_write($chip_id, $proxies);
	$c->render(json => { ok => 1, proxy => proxy_public($proxy), here => $here });
}

# POST /manager/embedded/proxy/delete
sub action_99814 {
	my $c = shift;
	my $edt = $c->param('edt') || 'watch';
	my $chip_id = $c->param('chip_id');
	my $uuid = $c->param('uuid');
	my $proxies = &subs::proxy_read($chip_id);
	my $proxy = &subs::proxy_find($proxies, $uuid);
	return $c->render(json => { error => 'That proxy is no longer here' }) unless $proxy;
	@{$proxies} = grep { ($_->{'uuid'} || '') ne $uuid } @{$proxies};
	&subs::proxy_write($chip_id, $proxies);
	my $door = proxy_door_read($edt, $chip_id);
	if (($door->{'__specs'}->{'proxy_current'} || '') eq $uuid) {
		delete $door->{'__specs'}->{'proxy_current'};
		delete $door->{'__specs'}->{'proxy_manual_until'};
		&subs::setting_setter({
			app => $edt, setting => 'operator_door', subsetting => $chip_id,
			value => encode_json($door)
		});
	}
	$c->render(json => { ok => 1, uuid => $uuid });
}

# GET /manager/embedded/proxy/editor
sub action_99815 {
	my $c = shift;
	my $chip_id = $c->param('chip_id');
	my $uuid = $c->param('uuid');
	my $proxy = &subs::proxy_find(&subs::proxy_read($chip_id), $uuid);
	return $c->render(json => { error => 'That proxy is no longer here' }) unless $proxy;
	my $html = $c->render_to_string(
		template => 'embedded/proxy_editor',
		proxy => $proxy,
		chip_id => $chip_id,
		save_url => '/manager/embedded/proxy/area?chip_id=' . url_escape($chip_id),
	);
	$c->render(json => { ok => 1, uuid => $uuid, html => $html });
}

# POST /manager/embedded/proxy/area
sub action_99816 {
	my $c = shift;
	my $chip_id = $c->param('chip_id');
	my $uuid = $c->param('device');   # the editor mounts with the proxy id as its device
	my $proxies = &subs::proxy_read($chip_id);
	my $proxy = &subs::proxy_find($proxies, $uuid);
	return $c->render(json => { error => 'That proxy is no longer here' }) unless $proxy;
	my $plate = eval { decode_json($c->param('plate') || '') } || {};
	my $areas = ref $plate eq 'HASH' && ref $plate->{'areas'} eq 'ARRAY' ? $plate->{'areas'} : [];
	$proxy->{'areas'} = $areas;
	$proxy->{'fallback'} = 0 if scalar @{$areas};
	$proxy->{'timestamp'} = &subs::rightNow();
	&subs::proxy_normalize($proxy);
	&subs::proxy_write($chip_id, $proxies);
	$c->render(json => {
		ok => 1,
		base => { areas => $proxy->{'areas'}, kind => 'area' },
		proxy => proxy_public($proxy)
	});
}

# POST /manager/embedded/proxy/follow
sub action_99817 {
	my $c = shift;
	my $edt = $c->param('edt') || 'watch';
	my $chip_id = $c->param('chip_id');
	my $value = ($c->param('value') || '') eq 'on' ? 'on' : 'off';
	my $door = proxy_door_read($edt, $chip_id);
	$door->{'__specs'} = {} unless ref $door->{'__specs'} eq 'HASH';
	$door->{'__specs'}->{'proxy_follow'} = $value;
	&subs::setting_setter({
		app => $edt, setting => 'operator_door', subsetting => $chip_id,
		value => encode_json($door)
	});
	$c->render(json => { ok => 1, follow => $value });
}

1;
