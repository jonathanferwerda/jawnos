package subs;

# App-agnostic batch plan engine for Guide program steps. An app registers a
# handler for one action (app/do); the engine walks top-level `action => 'app'`
# steps, normalizes and labels each handled step, and reports what a person is
# about to confirm. The engine knows nothing about Budget itself: the Budget
# handlers below are ordinary registrations, and a new app (Studio, Marker, ...)
# only calls batch_plan_register.
#
# Loaded on demand by lib/JawnOS/Domain/Loader.pm.
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'experimental::args_array_with_signatures';

our %batch_plan_handlers;
our %batch_plan_meta;
our @batch_plan_order;

# Register (or replace) the handler for one app action. A handler is a hashref:
#   normalize => sub($params, $entry) -> { ok => 1, params => \%normalized }
#                                     | { ok => 0, error => '...' }
#   label     => sub($params, $entry) -> 'human line'
#   validate  => sub(...)             (optional, kept for the caller)
sub batch_plan_register($app, $do, $handler) {
	die "batch_plan_register: app is required\n" unless defined $app && !ref $app && length $app;
	die "batch_plan_register: do is required\n" unless defined $do && !ref $do && length $do;
	die "batch_plan_register: handler must be a hashref\n" unless ref $handler eq 'HASH';
	my $key = "$app\0$do";
	if (!exists $batch_plan_handlers{$key}) {
		push @batch_plan_order, $key;
		$batch_plan_meta{$key} = [ $app, $do ];
	}
	$batch_plan_handlers{$key} = $handler;
	return $handler;
}

sub batch_plan_handler($app, $do) {
	return undef unless defined $app && !ref $app && defined $do && !ref $do;
	return $batch_plan_handlers{"$app\0$do"};
}

# Every registered kind as { app => ..., do => ... }, in registration order.
# With an app name, only that app's entries. A list in list context, an
# arrayref in scalar context.
sub batch_plan_kinds($app = undef) {
	my @out;
	for my $key ( @batch_plan_order ) {
		my ($entry_app, $do) = @{ $batch_plan_meta{$key} || [] };
		next unless defined $entry_app && defined $do;
		next if defined $app && !ref $app && $entry_app ne $app;
		next unless exists $batch_plan_handlers{$key};
		push @out, { app => $entry_app, do => $do };
	}
	return wantarray ? @out : \@out;
}

sub _batch_plan_trim_params($params) {
	return unless ref $params eq 'HASH';
	for my $key ( keys %{$params} ) {
		my $value = $params->{$key};
		next unless defined $value && !ref $value;
		$value =~ s/^\s+|\s+$//g;
		$params->{$key} = $value;
	}
	return;
}

# A money figure as a number, or undef when it is not numeric. Currency signs,
# commas and spaces are dropped; a bare number must remain.
sub _batch_plan_number($raw) {
	return undef unless defined $raw && !ref $raw;
	my $text = "$raw";
	$text =~ s/^\s+|\s+$//g;
	return undef unless length $text;
	$text =~ s/[\$,\s]//g;
	return undef unless $text =~ /^[-+]?(?:\d+(?:\.\d*)?|\.\d+)$/;
	return 0 + $text;
}

sub _batch_plan_money($amount) {
	my $value = defined $amount && !ref $amount ? $amount : 0;
	$value =~ s/[^0-9.\-]//g;
	$value = 0 unless length $value && $value =~ /^-?(?:\d+(?:\.\d*)?|\.\d+)$/;
	return sprintf('$%.2f', abs($value + 0));
}

sub _batch_plan_budget_record_spend_normalize($params, $entry) {
	$params = {} unless ref $params eq 'HASH';
	_batch_plan_trim_params($params);

	my $movement = lc($params->{'movement'} // '');
	$params->{'movement'} = $movement;
	return { ok => 0, error => 'Choose a movement: income, expense or transfer.' }
		unless $movement eq 'income' || $movement eq 'expense' || $movement eq 'transfer';

	my $account = $params->{'account'} // '';
	return { ok => 0, error => 'Choose an account.' } unless length $account;

	my $app = $params->{'app'} // '';
	return { ok => 0, error => 'Choose an app for the transaction.' } unless length $app;

	if ($movement eq 'transfer') {
		my $raw;
		for my $key (qw(transfer_amount total amount)) {
			my $candidate = $params->{$key};
			next unless defined $candidate && !ref $candidate && length $candidate;
			$raw = $candidate;
			last;
		}
		my $amount = _batch_plan_number($raw);
		return { ok => 0, error => 'Enter the amount to transfer.' }
			unless defined $amount && $amount > 0;
		my $to_account = $params->{'to_account'} // '';
		return { ok => 0, error => 'Choose a different account to receive the transfer.' }
			unless length $to_account;
		return { ok => 0, error => 'Choose a different account to receive the transfer.' }
			if $to_account eq $account;
		$params->{'transfer_amount'} = $amount;
		# The app action requires total even though the route ignores it for a
		# transfer; keep it equal to the one transfer figure.
		$params->{'total'} = $amount;
		return { ok => 1, params => $params };
	}

	my $total = _batch_plan_number($params->{'total'});
	return { ok => 0, error => 'Enter the amount.' } unless defined $total;
	$total = $movement eq 'expense' ? -abs($total) : abs($total);
	$params->{'total'} = $total;

	if (defined $params->{'amount'} && !ref $params->{'amount'} && length $params->{'amount'}) {
		my $amount = _batch_plan_number($params->{'amount'});
		return { ok => 0, error => 'Enter a valid amount.' } unless defined $amount;
		$amount = $movement eq 'expense' ? -abs($amount) : abs($amount);
		$params->{'amount'} = $amount;
	}
	return { ok => 1, params => $params };
}

sub _batch_plan_budget_record_spend_label($params, $entry) {
	my $movement = lc($params->{'movement'} // '');
	my $account = $params->{'account'} // '';
	my $app = $params->{'app'} // '';
	if ($movement eq 'transfer') {
		my $figure = $params->{'transfer_amount'};
		$figure = $params->{'total'} unless defined $figure && length $figure;
		return 'transfer ' . _batch_plan_money($figure)
			. " from $account to " . ($params->{'to_account'} // '');
	}
	my $figure = _batch_plan_money($params->{'total'});
	my $tail = length $app ? " ($app)" : '';
	return $movement eq 'income'
		? "income $figure to $account$tail"
		: "expense $figure from $account$tail";
}

sub _batch_plan_budget_pay_bill_normalize($params, $entry) {
	$params = {} unless ref $params eq 'HASH';
	_batch_plan_trim_params($params);

	my $account = $params->{'account'} // '';
	return { ok => 0, error => 'Choose an account to pay from.' } unless length $account;

	my $uuid = $params->{'uuid'} // '';
	my $vendor = $params->{'vendor'} // '';
	return { ok => 0, error => 'Choose a bill to pay.' }
		unless length $uuid || length $vendor;

	if (defined $params->{'amount'} && !ref $params->{'amount'} && length $params->{'amount'}) {
		my $amount = _batch_plan_number($params->{'amount'});
		return { ok => 0, error => 'Enter a positive amount.' }
			unless defined $amount && $amount > 0;
		$params->{'amount'} = $amount;
	}
	# date and the other route params are preserved as given.
	return { ok => 1, params => $params };
}

sub _batch_plan_budget_pay_bill_label($params, $entry) {
	my $who = length($params->{'vendor'} // '') ? $params->{'vendor'} : ($params->{'uuid'} // '');
	my $amount = defined $params->{'amount'} && length $params->{'amount'}
		? _batch_plan_money($params->{'amount'}) . ' ' : '';
	return "pay ${amount}from " . ($params->{'account'} // '') . " toward $who";
}

sub _batch_plan_budget_record_payable_normalize($params, $entry) {
	$params = {} unless ref $params eq 'HASH';
	_batch_plan_trim_params($params);

	my $vendor = $params->{'vendor'} // '';
	return { ok => 0, error => 'Who is the bill owed to?' } unless length $vendor;

	my $total = _batch_plan_number($params->{'total'});
	return { ok => 0, error => 'Enter the amount owed.' }
		unless defined $total && $total > 0;
	$params->{'total'} = $total;
	# app, item, tax, date and currency are preserved as given.
	return { ok => 1, params => $params };
}

sub _batch_plan_budget_record_payable_label($params, $entry) {
	return 'bill ' . _batch_plan_money($params->{'total'})
		. ' from ' . ($params->{'vendor'} // '');
}

# Prepare a Guide program's top-level steps for confirmation. Handled app steps
# are normalized and labelled; every other step is left untouched. Step indexes
# are 1-based, matching the executor's "Step N" wording.
sub batch_plan_prepare_steps($steps, $opts = undef) {
	return { ok => 0, error => 'No program steps were given.' }
		unless ref $steps eq 'ARRAY';

	my @entries;
	my @prepared;
	my $changed = 0;

	for my $offset ( 0 .. $#{$steps} ) {
		my $step = $steps->[$offset];
		unless (ref $step eq 'HASH' && ($step->{'action'} // '') eq 'app') {
			push @prepared, $step;
			next;
		}
		my $handler = batch_plan_handler($step->{'app'}, $step->{'do'});
		unless (ref $handler eq 'HASH') {
			push @prepared, $step;
			next;
		}

		my $index = $offset + 1;
		my $entry = {
			index    => $index,
			app      => $step->{'app'},
			do       => $step->{'do'},
			evidence => $step->{'evidence'},
		};
		my $copy = ref $step->{'params'} eq 'HASH' ? { %{ $step->{'params'} } } : {};

		my $normalized = $copy;
		if (ref $handler->{'normalize'} eq 'CODE') {
			my $result = eval { $handler->{'normalize'}->($copy, $entry) };
			if ($@) {
				my $err = "$@";
				$err =~ s/^\s+|\s+$//g;
				return { ok => 0, error => "Step $index: $err" };
			}
			unless (ref $result eq 'HASH' && $result->{'ok'}) {
				my $err = ref $result eq 'HASH' && defined $result->{'error'} && length $result->{'error'}
					? $result->{'error'} : 'the step could not be prepared';
				return { ok => 0, error => "Step $index: $err" };
			}
			$normalized = ref $result->{'params'} eq 'HASH' ? $result->{'params'} : $copy;
		}

		my $label = '';
		if (ref $handler->{'label'} eq 'CODE') {
			my $text = eval { $handler->{'label'}->($normalized, $entry) };
			if ($@) {
				my $err = "$@";
				$err =~ s/^\s+|\s+$//g;
				return { ok => 0, error => "Step $index: $err" };
			}
			$label = defined $text ? "$text" : '';
		}

		$entry->{'label'} = $label;
		$entry->{'params'} = { %{$normalized} };
		push @entries, $entry;

		my %next = %{$step};
		$next{'params'} = { %{$normalized} };
		push @prepared, \%next;
		$changed = 1;
	}

	my $preview = join('; ', map { $_->{'label'} } @entries);
	return {
		ok      => 1,
		steps   => $changed ? \@prepared : $steps,
		entries => \@entries,
		preview => $preview,
		changed => $changed,
	};
}

sub _batch_plan_register_builtins {
	batch_plan_register('budget', 'record_spend', {
		normalize => \&_batch_plan_budget_record_spend_normalize,
		label     => \&_batch_plan_budget_record_spend_label,
	});
	batch_plan_register('budget', 'pay_bill', {
		normalize => \&_batch_plan_budget_pay_bill_normalize,
		label     => \&_batch_plan_budget_pay_bill_label,
	});
	batch_plan_register('budget', 'record_payable', {
		normalize => \&_batch_plan_budget_record_payable_normalize,
		label     => \&_batch_plan_budget_record_payable_label,
	});
	return;
}

_batch_plan_register_builtins();

1;
