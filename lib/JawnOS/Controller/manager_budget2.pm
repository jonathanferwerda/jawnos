package Manager;

# manager_budget2: route actions moved out of Manager.pl, one sub per route so a
# route can be read and changed without opening the whole file. The package
# is still Manager, so unqualified calls to its helpers and its package
# state work exactly as they did in the single file.
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'uninitialized';
no warnings 'once';

use strict;
use warnings ;#'uninitialized';
use Mojo::Promise;
use Mojo::UserAgent;
use Time::Local;
use Time::Piece;
use Time::Duration;
use Date::Parse;
use Clone qw(clone);
use Mojolicious::Static;
use Mojo::Log;
use Mojo::Transaction::WebSocket;
use Mojo::Parameters;
use Mojo::DOM;
use Mojo::URL;
use Mojo::JSON qw(decode_json encode_json);
use URI::Encode qw(uri_encode uri_decode);
use List::Util qw(shuffle);
use Data::Dumper;
use Mojo::Util qw/md5_sum html_unescape xml_escape term_escape quote unquote secure_compare url_escape url_unescape network_contains punycode_decode punycode_encode b64_decode b64_encode/;
use File::Find;
use File::Slurp;
use File::Type;
use File::Copy;
use POSIX ();
use Fcntl qw(:flock O_CREAT O_EXCL O_WRONLY);
use Number::Format qw/:subs/;
use SQL::Abstract;
use Mojo::SQLite;
use Mojo::IOLoop;

use Mojolicious::Sessions;
use Mojo::Server::Daemon;
use Mojolicious::Renderer;
use Crypt::Simple;
use CryptX;
use HTML::Strip;
use HTML::Parser;
use Data::UUID;
use Storable;
use Math::Trig qw(cartesian_to_spherical spherical_to_cartesian great_circle_distance rad2deg deg2rad great_circle_bearing great_circle_direction great_circle_destination);
use MIME::Base64;
use Sereal::Encoder qw(encode_sereal SRL_SNAPPY SRL_ZSTD);
use Sereal::Decoder qw(decode_sereal);
use Minion;

use IPC::Open2 qw(open2);

our ($APP, $ws_live_window, $encoder, $decoder, $tuuid, $thread_uuid, $universal_splitter, $database, $sql, $remote_input_clipboard, $config_file, $config, $logfile, $log, $environment, $random_caching_string, $duty_file, $main_process, $device, $user_agent, %time_machine_guide_cache, @media_unlock_apps, %help_search_tables, %media_type_for_ext, %file_relay_down, @appointments, @results, %market_payment_family, @manager_bundle_files, $manager_bundle_cache, $js_minifier, %app_release_sha, %folders_desk_not_app, $jg_body, $remote_input_geometry_at, $remote_input_geometry_cache, %remote_input_ua, %remote_input_ws, %remote_input_rm, %remote_input_ws_failed, $public_ip_memo, $coding_protocols, $coding_protocols_mtime, $app_schema_done, $fingerprint_checked_at, $fingerprint_ok, %padlock_time_memo, %credential_browser_app, %app_gate_shadow_seen, $ws_server, %mailws_untrusted_rate);

# POST /manager/budget/payable/add
sub action_22114 {
	my $c = shift;
	my $app = &subs::unformat_name($c->param('app'));
	my $vendor = &subs::unformat_name($c->param('vendor'));
	my $item = &subs::unformat_name($c->param('item'));
	my $total = &payable_amount($c->param('total'));
	my $tax = &payable_amount($c->param('tax'));
	$tax = 0 if $tax < 0;
	$tax = $total if $tax > $total && $total > 0;
	$app = $vendor unless length $app;
	$app = 'unknown' unless length $app;
	if ($total <= 0) { return $c->render(json => { error => &subs::ui('A bill needs an amount.') }); }
	my $date = $c->param('date');
	my $timestamp = length($date || '') ? (str2time($date) || 0) * 1000 : &subs::rightNow();
	$timestamp = &subs::rightNow() unless $timestamp;
	my $currency = $c->param('currency') || &subs::setting_grabber({ app => $app, setting => 'currency' });
	my $repeat = $c->param('repeat') || 'once';
	# The same reader the appointment schedule uses: a compact interval stays on
	# the fast path, and a phrase in words is read by the Guide. A phrase that
	# cannot be read yet leaves a pending row; the bill is still recorded and the
	# Associate finishes the repeats after its question is answered.
	my $result = &subs::schedule_from_text($repeat, $timestamp, kind => 'bill', max => 366);
	my $pending;
	if ($result->{'ask'}) {
		$pending = {
			kind => 'bill', app => $app, vendor => $vendor, item => $item,
			amount => $total, tax => $tax, currency => $currency,
			start => $timestamp, text => $repeat, created => &subs::rightNow()
		};
		$pending->{'token'} = &subs::random_string_creator(24);
	}
	elsif (($result->{'source'} || '') eq 'interval' && scalar @{ $result->{'dates'} || [] }) {
		# a compact repeat keeps its rule, so a long-running schedule needs no
		# list of dates and a monthly bill keeps its anchor day
		my $list = &payable_schedules();
		push @{$list}, {
			uuid => &subs::random_string_creator(20), app => $app, vendor => $vendor, item => $item,
			amount => $total, tax => $tax, currency => $currency,
			every => $result->{'every'}, anchor_day => (localtime(int($timestamp / 1000)))[3],
			until => $result->{'until'}, next => $timestamp, active => 'on'
		};
		&payable_schedules_save($list);
		my $made = &payable_schedule_run();
		&subs::budget_live_push($app);
		return $c->render(json => { ok => 1, scheduled => 1, made => $made, payables => &accounting_payables(&subs::rightNow()) });
	}
	elsif (($result->{'source'} || '') eq 'guide' && scalar @{ $result->{'dates'} || [] }) {
		# a phrase's dates are already worked out; the first bill is the date
		# typed beside the rate, and the rest follow it
		my @dates = ($timestamp, @{ $result->{'dates'} });
		my $list = &payable_schedules();
		push @{$list}, {
			uuid => &subs::random_string_creator(20), app => $app, vendor => $vendor, item => $item,
			amount => $total, tax => $tax, currency => $currency,
			dates => \@dates, next => $timestamp, active => 'on'
		};
		&payable_schedules_save($list);
		my $made = &payable_schedule_run();
		&subs::budget_live_push($app);
		return $c->render(json => { ok => 1, scheduled => 1, made => $made, payables => &accounting_payables(&subs::rightNow()) });
	}
	my $uuid = &subs::random_string_creator(40);
	&subs::db_insert('warehouse', {
		kind => 'money',
		type => 'transaction',
		movement => 'payable',
		account => 'accounts_payable',
		app => $app,
		vendor => $vendor,
		item => $item,
		amount => $total,
		tax => $tax,
		total => $total,
		currency => $currency,
		uuid => $uuid,
		timestamp => $timestamp,
		server_time => &subs::rightNow()
	});
	my $response = { ok => 1, uuid => $uuid, payables => &accounting_payables(&subs::rightNow()) };
	&subs::budget_live_push($app);
	if ($pending) {
		&subs::pending_schedule_add($pending);
		$response->{'one_off'} = 1;
		$response->{'token'} = $pending->{'token'};
		$response->{'ask'} = 'I recorded the bill, but I could not read the repeat "' . $repeat . '": '
			. $result->{'ask'} . ' Ask me what you need, then call schedule with token "'
			. $pending->{'token'} . '" and the full schedule text.';
	}
	$c->render(json => $response);
}

# POST /manager/budget/payable/settle
# Settle an open bill or advance. With a uuid it pays that exact row; without
# one it keeps the voice's "pay the hydro bill" path, which reads the same open
# payables the Payables table draws and takes the oldest open bill for that
# vendor. Either way it writes the same payment row the Pay button writes. An
# amount may narrow the payment; without one the whole open balance is paid.
sub action_22115 {
	my $c = shift;
	my $uuid = $c->param('uuid');
	$uuid = '' unless defined $uuid;
	my $account = &subs::unformat_name($c->param('account'));
	my ($bill, $open);
	if (length $uuid) {
		$bill = &subs::db_query("select * from warehouse where kind='money' and movement in ('payable','advance') and uuid=? limit 1", $uuid)->hashes->[0];
		return $c->render(json => { error => &subs::ui('That bill was not found.') }) unless $bill;
		return $c->render(json => { error => &subs::ui('Choose an account to pay from.') }) unless length $account;
		my $paid = &subs::db_query("select coalesce(sum(abs(cast(total as real))),0) as s from warehouse where kind='money' and movement='payment' and source_uuid=?", $uuid)->hashes->[0];
		my $paid_so_far = ($paid->{'s'} || 0) + 0;
		$open = abs(($bill->{'total'} || 0) + 0) - $paid_so_far;
		return $c->render(json => { error => &subs::ui('That bill is already paid.') }) if $open <= 0.005;
	}
	else {
		my $vendor = &subs::unformat_name($c->param('vendor'));
		return $c->render(json => { error => &subs::ui('Which bill should I pay?') }) unless length $vendor;
		my $payables = &accounting_payables(&subs::rightNow());
		my @match;
		foreach my $row ( @{ $payables->{'rows'} || [] } ) {
			next unless ref $row eq 'HASH';
			my $rv = lc($row->{'vendor'} // '');
			next unless length $rv;
			push @match, $row if $rv eq $vendor || index($rv, $vendor) >= 0 || index($vendor, $rv) >= 0;
		}
		return $c->render(json => { error => &subs::ui('I could not find an open ' . &subs::format_name($vendor) . ' bill.') })
			unless @match;
		$bill = $match[0];
		$open = $bill->{'balance'};
		unless (length $account) {
			my $row = &subs::db_query("select distinct(app) from settings where setting in ('pos','mab') and value = 'account' order by app limit 1")->hashes->[0];
			$account = $row->{'app'} if $row && defined $row->{'app'};
		}
		return $c->render(json => { error => &subs::ui('Choose an account to pay from.') }) unless length $account;
	}
	my $amount = &payable_amount($c->param('amount'));
	$amount = $open if $amount <= 0;
	$amount = $open if $amount > $open;
	return $c->render(json => { error => &subs::ui('That bill is already paid.') }) unless $amount > 0.004;
	my $date = $c->param('date');
	my $timestamp = length($date || '') ? (str2time($date) || 0) * 1000 : &subs::rightNow();
	$timestamp = &subs::rightNow() unless $timestamp;
	my $payment_uuid = &subs::random_string_creator(40);
	&subs::db_insert('warehouse', {
		kind => 'money', type => 'transaction', movement => 'payment',
		account => $account, app => ($bill->{'app'} || 'unknown'),
		vendor => ($bill->{'vendor'} || ''), item => ($bill->{'item'} || ''),
		amount => $amount * -1, total => $amount * -1,
		currency => ($bill->{'currency'} || &subs::setting_grabber({ app => $account, setting => 'currency' })),
		source_uuid => $bill->{'uuid'}, uuid => $payment_uuid,
		timestamp => $timestamp, server_time => &subs::rightNow(),
	});
	&subs::budget_live_push($bill->{'app'} || '');
	$c->render(json => {
		ok => 1, uuid => $bill->{'uuid'}, bill_uuid => $bill->{'uuid'}, payment_uuid => $payment_uuid,
		vendor => $bill->{'vendor'}, item => $bill->{'item'}, amount => $amount, account => $account,
		payables => &accounting_payables(&subs::rightNow()),
		balance => &bank_ledger_balance($account, &subs::rightNow()),
	});
}

# POST /manager/budget/payable/pay
sub action_22201 {
	my $c = shift;
	my $uuid = $c->param('uuid');
	my $account = $c->param('account');
	my $bill = &subs::db_query("select * from warehouse where kind='money' and movement in ('payable','advance') and uuid=? limit 1", $uuid)->hashes->[0];
	return $c->render(json => { error => &subs::ui('That bill was not found.') }) unless $bill;
	return $c->render(json => { error => &subs::ui('Choose an account to pay from.') }) unless $account && length $account;
	my $paid = &subs::db_query("select coalesce(sum(abs(cast(total as real))),0) as s from warehouse where kind='money' and movement='payment' and source_uuid=?", $uuid)->hashes->[0];
	my $paid_so_far = ($paid->{'s'} || 0) + 0;
	my $open = abs(($bill->{'total'} || 0) + 0) - $paid_so_far;
	return $c->render(json => { error => &subs::ui('That bill is already paid.') }) if $open <= 0.005;
	my $amount = &payable_amount($c->param('amount'));
	$amount = $open if $amount <= 0;
	$amount = $open if $amount > $open;
	my $date = $c->param('date');
	my $timestamp = length($date || '') ? (str2time($date) || 0) * 1000 : &subs::rightNow();
	$timestamp = &subs::rightNow() unless $timestamp;
	my $payment_uuid = &subs::random_string_creator(40);
	&subs::db_insert('warehouse', {
		kind => 'money',
		type => 'transaction',
		movement => 'payment',
		account => $account,
		app => ($bill->{'app'} || 'unknown'),
		vendor => ($bill->{'vendor'} || ''),
		item => ($bill->{'item'} || ''),
		amount => $amount * -1,
		total => $amount * -1,
		currency => ($bill->{'currency'} || &subs::setting_grabber({ app => $account, setting => 'currency' })),
		source_uuid => $uuid,
		uuid => $payment_uuid,
		timestamp => $timestamp,
		server_time => &subs::rightNow()
	});
	&subs::budget_live_push($bill->{'app'} || '');
	$c->render(json => { ok => 1, bill_uuid => $uuid, payment_uuid => $payment_uuid, payables => &accounting_payables(&subs::rightNow()), balance => &bank_ledger_balance($account, &subs::rightNow()) });
}

# POST /manager/budget/payable/delete
sub action_22236 {
	my $c = shift;
	my $uuid = $c->param('uuid');
	return $c->render(json => { error => &subs::ui('That bill was not found.') }) unless $uuid && length $uuid;
	my $bill = &subs::db_query("select * from warehouse where kind='money' and movement in ('payable','advance') and uuid=? limit 1", $uuid)->hashes->[0];
	if ($bill && ($bill->{'movement'} // '') eq 'advance') {
		&subs::db_query("delete from warehouse where kind='money' and movement='payment' and source_uuid=?", $uuid);
		&delete_app($bill->{'app'}, $uuid, $bill->{'server_time'}, 'advance deleted');
		$c->render(json => { ok => 1, payables => &accounting_payables(&subs::rightNow()) });
		return;
	}
	# undoing a bill a notification made is also a decision that the notification
	# was not a bill, or the next read would book it again
	&payable_dismiss_add($bill->{'source_uuid'}) if $bill && substr($uuid,0,5) eq 'note-';
	&subs::db_query("delete from warehouse where kind='money' and movement='payment' and source_uuid=?", $uuid);
	&subs::db_query("delete from warehouse where kind='money' and movement='payable' and uuid=?", $uuid);
	&subs::budget_live_push('');
	$c->render(json => { ok => 1, payables => &accounting_payables(&subs::rightNow()) });
}

# POST /manager/budget/payable/schedule/delete
sub action_22249 {
	my $c = shift;
	my $uuid = $c->param('uuid');
	my $list = &payable_schedules();
	@{$list} = grep { ($_->{'uuid'} || '') ne $uuid } @{$list};
	&payable_schedules_save($list);
	&subs::budget_live_push('');
	$c->render(json => { ok => 1, schedules => &payable_schedules() });
}

# POST /manager/budget/payable/schedule/toggle
sub action_22257 {
	my $c = shift;
	my $uuid = $c->param('uuid');
	my $list = &payable_schedules();
	foreach my $s ( @{$list} ) {
		next unless ($s->{'uuid'} || '') eq $uuid;
		$s->{'active'} = (($s->{'active'} || 'on') eq 'off') ? 'on' : 'off';
	}
	&payable_schedules_save($list);
	&subs::budget_live_push('');
	$c->render(json => { ok => 1, schedules => &payable_schedules() });
}

# GET /manager/budget/current_information
sub action_22269 {
	my $c = shift;
	my $app = $c->param('app');
	my $timestamp = $c->param('timestamp');
	my $circumstance = $c->param('circumstance');

	my $ci = &budget_current_information($app,$circumstance,$timestamp);

	$c->render(text => $ci->{'template'});
}

# GET /manager/budget/autocalc
sub action_22542 {
	my $c = shift;
	my $app = $c->param('app');
	my $timestamp = $c->param('timestamp');
	my $circumstance = $c->param('circumstance');
	&subs::cache_delete({ app => $app, context => 'autocalc', subcontext => $circumstance });
	&subs::cache_delete({ app => $app, context => 'budget', subcontext => $circumstance });
	my $returner = &budget_autocalc({
		app => $app,
		circumstance => $circumstance,
	});
	$c->render(json => $returner );
}

# The period names a money read accepts, mapped to the one father_time knows.
# day/week/month and the bare year keep their old meaning (year is a rolling
# year). The explicit names settle what "year" never did: this_year is the
# current calendar year to now, last_year is the previous calendar year, and
# trailing_year is the last 365 days. An unknown name returns undef so the
# caller can refuse it by name instead of reading the wrong window.
my %BUDGET_PERIOD_ALIAS = (
	day => 'day', week => 'week', month => 'month', year => 'year',
	this_year => 'this_year', calendar_year => 'this_year', current_year => 'this_year',
	last_year => 'last_year', previous_year => 'last_year',
	trailing_year => 'trailing_year', past_year => 'trailing_year',
	last_12_months => 'trailing_year', last_twelve_months => 'trailing_year',
);

sub _budget_period_name {
	my ($period) = @_;
	my $name = lc(defined $period ? "$period" : '');
	$name =~ s/^\s+|\s+$//g;
	$name =~ s/[\s-]+/_/g;
	return $BUDGET_PERIOD_ALIAS{$name};
}

# GET /manager/budget/spend_summary
# The spend voice was missing: a total over one period, optionally at one
# vendor or in one app. It reads the same money ledger the spend route writes
# and the budget statements read, so an expense recorded on the screen is
# counted here.
sub action_22561 {
	my $c = shift;
	my $raw_period = lc($c->param('period') // '');
	$raw_period =~ s/^\s+|\s+$//g;
	$raw_period = 'month' unless length $raw_period;
	# A period this route cannot measure is refused by name, not silently
	# treated as a month: "this month" was a wrong total for "last year".
	my $period = _budget_period_name($raw_period);
	unless (defined $period) {
		$c->render(json => {
			ok => 0,
			error => 'I do not know the period "' . $raw_period
				. '"; use this_year, last_year, trailing_year, day, week, month or year',
		});
		return;
	}
	my $now = $c->param('timestamp') || &subs::rightNow();
	my ($start, $end) = &subs::father_time({ scope => $period, ts => 'this', timestamp => $now });
	my $vendor = $c->param('vendor') // '';
	$vendor =~ s/^\s+|\s+$//g;
	# The ledger files each money row under the app that carries its category, so
	# "groceries" is an app filter, not a vendor one.
	my $app = &subs::unformat_name($c->param('app') // '');
	# A vendor is stored in its key form, so "Walmart" and "wal-mart" are one
	# shop: compare the letters and numbers only. A vendor with neither would
	# empty its key and match every row, so it is refused by name instead of
	# silently totalling the whole ledger.
	my $vendor_key = lc $vendor;
	$vendor_key =~ s/[^[:alnum:]]//g;
	if (length $vendor && !length $vendor_key) {
		$c->render(json => {
			ok => 0,
			error => 'I cannot tell which vendor "' . $vendor
				. '" names; give its letters or numbers',
		});
		return;
	}
	my $sql = "select coalesce(sum(abs(cast(total as real))),0) as total, count(*) as count from warehouse where kind='money' and type='transaction' and movement='expense' and cast(timestamp as integer) >= cast(? as integer) and cast(timestamp as integer) <= cast(? as integer)";
	my @binds = ($start, $end);
	if (length $vendor_key) {
		$sql .= " and replace(replace(replace(lower(vendor),'-',''),'_',''),' ','') = ?";
		push @binds, $vendor_key;
	}
	if (length $app) {
		$sql .= " and lower(app) = lower(?)";
		push @binds, $app;
	}
	my $row = &subs::db_query($sql, @binds)->hashes->[0] || {};
	$c->render(json => {
		ok => 1,
		period => $period,
		start => $start,
		end => $end,
		vendor => $vendor,
		app => $app,
		total => ($row->{'total'} || 0) + 0,
		count => ($row->{'count'} || 0) + 0,
	});
}

# GET /manager/budget/payments
# What was paid out in a period, optionally to one vendor. A settled bill writes
# a warehouse row with movement='payment'; the spend summary reads the expense
# side, so this is the same ledger with the other movement.
sub action_22610 {
	my $c = shift;
	my $period = _budget_period_name($c->param('period') // 'month') || 'month';
	my $now = $c->param('timestamp') || &subs::rightNow();
	my ($start, $end) = &subs::father_time({ scope => $period, ts => 'this', timestamp => $now });
	my $vendor = $c->param('vendor') // '';
	# The payable's vendor is copied onto its payments, so the same key form the
	# spend summary uses matches "Walmart" to "wal-mart" here too.
	my $vendor_key = lc $vendor;
	$vendor_key =~ s/[^[:alnum:]]//g;
	my $sql = "select coalesce(sum(abs(cast(total as real))),0) as total, count(*) as count from warehouse where kind='money' and type='transaction' and movement='payment' and cast(timestamp as integer) >= cast(? as integer) and cast(timestamp as integer) <= cast(? as integer)";
	my @binds = ($start, $end);
	if (length $vendor_key) {
		$sql .= " and replace(replace(replace(lower(vendor),'-',''),'_',''),' ','') = ?";
		push @binds, $vendor_key;
	}
	my $row = &subs::db_query($sql, @binds)->hashes->[0] || {};
	$c->render(json => {
		ok => 1,
		period => $period,
		start => $start,
		end => $end,
		vendor => $vendor,
		total => ($row->{'total'} || 0) + 0,
		count => ($row->{'count'} || 0) + 0,
	});
}

# GET /manager/budget/biggest_expense
# The largest single expense of a period, read from the same money ledger the
# spend summary totals. The amount is the ledger's signed total made positive,
# so a refund and a purchase are compared by what actually left.
sub action_22592 {
	my $c = shift;
	my $period = _budget_period_name($c->param('period') // 'month') || 'month';
	my $now = $c->param('timestamp') || &subs::rightNow();
	my ($start, $end) = &subs::father_time({ scope => $period, ts => 'this', timestamp => $now });
	my $row = &subs::db_query("select vendor, item, abs(cast(total as real)) as amount, timestamp from warehouse where kind='money' and type='transaction' and movement='expense' and cast(timestamp as integer) >= cast(? as integer) and cast(timestamp as integer) <= cast(? as integer) order by abs(cast(total as real)) desc, cast(timestamp as integer) desc limit 1", $start, $end)->hashes->[0];
	$c->render(json => {
		ok => 1,
		period => $period,
		start => $start,
		end => $end,
		has => $row ? 1 : 0,
		amount => $row ? ($row->{'amount'} || 0) + 0 : 0,
		vendor => $row ? ($row->{'vendor'} // '') : '',
		item => $row ? ($row->{'item'} // '') : '',
		timestamp => $row ? ($row->{'timestamp'} || 0) + 0 : 0,
	});
}

# GET /manager/budget/bills_due
# The open payables at this moment. accounting_payables() already raises the
# schedules that have come due and nets the payments against each bill, so the
# answer is the same set Payables shows. An empty set is an answer, not an
# error: there is nothing to pay.
sub action_22579 {
	my $c = shift;
	my $now = $c->param('timestamp') || &subs::rightNow();
	my $payables = &accounting_payables($now);
	$c->render(json => {
		ok => 1,
		count => $payables->{'count'} + 0,
		total => $payables->{'total'} + 0,
		rows => $payables->{'rows'},
	});
}


# GET /manager/budget/remaining
#
# What is left of one named budget. The word is the app whose budget setting is
# read; the figure is the target less what the budget calculator says is spent,
# the same reading the app's own budget light shows.
sub action_58315 {
	my $c = shift;
	$c->render(json => &subs::life_budget_remaining($c->param('budget')));
}

# GET /manager/budget/rent_due
#
# The next rent bill: the payable schedule whose vendor or item names rent, and
# the due date the schedule run has already worked out.
sub action_58316 {
	my $c = shift;
	$c->render(json => &subs::life_rent_due());
}

1;
