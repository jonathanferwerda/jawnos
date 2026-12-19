package subs;

# Warehouse: extracted from subroutines.pl (package subs). Loaded on
# demand by lib/JawnOS/Domain/Loader.pm.
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'experimental::args_array_with_signatures';

# The same request-scoped stash declared by perl/subroutines.pl. Repeating the
# declaration keeps this file compilable on its own, like every other domain
# module.
our %task_render_last;

use Clone qw(clone);
use Data::Dumper;
use Date::Parse;
use Digest::SHA qw(sha256_hex);
use Encode qw(encode_utf8);
use Fcntl qw(:flock);
use File::Copy;
use File::Find;
use File::Path;
use File::Slurp;
use IPC::Open2;
use JSON::PP ();
use List::Util qw(shuffle);
use MIME::Base64;
use Math::Trig qw(cartesian_to_spherical spherical_to_cartesian great_circle_distance rad2deg deg2rad great_circle_bearing great_circle_direction great_circle_destination);
use Mojo::IOLoop;
use Mojo::JSON qw(decode_json encode_json);
use Mojo::Util qw/md5_sum xml_escape html_unescape term_escape quote unquote secure_compare url_escape url_unescape network_contains punycode_decode punycode_encode b64_decode b64_encode/;
use POSIX ();   # mktime: a local-time epoch that still predates 1970
use Text::Unidecode;
use Time::Duration;
use Time::HiRes qw(gettimeofday time);
use Time::Local;
use Time::Piece;
use Unicode::Normalize qw(NFC);

our $config;
our $device;
our $gb;
our %m;

# FIFO-walk the stock and write off whatever has outlived its packaging shelf
# life. Runs on a timer (see President.pl). Each write-off references the lot it
# expired via app_uuid, and since the write-off is itself a negative movement,
# the next pass consumes that lot and won't expire it twice.
sub warehouse_expiry_sweep {
	my $now = &rightNow();
	my $q = &db_query('select * from warehouse where item is not null and item != ? and place is not null and place != ? order by timestamp asc', '', '');
	my $rows = $q ? $q->hashes : [];
	my %lots;
	foreach my $r ( @{$rows} ) {
		my $unit = $r->{'unit'} || 'each';
		next if (($r->{'kind'} || '') eq 'usage');
		my $types = $gb::measures->{$unit}->{'types'} || [];
		next if ($r->{'account'} && $r->{'account'} ne '') || (grep { $_ eq 'currency' } @{$types});
		my $qty = &numeric_formatter($r->{'quantity'}) + 0;
		next if $qty == 0;
		my $key = $r->{'place'} . "\0" . $r->{'item'};
		my $queue = $lots{$key} ||= [];
		if ($qty > 0) {
			push @{$queue}, { uuid => $r->{'uuid'}, ts => &numeric_formatter($r->{'timestamp'}) + 0, remaining => $qty, row => $r };
		}
		else {
			my $need = -$qty;
			foreach my $lot ( @{$queue} ) {
				last if $need <= 0;
				next if $lot->{'remaining'} <= 0;
				my $take = $lot->{'remaining'} < $need ? $lot->{'remaining'} : $need;
				$lot->{'remaining'} -= $take;
				$need -= $take;
			}
		}
	}
	my $written = 0;
	foreach my $key ( keys %lots ) {
		my ($place,$item) = split /\0/, $key;
		my $expires = &warehouse_item_expires($item);
		next unless $expires;
		foreach my $lot ( @{$lots{$key}} ) {
			next unless $lot->{'remaining'} > 0;
			my $expiry = eval { &ago_calc('-' . $expires, $lot->{'ts'}) } || 0;
			next unless $expiry && $now > $expiry;
			my $src = $lot->{'row'};
			&warehouse_movement({
				item => $item,
				quantity => $lot->{'remaining'} * -1,
				unit => $src->{'unit'},
				place => $place,
				model => $src->{'model'},
				account => $src->{'account'},
				project => $src->{'project'},
				warranty => $src->{'warranty'},
				timestamp => $now,
				app_uuid => $lot->{'uuid'},
				type => 'expiry',
				reason => 'expired',
				source => $place,
				source_uuid => $lot->{'uuid'}
			});
			$lot->{'remaining'} = 0;
			$written++;
		}
	}
	return $written;
}

# Every item on a shelf that is running low, read the way the appointment
# panel's Days left and the shopping list's due test read it: an item counts
# when its own Days left is inside its Low stock days (seven unless the item
# sets them) and the house has drawn from it in the last thirty days - a shelf
# with no pace to read is not running low. One rule for the sweep, the spoken
# answer and the help, so they cannot drift apart.
sub warehouse_low_stock {
	my ($now) = @_;
	$now = &subs::rightNow() unless defined $now;
	my $rows = &subs::db_query(
		"select distinct item from warehouse
		  where item is not null and item != ''
		    and coalesce(nullif(kind,''),'stock') = 'stock'
		    and coalesce(type,'') != 'inventory' and coalesce(account,'') = ''
		  order by item"
	);
	my @items;
	foreach my $r ( @{ $rows ? $rows->hashes : [] } ) {
		my $item = $r->{'item'};
		next unless defined $item && length $item;
		my $shelf = eval { &subs::stock_days_for($item, $now) };
		next unless $shelf && ref $shelf->{'units'} eq 'ARRAY';
		my @low = grep { ($_->{'out_30'} || 0) > 0 && ($_->{'stock_state'} || '') ne '' } @{ $shelf->{'units'} };
		next unless @low;
		my ($soonest) = sort { ($a->{'days_left'} // 0) <=> ($b->{'days_left'} // 0) } @low;
		push @items, {
			item      => $item,
			days_left => $soonest->{'days_left'},
			state     => $soonest->{'stock_state'},
		};
	}
	@items = sort { ($a->{'days_left'} // 0) <=> ($b->{'days_left'} // 0) || $a->{'item'} cmp $b->{'item'} } @items;
	return { count => scalar @items, items => \@items };
}

sub task_checker {
	my ($one_app, $browser_tab_id) = @_;
	my $server_time = &subs::rightNow();
	my $tasks = $one_app ? [{ app => &subs::unformat_name($one_app) }] : &subs::db_query('select app from settings where setting = ? and value is not null','tasks')->hashes;
	my $rendered;
	foreach my $task ( @{$tasks} ) {
		my $app = $task->{'app'};
		my $taskskis = &subs::task_grabber($app);
		if ($one_app && defined $app) {
			# The tasks route is about to answer with this same render; keep it for
			# the request instead of building the checklist a second time.
			$task_render_last{$app} = $taskskis if ref $taskskis eq 'HASH';
			$rendered = $taskskis;
		}
	#	my $websockets = &subs::db_query('select * from websockets where app = ? and windows like ? and server_time > ? and windows is not null order by timestamp DESC',
	#	'tab', '%app":"' . $app . '%', $server_time - 5000)->hashes;
	#	if (scalar @{$websockets} > 0) {

			my $msg = {
				app => $app,
				type => 'html',
				selector => '.re_tasks[app="' . $app . '"]',
				content => $taskskis->{'html'}
			};
			# The tab that made this write already gets the same render in its
			# response, which is the path that keeps its scroll and open panels.
			# Other tabs need the push; this one must not receive the same 700 kB
			# twice. websocket_sender honours not_me by skipping browser_tab_id.
			if (defined $browser_tab_id && length $browser_tab_id) {
				$msg->{'browser_tab_id'} = $browser_tab_id;
				$msg->{'not_me'} = 1;
			}
			&Websocket::send('server', $msg);

	#	}
	}

	# A named app is the write's own checklist: hand the render back so the
	# caller (setting_setter, then the tasks route) can answer with it rather
	# than render the same list again. The all-apps sweep is a broadcast only.
	return $one_app ? ($rendered || 0) : 0;
}

# A task's renewal clock runs only while the person is here. Away time after
# the last tick does not age the task, so the first morning back is not a pile
# of renewals that came due while nobody was living here. The shift is derived
# on every read; last_completed in the tasks setting is never written back.
sub task_renewal_anchor($last_completed, $ts) {
	return 0 + ($last_completed || 0) unless $last_completed && $last_completed > 0;
	$ts = &subs::rightNow() unless defined $ts && $ts > 0;
	return $last_completed + &subs::vacation_overlap($last_completed, $ts);
}

# A task the routine has left behind. Four or more of the app's recent runs,
# each of which ticked every other task and none of which ticked this one, mean
# the task is no longer part of the routine. It reads as 'expired' rather than
# open until it is ticked again; ticking it sets last_completed, so it rejoins
# the open order when its own renewal comes due. The status is display-only -
# it is derived here on every read, never written back into the tasks setting.
#
# A run is one of the app's own stop or usual appointments. A task was checked
# for a run when it was ticked during or after that run, or was still inside
# its renewal interval; a task with no renewal is checked off while it is on.
# Only runs after the task was created and after it came due can count. The
# newest twelve runs are enough: the answer is only ever "more than three".
sub task_expiry_scan {
	my ($app, $tasks) = @_;
	my @named = grep { ref $_ eq 'HASH' && ($_->{'uuid'} || '') ne '' && ($_->{'task'} || '') ne '' } @{$tasks || []};
	return $tasks unless scalar @named > 1;
	my $runs = &subs::db_query(
		q{select timestamp from appointments where app = ? and type in ('stop','usual') order by timestamp desc limit 12},
		$app
	)->hashes;
	my $now = &subs::rightNow();

	# Whether a run checked a task depends on that task and the run alone. The
	# scan used to answer it inside the task x run x task loop, so a long
	# checklist (shopping_list carries ~200 entries) made O(n^2 x runs) calls to
	# task_renewal_anchor and its vacation lookup. Answer each (run, task) pair
	# once; a run then only needs the count of tasks it left unchecked.
	my (@run_at, @run_unchecked, @run_checked);
	foreach my $run ( @{$runs} ) {
		my $at = ($run->{'timestamp'} // 0) + 0;
		my $checked = [];
		my $unchecked = 0;
		foreach my $o ( @named ) {
			my $olc = ($o->{'last_completed'} // 0) + 0;
			my $orf = ($o->{'renew_freq'} // 0) + 0;
			my $ochk = $olc >= $at ? 1 : 0;
			unless ($ochk) {
				$ochk = $orf > 0
					? ((&task_renewal_anchor($olc, $at) + $orf >= $at
						&& ($o->{'completed'} || '') ne 'off') ? 1 : 0)
					: ((($o->{'completed'} || '') eq 'on') ? 1 : 0);
			}
			push @{$checked}, $ochk;
			$unchecked++ unless $ochk;
		}
		push @run_at, $at;
		push @run_checked, $checked;
		push @run_unchecked, $unchecked;
	}

	foreach my $t_idx ( 0 .. $#named ) {
		my $t = $named[$t_idx];
		my $last_completed = ($t->{'last_completed'} // 0) + 0;
		my $renew_freq = ($t->{'renew_freq'} // 0) + 0;
		my $completed = $t->{'completed'} || '';
		# Done with no renewal is permanent; everything else is open now, either
		# because its renewal has elapsed or because it was never ticked.
		my $anchor = &task_renewal_anchor($last_completed, $now);
		my $is_open = $completed ne 'on' || ($renew_freq > 0 && $anchor + $renew_freq < $now);
		next unless $is_open;
		my $due = $last_completed > 0 ? $anchor + $renew_freq : 0;
		my $made = ($t->{'timestamp'} // 0) + 0;
		my $missed = 0;
		foreach my $r ( 0 .. $#run_at ) {
			my $at = $run_at[$r];
			last if $at < $due || $at < $made;
			# The run checked every task except, possibly, this one.
			my $unchecked = $run_unchecked[$r];
			$unchecked-- unless $run_checked[$r][$t_idx];
			last if $unchecked > 0;
			$missed++;
			last if $missed > 3;
		}
		$t->{'expired'} = 1 if $missed > 3;
	}
	return $tasks;
}

sub task_grabber {
	my $app = shift;
	my $parent = shift || 0;
	my $settings = shift;
	$settings = &subs::settings_grabber({ app => $app }) unless ref $settings eq 'HASH';
	my $tasks_json = &subs::setting_grabber({ app => $app, setting => 'tasks' }) || '[]';
	my $tasks = decode_json $tasks_json;
	@{$tasks} = grep { $_->{'uuid'} } @{$tasks};
	@{$tasks} = sort { $a->{'timestamp'} <=> $b->{'timestamp'} } @{$tasks};
	&subs::task_expiry_scan($app, $tasks);

	# A flat list can hold hundreds of rows, each naming a child app. Reading
	# the settings table once per row made every task write scale with the list:
	# the shopping list's 203 rows spent most of a POST on reads of child apps
	# that hold only a uuid. Read the three keys this loop uses in one query per
	# chunk, and ask settings_grabber only for a child that has a colour or a
	# tasks row, is a machine app, or has no row at all (the uuid it is born
	# with).
	my (%child_seen, @child_apps);
	foreach my $t ( @{$tasks} ) {
		my $child = $t->{'task'};
		next unless defined $child && length $child;
		$child = &subs::unformat_name($child);
		next unless defined $child && length $child;
		push @child_apps, $child unless $child_seen{$child}++;
	}
	my (%child_settings, %child_known);
	if (@child_apps) {
		my $device = &subs::device_setter();
		while (@child_apps) {
			my @chunk = splice(@child_apps, 0, 300);
			my $rows = &db_raw(
				'select app, setting, value from settings where device=? and setting in (?,?,?) and app in ('
					. join(',', ('?') x scalar @chunk) . ')',
				$device, 'tasks', 'colour', 'uuid', @chunk
			) || [];
			foreach my $row ( @{$rows} ) {
				my $child = $row->{'app'} // '';
				next unless length $child;
				$child_known{$child} = 1;
				my $setting = $row->{'setting'} // '';
				next unless $setting eq 'tasks' || $setting eq 'colour';
				$child_settings{$child} //= {};
				$child_settings{$child}{$setting} = $row->{'value'};
			}
		}
		foreach my $child ( keys %child_known ) {
			next unless ref $child_settings{$child} eq 'HASH'
				|| &subs::setting_app_is_machine($child);
			$child_settings{$child} = &subs::settings_grabber({ app => $child });
		}
	}
	my $child_for = sub {
		my ($child) = @_;
		return {} unless defined $child && length $child;
		return $child_settings{$child} if ref $child_settings{$child} eq 'HASH';
		return {} if $child_known{$child};
		# A child named for the first time keeps the uuid row the old per-row
		# settings_grabber call created for it.
		return $child_settings{$child} = &subs::settings_grabber({ app => $child });
	};

	my $totals = {};
	my $task_now = &subs::rightNow();
	foreach my $t ( @{$tasks} ) {
		my $child = $t->{'task'};
		my $child_app = (defined $child && length $child) ? &subs::unformat_name($child) : '';
		my $tsettings = $child_for->($child_app);
		$t->{'colour'} = $tsettings->{'colour'} if $tsettings->{'colour'};
		foreach my $bm ( keys %{$gb::budget_modes} ) {
			if ($bm eq 'duration') {
				$totals->{$bm} += &subs::time_abbrev_translator($t->{$bm});
				$t->{$bm} = &subs::duration_sayer(&subs::time_abbrev_translator($t->{$bm}) / 1000);
			}
			elsif ($bm eq 'occurences') {
				$totals->{$bm} += $t->{$bm};
			}
		}
		# A task that has never been given a renewal has no renew_freq or
		# last_completed; the old direct arithmetic warned for every one of them on
		# every task_grabber call (the phone's log grew ~51 KB/min).
		my $renew_freq = $t->{'renew_freq'} // 0;
		my $last_completed = $t->{'last_completed'} // 0;
		if ($renew_freq > 0 && &task_renewal_anchor($last_completed, $task_now) + $renew_freq < $task_now) {
			$t->{'completed'} = 'off';
		#	$t->{'duration'} = abs $settings->{'duration'};
		}
		$t->{'renew_freq'} = &subs::duration_sayer($renew_freq / 1000);
		$t->{'completed'} = 'expired' if $t->{'expired'};


		my $child_tasks_json = $tsettings->{'tasks'};
		if (defined $child_tasks_json && length $child_tasks_json) {
			my $jt = eval { decode_json $child_tasks_json };
			if (ref $jt eq 'ARRAY' && scalar @{$jt} > 0) {
				$t->{'subsidiaries'} = &task_grabber($child_app, $parent + 1, $tsettings);
				if (scalar @{$t->{'subsidiaries'}->{'tasks'}} == 0) {
					&subs::setting_deleter({ app => $child_app, setting => 'tasks' });
					$t->{'subsidiaries'} = undef;
				}
			}
		}
	}
	$totals->{'duration'} = &subs::duration_sayer(($totals->{'duration'} || 0) / 1000);

	my $tasks_sort = $settings->{'tasks_sort'} || '';
	my $tasks_filter = $settings->{'tasks_filter'} || '';
	if ($tasks_sort eq 'new') {
		@{$tasks} = sort { $b->{'timestamp'} <=> $a->{'timestamp'} } @{$tasks};
	}
	elsif ($tasks_sort eq 'high') {
		@{$tasks} = sort { $b->{'priority'} <=> $a->{'priority'} } @{$tasks};
	}
	elsif ($tasks_sort eq 'low') {
		@{$tasks} = sort { $a->{'priority'} <=> $b->{'priority'} } @{$tasks};
	}
	elsif ($tasks_sort eq 'az') {
		@{$tasks} = sort { $a->{'task'} cmp $b->{'task'} } @{$tasks};
	}
	elsif ($tasks_sort eq 'za') {
		@{$tasks} = sort { $b->{'task'} cmp $a->{'task'} } @{$tasks};
	}
	elsif ($tasks_sort eq 'chk') {
		@{$tasks} = sort { $a->{'last_completed'} <=> $b->{'last_completed'} } @{$tasks};
	}
	elsif ($tasks_sort eq 'rchk') {
		@{$tasks} = sort { $b->{'last_completed'} <=> $a->{'last_completed'} } @{$tasks};
	}
	else {
		@{$tasks} = sort { $a->{'timestamp'} <=> $b->{'timestamp'} } @{$tasks};
	}

	if ($tasks_filter eq 'done') {
		@{$tasks} = grep { $_->{'completed'} eq 'on' } @{$tasks};
	}
	elsif ($tasks_filter eq 'open') {
		@{$tasks} = grep { $_->{'completed'} eq 'off' } @{$tasks};
	}
	elsif ($tasks_filter eq 'expired') {
		@{$tasks} = grep { $_->{'completed'} eq 'expired' } @{$tasks};
	}

	push @{$tasks}, { uuid => 'new', lock => 'locked', colour => '#' . &subs::random_colour_grabber() } unless $parent > 0;
	my $c = &subs::controller_builder();
	my $html = $c->render_to_string(
		template => 'apps/tasks',
		tasks => $tasks,
		app => $app,
		totals => $totals,
		settings => $settings,
		parent => $parent
	);
	return { html => $html, tasks => $tasks, totals => $totals };
}

# The lazy settings panel for one task: the gear asks for this instead of the
# whole list carrying a hidden colour/priority/renew table for every row. The
# fields are normalised the same way task_grabber does, so the panel shows the
# duration and renewal a person saw in the list.
sub task_settings_html {
	my ($app, $uuid) = @_;
	return '' unless defined $app && length $app && defined $uuid && length $uuid;
	my $tasks_json = &subs::setting_grabber({ app => $app, setting => 'tasks' }) || '[]';
	my $tasks = eval { decode_json $tasks_json } || [];
	my ($task) = grep {
		ref $_ eq 'HASH' && defined $_->{'uuid'} && $_->{'uuid'} eq $uuid
	} @{$tasks};
	return '' unless $task;
	my $child = $task->{'task'};
	if (defined $child && length $child) {
		my $tsettings = &subs::settings_grabber({ app => &subs::unformat_name($child) });
		$task->{'colour'} = $tsettings->{'colour'} if $tsettings->{'colour'};
	}
	foreach my $bm ( keys %{$gb::budget_modes} ) {
		next unless $bm eq 'duration';
		my $raw = $task->{'duration'} // 0;
		$task->{'duration'} = &subs::duration_sayer(&subs::time_abbrev_translator($raw) / 1000);
	}
	my $renew_freq = $task->{'renew_freq'} // 0;
	$task->{'renew_freq'} = &subs::duration_sayer($renew_freq / 1000);
	my $c = &subs::controller_builder();
	return $c->render_to_string(template => 'apps/tasks/settings', task => $task);
}

sub task_writer {
	my $c = shift;
	my $data = shift;
	my $papp = &subs::unformat_name($data->{'papp'});
	my $app = &subs::unformat_name($data->{'app'});
	# A render stashed by an earlier write in this worker must never answer a
	# later one; every write begins from an empty stash.
	%task_render_last = ();
	my $server_time = $data->{'server_time'} || $c->param('server_time') || &subs::rightNow();
	my $timestamp = $data->{'timestamp'};
	my $uuid = $data->{'uuid'};
	my $name = $data->{'name'};
	my $value = $data->{'value'};
	my $colour = $data->{'colour'};
	# The completion branch below shadows $data with the appointment row it
	# writes; keep the request's own project and usual flag before that.
	my $request_project = $data->{'project'};
	my $record_defaults = $data->{'record_defaults'};
	my $tasks = eval { return decode_json &subs::setting_grabber({ app => $app, setting => 'tasks' }) } || [];
	$tasks = [] unless ref $tasks eq 'ARRAY';

	# A write names the entry it changes. A request that arrives without a name
	# or a uuid (a stale tab, a peer replay, a usual row with no entry) used to
	# compare them anyway: every comparison warned, and the missing entry sent
	# the parent walk back through the same list forever (2026-12-10).
	return $tasks unless defined $name && length $name;
	return $tasks unless defined $uuid && length $uuid;
	$value = '' unless defined $value;
	# A task chain is a few levels deep; a cycle in the data must not recurse
	# forever.
	my $depth = $data->{'depth'} || 0;
	return $tasks if $depth > 32;

	if ($name eq 'duration') {
		$value = &subs::time_abbrev_translator($value);
	}
	elsif ($name eq 'occurences') {
		$value =~ s/[^0-9.]//gi;
		$value = abs $value;
	}
	elsif ($name eq 'renew_freq') {
		$value = &subs::time_abbrev_translator($value);
	}
	elsif ($name eq 'task') {
		$value = &subs::unformat_name($value);
	}
	if ($uuid eq 'new') {
		my $settings = &subs::settings_grabber({ app => $value });
		$settings->{'worth'} =~ s/[^0-9.]//gi;
		push @{$tasks}, {
			uuid => &subs::random_string_creator(),
			$name => $value,
			timestamp => $timestamp,
			colour => $settings->{'colour'} || $colour,
			duration => &subs::duration_sayer(abs &subs::time_abbrev_translator($settings->{'duration'}) / 1000),
			occurences => 1,
			priority => 0,
			completed => 'off',
		};
	}
	else {
		my ($task) = grep { ref $_ eq 'HASH' && defined $_->{'uuid'} && $_->{'uuid'} eq $uuid } @{$tasks};
		# The uuid names no entry: leave the list exactly as it was.
		return $tasks unless $task;

		$task->{$name} = $value;
		my @tasks = grep { !(ref $_ eq 'HASH' && defined $_->{'uuid'} && $_->{'uuid'} eq $uuid) } @{$tasks};
		push @tasks, $task;
		@{$tasks} = @tasks;
		my $parent_task = [];
		if (defined $task->{'task'} && length "$task->{'task'}") {
			$parent_task = eval { return decode_json &subs::setting_grabber({ app => $task->{'task'}, setting => 'tasks' }) } || [];
		}
		foreach my $pt ( @{$parent_task} ) {
			next unless ref $pt eq 'HASH';
			next unless defined $pt->{'uuid'} && length "$pt->{'uuid'}";
			next unless defined $pt->{'task'} && length "$pt->{'task'}";
			&subs::task_writer($c,{
				papp => $papp,
				app => $pt->{'task'},
				timestamp => $timestamp,
				uuid => $pt->{'uuid'},
				name => $name,
				value => $value,
				colour => $pt->{'colour'},
				server_time => $server_time,
				completed_at => $data->{'completed_at'},
				parent_uuid => $data->{'parent_uuid'},
				quiet_child => $data->{'quiet_child'},
				record_defaults => $record_defaults,
				depth => $depth + 1,
			});
		}
		if ($name eq 'completed' && $value eq 'on') {

			# A replayed task belongs to the usual row that produced it, so an
			# explicit parent wins; only a live checkbox falls back to the open
			# session on this machine.
			my $parent_uuid = $data->{'parent_uuid'};
			my $source_uuid = (defined $parent_uuid && length "$parent_uuid")
				? $parent_uuid
				: &subs::db_query('select * from appointments where app = ? and (type = ? or type = ?) and timestamp <= ? order by timestamp', $papp, 'start', 'record', $timestamp)->hashes->[0]{'uuid'};
			# A pre-usual press marks the checklist at the moment it was pressed
			# while the row itself sits at its usual future time.
			$task->{'last_completed'} = (defined $data->{'completed_at'} && length "$data->{'completed_at'}")
				? $data->{'completed_at'}
				: &subs::rightNow();
			if (($task->{'appt'} || '') eq 'on') {
				my $settings = &subs::settings_grabber({ app => $task->{'task'} });
				my $duration;
				if ($task->{'duration'} && $task->{'duration'} =~ /[0-9]/gi) {
					my $dur_text = $settings->{'duration'};
					$duration = defined $dur_text ? abs &subs::time_abbrev_translator($dur_text) : 0;
				}
				elsif ($settings->{'duration'} && $settings->{'duration'} =~ /[0-9]/gi) {
					$duration = abs &subs::time_abbrev_translator($settings->{'duration'});
				}
				else {
					$duration = abs &subs::time_abbrev_translator(&subs::setting_grabber({ 'app' => 'me', setting => 'duration'}) || '5m');
				}

				# keyed on the request alone (the timestamp is already in the uuid's prefix),
				# never on the open session it may point at: that is the earliest open session
				# on THIS machine, so hashing it in gave the same completion a different uuid
				# on every machine and the mesh kept each machine's copy as its own row
				my $md5_uuid = md5_sum $papp . '-' . $timestamp . '-' . $task->{'task'} . $data->{'project'} . $data->{'account'} . $data->{'movement'};
				my $data = {
					app => $task->{'task'},
					timestamp => $timestamp,
					type => 'stop',
					quantity => $task->{'occurences'},
					duration => (abs $duration),
					stop_seen => 'yes',
					seen => 'yes',
					source_uuid => $source_uuid,
					# a task's checkbox is not a step the person picked on the rail
					source => 'task',
					project => $data->{'project'},
					account => $data->{'account'},
					movement => $data->{'movement'},
					# The exact association a future profile reads: which checklist
					# (papp) and which entry completed, not just the task app's name.
					data => encode_json({
						task_list => $papp,
						task => $task->{'task'},
						task_uuid => $task->{'uuid'},
					}),
					# A child write: the press that started the usual already drew
					# the window, so this row must not fork its own render.
					quiet_child => $data->{'quiet_child'},
					# A completion is a finished record, not a movement: the writer must
					# insert it even though its type is stop.
					completed_row => 1,
					uuid => $timestamp . '-' . $md5_uuid,
					server_time => $server_time
				};
				my $app = &Manager::appointment_writer($c,$data);
				$task->{'last_appt_uuid'} = $app->{'uuid'};
				$task->{'last_server_time'} = $app->{'server_time'};
				# A usual replay starts each task app closed, so its default
				# models/options never had the open start that writes them. Run
				# the maker against the row just written: it writes each default
				# closed over this task's span and recurses into their own
				# defaults, the same tree a live start leaves.
				if ($record_defaults
					&& defined $task->{'task'} && length $task->{'task'}
					&& defined $app->{'uuid'} && length $app->{'uuid'}) {
					my $task_app = &subs::unformat_name($task->{'task'});
					my ($model, $options, $jmodel, $joptions) = &subs::usual_appointment_maker(
						{
							app => $task_app,
							uuid => $app->{'uuid'},
							timestamp => $timestamp,
							duration => abs($duration),
							type => 'stop',
							project => $request_project,
						},
						{ project => $request_project },
					);
					if (defined $jmodel || defined $joptions) {
						my %maker;
						$maker{'model'} = $jmodel if defined $jmodel;
						$maker{'options'} = $joptions if defined $joptions;
						$maker{'server_time'} = &subs::rightNow();
						&subs::db_update('appointments', \%maker, { uuid => $app->{'uuid'}, app => $task_app });
					}
				}

			}

		}
		elsif ($name eq 'completed' && ($task->{'appt'} || '') eq 'on' && ($value || '') eq 'off') {
			&Manager::delete_app($task->{'task'},$task->{'last_appt_uuid'},$task->{'server_time'},'task');
		}
	}
	return $tasks;
}

# A session's notes live in appointments, and one uuid can be written on more
# than one app's row (a centre view files the same session under each app it
# names); only the row that owns the note carries the ciphertext. The caller
# knows the uuid, not which row owns it, so this reads by uuid alone and gathers
# every encrypted field. The output is HTML for the handbook's raw renderer and
# the client's .html(), so it passes the article allowlist before it leaves
# here: a stored <script> or onerror= must never reach a browser.
sub note_retriever {
	my ($uuid, $suds) = @_;
	return '' unless defined $uuid && length $uuid;
	$suds = &subs::suds_grabber() unless defined $suds && length $suds;
	my $noters = &subs::db_select('appointments', ['start_notes','notes','end_notes','ost'], { uuid => $uuid });
	my $noteskis = $noters->hashes;
	my (@notekeeper, %seen);
	foreach my $note ( @{$noteskis} ) {
		foreach my $field ( qw/start_notes notes end_notes/ ) {
			my $value = $note->{$field};
			next unless defined $value && length $value;
			my $plain = eval { &subs::note_decrypter($suds, $value, $note->{'ost'}) };
			next unless defined $plain && length $plain;
			next if $seen{$plain}++;
			$plain =~ s/\n/<br>/gi;
			push @notekeeper, $plain;
		}
	}
	return '' unless @notekeeper;
	return &subs::article_html_clean(join '<br>', @notekeeper);
}

sub log_reader_file_preparer {
	my ($file, $app) = @_;
	my $f = $file->{'f'};
	# The thumbnail an MMS row carries is its preview: the appointment's file
	# block draws preview when it is on disk, and the file itself otherwise.
	my $preview = defined $file->{'preview'} && length $file->{'preview'}
		? $file->{'preview'} : $file->{'thumb'};
	my $tf = {
		file => $f,
		preview => $preview,
		uuid => $file->{'uuid'},
		server_time => $file->{'server_time'},
		function => $file->{'function'},
		type => $file->{'type'},
		name => $file->{'name'},
		app => (defined $app && length $app) ? $app : ($file->{'app'} // '')
	};
	# A file merged from another machine names where its bytes live. Dropping
	# those fields made the appointment's file block skip the picture on every
	# machine but the phone that took it.
	foreach my $key ( qw/thumb remote_f remote_peer remote_uuid remote_at/ ) {
		$tf->{$key} = $file->{$key} if defined $file->{$key} && length $file->{$key};
	}
	my $kind = &media_file_type($f);
	$tf->{'file_type'} = $kind if defined $kind;
	return $tf;
}

# What a media row is, from its extension. The old inline test only knew
# jpg|png|bmp|tiff|xcf, so a phone's .jpeg, .webp, .heic or .tif filing got no
# file_type at all and app_file rendered nothing. Extension first, then a sealed
# `.enc` tail is dropped so a sealed photo still reads as its own kind.
sub media_file_type {
	my ($file) = @_;
	return undef unless defined $file && length $file;
	my $name = $file;
	$name =~ s/\.enc$//i;
	$name =~ s{.*/}{};
	my ($ext) = $name =~ /\.([A-Za-z0-9]+)$/;
	return undef unless defined $ext;
	$ext = lc $ext;
	my %kind = (
		(map { $_ => 'img' } qw(jpg jpeg jpe png webp heic heif bmp tif tiff xcf gif)),
		(map { $_ => 'snd' } qw(wav mp3 aiff aif weba m4a flac ogg oga opus)),
		(map { $_ => 'vid' } qw(mp4 avi mov webm mkv m4v)),
		pdf => 'pdf',
		(map { $_ => 'doc' } qw(doc docx xls xlsx pub pubx txt rtf odt ods csv tsv)),
	);
	return $kind{$ext};
}

# The handshake and the tunnel heartbeat hand another machine a copy of this
# roster. A full row also carries `data` (the peer's login body), `cookie` (a
# live session), the deletion log and the mirror-of-mirrors blob; nothing on
# the receiving side reads any of those for a mirror, so send the routing and
# identity fields the picker, the roster proof and the LAN fallback use.
my @REMOTE_MACHINE_MIRROR_FIELDS = qw(
	uuid signatorial pubkey
	ip hostname fqdn port manager ws_port dock_port nic
	network tailnet_ip pseudonyms
	tunnel device connection status mirror
	buttons mac model capabilities purpose name domain
	archive archive_dir privilege grant_scope grant_expires
	server_time
);

sub remote_machine_mirror_row {
	my ($rm) = @_;
	return undef unless ref $rm eq 'HASH';
	my %row;
	foreach my $field (@REMOTE_MACHINE_MIRROR_FIELDS) {
		$row{$field} = $rm->{$field} if defined $rm->{$field};
	}
	return \%row;
}

# The roster a server hands a peer. The handshake answers this only when the
# caller asks (`want_mirrors`), because a full roster is tens of kilobytes and
# most passes need none of it; sesh_check and the tunnel heartbeat use the same
# view.
sub remote_machine_mirror_payload {
	my $rows = eval { &subs::db_select('remote_machines')->hashes } || [];
	return [ grep { defined $_ } map { &subs::remote_machine_mirror_row($_) } @{$rows} ];
}

# Should this handshake ask the peer for its mirror roster? Only the hub keeps
# the union, and its roster changes rarely, so ask when the blob is missing or
# a day old. The stamp is a local cache row, never synced: each machine keeps
# its own clock, and a fresh process with no stamp asks once - which is what
# repairs a row written before this refresh existed.
sub remote_machine_mirrors_due {
	my ($rm) = @_;
	return 0 unless ref $rm eq 'HASH';
	my $device = $rm->{'device'} || '';
	$device = $rm->{'data'}->{'device'} || ''
		if !length($device) && ref($rm->{'data'}) eq 'HASH';
	return 0 unless $device eq 'server';
	my $sig = $rm->{'signatorial'} || '';
	return 0 unless $sig =~ /^[0-9a-f]{16,64}$/i;
	my $mirrors = $rm->{'mirrors'} || '';
	return 1 unless length($mirrors) && $mirrors !~ /^\s*\[\s*\]\s*$/;
	my $seen = eval { &subs::db_query('select server_time from cache where context=? and uuid=? order by server_time desc limit 1', 'mirror_refresh', $sig)->hashes->[0] };
	return 1 unless $seen && $seen->{'server_time'} && $seen->{'server_time'} > &subs::rightNow() - (24 * 60 * 60 * 1000);
	return 0;
}

# Persist the mirror roster a handshake answered with. Entries pass through the
# same view a stored blob does, so a nested or oversized field cannot grow the
# row. The hub is the authority when it answers: an empty array still replaces a
# stale blob, because that is the hub saying it knows no other machines.
sub remote_machine_mirrors_store {
	my ($rm, $mirrors) = @_;
	return 0 unless ref $rm eq 'HASH' && ref $mirrors eq 'ARRAY';
	my $sig = $rm->{'signatorial'} || '';
	return 0 unless length $sig;
	my @keep = grep { defined $_ } map { &subs::remote_machine_mirror_row($_) } @{$mirrors};
	my $now = &subs::rightNow();
	&subs::db_update('remote_machines', { mirrors => encode_json(\@keep), server_time => $now }, { signatorial => $sig });
	# Stamp only after the row write: a failed update must be retried on the
	# next pass, not hidden behind a day-long clock.
	&subs::db_query('delete from cache where context=? and uuid=?', 'mirror_refresh', $sig);
	&subs::db_query('insert into cache (uuid, context, app, server_time, timestamp) values (?,?,?,?,?)',
		$sig, 'mirror_refresh', '__president', $now, $now);
	return scalar @keep;
}

# The login body stored in `data` was kept whole, including the debriefer (a
# multi-kilobyte audit log), the browser tab id and the password path. Callers
# read only these fields, so keep those and let the rest go.
my @REMOTE_MACHINE_DATA_FIELDS = qw(database device ssh_port manager_colour manager_file);

sub remote_machine_data_view {
	my ($body) = @_;
	return {} unless ref $body eq 'HASH';
	my %view;
	foreach my $field (@REMOTE_MACHINE_DATA_FIELDS) {
		$view{$field} = $body->{$field} if defined $body->{$field};
	}
	return \%view;
}

# One pass over rows written before the two views above. It rewrites only
# `data` and `mirrors`; server_time is the peer's freshness, not this write's
# time, so it is deliberately left alone. A blob that is not the expected JSON
# is left in place for the next handshake rather than destroyed.
sub remote_machine_payload_backfill {
	my $result = eval { &subs::db_query('select uuid, signatorial, data, mirrors from remote_machines') };
	return 0 unless $result;
	my $rows = $result->hashes || [];
	my ($changed, $skipped, $failed) = (0, 0, 0);
	foreach my $row ( @{$rows} ) {
		my $key = (defined $row->{'uuid'} && $row->{'uuid'} ne '') ? 'uuid'
			: (defined $row->{'signatorial'} && $row->{'signatorial'} ne '') ? 'signatorial' : '';
		unless ($key) { $skipped++; next; }

		my (@set, @args);
		if (defined $row->{'data'} && $row->{'data'} =~ /^\s*\{/) {
			my $data = eval { decode_json($row->{'data'}) };
			if (ref $data eq 'HASH') {
				my $view = encode_json &subs::remote_machine_data_view($data);
				if ($view ne $row->{'data'}) { push @set, 'data = ?'; push @args, $view; }
			}
			else { $skipped++ }
		}
		if (defined $row->{'mirrors'} && $row->{'mirrors'} =~ /^\s*\[/) {
			my $mirrors = eval { decode_json($row->{'mirrors'}) };
			if (ref $mirrors eq 'ARRAY') {
				my $view = encode_json [ grep { defined $_ } map { &subs::remote_machine_mirror_row($_) } @{$mirrors} ];
				if ($view ne $row->{'mirrors'}) { push @set, 'mirrors = ?'; push @args, $view; }
			}
			else { $skipped++ }
		}
		next unless @set;
		my $ok = eval { &subs::db_query('update remote_machines set ' . join(', ', @set) . ' where ' . $key . ' = ?', @args, $row->{$key}); 1 };
		if ($ok) { $changed++ } else { $failed++ }
	}
	&subs::say_it('backfill remote_machine_payload_prune_v1: rewrote ' . $changed . ' row(s)'
		. ($skipped ? ', skipped ' . $skipped : '')
		. ($failed ? ', failed ' . $failed : ''));
	return $failed ? 0 : 1;
}

sub remote_machine_lister {
	my $data = shift;
	my $remote_machines = &subs::db_select('remote_machines')->hashes || [];

	# A machine must never carry itself as a remote. A self row is poison: the
	# reconnecter keeps a turn for it, and the hub used to hand every remote row
	# back as `mirrors`, so a self-touch nested the previous copy - the row grew
	# without bound and the turn the real peers needed was spent decoding it. The
	# mirror payload is pruned now (remote_machine_mirror_row), but a self row
	# still wastes a turn. Drop it here so a hub that grew one heals, and keep
	# the current call clean too.
	my $self_signatorial = &signatorial_designer();
	if ($self_signatorial) {
		my @self = grep { ($_->{'signatorial'} || '') eq $self_signatorial } @{$remote_machines};
		if (scalar @self) {
			&subs::db_delete('remote_machines', { signatorial => $self_signatorial });
			@{$remote_machines} = grep { ($_->{'signatorial'} || '') ne $self_signatorial } @{$remote_machines};
		}
	}

	# A hub that a peer dialled into records the address it dialled from in that
	# peer's network blob and hands the row back as a mirror. The mirror itself is
	# dropped below when the peer already has a row of its own, so carry its
	# public address onto that row first: on a machine that is not the hub this is
	# the only place a NATed peer's public address is known.
	my %mirror_public;
	foreach my $rm ( @{$remote_machines} ) {
		next unless $rm->{'mirrors'};
		my $mirrors = eval { return decode_json $rm->{'mirrors'} } || [];
		foreach my $mirror ( @{$mirrors} ) {
			next unless ref $mirror eq 'HASH';
			my $net = ref $mirror->{'network'} eq 'HASH' ? $mirror->{'network'} : (eval { decode_json $mirror->{'network'} } || {});
			my $public = &public_ip_only($net->{'public_address'});
			next unless $public;
			foreach my $id ( $mirror->{'signatorial'}, $mirror->{'uuid'} ) {
				next unless defined $id && $id ne '';
				$mirror_public{$id} = $public;
			}
		}
	}
	foreach my $rm ( @{$remote_machines} ) {
		next if $rm->{'public_address'};
		foreach my $id ( $rm->{'signatorial'}, $rm->{'uuid'} ) {
			next unless defined $id && $id ne '' && $mirror_public{$id};
			$rm->{'public_address'} = $mirror_public{$id};
			last;
		}
	}

	# a mirror entry is how a machine the source knows about is reached through
	# it; when that machine already has a row of its own the list would show the
	# same machine twice (once, three times, with overlapping mirror sources),
	# so a mirror is only added when none of its identities is otherwise present.
	# Identities are alternatives, not a preference: a mirror of this machine
	# carries our own signatorial (and often the app's 127.0.0.1 as its fqdn),
	# and a mirror of a peer already listed carries that peer's uuid or
	# signatorial. Comparing only the first identity let both through, which put
	# "Laptop (mirror)" in the picker and sent Go to the local manager.
	my %already;
	$already{$self_signatorial} = 1 if $self_signatorial;
	foreach my $rm ( @{$remote_machines} ) {
		for my $id ( $rm->{'uuid'}, $rm->{'signatorial'} ) {
			$already{$id} = 1 if defined $id && $id ne '';
		}
	}
	foreach my $rm ( @{$remote_machines} ) {
		# A mirror pushed below is visited again by this same foreach (Perl
		# extends the array it iterates), and the old unconditional reset
		# cleared the very flag the remote_control picker uses to hide mirrors.
		$rm->{'mirror'} = 'no' unless ($rm->{'mirror'} || '') eq 'yes';
		if ($rm->{'mirrors'} && ($data->{'mirrors'} || '') ne 'none') {
			my $mirrors = eval { return decode_json $rm->{'mirrors'} } || [];
			foreach my $mirror ( @{$mirrors} ) {
				next if grep { defined $_ && $_ ne '' && $already{$_} }
					( $mirror->{'uuid'}, $mirror->{'signatorial'} );
				$already{$mirror->{'uuid'}} = 1 if $mirror->{'uuid'};
				$already{$mirror->{'signatorial'}} = 1 if $mirror->{'signatorial'};
				$mirror->{'hostname'} .= ' (mirror)';
				$mirror->{'source_ip'} = $rm->{'ip'};
				$mirror->{'source_domain'} = $rm->{'domain'};
				$mirror->{'source_fqdn'} = $rm->{'fqdn'};
				$mirror->{'mirror'} = 'yes';
			# When the mirror is on our own network, reach it directly rather than
			# through the source's tunnel: same-wifi peers talk on the LAN.
				my $lan = &subs::peer_lan_address($mirror, 1);
				if ($lan) {
					$mirror->{'ip'} = $lan->{'ip'};
					$mirror->{'manager'} = $lan->{'manager'};
					$mirror->{'port'} = $lan->{'port'} || $mirror->{'port'};
					$mirror->{'vip'} = $lan->{'ip'};
					$mirror->{'lan'} = 'yes';
				}
				push @{$remote_machines}, $mirror;
			}
		}
		$rm->{'vip'} = $rm->{'ip'};
		$rm = &subs::remote_machine_tunnel_processor($rm);
		# The LAN address while the peer shares our network: a display value, the
		# flag hub mode uses to keep a same-wifi peer in the pass, and the route
		# every lister-based caller should use. A stored manager can be a tailnet
		# name whose node is offline, so prefer the LAN manager here the way the
		# mirror block above does.
		my $lan = &subs::peer_lan_address($rm, 1);
		if ($lan) {
			$rm->{'lan_ip'} = $lan->{'ip'};
			$rm->{'lan'} = 'yes';
			$rm->{'manager'} = $lan->{'manager'};
			$rm->{'port'} = $lan->{'port'} || $rm->{'port'};
			$rm->{'ip'} = $lan->{'ip'};
		}
	}
	unless ( ($data->{'self'} || '') eq 'no' ) {
		unshift @{$remote_machines}, { hostname => 'me', signatorial => &subs::signatorial_designer(), ip => '127.0.0.1', uuid => &subs::random_string_creator(25) };
	}
	foreach my $t ( qw/signatorial uuid connection ip device tunnel mirror archive/ ) {
		if ($data->{$t}) {
			if ($data->{$t} eq 'yes') {
				@{$remote_machines} = grep { defined $_->{$t} && $_->{$t} ne '' && $_->{$t} ne 'null' && $_->{$t} ne 'NULL'	} @{$remote_machines};
			} else {
				@{$remote_machines} = grep { ($_->{$t} || '') eq $data->{$t} } @{$remote_machines};
			}
		}
	}
	if ($data->{'limit'}) {
		if ($data->{'limit'} == 1) {
			$remote_machines = $remote_machines->[0];
		} else {
			splice @{$remote_machines}, $data->{'limit'};
		}
	}
	return $remote_machines;



}

# A plain public IPv4 address, or '' for loopback, private, carrier-grade NAT
# and anything that is not an address at all.
sub public_ip_only {
	my $ip = shift || '';
	return '' unless $ip =~ /^(\d{1,3})\.(\d{1,3})\.(\d{1,3})\.(\d{1,3})$/;
	return '' if $1 > 255 || $2 > 255 || $3 > 255 || $4 > 255;
	return '' if $ip =~ /^(?:0\.|127\.)/;
	return '' if &ip_is_private($ip);
	return $ip;
}

# The public-IP echo services offered under Configure -> Plat -> DNS. `all`
# asks each in turn so one service having a bad day does not leave the panel
# blank; `none` stops the lookup entirely.
sub public_ip_check_choice {
	my $choice = &setting_grabber({ app => '__president', setting => 'public_ip_check', device => 'all' });
	$choice = &setting_grabber({ app => '__president', setting => 'public_ip_check' }) unless defined $choice && length $choice;
	$choice = 'all' unless defined $choice && length $choice;
	return $choice =~ /^(?:all|cloudflare|ipify|icanhazip|none)$/ ? $choice : 'all';
}

sub public_ip_check_urls {
	my $choice = &public_ip_check_choice();
	return () if $choice eq 'none';
	my %url = (
		cloudflare => 'https://1.1.1.1/cdn-cgi/trace',
		ipify      => 'https://api.ipify.org',
		icanhazip  => 'https://icanhazip.com',
	);
	return ($url{$choice}) if $choice ne 'all';
	return ($url{'cloudflare'}, $url{'ipify'}, $url{'icanhazip'});
}

# A machine's own public interface, without asking anyone outside. This is what
# a server shows when the external check is off: its NIC carries the address
# itself. A machine behind NAT has no public interface, so this returns ''.
sub public_interface_address {
	my $rm = shift;
	return '' unless ref $rm eq 'HASH';
	my $net = ref $rm->{'network'} eq 'HASH' ? $rm->{'network'} : (eval { decode_json $rm->{'network'} } || {});
	if (ref $net eq 'HASH') {
		foreach my $nic ( sort keys %{$net} ) {
			next if $nic eq 'public_address';
			next unless ref $net->{$nic} eq 'HASH';
			my $public = &public_ip_only($net->{$nic}->{'ip'});
			return $public if $public;
		}
	}
	return &public_ip_only($rm->{'ip'});
}

# The address a remote machine presents on the public internet, as far as this
# house knows it: the address a hub saw it dial from (kept in `public_address`,
# or still inside the network blob), or one of its own interfaces when the
# machine sits directly on a public address (a hosted server). Returns '' for a
# machine behind a router that no hub has seen.
sub remote_public_address {
	my $rm = shift;
	return '' unless ref $rm eq 'HASH';
	my $public = &public_ip_only($rm->{'public_address'});
	return $public if $public;
	my $net = ref $rm->{'network'} eq 'HASH' ? $rm->{'network'} : (eval { decode_json $rm->{'network'} } || {});
	if (ref $net eq 'HASH') {
		$public = &public_ip_only($net->{'public_address'});
		return $public if $public;
	}
	return &public_interface_address($rm);
}

sub remote_machine_tunnel_processor {
	my $rm = shift;
	if (($rm->{'tunnel'} || '') eq 'yes' && !$rm->{'tuns'}) {
		my $tun = &subs::tunnel_port_mapper({ ip => $rm->{'ip'}, signatorial => $rm->{'signatorial'}  });
		$rm->{'tuns'} = $tun;

		# A tunnel flag can outlive its rows (the peer redialled, the hub retired
		# the batch, or the failure counter dropped them). Rewriting the manager
		# from an empty map writes a portless 'https://127.0.0.1:' that then
		# replaces the peer's real address until its next redial, so only rewrite
		# when the tunnel actually reserved a port; otherwise leave the advertised
		# manager (and the LAN fallback below) to reach the peer.
		if (($tun->{'PORT_AHOY'} || 0) > 0) {
			$rm->{'port_dock'} = $tun->{'PORT_DOCK'};
			$rm->{'tunnel_manager'} = 'https://127.0.0.1:' . $tun->{'PORT_AHOY'};
			unless ($rm->{'manager_verified'}) {
				# Tailnet/LAN is first class: keep a direct route and leave the
				# live tunnel as the probe's fallback (peer_literal_addresses
				# lists the loopback last). Only a row with no direct literal
				# takes the loopback as its manager.
				my $live_manager = &subs::peer_live_manager($rm);
				if (defined $live_manager && length $live_manager && $live_manager ne ($rm->{'manager'} || '')) {
					$rm->{'manager'} = $live_manager;
					my ($mh) = &subs::peer_manager_host({ manager => $live_manager });
					$rm->{'ip'} = $mh if defined $mh && length $mh && &subs::peer_host_is_literal($mh);
					&subs::db_update('remote_machines', {
						manager => $live_manager,
					}, { uuid => $rm->{'uuid'} }) if $rm->{'uuid'};
				}
			}
		}
	}
	# If reaching the peer by its stored manager would loop back home (its name
	# resolves to 127.0.0.1 on this box, or the hub tunnel points at 127.0.0.1
	# while we are not the hub), use the LAN address it advertised instead. A
	# manager that just answered the signed presence probe is kept: the caller
	# has already proved it, and the advertised LAN address may be the dead one.
	my $lan = $rm->{'manager_verified'} ? undef : &subs::peer_lan_address($rm);
	if ($lan) {
		$rm->{'ip'} = $lan->{'ip'};
		$rm->{'manager'} = $lan->{'manager'};
		$rm->{'port'} = $lan->{'port'} || $rm->{'port'};
		$rm->{'vip'} = $lan->{'ip'};
	}
	# The tailnet is the route between networks. Now that the app keeps the
	# device's own DNS (CorpDNS=false), a peer's domain may not resolve away
	# from its own LAN; its advertised 100.64.x address is the stable path.
	# Use it only when the stored name does not resolve and no LAN address won.
	unless ($rm->{'manager_verified'}) {
		my $tailnet = &subs::tailnet_address($rm);
		if ($tailnet) {
			$rm->{'tailnet_ip'} = $tailnet;
			# A tailnet address is the peer's own door, so it takes the peer's own
			# entry port first; the dock fields are only what older rows still carry.
			my $port = $rm->{'port'} || $rm->{'dock_port'} || $rm->{'port_dock'} || 3000;
			$rm->{'tailnet_manager'} = 'https://' . $tailnet . ':' . $port . '/manager';
			my ($host) = ($rm->{'manager'} || '') =~ m{^https?://([^/:]+)};
			my $resolved = 0;
			if ($host) {
				require Socket;
				$resolved = 1 if $host =~ /^\d{1,3}(?:\.\d{1,3}){3}$/;
				$resolved = 1 if gethostbyname($host);
			}
			# The USB gadget (192.168.7.0/24, the image's usb-gadget profile) is a
			# cable route to one host, not the peer's address on the house. A row
			# that stored it must not keep dialling it from every other machine;
			# the tailnet is the stable route.
			my $gadget = (defined $host && $host =~ /^192\.168\.7\.\d{1,3}$/) ? 1 : 0;
			$resolved = 0 if $gadget;
			if (!$resolved && !$lan) {
				$rm->{'manager'} = $rm->{'tailnet_manager'};
				$rm->{'ip'} = $tailnet;
				$rm->{'vip'} = $tailnet;
				&subs::db_update('remote_machines', {
					ip => $tailnet,
					manager => $rm->{'tailnet_manager'},
				}, { uuid => $rm->{'uuid'} }) if $gadget && $rm->{'uuid'};
			}
		}
	}
	return $rm;
}

# ---- the tailnet: exit-node status and selection ---------------------------
# The remote_control panel's VPN button routes this machine's web traffic
# through a peer that offers an exit node, so sites see this device at that
# peer's address. A Linux peer drives its own tailscaled; the Android client
# answers through its own bridge instead (there is no tailscale binary or
# socket for the manager to call there).
sub tailnet_status {
	my $ttl = 3;
	our ($_TAILNET_STATUS, $_TAILNET_STATUS_AT);
	return $_TAILNET_STATUS if $_TAILNET_STATUS && ($_TAILNET_STATUS_AT || 0) > time() - $ttl;
	# The Android app runs its own embedded tailnet (libtailscale), not a
	# `tailscale` binary. It rewrites <filesDir>/tailnet/status.json atomically on
	# every status change. This tree's HOME is <filesDir>/home, so the file is one
	# level up. Only that exact canonical path is read (a symlinked directory or
	# file is rejected) and only the documented fields come back out - a key in
	# the file is never forwarded.
	{
		require Cwd;
		my $home = $ENV{'HOME'} || '';
		my $parent = length $home ? Cwd::abs_path($home . '/..') : undef;
		my $dir = defined $parent ? Cwd::abs_path($parent . '/tailnet') : undef;
		my $file = defined $dir ? Cwd::abs_path($dir . '/status.json') : undef;
		if (defined $file && defined $parent
			&& $dir eq $parent . '/tailnet' && $file eq $dir . '/status.json'
			&& -f $file && -r _) {
			my $raw = '';
			if (open my $fh, '<', $file) {
				binmode $fh;
				read($fh, $raw, 65536);
				close $fh;
			}
			my $data = length $raw ? eval { decode_json($raw) } : undef;
			if (ref $data eq 'HASH') {
				my $state = ref $data->{'state'} ? '' : (defined $data->{'state'} ? $data->{'state'} : '');
				$state =~ s/\s+/ /g;
				$state = substr($state, 0, 32);
				my $backend = ref $data->{'backend'} ? '' : (defined $data->{'backend'} ? $data->{'backend'} : '');
				$backend =~ s/\s+/ /g;
				$backend = substr($backend, 0, 64);
				my $attempts = (defined $data->{'attempts'} && !ref $data->{'attempts'}
					&& $data->{'attempts'} =~ /\A\d{1,9}\z/) ? 0 + $data->{'attempts'} : 0;
				my $at = (defined $data->{'at'} && !ref $data->{'at'}
					&& $data->{'at'} =~ /\A\d{1,16}\z/) ? 0 + $data->{'at'} : 0;
				my $app = {
					available => 1,
					source    => 'app',
					state     => $state,
					online    => ($data->{'online'} ? 1 : 0),
					has_key   => ($data->{'has_key'} ? 1 : 0),
					attempts  => $attempts,
					at        => $at,
					backend   => $backend,
					exit      => '',
					peers     => [],
				};
				$_TAILNET_STATUS = $app;
				$_TAILNET_STATUS_AT = time();
				return $app;
			}
		}
	}
	my $bin = $ENV{'TAILSCALE_BIN'} || 'tailscale';
	my $raw = `timeout 4 $bin status --json 2>/dev/null`;
	my $status = eval { decode_json($raw) } || {};
	my @peers;
	my $exit = '';
	foreach my $id ( keys %{ $status->{'Peer'} || {} } ) {
		my $p = $status->{'Peer'}->{$id} || {};
		# the tailnet is 100.64.0.0/10; skip the IPv6 line a peer also carries
		my ($ip) = grep { defined $_ && $_ =~ /^100\.(?:6[4-9]|[7-9]\d|1[01]\d|12[0-7])\./ } @{ $p->{'TailscaleIPs'} || [] };
		next unless $ip;
		push @peers, {
			ip => $ip,
			name => $p->{'HostName'} || $p->{'DNSName'} || $id,
			online => $p->{'Online'} ? 1 : 0,
			exit => $p->{'ExitNodeOption'} ? 1 : 0,
		};
		$exit = $ip if $p->{'ExitNode'};
	}
	my $available = (scalar(keys %{ $status->{'Peer'} || {} }) || ($status->{'BackendState'} // '') ne '') ? 1 : 0;
	my $result = { available => $available, exit => $exit, peers => \@peers };
	$_TAILNET_STATUS = $result;
	$_TAILNET_STATUS_AT = time();
	return $result;
}

sub tailnet_set_exit {
	my ($ip) = @_;
	$ip = '' unless defined $ip;
	if ($ip ne '' && $ip !~ /^[0-9a-fA-F:.]+$/) {
		return { ok => 0, error => 'not a tailnet address' };
	}
	if ($ip ne '') {
		my ($peer) = grep { $_->{'ip'} eq $ip && $_->{'exit'} } @{ &tailnet_status()->{'peers'} };
		return { ok => 0, error => 'that machine does not offer an exit node' } unless $peer;
	}
	my $bin = $ENV{'TAILSCALE_BIN'} || 'tailscale';
	my $cmd = $ip ne '' ? "$bin set --exit-node=$ip --exit-node-allow-lan-access" : "$bin set --exit-node=";
	my $out = `timeout 15 $cmd 2>&1`;
	my $rc = $? >> 8;
	our $_TAILNET_STATUS;
	undef $_TAILNET_STATUS;
	return { ok => ($rc == 0 ? 1 : 0), exit => $ip, error => ($rc == 0 ? undef : ($out || 'tailscale set failed')) };
}

# The app's embedded tailnet can lose its TUN while its status file still says
# "connected": the VpnService keeps running, but no 100.64/10 interface exists
# (or the one it lists cannot be reached from a peer), so peers cannot reach
# this machine. The app's own supervisor only acts on a status change (or a
# wake), so a lost TUN can sit for hours. This watches the app's report: a
# connected status with no local tailnet address - or one that a peer cannot
# dial back - asks the app to start the tunnel again through its exported wake
# receiver. On a computer there is no app status file, so tailnet_status
# answers from the CLI and the watch does nothing. A five-minute brake keeps a
# failed restart from hammering the app; the next scheduled turn tries again.
sub tailnet_watch {
	my ($opts) = @_;
	$opts ||= {};
	my $status = &tailnet_status();
	# Only the app's own report can say "connected" while its TUN is gone; the
	# CLI answer is read from the interface the kernel already has.
	unless (ref $status eq 'HASH' && ($status->{'source'} || '') eq 'app') {
		return { ok => 1, action => 'none', reason => 'no app tailnet' };
	}
	my $state = $status->{'state'} || '';
	return { ok => 1, action => 'none', reason => 'state ' . ($state ne '' ? $state : 'unknown') }
		unless $state eq 'connected';
	# The app used to report a stored "connected" while the Go backend answered
	# null and it held no key. That is a re-join, not a healthy tunnel: say so
	# instead of trusting the stored status, or the panel shows green and the
	# revive path never runs. A backend of Running (or its numeric 5) is the
	# only honest "connected".
	my $backend = $status->{'backend'} // '';
	my $backend_running = ($backend =~ /\A(?:Running|5)\z/i) ? 1 : 0;
	my $has_key = $status->{'has_key'} ? 1 : 0;
	if (!$has_key || !$backend_running) {
		my $reason = !$has_key ? 'connected but the app holds no key'
			: 'connected but the backend is ' . ($backend ne '' ? $backend : 'not answering');
		eval { &subs::log_writer('tailnet watch: ' . $reason . '; a re-join is needed') };
		return { ok => 1, action => 'needs_key', reason => $reason };
	}
	# A tailnet address is only a live tunnel if it sits on a tun interface AND
	# the tailnet stack accepts a connection there. A connected app can be left
	# holding a stale TUN: the kernel drops the interface, the app still reports
	# "connected" and its 100.64 address, so this machine can dial out while no
	# peer can dial in (the tablet, 2026-12-04: tun0 stale, tun1 created only on a
	# revive, status.json still "connected"). The address alone, the old test,
	# missed exactly that shape. The self-connection goes through the app's engine,
	# so a wedged engine refuses it and the app is asked to start the tunnel again.
	my $net = eval { &network_interface_reporter() } || {};
	my ($tail_ip, $tail_nic);
	foreach my $nic ( sort keys %{$net} ) {
		my $ip = ref $net->{$nic} eq 'HASH' ? ($net->{$nic}->{'ip'} // '') : '';
		next unless $ip =~ /^100\.(?:6[4-9]|[7-9]\d|1[01]\d|12[0-7])\./;
		$tail_ip = $ip;
		$tail_nic = $nic;
		last;
	}
	my $on_tun = (defined $tail_nic && $tail_nic =~ /^tun/) ? 1 : 0;
	my $port = (defined $ENV{'PORT_AHOY'} && $ENV{'PORT_AHOY'} =~ /^\d+$/) ? 0 + $ENV{'PORT_AHOY'} : 45545;
	my $now = (defined $opts->{'now'} && $opts->{'now'} =~ /^\d+$/) ? 0 + $opts->{'now'} : &rightNow();
	my $reachable = 0;
	if ($on_tun) {
		my $probe = ref $opts->{'probe'} eq 'CODE' ? $opts->{'probe'} : sub {
			my ($ip, $port) = @_;
			require IO::Socket::INET;
			my $sock = eval {
				IO::Socket::INET->new(
					PeerAddr => $ip, PeerPort => $port,
					Proto => 'tcp', Timeout => 2,
				);
			};
			return $sock ? 1 : 0;
		};
		$reachable = $probe->($tail_ip, $port) ? 1 : 0;
	}
	# A self-connection is not proof: the app's engine can answer its own
	# address while no peer can dial in (the phone, 2026-12-07 - after a
	# tailscale update its TUN accepted the device's own connection but
	# nothing arrived from a peer). When the self-probe passes, ask a peer to
	# dial the tailnet address back. A healthy answer, or the inability of any
	# peer to answer (an older build), is kept for ten minutes; a 0 is
	# re-checked on the next tick so a recovered tunnel is noticed at once (the
	# five-minute `last` brake keeps the restart itself from being asked every
	# tick).
	my $peer_said;
	if ($on_tun && $reachable) {
		my $reach = ref $opts->{'peer_reach'} eq 'CODE' ? $opts->{'peer_reach'} : \&tailnet_peer_reach;
		my $memo = &cache_get({ app => '__president', context => 'tailnet_watch', subcontext => 'peer_reach' });
		my $memo_reach = (ref $memo eq 'HASH' && ($memo->{'at'} || 0) > $now - 10 * 60 * 1000)
			? ($memo->{'reach'} // '') : '';
		if ($memo_reach eq '1') {
			$peer_said = 1;
		}
		elsif ($memo_reach eq '-1') {
			# No peer could say: keep the old answer, and do not ask again yet.
		}
		else {
			$peer_said = $reach->($tail_ip, $port);
			&cache_set({ app => '__president', context => 'tailnet_watch', subcontext => 'peer_reach', warranty => '+1d' },
				{ reach => (defined $peer_said ? ($peer_said ? 1 : 0) : -1), at => $now });
		}
	}
	return { ok => 1, action => 'none', reason => 'tailnet address reachable from a peer' }
		if $on_tun && $reachable && (!defined $peer_said || $peer_said);
	my $last = &cache_get({ app => '__president', context => 'tailnet_watch', subcontext => 'last' }) || 0;
	$last = 0 unless $last =~ /^\d+$/;
	return { ok => 1, action => 'throttled', reason => 'asked within five minutes' }
		if $last && $now - $last < 5 * 60 * 1000;
	&cache_set({ app => '__president', context => 'tailnet_watch', subcontext => 'last', warranty => '+1d' }, $now);
	my $notify = ref $opts->{'notify'} eq 'CODE' ? $opts->{'notify'} : \&tailnet_notify_app;
	my $sent = $notify->(&app_action('JAWN_TAILNET')) ? 1 : 0;
	my $reason = !defined $tail_ip ? 'connected with no tailnet address'
		: (!$on_tun ? 'tailnet address is not on a tun interface'
		: (defined $peer_said ? 'connected but no peer can reach the tailnet address'
		: 'connected but the tailnet address does not accept a connection'));
	return { ok => 1, action => 'revive', sent => $sent, reason => $reason };
}

# Ask the Android app to start its embedded tailnet. The receiver is the app's
# exported door (the VpnService itself is not exported), and `am` runs the
# broadcast in the app's own process, where the start is permitted.
sub tailnet_notify_app {
	my ($action) = @_;
	$action ||= &app_action('JAWN_TAILNET');
	my $component = &app_component('JawnWakeReceiver');
	return 0 unless defined $component && length $component;
	return 0 unless -x '/system/bin/am';
	my $rc = system('/system/bin/am', 'broadcast', '-a', $action, '-n', $component);
	return $rc == 0 ? 1 : 0;
}

# Open a TCP connection to a tailnet address, the way a peer would. The app's
# self-connection goes through its own engine and can succeed on a TUN that no
# peer can reach; only a connection from outside proves the address is live.
sub tailnet_reach_probe {
	my ($ip, $port) = @_;
	$port = 45545 unless defined $port && $port =~ /^\d+$/;
	require IO::Socket::INET;
	my $sock = eval {
		IO::Socket::INET->new(
			PeerAddr => $ip, PeerPort => $port,
			Proto => 'tcp', Timeout => 2,
		);
	};
	return $sock ? 1 : 0;
}

# Ask a peer to dial this machine's tailnet address back and say whether it
# answered. A phone whose TUN is stale can still reach its peers (so its own
# calls work) while they cannot reach it; the peer's answer is the inbound
# proof this machine cannot take for itself. Returns 1 reachable, 0 not, or
# undef when no peer can say (none is active, or every peer predates the probe
# and answers without reach_tailnet). Only a 100.64/10 address is reported on,
# so a damaged row cannot redirect the question.
sub tailnet_peer_reach {
	my ($ip, $port) = @_;
	return undef unless defined $ip
		&& $ip =~ /^100\.(?:6[4-9]|[7-9]\d|1[01]\d|12[0-7])\.\d{1,3}\.\d{1,3}$/;
	$port = 45545 unless defined $port && $port =~ /^\d+$/;
	my $me = &subs::signatorial_designer() || '';
	return undef unless length $me;
	my $tries = 0;
	foreach my $rm ( @{ &subs::db_select('remote_machines')->hashes || [] } ) {
		next unless (($rm->{'connection'} || '') eq 'active');
		next if (($rm->{'signatorial'} || '') eq $me);
		next unless length($rm->{'manager'} || '');
		last if $tries >= 2;
		$tries++;
		my ($ua, $p) = &subs::peer_useragent($rm);
		next unless $ua && ref $p eq 'HASH' && length($p->{'manager'} || '');
		my $url = $p->{'manager'} . '/manager/health?signatorial=' . $me . '&probe=yes';
		my $res = eval { $ua->connect_timeout(4)->inactivity_timeout(8)->request_timeout(10)->get($url)->result };
		my $h = ($res && eval { $res->is_success }) ? eval { decode_json($res->body) } : undef;
		next unless ref $h eq 'HASH' && exists $h->{'reach_tailnet'};
		my $reach = $h->{'reach_tailnet'};
		next unless defined $reach && !ref $reach && $reach =~ /^-?\d+$/;
		return 1 if $reach == 1;
		return 0 if $reach == 0;
		# -1 (no address the peer can use) is not a verdict; keep looking.
	}
	return undef;
}

# The tailnet address a roster row advertises, from its own network map first
# (a peer's ip column is often the LAN address) and its ip column second.
# The name this machine calls itself on. It is the configured domain with its
# first label replaced by `local` (oldtop.jonathanferwerda.com reads as
# local.jonathanferwerda.com), which the house's DNS points at 127.0.0.1: the
# router does it on the home LAN and Headscale carries the same record for the
# tailnet. The URL keeps the wildcard certificate, while the bytes never leave
# the device - so the manager opens without a VPN and without a round trip to
# another machine. `local_domain` in config.json overrides the derivation.
sub local_domain {
	my $config = eval { &config_reader() } || {};
	my $explicit = $config->{'local_domain'} || '';
	$explicit =~ s/^\s+|\s+$//g;
	return $explicit if $explicit ne '';
	# The name this machine answers on is the honest answer, and it is the one
	# the wildcard covers. A house with no per-device name keeps the older
	# local.<domain> convention.
	my $host = &public_host();
	return $host if length $host;
	my $domain = $config->{'domain'} || '';
	$domain =~ s/^\s+|\s+$//g;
	if ($domain eq '' || $domain =~ /^(?:127\.|localhost$|\[?::1\]?)$/i) {
		my $house = &house_domain();
		return length $house ? 'local.' . $house : '';
	}
	my @labels = split /\./, $domain;
	return $domain if scalar @labels < 2;
	shift @labels;
	return 'local.' . join '.', @labels;
}

1;
