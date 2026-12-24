package Manager;

# manager_budget: route actions moved out of Manager.pl, one sub per route so a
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

# GET /manager/budget
sub action_21514 {
	my $c = shift;
	my $totals = {};
	my $tally = {};
	my $budgets = {};
	my $new_settings = eval { return decode_json $c->param('new_settings') } || {};
	foreach my $ns ( keys %{$new_settings} ) {
		if ($new_settings->{$ns} =~ /[A-Za-z0-9.,-]/gi) {
			if ($ns =~ /_time/gi) {
				$new_settings->{$ns} = &subs::ago_calc($new_settings->{$ns}, &subs::rightNow());
			}
			&subs::setting_setter({ app => 'budget', setting => $ns, value => $new_settings->{$ns} });
		}
		else {
			&subs::setting_deleter({ app => 'budget', setting => $ns });
		}
	}
	&subs::budget_live_push('budget') if scalar keys %{$new_settings};
	my @dollas = qw/amount tax aux total/;
	my @categories = qw/category subcategory/;
	my $categories = { };
	for (my $n = 1; $n <= 100; $n++) {
		my $u = 'subcategory' . $n;
		push @categories, $u;
	#	$categories->{$u} = {};
	}

	my $timestamp = $c->param('timestamp');
	my $time_machine = $c->param('time_machine');
	# A route read without a timestamp reads now, never an undef instant that
	# father_time would turn into a window before the epoch and a 0.00 balance.
	unless (defined $timestamp && $timestamp =~ /^-?[0-9]+$/) {
		$timestamp = &subs::rightNow();
	}

	my $settings = &subs::settings_grabber({ app => 'budget' });
	my $display = $c->param('display') || $settings->{'display'};
	# the display used to carry a budget table; the app is a set of financial
	# statements now, so an old saved budget view lands on the income statement
	$display = 'income_statement' if !defined $display || $display eq '' || $display eq 'budgets';
	if ($settings->{$display . '_display'} ne '') {
		my $d = eval { decode_json $settings->{$display . '_displays'} };
		foreach my $k ( keys %{$d->{$settings->{$display . '_display'}}} ) {
			$c->param($k, $d->{$settings->{$display . '_display'}}->{$k});
			&subs::setting_setter({ app => 'budget', setting => $k, value => $d->{$settings->{$display . '_display'}}->{$k} });
		}
		$d->{$settings->{$display . '_display'}}->{$display . '_display'} = $settings->{$display . '_display'};
		$settings = &subs::settings_grabber({ app => 'budget' });
	}
	my $display_categorization = $settings->{'display_categorization'};
	my $scope = $settings->{'scope'} || 'hour';
	my @ledger_movements = qw/income expense refund transfer payment advance payable/;
	my %known_movement = map { $_ => 1 } ('all', @ledger_movements);
	my $movement = eval { decode_json $c->param('movement') || $settings->{'movement'} } || ['all'];
	$movement = [$movement] unless ref $movement eq 'ARRAY';
	$movement = [ grep { $known_movement{$_} } @{$movement} ];
	$movement = ['all'] unless scalar @{$movement};

	my $project = eval { decode_json $c->param('projects') || $settings->{'projects'} } || ['all'];
	my $account = eval { decode_json $c->param('accounts') || $settings->{'accounts'} } || ['all'];
	my $columns = eval { decode_json $c->param('columns') || $settings->{'columns'} } || ['all'];
	my $timeshift = $c->param('timeshift');
	my ($db,$database,$sql) = &subs::database_grabber();
	my @columns = qw/app when occurences occurence_budget duration duration_budget duration_percent total_budget manufacturer item vendor account project amount tax aux total/;
	my $tr = {};

	my @time_scopes = ('next', 'this','last');
	my @time_widths;

	my @time_lengths = qw/minute hour day week month year/;
	if ($settings->{'s_visual'} eq 'allocation') {
		@time_scopes = undef;
		for (my $n = 0; $n <= 366; $n++) {
			push @time_scopes, $n;
		}
		@time_lengths = qw/second minute hour mday month year wday yday isdst/;
		@time_widths = ( 60, 60, 24, 31, 12, 150, 7, 365, 2 );
	}
	else {
		for (my $n = 2; $n <= 30; $n++) {
			push @time_scopes, $n . 'last';
			unshift @time_scopes, $n . 'next';
		}
	}


	my ($bt,$t1,$t2);
	# a father_time window ends on the next period's first instant, so that bound
	# is exclusive; an end_time the user picked stays inclusive
	my $t2_comp = '<=';
	# A click on the chart names a window outright. It is the period the person
	# pointed at, so it wins over the scope and is not written to the settings:
	# the next control they touch puts the app back on its own window.
	my $period_start = $c->param('period_start');
	my $period_end = $c->param('period_end');
	if (defined $period_start && defined $period_end
		&& $period_start =~ /^[0-9]+$/ && $period_end =~ /^[0-9]+$/
		&& $period_end > $period_start) {
		$bt = $period_start + 0;
		$t2 = $period_end + 0;
	}
	elsif ($settings->{'start_time'} || $settings->{'end_time'}) {
		$bt = $settings->{'start_time'};
		$t2 = $settings->{'end_time'};
		if ($settings->{'start_time'} && !$settings->{'end_time'}) {
			$t2 = &subs::rightNow();
		}
		elsif (!$settings->{'start_time'} && $settings->{'end_time'}) {
			$bt = &subs::rightNow();
		}
	}
	else {
		if ($time_machine) {
			$timestamp = &time_machine_resolve($time_machine,$timestamp);
		}
		if ($timeshift) {
			$timestamp = &subs::ago_calc($timeshift,$timestamp);
		}
		$bt = &subs::time_span($scope, $timestamp); #timestamp at beginning
		$t1 = ($timestamp - $bt);
		$t2 = ($timestamp);
		# the multiplier widens the window in whole periods, the same way the
		# inventory's Nnext windows read it
		($bt, $t2) = &father_time({
			scope => $scope,
			ts => ($settings->{'time_when'} || 'this'),
			lock => $settings->{'s_lock'},
			timestamp => $timestamp,
			periods => $settings->{'when_multiplier'} || 1
		});
		# father_time's far edge is the next period's first instant; the window is
		# inclusive, so stop on its last millisecond. The label, the statement
		# bounds and the chart stops then all mean the same instant.
		$t2 = $t2 - 1 if $t2 > $bt;
	}
	my $total_duration = $t2 - $bt;
	my $last_inventory = $bt;
	my $accountals = &subs::db_query('select distinct(app) from settings where (setting=? or setting =?) and value=? order by app', 'pos', 'mab', 'account');
	my $accounts = $accountals->hashes;

	push @{$accounts}, { app => 'gallery' };
	unshift @{$accounts}, { app => 'all' };

	my $all_accounts = $accounts;
	unless (grep { $_ eq 'all' } @{$account}) {
		my @acco;
		foreach my $a ( @{$account} ) {
			push @acco, grep { $_->{'app'} eq $a } @{$accounts};
		}
	$accounts = \@acco;
	}

	my $acc = {};

	my $all_columns = \@columns;
	if (grep { $_ eq 'all' } @{$columns}) {
		$columns = $all_columns;
	}

	my $projections = &subs::db_query('select distinct(app) from settings where (setting=? or setting=?) and value=? order by app', 'pos', 'mab', 'project');
	my $projects = $projections->hashes;
	unshift @{$projects}, { app => 'all' };
	my $all_projects = $projects;
	unless (grep { $_ eq 'all' } @{$project}) {
		my @proj;
		foreach my $a ( @{$project} ) {
			push @proj, grep { $_->{'app'} eq $a } @{$projects};
		}
		$projects = \@proj;
	}

	# the invoices display is a document ledger, not a money tally: collect the
	# documents once. (The old code ran this query inside the account loop as well,
	# which returned the same unrestricted window once per account and multiplied
	# every transaction - and its total - by the number of accounts.)
	my $documents = [];
	if ($display eq 'invoices') {
		my $docr = &subs::db_query("select * from appointments where type in ('invoice','quote') and timestamp >= ? and timestamp $t2_comp ? order by timestamp desc", $last_inventory, $t2)->hashes;
		foreach my $doc ( @{$docr} ) {
			$doc->{'data'} = eval { return decode_json $doc->{'data'} } || {};
			my $numbers = $doc->{'data'}->{'numbers'} || {};
			my $paid = 0;
			foreach my $p ( @{$doc->{'data'}->{'payments'} || []} ) {
				$paid += $p->{'amount'} if defined $p->{'amount'} && $p->{'amount'} =~ /[0-9]/;
			}
			$doc->{'paid'} = $paid;
			$doc->{'balance'} = defined $numbers->{'balance'} ? $numbers->{'balance'} : ($numbers->{'total'} || 0) - $paid;
			$doc->{'formatted_type'} = &subs::format_name($doc->{'type'});
			$doc->{'formatted_item'} = &subs::format_name($doc->{'data'}->{'item'});
			$doc->{'formatted_total'} = &subs::price_formatter($numbers->{'total'} || 0);
			$doc->{'formatted_paid'} = &subs::price_formatter($paid);
			$doc->{'formatted_balance'} = &subs::price_formatter($doc->{'balance'});
			$doc->{'formatted_status'} = $doc->{'status'} ? &subs::format_name($doc->{'status'}) : ($doc->{'type'} eq 'quote' ? 'Draft' : 'Open');
			$totals->{'documents'}->{'count'}++;
			$totals->{'documents'}->{$doc->{'type'}}->{'count'}++;
			foreach my $key ( qw/total paid balance/ ) {
				my $value = $key eq 'total' ? ($numbers->{'total'} || 0) : $key eq 'paid' ? $paid : $doc->{'balance'};
				$totals->{'documents'}->{$key} += $value;
				$totals->{'documents'}->{$doc->{'type'}}->{$key} += $value;
			}
		}
		push @{$documents}, @{$docr};
	}
	my @all_transactions;
	foreach my $accounting ( @{$accounts}) {
		next if $acc->{$accounting->{'app'}};
		$accounting->{'balance'} = 0;
		$accounting->{'starting_balance'} = 0;
		$accounting->{'delta'} = 0;
		$accounting->{'journals'} = [];
		$accounting->{'settings'} = &subs::settings_grabber({ app => $accounting->{'app'} });
		my $inventory = &subs::db_query('select * from appointments where app=? and type=? and movement=? order by timestamp', $accounting->{'app'}, 'transaction','inventory');
		my $inv = $inventory->hashes;
		my $last_anchor = $bt;
		foreach my $i ( @{$inv} ) {
			if ($i->{'timestamp'} < $bt) {
				$accounting->{'balance'} = $i->{'amount'};
				$accounting->{'starting_balance'} = $i->{'amount'};
				push @{$accounting->{'journals'}}, { amount => $accounting->{'balance'}, timestamp => $i->{'timestamp'} };
				$last_anchor = $i->{'timestamp'};
			}
		}
		# the money moves now come from the warehouse ledger; the balance anchors
		# (inventory-movement appointments) are kept where they are for now, so the
		# statement is unchanged while the money it tallies lives on the ledger
		my $money_moves = &subs::db_query("select * from warehouse where kind = 'money' and type = 'transaction' and account = ? and timestamp >= ? and timestamp $t2_comp ? order by timestamp",
			$accounting->{'app'},$last_anchor,$t2)->hashes;
		# Only a transaction-type inventory row is a money anchor. A washroom
		# stop (type 'stop', movement 'inventory') may carry the Koho account,
		# but it has no amount and must not reset the running balance. Anchors
		# before the window were already read above, so only window anchors are
		# fetched here - reading from the last anchor repeated it.
		my $money_anchors = &subs::db_query("select * from appointments where account = ? and type = ? and movement = ? and timestamp >= ? and timestamp $t2_comp ? order by timestamp",
			$accounting->{'app'}, 'transaction', 'inventory', $bt,$t2)->hashes;
		push @all_transactions, sort { $a->{'timestamp'} <=> $b->{'timestamp'} } (@{$money_moves}, @{$money_anchors});
		$acc->{$accounting->{'app'}} = $accounting;
	}
	@all_transactions = sort { $a->{'timestamp'} <=> $b->{'timestamp'} } @all_transactions;
	# The running balance and the balance chart read every money move in the
	# window; the movement and project choices narrow the ledger rows only, so a
	# filter can never change what an account holds.
	my @window_transactions;
	foreach my $t ( @all_transactions ) {
		my $owner = $acc->{$t->{'account'}};
		next unless $owner;
		if (($t->{'movement'} || '') eq 'inventory') {
			$owner->{'balance'} = $t->{'amount'};
			push @{$owner->{'journals'}}, { amount => $owner->{'balance'}, timestamp => $t->{'timestamp'} };
			next;
		}
		$owner->{'balance'} = ($owner->{'balance'} || 0) + ($t->{'total'} || 0);
		push @{$owner->{'journals'}}, { amount => $owner->{'balance'}, timestamp => $t->{'timestamp'} };
		if ($t->{'timestamp'} < $bt) {
			$owner->{'starting_balance'} = $owner->{'balance'};
		}
		elsif ($t->{'timestamp'} >= $bt && $t->{'timestamp'} <= $t2) {
			push @window_transactions, $t;
		}
	}
	foreach my $accounting ( values %{$acc} ) {
		next unless ref $accounting eq 'HASH';
		$accounting->{'balance'} = ($accounting->{'balance'} || 0) + 0;
		$accounting->{'starting_balance'} = ($accounting->{'starting_balance'} || 0) + 0;
		$accounting->{'delta'} = $accounting->{'balance'} - $accounting->{'starting_balance'};
	}
	my $transactions = [ @window_transactions ];
	unless (grep { $_ eq 'all' } @{$movement}) {
		my %wanted = map { $_ => 1 } @{$movement};
		$transactions = [ grep { $wanted{$_->{'movement'} || ''} } @{$transactions} ];
	}
	unless ( grep { $_ eq 'all' } @{$project} ) {
		my %wanted = map { $_ => 1 } @{$project};
		$transactions = [ grep { $wanted{$_->{'project'} || ''} } @{$transactions} ];
	}
	my $ledger_count = scalar @{$transactions};

	foreach my $t ( @{$transactions} ) {
		next if ($t->{'movement'} || '') eq 'inventory';
		$tally->{$t->{'app'}} = {
			income => [],
			expense => [],
			transfer => [],
			refund => [],
			payment => [],
			advance => [],
			payable => [],
			totals => {},
			settings => &subs::settings_grabber({ app => $t->{'app' } })
		} unless $tally->{$t->{'app'}};


		my $pushable = $display_categorization;

		if ($display_categorization eq 'category') {
			$pushable = $tally->{$t->{'app'}}->{'settings'}->{'category'};
			if ($pushable eq '') {
				$pushable = 'unknown';
			}
		}
		elsif ($display_categorization eq undef || $display_categorization eq '') {
			$pushable = $t->{'app'};
		}
		else {
			$pushable = $t->{$display_categorization};
		}

		$tally->{$pushable} = {
			income => [],
			expense => [],
			transfer => [],
			refund => [],
			payment => [],
			advance => [],
			payable => [],
			totals => { },
			settings => &subs::settings_grabber({ app => $pushable })
		} unless $tally->{$pushable};

		{
			foreach my $dolla (@dollas) {
				for (my $ca = 0; $ca <= scalar @categories; $ca++) {
					my $cat = $categories[$ca];
					my $cath = $cat;
					if ($tally->{$t->{'app'}}->{'settings'}->{$cat}) {
						my $distinct = $tally->{$t->{'app'}}->{'settings'}->{$cat};
						if (0 == 0) {
							$cath = $distinct;
						}
						unless ($categories->{$cath}->{'info'}->{$distinct}) {
							$categories->{$cath}->{'info'}->{$distinct} = &subs::settings_grabber({ app => $tally->{$t->{'app'}}->{'settings'}->{$cat} });
						}
						if ($ca > 1) {
							$cath = $categories->{$cath}->{'info'}->{'subcategory' . ($ca - 1)};
						}
						elsif ($ca > 0) {
							$cath = $categories->{$cath}->{'info'}->{'category'};
						}
						$categories->{$cath}->{$tally->{$t->{'app'}}->{'settings'}->{$cat}}->{'ca'} = $ca;
						if ($dolla eq 'amount') {
							push @{$categories->{$cath}->{$tally->{$t->{'app'}}->{'settings'}->{$cat}}->{'list'}}, $t;
						}
						$categories->{$cath}->{$tally->{$t->{'app'}}->{'settings'}->{$cat}}->{$dolla} += $t->{$dolla} if $t->{$dolla} =~ /[0-9]/;
					}
				}
			}
			if ($t->{'movement'} eq 'income') {
				$t->{'t'} = 'income';
				$t->{'occurences'} = 1;
				$t->{'duration'} = abs $t->{'duration'};
				foreach my $dolla ( @dollas ) {
					$t->{$dolla} = abs $t->{$dolla} if $t->{$dolla} =~ /[0-9]/;
				}
				foreach my $col ( @columns ) {
					$totals->{'income'}->{$col} += $t->{$col} unless $t->{$col} =~ /[a-zA-Z]/ || $t->{$col} !~ /[0-9]/;
				}
			}
			elsif ($t->{'movement'} eq 'transfer') {
				$t->{'t'} = 'transfer';
				$t->{'occurences'} = 1;
				$t->{'duration'} = abs $t->{'duration'};
				#unless (grep { $_->{'uuid'} eq $t->{'uuid'} } @{$tally->{$t->{'app'}}->{$t->{'movement'}}}) {
					foreach my $col ( @columns ) {
						$totals->{'transfer'}->{$col} += $t->{$col} unless $t->{$col} =~ /[a-zA-Z]/ || $t->{$col} !~ /[0-9]/;
					}
				#}
			}
			elsif ($t->{'movement'} eq 'expense') {
				$t->{'t'} = 'expense';
				$t->{'movement'} = 'expense';
				$t->{'occurences'} = 1;
				$t->{'duration'} = (abs $t->{'duration'}) * -1;
				foreach my $dolla ( @dollas ) {
					$t->{$dolla} = ($t->{$dolla});# * -1;
				}
				foreach my $col ( @columns ) {
					$totals->{'expense'}->{$col} += $t->{$col} unless $t->{$col} =~ /[a-zA-Z]/ || $t->{$col} !~ /[0-9]/;
				}
			}
			elsif ($t->{'movement'} eq 'refund') {
				$t->{'t'} = 'refund';
				$t->{'occurences'} = 1;
				$t->{'duration'} = abs $t->{'duration'};
				# refunds keep their ledger sign: direction 'in' is money back, 'out'
				# is money out, and they are their own line, not folded into income
				foreach my $col ( @columns ) {
					$totals->{'refund'}->{$col} += $t->{$col} unless $t->{$col} =~ /[a-zA-Z]/ || $t->{$col} !~ /[0-9]/;
				}
			}
			elsif ($t->{'movement'} eq 'payment') {
				$t->{'t'} = 'payment';
				$t->{'occurences'} = 1;
				$t->{'duration'} = (abs $t->{'duration'}) * -1;
				# a bill payment is money leaving the account; its expense was
				# already booked when the bill was entered
				foreach my $col ( @columns ) {
					$totals->{'payment'}->{$col} += $t->{$col} unless $t->{$col} =~ /[a-zA-Z]/ || $t->{$col} !~ /[0-9]/;
				}
			}
			elsif ($t->{'movement'} eq 'advance' || $t->{'movement'} eq 'payable') {
				my $mv = $t->{'movement'};
				$t->{'t'} = $mv;
				$t->{'occurences'} = 1;
				$t->{'duration'} = abs $t->{'duration'};
				foreach my $col ( @columns ) {
					$totals->{$mv}->{$col} += $t->{$col} unless $t->{$col} =~ /[a-zA-Z]/ || $t->{$col} !~ /[0-9]/;
				}
			}
			foreach my $col ( @columns ) {
				unless ($t->{$col} =~ /[a-zA-Z]/ || $t->{$col} !~ /[0-9]/) {
					$totals->{'total'}->{$col} += $t->{$col};
					$tally->{$pushable}->{'totals'}->{$t->{'movement'}}->{$col} += $t->{$col};
				}
			}
			push @{$tally->{$pushable}->{$t->{'movement'}}}, $t;
			@{$tally->{$pushable}->{$t->{'movement'}}} = sort { $b->{'timestamp'} <=> $a->{'timestamp'} } @{$tally->{$pushable}->{$t->{'movement'}}};
		}
	}
	my @duration_movements = keys %{$gb::transaction_types};
	foreach my $extra ( @ledger_movements ) {
		push @duration_movements, $extra unless grep { $_ eq $extra } @duration_movements;
	}
	foreach my $d ( @duration_movements ) {
		$totals->{$d} ||= {};
		my $duration = $totals->{$d}->{'duration'} || 0;
		$totals->{$d}->{'duration_percent'} = $total_duration > 0 ? &subs::percent_formatter(abs($duration) / $total_duration) : '0.000%';
		$totals->{$d}->{'duration'} = &subs::duration_sayer(abs($duration) / 1000);
	}
	foreach my $app ( keys %{$tally} ) {
		foreach my $dr ( keys %{$gb::budget_modes} ) {
			my $budget = &budget_calculator({
				app => $app,
				budget => $tally->{$app}->{'settings'}->{'budget'},
				circumstance => $dr,
				scope => $scope,
				value => $tally->{$app}->{'totals'}->{$dr},
				settings => $tally->{$app}->{'settings'}
			});
			$tally->{$app}->{'budget'}->{$dr} = $budget if $budget->{'eval'};
		}
	}
	if ($display eq 'budgets') {
		$settings->{'budget_displays'} = eval { return decode_json $settings->{'budget_displays'} } || {};
	}
	elsif ($display eq 'statement') {
		$settings->{'statement_displays'} = eval { return decode_json $settings->{'statement_displays'} } || {};
	}
	elsif ($display eq 'daily_sheet') {
		$settings->{'daily_sheet_displays'} = eval { return decode_json $settings->{'daily_sheet_displays'} } || {};
	}
	my @display_options = (
		[ 'income_statement', &subs::ui('Income Statement') ],
		[ 'balance_sheet', &subs::ui('Balance Sheet') ],
		[ 'cash_flow', &subs::ui('Cash Flow') ],
		[ 'runway', &subs::ui('Runway') ],
		[ 'account_activity', &subs::ui('Account Activity') ],
		[ 'trial_balance', &subs::ui('Trial Balance') ],
		[ 'statement', &subs::ui('Ledger') ],
		[ 'receivables', &subs::ui('Receivables') ],
		[ 'payables', &subs::ui('Payables') ],
		[ 'invoices', &subs::ui('Invoices') ],
		[ 'daily_sheet', &subs::ui('Day Book') ],
		[ 'reconcile', &subs::ui('Reconcile') ]
	);
	my %known_display = map { $_->[0] => 1 } @display_options;
	$display = 'income_statement' unless $known_display{$display};
	my $reports = {};
	my $trial = {};
	my $payables = {};
	my $schedules = [];
	my $notification_booked = [];
	my $runway = {};
	my $watch_folders = [];
	my @payable_apps;
	if ($display eq 'trial_balance') {
		# the journal is derived; bring it up to date before reading it so the
		# screen never shows the picture from before the last transaction
		&subs::accounting_journal_maybe_rebuild();
		$trial = &subs::accounting_trial_balance($t2);
	}
	if ($display eq 'payables') {
		$payables = &accounting_payables($t2);
		$schedules = &payable_schedules();
		$notification_booked = &notification_booked_bills(10);
		@payable_apps = map { $_->{'app'} } @{ &subs::db_query("select distinct(app) as app from warehouse where kind='money' and app is not null and app != '' order by app")->hashes || [] };
	}
	if ($display eq 'income_statement' || $display eq 'balance_sheet' || $display eq 'cash_flow' || $display eq 'account_activity' || $display eq 'receivables') {
		my @report_accounts = map { $_->{'app'} } grep { $_->{'app'} ne 'all' && $_->{'app'} ne 'gallery' } @{$accounts};
		$reports = &accounting_reports({ accounts => \@report_accounts, from => $bt, to => $t2 });
	}
	if ($display eq 'runway') {
		# the runway reads the cash itself, not the statement window: its periods
		# are its own, and the scope along the top only narrows the accounts
		my @runway_accounts = map { $_->{'app'} } grep { $_->{'app'} ne 'all' && $_->{'app'} ne 'gallery' } @{$accounts};
		$runway = &accounting_runway({
			accounts => \@runway_accounts,
			now => &subs::rightNow(),
			unit => $settings->{'runway_unit'} || 'month',
			lookback => $settings->{'runway_lookback'} || 'month'
		});
	}
	if ($display eq 'reconcile') {
		$watch_folders = &budget_watch_folders();
	}
	my $period_span = $t2 - $bt;
	my $period_start_label = POSIX::strftime('%b %e, %Y', localtime($bt / 1000));
	my $period_end_label = POSIX::strftime('%b %e, %Y', localtime($t2 / 1000));
	my $prior_start_label = POSIX::strftime('%b %e, %Y', localtime(($bt - $period_span) / 1000));
	my $prior_end_label = $period_start_label;
	my $data = {
		timestamp => $timestamp,
		accounts => $acc,
		categories => $categories,
		all_accounts => $all_accounts,
		account => $account,
		tally => $tally,
		transactions => [ @window_transactions ],
		ledger_count => $ledger_count,
		movements => \@ledger_movements,
		documents => $documents,
		budgets => $budgets,
		all_projects => $all_projects,
		projects => $projects,
		project => $project,
		totals => $totals,
		template => 'budget',
		time_machine => $time_machine,
		scope => $scope,
		movement => $movement,
		timeshift => $timeshift,
		display => $display,
		start => $bt,
		end => $t2,
		total_duration => $total_duration,
		settings => $settings,
		all_columns => $all_columns,
		columns => $columns,
		dollas => \@dollas,
		time_scopes => \@time_scopes,
		time_lengths => \@time_lengths,
		displays => \@display_options,
		reports => $reports,
		trial => $trial,
		runway => $runway,
		payables => $payables,
		payable_apps => \@payable_apps,
		schedules => $schedules,
		notification_booked => $notification_booked,
		watch_folders => $watch_folders,
		period_start => $period_start_label,
		period_end => $period_end_label,
		prior_start => $prior_start_label,
		prior_end => $prior_end_label
	};


	my $content = $c->render_to_string(%{$data});
	my $contents = &window_maker({ user_agent => $c->param('user_agent'), app => 'budget', title => &subs::lang('accounting'), window_name => &subs::lang('accounting'), contents => $content },$timestamp);
	$data->{'html'} = $contents;
	$c->render(json => $data);
}

# POST /manager/budget/edit
sub action_21971 {
	my $c = shift;
	my $app = $c->param('app');
	my $timestamp = $c->param('timestamp');
	my $circumstance = $c->param('circumstance');
	my $value = $c->param('value');
	my $previous = $c->param('previous');
	my $existing_budgets;
	&subs::cache_delete({ app => $app, context => 'autocalc' });
	if (defined $previous && length $previous) {
		# The entry this edit replaces is named exactly, so the app's other entries
		# are left alone and a recommendation keeps its own scope and measure. An
		# empty value removes it.
		my @entries = grep { length } split ',', (&subs::setting_grabber({ app => $app, setting => 'budget' }) || '');
		@entries = grep { $_ ne $previous } @entries;
		push @entries, $value if defined $value && length $value;
		$existing_budgets = join ',', @entries;
	}
	else {
		$existing_budgets = $value;
		foreach my $br ( keys %{$gb::budget_modes} ) {
			my $budget = &budget_calculator({
				app => $app,
				circumstance => $br,
				value => 1,
				scope => 'hour',
				budget => &subs::setting_grabber({ app => $app, setting => 'budget' })
			});

			if ($budget->{'circumstance'} && $budget->{'circumstance'} ne $circumstance) {
				if ($existing_budgets) {
					$existing_budgets = $existing_budgets . ',' . $budget->{'budget'};
				}
				else {
					$existing_budgets = $budget->{'budget'};
				}
			}

		}
	}
	# A letter-bearing budget (a measure like "8681.139steps/d", or a quantity like
	# "3.4quantity/week") is claimed by more than one mode as they are all re-read -
	# the duration pass takes any letters - so the same string can be appended twice;
	# keep it once.
	my %seen_budget;
	$existing_budgets = join ',', grep { !$seen_budget{$_}++ } split ',', ($existing_budgets // '');
	&subs::setting_setter({ app => $app, setting => 'budget', value => $existing_budgets });
	&subs::budget_live_push($app);
	$c->render(json => { existing_budgets => $existing_budgets, new_budget => $value });
}

# POST /manager/budget/display/save
sub action_22020 {
	my $c = shift;
	my $name = &subs::unformat_name($c->param('name'));
	my $timestamp = $c->param('timestamp');
	my $data = eval { return decode_json $c->param('data') } || [];
	my $type = $c->param('type') || 'statement';

	if (scalar @{$data} == 0) {
		$c->render(json => {});
	}
	my $settings = &subs::settings_grabber({ app => 'budget' });

	my $display_settings = { start_time => $settings->{'start_time'}, end_time => $settings->{'end_time'} };
	foreach my $s ( keys %{$settings} ) {
		if (my @ds = grep { $_ eq $s } @{$data}) {
			$display_settings->{$s} = $settings->{$s};
		}
	}
	my $returner = { data => $data, config => $display_settings };

	my $cd = eval { return decode_json $settings->{$type . '_displays'} } || {};
	$cd->{$name} = $display_settings;
	my $jcd = encode_json $cd;
	&subs::setting_setter({ app => 'budget', setting => $type . '_displays', value => $jcd });
	&subs::budget_live_push('budget');


	$c->render(json => $returner);
}

# POST /manager/budget/display/delete
sub action_22048 {
	my $c = shift;
	my $name = &subs::unformat_name($c->param('name'));
	my $display = $c->param('display');
	my $sd = eval { return decode_json &subs::setting_grabber({ app => 'budget', setting => $display . '_displays' }) } || {};
	if ($sd->{$name}) {
		$sd->{$name} = undef;
	}
	my $jsd = encode_json $sd;
	&subs::setting_setter({ app => 'budget', setting => $display . '_displays', value => $jsd });
	&subs::budget_live_push('budget');
	$c->render(json => $sd);
}

# The review screen both an uploaded recording and a watch-folder recording
# land on. A file that yielded no lines says why; nothing is written here.
sub _budget_reconcile_render {
	my ($c,$account,$filename,$read,$seen_key,$share_id) = @_;
	if (ref $read eq 'HASH' && defined $read->{'error'} && length $read->{'error'}) {
		$c->render(json => { error => $read->{'error'} });
		return 0;
	}
	my $lines = (ref $read eq 'HASH' && ref $read->{'lines'} eq 'ARRAY') ? $read->{'lines'} : [];
	unless (scalar @{$lines}) {
		my $error = (ref $read eq 'HASH' && $read->{'parse_error'})
			|| &subs::ui('No dated lines with an amount were found in this recording.');
		$c->render(json => { error => $error });
		return 0;
	}
	my $result = &bank_reconcile_result($account, $lines, $filename, $read->{'file_balance'}, $read->{'parse_error'}, $read->{'statement_end'});
	$result->{'watch_key'} = $seen_key if defined $seen_key && length $seen_key;
	$result->{'share_id'} = $share_id if defined $share_id && length $share_id;
	my $html = $c->render_to_string(template => 'budget_reconcile', %{$result});
	my $json = {
		html => $html,
		account => $account,
		lines => scalar @{$lines},
		matched => $result->{'matched_count'},
		unmatched => $result->{'unmatched_count'},
		ledger_balance => $result->{'ledger_balance'},
		statement_balance => $result->{'statement_balance'},
		delta => $result->{'delta'},
		filename => $filename
	};
	$json->{'share_id'} = $share_id if defined $share_id && length $share_id;
	$c->render(json => $json);
	return 1;
}

# POST /manager/budget/import
# A statement file is parsed here; a screen recording is read by the Vision
# model. Both answer with the same review screen and the same JSON shape, so
# the browser does not need to know which kind of file it chose.
sub action_22060 {
	my $c = shift;
	my $account = &subs::unformat_name($c->param('account'));
	my $date_order = ($c->param('date_order') || '') eq 'dmy' ? 'dmy' : 'mdy';
	my $upload = $c->req->uploads->[0];
	unless ($account) { return $c->render(json => { error => &subs::ui('Choose an account first.') }); }
	unless ($upload) { return $c->render(json => { error => &subs::ui('Choose a file to import.') }); }
	my $filename = $upload->filename || 'statement';
	if (&bank_video_extension($filename) ne '') {
		my $bytes = $upload->slurp;
		unless (defined $bytes && length $bytes) {
			return $c->render(json => { error => &subs::ui('The recording could not be read.') });
		}
		# Reading frames and asking the vision model takes seconds to a minute;
		# the worker is free while the child does it, exactly as the receipt read
		# and the model test do.
		&subs::render_in_subprocess($c, sub {
			my ($lines,$file_balance,$parse_error,$statement_end) = &bank_video_read($bytes,$filename);
			return {
				lines => $lines, file_balance => $file_balance,
				parse_error => $parse_error, statement_end => $statement_end
			};
		}, sub {
			my ($c,$read) = @_;
			&_budget_reconcile_render($c,$account,$filename,$read);
		});
		return;
	}
	my $text = $upload->slurp;
	utf8::decode($text);
	my ($lines,$file_balance,$parse_error,$statement_end) = &bank_statement_parse($filename, $text, $date_order);
	unless (scalar @{$lines}) {
		return $c->render(json => { error => $parse_error || &subs::ui('No dated lines with an amount were found in this file.') });
	}
	my $result = &bank_reconcile_result($account, $lines, $filename, $file_balance, $parse_error, $statement_end);
	my $html = $c->render_to_string(template => 'budget_reconcile', %{$result});
	$c->render(json => {
		html => $html,
		account => $account,
		lines => scalar @{$lines},
		matched => $result->{'matched_count'},
		unmatched => $result->{'unmatched_count'},
		ledger_balance => $result->{'ledger_balance'},
		statement_balance => $result->{'statement_balance'},
		delta => $result->{'delta'},
		filename => $filename
	});
}

# GET /manager/budget/share_pending
# The files Android's share target staged in ~/.jawn/share_inbox. The list is
# bounded and only carries basenames; the import resolves one safely.
sub action_40002 {
	my $c = shift;
	my $files = &budget_share_files(50);
	$c->render(json => { ok => 1, files => $files });
}

# POST /manager/budget/share_import
# Import one staged file from the share inbox through the same parser and
# review screen a file picker uses, carrying the staged file's id so Reconcile
# or Mark reviewed removes it once the read is done.
sub action_40003 {
	my $c = shift;
	my $id = $c->param('id') || '';
	my $account = &subs::unformat_name($c->param('account'));
	my $date_order = ($c->param('date_order') || '') eq 'dmy' ? 'dmy' : 'mdy';
	unless ($account) { return $c->render(json => { error => &subs::ui('Choose an account first.') }); }
	my $path = &budget_share_path($id);
	unless ($path) { return $c->render(json => { error => &subs::ui('That shared file is no longer waiting.') }); }
	my $kind = &budget_share_kind($id);
	unless ($kind) { return $c->render(json => { error => &subs::ui('That shared file is not a statement or recording.') }); }
	my $filename = &budget_share_name($id);
	if (&bank_video_extension($filename) ne '') {
		my $bytes = read_file($path);
		unless (defined $bytes && length $bytes) {
			return $c->render(json => { error => &subs::ui('The recording could not be read.') });
		}
		&subs::render_in_subprocess($c, sub {
			my ($lines,$file_balance,$parse_error,$statement_end) = &bank_video_read($bytes,$filename);
			return {
				lines => $lines, file_balance => $file_balance,
				parse_error => $parse_error, statement_end => $statement_end
			};
		}, sub {
			my ($c,$read) = @_;
			&_budget_reconcile_render($c,$account,$filename,$read,undef,$id);
		});
		return;
	}
	my $text = read_file($path);
	$text = '' unless defined $text;
	utf8::decode($text);
	my ($lines,$file_balance,$parse_error,$statement_end) = &bank_statement_parse($filename, $text, $date_order);
	&_budget_reconcile_render($c,$account,$filename,{
		lines => $lines, file_balance => $file_balance,
		parse_error => $parse_error, statement_end => $statement_end
	},undef,$id);
}

# POST /manager/budget/reconcile
sub action_22088 {
	my $c = shift;
	my $account = &subs::unformat_name($c->param('account'));
	my $statement_end = $c->param('statement_end');
	my $ending = $c->param('ending_balance');
	my $watch_key = $c->param('watch_key') || '';
	my $share_id = $c->param('share_id') || '';
	my $lines = eval { decode_json $c->param('lines') } || [];
	my $result = &budget_reconcile_apply($account, $statement_end, $ending, $lines);
	&budget_watch_seen_add($watch_key) if length $watch_key;
	&budget_share_delete($share_id) if length $share_id && ref $result eq 'HASH' && !$result->{'error'};
	$c->render(json => $result);
}

# The journal is derived from the ledger and the documents; a rebuild is safe and
# deterministic, so the trial balance screen can ask for a fresh one.
# POST /manager/budget/journal/rebuild
sub action_22099 {
	my $c = shift;
	my $result = &subs::accounting_journal_rebuild();
	&subs::budget_live_push('budget');
	$c->render(json => $result);
}

# POST /manager/budget/watch/mark
# A clean review with nothing to write still needs a way to say it was read.
sub action_22125 {
	my $c = shift;
	my $watch_key = $c->param('watch_key') || '';
	my $share_id = $c->param('share_id') || '';
	unless (length $watch_key || length $share_id) { return $c->render(json => { error => &subs::ui('That recording is not known.') }); }
	&budget_watch_seen_add($watch_key) if length $watch_key;
	&budget_share_delete($share_id) if length $share_id;
	$c->render(json => { ok => 1 });
}

# POST /manager/budget/watch/scan
# The page's press scans this machine and every active peer. A peer answers
# only for itself (`remoted`), so the fan-out happens once, here; a peer that
# does not answer is named on the results rather than left out silently.
sub action_22120 {
	my $c = shift;
	if ($c->param('remote_uuid') && $c->param('remoted') ne 'yes') {
		my $result = &Manager::remote_relay_request($c);
		if (length $result) {
			$c->res->headers->content_type('application/json');
			$c->render(text => $result);
			return;
		}
	}
	if (($c->param('remoted') || '') eq 'yes') {
		my @kinds = grep { $_ eq 'downloads' || $_ eq 'screen_recordings' } split /,/, ($c->param('kinds') || '');
		my $folders = scalar @kinds ? [ map { { id => $_, kind => $_, enabled => 1 } } @kinds ] : undef;
		my $files = &budget_watch_scan_local(&subs::signatorial_designer(), undef, $folders);
		return $c->render(json => { ok => 1, files => $files });
	}
	my $kinds = &budget_watch_kinds();
	unless (scalar @{$kinds}) {
		my $html = $c->render_to_string(template => 'budget_watch', files => [], errors => []);
		return $c->render(json => { ok => 1, html => $html, count => 0 });
	}
	&subs::render_in_subprocess($c, sub {
		return &budget_watch_scan_house(&subs::signatorial_designer());
	}, sub {
		my ($c,$house) = @_;
		my $files = ($house && ref $house->{'files'} eq 'ARRAY') ? $house->{'files'} : [];
		my $errors = ($house && ref $house->{'errors'} eq 'ARRAY') ? $house->{'errors'} : [];
		my $html = $c->render_to_string(template => 'budget_watch', files => $files, errors => $errors);
		$c->render(json => { ok => 1, html => $html, count => scalar @{$files} });
	});
	return;
}

# POST /manager/budget/watch/import
# A found recording is read on the machine showing the page: a local file is
# read here, a peer's file is fetched through its watch read route. The model
# runs in a child, and the scan's key rides to the review and is remembered only
# when Reconcile writes the decisions.
sub action_22121 {
	my $c = shift;
	my $account = &subs::unformat_name($c->param('account'));
	my $machine = $c->param('machine') || 'self';
	my $machine_uuid = $c->param('machine_uuid') || '';
	my $root_id = $c->param('root_id') || '';
	my $file = $c->param('file') || '';
	my $size = $c->param('size') || 0;
	my $mtime = $c->param('mtime') || 0;
	unless ($account) { return $c->render(json => { error => &subs::ui('Choose an account first.') }); }
	unless ($file =~ /\.(?:mp4|m4v|mov|webm|mkv|avi|3gp|3g2|ts)$/i) {
		return $c->render(json => { error => &subs::ui('That file is not a recording.') });
	}
	# the scan's key uses seconds; the browser carries the display time in ms
	my $seen_key = join '|', $machine, $root_id, $file, ($size + 0), int($mtime / 1000);
	&subs::render_in_subprocess($c, sub {
		my $bytes;
		if (defined $machine_uuid && length $machine_uuid && $machine_uuid ne 'self') {
			$bytes = &subs::relay_headless({
				path => '/manager/budget/watch/read', method => 'post',
				params => { root_id => $root_id, file => $file },
				remote_uuid => $machine_uuid
			});
		}
		else {
			$bytes = &budget_watch_read($root_id,$file);
		}
		unless (defined $bytes && length $bytes) {
			return { error => &subs::ui('The recording could not be read from that machine.') };
		}
		# a refused peer read answers JSON, not a video
		if ($bytes =~ /^\s*\{\s*"/) {
			my $o = eval { decode_json $bytes } || {};
			return { error => ($o->{'error'} || &subs::ui('The recording could not be read from that machine.')) };
		}
		my ($lines,$file_balance,$parse_error,$statement_end) = &bank_video_read($bytes,$file);
		return {
			lines => $lines, file_balance => $file_balance,
			parse_error => $parse_error, statement_end => $statement_end
		};
	}, sub {
		my ($c,$read) = @_;
		&_budget_reconcile_render($c,$account,$file,$read,$seen_key);
	});
	return;
}

# POST /manager/budget/watch/read
# The machine that owns a watched folder hands one file to the importing
# machine. The root id and the name are resolved against this machine's own
# watch roots; a path from the caller is never opened.
sub action_22122 {
	my $c = shift;
	my $root_id = $c->param('root_id') || '';
	my $file = $c->param('file') || '';
	my $bytes = &budget_watch_read($root_id,$file);
	unless (defined $bytes && length $bytes) {
		return $c->render(json => { error => &subs::ui('That recording is not in a watched folder.') });
	}
	$c->res->headers->content_type('application/octet-stream');
	$c->res->headers->cache_control('no-store');
	$c->render(data => $bytes);
}

# POST /manager/budget/watch/toggle
sub action_22123 {
	my $c = shift;
	my $id = $c->param('id') || '';
	my $enabled = $c->param('enabled') ? 1 : 0;
	my $folders = &budget_watch_folders();
	my $found = 0;
	foreach my $f ( @{$folders} ) {
		next unless ($f->{'id'} || '') eq $id;
		$f->{'enabled'} = $enabled;
		$found = 1;
	}
	unless ($found) { return $c->render(json => { error => &subs::ui('That watch folder was not found.') }); }
	&budget_watch_save($folders);
	$c->render(json => { ok => 1, folders => $folders });
}


# POST /manager/budget/watch/forget
# Let a person see an already imported recording again. The seen list is only
# the filter that keeps finished files out of a scan, not a history.
sub action_22124 {
	my $c = shift;
	&subs::setting_setter({ app => 'budget', setting => 'reconcile_watch_seen', device => 'all', value => '[]' });
	$c->render(json => { ok => 1 });
}

1;
