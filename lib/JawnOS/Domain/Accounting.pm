package subs;

# Accounting: extracted from subroutines.pl (package subs). Loaded on
# demand by lib/JawnOS/Domain/Loader.pm.
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'experimental::args_array_with_signatures';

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

# --- Double-entry journal ---------------------------------------------------
# A chart of accounts seeded from the money accounts and the apps that carry
# income and expenses, and a journal that posts every money move once with the
# other side on the account that earned or spent it. The journal is derived: a
# rebuild is deterministic (every entry is keyed by its source row's uuid), and
# both tables stay off the sync list, so each machine builds its own from the
# data it already holds.
our %accounting_account_cache;
our $database;
our $device;
our $gb;
our %m;

# Rebuild the whole journal from the ledger and the documents. Every entry is
# keyed by its source uuid, so the same data always yields the same journal.
sub accounting_journal_rebuild {
	&db_query('delete from journal');
	%accounting_account_cache = ();
	my %bank;
	my $account_rows = &db_query("select distinct(app) as app from settings where setting in ('pos','mab') and value='account' order by app")->hashes || [];
	foreach my $row ( @{$account_rows} ) { $bank{$row->{'app'}} = &accounting_bank_account($row->{'app'}); }
	my $ar = &accounting_account_ensure(1100, 'Accounts Receivable', 'asset', 'debit', '');
	my $inventory = &accounting_account_ensure(1200, 'Inventory', 'asset', 'debit', '');
	my $clearing = &accounting_account_ensure(1900, 'Transfers Clearing', 'asset', 'debit', '');
	my $ap = &accounting_account_ensure(2000, 'Accounts Payable', 'liability', 'credit', '');
	my $tax_account = &accounting_account_ensure(2100, 'Sales Tax Payable', 'liability', 'credit', '');
	my $equity = &accounting_account_ensure(3000, 'Opening Balance Equity', 'equity', 'credit', '');
	my $adjust = &accounting_account_ensure(3900, 'Balance Adjustments', 'equity', 'credit', '');
	my $cogs = &accounting_account_ensure(6000, 'Cost of Goods Sold', 'expense', 'debit', '');
	$bank{'accounts_payable'} = $ap;
	# only an item the warehouse actually stocks is inventory; a personal vape
	# purchase stays an expense
	my %stocked;
	my $stock_items = &db_query("select distinct(item) as item from warehouse where kind='stock' and item is not null and item != ''")->hashes || [];
	foreach my $row ( @{$stock_items} ) { $stocked{$row->{'item'}} = 1; }
	my (%inv_qty,%inv_value);

	my $money = &db_query("select * from warehouse where kind='money' and type='transaction' and movement != 'inventory' order by cast(timestamp as integer)")->hashes || [];
	my $invoices = &db_query("select * from appointments where type='invoice' order by cast(timestamp as integer)")->hashes || [];
	my $anchors = &db_query("select * from appointments where movement='inventory' and type='transaction' order by cast(timestamp as integer)")->hashes || [];

	# a transaction that settles an invoice is cash against the receivable, not
	# new revenue; the invoice itself carried the revenue
	my %pay_of;
	foreach my $inv ( @{$invoices} ) {
		my $data = eval { decode_json $inv->{'data'} } || {};
		foreach my $p ( @{$data->{'payments'} || []} ) {
			$pay_of{$p->{'appt_uuid'}} = 1 if $p->{'appt_uuid'};
		}
	}

	# pair the two legs of a transfer when both are present; an unpaired leg
	# posts against the clearing account and shows up there
	my %transfer;
	foreach my $m ( @{$money} ) { $transfer{$m->{'uuid'}} = $m if (($m->{'movement'} || '') eq 'transfer'); }
	my %paired;
	my @pairs;
	foreach my $m ( @{$money} ) {
		next unless (($m->{'movement'} || '') eq 'transfer');
		next if $paired{$m->{'uuid'}};
		my $other;
		if ($m->{'source_uuid'} && $transfer{$m->{'source_uuid'}} && !$paired{$m->{'source_uuid'}}) {
			$other = $transfer{$m->{'source_uuid'}};
		}
		next unless $other;
		$paired{$m->{'uuid'}} = 1;
		$paired{$other->{'uuid'}} = 1;
		my ($neg,$pos) = (($m->{'total'} || 0) < 0) ? ($m,$other) : ($other,$m);
		push @pairs, { neg => $neg, pos => $pos };
	}

	my @events;
	foreach my $pair ( @pairs ) { push @events, [ ($pair->{'neg'}->{'timestamp'} || 0) + 0, 0, 'pair', $pair ]; }
	foreach my $m ( @{$money} ) { push @events, [ ($m->{'timestamp'} || 0) + 0, 0, 'money', $m ] unless $paired{$m->{'uuid'}}; }
	foreach my $inv ( @{$invoices} ) { push @events, [ ($inv->{'timestamp'} || 0) + 0, 1, 'invoice', $inv ]; }
	foreach my $a ( @{$anchors} ) { push @events, [ ($a->{'timestamp'} || 0) + 0, 2, 'anchor', $a ]; }
	@events = sort { $a->[0] <=> $b->[0] || $a->[1] <=> $b->[1] } @events;

	my $lines = 0;
	foreach my $event ( @events ) {
		my ($ts,$pri,$kind,$row) = @{$event};
		if ($kind eq 'money') {
			my $account = $row->{'account'} || '';
			next unless length $account;
			my $code = $bank{$account} ||= &accounting_bank_account($account);
			my $movement = $row->{'movement'} || '';
			my $total = ($row->{'total'} || 0) + 0;
			my $app = $row->{'app'} || 'unknown';
			my $item = $row->{'item'} || '';
			# quantity follows the goods, so a sale is negative; the cost of
			# goods sold uses the amount moved, not its direction
			my $qty = abs(($row->{'quantity'} || 0) + 0);
			my $entry = 'm-' . $row->{'uuid'};
			my @lines;
			if ($pay_of{$row->{'uuid'}}) {
				@lines = $total >= 0
					? ([$code,$total,0],[$ar,0,$total])
					: ([$ar,abs($total),0],[$code,0,abs($total)]);
			}
			elsif ($movement eq 'income') {
				if ($total >= 0) {
					my $tax_part = ($row->{'tax'} || 0) + 0;
					$tax_part = 0 if $tax_part < 0;
					my $revenue = $total - $tax_part;
					push @lines, [$code,$total,0], [&accounting_app_account($app,'income'),0,$revenue];
					push @lines, [$tax_account,0,$tax_part] if $tax_part > 0.004;
					# a stocked item sold carries its cost out of inventory
					if ($stocked{$item} && $qty > 0) {
						my $average = $inv_qty{$item} > 0 ? $inv_value{$item} / $inv_qty{$item} : 0;
						my $sold_cost = $average * $qty;
						if ($sold_cost > 0.004) {
							push @lines, [$cogs,$sold_cost,0], [$inventory,0,$sold_cost];
							$inv_qty{$item} -= $qty;
							$inv_value{$item} -= $sold_cost;
						}
					}
				}
				else {
					@lines = ([&accounting_app_account($app,'income'),abs($total),0],[$code,0,abs($total)]);
				}
			}
			elsif ($movement eq 'expense') {
				if ($total <= 0) {
					# the tax in the price is an input credit against the tax
					# collected, so the expense carries the net and the tax account
					# carries the tax
					my $tax_part = abs(($row->{'tax'} || 0) + 0);
					my $cost = abs($total) - $tax_part;
					$cost = 0 if $cost < 0;
					if ($stocked{$item} && $qty > 0) {
						# a stocked purchase adds to inventory, not to the expense
						push @lines, [$inventory,$cost,0];
						$inv_qty{$item} += $qty;
						$inv_value{$item} += $cost;
					}
					else {
						push @lines, [&accounting_app_account($app,'expense'),$cost,0];
					}
					push @lines, [$tax_account,$tax_part,0] if $tax_part > 0.004;
					push @lines, [$code,0,abs($total)];
				}
				else {
					@lines = ([$code,$total,0],[&accounting_app_account($app,'expense'),0,$total]);
				}
			}
			elsif ($movement eq 'refund') {
				# A refund reverses part of an expense or an income. The warehouse
				# signed it by direction: positive is money back in (an expense
				# refund), negative is money out (an income refund). The journal
				# posts the mirror image so the statements net it.
				my $tax_part = abs(($row->{'tax'} || 0) + 0);
				if ($total >= 0) {
					my $cost = $total - $tax_part;
					$cost = 0 if $cost < 0;
					@lines = ([$code,$total,0],[&accounting_app_account($app,'expense'),0,$cost]);
					push @lines, [$tax_account,0,$tax_part] if $tax_part > 0.004;
				}
				else {
					my $owed = abs($total);
					my $revenue = $owed - $tax_part;
					$revenue = 0 if $revenue < 0;
					@lines = ([&accounting_app_account($app,'income'),$revenue,0],[$code,0,$owed]);
					push @lines, [$tax_account,$tax_part,0] if $tax_part > 0.004;
				}
			}
			elsif ($movement eq 'transfer') {
				@lines = $total >= 0
					? ([$code,$total,0],[$clearing,0,$total])
					: ([$clearing,abs($total),0],[$code,0,abs($total)]);
			}
			elsif ($movement eq 'payable') {
				# a bill: the cost belongs to the day it was incurred, the cash
				# moves on the day it is paid
				my $owed = abs($total);
				my $tax_part = abs(($row->{'tax'} || 0) + 0);
				$tax_part = $owed if $tax_part > $owed;
				my $cost = $owed - $tax_part;
				push @lines, [&accounting_app_account($app,'expense'),$cost,0];
				push @lines, [$tax_account,$tax_part,0] if $tax_part > 0.004;
				push @lines, [$ap,0,$owed];
			}
			elsif ($movement eq 'payment') {
				# settling a bill: the payable goes down, the bank goes down
				my $paid = abs($total);
				@lines = ([$ap,$paid,0],[$code,0,$paid]);
			}
			elsif ($movement eq 'advance') {
				# A Pay Later advance is a loan, not income: the bank receives the
				# cash and Accounts Payable carries what is owed. A negative advance
				# is a repayment or a correction.
				my $owed = abs($total);
				@lines = $total >= 0
					? ([$code,$total,0],[$ap,0,$total])
					: ([$ap,$owed,0],[$code,0,$owed]);
			}
			else { next; }
			$lines += &accounting_journal_add($entry, $ts, \@lines, {
				memo => ($row->{'item'} || $row->{'app'} || ''),
				source_uuid => $row->{'uuid'}, source_kind => 'money',
				app => $app, account => $account, currency => ($row->{'currency'} || '')
			});
		}
		elsif ($kind eq 'pair') {
			my $neg = $row->{'neg'};
			my $pos = $row->{'pos'};
			my $from = $bank{$neg->{'account'}} ||= &accounting_bank_account($neg->{'account'});
			my $to = $bank{$pos->{'account'}} ||= &accounting_bank_account($pos->{'account'});
			my $amount = abs(($neg->{'total'} || 0) + 0);
			$lines += &accounting_journal_add('t-' . $neg->{'uuid'}, $ts,
				[ [$to,$amount,0], [$from,0,$amount] ], {
					memo => 'transfer between accounts',
					source_uuid => $neg->{'uuid'}, source_kind => 'transfer',
					app => ($neg->{'app'} || ''), account => ($neg->{'account'} || ''),
					currency => ($neg->{'currency'} || '')
				});
		}
		elsif ($kind eq 'invoice') {
			my $data = eval { decode_json $row->{'data'} } || {};
			my $numbers = $data->{'numbers'} || {};
			my $total = ($numbers->{'total'} || 0) + 0;
			next if abs($total) < 0.005;
			my $tax_part = ($numbers->{'tax'} || 0) + 0;
			my $revenue = $total - $tax_part;
			my $app = $data->{'item'} || $row->{'app'} || 'unknown';
			my @lines = ([$ar,$total,0], [&accounting_app_account($app,'income'),0,$revenue]);
			push @lines, [$tax_account,0,$tax_part] if abs($tax_part) > 0.004;
			$lines += &accounting_journal_add('i-' . $row->{'uuid'}, $ts, \@lines, {
				memo => ($data->{'id'} || $row->{'app'} || ''),
				source_uuid => $row->{'uuid'}, source_kind => 'invoice',
				app => $app, account => '', currency => ($row->{'currency'} || '')
			});
		}
		elsif ($kind eq 'anchor') {
			my $account = $row->{'account'} || '';
			next unless length $account;
			my $code = $bank{$account} ||= &accounting_bank_account($account);
			my $amount = ($row->{'amount'} || 0) + 0;
			my $sum = &db_query('select coalesce(sum(cast(debit as real)-cast(credit as real)),0) as s from journal where account_code=?', $code)->hashes->[0];
			my $current = ($sum->{'s'} || 0) + 0;
			my $diff = $amount - $current;
			next if abs($diff) < 0.005;
			my @lines = $diff > 0
				? ([$code,$diff,0],[$adjust,0,$diff])
				: ([$adjust,abs($diff),0],[$code,0,abs($diff)]);
			$lines += &accounting_journal_add('a-' . $row->{'uuid'}, $ts, \@lines, {
				memo => 'balance adjustment', source_uuid => $row->{'uuid'}, source_kind => 'anchor',
				app => $account, account => $account, currency => ''
			});
		}
	}
	return { entries => scalar @events, lines => $lines };
}

# Is the journal still the ledger's own picture? A missing source, a source
# deleted, or a source edited after the last rebuild all mean rebuild.
sub accounting_journal_stale {
	my $has = &db_query("select 1 from sqlite_master where type='table' and name='journal'")->hashes->[0];
	return 1 unless $has;
	my $missing = &db_query("select count(*) as n from warehouse w where kind='money' and type='transaction' and movement != 'inventory' and abs(cast(coalesce(total,0) as real)) > 0.004 and not exists (select 1 from journal j where j.source_uuid=w.uuid) and not (w.movement='transfer' and exists (select 1 from journal j where j.source_kind='transfer' and (j.source_uuid=w.uuid or j.source_uuid=w.source_uuid)))")->hashes->[0];
	return 1 if (($missing->{'n'} || 0) + 0) > 0;
	my $missing_doc = &db_query("select count(*) as n from appointments a where type='invoice' and abs(cast(coalesce(json_extract(a.data,'\$.numbers.total'),0) as real)) > 0.004 and not exists (select 1 from journal j where j.source_uuid=a.uuid and j.source_kind='invoice')")->hashes->[0];
	return 1 if (($missing_doc->{'n'} || 0) + 0) > 0;
	my $gone = &db_query("select count(*) as n from journal j where (j.source_kind='money' and not exists (select 1 from warehouse w where w.uuid=j.source_uuid)) or (j.source_kind='transfer' and not exists (select 1 from warehouse w where w.uuid=j.source_uuid)) or (j.source_kind='invoice' and not exists (select 1 from appointments a where a.uuid=j.source_uuid and a.type='invoice')) or (j.source_kind='anchor' and not exists (select 1 from appointments a where a.uuid=j.source_uuid and a.movement='inventory'))")->hashes->[0];
	return 1 if (($gone->{'n'} || 0) + 0) > 0;
	my $money_src = &db_query("select max(cast(server_time as integer)) as t from warehouse where kind='money' and type='transaction' and movement != 'inventory'")->hashes->[0];
	my $money_j = &db_query("select max(cast(server_time as integer)) as t from journal where source_kind='money'")->hashes->[0];
	return 1 if (($money_src->{'t'} || 0) + 0) > (($money_j->{'t'} || 0) + 0) + 2;
	my $doc_src = &db_query("select max(cast(server_time as integer)) as t from appointments where type='invoice' or (movement='inventory' and type='transaction')")->hashes->[0];
	my $doc_j = &db_query("select max(cast(server_time as integer)) as t from journal where source_kind in ('invoice','anchor')")->hashes->[0];
	return 1 if (($doc_src->{'t'} || 0) + 0) > (($doc_j->{'t'} || 0) + 0) + 2;
	return 0;
}

sub accounting_journal_maybe_rebuild {
	return { changed => 0 } unless &accounting_journal_stale();
	my $result = &accounting_journal_rebuild();
	$result->{'changed'} = 1;
	return $result;
}

# The trial balance as of a moment: each account's debit and credit balance.
sub accounting_trial_balance {
	my $to = shift || &rightNow();
	my $rows = &db_query(
		'select j.account_code, a.name, a.type, a.normal, ' .
		'sum(cast(j.debit as real)) as debit, sum(cast(j.credit as real)) as credit ' .
		'from journal j left join ledger_accounts a on a.code = j.account_code ' .
		'where cast(j.timestamp as integer) <= cast(? as integer) ' .
		'group by j.account_code, a.name, a.type, a.normal ' .
		'order by cast(j.account_code as integer), j.account_code', $to)->hashes || [];
	my @lines;
	my ($debit_total,$credit_total) = (0,0);
	foreach my $r ( @{$rows} ) {
		my $net = (($r->{'debit'} || 0) + 0) - (($r->{'credit'} || 0) + 0);
		my $dr = $net > 0.004 ? $net : 0;
		my $cr = $net < -0.004 ? -$net : 0;
		next if $dr == 0 && $cr == 0;
		$debit_total += $dr;
		$credit_total += $cr;
		push @lines, {
			code => $r->{'account_code'}, name => ($r->{'name'} || $r->{'account_code'}),
			type => ($r->{'type'} || ''), normal => ($r->{'normal'} || 'debit'),
			debit => $dr, credit => $cr, net => $net
		};
	}
	return {
		lines => \@lines, debit_total => $debit_total, credit_total => $credit_total,
		difference => $debit_total - $credit_total,
		entries => (&db_query('select count(distinct entry_uuid) as n from journal where cast(timestamp as integer) <= cast(? as integer)', $to)->hashes->[0]->{'n'} || 0) + 0
	};
}

# ---------------------------------------------------------------------------
# Data backfills. Schema migrations can be detected by inspecting the schema
# (subs::migration_already_applied); a data backfill cannot, so it is named
# here and recorded in the `backfills` table once it has run. A machine that
# receives this code runs any names it has not recorded - from the boot process
# (President) and from update_database (login / remote auth / merge) - so a
# code sync followed by the usual restart heals the data without a manual step.
#
# An entry returns true when it has run (recorded), false when its
# prerequisites are not ready yet (left for the next pass, e.g. the column the
# schema migration adds is not there), and dies on a real error (logged).
# ---------------------------------------------------------------------------

# The warranty a guide message expires on: the appointment's own when the thread
# is scoped to an app (its conversation name is app_<name>), otherwise the house
# default. It lives here - not in Manager - so the backfill below can stamp old
# turns from the boot process too, before the Manager worker is loaded.
sub guide_message_warranty {
	my ($name) = @_;
	my $now = &subs::rightNow();
	my $default = &subs::ago_calc(&subs::setting_grabber({ app => 'me', setting => 'warranty' }) || '-10d', $now);
	if ($name && $name =~ /^app_(.+)$/) {
		my $app = $1;
		my $rows = &subs::db_query('select warranty from appointments where app = ? order by timestamp desc limit 1', $app)->hashes;
		if (scalar @{$rows} && defined $rows->[0]->{'warranty'} && ($rows->[0]->{'warranty'} + 0) > 0) {
			return $rows->[0]->{'warranty'} + 0;
		}
	}
	return $default;
}

# A purchase row names its transaction in source_uuid. The current writer puts
# the transaction uuid at the front of the purchase uuid too, so a shared
# prefix is the strongest link. Old rows share only the moment and account, so
# those come next, then the same account and total within the hour a register
# may take to close. Two candidates at the winning rank are left alone.
sub purchase_source_uuid_parent {
	my ($purchase, $transactions) = @_;
	return undef unless ref $purchase eq 'HASH' && ref $transactions eq 'ARRAY';
	my $uuid = $purchase->{'uuid'} // '';
	my $when = (defined $purchase->{'timestamp'} && "$purchase->{'timestamp'}" =~ /^\d+$/) ? $purchase->{'timestamp'} + 0 : undef;
	my $account = $purchase->{'account'} // '';
	my $total = abs(&subs::numeric_formatter($purchase->{'total'} // $purchase->{'amount'} // 0)) + 0;
	my @ranked;
	foreach my $t ( @{$transactions} ) {
		next unless ref $t eq 'HASH' && defined $t->{'uuid'} && length $t->{'uuid'};
		if (length $uuid && index($uuid, $t->{'uuid'} . '-') == 0) {
			push @ranked, [ 0, $t ];
			next;
		}
		next unless defined $when && defined $t->{'timestamp'} && "$t->{'timestamp'}" =~ /^\d+$/;
		next unless $account ne '' && ($t->{'account'} // '') eq $account;
		my $t_when = $t->{'timestamp'} + 0;
		my $t_total = abs(&subs::numeric_formatter($t->{'total'} // $t->{'amount'} // 0)) + 0;
		my $same_total = $total > 0.004 && abs($t_total - $total) < 0.005 ? 1 : 0;
		if ($t_when == $when) {
			push @ranked, [ $same_total ? 1 : 2, $t ];
		}
		elsif ($same_total && abs($t_when - $when) <= 3600000) {
			push @ranked, [ 3, $t ];
		}
	}
	return undef unless @ranked;
	my $best = (sort { $a->[0] <=> $b->[0] } @ranked)[0][0];
	my @winners = grep { $_->[0] == $best } @ranked;
	return undef if scalar @winners != 1;
	return $winners[0][1];
}

	sub backfills() {
	# A warranty is one value for the house, not one per device (see
	# warranty_device). Older builds wrote a row per device and the machines
	# could disagree - driving held -70d on one and -70M on another. Collapse
	# each app to the value written most recently onto the house row. The
	# per-device rows are left in place, because a read that names a device
	# may still want them; the normal path ignores them once this has run.
	my $collapse_warranty_house = sub {
		my $apps = &db_query("select distinct app from settings where setting = 'warranty' and device != ?", &warranty_device())->hashes || [];
		my $made = 0;
		foreach my $row ( @{$apps} ) {
			my $app = defined $row->{'app'} ? $row->{'app'} : '';
			next unless length $app;
			my $house = &db_query('select 1 from settings where app = ? and setting = ? and device = ?', $app, 'warranty', &warranty_device())->hashes->[0];
			next if $house;
			my $winner = &db_query(
				'select value from settings where app = ? and setting = ? and device != ? and value is not null and value != ? '
				. 'order by cast(coalesce(server_time, timestamp, 0) as integer) desc, cast(coalesce(timestamp, 0) as integer) desc limit 1',
				$app, 'warranty', &warranty_device(), ''
			)->hashes->[0];
			next unless $winner && defined $winner->{'value'} && length $winner->{'value'};
			my $now = &rightNow();
			&db_insert('settings', {
				app => $app,
				setting => 'warranty',
				value => $winner->{'value'},
				device => &warranty_device(),
				timestamp => $now,
				server_time => $now,
				uuid => &random_string_creator(20)
			});
			$made++;
		}
		&say_it('backfill warranty_house_wide: ' . $made . ' app warranty(s) collapsed to the house row');
		return 1;
	};
	return {
		'accounting_journal_v1' => sub {
			# The double-entry journal is derived from the money ledger and the
			# invoices. Build it once the schema pass has made its tables; a machine
			# that receives the code before its first request waits one pass.
			my $has = &db_query("select 1 from sqlite_master where type='table' and name='journal'")->hashes->[0];
			return 0 unless $has;
			my $result = &accounting_journal_rebuild();
			&say_it('backfill accounting_journal_v1: ' . $result->{'entries'} . ' entries, ' . $result->{'lines'} . ' lines');
			return 1;
		},
		'alibaba_credits_access_key_retired' => sub {
			# Model Studio GetSubscriptionStats only describes Team Edition seats;
			# a Personal plan reads Credits through the signed-in console. Drop
			# the retired Credits AccessKey settings (and its stored secret).
			&db_query("delete from settings where app = ? and setting in (?, ?)",
				'__president', 'alibaba_access_key_id', 'alibaba_access_key_secret');
			return 1;
		},
		'password_share_retired' => sub {
			# The password is a login, not a recovery share. Delete the sealed
			# copy a previous version minted; three paper or device shares are
			# the way back in when this machine's key file is gone.
			&db_query('delete from settings where app = ? and setting = ?', '__president', 'password_share');
			return 1;
		},
		'wifi_settings_sealed_v1' => sub {
			# A device's `wifi` row carried its network key and access-point
			# password as plain JSON (the Embedded panel, a Now Me and a USB
			# provision all wrote it). Seal those two fields under the house key;
			# the rest of the row stays plain so a panel can list it. A vault that
			# cannot be opened, or a value the cipher refuses, leaves the pass for
			# the next login rather than recording a job it did not do.
			my $key = eval { &subs::suds_grabber() } || '';
			return 0 unless length $key;
			my $rows = &db_query("select rowid as row_id, value from settings where setting = 'wifi' and length(value) > 0")->hashes || [];
			my ($sealed_n, $failed) = (0, 0);
			foreach my $row ( @{$rows} ) {
				my $wifi = eval { decode_json($row->{'value'}) };
				next unless ref $wifi eq 'HASH';
				my @plain = grep { defined $wifi->{$_} && length $wifi->{$_} && index($wifi->{$_}, 'JS1:') != 0 }
					&subs::embedded_wifi_secret_fields();
				next unless @plain;
				my $sealed_wifi = &subs::embedded_wifi_seal($wifi);
				if ( grep { index($sealed_wifi->{$_} // '', 'JS1:') != 0 } @plain ) { $failed++; next; }
				my $new = encode_json($sealed_wifi);
				next if $new eq $row->{'value'};
				&db_update('settings', { value => $new, server_time => &rightNow() },
					{ rowid => $row->{'row_id'}, value => $row->{'value'} });
				$sealed_n++;
			}
			&say_it('backfill wifi_settings_sealed_v1: sealed ' . $sealed_n . ' wifi row(s)');
			return $failed ? 0 : 1;
		},
		'secret_settings_sealed_v1' => sub {
			# The remaining credentials kept as plain settings: the weather
			# station key, the screened-call gateway token, the LoRaWAN AppKey and
			# webhook token, and the Travel basemap keys. Seal each in place; a value
			# that is already sealed is left alone, and a vault that cannot be
			# opened leaves the pass for a later login.
			my $key = eval { &subs::suds_grabber() } || '';
			return 0 unless length $key;
			my $rows = &db_query(
				"select rowid as row_id, value from settings where length(value) > 0 and ("
				. "(app = 'weather' and setting = 'pws_api_key')"
				. " or (app = 'misc' and setting = 'sco_token')"
				. " or (app = 'mail' and setting in ('lorawan_app_key','lorawan_webhook_token'))"
				. " or (app = '__president' and setting like 'map_key_%')"
				. ")"
			)->hashes || [];
			my ($sealed_n, $failed) = (0, 0);
			foreach my $row ( @{$rows} ) {
				next if index($row->{'value'}, 'JS1:') == 0;
				my $sealed = &subs::secret_seal($row->{'value'});
				if (index($sealed // '', 'JS1:') != 0) { $failed++; next; }
				next if $sealed eq $row->{'value'};
				&db_update('settings', { value => $sealed, server_time => &rightNow() },
					{ rowid => $row->{'row_id'}, value => $row->{'value'} });
				$sealed_n++;
			}
			&say_it('backfill secret_settings_sealed_v1: sealed ' . $sealed_n . ' setting(s)');
			return $failed ? 0 : 1;
		},
		'remote_cookie_sealed_v1' => sub {
			# A peer's resident session cookie is a bearer login. It was stored as
			# the raw JSON jar; seal the whole value under the house key, and every
			# reader opens it before it builds a cookie jar.
			my $key = eval { &subs::suds_grabber() } || '';
			return 0 unless length $key;
			my $rows = &db_query("select rowid as row_id, cookie from remote_machines where cookie is not null and length(cookie) > 0")->hashes || [];
			my ($sealed_n, $failed) = (0, 0);
			foreach my $row ( @{$rows} ) {
				next if index($row->{'cookie'}, 'JS1:') == 0;
				my $sealed = &subs::secret_seal($row->{'cookie'});
				if (index($sealed // '', 'JS1:') != 0) { $failed++; next; }
				next if $sealed eq $row->{'cookie'};
				&db_update('remote_machines', { cookie => $sealed }, { rowid => $row->{'row_id'}, cookie => $row->{'cookie'} });
				$sealed_n++;
			}
			&say_it('backfill remote_cookie_sealed_v1: sealed ' . $sealed_n . ' peer cookie(s)');
			return $failed ? 0 : 1;
		},
		'evaluation_days_all' => sub {
			# The days list read as blank when every night was meant, so an app
			# already running on its own looked as if no day had been chosen.
			# Make the wish explicit for every scope with a timed cadence; a scope
			# with specific days is left as the person chose it.
			my $device = &subs::device_setter();
			my $rows = &subs::db_query("select distinct app from settings where device = ? and setting in ('evaluation_cadence','nightly_evaluation')", $device)->hashes || [];
			my (%seen, $n);
			foreach my $row ( @{$rows} ) {
				my $app = (defined $row->{'app'} && $row->{'app'} ne '') ? $row->{'app'} : '__president';
				next if $seen{$app}++;
				my $cadence = &subs::evaluation_cadence($app);
				next unless $cadence ne 'off' && $cadence ne 'each_run';
				my $days = &subs::setting_grabber({ app => $app, setting => 'nightly_evaluation_days', device => $device });
				next if defined $days && $days =~ /\S/;
				&subs::setting_setter({ app => $app, setting => 'nightly_evaluation_days', device => $device, value => '0,1,2,3,4,5,6' });
				$n++;
			}
			&subs::say_it("backfill evaluation_days_all: set " . ($n || 0) . " evaluation schedule(s) to all days");
			return 1;
		},
		'evaluation_history_v1' => sub {
			# The report used to be one plaintext setting and a cache copy. Move
			# each scope's report and headlines into the sealed evaluation_history
			# table, and seal the legacy settings in place. A machine with no key
			# leaves the pass for a later login; nothing is ever written in
			# plaintext by this path.
			my $has = eval { &subs::db_query("select 1 from sqlite_master where type = 'table' and name = 'evaluation_history'")->hashes->[0] };
			return 0 unless $has;
			my $rows = eval {
				&subs::db_query(
					"select distinct app from settings where app is not null and app != ''"
					. " and setting in ('evaluation_report','evaluation_headlines')"
				)->hashes
			} || [];
			return 1 unless scalar @{$rows};
			my $key = eval { &subs::suds_grabber() } || '';
			return 0 unless length $key;
			my ($done, $failed) = (0, 0);
			foreach my $row ( @{$rows} ) {
				my $result = eval { &subs::evaluation_history_migrate($row->{'app'}) };
				if ($result && $result->{'ok'}) { $done++ } else { $failed++ }
			}
			&subs::say_it('backfill evaluation_history_v1: sealed ' . $done . ' evaluation scope(s)');
			return $failed ? 0 : 1;
		},
		'warranty_house_wide' => $collapse_warranty_house,
		# The first pass recorded itself after it ran, but an app that gained its
		# first warranty row afterwards (a device born with the `me` default, an
		# app created since) never got a house row - so a new machine seeded that
		# device default for an app the house already knew. Run the same collapse
		# again under a new name to finish the migration.
		'warranty_house_fill' => $collapse_warranty_house,
		'misc_folders_local' => sub {
			# A desktop that was restored from (or synced a snapshot of) a phone
			# could inherit its /sdcard photo folder and then fail every capture.
			# Rewrite only a clearly foreign Android path on a host that is not
			# Android; an unmounted drive is left alone, because the reader falls
			# back while it is away and the person's configured path must survive.
			return 1 if &subs::folder_host_is_android();
			my $device = &subs::device_setter();
			my $signatorial = &subs::signatorial_designer();
			my %seen;
			my @keys = grep { defined $_ && length $_ && !$seen{$_}++ } ($device, $signatorial);
			my $changed = 0;
			foreach my $type ( &subs::location_types() ) {
				my $setting = $type . '_location';
				my $default = &subs::folder_location_default($setting);
				next unless defined $default && length $default;
				foreach my $key ( @keys ) {
					my $rows = &subs::db_select('settings', ['value'], {
						app => 'misc', setting => $setting, device => $key })->hashes || [];
					my @foreign = grep {
						defined $_->{'value'} && length $_->{'value'}
							&& &subs::folder_location_foreign($_->{'value'})
					} @{$rows};
					next unless scalar @foreign;
					&subs::setting_setter({ app => 'misc', setting => $setting, value => $default,
						device => $key, sync => 1, server_time => &rightNow() });
					$changed++;
				}
			}
			&say_it('backfill misc_folders_local: ' . $changed . ' foreign folder path(s) reset to the local default') if $changed;
			return 1;
		},
		'crest_rows_all' => sub {
			# A settings snapshot restored from another machine can carry the house
			# crest on a named device row while every reader (crest_record_read,
			# crest_key_read, crest_image_sync_read) only looks at 'all'. After such a
			# restore the laptop can show no crest at all even though the record, its
			# sealed key and the 512px image are in the table. Copy the same verified
			# record, re-seal its key under the current suds, and copy the image payload
			# - all onto 'all'. Never overwrite an 'all' row, never mint a key, and
			# leave the source rows in place as the backup. A key that will not open
			# is reported and skipped, not guessed at.
			my $src = &db_query(
				"select value, device from settings where app = ? and setting = ? and device != ? "
				. "and value is not null and value != '' "
				. "order by cast(coalesce(server_time, timestamp, 0) as integer) desc, cast(coalesce(timestamp, 0) as integer) desc limit 1",
				'__president', 'crest', 'all'
			)->hashes->[0];
			return 1 unless $src && defined $src->{'value'} && length $src->{'value'};
			my $src_device = defined $src->{'device'} ? $src->{'device'} : '';
			my $source = eval { decode_json($src->{'value'}) };
			return 1 unless ref $source eq 'HASH';

			my $all = &crest_record_read();
			my $target = (ref $all eq 'HASH' && %$all) ? $all : undef;
			my $changed = 0;
			my $retry = 0;
			my @notes;

			# The record is signed: only one that verifies moves to 'all'.
			if (!$target) {
				if (&crest_verify_record($source)) {
					&crest_record_write($source);
					$target = $source;
					$changed++;
				}
				else {
					push @notes, 'the record on ' . ($src_device || 'a device') . ' does not verify';
				}
			}

			# The key is sealed with the suds. Unseal it, prove it names the
			# record's public key, then seal it again for 'all'. Without a verified
			# record there is nothing to back, so the key stays put.
			my $all_key = &setting_grabber({ app => '__president', setting => 'crest_key', device => 'all' });
			if ($target && !(defined $all_key && length $all_key)) {
				my $keyrow = &db_query(
					"select value from settings where app = ? and setting = ? and device = ? "
					. "and value is not null and value != '' "
					. "order by cast(coalesce(server_time, timestamp, 0) as integer) desc, cast(coalesce(timestamp, 0) as integer) desc limit 1",
					'__president', 'crest_key', $src_device
				)->hashes->[0];
				if (!$keyrow || !defined $keyrow->{'value'} || !length $keyrow->{'value'}) {
					push @notes, 'no sealed key on ' . ($src_device || 'a device') . ' to move';
				}
				else {
					my ($suds) = &vault_read();
					if (!defined $suds || !length $suds) {
						# The vault is not open yet: keep the record/image copy and
						# retry the key on the next pass instead of recording a miss.
						$retry = 1;
					}
					else {
						my $plain = &note_decrypter($suds, $keyrow->{'value'});
						my $priv = (defined $plain && length $plain) ? eval { decode_base64($plain) } : undef;
						if (!defined $priv || !&crest_key_ok($priv)) {
							push @notes, 'the key on ' . ($src_device || 'a device') . ' cannot be unsealed with the current suds';
						}
						else {
							my $pub = &crest_public_from_private($priv);
							my $want = $target->{'pubkey'} || '';
							if (length $want && defined $pub && encode_base64($pub, '') ne $want) {
								push @notes, 'the key on ' . ($src_device || 'a device') . ' does not match the record';
							}
							else {
								&crest_key_write($suds, $priv);
								$changed++;
							}
						}
					}
				}
			}

			# The 512px image rides the settings sync as a public data URI; copy the
			# payload that names this same crest.
			my $all_image = &setting_grabber({ app => '__president', setting => 'crest_image', device => 'all' });
			if ($target && !(defined $all_image && length $all_image)) {
				my $imgrow = &db_query(
					"select value from settings where app = ? and setting = ? and device = ? "
					. "and value is not null and value != '' "
					. "order by cast(coalesce(server_time, timestamp, 0) as integer) desc, cast(coalesce(timestamp, 0) as integer) desc limit 1",
					'__president', 'crest_image', $src_device
				)->hashes->[0];
				if ($imgrow && defined $imgrow->{'value'} && length $imgrow->{'value'}) {
					my $payload = eval { decode_json($imgrow->{'value'}) };
					if (ref $payload eq 'HASH' && defined $payload->{'uuid'} && ($payload->{'uuid'} // '') eq ($target->{'uuid'} || '')) {
						&setting_setter({ app => '__president', setting => 'crest_image', device => 'all', value => $imgrow->{'value'} });
						$changed++;
					}
				}
			}

			&say_it('backfill crest_rows_all: ' . $changed . ' crest row(s) moved to all'
				. (@notes ? '; ' . join('; ', @notes) : '')) if $changed || @notes;
			return $retry ? 0 : 1;
		},
		'weather_rules_home_place' => sub {
			# The Weather app's automations were house-wide before the tab became
			# per-location; they are the home's rules. Pin each place-less rule to the
			# saved place at the home plate, once per machine, so every machine at home
			# shows and runs the same list. A house with no home place yet waits for
			# the next pass instead of recording a migration it did not make.
			return &subs::weather_automation_adopt_home() ? 1 : 0;
		},
		'person_owner_devices' => sub {
			# A device with no person is not a citizen. Attach the devices that
			# were paired after the people table existed but before this rule,
			# once; a device paired later waits for a citizen to assign it.
			my $owner = &people_owner_ensure();
			return 0 unless $owner;
			&db_query('update paired_devices set person_uuid = ? where person_uuid is null or person_uuid = ?', $owner, '');
			return 1;
		},
		'door_seed' => sub {
			# the login password gets its own row so the key can stay put when
			# the password changes; on an existing machine the password and the
			# key are one thing, so the key itself is the door password
			return 0 if &door_row();
			my @vault = &vault_read();
			my $vault = $vault[0];
			return 0 unless $vault && &suds_current($vault);
			return &door_set($vault) ? 1 : 0;
		},
		'suds_canary_reseal' => sub {
			# the level-1 canary on older databases can be data written with
			# the empty passphrase, in which case a db copy decrypts to the key
			# for free. Re-seal it to the key itself - and only once the door
			# row exists, because the resealed canary no longer leaks the way in.
			return 0 unless &door_row();
			my @vault = &vault_read();
			my $vault = $vault[0];
			return 0 unless $vault && &suds_current($vault);
			my $q = &db_select('security', ['uuid','credential'], { level => 1 });
			my $row = $q ? $q->hash : undef;
			return 0 unless $row;
			my $leak = &decrypter(undef, $row->{'credential'});
			return 1 unless defined $leak && length $leak && $leak eq $vault;
			my $sealed = &encrypter($vault, $vault);
			return 0 unless $sealed && &decrypter($vault, $sealed) eq $vault;
			&db_update('security', { credential => $sealed }, { uuid => $row->{'uuid'} });
			return &suds_current($vault) ? 1 : 0;
		},
		'ticket_suds_retire' => sub {
			# tickets no longer carry a copy of the house key: the vault is the
			# only place it lives. Only scrub where the vault validates, so a
			# machine that still needs the legacy chain keeps it.
			my @vault = &vault_read();
			my $vault = $vault[0];
			return 0 unless $vault && &suds_current($vault);
			&db_query("update tickets set suds = '' where suds is not null and suds != ''");
			return 1;
		},
		'construct_app_uuids' => sub {
			# The stable id each appointment now carries. The column is added by the
			# same migration pass; the guard keeps a peer's older command list from
			# failing this. One UPDATE per app, not per row.
			my $has = &db_query('select 1 from pragma_table_info(?) where name=?', 'appointments', 'app_uuid')->hashes->[0];
			return 0 unless $has;
			my $apps = &db_query("select distinct app from appointments where app is not null and app <> ''")->hashes || [];
			foreach my $row ( @{$apps} ) {
				my $app = $row->{'app'};
				my $uuid = &construct_uuid($app);
				next unless defined $uuid && length $uuid;
				&db_query("update appointments set app_uuid=? where app=? and (app_uuid is null or app_uuid='')", $uuid, $app);
			}
			return 1;
		},
		'home_plate_shapes_v1' => sub {
			# A plate used to be a point and a radius. Give every existing plate the
			# circle the map now draws (the radius it already had, else 200 m), and
			# keep the point/radius copy at the top level for readers that predate
			# areas. Pattern flags are left alone: their branches are the ground.
			my $changed = 0;
			my $rows = &subs::db_select('settings', undef, { setting => 'home_plate' })->hashes || [];
			foreach my $row ( @{$rows} ) {
				my $plate = eval { return decode_json($row->{'value'} // '') } || {};
				next unless ref $plate eq 'HASH';
				# The settings table has no populated id column; its uuid is the
				# row key. Never update by a nullable column: a null id once
				# matched every row and wrote the plate over the whole table.
				next unless defined $row->{'uuid'} && length $row->{'uuid'};
				my $before = JSON::PP->new->canonical->encode($plate);
				&subs::plate_normalize($plate);
				my $after = JSON::PP->new->canonical->encode($plate);
				next if $before eq $after;
				&subs::db_update('settings', { value => $after, server_time => &subs::rightNow() }, { uuid => $row->{'uuid'} });
				$changed++;
			}
			my $drows = &subs::db_select('settings', undef, { setting => 'home_plate_duties' })->hashes || [];
			foreach my $row ( @{$drows} ) {
				my $duties = eval { return decode_json($row->{'value'} // '') } || [];
				next unless ref $duties eq 'ARRAY';
				next unless defined $row->{'uuid'} && length $row->{'uuid'};
				my $before = JSON::PP->new->canonical->encode($duties);
				my @out;
				foreach my $duty ( @{$duties} ) {
					next unless ref $duty eq 'HASH';
					&subs::plate_normalize($duty);
					push @out, $duty;
				}
				my $after = JSON::PP->new->canonical->encode(\@out);
				next if $before eq $after;
				&subs::db_update('settings', { value => $after, server_time => &subs::rightNow() }, { uuid => $row->{'uuid'} });
				$changed++;
			}
			&subs::say_it("backfill home_plate_shapes_v1: shaped $changed plate row(s)");
			return 1;
		},
		'warehouse_money_ledger' => sub {
			# needs the ledger column; defer until the schema migration has run
			my $has = &subs::db_query('select 1 from pragma_table_info(?) where name=?', 'warehouse', 'kind')->hashes->[0];
			return 0 unless $has;
			&subs::db_query("update warehouse set kind = 'inventory' where (kind is null or kind = '') and type = 'inventory'");
			&subs::db_query("update warehouse set kind = 'stock' where (kind is null or kind = '')");
			&subs::db_query("update warehouse set movement = 'inventory' where kind = 'inventory' and (movement is null or movement = '')");
			my $rows = &subs::db_query("select * from appointments where type in ('transaction','purchase') and account is not null and account != '' and (movement is null or movement != 'inventory')")->hashes;
			my $n = 0;
			foreach my $row ( @{$rows} ) {
				next if &subs::db_query('select uuid from warehouse where kind=? and uuid=? limit 1', 'money', $row->{'uuid'})->hashes->[0];
				&subs::warehouse_money_mirror($row);
				$n++;
			}
			&subs::say_it("backfill warehouse_money_ledger: mirrored $n money transactions");
			return 1;
		},
		'money_ledger_transaction_rows' => sub {
			# The mirror used to copy type='purchase' rows as well as transactions.
			# A purchase row is the vendor/item breakdown of the transaction it names
			# in source_uuid (or shares a uuid with), so the ledger held the same
			# payment twice - three times when both a vendor and an item row existed.
			# Remove those rows once; the transaction beside each one is the money
			# move and stays. Deleting only kind='money' rows leaves stock and balance
			# anchors alone.
			my $has = &subs::db_query('select 1 from pragma_table_info(?) where name=?', 'warehouse', 'kind')->hashes->[0];
			return 0 unless $has;
			my $rows = &subs::db_query("select uuid from warehouse where kind='money' and type is not null and type != 'transaction'")->hashes || [];
			my $n = 0;
			foreach my $row ( @{$rows} ) {
				&subs::db_query("delete from warehouse where kind='money' and uuid=? and type != 'transaction'", $row->{'uuid'});
				$n++;
			}
			&subs::say_it("backfill money_ledger_transaction_rows: removed $n duplicated purchase row(s)");
			return 1;
		},
		'mugshot_to_file' => sub {
			# The mugshot was a multi-megabyte data URI in settings, which every
			# load and every sync paid for. Hold it as a sealed picture under the
			# photo location's `me` folder instead. Only the owning device converts
			# its own row: the sealed file lives on this machine's disk and is not
			# synced, so a machine that converted another device's row would leave
			# that device pointing at a file only this one has.
			my $dev = &subs::device_setter();
			my $folder = &subs::setting_grabber({ app => 'misc', setting => 'photo_location', device => $dev });
			return 0 unless $folder;
			my $location = &subs::home($folder) . '/me';
			my $rows = &subs::db_query("select device,value from settings where app='me' and setting='mugshot' and device=?", $dev)->hashes;
			foreach my $row ( @{$rows} ) {
				my $val = $row->{'value'} // '';
				next unless $val =~ /^data:image\/\w+;base64,(.*)$/s;
				my $img = MIME::Base64::decode_base64($1);
				next unless $img && length $img;
				system('mkdir', '-p', $location) unless -e $location;
				my $raw = "$location/mugshot.$dev.png";
				write_file($raw, $img);
				my $secret = &subs::suds_grabber();
				my $standard = &subs::setting_grabber({ app => 'misc', setting => 'encryption_standard' }) || 'aes-256-ctr';
				&openssl_file_crypt('e', $standard, $secret, $raw, "$location/mugshot.$dev.png.enc", 0, 1);
				system('shred', '-u', $raw);
				&subs::setting_setter({ app => 'me', setting => 'mugshot', device => $dev, value => "mugshot.$dev.png.enc" });
			}
			return 1;
		},
		'guess_to_me_folder' => sub {
			# A guessed map's picture was a loose png in the travel folder; it is
			# held sealed under the photo location's `me` folder now - the place the
			# mugshot lives - which is where the atlas and the delete path read it
			# from. Only the owning device converts its own rows: the sealed file
			# lives on this machine's disk and is not synced.
			my $dev = &subs::device_setter();
			my $folder = &subs::setting_grabber({ app => 'misc', setting => 'photo_location', device => $dev });
			return 0 unless $folder;
			my $row = &subs::db_select('settings', undef, { app => 'travel', setting => 'maps', device => $dev })->hashes->[0];
			return 1 unless $row;
			my $maps = eval { return decode_json $row->{'value'} } || [];
			my $location = &subs::home($folder) . '/me';
			my $secret = &subs::suds_grabber();
			my $standard = &subs::setting_grabber({ app => 'misc', setting => 'encryption_standard' }) || 'aes-256-ctr';
			my (@converted, $failed);
			foreach my $map ( @{$maps} ) {
				next unless $map->{'guessed'} && $map->{'f'};
				next if $map->{'f'} =~ /\.enc$/;
				next unless -e $map->{'f'};
				my $bytes = eval { read_file($map->{'f'}) };
				next unless $bytes && length $bytes;
				system('mkdir', '-p', $location) unless -e $location;
				my $raw = $location . '/guess_' . $map->{'uuid'} . '.png';
				my $sealed = $location . '/guess_' . $map->{'uuid'} . '.png.enc';
				write_file($raw, $bytes);
				&openssl_file_crypt('e', $standard, $secret, $raw, $sealed, 0, 1);
				unless (-e $sealed && -s $sealed) { unlink $raw; $failed++; next; }
				system('shred', '-u', $raw);
				push @converted, [ $map->{'uuid'}, $map->{'f'}, $sealed ];
				$map->{'f'} = $sealed;
			}
			if (@converted) {
				&subs::setting_setter({ app => 'travel', setting => 'maps', device => $dev, value => encode_json $maps });
				# the record has to name the sealed copy before the loose one is let
				# go, so a setter that did not land leaves a working picture behind
				my $now = eval { return decode_json &subs::setting_grabber({ app => 'travel', setting => 'maps', device => $dev }) } || [];
				my %sealed_for = map { $_->{'uuid'} => $_->{'f'} } @{$now};
				my $n = 0;
				foreach my $c ( @converted ) {
					my ($uuid, $old, $sealed) = @{$c};
					next unless ($sealed_for{$uuid} || '') eq $sealed;
					unlink $old if $old =~ m{/guess_[^/]+\.png$};
					$n++;
				}
				&subs::say_it("backfill guess_to_me_folder: sealed $n guess picture(s) into $location");
			}
			return $failed ? 0 : 1;
		},
		'guide_message_warranty' => sub {
			# Guide turns were saved before each message carried its own warranty;
			# stamp the ones missing it so they age out the way everything else does.
			my $rows = &subs::db_query("select setting, value from settings where app = ? and setting like ?", '__president', 'guide_conversation_%')->hashes;
			my $n = 0;
			foreach my $row ( @{$rows} ) {
				my $setting = $row->{'setting'} // '';
				next unless $setting =~ /^guide_conversation_(.+)$/;
				my $name = $1;
				my $transcript = eval { decode_json $row->{'value'} } || [];
				$transcript = [] unless ref $transcript eq 'ARRAY';
				my $warranty = &guide_message_warranty($name);
				my $changed = 0;
				foreach my $m ( @{$transcript} ) {
					next if defined $m->{'warranty'};
					$m->{'warranty'} = $warranty;
					$changed++;
				}
				next unless $changed;
				&subs::setting_setter({ app => '__president', setting => 'guide_conversation_' . $name, value => encode_json $transcript });
				$n += $changed;
			}
			&subs::say_it("backfill guide_message_warranty: stamped $n guide message(s)");
			return 1;
		},
		'relationship_types_v1' => sub {
			# Relationships are one of friend/stranger/enemy now, numbered on the
			# place scale. The old multiple_select lists and their words are mapped
			# (the most negative word in a list wins), so a person's card opens on
			# the right choice instead of a blank select.
			my $rows = &db_query("select uuid, app, value from settings where setting = 'app_measures' and value like '%relationship%'")->hashes || [];
			my $n = 0;
			foreach my $row ( @{$rows} ) {
				my $am = eval { decode_json($row->{'value'}) } || {};
				next unless ref $am eq 'HASH' && exists $am->{'relationship'};
				my $old = ref $am->{'relationship'} eq 'HASH' ? $am->{'relationship'}->{'value'} : $am->{'relationship'};
				my $new = &subs::relationship_value($old);
				# The stored measure definition is old (a multiple_select with the long
				# word list). Replace it with the single select gb.pl now declares, so
				# the card is one choice even before the render-time override runs.
				my $gb_rel = $gb::pos->{'person'}->{'app_measures'}->{'relationship'};
				my %def = ref $gb_rel eq 'HASH' ? %{$gb_rel} : ( type => 'select', options => [ 'friend', 'stranger', 'enemy' ], ratings => { friend => 1, stranger => 2, enemy => 3 } );
				$def{'value'} = $new if length $new;
				$am->{'relationship'} = \%def;
				&db_update('settings', { value => encode_json($am), server_time => &rightNow() }, { uuid => $row->{'uuid'} });
				$n++;
			}
			&visibility_cache_clear();
			&say_it("backfill relationship_types_v1: normalised $n relationship value(s)");
			return 1;
		},
		'relationship_setting_v1' => sub {
			# A relationship is a configuration setting now, not an app measure.
			# Move the old measure value onto the direct house-wide row, then remove
			# the measure key so the measure editor cannot rewrite it.
			my $rows = &db_query("select uuid, app, value from settings where setting = 'app_measures' and value like '%relationship%'")->hashes || [];
			my $n = 0;
			foreach my $row ( @{$rows} ) {
				my $am = eval { decode_json($row->{'value'}) } || {};
				next unless ref $am eq 'HASH' && exists $am->{'relationship'};
				my $old = ref $am->{'relationship'} eq 'HASH' ? $am->{'relationship'}->{'value'} : $am->{'relationship'};
				my $value = &subs::relationship_value($old);
				my $existing = &db_query("select value from settings where app = ? and setting = 'relationship' and device = 'all' order by cast(server_time as integer) desc limit 1", $row->{'app'})->hashes->[0];
				&subs::setting_setter({ app => $row->{'app'}, setting => 'relationship', value => $value, device => 'all' }) unless $existing;
				delete $am->{'relationship'};
				if (scalar keys %{$am}) {
					&db_update('settings', { value => encode_json($am), server_time => &rightNow() }, { uuid => $row->{'uuid'} });
				}
				else {
					&db_delete('settings', { uuid => $row->{'uuid'} });
				}
				$n++;
			}
			&visibility_cache_clear();
			&say_it("backfill relationship_setting_v1: moved $n relationship(s) onto settings");
			return 1;
		},
		'visibility_levels_v1' => sub {
			# Visibility is private/public/dangerous now. The old checkbox words and
			# the retired on/off map to the three levels: checked/on to public (the
			# new default), unchecked/off to private (the least visible level).
			my $rows = &db_query("select uuid, app, value from settings where setting = 'visible'")->hashes || [];
			my $n = 0;
			foreach my $row ( @{$rows} ) {
				my $old = $row->{'value'} // '';
				my $new = &visibility_normalize($old);
				next if lc($old) eq $new;
				&db_update('settings', { value => $new, server_time => &rightNow() }, { uuid => $row->{'uuid'} });
				$n++;
			}
			&visibility_cache_clear();
			&say_it("backfill visibility_levels_v1: rewrote $n visibility row(s)");
			return 1;
		},
		'settings_dedupe_null_keys' => sub {
			# A settings row is keyed by (app, setting, device, subsetting), but the
			# setter's delete used '=', so an undef in any key column (a missing
			# subsetting, or a window-state save with no app) matched nothing and every
			# write left its predecessor behind: thousands of invisible same-value
			# duplicates (342 groups, 1640 rows on one machine) that grew the table and
			# every sync - the 'Now merging N settings' that looked stuck. The setter is
			# fixed now; this collapses what is already there, and runs again (under this
			# new name) so a machine that had already run the first pass, and kept
			# accumulating the app-null rows it could not prevent, is cleaned too. Keep
			# the row the reader returns - settings_grabber assigns in row order, so the
			# last write (highest rowid) is the visible value - and drop the rest. A peer
			# that still carries a duplicate cannot bring it back: a merge skips a row it
			# already holds at >= server_time. Group by the column itself, not
			# coalesce(subsetting,''): SQLite groups NULLs together but apart from '', and
			# those are two keys, so a non-null subsetting row is never mistaken for a
			# duplicate of a null one.
			my $sth = eval { &subs::db_query(
				q{delete from settings
				   where rowid not in (
				     select max(rowid) from settings
				     group by app, setting, device, subsetting)}) };
			return 0 unless $sth;   # a locked database: retry on the next pass
			&subs::say_it('backfill settings_dedupe_null_keys: collapsed ' . $sth->rows . ' duplicate settings row(s)');
			return 1;
		},
		'games_options_v1' => sub {
			# A games option is what the appointment details list, and the details
			# group their options by option category. The games app had no category,
			# so the game the browser attached to a play session had no heading to
			# appear under; and a hand-made option (`solitaire`) plus the browser's
			# own (`Solitaire`) could both exist, because the lookup matched the
			# name's case exactly. Give the app one Games category, keep one row per
			# game, and repoint every appointment's options list at the row that
			# survives. A machine that receives the code runs this once.
			my $now = &subs::rightNow();
			my $cat_uuid = 'games_option_category_v1';
			my $cat = &subs::db_select('option_category', undef, { app => 'games', uuid => $cat_uuid })->hashes->[0];
			unless ($cat && ($cat->{'uuid'} // '') ne '') {
				&subs::db_insert('option_category', {
					app => 'games',
					name => 'Games',
					uuid => $cat_uuid,
					timestamp => $now,
					server_time => $now,
				});
			}
			my %canon = (solitaire => 'Solitaire', mahjong => 'Mahjong', blackjack => 'Blackjack', twirl => 'Twirl');
			my $rows = &subs::db_query("select * from option where app = 'games'")->hashes || [];
			my %by_game;
			foreach my $row ( @{$rows} ) {
				my $key = lc($row->{'name'} // '');
				$key =~ s/^\s+|\s+$//g;
				next unless $canon{$key};
				push @{ $by_game{$key} }, $row;
			}
			my $removed = 0;
			foreach my $key ( sort keys %by_game ) {
				my @group = sort { (0 + ($b->{'timestamp'} // 0)) <=> (0 + ($a->{'timestamp'} // 0)) } @{ $by_game{$key} };
				my ($keep) = grep { (($_->{'uuid'} // '') ne '') && ($_->{'name'} // '') eq $canon{$key} && (($_->{'save_app'} // '') ne 'on') } @group;
				$keep ||= (grep { ($_->{'uuid'} // '') ne '' } @group)[0];
				next unless $keep && ($keep->{'uuid'} // '') ne '';
				foreach my $member ( @group ) {
					next unless defined $member->{'uuid'} && length $member->{'uuid'};
					my $is_keep = ($member->{'uuid'} // '') eq ($keep->{'uuid'} // '');
					my $refs = &subs::db_query('select uuid, options from appointments where options like ?', '%' . ($member->{'uuid'} // '') . '%')->hashes || [];
					foreach my $ref ( @{$refs} ) {
						my $opts = eval { decode_json($ref->{'options'}) };
						next unless ref $opts eq 'ARRAY';
						my $changed = 0;
						foreach my $o ( @{$opts} ) {
							next unless ref $o eq 'HASH';
							if (($o->{'uuid'} // '') eq ($member->{'uuid'} // '')) {
								$o->{'uuid'} = $keep->{'uuid'};
								$changed = 1;
							}
							if (($o->{'name'} // '') =~ /^\s*\Q$key\E\s*$/i) {
								$o->{'name'} = $canon{$key};
								$changed = 1;
							}
						}
						&subs::db_update('appointments', { options => encode_json($opts) }, { uuid => $ref->{'uuid'} }) if $changed;
					}
					next if $is_keep;
					&subs::db_delete('option', { uuid => $member->{'uuid'} });
					$removed++;
				}
				my $chars = eval { decode_json($keep->{'characteristics'} // '') };
				$chars = [] unless ref $chars eq 'ARRAY';
				my ($prior) = grep { ref $_ eq 'HASH' && ($_->{'name'} // '') eq 'option_category' } @{$chars};
				my $stamp = (ref $prior eq 'HASH' && defined $prior->{'timestamp'}) ? $prior->{'timestamp'} : $now;
				my @others = grep { ref $_ eq 'HASH' && ($_->{'name'} // '') ne 'option_category' } @{$chars};
				my $want = encode_json([ {
					name => 'option_category',
					value => $cat_uuid,
					timestamp => $stamp,
					uuid => 'games_option_category_' . $keep->{'uuid'},
				}, @others ]);
				my %up;
				$up{'name'} = $canon{$key} if ($keep->{'name'} // '') ne $canon{$key};
				$up{'description'} = $canon{$key} if ($keep->{'description'} // '') ne $canon{$key};
				$up{'unit'} = 'games' if ($keep->{'unit'} // '') ne 'games';
				$up{'def'} = 'off' if ($keep->{'def'} // '') ne 'off';
				$up{'save_app'} = '' if ($keep->{'save_app'} // '') ne '';
				$up{'characteristics'} = $want if ($keep->{'characteristics'} // '') ne $want;
				if (scalar keys %up) {
					$up{'server_time'} = $now;
					&subs::db_update('option', \%up, { uuid => $keep->{'uuid'} });
				}
			}
			&subs::say_it("backfill games_options_v1: removed $removed duplicate game option(s)");
			return 1;
		},
		'games_options_v2' => sub {
			# The game is its own app as well as an option of Games. The first pass
			# cleared save_app when it collapsed the hand-made option; restore it so
			# selecting the option (or the browser's own attach) writes the child
			# record. The child's key is unformat_name('Solitaire') = `solitaire`, the
			# app that already holds the earlier recordings, not a second
			# `Solitaire` app.
			my $now = &subs::rightNow();
			my $cat_uuid = 'games_option_category_v1';
			my $cat = &subs::db_select('option_category', undef, { app => 'games', uuid => $cat_uuid })->hashes->[0];
			unless ($cat && ($cat->{'uuid'} // '') ne '') {
				&subs::db_insert('option_category', {
					app => 'games',
					name => 'Games',
					uuid => $cat_uuid,
					timestamp => $now,
					server_time => $now,
				});
			}
			my %canon = (solitaire => 'Solitaire', mahjong => 'Mahjong', blackjack => 'Blackjack', twirl => 'Twirl');
			my $rows = &subs::db_query("select * from option where app = 'games'")->hashes || [];
			my $n = 0;
			foreach my $row ( @{$rows} ) {
				my $key = lc($row->{'name'} // '');
				$key =~ s/^\s+|\s+$//g;
				next unless $canon{$key};
				my %up;
				$up{'save_app'} = 'on' if (($row->{'save_app'} // '') ne 'on');
				$up{'name'} = $canon{$key} if ($row->{'name'} // '') ne $canon{$key};
				my $chars = eval { decode_json($row->{'characteristics'} // '') };
				$chars = [] unless ref $chars eq 'ARRAY';
				my ($prior) = grep { ref $_ eq 'HASH' && ($_->{'name'} // '') eq 'option_category' } @{$chars};
				unless ($prior && ($prior->{'value'} // '') eq $cat_uuid) {
					my @others = grep { ref $_ eq 'HASH' && ($_->{'name'} // '') ne 'option_category' } @{$chars};
					my $stamp = (ref $prior eq 'HASH' && defined $prior->{'timestamp'}) ? $prior->{'timestamp'} : $now;
					$up{'characteristics'} = encode_json([ {
						name => 'option_category',
						value => $cat_uuid,
						timestamp => $stamp,
						uuid => 'games_option_category_' . $row->{'uuid'},
					}, @others ]);
				}
				if (scalar keys %up) {
					$up{'server_time'} = $now;
					&subs::db_update('option', \%up, { uuid => $row->{'uuid'} });
					$n++;
				}
			}
			&subs::say_it("backfill games_options_v2: marked $n game option(s) as their own app");
			return 1;
		},
		'remote_machine_payload_prune_v1' => sub {
			# Rows written before the mirror/data views still carry the whole
			# login body and each peer's full row. Rewrite them once; the live
			# write paths now use the views, so only this at-rest copy is left.
			return &subs::remote_machine_payload_backfill();
		},
		'music_settings_per_machine' => sub {
			# Music's remembered view - layout, shuffle, search, repeat, the
			# archive switch and which folder buttons are lit - is the machine's
			# own, not its device class's: the laptop and the table are both
			# 'computer', and the table's shuffle used to become the laptop's.
			# Copy what this machine holds today onto its signatorial once, so
			# the upgrade keeps the window it was showing; later writes go there
			# directly and never touch the class row again.
			my $machine = &subs::signatorial_designer();
			my $class = &subs::device_setter();
			return 0 unless defined $machine && length $machine && $machine ne $class;
			my @apps = @gb::machine_setting_apps;
			return 1 unless scalar @apps;
			my $in = join ',', ('?') x scalar @apps;
			my $rows = &subs::db_query("select * from settings where app in ($in) and device = ?", @apps, $class)->hashes || [];
			my $copied = 0;
			foreach my $row ( @{$rows} ) {
				next unless defined $row->{'app'} && defined $row->{'setting'};
				my $exists = &subs::db_query(
					'select 1 from settings where app = ? and setting = ? and device = ? and subsetting is ? limit 1',
					$row->{'app'}, $row->{'setting'}, $machine, $row->{'subsetting'}
				)->hashes->[0];
				next if $exists;
				my $now = &subs::rightNow();
				my %copy = (
					app => $row->{'app'},
					setting => $row->{'setting'},
					value => $row->{'value'},
					device => $machine,
					timestamp => $now,
					server_time => $now,
					uuid => &subs::random_string_creator(20),
				);
				$copy{'subsetting'} = $row->{'subsetting'} if defined $row->{'subsetting'};
				$copy{'seed'} = $row->{'seed'} if defined $row->{'seed'};
				&subs::db_insert('settings', \%copy);
				$copied++;
			}
			&subs::say_it("backfill music_settings_per_machine: copied $copied row(s) onto " . substr($machine, 0, 8));
			return 1;
		},
		'purchase_source_uuid_v1' => sub {
			# Old purchase rows were written before the child uuid carried its
			# transaction, so they name no source_uuid and the ledger cannot tell a
			# purchase breakdown from a second purchase. Link each to the one
			# transaction it belongs to; an ambiguous row is left for a person.
			my $linked = 0;
			my @appt_purchases = @{ &subs::db_query("select uuid, timestamp, account, total, amount from appointments where type='purchase' and (source_uuid is null or source_uuid='' or source_uuid not in (select uuid from appointments where type='transaction'))")->hashes || [] };
			my @appt_tx = @{ &subs::db_query("select uuid, timestamp, account, total, amount from appointments where type='transaction'")->hashes || [] };
			foreach my $purchase ( @appt_purchases ) {
				my $parent = purchase_source_uuid_parent($purchase, \@appt_tx);
				next unless $parent;
				&subs::db_update('appointments', { source_uuid => $parent->{'uuid'} }, { uuid => $purchase->{'uuid'} });
				$linked++;
			}
			my $ledger_linked = 0;
			my @ledger_purchases = @{ &subs::db_query("select uuid, timestamp, account, total, amount from warehouse where kind='money' and type='purchase' and (source_uuid is null or source_uuid='' or source_uuid not in (select uuid from warehouse where kind='money' and type='transaction'))")->hashes || [] };
			my @ledger_tx = @{ &subs::db_query("select uuid, timestamp, account, total, amount from warehouse where kind='money' and type='transaction'")->hashes || [] };
			foreach my $purchase ( @ledger_purchases ) {
				my $parent = purchase_source_uuid_parent($purchase, \@ledger_tx);
				next unless $parent;
				&subs::db_query('update warehouse set source_uuid=?, server_time=? where kind=? and uuid=?', $parent->{'uuid'}, &subs::rightNow(), 'money', $purchase->{'uuid'});
				$ledger_linked++;
			}
			&subs::say_it('backfill purchase_source_uuid_v1: linked ' . $linked . ' appointment(s) and ' . $ledger_linked . ' ledger row(s)');
			return 1;
		},
		'ai_custom_endpoints_house_wide' => sub {
			# The custom OpenAI-compatible endpoint list and its API keys are one
			# answer for the house. Older builds stored them on the machine that
			# added them, so a phone never saw the list. Copy the newest per-device
			# value for each such setting onto the `all` row when no house row exists.
			my $made = 0;
			my $rows = &db_query(
				"select setting, value, device from settings where app = ? and device != ? and value is not null and value != '' "
				. "and (setting = ? or setting like 'custom_%_key') "
				. "order by cast(coalesce(server_time, timestamp, 0) as integer) desc, cast(coalesce(timestamp, 0) as integer) desc",
				'mail', &warranty_device(), 'ai_custom_endpoints'
			)->hashes || [];
			my %seen;
			foreach my $row ( @{$rows} ) {
				my $setting = $row->{'setting'} // '';
				next unless &ai_house_setting('mail', $setting);
				next if $seen{$setting}++;
				my $house = &db_query(
					'select 1 from settings where app = ? and setting = ? and device = ? limit 1',
					'mail', $setting, &warranty_device()
				)->hashes->[0];
				next if $house;
				my $now = &rightNow();
				&db_insert('settings', {
					app => 'mail',
					setting => $setting,
					value => $row->{'value'},
					device => &warranty_device(),
					timestamp => $now,
					server_time => $now,
					uuid => &random_string_creator(20)
				});
				$made++;
			}
			&say_it('backfill ai_custom_endpoints_house_wide: wrote ' . $made . ' house setting(s)');
			return 1;
		},
		'ai_custom_endpoints_house_repair' => sub {
			# Older peer sync folded the house `all` row for the custom
			# OpenAI-compatible endpoint list and its keys onto each receiving
			# machine's device class. The reader asks `all` first, so the stale
			# house row kept showing even when the newer value was already here
			# under device `server` or `computer`. Promote the newest per-device
			# value onto `all` when it is newer than the house row.
			my $made = 0;
			my $rows = &db_query(
				"select setting, value, device, server_time from settings where app = ? and device != ? and value is not null and value != '' "
				. "and (setting = ? or setting like 'custom_%_key') "
				. "order by cast(coalesce(server_time, timestamp, 0) as integer) desc, cast(coalesce(timestamp, 0) as integer) desc",
				'mail', &warranty_device(), 'ai_custom_endpoints'
			)->hashes || [];
			my %seen;
			foreach my $row ( @{$rows} ) {
				my $setting = $row->{'setting'} // '';
				next unless &ai_house_setting('mail', $setting);
				next if $seen{$setting}++;
				my $house = &db_query(
					'select value, server_time from settings where app = ? and setting = ? and device = ? order by cast(server_time as integer) desc limit 1',
					'mail', $setting, &warranty_device()
				)->hashes->[0];
				next if $house && (($house->{'server_time'} || 0) + 0) >= (($row->{'server_time'} || 0) + 0);
				my $now = &rightNow();
				if ($house) {
					&db_query(
						'update settings set value = ?, timestamp = ?, server_time = ?, seed = ? where app = ? and setting = ? and device = ?',
						$row->{'value'}, $now, $now, 'no', 'mail', $setting, &warranty_device()
					);
				}
				else {
					&db_insert('settings', {
						app => 'mail',
						setting => $setting,
						value => $row->{'value'},
						device => &warranty_device(),
						timestamp => $now,
						server_time => $now,
						uuid => &random_string_creator(20),
						seed => 'no'
					});
				}
				$made++;
			}
			&say_it('backfill ai_custom_endpoints_house_repair: repaired ' . $made . ' house setting(s)');
			return 1;
		},
		'audit_cadence_house_wide' => sub {
			# The audit cadences are one answer for the whole house, but older
			# builds wrote them onto the machine's device class. The dispatcher is
			# elected by class (a server), so a computer's daily cadence never
			# reached it. Copy the newest per-class value onto the `all` row; where
			# no value exists, seed the three cadences the house wants running. The
			# read path now asks `all`, so this is the row every dispatcher sees.
			my @cadence = qw(where_audit_cadence guide_audit_cadence persona_audit_cadence refresh_rate_cadence coding_tools_audit_cadence);
			my @enabled = qw(where_audit_enabled guide_audit_enabled persona_audit_enabled refresh_rate_enabled coding_tools_audit_enabled);
			my %seed = (
				where_audit_cadence => 'daily',
				guide_audit_cadence => 'daily',
				coding_tools_audit_cadence => 'daily',
			);
			my $made = 0;
			foreach my $setting ( @cadence, @enabled ) {
				my $house = &db_query(
					'select 1 from settings where app = ? and setting = ? and device = ? limit 1',
					'__president', $setting, &warranty_device()
				)->hashes->[0];
				next if $house;
				my $winner = &db_query(
					'select value from settings where app = ? and setting = ? and device != ? and value is not null and value != ? '
					. 'order by cast(coalesce(server_time, timestamp, 0) as integer) desc, cast(coalesce(timestamp, 0) as integer) desc limit 1',
					'__president', $setting, &warranty_device(), ''
				)->hashes->[0];
				my $value = ($winner && defined $winner->{'value'} && length $winner->{'value'})
					? $winner->{'value'} : $seed{$setting};
				next unless defined $value && length $value;
				my $now = &rightNow();
				&db_insert('settings', {
					app => '__president',
					setting => $setting,
					value => $value,
					device => &warranty_device(),
					timestamp => $now,
					server_time => $now,
					uuid => &random_string_creator(20)
				});
				$made++;
			}
			&say_it('backfill audit_cadence_house_wide: wrote ' . $made . ' house audit setting(s)');
			return 1;
		},
		'transaction_quantity_sign_v1' => sub {
			# Quantity follows the goods: an expense/purchase adds (+), an
			# income/sale removes (-), a refund follows its ledger direction.
			# Repair historical rows and their mirrors; a negative expense that
			# wrote a negative stock row gets the goods put back on the shelf.
			my $rows = &db_query(
				"select * from appointments where type='transaction' and movement in ('expense','income','refund') and quantity is not null and quantity != ''"
			)->hashes || [];
			my ($updated, $data_only, $stock_fixed) = (0, 0, 0);
			my $now = &rightNow();
			foreach my $row ( @{$rows} ) {
				my $movement = $row->{'movement'} // '';
				my $direction = $row->{'refund_direction'} // '';
				if ($movement eq 'refund' && $direction !~ /^(?:in|out)$/) {
					my $orig = $row->{'refund_of'}
						? &db_query("select movement from appointments where uuid=? and type='transaction' limit 1", $row->{'refund_of'})->hashes->[0]
						: undef;
					my $om = $orig ? ($orig->{'movement'} // '') : '';
					$direction = $om eq 'expense' ? 'in' : ($om eq 'income' ? 'out' : '');
				}
				my $old_raw = $row->{'quantity'};
				my $new_qty = &subs::transaction_quantity_signed($movement, $old_raw, $direction);
				my $old_num = &subs::numeric_formatter($old_raw) + 0;
				my $new_num = &subs::numeric_formatter($new_qty) + 0;
				my $doc = eval { decode_json($row->{'data'} || '') } || {};
				my $doc_changed = 0;
				my $bucket = (ref $doc eq 'HASH' && ref $doc->{$movement} eq 'HASH') ? $doc->{$movement} : undef;
				if ($bucket) {
					foreach my $key ( keys %{$bucket} ) {
						next if $key eq 'totals' || $key eq 'crypto';
						my $line = $bucket->{$key};
						next unless ref $line eq 'HASH';
						next unless defined $line->{'quantity'} && $line->{'quantity'} =~ /[0-9]/;
						my $nq = &subs::transaction_quantity_signed($movement, $line->{'quantity'}, $direction);
						if ($nq ne $line->{'quantity'}) { $line->{'quantity'} = $nq; $doc_changed = 1; }
					}
					if (ref $bucket->{'totals'} eq 'HASH' && defined $bucket->{'totals'}->{'quantity'} && $bucket->{'totals'}->{'quantity'} =~ /[0-9]/) {
						my $nq = &subs::transaction_quantity_signed($movement, $bucket->{'totals'}->{'quantity'}, $direction);
						if ($nq ne $bucket->{'totals'}->{'quantity'}) { $bucket->{'totals'}->{'quantity'} = $nq; $doc_changed = 1; }
					}
				}
				my $new_data = $doc_changed ? encode_json($doc) : undef;
				if ($new_qty ne $old_raw) {
					my %set = (quantity => $new_qty, server_time => $now);
					$set{'data'} = $new_data if $doc_changed;
					&db_update('appointments', \%set, { uuid => $row->{'uuid'} });
					$updated++;
				}
				elsif ($doc_changed) {
					&db_update('appointments', { data => $new_data, server_time => $now }, { uuid => $row->{'uuid'} });
					$data_only++;
				}
				my $money = &db_query(
					"select quantity, data from warehouse where kind='money' and uuid=? limit 1", $row->{'uuid'}
				)->hashes->[0];
				if ($money) {
					my %mset;
					$mset{'quantity'} = $new_qty if ($money->{'quantity'} // '') ne $new_qty;
					$mset{'data'} = $new_data if defined $new_data && ($money->{'data'} // '') ne $new_data;
					if (keys %mset) {
						$mset{'server_time'} = $now;
						&db_update('warehouse', \%mset, { kind => 'money', uuid => $row->{'uuid'} });
					}
				}
				if ($movement eq 'expense' && $old_num < 0 && $new_num > 0) {
					my $stock = &db_query(
						"select rowid as row_id, quantity from warehouse where kind='stock' and app_uuid=? and cast(quantity as real) < 0",
						$row->{'uuid'}
					)->hashes || [];
					foreach my $sr ( @{$stock} ) {
						&db_update('warehouse',
							{ quantity => abs(&subs::numeric_formatter($sr->{'quantity'}) + 0), server_time => $now },
							{ rowid => $sr->{'row_id'}, kind => 'stock' });
						$stock_fixed++;
					}
				}
			}
			&say_it('backfill transaction_quantity_sign_v1: ' . $updated . ' appointment(s), '
				. $data_only . ' data-only, ' . $stock_fixed . ' stock row(s)');
			return 1;
		},
		'vape_backfill_dedupe_v1' => sub {
			# Some machines ran the vape backfill from more than one worker before
			# the backfill table recorded it, writing every stock-in, shelf draw
			# and usage row three times. Keep one row per source identity.
			my $before = &db_query(
				"select count(*) as n from warehouse w join appointments a on a.uuid = w.app_uuid and a.app='vape'"
				. " where w.kind in ('stock','usage') and w.data like '%\"source\":\"vape\"%'"
			)->hashes->[0];
			my $before_n = ($before ? ($before->{'n'} || 0) : 0) + 0;
			&db_query(
				"delete from warehouse where rowid in ("
				. " select w.rowid from warehouse w join appointments a on a.uuid = w.app_uuid and a.app='vape'"
				. " where w.kind in ('stock','usage') and w.data like '%\"source\":\"vape\"%'"
				. " and w.rowid > ("
				. "   select min(w2.rowid) from warehouse w2 where w2.app_uuid = w.app_uuid"
				. "   and coalesce(w2.item,'') = coalesce(w.item,'')"
				. "   and coalesce(w2.place,'') = coalesce(w.place,'')"
				. "   and coalesce(w2.kind,'') = coalesce(w.kind,'')"
				. "   and coalesce(w2.type,'') = coalesce(w.type,'')"
				. "   and cast(w2.quantity as real) = cast(w.quantity as real)"
				. "   and coalesce(w2.timestamp,'') = coalesce(w.timestamp,'')"
				. "   and coalesce(w2.data,'') = coalesce(w.data,'')"
				. " )"
				. ")"
			);
			my $after = &db_query(
				"select count(*) as n from warehouse w join appointments a on a.uuid = w.app_uuid and a.app='vape'"
				. " where w.kind in ('stock','usage') and w.data like '%\"source\":\"vape\"%'"
			)->hashes->[0];
			my $after_n = ($after ? ($after->{'n'} || 0) : 0) + 0;
			&say_it('backfill vape_backfill_dedupe_v1: ' . $before_n . ' -> ' . $after_n . ' vape ledger row(s)');
			return 1;
		},
		'vape_usage_rate_recompute_v2' => sub {
			# Final calibration after the duplicate ledger rows and repaired 1 mL
			# purchases are in order; a person's own setting still wins.
			my $app = 'vape';
			my $now = &rightNow();
			my $row = &db_query(
				"select rowid as row_id, value, server_time from settings where app=? and setting='usage_rate' order by rowid desc limit 1",
				$app
			)->hashes->[0];
			return 1 unless $row;
			my $bf = &db_query("select server_time from backfills where name='vape_usage_rate_recompute_v1' limit 1")->hashes->[0];
			if ($bf && $row->{'server_time'} && abs(($row->{'server_time'} // 0) - ($bf->{'server_time'} // 0)) > 600000) {
				&say_it('backfill vape_usage_rate_recompute_v2: stored usage_rate was set by a person; left alone');
				return 1;
			}
			my $rate = &subs::usage_rate_for($app, $now, 1);
			my $value = $rate->{'value'} || 0;
			if ($value > 0) {
				my $text = sprintf('%.4f', $value) . ' ' . ($rate->{'unit'} || 'each');
				if (($row->{'value'} // '') ne $text) {
					&db_update('settings', { value => $text, server_time => $now }, { rowid => $row->{'row_id'} });
				}
				&say_it('backfill vape_usage_rate_recompute_v2: ' . $text);
			}
			return 1;
		},
		'vape_merge_slth_v1' => sub {
			# Fold the historical spelling `slth` into the real Stlth shelf:
			# warehouse rows, transaction/appointment items and the umbrella list.
			my $now = &rightNow();
			my ($warehouse_n, $appt_n, $setting_n) = (0, 0, 0);
			my $fix_item;
			$fix_item = sub {
				my ($node, $changed) = @_;
				return unless ref $node;
				if (ref $node eq 'HASH') {
					foreach my $k ( keys %{$node} ) {
						my $v = $node->{$k};
						if (lc($k) eq 'item' && defined $v && !ref $v && $v =~ /^\s*slth\s*$/i) {
							$node->{$k} = 'Stlth';
							$$changed++;
						}
						elsif (ref $v) { $fix_item->($v, $changed); }
					}
				}
				elsif (ref $node eq 'ARRAY') {
					foreach my $v ( @{$node} ) { $fix_item->($v, $changed) if ref $v; }
				}
			};
			my $wrows = &db_query("select rowid as row_id from warehouse where lower(item)='slth'")->hashes || [];
			foreach my $r ( @{$wrows} ) {
				&db_update('warehouse', { item => 'stlth', server_time => $now }, { rowid => $r->{'row_id'} });
				$warehouse_n++;
			}
			my $arows = &db_query(
				"select uuid, app, item, data from appointments where lower(item)='slth' or lower(app)='slth' or lower(data) like '%slth%'"
			)->hashes || [];
			foreach my $r ( @{$arows} ) {
				my %set;
				$set{'app'} = 'stlth' if defined $r->{'app'} && lc($r->{'app'}) eq 'slth';
				$set{'item'} = 'stlth' if defined $r->{'item'} && $r->{'item'} =~ /^\s*slth\s*$/i;
				my $doc = eval { decode_json($r->{'data'} || '') };
				my $dchanged = 0;
				if (ref $doc eq 'HASH') { $fix_item->($doc, \$dchanged); }
				$set{'data'} = encode_json($doc) if $dchanged;
				next unless keys %set;
				$set{'server_time'} = $now;
				&db_update('appointments', \%set, { uuid => $r->{'uuid'} });
				$appt_n++;
			}
			my $srows = &db_query(
				"select rowid as row_id, setting, value from settings where (app='vape' and setting='stock_items')"
				. " or (setting in ('stock_item','stock_place') and lower(value)='slth')"
			)->hashes || [];
			foreach my $r ( @{$srows} ) {
				my $new;
				if ($r->{'setting'} eq 'stock_items') {
					my $list = eval { decode_json($r->{'value'} || '') };
					my @names = ref $list eq 'ARRAY' ? @{$list} : split /[\s,]+/, ($r->{'value'} // '');
					my (@out, %seen);
					foreach my $n ( @names ) {
						my $x = (defined $n && lc($n) eq 'slth') ? 'stlth' : $n;
						push @out, $x unless $seen{lc($x // '')}++;
					}
					$new = encode_json(\@out);
				}
				else { $new = 'stlth'; }
				next unless defined $new && $new ne ($r->{'value'} // '');
				&db_update('settings', { value => $new, server_time => $now }, { rowid => $r->{'row_id'} });
				$setting_n++;
			}
			&say_it('backfill vape_merge_slth_v1: ' . $warehouse_n . ' warehouse row(s), '
				. $appt_n . ' appointment(s), ' . $setting_n . ' setting(s)');
			return 1;
		},
		'vape_quantity_one_repair_v1' => sub {
			# Repair the vape purchases recorded as quantity 1: copy the real line
			# quantity where the line already holds it, otherwise turn the 1 into
			# the 20 or 30 mL bottle its price names (the $11.30 row -> 20 mL).
			my $app = 'vape';
			my $now = &rightNow();
			my ($fixed, $stock_fixed, $stock_added, $child_fixed) = (0, 0, 0, 0);
			my $valid_unit = sub {
				my ($u) = @_;
				return $u if defined $u && length $u && $gb::measures->{$u};
				return '';
			};
			my $fallback_place = '';
			my $rows = &db_query(
				"select uuid, timestamp, quantity, unit, total, item, data from appointments where app=? and type='transaction' and movement='expense' order by cast(timestamp as integer)",
				$app
			)->hashes || [];
			foreach my $row ( @{$rows} ) {
				my $old_qty = &subs::numeric_formatter($row->{'quantity'} // '') + 0;
				my $doc = eval { decode_json($row->{'data'} || '') };
				my $bucket = (ref $doc eq 'HASH' && ref $doc->{'expense'} eq 'HASH') ? $doc->{'expense'} : undef;
				next unless $bucket;
				my @line_keys = grep { $_ ne 'totals' && $_ ne 'crypto' && ref $bucket->{$_} eq 'HASH' } keys %{$bucket};
				next unless @line_keys;
				my $line = $bucket->{$line_keys[0]};
				my $line_qty = &subs::numeric_formatter($line->{'quantity'} // '') + 0;
				next unless $old_qty == 1 || $line_qty == 1;
				my $top_unit = $row->{'unit'} // '';
				my $line_unit = $line->{'unit'} // '';
				my $unit = $valid_unit->($line_unit) || $valid_unit->($top_unit) || 'mL';
				my $new_qty = $old_qty;
				if ($old_qty == 1 && $line_qty != 1 && $line_qty > 0) {
					$new_qty = $line_qty;
				}
				elsif ($line_qty == 1) {
					$new_qty = abs(($row->{'total'} || 0) + 0) >= 45 ? 30 : 20;
				}
				elsif ($old_qty == 1 && $line_qty <= 0) {
					$new_qty = abs(($row->{'total'} || 0) + 0) >= 45 ? 30 : 20;
				}
				my $changed = $new_qty != $old_qty;
				if (!&$valid_unit($line_unit)) { $line->{'unit'} = $unit; $changed = 1; }
				if (!&$valid_unit($top_unit)) { $top_unit = $unit; $changed = 1; }
				if ($line_qty == 1 && $new_qty != 1) { $line->{'quantity'} = "$new_qty"; $changed = 1; }
				if (!$changed) { next; }
				if (ref $bucket->{'totals'} eq 'HASH') {
					$bucket->{'totals'}->{'quantity'} = "$new_qty" if exists $bucket->{'totals'}->{'quantity'};
					$bucket->{'totals'}->{'unit'} = $top_unit if exists $bucket->{'totals'}->{'unit'};
				}
				my $new_data = encode_json($doc);
				my %set = (quantity => "$new_qty", unit => $top_unit, server_time => $now);
				$set{'data'} = $new_data if $new_data ne ($row->{'data'} // '');
				&db_update('appointments', \%set, { uuid => $row->{'uuid'} });
				$fixed++;
				my $money = &db_query(
					"select rowid as row_id, quantity from warehouse where kind='money' and uuid=? limit 1", $row->{'uuid'}
				)->hashes->[0];
				if ($money) {
					my %mset = (quantity => "$new_qty", server_time => $now);
					$mset{'data'} = $new_data if defined $set{'data'};
					&db_update('warehouse', \%mset, { rowid => $money->{'row_id'} });
				}
				my $children = &db_query(
					"select uuid, quantity, unit from appointments where source_uuid=? and type in ('purchase','sale')",
					$row->{'uuid'}
				)->hashes || [];
				foreach my $ch ( @{$children} ) {
					my $cq = &subs::numeric_formatter($ch->{'quantity'} // '') + 0;
					next unless $cq == 1 || !&$valid_unit($ch->{'unit'});
					&db_update('appointments', { quantity => "$new_qty", unit => $unit, server_time => $now }, { uuid => $ch->{'uuid'} });
					$child_fixed++;
				}
				my $item = $line->{'item'};
				$item = $row->{'item'} unless defined $item && $item =~ /\S/;
				$item = &subs::unformat_name($item) if defined $item && length $item;
				my $srows = &db_query(
					"select rowid as row_id, item, quantity from warehouse where kind='stock' and app_uuid=? and lower(coalesce(data,'')) like '%\"reason\":\"expense\"%'",
					$row->{'uuid'}
				)->hashes || [];
				$srows = &db_query(
					"select rowid as row_id, item, quantity from warehouse where kind='stock' and app_uuid=?",
					$row->{'uuid'}
				)->hashes || [] unless @{$srows};
				if (@{$srows}) {
					foreach my $sr ( @{$srows} ) {
						my $sq = &subs::numeric_formatter($sr->{'quantity'} // '') + 0;
						next if $sq == $new_qty;
						&db_update('warehouse', { quantity => $new_qty, unit => $unit, server_time => $now }, { rowid => $sr->{'row_id'} });
						$stock_fixed++;
					}
				}
				elsif (defined $item && length $item && $new_qty > 0) {
					$fallback_place ||= &subs::warehouse_place_for($app, $item) || &subs::current_place() || '';
					if (length $fallback_place) {
						&subs::warehouse_movement({
							item => $item, quantity => $new_qty, unit => $unit, place => $fallback_place,
							timestamp => $row->{'timestamp'}, app_uuid => $row->{'uuid'}, type => 'stock',
							reason => 'expense', source => $app, source_uuid => $row->{'uuid'},
						});
						$stock_added++;
					}
				}
			}
			&say_it('backfill vape_quantity_one_repair_v1: ' . $fixed . ' transaction(s), '
				. $child_fixed . ' child row(s), ' . $stock_fixed . ' stock fixed, ' . $stock_added . ' stock added');
			return 1;
		},
		'vape_stock_usage_v1' => sub {
			# Vape is the umbrella; Stlth, Geek Bar and the rest are the shelves
			# that hold stock. Seed the purchases that never reached the shelf,
			# calibrate the mL/hour rate from the last year's supply and time,
			# then replay the past sessions so the shelf and the bottom line
			# agree with the history.
			my $app = 'vape';
			my $now = &rightNow();
			my $trans = &db_query(
				"select * from appointments where app=? and type='transaction' and movement='expense' order by cast(timestamp as integer)",
				$app
			)->hashes || [];
			return 1 unless scalar @{$trans};
			my (%items, @purchases);
			foreach my $t ( @{$trans} ) {
				my $doc = eval { decode_json($t->{'data'} || '') } || {};
				my $bucket = (ref $doc eq 'HASH' && ref $doc->{'expense'} eq 'HASH') ? $doc->{'expense'} : {};
				my @lines = grep { ref $_ eq 'HASH' } map { $bucket->{$_} }
					grep { $_ ne 'totals' && $_ ne 'crypto' } keys %{$bucket};
				@lines = ({ item => $t->{'item'}, quantity => $t->{'quantity'}, unit => $t->{'unit'} })
					unless @lines;
				foreach my $line ( @lines ) {
					my $raw_item = $line->{'item'};
					$raw_item = $t->{'item'} unless defined $raw_item && $raw_item =~ /\S/;
					my $raw_qty = $line->{'quantity'};
					$raw_qty = $t->{'quantity'} unless defined $raw_qty && $raw_qty =~ /[0-9]/;
					next unless defined $raw_qty && $raw_qty =~ /[0-9]/;
					my ($qty, $unit) = &subs::quantity_unit_split(
						$raw_qty, ($line->{'unit'} || $t->{'unit'} || 'mL')
					);
					$qty = abs($qty);
					next unless $qty > 0 && $unit && $gb::measures->{$unit};
					my $types = $gb::measures->{$unit}->{'types'} || [];
					next if grep { $_ eq 'currency' || $_ eq 'time' } @{$types};
					foreach my $one ( grep { length } split /,/, &subs::unformat_name($raw_item) ) {
						$items{$one} = 1;
						push @purchases, [ $t, $one, $qty, $unit ];
					}
				}
			}
			my @item_list = sort keys %items;
			my $default_place = &subs::current_place() || '';
			if (!$default_place && @item_list) {
				my $in = join ',', map { '?' } @item_list;
				my $row = &db_query(
					"select place from warehouse where kind='stock' and item in ($in)"
					. " and place is not null and place != '' order by cast(timestamp as integer) desc limit 1",
					@item_list
				)->hashes->[0];
				$default_place = $row->{'place'} if $row && length($row->{'place'} // '');
			}
			if (!$default_place) {
				my $row = &db_query(
					"select app from settings where setting='pos' and value='place' order by app limit 1"
				)->hashes->[0];
				$default_place = $row->{'app'} if $row && length($row->{'app'} // '');
			}
			my $setting_device = &subs::device_setter();
			my $known_row = &db_query(
				"select device from settings where app=? and setting='unit' and device is not null and device != '' limit 1",
				$app
			)->hashes->[0];
			$setting_device = $known_row->{'device'} if $known_row && length($known_row->{'device'} // '');
			my $set_setting = sub {
				my ($key, $value) = @_;
				return unless defined $value && length "$value";
				my $device = $setting_device;
				my $row = &db_query(
					"select rowid as row_id from settings where app=? and setting=? and device=? limit 1",
					$app, $key, $device
				)->hashes->[0];
				if ($row) {
					&db_update('settings', { value => $value, server_time => $now }, { rowid => $row->{'row_id'} });
				}
				else {
					&db_insert('settings', {
						app => $app, setting => $key, value => $value, device => $device,
						timestamp => $now, server_time => $now, uuid => &subs::random_string_creator(20)
					});
				}
			};
			my $stock_in = 0;
			foreach my $p ( @purchases ) {
				my ($t, $item, $qty, $unit) = @{$p};
				my $exists = &db_query(
					"select 1 from warehouse where kind='stock' and app_uuid=? and item=? limit 1",
					$t->{'uuid'}, $item
				)->hashes->[0];
				next if $exists;
				my $place = &subs::warehouse_place_for($app, $item);
				$place = $default_place unless defined $place && length $place;
				next unless defined $place && length $place;
				&subs::warehouse_movement({
					item => $item, quantity => $qty, unit => $unit, place => $place,
					timestamp => $t->{'timestamp'}, app_uuid => $t->{'uuid'}, type => 'stock',
					reason => 'expense', source => $app, source_uuid => $t->{'uuid'},
				});
				$stock_in++;
			}
			my ($default_unit) = map { $_->[3] } @purchases;
			my $known_unit = &subs::setting_grabber({ app => $app, setting => 'unit' });
			$set_setting->('unit', $default_unit)
				if $default_unit && (!defined $known_unit || $known_unit !~ /\S/);
			if (@item_list) {
				$set_setting->('stock_items', encode_json(\@item_list));
				$set_setting->('stock_movement', 'consume');
			}
			my $known_place = &subs::setting_grabber({ app => $app, setting => 'stock_place' });
			$set_setting->('stock_place', $default_place)
				if $default_place && (!defined $known_place || $known_place !~ /\S/);
			my $rate = &subs::usage_rate_for($app, $now);
			if (($rate->{'source'} // '') eq 'auto' && ($rate->{'value'} || 0) > 0) {
				$set_setting->('usage_rate', sprintf('%.4f', $rate->{'value'}) . ' ' . ($rate->{'unit'} || 'each'));
				$rate = { %{$rate}, source => 'setting' };
			}
			my $value = $rate->{'value'} || 0;
			my $unit = $rate->{'unit'} || 'each';
			my ($consumed_n, $usage_n) = (0, 0);
			if ($value > 0 && scalar @item_list) {
				my $existing = &db_query(
					"select distinct app_uuid from warehouse where kind in ('stock','usage') and app_uuid in (select uuid from appointments where app=? and type='stop')",
					$app
				)->hashes || [];
				my %has_use = map { ($_->{'app_uuid'} // '') => 1 } @{$existing};
				my $in = join ',', map { '?' } @item_list;
				my $lot_rows = &db_query(
					"select item, place, min(cast(timestamp as integer)) as first_ts from warehouse"
					. " where kind='stock' and cast(quantity as real) > 0 and coalesce(type,'') != 'inventory'"
					. " and item in ($in) and unit = ?"
					. " and place is not null and place != '' group by item, place"
					. " order by first_ts asc, item asc, place asc",
					@item_list, $unit
				)->hashes || [];
				my (%bal, @lot_order, %seen_lot);
				foreach my $lr ( @{$lot_rows} ) {
					my $key = $lr->{'item'} . "\0" . $lr->{'place'};
					next if $seen_lot{$key}++;
					my $have = &subs::warehouse_on_hand_at($lr->{'item'}, $unit, $lr->{'place'});
					next unless $have > 0;
					$bal{$key} = $have;
					push @lot_order, $key;
				}
				my ($fallback_item, $fallback_place) = ($item_list[0], '');
				if (@lot_order) {
					my ($fi, $fp) = split /\0/, $lot_order[0], 2;
					$fallback_place = $fp;
				}
				$fallback_place ||= &subs::warehouse_place_for($app, $fallback_item)
					|| $default_place || &subs::current_place() || '';
				my $stops = &db_query(
					"select timestamp, stop_timestamp, duration, uuid from appointments where app=? and type='stop' order by cast(timestamp as integer)",
					$app
				)->hashes || [];
				foreach my $s ( @{$stops} ) {
					next if $has_use{$s->{'uuid'} // ''};
					my $start = ($s->{'timestamp'} || 0) + 0;
					my $stop = ($s->{'stop_timestamp'} || 0) + 0;
					my $ms = ($stop > $start) ? ($stop - $start) : abs(&subs::numeric_formatter($s->{'duration'}) + 0);
					next unless $ms > 0;
					my $remaining = ($ms / 3600000) * $value;
					next unless $remaining > 0;
					foreach my $key ( @lot_order ) {
						last if $remaining <= 0.000001;
						my $have = $bal{$key} || 0;
						next if $have <= 0.000001;
						my ($item, $place) = split /\0/, $key, 2;
						my $take = $have < $remaining ? $have : $remaining;
						$bal{$key} = $have - $take;
						$remaining -= $take;
						&subs::warehouse_movement({
							item => $item, quantity => $take * -1, unit => $unit, place => $place,
							timestamp => $s->{'timestamp'}, app_uuid => $s->{'uuid'}, type => 'stock',
							reason => 'consumed', source => $app, source_uuid => $s->{'uuid'},
						});
						$consumed_n++;
					}
					if ($remaining > 0.000001 && length $fallback_place && length $fallback_item) {
						&subs::warehouse_usage({
							item => $fallback_item, quantity => $remaining, unit => $unit, place => $fallback_place,
							timestamp => $s->{'timestamp'}, app_uuid => $s->{'uuid'},
							reason => 'consumed_unstocked', source => $app, source_uuid => $s->{'uuid'},
						});
						$usage_n++;
					}
				}
			}
			my $has_journal = &db_query("select 1 from sqlite_master where type='table' and name='journal'")->hashes->[0];
			eval { &accounting_journal_rebuild() } if $has_journal;
			&say_it('backfill vape_stock_usage_v1: ' . $stock_in . ' stock-in, rate '
				. sprintf('%.3f', $value) . ' ' . $unit . '/h, ' . $consumed_n . ' shelf draw(s), '
				. $usage_n . ' usage row(s)');
			return 1;
		},
		'vape_usage_rate_recompute_v1' => sub {
			# The first vape backfill read the historical stock-in before the
			# filters learned that an explicit stock row may carry its payment
			# account; recompute the auto rate unless a person has since set one.
			my $app = 'vape';
			my $now = &rightNow();
			my $row = &db_query(
				"select rowid as row_id, value, server_time from settings where app=? and setting='usage_rate' order by rowid desc limit 1",
				$app
			)->hashes->[0];
			return 1 unless $row;
			my $bf = &db_query("select server_time from backfills where name='vape_stock_usage_v1' limit 1")->hashes->[0];
			if ($bf && $row->{'server_time'} && abs(($row->{'server_time'} // 0) - ($bf->{'server_time'} // 0)) > 600000) {
				&say_it('backfill vape_usage_rate_recompute_v1: stored usage_rate was set by a person; left alone');
				return 1;
			}
			my $rate = &subs::usage_rate_for($app, $now, 1);
			my $value = $rate->{'value'} || 0;
			if ($value > 0) {
				my $text = sprintf('%.4f', $value) . ' ' . ($rate->{'unit'} || 'each');
				if (($row->{'value'} // '') ne $text) {
					&db_update('settings', { value => $text, server_time => $now }, { rowid => $row->{'row_id'} });
				}
				&say_it('backfill vape_usage_rate_recompute_v1: ' . $text);
			}
			return 1;
		},
		'ai_house_dedupe_v1' => sub {
			# The heartbeat creates ai_house with a unique machine key, but a table
			# built before that constraint kept duplicate rows (two heartbeats for
			# one signatorial). Collapse each machine to its newest row and add the
			# index, so the dispatcher's roster and membership counts see one row
			# each.
			my $has = &db_query("select 1 from sqlite_master where type='table' and name='ai_house'")->hashes->[0];
			return 0 unless $has;
			&db_query(
				'delete from ai_house where rowid not in ('
				. 'select rowid from ai_house a where rowid = ('
				. 'select rowid from ai_house b where b.machine = a.machine '
				. 'order by cast(coalesce(seen, 0) as integer) desc, rowid desc limit 1))'
			);
			my $ok = eval { &db_query('create unique index if not exists idx_ai_house_machine on ai_house (machine)'); 1 };
			&say_it('backfill ai_house_dedupe_v1: ' . ($ok ? 'one row per machine, unique index in place' : 'index could not be added'));
			return $ok ? 1 : 0;
		},
	};
}

1;
