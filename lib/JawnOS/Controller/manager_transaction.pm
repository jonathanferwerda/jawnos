package Manager;

# manager_transaction: route actions moved out of Manager.pl, one sub per route so a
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

# GET /manager/transaction/autocomplete
sub action_16801 {
	my $c = shift;
	my $attribute = $c->param('attribute');
	my $value = $c->param('value');
	my $app = $c->param('app');
	my @list;
	if ($attribute) {
		# Only a real column can offer suggestions. The transaction form also
		# carries fields that are not columns (transfer_amount, transfer_aux);
		# an unknown name used to reach the query and fail it with a 500.
		my $is_column = &subs::db_query('select 1 from pragma_table_info(?) where name=?', 'appointments', $attribute)->hashes->[0];
		unless ($is_column) {
			$c->render(json => []);
			return;
		}
		# Typed names are read as formatted words while the column keeps the
		# unformatted key, so both sides are matched with underscores as spaces.
		my $match_col = 'lower(replace(' . $attribute . ',\'_\',\' \'))';
		my $term = &subs::unformat_name($value);
		$term =~ s/_/ /g;
		$term =~ s/\s+/ /g;
		$term =~ s/^\s+|\s+$//g;
		my $like = '%' . $term . '%';
		# The names this app already used come first, newest first. A private
		# app may read its own history once it is unlocked and reachable; a
		# private record filed on a public app stays hidden.
		my $app_private = &subs::app_private_now($app);
		my $history = &subs::app_hidden_now($app) ? [] : &subs::db_query(
			'select * from appointments where app=? and (type=? or type=?) and ' . $match_col . ' like ? and ' . $attribute . ' != \'\' order by server_time desc limit 1000',
			$app, 'purchase','transaction', $like
		)->hashes;
		my %seen;
		foreach my $row ( @{$history} ) {
			my $raw = $row->{$attribute};
			next unless defined $raw && length $raw;
			next if !$app_private && &subs::appointment_private_now($row);
			my $key = &subs::unformat_name($raw);
			next if $seen{$key}++;
			push @list, { 'app' => $row->{'app'}, $attribute => $raw };
			last if scalar @list >= 10;
		}
		# Once a name is being typed the whole house is searched, not just this
		# app's history. A private appointment is left out so a suggestion cannot
		# reveal a locked record, and the list never grows past ten entries.
		if (length $term && scalar @list < 10) {
			my $rows = &subs::db_query(
				'select * from appointments where ' . $match_col . ' like ? and ' . $attribute . ' != \'\' order by server_time desc limit 1000',
				$like
			)->hashes;
			foreach my $row ( @{$rows} ) {
				my $raw = $row->{$attribute};
				next unless defined $raw && length $raw;
				next if &subs::appointment_private_now($row);
				next if &subs::app_hidden_now($row->{'app'});
				my $key = &subs::unformat_name($raw);
				next if $seen{$key}++;
				push @list, { 'app' => $row->{'app'}, $attribute => $raw };
				last if scalar @list >= 10;
			}
		}
	}
	else {
		my $query = 'select distinct(app) from appointments where app like ? order by server_time desc limit 1000';
		my $rows = &subs::db_query($query, '%' . $value . '%')->hashes;
		foreach my $row ( @{$rows} ) {
			my $name = $row->{'app'};
			next unless defined $name && length $name;
			next if &subs::app_private_now($name);
			next if &subs::app_hidden_now($name);
			push @list, $row;
			last if scalar @list >= 10;
		}
	}
	if (length $attribute) {
		foreach my $l ( @list ) {
			$l->{'formatted'} = &subs::format_name($l->{$attribute});
			$l->{'unformatted'} = &subs::unformat_name($l->{$attribute});
		}
	}


	$c->render('json' => \@list);

}

# GET /manager/transaction/autofill
sub action_16824 {
	my $c = shift;
	my $name = &subs::unformat_name($c->param('name'));
	# The name is a column in the query below, not a value: only a real
	# appointments column may name it, so no request text reaches the SQL.
	my $is_column = $name && &subs::db_query('select 1 from pragma_table_info(?) where name=?', 'appointments', $name)->hashes->[0];
	unless ($is_column) {
		$c->render(json => {});
		return;
	}
	my $app = &subs::unformat_name($c->param('app'));
	my $movement = $c->param('movement');
	my $raw_value = $c->param('value');
	my $value = &subs::unformat_name($c->param('value'));


	my $query = 'select ' . $name . ' from appointments where ' . $name . '=? and app=? and type=? and movement = ? order by timestamp DESC LIMIT 40';
	my $probs = &subs::db_query($query,$value, $app,'transaction',$movement)->hashes;



	my $returner = {};
	foreach my $prob ( @{$probs} ) {
		my $occurrences = 1;
		if ($returner->{$prob->{$name}}) {
			$occurrences = $returner->{$prob->{$name}}->{'occurrences'} + 1;
		}
		$returner->{$prob->{$name}} = {
			unformatted => $prob->{$name},
			formatted => &subs::format_name($prob->{$name}),
			occurrences => $occurrences
		};
	}
	my $probable = {};
	if ($name eq 'quantity') {
		if ($raw_value =~ /[a-zA-Z]/) {
			my $gunit = $raw_value;
			$gunit =~ s/[^a-zA-Z]//gi;
			$probable->{'unit'} = $gunit if grep { $_ eq $gunit } keys %{$gb::measures};

		}
	}

	foreach my $ret ( keys %{$returner} ) {
		if ( $returner->{$ret}->{'occurrences'} > $probable->{'occurrences'} ) {
			$probable = $returner->{$ret};
		}
	}

	if (!$probable->{'unformatted'}) {
		$probable->{'unformatted'} = &subs::unformat_name($raw_value);
	}

	if ($name eq 'item' || $name eq 'vendor' || $name eq 'manufacturer') {
		my $a = $probable->{'unformatted'};
		$a = $app unless $raw_value =~ /[a-zA-Z.,]/gi;
		my $appts = &log_reader({ app => $a, view => 'centre_view' });
		if ($appts->{$a}) {
			foreach my $convert ( qw/app_measures packaging/ ) {
				if (eval { $appts->{$a}->{'setting'}->{$convert} }) {
					$appts->{$a}->{'setting'}->{$convert} = eval { return decode_json $appts->{$a}->{'setting'}->{$convert} } || [];
				}
			}
			$appts->{$a}->{'setting'}->{'source_app'} = $app;
			$probable->{'settings'} = $appts->{$a}->{'setting'};

			foreach my $mo ( @{$appts->{$a}->{'model'}}, @{$appts->{$a}->{'option'}} ) {
				$mo->{'characteristics'} = eval { return decode_json $mo->{'characteristics'} } || [];
				if (my @oc = grep { $_->{'name'} eq 'option_category' } @{$mo->{'characteristics'}}) {
					$mo->{'option_category'} = $oc[0]->{'value'};
				}
				else {
					$mo->{'option_category'} = 'uncategorized';
				}
			}
			# The model/option partials key their rows with row_key, a lexical
			# the renderer only declares when the stash carries it. Pass the
			# same identity the form and detail rows use, or render dies.
			my $l = $appts->{$a}->{'list'}->[0];
			my $row_key = ($l->{'timestamp'} || $l->{'uuid'} || 'main');
			if (scalar @{$appts->{$a}->{'model'}} > 0) {
				$probable->{'models'} = $c->render_to_string(
					template => 'apps/transaction/models',
					settings => $appts->{$a}->{'setting'},
					models => $appts->{$a}->{'model'},
					l => $l,
					row_key => $row_key,
					source => 'transaction',
				);
			}
			if (scalar @{$appts->{$a}->{'option'}} > 0) {
				$probable->{'options'} = $c->render_to_string(
					template => 'apps/transaction/options',
					settings => $appts->{$a}->{'setting'},
					options => $appts->{$a}->{'option'},
					option_categories => $appts->{$a}->{'option_category'},
					l => $l,
					row_key => $row_key,
					source => 'transaction',
				);
			}
		}
		else {
			$probable = {};
		}
	}
	if ($probable->{'unformatted'}) {
		$probable->{'informations'} = [];
		if ($movement eq 'income') {
			my $invoices = &subs::db_query('select * from appointments where type=? and app = ? order by timestamp', 'invoice', $probable->{'unformatted'})->hashes;
			@{$invoices} = grep { $_->{'status'} ne 'completed' } @{$invoices};
			$probable->{'informations'} = $invoices;
		}
		elsif ($movement eq 'expense') {
			my $purchases = &subs::db_query('select * from appointments where type=? and app = ? order by timestamp', 'purchase', $probable->{'unformatted'})->hashes;
			@{$purchases} = grep { $_->{'status'} eq 'delivered' } @{$purchases};
			$probable->{'informations'} = $purchases;
		}
		if (grep { $name eq $_ } qw/amount tax aux total/ ) {
			if (&subs::price_formatter($value) ne &subs::price_formatter($probable->{'unformatted'})) {
				$probable = {};
			}
		}
	}



	$c->render(json => $probable);
}

# GET /manager/transaction/information
sub action_16939 {
	my $c = shift;
	my $app = $c->param('app');
	my $timestamp = $c->param('timestamp');
	my $uuid = $c->param('uuid');
	my $returner = { autofillers => ['vendor','item', 'manufacturer'] };
	my $transaction = &subs::db_query('select * from appointments where uuid=?', $uuid)->hashes->[0];
	if (!$transaction && defined $uuid && length $uuid) {
		my $money = &subs::db_query("select * from warehouse where kind='money' and uuid=? limit 1", $uuid)->hashes->[0];
		if ($money) {
			$transaction = {
				uuid => $money->{'uuid'},
				app => $money->{'app'},
				account => $money->{'account'},
				vendor => $money->{'vendor'},
				item => $money->{'item'},
				movement => $money->{'movement'},
				amount => $money->{'amount'},
				total => $money->{'total'},
				currency => $money->{'currency'},
				source_uuid => $money->{'source_uuid'},
				timestamp => $money->{'timestamp'},
			};
		}
	}
	if ($transaction) {
		my $raw_data = $transaction->{'data'};
		my $decoded = (defined $raw_data && !ref $raw_data)
			? eval { decode_json $raw_data }
			: (ref $raw_data eq 'HASH' ? $raw_data : undef);
		if (ref $decoded eq 'HASH') {
			$transaction->{'data'} = $decoded;
			$transaction->{'data'}->{'vendor'} = $transaction->{'app'} || &subs::setting_grabber({ app => 'me', setting => 'store_name' }) unless $transaction->{'data'}->{'vendor'};

			foreach my $af ( @{$returner->{'autofillers'}} ) {
				$transaction->{'data'}->{'formatted_' . $af } = &subs::format_name($transaction->{'data'}->{$af});
			}
		}
	}
	$returner->{'html'} = $c->render_to_string(
		template => 'apps/information',
		app => $transaction
	);
	$returner->{'transaction'} = $transaction;
	$c->render(json => $returner);
}

# GET /manager/transaction/history_retriever
sub action_16961 {
	my $c = shift;
	my $app = $c->param('app');
	my $timestamp = $c->param('timestamp');

	my $query = 'select * from appointments where data is not null and type=? and app=? and timestamp < ? order by timestamp desc limit 1';
	my $transactions = &subs::db_query($query, 'transaction', $app, $timestamp)->hashes->[0];
	unless ($transactions->{'app'}) {
		my $query = 'select * from appointments where data is not null and type=? and app=? and timestamp < ? order by timestamp desc limit 1';
		$transactions = &subs::db_query($query, 'transaction', $app, &subs::rightNow())->hashes->[0];
	}
	$c->render(json => $transactions);
}

# POST /manager/transaction/status
sub action_16974 {
	my $c = shift;
	my $timestamp = $c->param('timestamp');
	my $appt_uuid = $c->param('appt_uuid');
	my $status = $c->param('status');
	my $app = $c->param('app');
	&subs::db_update('appointments', { status => $status }, { app => $app, uuid => $appt_uuid });
	&subs::budget_live_push($app);

	$c->render('text' => 'ok');


}

# GET /manager/transaction/refund_find
# The refund form searches the whole house for the transaction being refunded,
# not just the app it is entered in: the original may be an expense or an
# income, and it may belong to another app. Read-only.
sub action_16975 {
	my $c = shift;
	my $term = $c->param('term') // '';
	my $limit = $c->param('limit');
	$limit = 50 unless defined $limit && $limit =~ /^\d+$/ && $limit > 0;
	$limit = 200 if $limit > 200;

	my $where = "type='transaction' and movement in ('expense','income')";
	my @bind;
	if (length $term) {
		$where .= ' and (vendor like ? or item like ? or app like ? or uuid like ? or cast(total as text) like ?)';
		@bind = (('%' . $term . '%') x 5);
	}
	my $rows = &subs::db_query('select * from appointments where ' . $where . ' order by cast(timestamp as integer) desc limit ?', @bind, $limit)->hashes;

	my @refunds;
	foreach my $row ( @{$rows} ) {
		my $timestamp = $row->{'timestamp'};
		my $when = '';
		if (defined $timestamp && $timestamp =~ /^\d+$/) {
			$when = POSIX::strftime('%b %e, %Y %I:%M %p', localtime(int($timestamp / 1000)));
		}
		my $tax_codes = [];
		if (defined $row->{'taxes'} && length $row->{'taxes'}) {
			my $decoded = eval { return decode_json($row->{'taxes'}) };
			if (ref $decoded eq 'ARRAY') {
				$tax_codes = [ grep { length } map { ref $_ eq 'HASH' ? ($_->{'code'} // '') : $_ } @{$decoded} ];
			}
		}
		push @refunds, {
			uuid => $row->{'uuid'},
			timestamp => $timestamp,
			when => $when,
			app => $row->{'app'},
			app_name => &subs::format_name($row->{'app'}),
			vendor => $row->{'vendor'},
			item => $row->{'item'},
			amount => $row->{'amount'},
			tax => $row->{'tax'},
			total => $row->{'total'},
			account => $row->{'account'},
			movement => $row->{'movement'},
			has_tax => $row->{'has_tax'},
			has_totes => $row->{'has_totes'},
			direction => ($row->{'movement'} eq 'expense' ? 'in' : 'out'),
			tax_codes => $tax_codes,
		};
	}
	$c->render(json => { ok => 1, rows => \@refunds });
}

1;
