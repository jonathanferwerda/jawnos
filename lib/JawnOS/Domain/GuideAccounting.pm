package subs;

# The Guide's accounting answers: the ledger the Accounting (budget) panel
# shows - account balances and available cash, statement lines, spend and
# income breakdowns, refunds and transfers, averages and period compares,
# open bills and their schedule, payments made, receivables, net worth and
# the trial balance. Everything is read from the house's own money rows
# (warehouse kind='money') and inventory anchors, with the panel's own
# derivations for payables (a bill is a payable/advance row less its
# payments, aged from the day it was written) and receivables (open invoice
# balances). Read-only: recording a spend, a bill or a payment stays with
# the budget app actions, which stage for confirmation first.

use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';

use Mojo::JSON qw(decode_json);

sub _guide_accounting_num {
	my ($value) = @_;
	return undef unless defined $value;
	$value = "$value";
	$value =~ s/^\s+|\s+$//g;
	return $value + 0 if $value =~ /^-?[0-9]+(?:\.[0-9]+)?$/;
	return undef;
}

sub _guide_accounting_money {
	my ($value) = @_;
	return &subs::price_formatter($value || 0);
}

sub _guide_accounting_when {
	my ($ms) = @_;
	return 'an unknown time' unless defined $ms && $ms =~ /^[0-9]+$/;
	return localtime(int($ms / 1000))->strftime('%b %d, %Y');
}

# A period word to [begin, end, label, length, base_offset]: the calendar
# periods the money routes read (this_year is the calendar year so far,
# trailing_year the last 365 days, bare year the legacy rolling year is
# read as this year here because the spoken words name a calendar period),
# plus the shared relative shapes (three weeks ago, the last 7 days).
sub _guide_accounting_period {
	my ($period, $anchor) = @_;
	my $p = lc(defined $period ? $period : '');
	$p =~ s/\s+/_/g;
	$p =~ s/^the_//;
	if ($p =~ /^(?:trailing_year|past_year|last_12_months)$/) {
		return [ $anchor - 365 * 86400000, $anchor, 'the last year', 'year', 0 ];
	}
	if ($p =~ /^(?:this_year|calendar_year|current_year|year)$/) {
		my ($b, $e) = &subs::_guide_warehouse_offset_bounds('year', 0, $anchor);
		return [ $b, $e, 'this year', 'year', 0 ];
	}
	if ($p =~ /^(?:last_year|previous_year)$/) {
		my ($b, $e) = &subs::_guide_warehouse_offset_bounds('year', -1, $anchor);
		return [ $b, $e, 'last year', 'year', -1 ];
	}
	my $spaced = $p;
	$spaced =~ s/_/ /g;
	my $per = eval { &subs::_voice_funnel_fast_period($spaced) };
	if ($per && $per->{'last_n'}) {
		my ($b) = &subs::_guide_warehouse_offset_bounds($per->{'length'}, -($per->{'count'} - 1), $anchor);
		my (undef, $e) = &subs::_guide_warehouse_offset_bounds($per->{'length'}, 0, $anchor);
		return [ $b, $e, 'the last ' . $per->{'count'} . ' ' . $per->{'length'} . 's', $per->{'length'}, 0 ];
	}
	if ($per && $per->{'all_time'}) {
		return [ 0, $anchor, 'all time', 'year', 0 ];
	}
	if ($per && $per->{'length'}) {
		my $offset = 0;
		if (defined $per->{'scope'}) {
			$offset = &subs::_guide_inventory_scope_offset($per->{'scope'});
			$offset = 0 unless defined $offset;
		}
		my ($b, $e) = &subs::_guide_warehouse_offset_bounds($per->{'length'}, $offset, $anchor);
		my $label;
		if ($offset == 0) { $label = $per->{'length'} eq 'day' ? 'today' : 'this ' . $per->{'length'}; }
		elsif ($offset == -1) { $label = $per->{'length'} eq 'day' ? 'yesterday' : 'last ' . $per->{'length'}; }
		elsif ($offset == 1) { $label = $per->{'length'} eq 'day' ? 'tomorrow' : 'next ' . $per->{'length'}; }
		elsif ($offset < 0) { $label = abs($offset) . ' ' . $per->{'length'} . 's ago'; }
		else { $label = 'in ' . $offset . ' ' . $per->{'length'} . 's'; }
		return [ $b, $e, $label, $per->{'length'}, $offset ];
	}
	my ($b, $e) = &subs::_guide_warehouse_offset_bounds('month', 0, $anchor);
	return [ $b, $e, 'this month', 'month', 0 ];
}

# Money rows in a window, filtered as named. Vendor matching tokenises the
# spoken words so "corner shop" reaches both spellings in the ledger.
sub _guide_accounting_rows {
	my ($begin, $end, $filters) = @_;
	$filters = {} unless ref $filters eq 'HASH';
	my $where = "where kind = 'money' and type = 'transaction' and cast(timestamp as integer) >= ? and cast(timestamp as integer) < ?";
	my @args = ($begin, $end);
	if (defined $filters->{'movement'} && length $filters->{'movement'}) {
		my @movements = grep { length } split /,/, $filters->{'movement'};
		if (@movements == 1) {
			$where .= ' and movement = ?';
			push @args, $movements[0];
		}
		elsif (@movements) {
			$where .= ' and movement in (' . join(',', ('?') x @movements) . ')';
			push @args, @movements;
		}
	}
	foreach my $key (qw(account app project item)) {
		if (defined $filters->{$key} && length $filters->{$key}) {
			$where .= " and $key = ?";
			push @args, $filters->{$key};
		}
	}
	if (defined $filters->{'vendor'} && length $filters->{'vendor'}) {
		my $resolved = eval { &subs::guide_resolve_vendor($filters->{'vendor'}) };
		if (ref $resolved eq 'HASH' && $resolved->{'ok'}
			&& ref $resolved->{'target'} eq 'HASH'
			&& length($resolved->{'target'}->{'vendor'} // '')) {
			$where .= ' and vendor = ?';
			push @args, $resolved->{'target'}->{'vendor'};
		}
		elsif (ref $resolved eq 'HASH' && ($resolved->{'reason'} // '') eq 'ambiguous') {
			# Several vendors fit the spoken words: match none rather than
			# silently choosing one or broadening to every vendor.
			$where .= ' and 1 = 0';
		}
		else {
			my @tokens = grep { length } split /[\s_]+/, lc $filters->{'vendor'};
			if (@tokens) {
				$where .= ' and lower(vendor) like ?';
				push @args, '%' . join('%', @tokens) . '%';
			}
		}
	}
	my $rows = eval {
		&subs::db_query("select * from warehouse $where order by cast(timestamp as integer) desc", @args)->hashes;
	} || [];
	return $rows;
}

sub _guide_accounting_accounts {
	my $from_settings = eval {
		&subs::db_query("select distinct app from settings where setting in ('pos','mab') and value = 'account'")->hashes;
	} || [];
	my $from_rows = eval {
		&subs::db_query("select distinct account from warehouse where kind = 'money' and account is not null and account != '' and account != 'accounts_payable'")->hashes;
	} || [];
	my %seen;
	my @accounts;
	foreach my $row (@{$from_settings}) {
		push @accounts, $row->{'app'} if length($row->{'app'} // '') && !$seen{ $row->{'app'} }++;
	}
	foreach my $row (@{$from_rows}) {
		push @accounts, $row->{'account'} if length($row->{'account'} // '') && !$seen{ $row->{'account'} }++;
	}
	return [ sort @accounts ];
}

sub _guide_accounting_balance {
	my ($account, $anchor) = @_;
	my $anchors = eval {
		&subs::db_query(
			"select coalesce(sum(cast(total as real)),0) as total from appointments where type = 'transaction' and movement = 'inventory' and account = ? and cast(timestamp as integer) <= ?",
			$account, $anchor)->hashes;
	} || [];
	my $moves = eval {
		&subs::db_query(
			"select coalesce(sum(cast(total as real)),0) as total from warehouse where kind = 'money' and type = 'transaction' and account = ? and cast(timestamp as integer) <= ?",
			$account, $anchor)->hashes;
	} || [];
	return (($anchors->[0] ? $anchors->[0]->{'total'} : 0) || 0) + (($moves->[0] ? $moves->[0]->{'total'} : 0) || 0);
}

sub _guide_accounting_minimum {
	my ($account) = @_;
	my $settings = eval { &subs::settings_grabber({ app => $account }) } || {};
	return _guide_accounting_num($settings->{'minimum'}) || 0;
}

# Open payables at a moment, the panel's derivation without its read-time
# side effects: payable/advance rows less payments naming them, aged from
# the day each bill was written.
sub _guide_accounting_payables {
	my ($anchor) = @_;
	my $bills = eval {
		&subs::db_query(
			"select * from warehouse where kind = 'money' and type = 'transaction' and movement in ('payable','advance') and cast(timestamp as integer) <= cast(? as integer) order by timestamp",
			$anchor)->hashes;
	} || [];
	my $payments = eval {
		&subs::db_query(
			"select * from warehouse where kind = 'money' and type = 'transaction' and movement = 'payment' and cast(timestamp as integer) <= cast(? as integer)",
			$anchor)->hashes;
	} || [];
	my %settled;
	foreach my $p (@{$payments}) {
		next unless ($p->{'source_uuid'} // '') ne '';
		$settled{ $p->{'source_uuid'} } += abs(($p->{'total'} || 0) + 0);
	}
	my $returner = { rows => [], total => 0, count => 0, buckets => { current => 0, '31_60' => 0, '61_90' => 0, over_90 => 0 } };
	foreach my $bill (@{$bills}) {
		my $total = abs(($bill->{'total'} || 0) + 0);
		next if $total < 0.005;
		my $paid = $settled{ $bill->{'uuid'} } || 0;
		my $balance = $total - $paid;
		next if $balance <= 0.005;
		my $issued = ($bill->{'timestamp'} || 0) + 0;
		my $age = int(($anchor - $issued) / 86400000);
		$age = 0 if $age < 0;
		my $bucket = $age <= 30 ? 'current' : $age <= 60 ? '31_60' : $age <= 90 ? '61_90' : 'over_90';
		$returner->{'total'} += $balance;
		$returner->{'buckets'}->{$bucket} += $balance;
		$returner->{'count'}++;
		push @{$returner->{'rows'}}, {
			uuid => $bill->{'uuid'}, vendor => $bill->{'vendor'} // '', app => $bill->{'app'} // '',
			item => $bill->{'item'} // '', timestamp => $issued, age => $age, bucket => $bucket,
			total => $total, paid => $paid, balance => $balance,
		};
	}
	@{$returner->{'rows'}} = sort { $b->{'age'} <=> $a->{'age'} } @{$returner->{'rows'}};
	return $returner;
}

sub _guide_accounting_line {
	my ($row) = @_;
	my $total = ($row->{'total'} // 0) + 0;
	my $vendor = $row->{'vendor'} // '';
	if (length $vendor && $vendor =~ /_/) {
		my $formatted = eval { &subs::format_name($vendor) };
		$vendor = $formatted if defined $formatted && length $formatted;
	}
	my $what = $vendor ne '' ? $vendor
		: ($row->{'item'} // '') ne '' ? $row->{'item'}
		: ($row->{'app'} // '') ne '' ? $row->{'app'} : ($row->{'movement'} // 'transaction');
	my $text = _guide_accounting_when($row->{'timestamp'}) . ' ' . $what . ' ' . _guide_accounting_money($total);
	$text .= ' (' . $row->{'app'} . ')' if ($row->{'app'} // '') ne '' && ($row->{'app'} // '') ne $what;
	$text .= ' from ' . $row->{'account'} if ($row->{'account'} // '') ne '' && ($row->{'account'} // '') ne 'accounts_payable';
	$text .= ', ' . $row->{'item'} if ($row->{'item'} // '') ne '' && ($row->{'item'} // '') ne $what;
	$text .= ', ' . $row->{'project'} if ($row->{'project'} // '') ne '';
	return $text;
}

sub _guide_accounting_movement_word {
	my ($movement) = @_;
	return {
		expense => 'Spend', income => 'Income', payment => 'Payments made',
		refund => 'Refunds', transfer => 'Transfers', payable => 'Bills recorded',
		advance => 'Advances',
	}->{$movement} || 'Money moved';
}

# Answer one accounting question. $args: mode (balance, available,
# accounts, statement, breakdown, income, refunds, transfers, average,
# compare, bills, schedule, payments, biggest, networth, trial,
# receivables), account, vendor, app, project, movement, group, period,
# timestamp (the moment it is read at; now otherwise), count. Returns
# {ok, speech} or {ok => 0, error}.
sub guide_accounting_answer {
	my ($args) = @_;
	$args = {} unless ref $args eq 'HASH';
	my $clean = sub {
		my ($v) = @_;
		$v = '' unless defined $v && !ref $v;
		$v =~ s/^\s+|\s+$//g;
		return $v;
	};
	my $anchor = _guide_accounting_num($args->{'timestamp'});
	$anchor = &subs::rightNow() unless defined $anchor && $anchor > 0;

	my $mode = lc($clean->($args->{'mode'}));
	$mode =~ s/\s+/_/g;
	$mode = 'balance' unless length $mode;
	$mode = 'bills' if $mode eq 'payables' || $mode eq 'owed';
	$mode = 'payments' if $mode eq 'paid';
	$mode = 'networth' if $mode eq 'net_worth';
	my %known = map { $_ => 1 } qw(
		balance available accounts statement breakdown income refunds transfers
		average compare bills schedule payments biggest networth trial receivables
	);
	return { ok => 0, error => 'I could not read that accounting question.' } unless $known{$mode};

	my $account_words = $clean->($args->{'account'});
	my $accounts = _guide_accounting_accounts();
	my $account;
	if (length $account_words) {
		my $key = eval { &subs::unformat_name($account_words) } || $account_words;
		($account) = grep { $_ eq $key } @{$accounts};
		if (!defined $account) {
			foreach my $candidate (@{$accounts}) {
				my $spoken = eval { &subs::format_name($candidate) } // '';
				if (lc($spoken) eq lc($account_words)) { $account = $candidate; last; }
			}
		}
		return { ok => 1, speech => 'There is no account called ' . $account_words . '.' } unless defined $account;
	}

	if ($mode eq 'balance' || $mode eq 'available' || $mode eq 'accounts') {
		my @named = defined $account ? ($account) : @{$accounts};
		return { ok => 1, speech => 'No accounts are set up yet.' } unless @named;
		my @spoken;
		my $total_available = 0;
		foreach my $acct (@named) {
			my $balance = _guide_accounting_balance($acct, $anchor);
			if ($mode eq 'available') {
				my $available = $balance - _guide_accounting_minimum($acct);
				$total_available += $available;
				push @spoken, _guide_accounting_money($available) . ' available in ' . $acct;
			}
			else {
				push @spoken, $acct . ' ' . _guide_accounting_money($balance);
			}
		}
		if ($mode eq 'available' && !defined $account) {
			return { ok => 1, speech => _guide_accounting_money($total_available) . ' available in total (' . join(', ', @spoken) . ').' };
		}
		my $prefix = $mode eq 'accounts' ? 'Accounts: ' : '';
		return { ok => 1, speech => $prefix . join(', ', @spoken) . '.' };
	}

	if ($mode eq 'trial') {
		my $trial = eval { &subs::accounting_trial_balance($anchor) };
		return { ok => 1, speech => 'The trial balance cannot be read yet.' } unless $trial && ref $trial eq 'HASH';
		my $when = _guide_accounting_when($anchor);
		my $difference = ($trial->{'difference'} || 0) + 0;
		if (abs($difference) <= 0.005) {
			return { ok => 1, speech => 'Trial balance at ' . $when . ': debits ' . _guide_accounting_money($trial->{'debit_total'} || 0)
				. ', credits ' . _guide_accounting_money($trial->{'credit_total'} || 0) . ' - balanced across ' . ($trial->{'entries'} || 0) . (($trial->{'entries'} || 0) == 1 ? ' entry.' : ' entries.') };
		}
		return { ok => 1, speech => 'Trial balance at ' . $when . ': out of balance by ' . _guide_accounting_money(abs($difference))
			. ' (debits ' . _guide_accounting_money($trial->{'debit_total'} || 0) . ', credits ' . _guide_accounting_money($trial->{'credit_total'} || 0) . ').' };
	}

	if ($mode eq 'receivables') {
		my $docs = eval {
			&subs::db_query("select * from appointments where type = 'invoice' and cast(timestamp as integer) <= cast(? as integer) order by timestamp", $anchor)->hashes;
		} || [];
		my ($count, $total) = (0, 0);
		my @rows;
		foreach my $doc (@{$docs}) {
			my $data = eval { decode_json($doc->{'data'} // '') } || {};
			my $numbers = $data->{'numbers'} || {};
			my $paid = 0;
			foreach my $p (@{ $data->{'payments'} || [] }) {
				$paid += (($p->{'amount'} || 0) + 0);
			}
			my $balance = defined $numbers->{'balance'} ? ($numbers->{'balance'} + 0) : (($numbers->{'total'} || 0) + 0) - $paid;
			next if $balance <= 0.005;
			$count++;
			$total += $balance;
			push @rows, { app => $doc->{'app'} // '', balance => $balance, timestamp => ($doc->{'timestamp'} || 0) + 0, id => $data->{'id'} // '' };
		}
		return { ok => 1, speech => 'Nothing is owed to you on open invoices.' } unless $count;
		my @spoken = map {
			_guide_accounting_when($_->{'timestamp'}) . ' ' . $_->{'app'} . ' ' . _guide_accounting_money($_->{'balance'})
				. ((($_->{'id'} // '') ne '') ? ' (' . $_->{'id'} . ')' : '')
		} @rows;
		return { ok => 1, speech => $count . ' open invoice' . ($count == 1 ? '' : 's') . ' owing ' . _guide_accounting_money($total) . ': ' . join('; ', @spoken) . '.' };
	}

	if ($mode eq 'schedule') {
		my $raw = eval { &subs::setting_grabber({ app => 'budget', setting => 'payable_schedules' }) };
		my $list = eval { decode_json($raw // '[]') } || [];
		$list = [ grep { ref $_ eq 'HASH' } @{$list} ];
		my $vendor_words = lc($clean->($args->{'vendor'}));
		if (length $vendor_words) {
			my $resolved = eval { &subs::guide_resolve_vendor($vendor_words) };
			if (ref $resolved eq 'HASH' && $resolved->{'ok'}
				&& ref $resolved->{'target'} eq 'HASH'
				&& length($resolved->{'target'}->{'vendor'} // '')) {
				my $want = lc($resolved->{'target'}->{'vendor'});
				$list = [ grep { lc($_->{'vendor'} // '') eq $want } @{$list} ];
			}
			elsif (ref $resolved eq 'HASH' && ($resolved->{'reason'} // '') eq 'ambiguous') {
				$list = [];
			}
			else {
				my @tokens = grep { length } split /[\s_]+/, $vendor_words;
				$list = [ grep {
					my $hay = lc(join ' ', ($_->{'vendor'} // ''), ($_->{'item'} // ''), ($_->{'app'} // ''));
					my $ok = 1;
					$ok = 0 if grep { index($hay, $_) < 0 } @tokens;
					$ok;
				} @{$list} ];
			}
			return { ok => 1, speech => 'No bill schedule for ' . $clean->($args->{'vendor'}) . '.' } unless @{$list};
		}
		return { ok => 1, speech => 'No bill schedules are set.' } unless @{$list};
		my @sorted = sort {
			((($a->{'next'} || 0) == 0) <=> (($b->{'next'} || 0) == 0))
				|| ((($a->{'next'} || 0) + 0) <=> (($b->{'next'} || 0) + 0))
		} @{$list};
		my @spoken;
		foreach my $s (@sorted) {
			my $when = ($s->{'next'} || 0) > 0 ? 'next ' . _guide_accounting_when($s->{'next'} + 0) : 'finished';
			my $every = ($s->{'every'} // '') ne '' ? 'every ' . $s->{'every'}
				: (ref $s->{'dates'} eq 'ARRAY' && @{$s->{'dates'}}) ? scalar(@{$s->{'dates'}}) . ' dates left' : '';
			push @spoken, ($s->{'vendor'} || 'a bill') . ' ' . _guide_accounting_money(($s->{'amount'} || 0) + 0)
				. ' - ' . $when . (($every ne '') ? ' (' . $every . ')' : '');
		}
		return { ok => 1, speech => 'Bill schedules: ' . join('; ', @spoken) . '.' };
	}

	# The windowed modes.
	my $period = $clean->($args->{'period'});
	my ($begin, $end, $window_label, $length, $offset) = @{ _guide_accounting_period($period, $anchor) };
	my $app_words = $clean->($args->{'app'});
	my $project_words = $clean->($args->{'project'});
	my $vendor_words = $clean->($args->{'vendor'});
	my %filters;
	$filters{'account'} = $account if defined $account;
	$filters{'app'} = eval { &subs::unformat_name($app_words) } || $app_words if length $app_words;
	$filters{'project'} = eval { &subs::unformat_name($project_words) } || $project_words if length $project_words;
	$filters{'vendor'} = $vendor_words if length $vendor_words;
	my $movement = lc($clean->($args->{'movement'}));
	$movement =~ s/\s+/_/g;
	$movement = 'expense' if ($mode eq 'breakdown' || $mode eq 'average') && !length $movement;
	my $movement_word = _guide_accounting_movement_word($movement);
	my $count = _guide_accounting_num($args->{'count'});
	$count = 5 unless defined $count && $count >= 1;
	$count = 20 if $count > 20;

	if ($mode eq 'bills') {
		my $payables = _guide_accounting_payables($anchor);
		my @rows = @{ $payables->{'rows'} || [] };
		if (length $vendor_words) {
			my $resolved = eval { &subs::guide_resolve_vendor($vendor_words) };
			if (ref $resolved eq 'HASH' && $resolved->{'ok'}
				&& ref $resolved->{'target'} eq 'HASH'
				&& length($resolved->{'target'}->{'vendor'} // '')) {
				my $want = lc($resolved->{'target'}->{'vendor'});
				@rows = grep { lc($_->{'vendor'} // '') eq $want } @rows;
			}
			elsif (ref $resolved eq 'HASH' && ($resolved->{'reason'} // '') eq 'ambiguous') {
				@rows = ();
			}
			else {
				my $needle = lc $vendor_words;
				@rows = grep { lc($_->{'vendor'} // '') =~ /\Q$needle\E/ } @rows;
			}
		}
		return { ok => 1, speech => 'Nothing is owed on open bills.' } unless @rows;
		my $total = 0;
		$total += $_->{'balance'} foreach @rows;
		my %buckets;
		$buckets{ $_->{'bucket'} } += $_->{'balance'} foreach @rows;
		my $oldest = $rows[0];
		my $speech = scalar(@rows) . ' open bill' . (@rows == 1 ? '' : 's') . ' totaling ' . _guide_accounting_money($total)
			. ' (current ' . _guide_accounting_money($buckets{'current'} || 0)
			. ', 31-60 ' . _guide_accounting_money($buckets{'31_60'} || 0)
			. ', 61-90 ' . _guide_accounting_money($buckets{'61_90'} || 0)
			. ', over 90 ' . _guide_accounting_money($buckets{'over_90'} || 0) . ')';
		$speech .= '; oldest is ' . ($oldest->{'vendor'} ne '' ? $oldest->{'vendor'} : $oldest->{'app'}) . ' ' . _guide_accounting_money($oldest->{'balance'}) . ', ' . $oldest->{'age'} . ' days old' if $oldest;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'networth') {
		my $assets = 0;
		foreach my $acct (@{$accounts}) {
			my $balance = _guide_accounting_balance($acct, $anchor);
			$assets += $balance if $balance > 0;
		}
		my $payables = _guide_accounting_payables($anchor);
		my $liabilities = $payables->{'total'} || 0;
		return { ok => 1, speech => 'Net worth: ' . _guide_accounting_money($assets - $liabilities)
			. ' (assets ' . _guide_accounting_money($assets) . ' less ' . _guide_accounting_money($liabilities) . ' owed on open bills).' };
	}

	$filters{'movement'} = $movement if length $movement;
	$filters{'movement'} = 'expense' if $mode eq 'breakdown' && !length $movement;

	if ($mode eq 'statement' || $mode eq 'payments') {
		$filters{'movement'} = 'payment' if $mode eq 'payments' && !length $movement;
		my $rows = _guide_accounting_rows($begin, $end, \%filters);
		my $noun = $mode eq 'payments' ? 'Payments made' : 'Statement';
		return { ok => 1, speech => 'No transactions ' . (lcfirst $window_label) . '.' } unless @{$rows};
		my @spoken = map { _guide_accounting_line($_) } @{$rows}[0 .. (@{$rows} < $count ? $#{$rows} : $count - 1)];
		my $speech = $noun . ' ' . $window_label . ': ' . join('; ', @spoken);
		$speech .= '; and ' . (@{$rows} - $count) . ' more' if @{$rows} > $count;
		return { ok => 1, speech => $speech . '.' };
	}

	if ($mode eq 'breakdown') {
		my $group = lc($clean->($args->{'group'}));
		$group = 'vendor' unless $group =~ /^(?:account|vendor|app|project|movement|item)$/;
		my $rows = _guide_accounting_rows($begin, $end, \%filters);
		my (%totals, %counts);
		foreach my $row (@{$rows}) {
			my $key = $row->{$group} // '';
			$key = '(no vendor)' if $group eq 'vendor' && $key eq '';
			$key = '(no item)' if $group eq 'item' && $key eq '';
			$key = '(none)' if $group eq 'project' && $key eq '';
			$totals{$key} += abs(($row->{'total'} || 0) + 0);
			$counts{$key}++;
		}
		return { ok => 1, speech => 'Nothing recorded ' . (lcfirst $window_label) . '.' } unless keys %totals;
		my @keys = sort { $totals{$b} <=> $totals{$a} } keys %totals;
		@keys = @keys[0 .. 7] if @keys > 8;
		my @spoken = map { $_ . ' ' . _guide_accounting_money($totals{$_}) . ' (' . $counts{$_} . ')' } @keys;
		return { ok => 1, speech => $movement_word . ' by ' . $group . ' ' . $window_label . ': ' . join(', ', @spoken) . '.' };
	}

	if ($mode eq 'compare') {
		my $mov = length $movement ? $movement : 'expense';
		$filters{'movement'} = $mov;
		my $span = $end - $begin;
		my $rows1 = _guide_accounting_rows($begin, $end, \%filters);
		my $rows2 = _guide_accounting_rows($begin - $span, $begin, \%filters);
		my $sum = sub { my $t = 0; $t += abs(($_->{'total'} || 0) + 0) foreach @{$_[0]}; return $t; };
		my $v1 = $sum->($rows1);
		my $v2 = $sum->($rows2);
		my $word = _guide_accounting_movement_word($mov);
		my $speech = $word . ' ' . $window_label . ': ' . _guide_accounting_money($v1) . ' vs ' . _guide_accounting_money($v2) . ' in the period before';
		my $diff = $v1 - $v2;
		if ($diff == 0) {
			$speech .= sprintf(', unchanged (%s difference)', _guide_accounting_money(0));
		}
		elsif ($v2 != 0) {
			my $pct = 100 * $diff / abs($v2);
			if ($diff > 0) { $speech .= sprintf(', up %.0f%% (%s more)', $pct, _guide_accounting_money($diff)); }
			else { $speech .= sprintf(', down %.0f%% (%s less)', abs($pct), _guide_accounting_money(abs($diff))); }
		}
		else {
			$speech .= ', up from nothing (' . _guide_accounting_money($diff) . ' more)';
		}
		return { ok => 1, speech => $speech . '.' };
	}

	# Totals by movement: income, refunds, transfers, averages.
	$filters{'movement'} = 'income' if $mode eq 'income' && !length $movement;
	$filters{'movement'} = 'refund' if $mode eq 'refunds' && !length $movement;
	$filters{'movement'} = 'transfer' if $mode eq 'transfers' && !length $movement;
	$filters{'movement'} = 'expense' if $mode eq 'average' && !length $movement;
	my $rows = _guide_accounting_rows($begin, $end, \%filters);
	my $total = 0;
	$total += abs(($_->{'total'} || 0) + 0) foreach @{$rows};
	my $n = scalar @{$rows};

	if ($mode eq 'income') {
		return { ok => 1, speech => 'No income ' . (lcfirst $window_label) . '.' } unless $n;
		my $speech = 'Income ' . $window_label . ': ' . _guide_accounting_money($total) . ' across ' . $n . ' receipt' . ($n == 1 ? '' : 's');
		$speech .= ', averaging ' . _guide_accounting_money($total / $n) . ' each' if $n > 1;
		return { ok => 1, speech => $speech . '.' };
	}
	if ($mode eq 'refunds') {
		return { ok => 1, speech => 'No refunds ' . (lcfirst $window_label) . '.' } unless $n;
		return { ok => 1, speech => 'Refunds ' . $window_label . ': ' . _guide_accounting_money($total) . ' back across ' . $n . ' refund' . ($n == 1 ? '' : 's') . '.' };
	}
	if ($mode eq 'transfers') {
		my $moved = 0;
		$moved += ($_->{'total'} + 0) foreach grep { ($_->{'total'} || 0) > 0 } @{$rows};
		return { ok => 1, speech => 'No transfers ' . (lcfirst $window_label) . '.' } unless $n;
		return { ok => 1, speech => 'Transfers ' . $window_label . ': ' . _guide_accounting_money($moved) . ' moved across ' . $n . ' transfer row' . ($n == 1 ? '' : 's') . '.' };
	}
	if ($mode eq 'average') {
		return { ok => 1, speech => 'Nothing recorded ' . (lcfirst $window_label) . '.' } unless $n;
		my $days = ($end - $begin) / 86400000;
		my $speech = $movement_word . ' ' . $window_label . ': ' . _guide_accounting_money($total) . ' across ' . $n . ' row' . ($n == 1 ? '' : 's');
		$speech .= ', averaging ' . _guide_accounting_money($total / $n) . ' each';
		$speech .= ' (' . _guide_accounting_money($total / $days) . ' a day)' if $days > 0;
		return { ok => 1, speech => $speech . '.' };
	}
	if ($mode eq 'biggest') {
		my $want = length $movement ? $movement : 'expense';
		my @candidates = grep { ($_->{'movement'} // '') eq $want } @{$rows};
		@candidates = sort { abs($b->{'total'} || 0) <=> abs($a->{'total'} || 0) } @candidates;
		return { ok => 1, speech => 'No expenses ' . (lcfirst $window_label) . '.' } unless @candidates;
		my $row = $candidates[0];
		return { ok => 1, speech => 'Biggest ' . $want . ' ' . $window_label . ': ' . _guide_accounting_money(abs(($row->{'total'} || 0) + 0))
			. ' at ' . _guide_accounting_line($row) . '.' };
	}

	return { ok => 0, error => 'I could not read that accounting question.' };
}

1;
