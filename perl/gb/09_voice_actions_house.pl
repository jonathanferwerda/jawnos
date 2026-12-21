package gb;
use strict;
use warnings;
no warnings 'once';

# The house-side actions voice was missing: the clock's alarms and timers, the
# task checklist, money in and out, bills and runway, the warehouse shelf and an
# app's inventory. Same shape as perl/gb/03_engines_and_tools.pl: an app whose
# help topic names it, a "do" the model may pick, a real route that answers
# JSON, the exact parameters that route reads, and a speech sub that reads only
# that JSON. A write carries a confirm, because the bridge proposes it before
# anything runs.
#
# Every route below returns JSON today. The clock's read (clock/timers) is
# already in 03, so it is not repeated. The clock's alarm route creates a new
# alarm on `action=add` and edits an existing one by its uuid on `action=save`;
# a single bridge call cannot chain the two, so the parameters expose both.
# Accounting owns the money routes: the transactions live under an app's own
# window, and the budget topic (app key `budget`) is the app-scoped home voice
# can name. Budget's /manager/budget/current_information renders text, so it is
# deliberately absent; the runway and account views below read the same main
# route, which answers JSON.

# How a money read says the window it actually used. The routes canonicalize the
# period (this_year, last_year, trailing_year, day, week, month, year); the bare
# year is the legacy rolling window. An unknown value keeps the old "this month".
sub _gb_money_when {
	my ($period) = @_;
	my $name = lc(defined $period ? "$period" : '');
	$name =~ s/^\s+|\s+$//g;
	return 'today' if $name eq 'day';
	return 'this week' if $name eq 'week';
	return 'this month' if $name eq 'month';
	return 'this year' if $name eq 'this_year' || $name eq 'calendar_year' || $name eq 'current_year';
	return 'last year' if $name eq 'last_year' || $name eq 'previous_year';
	return 'the last 12 months' if $name eq 'trailing_year' || $name eq 'past_year'
		|| $name eq 'last_12_months' || $name eq 'last_twelve_months';
	return 'the last year' if $name eq 'year';
	return 'this month';
}

# A spoken temperature: a whole number reads plainly and a fractional reading
# keeps one decimal. The Weather app draws a bare degree sign, so the sentence
# says "degrees" rather than inventing a unit the provider did not name.
sub _gb_weather_degrees {
	my ($v) = @_;
	return '' unless defined $v && "$v" =~ /^\s*-?\d+(?:\.\d+)?\s*$/;
	my $n = 0 + $v;
	my $text = ($n == int($n)) ? int($n) : sprintf('%.1f', $n);
	return $text . ' degrees';
}

push @gb::app_actions_fallback, (

	# ---- Clock -----------------------------------------------------------
	{
		app => 'clock', do => 'alarm', kind => 'write',
		method => 'post', route => '/manager/clock/alarm',
		params => {
			action => 'add a new alarm, or delete, toggle, save, snooze, dismiss, skip or stop_all an existing one (required)',
			uuid => 'the alarm to change, from the clock state (save, delete, toggle, snooze, dismiss, skip)',
			hour => 'the hour of the day, 0 to 23 (save)',
			minute => 'the minute, 0 to 59 (save)',
			days => 'the days it repeats, comma separated (save)',
			date => 'the one-off day the alarm fires, YYYY-MM-DD in the house zone (add, save)',
			at => 'the exact moment a one-off alarm fires, in epoch milliseconds (add, save)',
			label => 'the alarm\'s name (save)',
			enabled => '1 to arm it, 0 to leave it off (save)',
			sound => 'the ring sound (save)',
			volume => 'the volume, 0 to 100 (save)',
			ramp => 'the volume ramp in seconds (save)',
			snooze => 'the snooze length in minutes (save)',
			app => 'the app the alarm belongs to, optional',
			machines => 'the machines that carry the alarm, comma separated',
		},
		required => { action => 'the change to make' },
		confirm => 'I can change the alarms. Confirm it and I will.',
		desc => 'set an alarm, or change, snooze or dismiss one',
		speech => sub {
			my ($d, $p) = @_;
			$d = {} unless ref $d eq 'HASH';
			$p = {} unless ref $p eq 'HASH';
			my $err = $d->{'error'} // '';
			if (length $err) {
				my %why = (
					full => 'The clock already holds ten alarms.',
					missing => 'I could not find that alarm.',
				);
				return $why{$err} || ('I could not change the alarm: ' . $err . '.');
			}
			my $action = $p->{'action'} // '';
			return 'I removed that alarm.' if $action eq 'delete';
			return 'I silenced the alarm.' if $action eq 'dismiss' || $action eq 'stop_all';
			return 'I snoozed the alarm.' if $action eq 'snooze';
			return 'I skipped the next ring.' if $action eq 'skip';
			return 'I switched that alarm off.' if $action eq 'toggle'
				&& (!$p->{'enabled'} || $p->{'enabled'} =~ /^(?:0|off)$/i);
			return 'The alarm is set.';
		},
	},
	{
		app => 'clock', do => 'timer', kind => 'write',
		method => 'post', route => '/manager/clock/timer',
		params => {
			action => 'start a timer, or stop, delete, restore or clear_finished (start unless set)',
			hours => 'the timer hours (start)',
			minutes => 'the timer minutes (start)',
			seconds => 'the timer seconds (start)',
			label => 'what the timer is for (start)',
			app => 'the appointment to start when the notification fires (kind=notification) or to run during the timer (kind=timer)',
			silent => 'start a silent notification instead of a ringing timer (start, 1)',
			at => 'the exact moment in epoch milliseconds (internal; use when for a named time)',
			when => 'a named time in the person\'s words for a notification ("in 10 minutes", "tomorrow at 9am"); the server resolves it - never compute an epoch',
			kind => 'notification for a future notification with no appointment, or timer for a countdown (start)',
			uuid => 'the timer to stop, delete or restore',
			sound => 'the timer sound (start)',
			volume => 'the volume (start)',
			machines => 'the machines the notification rings on - leave it out for this machine, "all" (or "every") for every machine, or name them in the person\'s words ("the phone", "the table")',
		},
		required => {},
		confirm => 'I can start that timer. Confirm it and I will.',
		desc => 'start a timer, start a silent notification at a named time (use when in the person\'s words, or minutes/hours/seconds for a length; never compute an epoch), or stop one; a reminder with no app is a silent notification here',
		speech => sub {
			my ($d, $p) = @_;
			$d = {} unless ref $d eq 'HASH';
			$p = {} unless ref $p eq 'HASH';
			my $err = $d->{'error'} // '';
			if (length $err) {
				my %why = (
					full => 'There are already ten timers running.',
					time => 'That timer length is not valid.',
					missing => 'I could not find that timer.',
					running => 'That timer is already running.',
				);
				return $why{$err} || ('The timer could not be changed: ' . $err . '.');
			}
			my $action = $p->{'action'} // '';
			return 'The timer is stopped.' if $action eq 'stop' || $action eq 'delete';
			return 'The notification is set.' if ($p->{'kind'} // '') eq 'notification'
				|| length($p->{'at'} // '') || length($p->{'when'} // '');
			return 'The timer is running.';
		},
	},

	# ---- Tasks -----------------------------------------------------------
	{
		app => 'tasks', do => 'list', kind => 'read',
		method => 'get', route => '/manager/tasks',
		params => {
			app => 'the app whose checklist to read (required)',
			timestamp => 'the moment to read it at, optional',
		},
		required => { app => 'the app whose tasks to read' },
		desc => 'read an app\'s task checklist',
		speech => sub {
			my ($d, $p) = @_;
			$d = {} unless ref $d eq 'HASH';
			$p = {} unless ref $p eq 'HASH';
			my $rows = (ref $d->{'tasks'} eq 'ARRAY') ? $d->{'tasks'} : [];
			my @real = grep { ref $_ eq 'HASH' && ($_->{'uuid'} // '') ne 'new' } @{$rows};
			my $app = ($p->{'app'} // '') ne '' ? $p->{'app'} : 'this app';
			return 'There are no tasks for ' . $app . '.' unless @real;
			my $open = scalar grep { ($_->{'completed'} // '') ne 'on' } @real;
			my $done = scalar(@real) - $open;
			my $say = scalar(@real) . ' task' . (scalar(@real) == 1 ? '' : 's')
				. ' for ' . $app . ', ' . $open . ' open'
				. ($done ? ', ' . $done . ' done' : '');
			return ucfirst($say) . '.';
		},
	},
	{
		app => 'tasks', do => 'add', kind => 'write',
		method => 'post', route => '/manager/tasks',
		params => {
			app => 'the app whose checklist receives the task (required)',
			uuid => 'new to add a task (required)',
			name => 'the field to write: task for the words (required)',
			value => 'the task\'s words (required)',
			papp => 'the appointment app the checklist belongs to, optional',
			timestamp => 'the task\'s moment in milliseconds, optional',
			colour => 'the task\'s colour, optional',
		},
		required => {
			app => 'the app to add the task to',
			uuid => 'the new-task marker',
			name => 'the field to write',
			value => 'the task\'s words',
		},
		confirm => 'I can add that task. Confirm it and I will.',
		desc => 'add a task to an app\'s checklist',
		speech => sub {
			my ($d, $p) = @_;
			$p = {} unless ref $p eq 'HASH';
			my $value = ($p->{'value'} // '');
			return 'I added "' . $value . '" to the list.' if length $value;
			return 'I added the task.';
		},
	},
	{
		app => 'tasks', do => 'tick', kind => 'write',
		method => 'post', route => '/manager/tasks',
		params => {
			app => 'the app whose checklist holds the task (required)',
			uuid => 'the task to tick (required)',
			name => 'the field to write: completed (required)',
			value => 'on to tick it off, off to open it again (required)',
			papp => 'the appointment app the checklist belongs to, optional',
			timestamp => 'the moment in milliseconds, optional',
		},
		required => {
			app => 'the app that holds the task',
			uuid => 'the task to tick',
			name => 'the field to write',
			value => 'whether it is done or open',
		},
		confirm => 'I can tick that task. Confirm it and I will.',
		desc => 'tick a task off, or open it again',
		speech => sub {
			my ($d, $p) = @_;
			$p = {} unless ref $p eq 'HASH';
			my $value = lc($p->{'value'} // '');
			return 'I ticked that task off.' if $value eq 'on';
			return 'I opened that task again.' if $value eq 'off';
			return 'I updated the task.';
		},
	},

	# ---- Weather ---------------------------------------------------------
	{
		app => 'weather', do => 'now', kind => 'read',
		method => 'get', route => '/manager/weather/data',
		params => {
			device => 'me, a machine\'s signatorial, or loc:<uuid> from the weather picker; defaults to me',
			force => '1 to ask the provider again instead of using the ten-minute cache, optional',
		},
		desc => 'read the current weather, with today\'s high and low, for this device or another machine',
		speech => sub {
			my ($d) = @_;
			$d = {} unless ref $d eq 'HASH';
			my $err = $d->{'error'} // '';
			return ucfirst($err) if length $err;
			my $cur = (ref $d->{'current'} eq 'HASH') ? $d->{'current'} : {};
			my @bits;
			my $temp = &_gb_weather_degrees($cur->{'temperature'});
			push @bits, 'it is ' . $temp if length $temp;
			my $cond = $cur->{'condition'} // '';
			push @bits, lc($cond) if length $cond;
			my $said = @bits ? ucfirst(join(' and ', @bits)) : 'The weather is available';
			my $place = $d->{'location_name'} // $d->{'source'} // '';
			$said .= ' in ' . $place if length $place;
			my $high = &_gb_weather_degrees($cur->{'high'});
			my $low = &_gb_weather_degrees($cur->{'low'});
			my @extra;
			push @extra, 'the high is ' . $high if length $high;
			push @extra, 'the low is ' . $low if length $low;
			$said .= '; ' . join(' and ', @extra) if @extra;
			return $said . '.';
		},
	},

	# ---- Health (the Self app) -------------------------------------------
	{
		app => 'health', do => 'search', kind => 'read',
		method => 'get', route => '/manager/wellness/search',
		params => {
			q => 'the words to look for in the house\'s records (required)',
		},
		required => { q => 'what to look for' },
		desc => 'search the house\'s records, with the private ones only while the health grant is open',
		speech => sub {
			my ($d) = @_;
			$d = {} unless ref $d eq 'HASH';
			my $err = $d->{'error'} // '';
			return 'The health records are locked.' if $err eq 'locked';
			return ucfirst($err) if length $err;
			my $results = (ref $d->{'results'} eq 'ARRAY') ? $d->{'results'} : [];
			my $n = scalar @{$results};
			return 'I found no matching records.' unless $n;
			my @named;
			foreach my $r (@{$results}) {
				next unless ref $r eq 'HASH';
				my $name = $r->{'title'} // '';
				$name = $r->{'notes'} // '' unless length $name;
				$name = &subs::format_name($r->{'app'} // '') unless length $name;
				push @named, $name if length $name;
				last if @named >= 3;
			}
			my $said = 'I found ' . $n . ' matching record' . ($n == 1 ? '' : 's');
			$said .= ': ' . join(', ', @named) if @named;
			return $said . '.';
		},
	},

	# ---- Health feelings -------------------------------------------------
	{
		app => 'health', do => 'feel', kind => 'write',
		method => 'post', route => '/manager/wellness/appointments',
		params => {
			feeling => 'the feeling, in a few words (required)',
			person => 'whose feeling, a person app; defaults to me',
			subtype => 'physical, emotional or psychological',
			intensity => 'how strong, 0 to 100',
			polarity => 'how pleasant, 0 to 100',
			notes => 'the person\'s own words',
			kind => 'the body kind: pain, headache, sore_throat, cold, flu, fever, swelling, numbness, stiffness, fatigue, anxiety, low_mood, joy, itch, rash, lesion, weakness, sensory, sick, breath or heart',
			symptom => 'the qualified descriptor: itch, rash, eczema, mole, lump, stinging, burning, popping, ringing, blocked, taste_loss, smell_loss, breathless, palpitations and the rest',
			custom => 'the person\'s own short words when the descriptor is not on the shelf',
			zone => 'the body zone id: head, neck, lower_back, knee_left and the rest; knuckles -> hand_left or hand_right',
			zone_raw => 'the body word the person used when it is not on the zone list; leave zone empty instead of asking',
			part => 'a close-up part id such as tongue, knuckle, wrist, palm, nostril or eyelid',
			pattern => 'constant, intermittent or once',
			onset => 'now, today, days, weeks or longer',
			trend => 'worse, same, better or cleared',
			evidence => 'sign (seen or felt from outside), sensation (only felt), worry or unknown',
			certainty => 'stated, hedged or unknown',
			care => 'none, check (wants it checked) or urgent',
			treatment => 'the cream, pill or other thing the person used',
			treatment_response => 'better, same or worse',
		},
		required => { feeling => 'what you feel' },
		desc => 'record a feeling, a body symptom or an ailment the person describes, with its qualifiers',
		confirm => 'I can record how you are feeling.',
		speech => sub {
			my ($d) = @_;
			$d = {} unless ref $d eq 'HASH';
			my $a = (ref $d->{'appointment'} eq 'HASH') ? $d->{'appointment'} : {};
			my $feeling = $a->{'feeling'} // '';
			$feeling = &subs::format_name($feeling) if length $feeling;
			return length $feeling ? 'Recording ' . $feeling . '.' : 'I recorded that feeling.';
		},
	},

	# ---- Box office (the ticket desk) ------------------------------------
	{
		app => 'box_office', do => 'requests', kind => 'read',
		method => 'get', route => '/manager/box_office/requests',
		params => {},
		desc => 'read the pending requests waiting at the door',
		speech => sub {
			my ($d) = @_;
			$d = {} unless ref $d eq 'HASH';
			my $err = $d->{'error'} // '';
			return ucfirst($err) . '.' if length $err;
			my $list = (ref $d->{'requests'} eq 'ARRAY') ? $d->{'requests'} : [];
			my $n = scalar @{$list};
			return 'No one is waiting at the door.' unless $n;
			my @named;
			foreach my $r ( @{$list} ) {
				next unless ref $r eq 'HASH';
				my $name = $r->{'name'} // '';
				push @named, $name if length $name;
				last if @named >= 3;
			}
			my $said = ($n == 1 ? 'One person is' : $n . ' people are') . ' waiting at the door';
			$said .= ': ' . join(', ', @named) if @named;
			return $said . '.';
		},
	},
	{
		app => 'box_office', do => 'approve', kind => 'write',
		method => 'post', route => '/manager/box_office/approve',
		params => {
			ticket => 'the pending request\'s uuid from the desk (required)',
			privilege => 'the chair the person is admitted as, guest by default, optional',
			roles => 'the role keys to grant, comma separated, optional',
			warranty => 'how long the ticket lasts, optional',
		},
		required => { ticket => 'the request to approve' },
		confirm => 'I can approve that request. Confirm it and I will.',
		desc => 'approve a pending ticket request at the door',
		speech => sub {
			my ($d) = @_;
			$d = {} unless ref $d eq 'HASH';
			my $err = $d->{'error'} // '';
			return ucfirst($err) . '.' if length $err;
			return 'The request was approved and the ticket is ready.' if $d->{'ticket'};
			return 'The request could not be approved.';
		},
	},
	{
		app => 'box_office', do => 'decline', kind => 'write',
		method => 'post', route => '/manager/box_office/decline',
		params => {
			ticket => 'the pending request\'s uuid from the desk (required)',
		},
		required => { ticket => 'the request to decline' },
		confirm => 'I can decline that request. Confirm it and I will.',
		desc => 'decline a pending ticket request at the door',
		speech => sub {
			my ($d) = @_;
			$d = {} unless ref $d eq 'HASH';
			my $err = $d->{'error'} // '';
			return ucfirst($err) . '.' if length $err;
			return 'The request was declined.' if $d->{'declined'};
			return 'The request could not be declined.';
		},
	},

	# ---- People ----------------------------------------------------------
	{
		app => 'people', do => 'friend', kind => 'write',
		method => 'post', route => '/manager/people/relationship',
		params => {
			app => 'the person\'s app name, as the house knows them (required)',
			value => 'friend, or stranger or enemy (required; friend here)',
			source => 'people, so the route answers the panel shape, optional',
		},
		required => {
			app => 'the person',
			value => 'the relationship',
		},
		confirm => 'I can make that person a friend. Confirm it and I will.',
		desc => 'set a person\'s relationship to this house',
		speech => sub {
			my ($d, $p) = @_;
			$d = {} unless ref $d eq 'HASH';
			$p = {} unless ref $p eq 'HASH';
			my $err = $d->{'error'} // '';
			return 'I could not set that relationship: ' . $err if length $err;
			my $app = $d->{'app'} // $p->{'app'} // '';
			my $name = length $app ? &subs::format_name($app) : '';
			if (($d->{'relationship'} // '') eq 'friend') {
				return length $name ? ($name . ' is a friend now.') : 'They are a friend now.';
			}
			return 'I set their relationship.';
		},
	},

	# ---- Money (the budget topic owns the accounting routes) -------------
	{
		app => 'budget', do => 'record_spend', kind => 'write',
		method => 'post', route => '/manager/transaction/record',
		params => {
			account => 'the account the money moved through (required)',
			amount => 'the pre-tax amount of the transaction, optional',
			app => 'the app the transaction belongs to (required)',
			currency => 'the currency, optional',
			has_tax => 'on when the total includes tax, off when it does not, optional',
			item => 'what it was for, optional',
			movement => 'income for money in, expense for money out, or transfer between accounts (required)',
			notes => 'a note, optional',
			quantity => 'how much, optional',
			record_vendor => 'on to remember the vendor as an app, optional',
			tax => 'the tax included, optional',
			timestamp => 'the moment in milliseconds, optional',
			to_account => 'the account the money lands in, for a transfer, optional',
			total => 'the amount of the transaction (required)',
			transaction_information => 'the invoice uuid this pays, optional',
			transactions => 'the transaction form\'s per-item lines as JSON, optional',
			transfer_amount => 'the amount to transfer, for a transfer, optional',
			unit => 'the unit for the quantity, optional',
			vendor => 'who was paid, or who paid you, optional',
		},
		required => {
			account => 'the account the money moved through',
			app => 'the app the transaction belongs to',
			movement => 'expense',
			total => 'the amount',
		},
		confirm => 'I can record that transaction. Confirm it and I will.',
		desc => 'record a ledger transaction in an account: income, a sale, an expense or a transfer, with the amount, vendor, item and tax',
		verify => {
			do => 'transaction_information',
			field => 'transaction.uuid',
			equals => '$result.uuid',
			read_params => { uuid => '$result.uuid' },
			miss => 'the transaction was not recorded',
		},
		speech => sub {
			my ($d, $p) = @_;
			$d = {} unless ref $d eq 'HASH';
			$p = {} unless ref $p eq 'HASH';
			my $err = $d->{'error'} // '';
			return 'I could not record the transaction: ' . $err if length $err;
			my $vendor = ($p->{'vendor'} // '');
			return 'I recorded the transaction for ' . $vendor . '.' if length $vendor;
			return 'I recorded the transaction.';
		},
	},
	{
		app => 'budget', do => 'transaction_information', kind => 'read',
		method => 'get', route => '/manager/transaction/information',
		params => {
			uuid => 'the transaction\'s uuid to read back (required)',
		},
		required => {
			uuid => 'the transaction',
		},
		desc => 'read one transaction back by its uuid',
		speech => sub {
			my ($d, $p) = @_;
			$d = {} unless ref $d eq 'HASH';
			my $err = $d->{'error'} // '';
			return 'I could not read the transaction: ' . $err if length $err;
			my $tx = ref $d->{'transaction'} eq 'HASH' ? $d->{'transaction'} : {};
			my $uuid = $tx->{'uuid'} // '';
			return 'The transaction ' . $uuid . ' is recorded.' if length $uuid;
			return 'That transaction was not found.';
		},
	},
	{
		app => 'budget', do => 'account_balance', kind => 'read',
		method => 'get', route => '/manager/budget',
		params => {
			display => 'account_activity, the account balance view (required)',
			accounts => 'a JSON list of account names, e.g. ["cash"] (required)',
			timestamp => 'the moment to read it at, optional',
		},
		required => {
			display => 'the account activity view',
			accounts => 'the accounts to read',
		},
		desc => 'read the balance of the named accounts',
		speech => sub {
			my ($d, $p) = @_;
			$d = {} unless ref $d eq 'HASH';
			my $reports = (ref $d->{'reports'} eq 'HASH') ? $d->{'reports'} : {};
			my $activity = (ref $reports->{'activity'} eq 'ARRAY') ? $reports->{'activity'} : [];
			my @rows;
			foreach my $a ( @{$activity} ) {
				next unless ref $a eq 'HASH';
				next unless defined $a->{'closing'};
				my $name = ($a->{'app'} // '') ne '' ? &subs::format_name($a->{'app'}) : 'the account';
				push @rows, { name => $name, closing => $a->{'closing'} + 0 };
			}
			return 'I could not read the balance.' unless @rows;
			return 'The balance is ' . $rows[0]->{'name'} . ' at ' . sprintf('%.2f', $rows[0]->{'closing'}) . '.'
				if @rows == 1;
			my $total = 0;
			$total += $_->{'closing'} foreach @rows;
			return 'The total balance is ' . sprintf('%.2f', $total) . '.';
		},
	},
	{
		app        => 'budget', do => 'balance_sheet', kind => 'read',
		method     => 'get', route => '/manager/budget',
		params     => {
			display  => 'balance_sheet (required)',
			accounts => 'a JSON list of account names, or ["all"], optional',
			timestamp => 'the moment to read it at, optional',
		},
		required => { display => 'the balance sheet view' },
		desc     => 'read the balance sheet: assets, liabilities and equity',
		speech   => sub {
			my ($d) = @_;
			$d = {} unless ref $d eq 'HASH';
			my $reports = (ref $d->{'reports'} eq 'HASH') ? $d->{'reports'} : {};
			return 'I could not read the balance sheet.' unless defined $reports->{'equity'};
			my $money = sub {
				my $n = shift;
				my $formatted = eval { &subs::price_formatter($n) };
				return (defined $formatted && length $formatted) ? $formatted : sprintf('%.2f', $n);
			};
			my $say = 'Your net worth is ' . $money->($reports->{'equity'} + 0);
			$say .= ': assets of ' . $money->(($reports->{'assets_total'} // 0) + 0)
				. ' and liabilities of ' . $money->(($reports->{'liabilities_total'} // 0) + 0);
			return $say . '.';
		},
	},

	# ---- Budget ----------------------------------------------------------
	{
		app => 'budget', do => 'record_payable', kind => 'write',
		method => 'post', route => '/manager/budget/payable/add',
		params => {
			vendor => 'who is owed (required)',
			total => 'the amount owed (required)',
			item => 'what the bill is for, optional',
			tax => 'the tax included, optional',
			date => 'the bill\'s date, optional',
			currency => 'the currency, optional',
			repeat => 'once, or an interval or phrase for a repeating bill, optional',
			app => 'the app the bill belongs to, optional',
		},
		required => {
			vendor => 'who is owed',
			total => 'the amount owed',
		},
		confirm => 'I can record that bill. Confirm it and I will.',
		desc => 'record a bill that is owed',
		speech => sub {
			my ($d, $p) = @_;
			$d = {} unless ref $d eq 'HASH';
			$p = {} unless ref $p eq 'HASH';
			my $err = $d->{'error'} // '';
			return 'I could not record that bill: ' . $err if length $err;
			return 'I set up the repeating bill.' if $d->{'scheduled'};
			my $vendor = ($p->{'vendor'} // '');
			return 'I recorded the bill for ' . $vendor . '.' if length $vendor;
			return 'I recorded the bill.';
		},
	},
	{
		app => 'budget', do => 'pay_bill', kind => 'write',
		method => 'post', route => '/manager/budget/payable/settle',
		params => {
			vendor => 'who is owed, in their own words, optional when a bill uuid is given',
			account => 'the account the money leaves, optional (the first bank account)',
			amount => 'a partial amount, optional (the whole open balance)',
			date => 'the payment\'s date, optional',
			uuid => 'the specific bill or advance uuid, optional',
		},
		confirm => 'I can pay that bill. Confirm it and I will.',
		desc => 'pay an open bill or advance by vendor or by uuid',
		verify => {
			do => 'transaction_information',
			field => 'transaction.uuid',
			equals => '$result.payment_uuid',
			read_params => { uuid => '$result.payment_uuid' },
			miss => 'the payment was not recorded',
		},
		speech => sub {
			my ($d, $p) = @_;
			$d = {} unless ref $d eq 'HASH';
			$p = {} unless ref $p eq 'HASH';
			my $err = $d->{'error'} // '';
			return 'I could not pay that bill: ' . $err if length $err;
			my $vendor = $d->{'vendor'} // $p->{'vendor'} // '';
			my $name = length $vendor ? &subs::format_name($vendor) : '';
			my $say = length $name ? ('I paid the ' . $name . ' bill') : 'I paid that bill';
			$say .= ' of ' . sprintf('%.2f', $d->{'amount'} + 0) if defined $d->{'amount'};
			my $account = $d->{'account'} // '';
			$say .= ' from ' . &subs::format_name($account) if length $account;
			return $say . '.';
		},
	},
	{
		app => 'budget', do => 'runway', kind => 'read',
		method => 'get', route => '/manager/budget',
		params => {
			display => 'runway (required)',
			accounts => 'a JSON list of account names, optional',
			timestamp => 'the moment to read it at, optional',
		},
		required => { display => 'the runway view' },
		desc => 'read how long the money will last',
		speech => sub {
			my ($d, $p) = @_;
			$d = {} unless ref $d eq 'HASH';
			my $run = (ref $d->{'runway'} eq 'HASH') ? $d->{'runway'} : {};
			return 'I could not read the runway.' unless %{$run};
			# Available is the figure above the floor, the one a person can spend;
			# held is the closing balance. Lead with available and keep held only
			# as the context it came from.
			my $say;
			if (defined $run->{'available'}) {
				$say = 'You have ' . sprintf('%.2f', $run->{'available'} + 0) . ' available';
				$say .= ' of ' . sprintf('%.2f', $run->{'held'} + 0) . ' held'
					if defined $run->{'held'};
			}
			elsif (defined $run->{'held'}) {
				$say = 'You hold ' . sprintf('%.2f', $run->{'held'} + 0);
			}
			else {
				$say = 'The runway is ready';
			}
			# The projection already knows the day the balance crosses the floor.
			# Say how far away it is, and name the day when it is at least a day out.
			if (defined $run->{'runway_at'} && defined $run->{'runway_days'}) {
				my $now = (defined $run->{'now'} && $run->{'now'} =~ /^\d+$/)
					? $run->{'now'} + 0 : &subs::rightNow();
				if ($run->{'runway_at'} <= $now) {
					$say .= '; you are already under your floor';
				}
				else {
					my $days = int($run->{'runway_days'} + 0.5);
					if ($days < 1) {
						$say .= '; it runs out later today';
					}
					else {
						my @mon = qw(January February March April May June July August September October November December);
						my @lt = localtime(int($run->{'runway_at'} / 1000));
						$say .= '; about ' . $days . ($days == 1 ? ' day' : ' days')
							. ', runs out ' . $mon[$lt[4]] . ' ' . $lt[3];
					}
				}
			}
			return ucfirst($say) . '.';
		},
	},
	{
		app => 'budget', do => 'spend_summary', kind => 'read',
		method => 'get', route => '/manager/budget/spend_summary',
		params => {
			period => 'day, week, month or year, the window to total, optional (month by default)',
			vendor => 'the vendor to narrow the total to, optional',
			app => 'the app whose category carries the spend, e.g. groceries, optional',
			timestamp => 'the moment to read it at, optional',
		},
		desc => 'read how much was spent over a period, at one vendor or in one app',
		speech => sub {
			my ($d, $p) = @_;
			$d = {} unless ref $d eq 'HASH';
			$p = {} unless ref $p eq 'HASH';
			my $period = lc($d->{'period'} // $p->{'period'} // 'month');
			my $when = _gb_money_when($period);
			my $total = ($d->{'total'} // 0) + 0;
			my $vendor = $d->{'vendor'} // $p->{'vendor'} // '';
			my $app = $d->{'app'} // $p->{'app'} // '';
			my $say = 'You spent ' . sprintf('%.2f', $total);
			$say .= ' at ' . $vendor if length $vendor;
			$say .= ' on ' . $app if !length $vendor && length $app;
			return $say . ' ' . $when . '.';
		},
	},
	{
		app => 'budget', do => 'payments', kind => 'read',
		method => 'get', route => '/manager/budget/payments',
		params => {
			period => 'day, week, month or year, the window to total, optional (month by default)',
			vendor => 'the vendor to narrow the payments to, optional',
			timestamp => 'the moment to read it at, optional',
		},
		desc => 'read what was paid out over a period, at one vendor or all',
		speech => sub {
			my ($d, $p) = @_;
			$d = {} unless ref $d eq 'HASH';
			$p = {} unless ref $p eq 'HASH';
			my $period = lc($d->{'period'} // $p->{'period'} // 'month');
			my $when = _gb_money_when($period);
			my $total = ($d->{'total'} // 0) + 0;
			my $count = ($d->{'count'} // 0) + 0;
			my $vendor = $d->{'vendor'} // $p->{'vendor'} // '';
			unless ($count && $total > 0) {
				return 'You have not paid ' . $vendor . ' ' . $when . '.' if length $vendor;
				return 'You have not paid anything ' . $when . '.';
			}
			my $say = 'You paid ' . sprintf('%.2f', $total);
			$say .= ' to ' . $vendor if length $vendor;
			return $say . ' ' . $when . '.';
		},
	},
	{
		app => 'budget', do => 'bills_due', kind => 'read',
		method => 'get', route => '/manager/budget/bills_due',
		params => {
			timestamp => 'the moment to read them at, optional',
		},
		desc => 'read the bills that are owed and still open',
		speech => sub {
			my ($d, $p) = @_;
			$d = {} unless ref $d eq 'HASH';
			my $rows = (ref $d->{'rows'} eq 'ARRAY') ? $d->{'rows'} : [];
			my $count = defined $d->{'count'} ? $d->{'count'} + 0 : scalar @{$rows};
			return 'Nothing is due.' unless $count;
			my $say = $count == 1 ? 'One bill is due now' : $count . ' bills are due now';
			$say .= ', totalling ' . sprintf('%.2f', ($d->{'total'} // 0) + 0);
			my @vendors;
			foreach my $row ( @{$rows} ) {
				last if @vendors >= 3;
				next unless ref $row eq 'HASH';
				my $vendor = $row->{'vendor'} // '';
				push @vendors, $vendor if length $vendor;
			}
			$say .= ' for ' . join(', ', @vendors) if @vendors;
			$say .= '.';
			my ($oldest) = sort { ($b->{'age'} // 0) <=> ($a->{'age'} // 0) }
				grep { ref $_ eq 'HASH' && defined $_->{'age'} } @{$rows};
			$say .= ' The oldest is ' . $oldest->{'age'} . ' days old.'
				if $oldest && $oldest->{'age'} > 0;
			return $say;
		},
	},
	{
		app => 'budget', do => 'biggest_expense', kind => 'read',
		method => 'get', route => '/manager/budget/biggest_expense',
		params => {
			period => 'day, week, month or year, the window to search, optional (month by default)',
			timestamp => 'the moment to read it at, optional',
		},
		desc => 'read the largest expense of a period and who was paid',
		speech => sub {
			my ($d, $p) = @_;
			$d = {} unless ref $d eq 'HASH';
			$p = {} unless ref $p eq 'HASH';
			my $period = lc($d->{'period'} // $p->{'period'} // 'month');
			my $when = _gb_money_when($period);
			my $amount = ($d->{'amount'} // 0) + 0;
			return 'You had no expenses ' . $when . '.' unless $amount > 0;
			my $vendor = $d->{'vendor'} // $p->{'vendor'} // '';
			my $say = 'Your biggest expense ' . $when . ' was ' . sprintf('%.2f', $amount);
			$say .= ' at ' . $vendor if length $vendor;
			return $say . '.';
		},
	},

	# ---- Crypto -----------------------------------------------------------
	{
		app => 'crypto', do => 'rate', kind => 'read',
		method => 'get', route => '/manager/crypto/rate',
		params => {
			coin => 'the coin to read, a code or a name, e.g. BTC or Bitcoin (required)',
			base => 'the currency to price it in, optional (the house reporting currency)',
		},
		required => { coin => 'the coin to read' },
		desc => 'read one coin\'s current rate in the house currency',
		speech => sub {
			my ($d, $p) = @_;
			$d = {} unless ref $d eq 'HASH';
			$p = {} unless ref $p eq 'HASH';
			my $coin = $d->{'coin'} // $p->{'coin'} // '';
			return 'I did not catch which coin.' unless length $coin;
			return 'I do not have coin rates yet. Refresh them in Configure.'
				unless $d->{'snapshot'};
			return 'I do not have a rate for ' . uc($coin) . ' yet.'
				unless defined $d->{'rate'};
			my $say = uc($coin) . ' is ' . sprintf('%.2f', $d->{'rate'} + 0);
			my $base = $d->{'base'} // $p->{'base'} // '';
			$say .= ' ' . $base if length $base;
			return $say . '.';
		},
	},
	{
		app => 'crypto', do => 'holdings', kind => 'read',
		method => 'get', route => '/manager/crypto/holdings',
		params => {},
		desc => 'list the crypto wallets, what each holds and what it is worth',
		speech => sub {
			my ($d) = @_;
			$d = {} unless ref $d eq 'HASH';
			my $rows = (ref $d->{'wallets'} eq 'ARRAY') ? $d->{'wallets'} : [];
			my $count = defined $d->{'count'} ? $d->{'count'} + 0 : scalar @{$rows};
			return 'You have no crypto wallets.' unless $count;
			my $base = $d->{'base'} // '';
			my @bits;
			foreach my $w ( @{$rows} ) {
				last if @bits >= 3;
				next unless ref $w eq 'HASH';
				my $asset = $w->{'asset'} // '';
				$asset = 'coin' unless length $asset;
				my $native = $w->{'native_display'} // $w->{'native'};
				next unless defined $native && length $native;
				my $bit = 'your ' . $asset . ' wallet holds ' . $native;
				if (defined $w->{'rate'} && defined $w->{'value'}) {
					$bit .= ', valued at ' . sprintf('%.2f', $w->{'value'} + 0);
					$bit .= ' ' . $base if length $base;
				}
				else {
					$bit .= '; I have no rate for it yet';
				}
				push @bits, $bit;
			}
			return 'You have no crypto wallets.' unless @bits;
			my $say = ucfirst(join('; ', @bits));
			$say .= '; and ' . ($count - scalar @bits) . ' more' if $count > scalar @bits;
			return $say . '.';
		},
	},

	# ---- Market ----------------------------------------------------------
	{
		app => 'market', do => 'list', kind => 'read',
		method => 'get', route => '/manager/market/list',
		params => {},
		desc => 'read the shopping list',
		speech => sub {
			my ($d) = @_;
			$d = {} unless ref $d eq 'HASH';
			my $rows = (ref $d->{'items'} eq 'ARRAY') ? $d->{'items'} : [];
			my $count = defined $d->{'count'} ? $d->{'count'} + 0 : scalar @{$rows};
			return 'Your shopping list is empty.' unless $count;
			my @names;
			foreach my $it ( @{$rows} ) {
				last if @names >= 4;
				next unless ref $it eq 'HASH';
				my $text = $it->{'text'} // '';
				push @names, $text if length $text;
			}
			my $say = 'You have ' . $count . ' item' . ($count == 1 ? '' : 's') . ' on the shopping list';
			$say .= ': ' . join(', ', @names) if @names;
			$say .= ', and ' . ($count - scalar @names) . ' more' if $count > scalar @names;
			return ucfirst($say) . '.';
		},
	},
	{
		app => 'market', do => 'remove_item', kind => 'write',
		method => 'post', route => '/manager/market/item_delete',
		params => {
			text => 'the item to remove, in its own words (required)',
			uuid => 'the item\'s uuid, when it is already known, optional',
		},
		required => { text => 'the item to remove' },
		confirm => 'I can remove that from the shopping list. Confirm it and I will.',
		desc => 'remove an item from the shopping list',
		speech => sub {
			my ($d, $p) = @_;
			$d = {} unless ref $d eq 'HASH';
			$p = {} unless ref $p eq 'HASH';
			my $text = ($p->{'text'} // '');
			my $say = length $text ? $text : 'the item';
			my $deleted = defined $d->{'deleted'} ? $d->{'deleted'} + 0 : (($d->{'uuid'} // '') ne '' ? 1 : 0);
			return 'I could not find ' . $say . ' on the shopping list.' unless $deleted;
			return 'I removed ' . $say . ' from the shopping list.';
		},
	},

	# ---- Store -----------------------------------------------------------
	{
		app => 'store', do => 'sell', kind => 'write',
		method => 'post', route => '/manager/store/register/item',
		params => {
			id => 'the open order to ring onto, from the register state, optional (the one open order is used)',
			order => 'the same open order id, optional',
			item => 'the item\'s app name, optional',
			name => 'the words to show on the line, like coffee (required)',
			price => 'the unit price, optional',
			quantity => 'how many, optional (one by default)',
			tax_codes => 'the item\'s tax codes, optional',
		},
		required => { name => 'the item to ring up' },
		confirm => 'I can ring that item onto the open order. Confirm it and I will.',
		desc => 'ring an item onto the open register order',
		speech => sub {
			my ($d, $p) = @_;
			$d = {} unless ref $d eq 'HASH';
			$p = {} unless ref $p eq 'HASH';
			my $name = ($p->{'name'} // $p->{'item'} // '');
			$name = &subs::format_name($name) if length $name;
			my $order = (ref $d->{'order'} eq 'HASH') ? $d->{'order'} : {};
			my $total = (ref $order->{'totals'} eq 'HASH') ? $order->{'totals'}->{'total'} : undef;
			my $say = length $name ? 'I rang up ' . $name : 'I rang up the item';
			$say .= ' on the open order';
			$say .= sprintf(', which now totals %.2f', $total + 0)
				if defined $total && $total =~ /^-?\d+(?:\.\d+)?$/;
			return $say . '.';
		},
	},
	{
		app => 'store', do => 'sale', kind => 'write',
		method => 'post', route => '/manager/store/register/sale',
		params => {
			id => 'the open order to complete, from the register state, optional (the one open order is used)',
			order => 'the same open order id, optional',
			payment => 'cash, credit, interac, bitcoin or cheque, optional (cash)',
			received => 'the cash handed over, for a cash sale, optional',
			tax_exempt => 'on to exempt this sale from tax, optional',
			tax_exemption => 'the exemption id, optional',
		},
		required => {},
		confirm => 'I can complete the open sale. Confirm it and I will.',
		desc => 'complete the open register sale',
		speech => sub {
			my ($d) = @_;
			$d = {} unless ref $d eq 'HASH';
			my $sale = (ref $d->{'sale'} eq 'HASH') ? $d->{'sale'} : {};
			my $items = (ref $sale->{'items'} eq 'ARRAY') ? scalar @{$sale->{'items'}} : 0;
			my $total = $sale->{'total'};
			my $say = 'I completed the sale';
			$say .= ' of ' . $items . ' item' . ($items == 1 ? '' : 's') if $items;
			$say .= ' for ' . sprintf('%.2f', $total + 0)
				if defined $total && $total =~ /^-?\d+(?:\.\d+)?$/;
			return $say . '.';
		},
	},

	{
		app => 'store', do => 'sales_today', kind => 'read',
		method => 'get', route => '/manager/store/sales/today',
		params => {
			period => 'day, week, month, year, yesterday, last_week, last_month or last_year, optional (today)',
		},
		desc => 'read what the till sold today or in a period and the total',
		speech => sub {
			my ($d) = @_;
			$d = {} unless ref $d eq 'HASH';
			return 'I could not read the store sales for that period.' if exists $d->{'ok'} && !$d->{'ok'};
			my $period = lc($d->{'period'} // 'today');
			$period = 'today' unless length $period;
			my $count = defined $d->{'count'} ? $d->{'count'} + 0 : 0;
			my $total = defined $d->{'total'} ? $d->{'total'} + 0 : 0;
			return 'You have not sold anything ' . $period . '.' unless $count;
			my $items = defined $d->{'items'} ? $d->{'items'} + 0 : 0;
			my $say = 'You made ' . $count . ' sale' . ($count == 1 ? '' : 's')
				. ' ' . $period . ' for ' . sprintf('%.2f', $total);
			$say .= ', across ' . $items . ' item' . ($items == 1 ? '' : 's') if $items;
			return $say . '.';
		},
	},
	{
		app => 'store', do => 'shifts_today', kind => 'read',
		method => 'get', route => '/manager/store/shift/today',
		params => {},
		desc => 'read who is working a till today',
		speech => sub {
			my ($d) = @_;
			$d = {} unless ref $d eq 'HASH';
			my $rows = (ref $d->{'people'} eq 'ARRAY') ? $d->{'people'} : [];
			my $count = defined $d->{'count'} ? $d->{'count'} + 0 : scalar @{$rows};
			return 'No one has opened a till today.' unless $count;
			my @names;
			foreach my $p ( @{$rows} ) {
				last if @names >= 4;
				next unless ref $p eq 'HASH';
				my $name = $p->{'name'} // '';
				push @names, $name if length $name;
			}
			my $say = $count == 1 ? 'One person is working today' : $count . ' people are working today';
			if (@names) {
				$say .= ': ' . join(', ', @names);
				$say .= ', and ' . ($count - scalar @names) . ' more' if $count > scalar @names;
			}
			return $say . '.';
		},
	},

	# ---- Warehouse -------------------------------------------------------
	{
		app => 'warehouse', do => 'on_hand', kind => 'read',
		method => 'get', route => '/manager/warehouse/on_hand',
		params => {
			item => 'the item whose shelf to read (required)',
			target => 'a target amount, to plan a restock, optional',
		},
		required => { item => 'the item to read' },
		desc => 'read how much of an item is on hand',
		speech => sub {
			my ($d, $p) = @_;
			$d = {} unless ref $d eq 'HASH';
			$p = {} unless ref $p eq 'HASH';
			return 'I could not read the shelf.' unless keys %{$d};
			my $item = ($d->{'item'} // $p->{'item'} // '');
			$item = 'that item' unless length $item;
			my $stock = (ref $d->{'on_hand'} eq 'HASH') ? $d->{'on_hand'} : {};
			my @bits;
			foreach my $unit ( sort keys %{$stock} ) {
				my $amount = $stock->{$unit};
				next unless defined $amount && $amount != 0;
				push @bits, $amount . ' ' . $unit;
			}
			return 'There is no ' . $item . ' on hand.' unless @bits;
			return ucfirst($item) . ': ' . join(', ', @bits) . ' on hand.';
		},
	},
	{
		app => 'warehouse', do => 'moves', kind => 'read',
		method => 'get', route => '/manager/warehouse/moves',
		params => {
			item => 'the item whose movement history to read (required)',
			limit => 'how many of the newest moves to read, optional',
		},
		required => { item => 'the item to read' },
		desc => 'read where an item went: its newest stock moves and when',
		speech => sub {
			my ($d, $p) = @_;
			$d = {} unless ref $d eq 'HASH';
			$p = {} unless ref $p eq 'HASH';
			my $raw = ($d->{'item'} // $p->{'item'} // '');
			my $item = length $raw ? &subs::format_name($raw) : 'that item';
			my $moves = (ref $d->{'moves'} eq 'ARRAY') ? $d->{'moves'} : [];
			my @bits;
			foreach my $m ( @{$moves} ) {
				last if @bits >= 3;
				next unless ref $m eq 'HASH';
				my $q = ($m->{'quantity'} // 0) + 0;
				next unless $q;
				my $unit = $m->{'unit'} // '';
				my $change = ($q > 0 ? '+' : '') . &subs::numeric_formatter($q);
				$change .= ' ' . $unit if length $unit;
				my $when = $m->{'when'} // '';
				push @bits, $change . (length $when ? ' on ' . $when : '');
			}
			return 'There are no moves for ' . $item . '.' unless @bits;
			my $count = defined $d->{'count'} ? $d->{'count'} + 0 : scalar @{$moves};
			my $say = $item . ': ' . join('; ', @bits);
			$say .= '; and ' . ($count - scalar @bits) . ' more' if $count > scalar @bits;
			return $say . '.';
		},
	},
	{
		app => 'warehouse', do => 'purchases', kind => 'read',
		method => 'get', route => '/manager/warehouse/purchases',
		params => {
			vendor => 'the shop to read (required)',
			period => 'day, week, month, year, yesterday, last_week, last_month or last_year, optional (month)',
		},
		required => { vendor => 'the shop to read' },
		desc => 'read what was bought at a shop in a period',
		speech => sub {
			my ($d, $p) = @_;
			$d = {} unless ref $d eq 'HASH';
			$p = {} unless ref $p eq 'HASH';
			my $vendor = $d->{'vendor'} // $p->{'vendor'} // 'that shop';
			my $label = $d->{'period'} // 'this month';
			my $count = ($d->{'count'} // 0) + 0;
			my $total = ($d->{'total'} // 0) + 0;
			return 'I have no purchases at ' . $vendor . ' ' . $label . '.' unless $count;
			my @items = ref $d->{'items'} eq 'ARRAY' ? @{$d->{'items'}} : ();
			my $say = 'You spent ' . sprintf('%.2f', $total) . ' at ' . $vendor . ' ' . $label;
			if (@items) { $say .= ': ' . join(', ', @items); }
			else { $say .= ' across ' . $count . ' purchase' . ($count == 1 ? '' : 's'); }
			return $say . '.';
		},
	},
	{
		app => 'warehouse', do => 'journal', kind => 'read',
		method => 'get', route => '/manager/warehouse/journal',
		params => {
			period => 'day, week, month, year, yesterday, last_week, last_month or last_year, optional (today)',
			from => 'the start of a custom window in epoch milliseconds or YYYY-MM-DD, optional',
			to => 'the end of a custom window in epoch milliseconds or YYYY-MM-DD, optional',
			item => 'one item\'s journal instead of a period, optional',
		},
		desc => 'read what arrived in the warehouse in a day or other period',
		speech => sub {
			my ($d) = @_;
			$d = {} unless ref $d eq 'HASH';
			return 'I could not read the warehouse journal.' if exists $d->{'ok'} && !$d->{'ok'};
			my $period = lc($d->{'period'} // 'today');
			$period = 'today' unless length $period;
			my $arrivals = (ref $d->{'arrivals'} eq 'ARRAY') ? $d->{'arrivals'} : [];
			my $count = defined $d->{'count'} ? $d->{'count'} + 0 : scalar @{$arrivals};
			return 'Nothing came into the warehouse ' . $period . '.' unless $count;
			my @bits;
			foreach my $a ( @{$arrivals} ) {
				last if @bits >= 5;
				next unless ref $a eq 'HASH';
				my $item = $a->{'item'} // '';
				next unless length $item;
				$item = &subs::format_name($item);
				my $qty = defined $a->{'quantity'} ? $a->{'quantity'} + 0 : 0;
				my $unit = $a->{'unit'} // '';
				push @bits, $item . ($qty ? ' (' . &subs::numeric_formatter($qty) . (length $unit ? ' ' . $unit : '') . ')' : '');
			}
			my $say = $count == 1 ? 'One thing came into the warehouse ' : $count . ' things came into the warehouse ';
			$say .= $period;
			$say .= ': ' . join(', ', @bits) if @bits;
			$say .= ' and ' . ($count - scalar @bits) . ' more' if $count > scalar @bits;
			return $say . '.';
		},
	},
	{
		app => 'warehouse', do => 'stock_in', kind => 'write',
		method => 'post', route => '/manager/warehouse/stock_in',
		params => {
			item => 'the item that arrived (required)',
			place => 'where it is stored (required)',
			quantity => 'how much, with its unit, e.g. 12 each (required)',
			reason => 'gift, found, transfer or other, optional',
			timestamp => 'the moment in milliseconds, optional',
		},
		required => {
			item => 'the item that arrived',
			place => 'where it is stored',
			quantity => 'how much arrived',
		},
		confirm => 'I can add that stock. Confirm it and I will.',
		desc => 'record stock that arrived without a purchase',
		speech => sub {
			my ($d, $p) = @_;
			$d = {} unless ref $d eq 'HASH';
			$p = {} unless ref $p eq 'HASH';
			my $err = $d->{'error'} // '';
			if (length $err) {
				my %why = (
					item => 'I need the item\'s name.',
					place => 'I need the place it is stored.',
					unit => 'I do not know that unit.',
					quantity => 'I need a quantity above zero.',
				);
				return $why{$err} || 'I could not add that stock.';
			}
			my $item = ($d->{'item'} // $p->{'item'} // '');
			$item = 'the item' unless length $item;
			my $what = '';
			if (defined $d->{'quantity'}) {
				$what = $d->{'quantity'} . (defined $d->{'unit'} && length $d->{'unit'} ? ' ' . $d->{'unit'} : '');
			}
			return 'I added ' . (length $what ? $what . ' of ' : '') . $item . ' to the shelf.';
		},
	},

	{
		app => 'warehouse', do => 'low', kind => 'read',
		method => 'get', route => '/manager/warehouse/low',
		params => {},
		desc => 'list every item running low on stock',
		speech => sub {
			my ($d) = @_;
			$d = {} unless ref $d eq 'HASH';
			return 'I could not read the shelves.' unless keys %{$d};
			my $count = defined $d->{'count'} ? $d->{'count'} + 0 : 0;
			return 'Nothing is running low.' unless $count;
			my @names;
			foreach my $row ( @{ ref $d->{'items'} eq 'ARRAY' ? $d->{'items'} : [] } ) {
				next unless ref $row eq 'HASH';
				my $item = $row->{'item'} // '';
				push @names, $item if length $item;
			}
			my @shown = @names > 3 ? @names[0 .. 2] : @names;
			my $say = $count == 1 ? 'One item is running low' : $count . ' items are running low';
			if (@shown) {
				$say .= ': ' . join(', ', @shown);
				$say .= ', and ' . ($count - scalar @shown) . ' more' if $count > scalar @shown;
			}
			return $say . '.';
		},
	},

	# ---- Inventory -------------------------------------------------------
	{
		app => 'inventory', do => 'usage', kind => 'read',
		method => 'get', route => '/manager/inventory/details',
		params => {
			app => 'the app whose activity to read (required)',
			timestamp => 'the moment to read it at, optional',
			display => 'the reading to show: occurences, duration or a measure, optional',
		},
		required => { app => 'the app to read' },
		desc => 'read an app\'s record count and time logged',
		speech => sub {
			my ($d, $p) = @_;
			$d = {} unless ref $d eq 'HASH';
			$p = {} unless ref $p eq 'HASH';
			return 'I could not read the inventory.' unless keys %{$d};
			my $app = ($d->{'app'} // $p->{'app'} // '');
			$app = 'This app' unless length $app;
			my $n = defined $d->{'total_occurences'} ? $d->{'total_occurences'} + 0 : undef;
			return 'There is no record for ' . lc($app) . '.' unless defined $n && $n > 0;
			my $when = '';
			my $ms = defined $d->{'total_duration'} ? $d->{'total_duration'} + 0 : 0;
			if ($ms > 0) {
				my $mins = int($ms / 60000);
				if ($mins >= 60) {
					my $hours = int($mins / 60);
					my $rest = $mins % 60;
					$when = ' and about ' . $hours . ' hour' . ($hours == 1 ? '' : 's')
						. ($rest ? ' ' . $rest . ' minutes' : '');
				}
				else {
					$when = ' and about ' . ($mins || 1) . ' minutes';
				}
			}
			return ucfirst($app) . ' has ' . $n . ' record' . ($n == 1 ? '' : 's') . $when . '.';
		},
	},

	# ---- Notes (the wave-3 life reads and writes) ------------------------
	{
		app => 'notes', do => 'delete', kind => 'write',
		method => 'post', route => '/manager/notes_delete',
		params => {
			uuids => 'a JSON list of the note uuids to delete, e.g. ["abc123"] (required)',
		},
		required => { uuids => 'the note to delete' },
		confirm => 'I can delete that note. Confirm it and I will.',
		desc => 'delete a note, or several at once',
		speech => sub {
			my ($d) = @_;
			$d = {} unless ref $d eq 'HASH';
			my $err = $d->{'error'} // '';
			return 'I could not delete that note: ' . $err if length $err;
			my $deleted = ref $d->{'deleted'} eq 'ARRAY' ? scalar @{ $d->{'deleted'} } : 0;
			return 'I deleted that note.' if $deleted == 1;
			return 'I deleted ' . $deleted . ' notes.' if $deleted > 1;
			return 'I could not find that note to delete.';
		},
	},
	{
		app => 'notes', do => 'category', kind => 'read',
		method => 'get', route => '/manager/notes/list',
		params => {
			category => 'the note category to read, in the house\'s own words (required)',
		},
		required => { category => 'the note category' },
		desc => 'read the notes filed under one category',
		speech => sub {
			my ($d, $p) = @_;
			$d = {} unless ref $d eq 'HASH';
			return ($d->{'text'} // '') if $d->{'ok'} && length($d->{'text'} // '');
			my $err = $d->{'error'} // '';
			return length $err ? ucfirst($err) : 'I could not read that category.';
		},
	},
	{
		app => 'notes', do => 'categories', kind => 'read',
		method => 'get', route => '/manager/notes/categories',
		params => {},
		desc => 'list the house\'s note categories',
		speech => sub {
			my ($d) = @_;
			$d = {} unless ref $d eq 'HASH';
			return ($d->{'text'} // '') if $d->{'ok'} && length($d->{'text'} // '');
			return 'I could not read the note categories.';
		},
	},

	# ---- Reminders -------------------------------------------------------
	{
		app => 'clock', do => 'repeat', kind => 'write',
		method => 'post', route => '/manager/appointment/reminder_repeat',
		params => {
			text => 'what to remind the person about (required)',
			schedule => 'how often, in words such as every Sunday or every week (required)',
			start => 'the first occurrence in epoch milliseconds, optional',
			hour => 'the hour of the day, 0 to 23, for the Clock alarm, optional',
			minute => 'the minute, 0 to 59, for the Clock alarm, optional',
			app => 'the app the reminder belongs to, reminders unless named, optional',
			chime => 'whether the reminder should chime, 1 or 0, optional',
			speak => 'whether the reminder should speak the text aloud, 1 or 0, optional',
			silent => 'when 1, the reminder makes no sound at all, optional',
			until => 'when the recurrence stops, in words such as for the next 2 months, optional',
			machines => 'which machines ring, all or a named list, optional',
		},
		required => {
			text => 'what to remember',
			schedule => 'how often to remind',
		},
		confirm => 'I can set that repeating reminder. Confirm it and I will.',
		desc => 'set a reminder that repeats',
		speech => sub {
			my ($d, $p) = @_;
			$d = {} unless ref $d eq 'HASH';
			$p = {} unless ref $p eq 'HASH';
			my $err = $d->{'error'} // '';
			return 'I could not set that reminder: ' . $err if length $err;
			my $text = $p->{'text'} // '';
			my $count = defined $d->{'count'} ? $d->{'count'} + 0 : 0;
			my $say = length $text ? 'I will remind you to ' . $text : 'I will remind you';
			$say .= ', starting ' . scalar(localtime(int(($d->{'first'} // 0) / 1000)));
			$say =~ s/\s+\d{2}:\d{2}:\d{2} \d{4}$//;
			$say .= ($count > 1 ? ' and ' . ($count - 1) . ' more times' : '');
			return $say . '.';
		},
	},

	# ---- Measures --------------------------------------------------------
	{
		app => 'measures', do => 'answer', kind => 'read',
		method => 'get', route => '/manager/measures/answer',
		params => {
			mode => 'reading for the newest value, period for a total, average for a per-day or per-reading mean, change for the difference across the period, low or high for the all-time extreme, goal for the step goal (reading by default)',
			measure => 'the measure in words: blood pressure, sleep, steps or weight (required)',
			period => 'day, week, month, year, or a span such as 6 months, for period, average or change, optional (week by default)',
			date => 'today, yesterday or the moment to read, optional',
		},
		required => { measure => 'the measure to read' },
		desc => 'read a measure\'s newest value, a period total, a per-day average, a change across a span, an all-time low or high, or the step goal',
		speech => sub {
			my ($d) = @_;
			$d = {} unless ref $d eq 'HASH';
			return ($d->{'text'} // '') if $d->{'ok'} && length($d->{'text'} // '');
			my $err = $d->{'error'} // '';
			return length $err ? ucfirst($err) : 'I could not read that measure.';
		},
	},

	# ---- Budget ----------------------------------------------------------
	{
		app => 'budget', do => 'remaining', kind => 'read',
		method => 'get', route => '/manager/budget/remaining',
		params => {
			budget => 'the app whose budget to read, in the person\'s words, e.g. grocery (required)',
			timestamp => 'the moment to read it at, optional',
		},
		required => { budget => 'which budget' },
		desc => 'read how much is left in one app\'s budget',
		speech => sub {
			my ($d) = @_;
			$d = {} unless ref $d eq 'HASH';
			return ($d->{'text'} // '') if $d->{'ok'} && length($d->{'text'} // '');
			my $err = $d->{'error'} // '';
			return length $err ? ucfirst($err) : 'I could not read that budget.';
		},
	},
	{
		app => 'budget', do => 'rent_due', kind => 'read',
		method => 'get', route => '/manager/budget/rent_due',
		params => {},
		desc => 'read when the next rent bill is due',
		speech => sub {
			my ($d) = @_;
			$d = {} unless ref $d eq 'HASH';
			return ($d->{'text'} // '') if $d->{'ok'} && length($d->{'text'} // '');
			my $err = $d->{'error'} // '';
			return length $err ? ucfirst($err) : 'I could not read the rent schedule.';
		},
	},

	# ---- Appointments ----------------------------------------------------
	{
		app => 'clock', do => 'freebusy', kind => 'read',
		method => 'get', route => '/manager/appointment/freebusy',
		params => {
			start => 'the window start in epoch milliseconds (required)',
			end => 'the window end in epoch milliseconds (required)',
		},
		required => {
			start => 'the window start',
			end => 'the window end',
		},
		desc => 'read whether a window holds a calendar event',
		speech => sub {
			my ($d) = @_;
			$d = {} unless ref $d eq 'HASH';
			return 'I could not read the calendar.' unless $d->{'ok'};
			my $rows = ref $d->{'rows'} eq 'ARRAY' ? $d->{'rows'} : [];
			my $count = defined $d->{'count'} ? $d->{'count'} + 0 : scalar @{$rows};
			return 'You are free then.' unless $count;
			my $first = ref $rows->[0] eq 'HASH' ? ($rows->[0]->{'label'} // '') : '';
			my $say = $count == 1 ? 'You have one appointment then' : 'You have ' . $count . ' appointments then';
			$say .= ': ' . $first if length $first;
			return $say . '.';
		},
	},

	# ---- People ----------------------------------------------------------
	{
		app => 'people', do => 'birthdays', kind => 'read',
		method => 'get', route => '/manager/people/birthdays',
		params => {
			days => 'how many days ahead to read, optional (30 by default)',
		},
		desc => 'read the birthdays coming up in a window',
		speech => sub {
			my ($d) = @_;
			$d = {} unless ref $d eq 'HASH';
			return ($d->{'text'} // '') if $d->{'ok'} && length($d->{'text'} // '');
			my $err = $d->{'error'} // '';
			return length $err ? ucfirst($err) : 'I could not read the birthdays.';
		},
	},
);

1;
