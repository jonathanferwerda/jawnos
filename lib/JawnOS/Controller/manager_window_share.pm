package Manager;

# manager_window_share: the per-window live view. A host page captures one
# window and posts JPEG frames here; this controller relays them to the remote
# watcher sockets for that share. A watcher page connects with remote=yes and
# app=<share>, so the websocket worker holds it in $gb::remote_ws->{$share} and
# a frame relayed with app=<share> reaches exactly that share's watchers.
#
# The reverse direction is addressed to the host page's own Manager socket: the
# host announces itself on /manager/window_share/watch, the server records
# share -> host tab, and an input batch is pushed to that one tab. A share is a
# random capability; without the recorded host tab an input batch cannot name
# any other page.
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'uninitialized';
no warnings 'once';

use Mojo::JSON qw(decode_json encode_json);
use MIME::Base64 qw(decode_base64 encode_base64);

our $device;

# A frame is one complete JPEG. The wire protocol's ceiling is 2 MiB; the base64
# form is about a third larger, so the encoded check is generous while the
# decoded check is exact.
our $WINDOW_SHARE_FRAME_MAX = 2 * 1024 * 1024;
our $WINDOW_SHARE_FRAME_B64_MAX = 2_900_000;
# ~20 fps is the ceiling; the host is asked for ~8 fps. One worker serves the
# house, so a per-process pace is enough to stop a runaway page.
our $WINDOW_SHARE_FRAME_MIN_MS = 50;
our $WINDOW_SHARE_EVENTS_MAX = 300;
our $WINDOW_SHARE_EVENTS_BYTES_MAX = 64 * 1024;
our %window_share_frame_at;

sub _window_share_share_ok($share) {
	return 0 unless defined $share && length $share;
	return 0 unless length($share) <= 64;
	return $share =~ /\A[A-Za-z0-9_-]{8,64}\z/ ? 1 : 0;
}

sub _window_share_tab_ok($tab) {
	return 0 unless defined $tab && length $tab;
	return $tab =~ /\A[A-Za-z0-9_-]{1,64}\z/ ? 1 : 0;
}

sub _window_share_citizen($c) {
	return (($c->session('authentication') || '') eq 'approved'
		&& ($c->session('privilege') || '') eq 'citizen') ? 1 : 0;
}

# A share's host record lives in the cache, which cache_context_shared treats
# as house-wide: the announcement and the input POST can run in different
# requests, and the guest may be a different device from the host.
sub _window_share_meta($share) {
	my $meta = &subs::cache_get({
		app => '__president',
		context => 'window_share',
		subcontext => $share,
	});
	return ref $meta eq 'HASH' ? $meta : undef;
}

sub _window_share_viewer_relay($share, $msg) {
	# remote_only skips $gb::ws entirely, then the websocket worker walks
	# $gb::remote_ws->{$share}: exactly the watcher pages for this share.
	$msg->{'remote_only'} = 'yes';
	$msg->{'share'} = $share;
	return &Websocket::send($share, $msg);
}

sub _window_share_host_relay($host, $msg) {
	# The host is an ordinary Manager page: app 'server' is always one of its
	# sockets, and destination names its own tab. No remote_only here - that
	# would skip $gb::ws, which is where the host's socket lives.
	$msg->{'destination'} = $host;
	return &Websocket::send('server', $msg);
}

# GET /manager/window_share
# The guest viewer is a real Manager desk page. Its preloaded window is the
# shared picture, and its one socket is marked remote and keyed by the share, so
# frames do not need a second transport. A citizen-only doorway, like Remote
# screen: a ticket minted with next=/manager/window_share?... lands here.
sub action_48601 {
	my $c = shift;
	unless (&_window_share_citizen($c)) {
		return $c->render(template => 'guest_layouts/denial', layout => undef,
			message => '... access denied.', status => 403);
	}
	my $share = $c->param('share') // '';
	unless (&_window_share_share_ok($share)) {
		return $c->render(template => 'guest_layouts/denial', layout => undef,
			message => '... this shared window is not valid.', status => 400);
	}
	my $meta = &_window_share_meta($share) || {};
	my $share_title = $meta->{'title'} || &subs::ui('Shared window');

	my $content = $c->render_to_string(
		template => 'apps/window_share',
		share => $share,
		share_title => $share_title,
		host_name => ($meta->{'name'} || ''),
	);
	my $website = &window_maker({
		user_agent => $c->param('user_agent'),
		app => 'window_share',
		title => &subs::ui('Shared window'),
		window_id => $share,
		contents => $content,
	}, $c->param('timestamp') || &subs::rightNow());

	# The desk is the same one /manager builds; only the preloaded window and
	# the one remote socket differ.
	my $hostname = &subs::machine_hostname();
	my $pseudonyms = &pseudonym_maker('manager', '');
	my $phtml = $c->render_to_string(
		template => 'pseudonyms',
		config => &subs::config_reader(),
		pseudonyms => $pseudonyms,
		device => $device,
	);
	$c->res->headers->cache_control('no-store, max-age=0');
	$c->render(
		pseudonyms => $pseudonyms,
		bar => $phtml,
		layout => 'manager',
		title => &subs::config_reader()->{'name'} || &subs::setting_grabber({ app => 'me', setting => 'computer_name' }) || $hostname,
		template => 'manager',
		manager_file => &manager_file_maker($c->session('name')),
		config => &subs::config_reader(),
		website => $website,
		preload_app => 'window_share',
		ws_remote => 1,
		ws_remote_app => $share,
		my_name => &subs::setting_grabber({ app => 'me', setting => 'my_name' }),
		device => $device,
		signatorial => &subs::signatorial_designer(),
		ws_url => &ws_url_for($c, '/manager/ws'),
		mail_ws_url => &ws_url_for($c, '/mail/ws'),
		paperboy_url => &ws_url_for($c, '/observer/ws'),
		advertise_watching => &subs::setting_grabber({ app => 'me', setting => 'advertise_watching' }),
		padlock => &subs::db_select('security', ['level'], { level => 'padlock' })->hashes,
		header => '',
		menu => 'running',
		dos_games => &subs::game_menu_entries(),
	);
}

# POST /manager/window_share/frame
# { share, host, seq, w, h, jpeg } from the host page. The host must be the tab
# recorded by that share's watch announcement, the frame must be one JPEG under
# 2 MiB, and the pace is bounded per share.
sub action_48602 {
	my $c = shift;
	unless (&_window_share_citizen($c)) {
		return $c->render(json => { ok => 0, error => 'denied' });
	}
	my $share = $c->param('share') // '';
	my $host = $c->param('host') // '';
	unless (&_window_share_share_ok($share) && &_window_share_tab_ok($host)) {
		return $c->render(json => { ok => 0, error => 'bad request' });
	}
	my $meta = &_window_share_meta($share);
	unless ($meta && ($meta->{'host'} || '') eq $host) {
		return $c->render(json => { ok => 0, error => 'the share is not being announced by this tab' });
	}
	my $seq = $c->param('seq') // '';
	unless ($seq =~ /\A\d{1,12}\z/) {
		return $c->render(json => { ok => 0, error => 'bad sequence' });
	}
	my $jpeg = $c->param('jpeg') // '';
	unless (length($jpeg) && length($jpeg) <= $WINDOW_SHARE_FRAME_B64_MAX) {
		return $c->render(json => { ok => 0, error => 'the frame is too large' });
	}
	my $bytes = decode_base64($jpeg);
	unless (defined $bytes && length($bytes) >= 4
		&& length($bytes) <= $WINDOW_SHARE_FRAME_MAX
		&& substr($bytes, 0, 3) eq "\xFF\xD8\xFF") {
		return $c->render(json => { ok => 0, error => 'the frame is not a JPEG under 2 MiB' });
	}
	my $now = &subs::rightNow();
	my $last = $window_share_frame_at{$share} || 0;
	if ($last && $now - $last < $WINDOW_SHARE_FRAME_MIN_MS) {
		return $c->render(json => { ok => 0, error => 'too fast', retry => $WINDOW_SHARE_FRAME_MIN_MS });
	}
	$window_share_frame_at{$share} = $now;
	# keep the pace table from growing without bound on a long day
	delete $window_share_frame_at{$_} for grep { $now - ($window_share_frame_at{$_} || 0) > 600_000 } keys %window_share_frame_at;

	my $w = $c->param('w') // '';
	my $h = $c->param('h') // '';
	$w = $w =~ /\A\d{1,5}\z/ ? $w + 0 : 0;
	$h = $h =~ /\A\d{1,5}\z/ ? $h + 0 : 0;

	&_window_share_viewer_relay($share, {
		type => 'window_share_frame',
		seq => $seq + 0,
		w => $w,
		h => $h,
		jpeg => $jpeg,
		timestamp => $now,
	});
	$c->render(json => { ok => 1, seq => $seq + 0 });
}

# POST /manager/window_share/input
# { share, events } from a watcher. The server finds the recorded host and
# pushes the batch to that one tab; the batch is capped at 300 events.
sub action_48603 {
	my $c = shift;
	unless (&_window_share_citizen($c)) {
		return $c->render(json => { ok => 0, error => 'denied' });
	}
	my $share = $c->param('share') // '';
	unless (&_window_share_share_ok($share)) {
		return $c->render(json => { ok => 0, error => 'bad request' });
	}
	my $raw = $c->param('events') // '';
	unless (length($raw) && length($raw) <= $WINDOW_SHARE_EVENTS_BYTES_MAX) {
		return $c->render(json => { ok => 0, error => 'the input batch is too large' });
	}
	my $events = eval { decode_json($raw) };
	unless (ref $events eq 'ARRAY') {
		return $c->render(json => { ok => 0, error => 'bad input batch' });
	}
	unless (scalar @{$events} <= $WINDOW_SHARE_EVENTS_MAX) {
		return $c->render(json => { ok => 0, error => 'too many events' });
	}
	my @clean;
	foreach my $event (@{$events}) {
		next unless ref $event eq 'HASH';
		push @clean, $event;
	}
	my $meta = &_window_share_meta($share);
	unless ($meta && &_window_share_tab_ok($meta->{'host'})) {
		return $c->render(json => { ok => 0, error => 'the share is not being announced' });
	}
	&_window_share_host_relay($meta->{'host'}, {
		type => 'window_share_input',
		share => $share,
		events => \@clean,
		timestamp => &subs::rightNow(),
	});
	$c->render(json => { ok => 1, count => scalar @clean });
}

# POST /manager/window_share/watch
# Host: { share, host, window, title, rect, state: 'begin'|'end' } records the
# share and tells its watchers. Watcher: { share, viewer, state: 'join'|'leave' }
# tells the host page. Either side only ever reaches the tab the announcement
# named.
sub action_48604 {
	my $c = shift;
	unless (&_window_share_citizen($c)) {
		return $c->render(json => { ok => 0, error => 'denied' });
	}
	my $share = $c->param('share') // '';
	my $state = $c->param('state') // '';
	unless (&_window_share_share_ok($share)
		&& $state =~ /\A(?:begin|end|join|leave)\z/) {
		return $c->render(json => { ok => 0, error => 'bad request' });
	}
	my $now = &subs::rightNow();

	if ($state eq 'join' || $state eq 'leave') {
		my $viewer = $c->param('viewer') // '';
		$viewer = '' unless &_window_share_tab_ok($viewer);
		my $meta = &_window_share_meta($share);
		unless ($meta && &_window_share_tab_ok($meta->{'host'})) {
			return $c->render(json => { ok => 0, error => 'the share is not being announced' });
		}
		&_window_share_host_relay($meta->{'host'}, {
			type => 'window_share_watch',
			share => $share,
			state => $state,
			viewer => $viewer,
			timestamp => $now,
		});
		return $c->render(json => { ok => 1 });
	}

	my $host = $c->param('host') // '';
	unless (&_window_share_tab_ok($host)) {
		return $c->render(json => { ok => 0, error => 'bad host' });
	}
	my $existing = &_window_share_meta($share);
	if ($existing && ($existing->{'host'} || '') ne $host) {
		# Only the tab that announced a share may update or end it.
		return $c->render(json => { ok => 0, error => 'this share belongs to another tab' });
	}

	if ($state eq 'end') {
		&subs::cache_delete({
			app => '__president',
			context => 'window_share',
			subcontext => $share,
		});
		&_window_share_viewer_relay($share, {
			type => 'window_share_watch',
			state => 'end',
			timestamp => $now,
		});
		return $c->render(json => { ok => 1 });
	}

	my $window = $c->param('window') // '';
	$window = substr($window, 0, 200);
	my $title = $c->param('title') // '';
	$title = substr($title, 0, 300);
	my $rect = eval { decode_json($c->param('rect') // '{}') };
	$rect = {} unless ref $rect eq 'HASH';
	my %safe_rect;
	foreach my $key (qw(x y w h)) {
		my $v = $rect->{$key};
		$safe_rect{$key} = (defined $v && $v =~ /\A-?\d{1,6}(?:\.\d{1,2})?\z/) ? $v + 0 : 0;
	}
	my $name = &subs::machine_hostname();

	&subs::cache_set({
		app => '__president',
		context => 'window_share',
		subcontext => $share,
		warranty => '-2h',
	}, {
		host => $host,
		window => $window,
		title => $title,
		rect => \%safe_rect,
		name => $name,
		at => $now,
	});

	&_window_share_viewer_relay($share, {
		type => 'window_share_watch',
		state => 'begin',
		window => $window,
		title => $title,
		rect => \%safe_rect,
		name => $name,
		timestamp => $now,
	});
	$c->render(json => { ok => 1 });
}

1;
