package subs;

# Ai3: extracted from subroutines.pl (package subs). Loaded on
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
use File::Basename qw(dirname);
use File::Find;
use File::Path;
use File::Slurp;
use File::Spec;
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

our %M;
our $database;
# The line windows the balance chart offers, the span each covers, the size of
# one bar and the ledger granularity that fills it. One table, read by the
# chart, the template and the picker, so a window cannot be offered without an
# arithmetic that knows what it means. The month and the year are not fixed
# spans: the month is as long as the month the reading is in, and the year as
# long as its own calendar year (see ai_window_span_ms).
our @BALANCE_WINDOWS = qw(1h 1d 1w 1m 1y);
our %BALANCE_WINDOW_MS = (
	'1h' => 60 * 60 * 1000,
	'1d' => 24 * 60 * 60 * 1000,
	'1w' => 7 * 24 * 60 * 60 * 1000,
);
our %BALANCE_BUCKET_MS = (
	'1h' => 2 * 60 * 1000,
	'1d' => 60 * 60 * 1000,
	'1w' => 24 * 60 * 60 * 1000,
	'1m' => 24 * 60 * 60 * 1000,
	'1y' => 30 * 24 * 60 * 60 * 1000,
);
our %BALANCE_BUCKET_COUNT = ( '1h' => 30, '1d' => 24, '1w' => 7, '1y' => 12 );
our %BALANCE_GRANULARITY = ( '1h' => '2m', '1d' => 'hour', '1w' => 'day', '1m' => 'day', '1y' => 'month' );
# The codebase-growth chart reads the authored line count. It has no hour
# window: the count is a daily-scale number, so a day is the smallest period
# worth drawing. The history is sampled at most once an hour by the same
# elected machine that reads the provider balances (ai_code_refresh), and the
# root is the checkout the running tree was loaded from.
our @CODE_WINDOWS = qw(1d 1w 1m 1y);
our $CODE_SAMPLE_MS = 60 * 60 * 1000;
our $CODE_ROOT = File::Spec->rel2abs(File::Spec->catdir(dirname(__FILE__), '..', '..', '..'));
# The slack allowed between two balance readings for the money that fell
# between them to be placed in the bars they cover. The reader samples every
# few minutes, and the stored history is thinned to one point an hour (coarser
# with age), so consecutive kept points sit a full bar apart plus the sample
# jitter. A fall may be spread while the readings are no more than one bar plus
# this slack apart. A wider gap means no machine was looking, and the balance
# fell at some unobserved moment; dividing that fall evenly would print the same
# invented cost on every bar in the gap - an overnight sleep once drew seven
# identical hours - so it is booked to the bar that holds the later reading,
# where it was actually observed.
our $BALANCE_SAMPLE_GAP_MS = 15 * 60 * 1000;
# The role names the AI settings use, and the name the panel shows for each.
# They are app names (Guide, Coding), not ordinary words, so they are not
# translated; an unfamiliar role is tidied up instead of invented.
our %AI_ROLE_LABEL = (
	help_assistant   => 'Guide',
	eval_assistant   => 'Evaluation',
	coding_assistant => 'Coding',
	visual_assistant => 'Visual',
	chatbot_model    => 'Chat',
	music_assistant  => 'Music',
);
# Lines that are normal noise rather than errors. jawn() already suppresses the
# same ones from its own console, and the master prints the shutdown line on
# every restart.
our $error_watch_noise;
our %error_watch_partial;
# ---- the error watch: the Coding agent's ears -------------------------
# The running tree prints its warnings and errors to the pty that the master
# (`./jawn`) reads, and jawn keeps that stream in a bounded, sequenced ring and
# serves it at ~/.president/log. On a master restart the ring is seeded from the
# tail of the supervisor's jawn-stdout.log, so a crash that took the master down
# is still read. This watcher asks the bus for what it has not seen yet (and
# reads ~/manager.log, for the $log lines that never reach the pty) and records each new error signature once in staged_fixes. When a Coding
# model is set, the agent reads the error and stages a proposed fix - whole
# files, not applied yet - for a person to review and apply from the IDE's
# coding chatbox. President runs the tick, so there is exactly one watcher per
# machine.
our %error_watch_state;
our $error_watch_state_loaded;
our $log;
our %m;

# The house at a glance for Configure → Sys: every machine that has published
# itself (does it hold a model, when it was last seen) with its spend today, and
# the day's house total against the shared ceiling. Read-only, straight from the
# synced ledger tables, so every machine shows the same picture.
sub ai_house_report {
	my $now = &subs::rightNow();
	my $day = &ai_house_today();
	my %spend;
	my $brows = eval { &subs::db_query('select machine, sum(tokens) as tokens from ai_budget where day = ? group by machine', $day)->hashes } || [];
	foreach my $b ( @{$brows} ) { $spend{ $b->{'machine'} // '' } = ($b->{'tokens'} || 0) + 0; }
	my $me = &ai_house_me();
	my %seen;
	my @rows;
	my $hrows = eval { &subs::db_select('ai_house')->hashes } || [];
	foreach my $r ( @{$hrows} ) {
		my $m = $r->{'machine'} // '';
		next unless length $m;
		$seen{$m} = 1;
		push @rows, {
			machine   => $m,
			self      => ($m eq $me) ? 1 : 0,
			has_model => ($r->{'has_model'} ? 1 : 0),
			seen      => ($r->{'seen'} || 0) + 0,
			online    => ((($r->{'seen'} || 0) + 0) > ($now - 600000)) ? 1 : 0,
			tokens    => $spend{$m} || 0,
		};
	}
	# this machine itself, even before anything has synced back to it
	if (length $me && !$seen{$me}) {
		push @rows, { machine => $me, self => 1, has_model => &ai_house_have_model(), seen => $now, online => 1, tokens => $spend{$me} || 0 };
		$seen{$me} = 1;
	}
	# spend from a machine whose ai_house row is gone (stale, but it did spend)
	foreach my $m ( keys %spend ) {
		next if $seen{$m} || !length $m;
		push @rows, { machine => $m, self => 0, has_model => 0, seen => 0, online => 0, tokens => $spend{$m} };
	}
	@rows = sort {
		($b->{'online'} <=> $a->{'online'})
			|| (($b->{'tokens'} || 0) <=> ($a->{'tokens'} || 0))
			|| ($a->{'machine'} cmp $b->{'machine'})
	} @rows;
	my $budget = &subs::setting_grabber({ app => 'mail', setting => 'error_watch_budget' });
	$budget = (defined $budget && $budget =~ /^\d+$/) ? ($budget + 0) : 1000000;
	return {
		day     => $day,
		rows    => \@rows,
		spent   => &ai_house_budget_spent(),
		budget  => $budget,
		members => scalar( grep { $_->{'has_model'} && $_->{'online'} } @rows ),
		machine => $me,
	};
}

# The money left on each provider account, where the provider will say. There is
# no common balance API: OpenRouter publishes its credits and DeepSeek its account
# balance; OpenCode has no key-readable money balance, but it does publish its Go
# allowance windows (five-hour, weekly, monthly), so its row reads how much of
# each is left and when it resets - the time available. Ollama is local by
# default and keeps no balance there; its cloud plan does publish one, and the
# row's own picker chooses which is meant. The rest (OpenAI, Anthropic, Google,
# xAI, Mistral, Cloudflare) have none, so they read "—". Only providers with an
# account on file are listed at all. The reading is one row in the synced
# `ai_balance_reading` table, written by the elected Crew reader (ai_balance_capture)
# and carried to every machine like the rest of the AI ledger - a phone that sleeps
# through the laptop's reading still opens the same chart. This only ever reads
# that row, so a page load never waits on a provider and never calls one.
sub ai_balance_report {
	my $row = eval { &subs::db_select_simple('ai_balance_reading', ['data'], { uuid => 'ai_balance_reading' })->hashes->[0] };
	if ($row && defined $row->{'data'} && length $row->{'data'}) {
		my $doc = eval { decode_json($row->{'data'}) };
		if (ref $doc eq 'HASH' && ref $doc->{'rows'} eq 'ARRAY' && ref $doc->{'history'} eq 'HASH') {
			return $doc;
		}
	}
	# A machine that has not synced the row yet - or one still holding the old
	# cache-only reading - falls back to that cache, so the chart never empties.
	my $cache = &subs::cache_get({ app => '__president', context => 'ai_balance' });
	if (ref $cache eq 'HASH' && $cache->{'rows'}) {
		$cache->{'history'} = {} unless ref $cache->{'history'} eq 'HASH';
		return $cache;
	}
	return { at => 0, rows => [], history => {} };
}

# Where the Cost pill reads Ollama: its local daemon (which keeps no balance) or
# the ollama.com account. It is one choice for the house. A select writes its
# value JSON-quoted, so those quotes are stripped once here rather than at every
# reader. Returns '' when this machine has no explicit choice of its own.
sub ai_ollama_source_explicit {
	my $raw = &subs::setting_grabber({ app => '__president', setting => 'ai_ollama_source', device => 'all' });
	return '' unless defined $raw && length $raw;
	$raw =~ s/^\s*"(.*)"\s*$/$1/s;
	$raw = lc $raw;
	return 'cloud' if $raw eq 'cloud' || $raw eq 'ollama.com' || $raw eq 'remote';
	return 'local';
}

# The Ollama source to read. An explicit house choice on this machine wins. When
# this machine never touched the dropdown it has no row of its own, and the
# settings table can lag for hours; the elected balance reader then fell back to
# local and stopped reading ollama.com even though a person had chosen cloud on
# another machine. The choice is carried on the shared reading too (see
# ai_balance_source_publish), and the reading syncs every few minutes, so follow
# what it holds before defaulting to local.
sub ai_ollama_balance_source {
	my ($report) = @_;
	my $explicit = &ai_ollama_source_explicit();
	return $explicit if length $explicit;
	$report = &ai_balance_report() unless ref $report eq 'HASH';
	my $synced = (ref $report eq 'HASH') ? ($report->{'ollama_source'} // '') : '';
	return 'cloud' if $synced eq 'cloud';
	return 'local';
}

# A machine that holds an explicit house choice writes it onto the shared balance
# reading. The reading syncs every few minutes, unlike the settings table, so this
# is how the elected reader - on a machine that never touched the dropdown -
# learns the source a person chose elsewhere. One statement sets only that key,
# only when it differs, so the rows and history the reader wrote are untouched.
# Returns 1 when it ran the update.
sub ai_balance_source_publish {
	my $choice = &ai_ollama_source_explicit();
	return 0 unless length $choice;
	my $now = &subs::rightNow();
	my $result = eval {
		&subs::db_query(
			"update ai_balance_reading"
			. " set data = json_set(data, '\$.ollama_source', ?), server_time = ?, timestamp = ?"
			. " where uuid = 'ai_balance_reading'"
			. " and json_valid(data)"
			. " and (json_extract(data, '\$.ollama_source') is null"
			. " or json_extract(data, '\$.ollama_source') <> ?)",
			$choice, $now, $now, $choice
		);
	};
	return defined $result ? 1 : 0;
}

# The money a balance series lost over a window: each drop between two readings
# is a spend, and a rise is a top-up rather than a negative fall. Points are
# { t => milliseconds, v => amount }; the series is sorted here so a stored
# history need not be. Points outside the window are dropped, so the fall is the
# window's own. Pure, so the price can be pinned without a provider or a
# database.
sub ai_balance_fall {
	my ($points, $since, $until) = @_;
	my @p = sort { $a->{'t'} <=> $b->{'t'} }
		grep {
			ref $_ eq 'HASH' && defined $_->{'t'} && defined $_->{'v'}
				&& (!defined $since || $_->{'t'} >= $since)
				&& (!defined $until || $_->{'t'} <= $until)
		} @{ ref $points eq 'ARRAY' ? $points : [] };
	my $fall = 0;
	for my $i ( 1 .. $#p ) {
		my $drop = $p[ $i - 1 ]{'v'} - $p[$i]{'v'};
		$fall += $drop if $drop > 0;
	}
	return $fall;
}

# What the house pays per thousand tokens, inferred from the balance readings
# the Cost pill charts: the money every account lost over the window divided by
# the tokens the same accounts' model calls banked in it. The provider names do
# not always match the account name (ollama_cloud and ollama_remote draw on the
# ollama account), so a ledger row is counted when its provider is an account or
# starts with the account and an underscore. The reading is cached for ten
# minutes: an estimate that moves with every poll would be noise, and the
# balance itself only refreshes every ten. Undefined until an account has both a
# balance history and priced tokens, so a display can say it does not know
# rather than show a made-up zero.
our %ai_token_price_cache;
sub ai_token_price {
	my ($window) = @_;
	$window = '1w' unless defined $window && length $window;
	my $now = &subs::rightNow();
	my $cached = $ai_token_price_cache{$window};
	return $cached->{'per_k'} if $cached && $now - $cached->{'at'} < 600000;
	my $report = eval { &subs::ai_balance_report() } || {};
	my $history = (ref $report eq 'HASH' && ref $report->{'history'} eq 'HASH') ? $report->{'history'} : {};
	my $span = &ai_window_span_ms($window, $now);
	my $since = $now - $span;
	my $base = uc(eval { &subs::crypto_report_currency() } || 'USD');
	my @accounts = grep { ref $history->{$_} eq 'ARRAY' && @{ $history->{$_} } } keys %{$history};
	my $fall = 0;
	foreach my $account (@accounts) {
		my $series = $history->{$account};
		my $last = $series->[-1];
		my $from = uc($last->{'c'} // '');
		$from = $base unless length $from;
		my $rate = ($from eq $base) ? 1 : eval { &subs::ai_currency_rate($from, $base) };
		next unless defined $rate && $rate > 0;
		$fall += &ai_balance_fall($series, $since, $now) * $rate;
	}
	my $tokens = 0;
	if (@accounts) {
		my $rows = eval {
			&subs::db_query(
				'select provider, sum(coalesce(tokens_in, 0) + coalesce(tokens_out, 0)) as tokens'
				. ' from ai_spend where minute >= ? group by provider',
				&subs::ai_spend_minute_key($since))->hashes;
		};
		foreach my $row ( @{ ref $rows eq 'ARRAY' ? $rows : [] } ) {
			my $provider = $row->{'provider'} // '';
			next unless grep {
				$provider eq $_ || index($provider, $_ . '_') == 0
			} @accounts;
			$tokens += ($row->{'tokens'} // 0) + 0;
		}
	}
	my $per_k = ($tokens > 0 && $fall > 0) ? ($fall / $tokens) * 1000 : undef;
	$ai_token_price_cache{$window} = { at => $now, per_k => $per_k };
	if (keys %ai_token_price_cache > 8) {
		delete @ai_token_price_cache{ grep { $now - ($ai_token_price_cache{$_}{'at'} // 0) > 3600000 } keys %ai_token_price_cache };
	}
	return $per_k;
}

# The Alibaba Token Plan subscription's money conversion. The Personal Pro plan
# is $43 a month for 200,000 Credits (2026-12), so one Credit is $0.000215 of
# plan money. Alibaba meters a model at 400 Credits for each US$1 of its
# published per-million-token list price (the Usage and quota worked example:
# qwen3.6-plus at $0.50/M input, 8,349 input tokens = 1.67 Credits), so the
# plan's effective USD per million tokens is list USD/M x 400 x price/credits =
# list USD/M x 0.086. A cache hit is 10% of the input rate and a cache write
# 125%, matching Model Studio's context-cache rules. Peak list prices are used;
# the limited-time night discount is not modelled. Pure apart from reading the
# provider catalog, so the figures can be pinned without a database.
sub ai_subscription_plan {
	my ($provider) = @_;
	$provider = 'alibaba_subscription' unless defined $provider && length $provider;
	my ($p) = grep { ($_->{'id'} || '') eq $provider } @{ &subs::ai_providers() };
	my $raw = ($p && ref $p->{'plan'} eq 'HASH') ? $p->{'plan'} : {};
	my $price = (defined $raw->{'price_usd'} && $raw->{'price_usd'} =~ /^\d+(?:\.\d+)?$/ && $raw->{'price_usd'} > 0)
		? $raw->{'price_usd'} + 0 : 43;
	my $credits = (defined $raw->{'credits'} && $raw->{'credits'} =~ /^\d+(?:\.\d+)?$/ && $raw->{'credits'} > 0)
		? $raw->{'credits'} + 0 : 200000;
	my $per_list = (defined $raw->{'credits_per_list_usd'} && $raw->{'credits_per_list_usd'} =~ /^\d+(?:\.\d+)?$/ && $raw->{'credits_per_list_usd'} > 0)
		? $raw->{'credits_per_list_usd'} + 0 : 400;
	return {
		provider => $provider,
		name => ($raw->{'name'} || 'Token Plan Personal Pro'),
		label => (($p && $p->{'label'}) ? $p->{'label'} : 'Alibaba (subscription)'),
		price_usd => $price,
		credits => $credits,
		credit_usd => $price / $credits,
		credits_per_list_usd => $per_list,
	};
}

# The rate from one balance or picker currency to another. Fiat pairs come from
# the same snapshot the rest of the house uses; plan credits are plan money,
# one credit being the plan's price per credit in USD, converted on through USD
# to the target. Alibaba's Token Plan uses CREDITS; Command Code's plan credits
# use CMDCREDITS, because their credit values differ by plan. Returns undef when
# no rate is loaded, so a caller keeps its own figure rather than guessing.
# Pure apart from the rate snapshot, the catalogs and the shared reading, so the
# chart and the Cost card agree.
sub ai_currency_rate {
	my ($from, $to) = @_;
	$from = uc($from || '');
	$to = uc($to || '');
	return undef unless length $from && length $to;
	return 1 if $from eq $to;
	if ($from eq 'CREDITS' || $from eq 'CMDCREDITS') {
		my $credit_usd = ($from eq 'CMDCREDITS')
			? &ai_command_code_credit_usd()
			: &ai_subscription_plan('alibaba_subscription')->{'credit_usd'};
		return undef unless defined $credit_usd && $credit_usd > 0;
		return $credit_usd if $to eq 'USD';
		my $usd = &exchange_rate('USD', $to);
		return (defined $usd && $usd > 0) ? $credit_usd * $usd : undef;
	}
	if ($to eq 'CREDITS' || $to eq 'CMDCREDITS') {
		my $rate = &ai_currency_rate($to, $from);
		return (defined $rate && $rate > 0) ? 1 / $rate : undef;
	}
	return &exchange_rate($from, $to);
}

# The plan's rates for one model, from the provider row's published list
# prices. A bare model id is a ledger row's model (the provider is already
# known), and a prefixed one must name alibaba_subscription; any other provider
# prefix is not this plan. Undefined when the model has no published price
# (auto picks an underlying model at run time).
sub ai_subscription_rate {
	my ($model) = @_;
	return undef unless defined $model && !ref $model && length $model;
	my $name = $model;
	if ($name =~ /^([a-z_]+):(.+)$/) {
		return undef unless $1 eq 'alibaba_subscription';
		$name = $2;
	}
	my ($p) = grep { ($_->{'id'} || '') eq 'alibaba_subscription' } @{ &subs::ai_providers() };
	return undef unless $p && ref $p->{'prices'} eq 'HASH';
	my $list = $p->{'prices'}->{$name};
	return undef unless ref $list eq 'ARRAY' && @{$list} >= 2;
	my ($in, $out) = @{$list}[0, 1];
	return undef unless defined $in && defined $out
		&& $in =~ /^\d+(?:\.\d+)?$/ && $out =~ /^\d+(?:\.\d+)?$/;
	$in += 0;
	$out += 0;
	my $plan = &ai_subscription_plan('alibaba_subscription');
	my $per_list = $plan->{'credits_per_list_usd'};
	my $scale = $per_list * $plan->{'credit_usd'};
	return {
		model => $name,
		list_in_per_million => $in,
		list_out_per_million => $out,
		credits_in_per_million => $in * $per_list,
		credits_out_per_million => $out * $per_list,
		usd_in_per_million => $in * $scale,
		usd_out_per_million => $out * $scale,
		cached_multiplier => 0.10,
		cache_write_multiplier => 1.25,
		credit_usd => $plan->{'credit_usd'},
		credits_per_list_usd => $per_list,
	};
}

# The Credits and plan dollars one model call (or a rolled-up model row) costs.
# cached and cache_write are subsets of tokens_in (as the ledger banks them), so
# the remainder is regular input. Undefined when the model has no price.
sub ai_subscription_cost {
	my ($model, $in, $out, $cached, $cache_write) = @_;
	my $rate = &ai_subscription_rate($model);
	return undef unless $rate;
	$in = (defined $in && $in =~ /^\d+(?:\.\d+)?$/) ? $in + 0 : 0;
	$out = (defined $out && $out =~ /^\d+(?:\.\d+)?$/) ? $out + 0 : 0;
	$cached = (defined $cached && $cached =~ /^\d+(?:\.\d+)?$/) ? $cached + 0 : 0;
	$cache_write = (defined $cache_write && $cache_write =~ /^\d+(?:\.\d+)?$/) ? $cache_write + 0 : 0;
	$cached = 0 if $cached < 0;
	$cache_write = 0 if $cache_write < 0;
	$cached = $in if $cached > $in;
	$cache_write = $in - $cached if $cache_write > $in - $cached;
	my $regular = $in - $cached - $cache_write;
	my $credits = (
		$regular * $rate->{'credits_in_per_million'}
		+ $cached * $rate->{'credits_in_per_million'} * $rate->{'cached_multiplier'}
		+ $cache_write * $rate->{'credits_in_per_million'} * $rate->{'cache_write_multiplier'}
		+ $out * $rate->{'credits_out_per_million'}
	) / 1_000_000;
	return {
		credits => $credits,
		usd => $credits * $rate->{'credit_usd'},
		rate => $rate,
	};
}

# The JawnOS ledger's Token Plan spend, grouped by model, with the window's
# optional starting minute key. A database missing the ledger answers an empty
# spend rather than taking the cost panel down.
sub ai_subscription_spend {
	my ($since, $by) = @_;
	$since = '' unless defined $since && !ref $since;
	$by = ($by // '') eq 'server_time' ? 'server_time' : 'minute';
	my @rows;
	my $results = eval {
		&subs::db_query(
			'select model, sum(coalesce(tokens_in, 0)) as tokens_in,'
			. ' sum(coalesce(tokens_out, 0)) as tokens_out,'
			. ' sum(coalesce(tokens_cached, 0)) as tokens_cached,'
			. ' sum(coalesce(tokens_cache_write, 0)) as tokens_cache_write,'
			. ' sum(coalesce(calls, 0)) as calls'
			. ' from ai_spend where provider = ?'
			. (length $since ? ($by eq 'server_time' ? ' and server_time >= ?' : ' and minute >= ?') : '')
			. ' group by model',
			'alibaba_subscription', (length $since ? ($since) : ())
		);
	};
	if ($results) {
		my $hashes = eval { $results->hashes };
		@rows = $hashes ? @{$hashes} : ();
	}
	my %totals = (
		tokens_in => 0, tokens_out => 0, tokens_cached => 0,
		tokens_cache_write => 0, calls => 0, credits => 0, usd => 0,
	);
	my @models;
	foreach my $r (@rows) {
		next unless ref $r eq 'HASH';
		my $model = $r->{'model'} // '';
		my $ti = ($r->{'tokens_in'} // 0) + 0;
		my $to = ($r->{'tokens_out'} // 0) + 0;
		my $tc = ($r->{'tokens_cached'} // 0) + 0;
		my $cw = ($r->{'tokens_cache_write'} // 0) + 0;
		my $calls = ($r->{'calls'} // 0) + 0;
		my $cost = &ai_subscription_cost($model, $ti, $to, $tc, $cw);
		my $credits = $cost ? $cost->{'credits'} : 0;
		my $usd = $cost ? $cost->{'usd'} : 0;
		push @models, {
			model => $model,
			tokens_in => $ti,
			tokens_out => $to,
			tokens_cached => $tc,
			tokens_cache_write => $cw,
			calls => $calls,
			credits => $credits,
			usd => $usd,
			priced => ($cost ? 1 : 0),
		};
		$totals{'tokens_in'} += $ti;
		$totals{'tokens_out'} += $to;
		$totals{'tokens_cached'} += $tc;
		$totals{'tokens_cache_write'} += $cw;
		$totals{'calls'} += $calls;
		$totals{'credits'} += $credits;
		$totals{'usd'} += $usd;
	}
	@models = sort {
		($b->{'usd'} <=> $a->{'usd'})
			|| (($b->{'tokens_in'} + $b->{'tokens_out'}) <=> ($a->{'tokens_in'} + $a->{'tokens_out'}))
			|| ($a->{'model'} cmp $b->{'model'})
	} @models;
	return {
		provider => 'alibaba_subscription',
		since => $since,
		models => \@models,
		totals => \%totals,
		unpriced => [ map { $_->{'model'} } grep { !$_->{'priced'} } @models ],
	};
}

# The Alibaba Token Plan Credits are not on its sk-sp API key, and the
# Model Studio OpenAPI only describes organization seats (a Personal plan
# answers Success with no Data). The signed-in Model Studio console's personal
# usage API reports the account's month through the machine's Chromium profile
# (scripts/alibaba_credits.py reads the session cookies and calls the console).
# Poll from the machine that holds the browser profile and put the result on
# the shared reading; the elected balance reader can then chart the real
# remaining Credits even when it is another machine. A failure keeps the last
# good reading.
sub ai_alibaba_credits_poll {
	my ($opt) = @_;
	$opt = {} unless ref $opt eq 'HASH';
	my $now = (defined $opt->{'now'} && $opt->{'now'} =~ /^\d+$/) ? $opt->{'now'} + 0 : &subs::rightNow();
	return 0 unless eval { &subs::ai_provider_ready('alibaba_subscription') };
	my $home = $ENV{'HOME'} || eval { &subs::home('~') } || '';
	my @stores;
	foreach my $base ( '.config/chromium', '.config/google-chrome', '.config/chromium-browser', '.config/BraveSoftware/Brave-Browser' ) {
		foreach my $tail ( 'Default/Cookies', 'Default/Network/Cookies', 'Profile 1/Cookies', 'Profile 1/Network/Cookies' ) {
			my $path = "$home/$base/$tail";
			push @stores, $path if -f $path;
		}
	}
	return 0 unless \@stores;
	my $script = File::Spec->catfile($CODE_ROOT, 'scripts', 'alibaba_credits.py');
	return 0 unless -f $script;
	my $cur = &ai_balance_report();
	my $prev = (ref $cur->{'alibaba_credits'} eq 'HASH') ? $cur->{'alibaba_credits'} : undef;
	return 0 if !$opt->{'force'} && $prev && ($prev->{'at'} || 0) + 0 > 0 && $now - ($prev->{'at'} || 0) < 4 * 60 * 1000;
	my $params = {
		name => 'alibaba credits', cwd => $CODE_ROOT, warranty => '35s',
		stderr => '/dev/null', record => 0,
	};
	my $run = eval {
		&subs::subprocessor_command(['python3', $script, '--json'], $params);
	};
	return 0 unless ref $run eq 'HASH' && $run->{'ok'};
	my $doc = eval { decode_json($run->{'output'} // '') };
	return 0 unless ref $doc eq 'HASH' && $doc->{'ok'};
	my $used = (defined $doc->{'used_credits'} && $doc->{'used_credits'} =~ /^\d+(?:\.\d+)?$/) ? $doc->{'used_credits'} + 0 : undef;
	my $total = (defined $doc->{'total_credits'} && $doc->{'total_credits'} =~ /^\d+(?:\.\d+)?$/) ? $doc->{'total_credits'} + 0 : undef;
	return 0 unless defined $used && defined $total && $total > 0;
	my $remaining = $total - $used;
	$remaining = 0 if $remaining < 0;
	my $pct = (defined $doc->{'percentage'} && $doc->{'percentage'} =~ /^\d+(?:\.\d+)?$/)
		? $doc->{'percentage'} + 0 : ($used / $total) * 100;
	my $poll = {
		at => $now,
		used_credits => $used,
		total_credits => $total,
		remaining_credits => $remaining,
		percentage => $pct,
		source => ($doc->{'source'} || 'chromium'),
	};
	$poll->{'reset_at'} = $doc->{'reset_at'} + 0
		if defined $doc->{'reset_at'} && $doc->{'reset_at'} =~ /^\d+$/;
	# Record the poll on the shared reading at once, with the row and chart point
	# it implies. Waiting for the next ten-minute balance capture left the card
	# showing new Credits while the line and bars still held the previous reading.
	my $with_poll = { %{ ref $cur eq 'HASH' ? $cur : {} }, alibaba_credits => $poll };
	my $sub_balance = &ai_subscription_balance({ now => $now, report => $with_poll });
	my ($sub_provider) = grep { ($_->{'id'} || '') eq 'alibaba_subscription' } @{ &subs::ai_providers() };
	my $sub_row = {
		provider => 'alibaba_subscription',
		label => (($sub_provider && $sub_provider->{'label'}) ? $sub_provider->{'label'} : 'Alibaba (subscription)'),
		available => ($sub_balance->{'set'} ? $sub_balance->{'remaining_credits'} : undef),
		currency => 'CREDITS',
		note => ($sub_balance->{'set'} ? undef : 'enter current Alibaba Credits in the subscription card'),
	};
	my $rows = &ai_balance_rows_merge((ref $cur eq 'HASH' ? $cur->{'rows'} : undef), [ $sub_row ]);
	my $history = &ai_balance_merge($with_poll, [ $sub_row ], $now, { keep_unlisted => 1 });
	my $report = {
		%{ ref $cur eq 'HASH' ? $cur : {} },
		alibaba_credits => $poll,
		rows => $rows,
		history => $history,
	};
	$report->{'at'} = $now unless ($report->{'at'} || 0) > 0;
	my $found = eval { &subs::db_select_simple('ai_balance_reading', ['uuid'], { uuid => 'ai_balance_reading' }) };
	my $existing = $found ? $found->hashes->[0] : undef;
	if ($existing && $existing->{'uuid'}) {
		&subs::db_update('ai_balance_reading', {
			data => encode_json($report),
			timestamp => $now, server_time => $now,
		}, { uuid => 'ai_balance_reading' });
	}
	else {
		&subs::db_insert('ai_balance_reading', {
			uuid => 'ai_balance_reading', data => encode_json($report),
			timestamp => $now, server_time => $now,
		});
	}
	&ai_balance_push($now);
	return { ok => 1, %{$poll} };
}

# The manual Credit balance. Alibaba does not expose Token Plan Credits to the
# sk-sp- API key, so a person enters the figure the Alibaba console shows and the
# elapsed Credits are estimated from the JawnOS ledger since that reading. When
# the console poller has a reading (ai_alibaba_credits_poll), the newer of the
# two wins; the polled balance already includes other tools on the plan, and the
# ledger still trims JawnOS's own use since that reading. The remaining figure is
# what ai_balance_capture charts in CREDITS, so the Cost pill shows the drop, the
# spending and the runway in the plan's own unit.
sub ai_subscription_balance {
	my ($opt) = @_;
	$opt = {} unless ref $opt eq 'HASH';
	my $now = (defined $opt->{'now'} && $opt->{'now'} =~ /^\d+$/) ? $opt->{'now'} + 0 : &subs::rightNow();
	my $plan = &ai_subscription_plan();
	my $credit_usd = $plan->{'credit_usd'};
	my $clean = sub {
		my $v = shift;
		return undef unless defined $v && !ref $v;
		$v = "$v";
		$v =~ s/^\s+|\s+$//g;
		$v =~ s/^"(.*)"$/$1/s;
		return $v;
	};
	my $raw_credits = $clean->(eval { &subs::setting_grabber({ app => '__president', setting => 'alibaba_subscription_credits', device => 'all' }) });
	my $raw_at = $clean->(eval { &subs::setting_grabber({ app => '__president', setting => 'alibaba_subscription_credits_at', device => 'all' }) });
	$raw_credits =~ s/,//g if defined $raw_credits;
	my $input = (defined $raw_credits && $raw_credits =~ /^\d+(?:\.\d+)?$/) ? $raw_credits + 0 : undef;
	my $at = (defined $raw_at && $raw_at =~ /^\d+$/) ? $raw_at + 0 : undef;
	$at = $now if defined $input && (!defined $at || $at <= 0);
	my $report = (ref $opt->{'report'} eq 'HASH') ? $opt->{'report'} : eval { &ai_balance_report() };
	my $poll = (ref $report eq 'HASH' && ref $report->{'alibaba_credits'} eq 'HASH') ? $report->{'alibaba_credits'} : {};
	my $poll_at = (defined $poll->{'at'} && $poll->{'at'} =~ /^\d+$/) ? $poll->{'at'} + 0 : undef;
	my $poll_remaining = (defined $poll->{'remaining_credits'} && $poll->{'remaining_credits'} =~ /^-?\d+(?:\.\d+)?$/) ? $poll->{'remaining_credits'} + 0 : undef;
	my $poll_used = (defined $poll->{'used_credits'} && $poll->{'used_credits'} =~ /^-?\d+(?:\.\d+)?$/) ? $poll->{'used_credits'} + 0 : undef;
	my $poll_total = (defined $poll->{'total_credits'} && $poll->{'total_credits'} =~ /^-?\d+(?:\.\d+)?$/) ? $poll->{'total_credits'} + 0 : undef;
	my $poll_reset = (defined $poll->{'reset_at'} && $poll->{'reset_at'} =~ /^\d+$/) ? $poll->{'reset_at'} + 0 : undef;
	my $use_poll = defined $poll_at && defined $poll_remaining
		&& (!defined $input || $poll_at >= ($at || 0));
	my $common = {
		provider => $plan->{'provider'},
		credit_usd => $credit_usd,
		input_credits => $input,
		input_at => $at,
		poll => (defined $poll_at ? $poll : undef),
	};
	return { %{$common}, set => 0 } if !$use_poll && !defined $input;
	my ($source, $baseline_at, $base_remaining) = $use_poll
		? ('poll', $poll_at, $poll_remaining)
		: ('manual', $at, $input);
	my $spent = &ai_subscription_spend($baseline_at, 'server_time');
	my $totals = (ref $spent->{'totals'} eq 'HASH') ? $spent->{'totals'} : {};
	my $used = (defined $totals->{'credits'} && $totals->{'credits'} =~ /^-?\d+(?:\.\d+)?$/) ? $totals->{'credits'} + 0 : 0;
	my $used_usd = (defined $totals->{'usd'} && $totals->{'usd'} =~ /^-?\d+(?:\.\d+)?$/) ? $totals->{'usd'} + 0 : $used * $credit_usd;
	my $remaining = $base_remaining - $used;
	$remaining = 0 if $remaining < 0;
	my $out = {
		%{$common},
		set => 1,
		source => $source,
		baseline_credits => $base_remaining,
		baseline_at => $baseline_at,
		used_credits => $used,
		used_usd => $used_usd,
		remaining_credits => $remaining,
		remaining_usd => $remaining * $credit_usd,
		models => $spent->{'models'} || [],
	};
	if ($use_poll) {
		$out->{'poll_used_credits'} = $poll_used;
		$out->{'poll_total_credits'} = $poll_total;
		$out->{'poll_percentage'} = (defined $poll->{'percentage'} && $poll->{'percentage'} =~ /^-?\d+(?:\.\d+)?$/) ? $poll->{'percentage'} + 0 : undef;
		$out->{'poll_reset_at'} = $poll_reset if defined $poll_reset;
	}
	return $out;
}

# The Cost pill's subscription card: the plan's conversion figures and the
# JawnOS spend for today, the last seven days and the last thirty. Alibaba does
# not expose Token Plan Credits to an API key, so this prices the token ledger
# at the plan's rate instead of pretending to read an account balance.
sub ai_subscription_report {
	my ($opt) = @_;
	$opt = {} unless ref $opt eq 'HASH';
	my $now = (defined $opt->{'now'} && $opt->{'now'} =~ /^\d+$/) ? $opt->{'now'} + 0 : &subs::rightNow();
	my $plan = &ai_subscription_plan();
	my ($p) = grep { ($_->{'id'} || '') eq $plan->{'provider'} } @{ &subs::ai_providers() };
	my $registered = ($p && eval { &subs::ai_provider_registered($p) }) ? 1 : 0;
	my $day = localtime(int($now / 1000));
	my $today = ref $day ? $day->strftime('%Y-%m-%d') . ' 00:00' : '';
	my $windows = {
		today => &ai_subscription_spend($today),
		week  => &ai_subscription_spend(&ai_minute_key($now - 7 * 86400000)),
		month => &ai_subscription_spend(&ai_minute_key($now - 30 * 86400000)),
	};
	my $balance_report = eval { &ai_balance_report() } || {};
	return {
		provider => $plan->{'provider'},
		plan => $plan,
		registered => $registered,
		at => $now,
		windows => $windows,
		models => $windows->{'month'}->{'models'},
		totals => $windows->{'month'}->{'totals'},
		unpriced => $windows->{'month'}->{'unpriced'},
		balance => &ai_subscription_balance({ now => $now, report => $balance_report }),
	};
}

# The balance document from ollama.com's GET /api/balance, as a Cost row. A
# current plan reports the remaining included credits for the period, that
# period's allowance, and any separate purchased credits; the row's available
# figure is the two a person can still spend. A legacy plan reports only
# session and weekly percentages, which is not a money balance, so the row says
# so rather than inventing a number. Pure, so a test pins the shapes.
sub ai_ollama_balance_row {
	my ($doc, $code) = @_;
	my $money = sub {
		my ($v) = @_;
		return (defined $v && $v =~ /^-?\d+(?:\.\d+)?$/) ? $v + 0 : undef;
	};
	if (ref $doc eq 'HASH') {
		my $included = (ref $doc->{'included'} eq 'HASH') ? $doc->{'included'} : {};
		my $purchased = (ref $doc->{'purchased'} eq 'HASH') ? $doc->{'purchased'} : {};
		my $inc = $money->($included->{'balance_usd'});
		my $pur = $money->($purchased->{'balance_usd'});
		if (defined $inc) {
			return { available => $inc + ($pur // 0), currency => 'USD' };
		}
		# A legacy plan's included quota is a percentage, not money, so the only
		# spendable figure is a real purchased balance. With none, say what the plan
		# reports rather than showing a scary zero beside a healthy quota.
		my $legacy = (ref $included->{'session'} eq 'HASH' || ref $included->{'weekly'} eq 'HASH');
		if (defined $pur && $pur > 0) {
			return { available => $pur, currency => 'USD' };
		}
		if ($legacy) {
			return { available => undef, currency => 'USD', note => 'legacy plan reports percentages, not a money balance' };
		}
		if (defined $pur) {
			return { available => $pur, currency => 'USD' };
		}
		return { available => undef, currency => 'USD', note => 'no balance reported' };
	}
	my $note = (defined $code && ($code == 401 || $code == 403))
		? 'the API key was refused'
		: 'could not read balance';
	return { available => undef, currency => 'USD', note => $note };
}

# Command Code's Provider API (https://api.commandcode.ai/provider/v1) publishes
# the account's remaining credits on GET /v1/billing/credits. Map a custom
# endpoint's base URL to that balance endpoint; other OpenAI-compatible endpoints
# have no common balance API and return ''. Pure, so a test pins the host rule.
sub ai_command_code_balance_url {
	my ($base) = @_;
	return '' unless defined $base && !ref $base;
	my ($scheme, $host) = $base =~ m{^(https?)://([^/]+)}i;
	return '' unless defined $scheme && defined $host;
	$host =~ s/:\d+$//;
	return '' unless lc($host) =~ /(?:^|\.)commandcode\.ai$/;
	return lc($scheme) . '://' . lc($host) . '/v1/billing/credits';
}

# Vercel AI Gateway (https://ai-gateway.vercel.sh/v1) publishes the team's
# AI Gateway credit balance and any active Token Pass allowance on GET
# /v1/credits. Map a custom endpoint's base URL to that endpoint; other
# gateways have no common balance API and return ''. Pure, so a test pins the
# host rule.
sub ai_vercel_balance_url {
	my ($base) = @_;
	return '' unless defined $base && !ref $base;
	my ($scheme, $host) = $base =~ m{^(https?)://([^/]+)}i;
	return '' unless defined $scheme && defined $host;
	$host =~ s/:\d+$//;
	return '' unless lc($host) eq 'ai-gateway.vercel.sh';
	return lc($scheme) . '://' . lc($host) . '/v1/credits';
}

# The plan's price and credit pool, from Command Code's published plans and the
# CLI's own plan table. A credit is plan money: on GOAT $10 buys 70 credits, so
# one credit is $0.142857 of the plan; on a $100-allowance model those same 70
# credits stretch to up to $100 of list-price usage. An unknown plan falls back
# to GOAT so a readable credits balance still has a conversion.
our %ai_command_code_plan = (
	'individual-go'     => { label => 'Go',        price_usd => 1,   credits => 10 },
	'individual-go-v1'  => { label => 'Go',        price_usd => 1,   credits => 10 },
	'individual-goat'   => { label => 'GOAT',      price_usd => 10,  credits => 70 },
	'individual-pro'    => { label => 'Pro',       price_usd => 20,  credits => 30 },
	'individual-pro-v1' => { label => 'Pro',       price_usd => 20,  credits => 80 },
	'individual-max'    => { label => 'Max',       price_usd => 100, credits => 150 },
	'individual-ultra'  => { label => 'Max 20x',   price_usd => 200, credits => 300 },
	'teams-pro'         => { label => 'Teams Pro', price_usd => 40,  credits => 40 },
);

sub ai_command_code_plan {
	my ($plan_id) = @_;
	my $id = defined $plan_id && !ref $plan_id ? lc($plan_id) : '';
	$id = 'individual-goat' unless length $id && exists $ai_command_code_plan{$id};
	my $p = $ai_command_code_plan{$id};
	my $price = $p->{'price_usd'} + 0;
	my $credits = $p->{'credits'} + 0;
	return {
		plan_id => $id,
		label => $p->{'label'},
		price_usd => $price,
		credits => $credits,
		credit_usd => ($credits > 0 ? $price / $credits : undef),
	};
}

# The dollar value of one Command Code plan credit. The balance row carries the
# rate it was read under, so a plan change or a synced reading moves the
# conversion with it; with no reading yet, fall back to the GOAT plan.
sub ai_command_code_credit_usd {
	my $report = eval { &ai_balance_report() };
	if (ref $report eq 'HASH' && ref $report->{'rows'} eq 'ARRAY') {
		foreach my $row ( @{ $report->{'rows'} } ) {
			next unless uc($row->{'currency'} || '') eq 'CMDCREDITS';
			my $v = $row->{'credit_usd'};
			return $v + 0 if defined $v && $v =~ /^\d+(?:\.\d+)?$/ && $v > 0;
		}
	}
	my $plan = &ai_command_code_plan();
	return $plan->{'credit_usd'};
}

# The Command Code billing document as a Cost row: monthly, purchased and free
# credits are their sum, carried in Command Code's own credit unit so the Cost
# picker can show the plan-dollar conversion like Alibaba's Credits. Pure, so a
# test pins the shapes.
sub ai_command_code_balance_row {
	my ($doc, $code, $plan) = @_;
	$plan = &ai_command_code_plan(ref $plan eq 'HASH' ? $plan->{'plan_id'} : $plan);
	my %meta = (
		currency => 'CMDCREDITS',
		plan => $plan->{'plan_id'},
		credit_usd => $plan->{'credit_usd'},
	);
	my $money = sub {
		my ($v) = @_;
		return (defined $v && $v =~ /^-?\d+(?:\.\d+)?$/) ? $v + 0 : undef;
	};
	if (ref $doc eq 'HASH' && ref $doc->{'credits'} eq 'HASH') {
		my $c = $doc->{'credits'};
		my @vals = map { $money->($c->{$_}) } qw(monthlyCredits purchasedCredits freeCredits);
		if (grep { defined } @vals) {
			my $total = 0;
			$total += ($_ // 0) for @vals;
			return { %meta, available => $total };
		}
		return { %meta, available => undef, note => 'no balance reported' };
	}
	my $note = (defined $code && ($code == 401 || $code == 403))
		? 'the API key was refused'
		: 'could not read balance';
	return { %meta, available => undef, note => $note };
}

# The Vercel AI Gateway credits document as a Cost row: the standard AI Gateway
# credit balance plus any active Token Pass monthly allowance, both in USD, so
# the Cost pill and its chart show the total spendable credit. The balance
# alone excludes Token Pass, and a null remaining means Vercel could not read
# the pass, so only the defined parts are added. Pure, so a test pins the
# shapes.
sub ai_vercel_balance_row {
	my ($doc, $code) = @_;
	my $money = sub {
		my ($v) = @_;
		return (defined $v && $v =~ /^-?\d+(?:\.\d+)?$/) ? $v + 0 : undef;
	};
	if (ref $doc eq 'HASH') {
		my $tp = (ref $doc->{'token_pass'} eq 'HASH') ? $doc->{'token_pass'} : {};
		my $balance = $money->($doc->{'balance'});
		my $pass = $money->($tp->{'remaining'});
		if (defined $balance || defined $pass) {
			return { available => ($balance // 0) + ($pass // 0), currency => 'USD' };
		}
		return { available => undef, currency => 'USD', note => 'no balance reported' };
	}
	my $note = (defined $code && ($code == 401 || $code == 403))
		? 'the API key was refused'
		: 'could not read balance';
	return { available => undef, currency => 'USD', note => $note };
}

# One pseudo-currency per provider's plan credits, because a unit's dollar value
# differs by plan. Alibaba keeps CREDITS; Command Code's plan credits are
# CMDCREDITS. Pure, so the picker and the chart agree.
sub ai_credit_currency {
	my ($code) = @_;
	$code = uc($code || '');
	return ($code eq 'CREDITS' || $code eq 'CMDCREDITS') ? 1 : 0;
}

# The thinning bucket a balance point falls in, relative to $now. Points inside
# the last day are kept at their own instant; older ones keep one per hour, then
# one per three hours, then one per day. The capture's thinning and the sync's
# gap-fill share this, so a restored point lands in the same bucket on every
# machine and cannot be added twice.
sub ai_balance_thin_key {
	my ($t, $now) = @_;
	$t = 0 + ($t || 0);
	$now = &subs::rightNow() unless defined $now && $now =~ /^-?\d+$/;
	my $day = 24 * 60 * 60 * 1000;
	return undef if $t >= $now - $day;
	return 'h' . int($t / 3600000) if $t >= $now - 7 * $day;
	return 't' . int($t / 10800000) if $t >= $now - 35 * $day;
	return 'd' . int($t / 86400000);
}

# Fold a fresh reading's rows into the rolling history and return the history.
# Pure apart from the legacy cache read: it reads the old cache-only history
# (if any), unions it by instant so the laptop's old dense year is not thrown
# away when the reading moves into its synced row, thins the series as it ages,
# and keeps only the providers still registered. Every point for the last day
# (the Hour and Day bars' money), one an hour out to the week, one per three
# hours out to the month, one a day out to the year, and nothing past 400 days.
# A failed read is skipped rather than recorded as zero; a provider that leaves
# the settings loses its line (unless the caller passes keep_unlisted for a
# partial read such as one provider's Credit poll). A reading inside the same
# five minutes replaces the last point instead of drawing a second one at the
# same minute.
sub ai_balance_merge {
	my ($cur, $rows, $now, $opt) = @_;
	$now = &subs::rightNow() unless defined $now;
	$rows = [] unless ref $rows eq 'ARRAY';
	$opt = {} unless ref $opt eq 'HASH';
	# Copy the series rather than aliasing the caller's report: the merge thins
	# and replaces points in place, and a pure helper must not edit its input.
	my %history;
	if (ref $cur eq 'HASH' && ref $cur->{'history'} eq 'HASH') {
		foreach my $provider ( keys %{ $cur->{'history'} } ) {
			my $series = $cur->{'history'}->{$provider};
			$history{$provider} = ref $series eq 'ARRAY'
				? [ map { ref $_ eq 'HASH' ? { %{$_} } : $_ } @{$series} ]
				: $series;
		}
	}
	# The reading used to live in the machine-local cache, which never syncs. Union
	# that history by instant so the years a machine already drew stay dense; a
	# point we already hold wins, so the union never doubles a minute.
	my $legacy = &subs::cache_get({ app => '__president', context => 'ai_balance' });
	if (ref $legacy eq 'HASH' && ref $legacy->{'history'} eq 'HASH') {
		foreach my $provider ( keys %{ $legacy->{'history'} } ) {
			my $old = $legacy->{'history'}->{$provider};
			next unless ref $old eq 'ARRAY';
			my $series = $history{$provider};
			$series = $history{$provider} = [] unless ref $series eq 'ARRAY';
			my %have = map { ($_->{'t'} // '') => 1 } grep { ref $_ eq 'HASH' && defined $_->{'t'} } @{$series};
			foreach my $point ( @{$old} ) {
				next unless ref $point eq 'HASH' && defined $point->{'t'};
				next if $have{ $point->{'t'} }++;
				push @{$series}, $point;
			}
		}
	}
	my $floor = $now - 400 * 24 * 60 * 60 * 1000;
	my %listed = map { ($_->{'provider'} || '') => 1 } @{$rows};
	foreach my $provider ( keys %history ) {
		delete $history{$provider} unless $listed{$provider} || $opt->{'keep_unlisted'};
	}
	foreach my $row ( @{$rows} ) {
		my $series = $history{ $row->{'provider'} };
		$series = $history{ $row->{'provider'} } = [] unless ref $series eq 'ARRAY';
		@{$series} = grep { ref $_ eq 'HASH' && defined $_->{'t'} && ($_->{'t'} || 0) >= $floor } @{$series};
		# thin the older points to one an hour, then one per three hours, then daily
		my (%slot, @kept);
		foreach my $point ( sort { $a->{'t'} <=> $b->{'t'} } @{$series} ) {
			my $key = &ai_balance_thin_key($point->{'t'} || 0, $now);
			if (!defined $key) { push @kept, $point; next; }
			next if $slot{$key}++;
			push @kept, $point;
		}
		@{$series} = @kept;
		next unless defined $row->{'available'} && $row->{'available'} =~ /^-?\d+(?:\.\d+)?$/;
		# A row carrying a carried-forward "last known" figure is a display value,
		# not a reading taken now, so it must not draw a point at this instant.
		next if $row->{'stale'};
		my $last = $series->[-1];
		if ($last && $now - ($last->{'t'} || 0) < 300000) {
			# a manual or second read inside the job's own interval replaces the
			# point instead of drawing a second one at the same minute
			$last->{'v'} = $row->{'available'} + 0;
			$last->{'c'} = $row->{'currency'} || $last->{'c'};
		}
		else {
			push @{$series}, { t => $now, v => $row->{'available'} + 0, c => ($row->{'currency'} || '') };
		}
	}
	return \%history;
}

# Merge two `ai_balance_reading` documents - the row this machine holds and one
# a peer sent - so a pull can never drop a reading another machine recorded. The
# histories are unioned, but a peer point is added only into a thinning bucket
# the local row does not already cover (see ai_balance_thin_key). That fills a
# day a sleeping device missed without re-densifying points the reader has
# already thinned, so two machines settle instead of trading points. The newer
# document's `at`, `rows` and `ollama_source` are kept. Returns ($doc, $changed);
# $doc is undef when either side is not the expected shape.
sub ai_balance_reading_union {
	my ($local_json, $peer_json, $now) = @_;
	my $local = ref $local_json eq 'HASH' ? $local_json : eval { decode_json($local_json // '') };
	my $peer  = ref $peer_json  eq 'HASH' ? $peer_json  : eval { decode_json($peer_json  // '') };
	return (undef, 0) unless ref $local eq 'HASH' && ref $peer eq 'HASH';
	$now = &subs::rightNow() unless defined $now && $now =~ /^-?\d+$/;
	my $newer = ((($peer->{'at'} // 0) + 0) > (($local->{'at'} // 0) + 0)) ? $peer : $local;
	my %slots;
	# Keep every point the local row holds, and record the thinning buckets they
	# occupy. The local row is authoritative for its own points; the union only
	# adds to it.
	if (ref $local->{'history'} eq 'HASH') {
		foreach my $provider ( keys %{ $local->{'history'} } ) {
			my $arr = $local->{'history'}->{$provider};
			next unless ref $arr eq 'ARRAY';
			my $slot = $slots{$provider} ||= { points => [], have => {}, used => {} };
			foreach my $point ( sort { ($a->{'t'} // 0) <=> ($b->{'t'} // 0) }
				grep { ref $_ eq 'HASH' && defined $_->{'t'} } @{$arr} ) {
				next if $slot->{'have'}->{ $point->{'t'} }++;
				push @{ $slot->{'points'} }, { %{$point} };
				my $key = &ai_balance_thin_key($point->{'t'}, $now);
				$slot->{'used'}->{$key} = 1 if defined $key;
			}
		}
	}
	# Add each peer point only where this row has no point in the same instant or
	# thinning bucket.
	my $added = 0;
	if (ref $peer->{'history'} eq 'HASH') {
		foreach my $provider ( keys %{ $peer->{'history'} } ) {
			my $arr = $peer->{'history'}->{$provider};
			next unless ref $arr eq 'ARRAY';
			my $slot = $slots{$provider} ||= { points => [], have => {}, used => {} };
			foreach my $point ( sort { ($a->{'t'} // 0) <=> ($b->{'t'} // 0) }
				grep { ref $_ eq 'HASH' && defined $_->{'t'} } @{$arr} ) {
				next if $slot->{'have'}->{ $point->{'t'} }++;
				my $key = &ai_balance_thin_key($point->{'t'}, $now);
				if (defined $key) {
					next if $slot->{'used'}->{$key};
					$slot->{'used'}->{$key} = 1;
				}
				push @{ $slot->{'points'} }, { %{$point} };
				$added++;
			}
		}
	}
	my %history = map { $_ => [ sort { $a->{'t'} <=> $b->{'t'} } @{ $slots{$_}{'points'} } ] } keys %slots;
	my %out = %{$newer};
	$out{'history'} = \%history;
	# The Alibaba Credit poll rides the same row and can be written by another
	# machine (the one with the signed-in browser), so carry the newer poll by
	# its own instant rather than by the document's capture time.
	my $lp = (ref $local->{'alibaba_credits'} eq 'HASH') ? $local->{'alibaba_credits'} : undef;
	my $pp = (ref $peer->{'alibaba_credits'} eq 'HASH') ? $peer->{'alibaba_credits'} : undef;
	my $poll_newer = $pp && (!$lp || (($pp->{'at'} || 0) + 0 >= ($lp->{'at'} || 0) + 0)) ? $pp : $lp;
	my $poll_changed = 0;
	if ($poll_newer) {
		$poll_changed = 1 if !$lp || !$pp || (($lp->{'at'} || 0) + 0 != ($pp->{'at'} || 0) + 0);
		$out{'alibaba_credits'} = $poll_newer;
	}
	# The codebase-growth points ride the same row. Union them by instant too, so
	# a reader that moves to another machine cannot drop a count a peer already
	# recorded; the newer document's `code.at` wins.
	my (%code_by_t, $code_added);
	for my $side ( $local, $peer ) {
		next unless ref $side->{'code'} eq 'HASH' && ref $side->{'code'}{'points'} eq 'ARRAY';
		for my $point ( @{ $side->{'code'}{'points'} } ) {
			next unless ref $point eq 'HASH' && defined $point->{'t'};
			next if exists $code_by_t{ $point->{'t'} };
			$code_by_t{ $point->{'t'} } = { %{$point} };
			$code_added = 1 if $side == $peer;
		}
	}
	if (%code_by_t) {
		my $code = (ref $newer->{'code'} eq 'HASH') ? { %{$newer->{'code'}} } : {};
		my @points = map { $code_by_t{$_} } sort { $a <=> $b } keys %code_by_t;
		$code->{'points'} = \@points;
		$code->{'at'} = $points[-1]{'t'} if !$code->{'at'} || $code->{'at'} < $points[-1]{'t'};
		$out{'code'} = $code;
	}
	# A union that adds no point and carries no newer metadata is a no-op: leaving
	# it alone is what stops two machines echoing the same row forever.
	my $changed = ($added || $code_added || $poll_changed) ? 1 : 0;
	if (!$changed && $newer == $peer) {
		foreach my $k ( qw(at rows ollama_source) ) {
			next unless exists $peer->{$k};
			my $pv = ref $peer->{$k} ? encode_json($peer->{$k}) : '' . $peer->{$k};
			my $lv = exists $local->{$k} ? (ref $local->{$k} ? encode_json($local->{$k}) : '' . $local->{$k}) : '';
			if ($pv ne $lv) { $changed = 1; last; }
		}
	}
	return (\%out, $changed);
}

# Combine the rows this machine just read with the house's previous rows, so a
# machine holding only some of the keys - or none, on a manual read - updates
# what it can and leaves the providers it could not refresh intact. Without
# this, a phone with a subset of keys would erase another machine's lines from
# the shared row. Ordered by the provider registry so the panel's list never
# reshuffles. Pure, so a test can pin it.
sub ai_balance_rows_merge {
	my ($old_rows, $new_rows) = @_;
	my %combined;
	foreach my $old ( @{ ref $old_rows eq 'ARRAY' ? $old_rows : [] } ) {
		next unless ref $old eq 'HASH' && length($old->{'provider'} // '');
		$combined{ $old->{'provider'} } = $old;
	}
	foreach my $row ( @{ ref $new_rows eq 'ARRAY' ? $new_rows : [] } ) {
		next unless ref $row eq 'HASH' && length($row->{'provider'} // '');
		$combined{ $row->{'provider'} } = $row;
	}
	my (%placed, @ordered);
	foreach my $p ( @{ &subs::ai_providers() } ) {
		my $id = $p->{'id'} // '';
		next if $placed{$id}++ || !$combined{$id};
		push @ordered, $combined{$id};
	}
	foreach my $id ( sort keys %combined ) {
		next if $placed{$id}++;
		push @ordered, $combined{$id};
	}
	return \@ordered;
}

# When a provider's balance could not be read this time - the API was
# unreachable, the key was refused, the account reported no figure, or its
# reader is switched off - keep the balance we last did read instead of falling
# back to "no balance API" and blanking a figure a person relies on. The last
# point in the provider's history is exactly that reading, so the row takes its
# value and time and gains `stale`, which the page reads to say the figure is the
# last known one rather than a fresh reading. A provider that has never reported
# a balance has no point to fall back to, so it keeps its note. Pure, so a test
# pins the shapes.
sub ai_balance_fill_last_known {
	my ($rows, $history) = @_;
	$rows = [] unless ref $rows eq 'ARRAY';
	return $rows unless ref $history eq 'HASH';
	foreach my $row ( @{$rows} ) {
		next unless ref $row eq 'HASH';
		next if defined $row->{'available'};
		my $series = $history->{ $row->{'provider'} // '' };
		next unless ref $series eq 'ARRAY' && @{$series};
		my $last = $series->[-1];
		next unless ref $last eq 'HASH' && defined $last->{'v'};
		$row->{'available'} = $last->{'v'};
		$row->{'currency'} = $last->{'c'}
			if (!defined $row->{'currency'} || !length $row->{'currency'})
			&& defined $last->{'c'} && length $last->{'c'};
		$row->{'stale'} = 1;
		$row->{'known_at'} = $last->{'t'} if defined $last->{'t'};
	}
	return $rows;
}

# Tell any open WebUI that a fresh balance reading landed. The reader is the
# machine the house elected, not the browser showing the Cost pill, so without
# this push an open page would keep the figures it loaded until its next press.
# The worker has Websocket.pl loaded; a test or a process without the socket
# must never fail a read because of it, so the send is wrapped.
sub ai_balance_push {
	my ($at) = @_;
	eval { &Websocket::send('server', { ai_balance_at => ($at || 0) + 0 }); };
	return 1;
}

# Read every registered provider once and record the reading in the one synced
# row. This is the only place a balance is fetched; ai_balance_refresh elects a
# single reader to call it, so the whole house does not spend a key's rate limit
# per machine. The history merge is ai_balance_merge; the row is written by
# updating the fixed-uuid row in place (or inserting it once), matching
# cache_set's update-or-insert so a crash leaves the old reading or the new one.
sub ai_balance_capture {
	my $now = &subs::rightNow();
	my $cur = &ai_balance_report();
	my @key_settings = &subs::ai_key_settings();
	my $settings = &subs::settings_grabber({ app => 'mail', settings => [ @key_settings ] });
	my $suds = &subs::suds_grabber();
	my $secret = sub {
		my $v = shift;
		return '' unless defined $v && length $v;
		my $d = eval { &subs::note_decrypter($suds, $v) };
		return ($d && length $d) ? $d : $v;
	};
	# short timeouts: a balance read must never become a stall, and it is only a
	# convenience on a settings page
	my $ua = Mojo::UserAgent->new(connect_timeout => 4, inactivity_timeout => 8, request_timeout => 12);
	my %money;
	# Ollama: its local daemon keeps no balance, but the cloud plan publishes one.
	# The Cost pill's Ollama picker decides which is meant; local stays the
	# default so no key leaves the house unless a person asks for the cloud read.
	# The source is stamped on the reading only when this machine has an explicit
	# choice or the reading already carries one, so a reader that never touched the
	# dropdown cannot overwrite another machine's choice with a bare default.
	my $ollama_explicit = &ai_ollama_source_explicit();
	my $ollama_prev = (ref $cur eq 'HASH' && defined $cur->{'ollama_source'}) ? $cur->{'ollama_source'} : '';
	my $ollama_source = length $ollama_explicit ? $ollama_explicit
		: ($ollama_prev eq 'cloud' ? 'cloud' : 'local');
	my $ollama_stamp = (length $ollama_explicit || $ollama_prev =~ /^(?:cloud|local)$/) ? $ollama_source : '';
	if ($ollama_source eq 'cloud') {
		my $key = $secret->($settings->{'ollama_key'});
		my $row = { available => undef, currency => 'USD', note => 'no key' };
		if (length $key) {
			my $tx = eval { $ua->get('https://ollama.com/api/balance' => { 'Authorization' => "Bearer $key" }) };
			my $d = ($tx && !$tx->error && $tx->res->is_success) ? eval { decode_json($tx->res->body) } : undef;
			$row = &ai_ollama_balance_row($d, ($tx && $tx->res) ? $tx->res->code : undef);
		}
		$money{'ollama'} = $row;
	}
	# OpenRouter: granted credits less what has been used
	{
		my $key = $secret->($settings->{'openrouter_key'});
		my $row = { available => undef, currency => 'USD', note => 'no key' };
		if (length $key) {
			my $tx = eval { $ua->get('https://openrouter.ai/api/v1/credits' => { 'Authorization' => "Bearer $key" }) };
			my $d = ($tx && !$tx->error && $tx->res->is_success) ? eval { decode_json($tx->res->body) } : undef;
			if ($d && ref $d->{'data'} eq 'HASH' && defined $d->{'data'}->{'total_credits'}) {
				$row = { available => (($d->{'data'}->{'total_credits'} || 0) - ($d->{'data'}->{'total_usage'} || 0)), currency => 'USD' };
			}
			else { $row = { available => undef, currency => 'USD', note => 'could not read credits' }; }
		}
		$money{'openrouter'} = $row;
	}
	# DeepSeek: the account balance
	{
		my $key = $secret->($settings->{'deepseek_key'});
		my $row = { available => undef, currency => 'USD', note => 'no key' };
		if (length $key) {
			my $tx = eval { $ua->get('https://api.deepseek.com/user/balance' => { 'Authorization' => "Bearer $key" }) };
			my $d = ($tx && !$tx->error && $tx->res->is_success) ? eval { decode_json($tx->res->body) } : undef;
			my $info = ($d && ref $d->{'balance_infos'} eq 'ARRAY') ? $d->{'balance_infos'}->[0] : undef;
			if ($info && defined $info->{'total_balance'}) {
				$row = { available => ($info->{'total_balance'} + 0), currency => ($info->{'currency'} || 'USD') };
			}
			else { $row = { available => undef, currency => 'USD', note => 'could not read balance' }; }
		}
		$money{'deepseek'} = $row;
	}
	# OpenCode: its Go allowance windows, not a money balance - the Console does
	# not expose credits to an API key. The five-hour, weekly and monthly meters
	# each say what is left and when they reset, which is the time available.
	{
		my $key = $secret->($settings->{'opencode_key'});
		my $row = { available => undef, note => 'no key' };
		if (length $key) {
			my $doc;
			# the inference spelling is current; zen still answers on older keys.
			# Only a 404 means the path moved - a 401 or 403 is the key or plan, so
			# the second URL would only repeat the same answer.
			foreach my $url ( 'https://opencode.ai/inference/go/v1/usage', 'https://opencode.ai/zen/go/v1/usage' ) {
				my $tx = eval { $ua->get($url => { 'Authorization' => "Bearer $key" }) };
				next unless $tx && !$tx->error;
				my $res = $tx->res;
				if ($res->is_success) {
					my $d = eval { decode_json($res->body) };
					if (ref $d eq 'HASH') { $doc = $d; }
					last;
				}
				last if !$res->is_error || $res->code != 404;
			}
			if (ref $doc eq 'HASH') {
				my $note = &ai_balance_opencode_note($doc);
				$row = { available => undef, note => (length $note ? $note : 'no Go allowance reported') };
			}
			else { $row = { available => undef, note => 'could not read usage' }; }
		}
		$money{'opencode'} = $row;
	}
	# Alibaba's Token Plan does not expose its Credits to an API key. A manual
	# console figure plus JawnOS's priced ledger gives the estimated remaining
	# Credits, which the chart carries in its own CREDITS unit so the drop, the
	# spending and the runway all read in the same measure.
	{
		my $sub_balance = &ai_subscription_balance({ now => $now, report => $cur });
		if ($sub_balance->{'set'}) {
			$money{'alibaba_subscription'} = {
				available => $sub_balance->{'remaining_credits'},
				currency  => 'CREDITS',
			};
		}
		else {
			$money{'alibaba_subscription'} = {
				available => undef,
				currency  => 'CREDITS',
				note      => 'enter current Alibaba Credits in the subscription card',
			};
		}
	}
	# A custom OpenAI-compatible endpoint that publishes an account balance:
	# Command Code's Provider API reports its remaining monthly, purchased and
	# free credits; Vercel AI Gateway reports its credit balance plus any Token
	# Pass allowance. Any other custom endpoint still reads "no balance API".
	foreach my $p ( @{ &subs::ai_providers() } ) {
		my $id = $p->{'id'} // '';
		next unless &subs::ai_provider_is_custom($id);
		my $kind = '';
		my $url = &ai_command_code_balance_url($p->{'base_url'});
		$kind = 'command_code' if length $url;
		if (!length $url) {
			$url = &ai_vercel_balance_url($p->{'base_url'});
			$kind = 'vercel' if length $url;
		}
		next unless length $url;
		my $key_setting = (ref $p->{'keys'} eq 'ARRAY' && ref $p->{'keys'}[0] eq 'ARRAY') ? $p->{'keys'}[0][0] : '';
		my $key = $key_setting ? $secret->($settings->{ $key_setting }) : '';
		if ($kind eq 'vercel') {
			my $row = { available => undef, currency => 'USD', note => 'no key' };
			if (length $key) {
				my $tx = eval { $ua->get($url => { Authorization => 'Bearer ' . $key }) };
				my $d = ($tx && !$tx->error && $tx->res->is_success) ? eval { decode_json($tx->res->body) } : undef;
				$row = &ai_vercel_balance_row($d, ($tx && $tx->res) ? $tx->res->code : undef);
			}
			$money{$id} = $row;
			next;
		}
		my $plan_id;
		my ($prev) = grep { ($_->{'provider'} // '') eq $id }
			@{ (ref $cur eq 'HASH' && ref $cur->{'rows'} eq 'ARRAY') ? $cur->{'rows'} : [] };
		$plan_id = $prev->{'plan'} if ref $prev eq 'HASH' && defined $prev->{'plan'};
		my $plan = &ai_command_code_plan($plan_id);
		my $row = {
			available => undef, currency => 'CMDCREDITS', note => 'no key',
			plan => $plan->{'plan_id'}, credit_usd => $plan->{'credit_usd'},
		};
		if (length $key) {
			my $tx = eval { $ua->get($url => { 'Authorization' => "Bearer $key" }) };
			my $d = ($tx && !$tx->error && $tx->res->is_success) ? eval { decode_json($tx->res->body) } : undef;
			my $sub_url = $url;
			$sub_url =~ s{/credits$}{/subscriptions};
			my $stx = eval { $ua->get($sub_url => { 'Authorization' => "Bearer $key" }) };
			my $sd = ($stx && !$stx->error && $stx->res->is_success) ? eval { decode_json($stx->res->body) } : undef;
			$plan_id = $sd->{'data'}{'planId'}
				if ref $sd eq 'HASH' && ref $sd->{'data'} eq 'HASH' && defined $sd->{'data'}{'planId'};
			$row = &ai_command_code_balance_row($d, ($tx && $tx->res) ? $tx->res->code : undef, $plan_id);
		}
		$money{$id} = $row;
	}
	# every registered provider, in the panel's own order, with a balance where
	# there is one; a provider with no account on file is not a row at all
	my @rows;
	foreach my $p ( @{ &subs::ai_providers() } ) {
		next unless &subs::ai_provider_registered($p, $settings);
		my $m = $money{ $p->{'id'} };
		# The row's name says where the balance was read, so the chart's provider
		# picker is never labelled "local" while showing an ollama.com figure.
		my $label = ($p->{'id'} eq 'ollama' && $ollama_source eq 'cloud')
			? 'Ollama (ollama.com)'
			: $p->{'label'};
		my %row = (
			provider  => $p->{'id'},
			label     => $label,
			available => $m ? $m->{'available'} : undef,
			currency  => $m ? $m->{'currency'} : undef,
			note      => $m ? $m->{'note'} : 'no balance API',
		);
		$row{'plan'} = $m->{'plan'} if $m && defined $m->{'plan'};
		$row{'credit_usd'} = $m->{'credit_usd'} if $m && defined $m->{'credit_usd'};
		push @rows, \%row;
	}
	# Keep the rows this machine did not refresh (it may hold only some keys, or
	# none on a manual read), then fold the fresh ones into the history.
	my $rows = &ai_balance_rows_merge((ref $cur eq 'HASH' ? $cur->{'rows'} : undef), \@rows);
	my $history = &ai_balance_merge($cur, $rows, $now);
	# A provider whose balance could not be read this time keeps the last one we
	# did read, marked stale, so the panel shows a figure rather than "no balance
	# API". Done after the merge so the stale figure is never recorded as a new
	# sample at this instant.
	&ai_balance_fill_last_known($rows, $history);
	my $report = { at => $now, rows => $rows, history => $history };
	# The codebase-growth history lives in the same synced row. A balance read
	# must carry it through untouched, or the count would vanish every ten
	# minutes.
	$report->{'code'} = $cur->{'code'} if ref $cur->{'code'} eq 'HASH';
	$report->{'alibaba_credits'} = $cur->{'alibaba_credits'} if ref $cur->{'alibaba_credits'} eq 'HASH';
	$report->{'ollama_source'} = $ollama_stamp if length $ollama_stamp;
	# Update the one row in place and insert only when there is none, like
	# cache_set: an update is one atomic statement, so a crash leaves either the
	# old reading or the new one, never neither.
	my $found = eval { &subs::db_select_simple('ai_balance_reading', ['uuid'], { uuid => 'ai_balance_reading' }) };
	my $existing = $found ? $found->hashes->[0] : undef;
	my $data = encode_json($report);
	if ($existing && $existing->{'uuid'}) {
		&subs::db_update('ai_balance_reading', {
			data        => $data,
			timestamp   => $now,
			server_time => $now,
		}, { uuid => 'ai_balance_reading' });
	}
	else {
		&subs::db_insert('ai_balance_reading', {
			uuid        => 'ai_balance_reading',
			data        => $data,
			timestamp   => $now,
			server_time => $now,
		});
	}
	&ai_balance_push($now);
	return { at => $now, read => scalar @{$rows} };
}

# Do a reading, but only on the machine the house has elected as the balance
# reader, and no more often than every four minutes. The election is crew::elect
# (a job kind with a live window): if Crew is unavailable the eval yields undef
# and no machine reads, so a missing elector never fans the reads back out to
# every peer. A peer that is not the reader returns 0 without a network call.
sub ai_balance_refresh {
	# Publish an explicit Ollama-source choice onto the shared reading before
	# deciding who reads, so a choice made on a machine that is not the reader
	# still reaches it. The settings table syncs slowly; the reading does not, and
	# ai_ollama_balance_source follows what the reading carries.
	eval { &ai_balance_source_publish() };
	# Poll the Alibaba Token Plan Credits on the machine that holds the
	# signed-in browser profile. It skips itself elsewhere, so the elected
	# balance reader can be another machine and still chart the real balance.
	eval { &ai_alibaba_credits_poll(); };
	my $reader = eval { &crew::elect('ai.balance', live_ms => 8 * 60 * 1000) };
	return 0 unless defined $reader && $reader eq (&subs::ai_house_me() // '');
	my $cur = &ai_balance_report();
	return 0 if ($cur->{'at'} || 0) > 0 && (&subs::rightNow() - $cur->{'at'}) < 4 * 60 * 1000;
	&ai_balance_capture();
	# The same elected reader counts the tree, at most once an hour. The count is
	# a read of the checkout and never a provider call, so it can ride this turn
	# without another election; a failure is silent and leaves no point rather
	# than a zero.
	eval { &ai_code_refresh(); };
	return 1;
}

# The OpenCode Go allowance, read from its usage document: what is left of the
# five-hour (rolling), weekly and monthly meters and when each resets. The Console
# does not expose a money balance to an API key, so this is the only key-readable
# account state, and it is the time available rather than a sum. A window may
# state a percent used, or used/limit; either is enough. Returns a display note,
# or '' when the document names no meter. Pure, so a test pins the shape.
sub ai_balance_opencode_note {
	my ($doc, $now) = @_;
	return '' unless ref $doc eq 'HASH';
	$now = &subs::rightNow() unless defined $now;
	# Accept the usage object at the top, under data, or under usage, and the
	# local server's shape where the meters sit under go.
	my $usage = $doc;
	foreach my $path ( [ qw/data usage/ ], [ qw/usage/ ], [ qw/data go/ ], [ qw/go/ ] ) {
		my $cur = $doc;
		my $ok = 1;
		foreach my $k ( @{$path} ) {
			if (ref $cur eq 'HASH' && ref $cur->{$k} eq 'HASH') { $cur = $cur->{$k}; }
			else { $ok = 0; last; }
		}
		next unless $ok;
		next unless grep { ref $cur->{$_} eq 'HASH' } qw/rolling weekly monthly/;
		$usage = $cur;
		last;
	}
	# compact, so "resets in 2h 13m" reads the same at any window length
	my $span = sub {
		my ($ms) = @_;
		my $mins = int($ms / 60000 + 0.5);
		return 'under a minute' if $mins < 1;
		my $days = int($mins / 1440);
		my $hours = int(($mins % 1440) / 60);
		my $left = $mins % 60;
		return $days . 'd ' . $hours . 'h' if $days;
		return $hours . 'h ' . $left . 'm' if $hours;
		return $left . 'm';
	};
	my @parts;
	foreach my $meter ( [ rolling => '5h' ], [ weekly => 'week' ], [ monthly => 'month' ] ) {
		my ($key, $label) = @{$meter};
		my $w = $usage->{$key};
		next unless ref $w eq 'HASH';
		my $percent = $w->{'percent'};
		$percent = ($w->{'used'} / $w->{'limit'}) * 100
			if !defined $percent && defined $w->{'used'} && defined $w->{'limit'} && $w->{'limit'} > 0;
		next unless defined $percent && $percent =~ /^-?\d+(?:\.\d+)?$/;
		my $left = 100 - $percent;
		$left = 0 if $left < 0 || ($w->{'status'} || '') eq 'limited';
		$left = 100 if $left > 100;
		my $part = sprintf('%s %d%% left', $label, int($left + 0.5));
		# resetsAt is an ISO clock in the hosted API, milliseconds in the local one
		my $reset = $w->{'resetsAt'};
		my $reset_ms;
		if (defined $reset && !ref $reset && $reset =~ /^\d+$/) { $reset_ms = $reset + 0; }
		elsif (defined $reset && !ref $reset && length $reset) {
			my $secs = eval { str2time($reset) };
			$reset_ms = $secs * 1000 if defined $secs;
		}
		$part .= ' (resets in ' . $span->($reset_ms - $now) . ')'
			if defined $reset_ms && $reset_ms > $now;
		push @parts, $part;
	}
	return join(' · ', @parts);
}

# One point of the balance history, at a known time. Pure so a test can pin
# both the series and the clock. The drawn points carry a synthetic point at
# the window's left edge, interpolated from the last sample before it, so a
# 24h line starts where the window does instead of at its first sample.
# `change` is positive when the balance fell; `per_day` is the pace in money.
# How far back a window reaches. A calendar month is as many days as the month
# the reading falls in (November has thirty, December thirty-one), and a year is
# as long as its own calendar year, which is what the panel's Month and Year
# buttons promise.
sub ai_window_span_ms {
	my ($window, $now) = @_;
	$window = '1d' unless defined $window && $BALANCE_BUCKET_MS{$window};
	return $BALANCE_WINDOW_MS{$window} if $BALANCE_WINDOW_MS{$window};
	$now = &subs::rightNow() unless defined $now;
	my $t = localtime(int($now / 1000));
	return ($window eq '1y' ? 365 : 30) * 24 * 60 * 60 * 1000 unless ref $t;
	if ($window eq '1y') {
		my $days = &is_leap_year($t->year) ? 366 : 365;
		return $days * 24 * 60 * 60 * 1000;
	}
	my $days = &days_in_month($t->year, $t->mon);
	$days = 30 unless $days >= 28 && $days <= 31;
	return $days * 24 * 60 * 60 * 1000;
}

# How many bars a window draws: thirty two-minute bars for the hour, twenty-four
# hours for the day, seven days for the week, and the month's own day count.
sub ai_window_bucket_count {
	my ($window, $now) = @_;
	$window = '1d' unless defined $window && $BALANCE_BUCKET_MS{$window};
	return $BALANCE_BUCKET_COUNT{$window} if $BALANCE_BUCKET_COUNT{$window};
	$now = &subs::rightNow() unless defined $now;
	my $t = localtime(int($now / 1000));
	return 30 unless ref $t;
	my $days = &days_in_month($t->year, $t->mon);
	return ($days >= 28 && $days <= 31) ? $days : 30;
}

sub ai_balance_window {
	my ($points, $window, $now) = @_;
	$window = '1d' unless defined $window && $BALANCE_BUCKET_MS{$window};
	$now = &subs::rightNow() unless defined $now;
	my $span = &ai_window_span_ms($window, $now);
	# Start where the bars start, not at this instant minus the span: the two
	# drawings then cover exactly the same period and their totals agree.
	my $edges = &ai_balance_edges($window, $now);
	my $start = @{$edges} ? $edges->[0]->{'start'} : $now - $span;
	my @all = sort { $a->{'t'} <=> $b->{'t'} }
		grep { ref $_ eq 'HASH' && defined $_->{'t'} && defined $_->{'v'} && $_->{'t'} <= $now }
		@{ ref $points eq 'ARRAY' ? $points : [] };
	my @in = grep { $_->{'t'} >= $start } @all;
	my $window_data = { window => $window, span => $span, start => $start, now => $now, points => [] };
	return $window_data unless @in;
	my ($anchor) = reverse grep { $_->{'t'} < $start } @all;
	my @draw = @in;
	if ($anchor && $in[0]->{'t'} > $start) {
		my $dt = $in[0]->{'t'} - $anchor->{'t'};
		my $v = $anchor->{'v'};
		$v += ($in[0]->{'v'} - $anchor->{'v'}) * (($start - $anchor->{'t'}) / $dt) if $dt > 0;
		unshift @draw, { t => $start, v => $v };
	}
	my $first = $draw[0];
	my $last = $draw[-1];
	my $hours = ($last->{'t'} - $first->{'t'}) / 3600000;
	my $change = $first->{'v'} - $last->{'v'};
	# Consumption is the sum of the falls between consecutive samples, with
	# every rise clamped to zero. A top-up is a rise: it is money put in, not a
	# negative burn, so it must not read as "rise" and must not cancel the
	# spending either side of it. Keeping the elapsed hours across the whole
	# window means a window with a top-up reports the same drop rate as the
	# same window without one. The epsilon absorbs a provider's rounding - a
	# balance re-read a millionth of a unit lower is not a spend.
	my $epsilon = 0.000001;
	my $consumption = 0;
	for my $i ( 1 .. $#draw ) {
		my $fall = $draw[$i - 1]->{'v'} - $draw[$i]->{'v'};
		$consumption += $fall if $fall > $epsilon;
	}
	# A top-up is money put in, not a fall, and it is worth naming wherever it
	# happened in the window: a balance that jumps and then falls again reads as
	# an accident otherwise. The newest few are enough.
	my @topups;
	my $label_format = ($window eq '1w' || $window eq '1m') ? '%Y-%m-%d %H:%M' : '%H:%M';
	for my $i ( 1 .. $#draw ) {
		my $rise = $draw[$i]->{'v'} - $draw[$i - 1]->{'v'};
		next unless $rise > $epsilon;
		my $t = localtime($draw[$i]->{'t'} / 1000);
		push @topups, { t => $draw[$i]->{'t'}, amount => $rise, label => (ref $t ? $t->strftime($label_format) : '') };
	}
	@topups = reverse @topups;
	splice(@topups, 4) if @topups > 4;
	$window_data->{'topups'} = \@topups;
	my $per_hour = $hours > 0 ? $consumption / $hours : undef;
	my $per_day = defined $per_hour ? $per_hour * 24 : undef;
	$window_data->{'points'} = \@draw;
	$window_data->{'first'} = $first;
	$window_data->{'last'} = $last;
	$window_data->{'hours'} = $hours;
	$window_data->{'change'} = $change;
	$window_data->{'consumption'} = $consumption;
	$window_data->{'per_hour'} = $per_hour;
	$window_data->{'per_day'} = $per_day;
	# Runway: what is left now over what is burning. Undefined when nothing is
	# falling - a balance that holds steady never runs out - and absent for a
	# balance already spent, because there is no time left to report.
	my $balance = $last->{'v'};
	my $runway_hours = (defined $per_hour && $per_hour > 0 && $balance > 0) ? $balance / $per_hour : undef;
	$window_data->{'balance'} = $balance;
	$window_data->{'runway_hours'} = $runway_hours;
	$window_data->{'runway_days'} = defined $runway_hours ? $runway_hours / 24 : undef;
	# When that runway reaches zero, on the clock the chart is drawn in, so the
	# line can say the date as well as the span. The run is measured from the last
	# real reading, not from an assumed zero at this instant.
	$window_data->{'zero_at'} = defined $runway_hours ? $last->{'t'} + $runway_hours * 3600000 : undef;
	# What that burn costs over the usual spans, in the chart's own currency.
	$window_data->{'expense_day'} = $per_day;
	$window_data->{'expense_week'} = defined $per_day ? $per_day * 7 : undef;
	$window_data->{'expense_month'} = defined $per_day ? $per_day * 30 : undef;
	return $window_data;
}

# The midnight that starts the local day a reading falls in, in epoch ms. The
# date is read from the local clock and the midnight rebuilt from it, so a
# daylight-saving change since midnight cannot shift the answer by an hour.
sub ai_local_midnight_ms {
	my ($ms) = @_;
	$ms = &subs::rightNow() unless defined $ms && $ms =~ /^-?\d+$/;
	my $t = localtime(int($ms / 1000));
	return int($ms) unless ref $t;
	my $epoch = POSIX::mktime(0, 0, 0, $t->mday, $t->mon - 1, $t->year - 1900);
	return (defined $epoch && $epoch >= 0) ? $epoch * 1000 : int($ms);
}

# Where each bar of a window starts and ends, in this machine's own clock. A
# bar is one whole unit of the clock - two minutes, an hour, a day, a month - so
# its label reads on the clock and the ledger's minute keys line up with it.
# Days are taken from local midnights, and months from the first of each month,
# rather than by subtracting fixed spans, so a clock change or a short month
# cannot slide a bar by an hour or a day.
sub ai_balance_edges {
	my ($window, $now) = @_;
	$window = '1d' unless defined $window && $BALANCE_BUCKET_MS{$window};
	$now = &subs::rightNow() unless defined $now;
	my $bucket = $BALANCE_BUCKET_MS{$window};
	my $count = &ai_window_bucket_count($window, $now);
	my $granularity = $BALANCE_GRANULARITY{$window};
	my $t = localtime(int($now / 1000));
	return [] unless ref $t;
	my @edges;
	if ($granularity eq 'day') {
		# Walk the calendar back one date at a time: mktime normalises an
		# out-of-range day, so a clock change inside the span cannot skip or
		# repeat a midnight the way subtracting 86 400 000ms would. Build the
		# midnights first and make each bar end where the next begins.
		my @starts;
		for my $i ( 0 .. $count - 1 ) {
			my $epoch = POSIX::mktime(0, 0, 0, $t->mday - ($count - 1 - $i), $t->mon - 1, $t->year - 1900);
			push @starts, (defined $epoch && $epoch >= 0) ? $epoch * 1000 : &ai_local_midnight_ms($now);
		}
		push @starts, &ai_local_midnight_ms($starts[-1] + 36 * 3600000);
		for my $i ( 0 .. $count - 1 ) {
			my $lt = localtime($starts[$i] / 1000);
			my $key = $lt->strftime('%Y-%m-%d');
			push @edges, { start => $starts[$i], end => $starts[ $i + 1 ], key => $key, label => $key };
		}
		return \@edges;
	}
	if ($granularity eq 'month') {
		# Walk the calendar back one month at a time; mktime normalises an
		# out-of-range month, so each bar begins at a local midnight on the
		# first of a month and ends where the next one begins.
		my @starts;
		for my $i ( 0 .. $count - 1 ) {
			my $epoch = POSIX::mktime(0, 0, 0, 1, ($t->mon - 1) - ($count - 1 - $i), $t->year - 1900);
			push @starts, (defined $epoch && $epoch >= 0) ? $epoch * 1000 : &ai_local_midnight_ms($now);
		}
		my $next = POSIX::mktime(0, 0, 0, 1, $t->mon, $t->year - 1900);
		push @starts, (defined $next && $next >= 0) ? $next * 1000 : &ai_local_midnight_ms($starts[-1] + 32 * 86400000);
		for my $i ( 0 .. $count - 1 ) {
			my $lt = localtime($starts[$i] / 1000);
			push @edges, {
				start => $starts[$i],
				end   => $starts[ $i + 1 ],
				key   => $lt->strftime('%Y-%m'),
				label => $lt->strftime('%b %Y'),
			};
		}
		return \@edges;
	}
	# two minutes and an hour sit on whole clock units, so the local minute
	# (or the hour top) is where the last bar starts
	my $base = $granularity eq '2m'
		? $t->epoch - (($t->min % 2) * 60 + $t->sec)
		: $t->epoch - ($t->min * 60 + $t->sec);
	$base *= 1000;
	for my $i ( 0 .. $count - 1 ) {
		my $start = $base - ($count - 1 - $i) * $bucket;
		my $lt = localtime($start / 1000);
		push @edges, {
			start => $start,
			end   => $start + $bucket,
			key   => ($granularity eq '2m' ? $lt->strftime('%Y-%m-%d %H:%M') : $lt->strftime('%Y-%m-%d %H')),
			label => ($granularity eq '2m' ? $lt->strftime('%H:%M') : $lt->strftime('%H:00')),
		};
	}
	return \@edges;
}

# The bars for one window: what each clock unit spent and what traffic used it.
# Money is only the falls, exactly as in ai_balance_window. A fall between two
# readings that sit within one bar (or close enough to be the reader's own
# cadence) is spread across the bars it covers in proportion to time, so a short
# ten-minute fall is not dumped whole into whichever bar held its second reading.
# A fall across a longer gap has no reading to place it: it is booked to the bar
# that holds the later reading rather than divided evenly over hours no one was
# watching, which would invent an identical cost for each of them. The tokens
# are the ledger's own count for the same clock unit. `$ledger_since` is when
# the ledger starts (epoch ms); a bar before it is untracked rather than a
# genuine zero.
sub ai_balance_buckets {
	my ($points, $window, $now, $spend, $ledger_since) = @_;
	$window = '1d' unless defined $window && $BALANCE_BUCKET_MS{$window};
	$now = &subs::rightNow() unless defined $now;
	my $edges = &ai_balance_edges($window, $now);
	my @buckets = map {
		{
			start => $_->{'start'}, end => $_->{'end'}, key => $_->{'key'}, label => $_->{'label'},
			spend => 0, tokens => 0, calls => 0, models => {}, share => 0,
			tracked => 0, top_model => '', models_text => '',
		}
	} @{$edges};
	my $first = @buckets ? $buckets[0]{'start'} : 0;
	my @all = sort { $a->{'t'} <=> $b->{'t'} }
		grep { ref $_ eq 'HASH' && defined $_->{'t'} && defined $_->{'v'} && $_->{'t'} <= $now }
		@{ ref $points eq 'ARRAY' ? $points : [] };
	my @in = grep { $_->{'t'} >= $first } @all;
	my @draw = @in;
	if (@in) {
		my ($anchor) = reverse grep { $_->{'t'} < $first } @all;
		if ($anchor && $in[0]->{'t'} > $first) {
			my $dt = $in[0]->{'t'} - $anchor->{'t'};
			my $v = $anchor->{'v'};
			$v += ($in[0]->{'v'} - $anchor->{'v'}) * (($first - $anchor->{'t'}) / $dt) if $dt > 0;
			unshift @draw, { t => $first, v => $v };
		}
	}
	my $epsilon = 0.000001;
	# A fall may be spread over the bars it covers only while the readings are
	# close enough to place it: no further apart than one bar plus the reader's
	# cadence, which is what a thinned hourly history leaves between its points.
	my $bucket_ms = $BALANCE_BUCKET_MS{$window};
	my $spread_limit = $bucket_ms + $BALANCE_SAMPLE_GAP_MS;
	for my $i ( 1 .. $#draw ) {
		my $fall = $draw[ $i - 1 ]{'v'} - $draw[$i]{'v'};
		next unless $fall > $epsilon;
		my ($t0, $t1) = ($draw[ $i - 1 ]{'t'}, $draw[$i]{'t'});
		next unless $t1 > $t0;
		my $span = $t1 - $t0;
		unless ($span <= $spread_limit) {
			# Book the unread fall where it was seen: the bar ending at the later
			# reading (a reading on a boundary belongs to the bar it closes). The
			# hours in between stay at zero instead of inventing an equal share.
			my ($seen) = grep { $_->{'start'} < $t1 && $t1 <= $_->{'end'} } @buckets;
			$seen ||= $buckets[-1] if @buckets && $t1 > $buckets[-1]{'end'};
			$seen ||= $buckets[0] if @buckets;
			$seen->{'spend'} += $fall if $seen;
			next;
		}
		foreach my $bucket ( @buckets ) {
			my $lo = $t0 > $bucket->{'start'} ? $t0 : $bucket->{'start'};
			my $hi = $t1 < $bucket->{'end'} ? $t1 : $bucket->{'end'};
			next unless $hi > $lo;
			$bucket->{'spend'} += $fall * (($hi - $lo) / $span);
		}
	}
	my $tokens = 0;
	my %attached;
	foreach my $bucket ( @buckets ) {
		$bucket->{'tracked'} = (defined $ledger_since && $ledger_since =~ /^\d+$/ && $bucket->{'end'} > $ledger_since) ? 1 : 0;
		next unless ref $spend eq 'HASH';
		# A clock change repeats a wall-clock hour (01:00 runs twice on a
		# fall-back night); the ledger keys on that wall clock, so only the
		# first bar of the pair banks the hour rather than counting it twice.
		next if $attached{ $bucket->{'key'} }++;
		my $slot = $spend->{ $bucket->{'key'} };
		next unless ref $slot eq 'HASH';
		$bucket->{'tokens'} = $slot->{'tokens'} || 0;
		$bucket->{'calls'}  = $slot->{'calls'}  || 0;
		$bucket->{'models'} = $slot->{'models'} || {};
		$tokens += $bucket->{'tokens'};
	}
	foreach my $bucket ( @buckets ) {
		my @names = sort { $bucket->{'models'}->{$b} <=> $bucket->{'models'}->{$a} } grep { length $_ } keys %{ $bucket->{'models'} };
		$bucket->{'top_model'} = @names ? $names[0] : '';
		$bucket->{'models_text'} = (@names > 1)
			? join(' · ', map { $_ . ' ' . $bucket->{'models'}->{$_} } @names[ 0 .. ($#names > 2 ? 2 : $#names) ])
			: '';
	}
	my ($total, $max, $peak) = (0, 0, undef);
	$total += $_->{'spend'} for @buckets;
	foreach my $bucket ( @buckets ) {
		$bucket->{'share'} = $total > 0 ? ($bucket->{'spend'} / $total) * 100 : 0;
		if ($bucket->{'spend'} > $max) { $max = $bucket->{'spend'}; $peak = $bucket; }
	}
	return {
		window => $window,
		bucket_ms => $BALANCE_BUCKET_MS{$window},
		granularity => $BALANCE_GRANULARITY{$window},
		count => scalar @buckets,
		start => $first,
		end => (@buckets ? $buckets[-1]{'end'} : 0),
		now => $now,
		buckets => \@buckets,
		samples => scalar @in,
		total => $total,
		max => $max,
		peak => $peak,
		tokens => $tokens,
		ledger_since => $ledger_since,
	};
}

# How much of a provider's fall the JawnOS ledger does not explain. Every
# consecutive pair of balance readings is one interval: the fall between them is
# the money that left the account, and the ledger's tokens in the same interval
# say whether the house caused it. A fall with no JawnOS tokens beside it is
# outside the house - another tool, another device, a subscription renewal - and
# is reported as external. A fall with any tokens is credited to JawnOS whole:
# the ledger cannot split a mixed interval, and under-claiming external spend is
# the safer error. A rise is a top-up, not a negative fall, so it is ignored.
# `$tokens_by_minute` is a hash from the ledger's local minute key
# ('YYYY-MM-DD HH:MM') to the tokens banked in that minute. Pure, so a test can
# pin the arithmetic without a provider call or a database.
sub ai_balance_external {
	my ($points, $tokens_by_minute) = @_;
	my @p = sort { $a->{'t'} <=> $b->{'t'} }
		grep { ref $_ eq 'HASH' && defined $_->{'t'} && defined $_->{'v'} }
		@{ ref $points eq 'ARRAY' ? $points : [] };
	my $rows = ref $tokens_by_minute eq 'HASH' ? $tokens_by_minute : {};
	my ($external, $tokens_total) = (0, 0);
	my @intervals;
	for my $i ( 1 .. $#p ) {
		my ($t0, $v0) = ($p[ $i - 1 ]{'t'}, $p[ $i - 1 ]{'v'});
		my ($t1, $v1) = ($p[$i]{'t'}, $p[$i]{'v'});
		my $fall = $v0 - $v1;
		$fall = 0 if $fall < 0;    # a rise is a top-up, not a spend
		my $k0 = &subs::ai_spend_minute_key($t0);
		my $k1 = &subs::ai_spend_minute_key($t1);
		my $tokens = 0;
		foreach my $k ( keys %{$rows} ) {
			next unless defined $k && length $k;
			# Tokens after the earlier reading and up to the later one are what
			# caused the fall. Consecutive intervals then share no minute. When
			# both readings sit in one minute, that minute's tokens are the only
			# candidates the ledger could offer.
			my $inside = ($k0 eq $k1) ? ($k eq $k0) : ($k gt $k0 && $k le $k1);
			$tokens += $rows->{$k} || 0 if $inside;
		}
		$tokens_total += $tokens;
		my $out = $tokens > 0 ? 0 : $fall;
		$external += $out;
		push @intervals, {
			from => $t0, to => $t1, fall => $fall, tokens => $tokens, external => $out,
		};
	}
	return { external => $external, intervals => \@intervals, tokens => $tokens_total };
}

# The same inference at day resolution, for a year-long window served by the day
# rollup: the rollup keeps no minute, so an interval's tokens are the whole days
# it touches. A day with no tokens beside a fall is external, and any token
# still credits the whole interval to JawnOS - the same conservative rule the
# minute version uses. `$tokens_by_day` is a hash from 'YYYY-MM-DD' to tokens.
# Pure, so a test can pin it without a provider call or a database.
sub ai_balance_external_daily {
	my ($points, $tokens_by_day) = @_;
	my @p = sort { $a->{'t'} <=> $b->{'t'} }
		grep { ref $_ eq 'HASH' && defined $_->{'t'} && defined $_->{'v'} }
		@{ ref $points eq 'ARRAY' ? $points : [] };
	my $rows = ref $tokens_by_day eq 'HASH' ? $tokens_by_day : {};
	my ($external, $tokens_total) = (0, 0);
	my @intervals;
	for my $i ( 1 .. $#p ) {
		my ($t0, $v0) = ($p[ $i - 1 ]{'t'}, $p[ $i - 1 ]{'v'});
		my ($t1, $v1) = ($p[$i]{'t'}, $p[$i]{'v'});
		my $fall = $v0 - $v1;
		$fall = 0 if $fall < 0;
		my $d0 = substr(&subs::ai_spend_minute_key($t0), 0, 10);
		my $d1 = substr(&subs::ai_spend_minute_key($t1), 0, 10);
		my $tokens = 0;
		foreach my $day ( keys %{$rows} ) {
			next unless defined $day && length $day;
			my $inside = ($d0 eq $d1) ? ($day eq $d0) : ($day ge $d0 && $day le $d1);
			$tokens += $rows->{$day} || 0 if $inside;
		}
		$tokens_total += $tokens;
		my $out = $tokens > 0 ? 0 : $fall;
		$external += $out;
		push @intervals, {
			from => $t0, to => $t1, fall => $fall, tokens => $tokens, external => $out,
		};
	}
	return { external => $external, intervals => \@intervals, tokens => $tokens_total };
}

# The line under the pace that says how long the agents were actually in use,
# and what an hour of that cost. The time is a duration and never changes with
# the currency; the money carries its own base figure so the picker converts it
# in place. Empty when the ledger has no sessions in the window.
sub ai_balance_active_html {
	my ($wd, $currency) = @_;
	return '' unless ref $wd eq 'HASH' && ($wd->{'active_ms'} || 0) > 0;
	$currency = '' unless defined $currency;
	my $span = &ai_balance_span_label($wd->{'active_ms'} / 3600000);
	my $template = &subs::ui('{0} in use · {1} sessions');
	my $sessions = $wd->{'sessions'} || 0;
	my $text = $template;
	$text =~ s/\{0\}/$span/;
	$text =~ s/\{1\}/$sessions/;
	my $html = '<p class="cfg-note balance_active"><span class="balance_active_time">' . xml_escape($text) . '</span>';
	if (defined $wd->{'per_active_hour'} && $wd->{'per_active_hour'} > 0.005) {
		my $hour_template = &subs::ui('{0} per hour in use');
		my $hour_text = ' · ' . $hour_template;
		$hour_text =~ s/\{0\}/&currency_money($wd->{'per_active_hour'}) . ' ' . $currency/e;
		$html .= '<span class="balance_active_rate" data-base-per-hour="' . sprintf('%.6f', $wd->{'per_active_hour'}) . '" data-template="' . xml_escape($hour_template) . '">' . xml_escape($hour_text) . '</span>';
	}
	if (defined $wd->{'tokens_per_hour'} && $wd->{'tokens_per_hour'} > 0) {
		my $tokens_template = &subs::ui('{0} tokens per hour in use');
		my $tokens_text = ' · ' . $tokens_template;
		$tokens_text =~ s/\{0\}/sprintf('%.0f', $wd->{'tokens_per_hour'})/e;
		$html .= '<span class="balance_active_tokens">' . xml_escape($tokens_text) . '</span>';
	}
	return $html . '</p>';
}

# Who spent the window, with each app's share, time in use and money. The money
# is the account's own fall split by that app's tokens, so the role figures add
# up to the provider's; each carries its base amount so the picker can convert
# it without a rebuild. Empty when the window has no roles.
sub ai_balance_roles_html {
	my ($wd, $currency) = @_;
	return '' unless ref $wd eq 'HASH' && ref $wd->{'roles'} eq 'ARRAY' && @{ $wd->{'roles'} };
	$currency = '' unless defined $currency;
	my @chunks;
	foreach my $role ( @{ $wd->{'roles'} } ) {
		my $label = ($role->{'label'} // '') . ' ' . sprintf('%.0f%%', $role->{'share'} || 0);
		$label .= ' · ' . &ai_balance_span_label($role->{'active_ms'} / 3600000) if ($role->{'active_ms'} || 0) > 0;
		if (defined $role->{'cost'} && $role->{'cost'} > 0.000001) {
			my $per_hour = (defined $role->{'per_active_hour'} && $role->{'per_active_hour'} > 0) ? $role->{'per_active_hour'} : undef;
			my $template = $label . ' · {0}';
			my $text = $template;
			$text =~ s/\{0\}/&currency_money($role->{'cost'}) . ' ' . $currency/e;
			if (defined $per_hour) {
				$template .= ' ({1}/h)';
				$text .= ' (' . &currency_money($per_hour) . ' ' . $currency . '/h)';
			}
			push @chunks, '<span class="balance_role_money" data-base-cost="' . sprintf('%.6f', $role->{'cost'}) . '" data-base-per-hour="' . (defined $per_hour ? sprintf('%.6f', $per_hour) : '') . '" data-template="' . xml_escape($template) . '">' . xml_escape($text) . '</span>';
		}
		else {
			push @chunks, '<span class="balance_role">' . xml_escape($label) . '</span>';
		}
	}
	my $line = &subs::lang('configure.spend_by_role', '<span class="balance_role_list">' . join(' · ', @chunks) . '</span>');
	return '<p class="cfg-note balance_roles">' . $line . '</p>';
}

# One bar per bucket, relative to the busiest, on the panel's accent. Heights
# are shares of `max` rather than money, so a currency change never redraws the
# drawing; the amount is built into the line under it, where the picker's rate
# applies. Each bar carries what its line needs, and a transparent full-height
# column over it takes the click - a day bar is a few pixels wide on a phone,
# and a bucket that spent nothing still has tokens worth reading.
sub ai_balance_bars {
	my ($bars, $width, $height, $templates) = @_;
	$width ||= 320;
	$height ||= 48;
	my $buckets = (ref $bars eq 'HASH' && ref $bars->{'buckets'} eq 'ARRAY') ? $bars->{'buckets'} : [];
	my $count = scalar @{$buckets};
	return '' unless $count;
	my $max = (ref $bars eq 'HASH') ? ($bars->{'max'} || 0) : 0;
	my $peak = (ref $bars eq 'HASH' && ref $bars->{'peak'} eq 'HASH') ? $bars->{'peak'} : undef;
	my $top = 3;
	my $bottom = $height - 1;
	my $plot = $width / $count;
	my $gap = $plot > 6 ? 1.5 : 0.5;
	my (@rects, @hits);
	for my $i ( 0 .. $count - 1 ) {
		my $bucket = $buckets->[$i];
		my $spend = $bucket->{'spend'} || 0;
		my $h = ($max > 0 && $spend > 0) ? ($spend / $max) * ($bottom - $top) : 0;
		$h = 0.8 if $spend > 0 && $h < 0.8;
		my $x = $i * $plot + $gap / 2;
		my $w = $plot - $gap;
		my $y = $bottom - $h;
		my $key = xml_escape($bucket->{'key'} // '');
		my $class = ($peak && $peak eq $bucket) ? ' class="peak"' : '';
		push @rects, sprintf(
			'<rect%s data-bk="%s" data-label="%s" data-amt="%.6f" data-share="%.1f%%" data-tokens="%d" data-calls="%d" data-model="%s" data-models="%s" data-tracked="%d" x="%.2f" y="%.2f" width="%.2f" height="%.2f" rx="%.2f"/>',
			$class, $key, xml_escape($bucket->{'label'} // ''), $spend, ($bucket->{'share'} || 0),
			($bucket->{'tokens'} || 0), ($bucket->{'calls'} || 0),
			xml_escape($bucket->{'top_model'} // ''), xml_escape($bucket->{'models_text'} // ''), ($bucket->{'tracked'} ? 1 : 0),
			$x, $y, $w, $h, ($w < 3 ? 0 : 1)
		);
		push @hits, sprintf('<rect class="hit" data-bk="%s" x="%.2f" y="0" width="%.2f" height="%d" fill="transparent"/>', $key, $x, $w, $height);
	}
	my $attrs = '';
	if (ref $templates eq 'HASH') {
		my @map = (
			[ 'detail',    'data-detail-template' ],
			[ 'untracked', 'data-untracked-template' ],
			[ 'model',     'data-model-template' ],
			[ 'models',    'data-models-template' ],
		);
		foreach my $pair ( @map ) {
			next unless defined $templates->{ $pair->[0] };
			$attrs .= ' ' . $pair->[1] . '="' . xml_escape($templates->{ $pair->[0] }) . '"';
		}
	}
	my $base = sprintf('<line x1="0" y1="%.1f" x2="%d" y2="%.1f" stroke="currentColor" stroke-opacity="0.18" stroke-width="1" vector-effect="non-scaling-stroke"/>', $bottom, $width, $bottom);
	return '<svg class="balance_bars"' . $attrs . ' viewBox="0 0 ' . $width . ' ' . $height . '" preserveAspectRatio="none" aria-hidden="true">'
		. $base . join('', @rects, @hits) . '</svg>';
}

# A line for one provider over one window. currentColor means it follows the
# theme, and a flat balance gets a little headroom so it does not sit on the
# floor. Only the caller's numbers reach the markup.
sub ai_balance_sparkline {
	my ($points, $start, $now, $width, $height) = @_;
	$width ||= 320;
	$height ||= 80;
	my @p = grep { ref $_ eq 'HASH' && defined $_->{'t'} && defined $_->{'v'} } @{ ref $points eq 'ARRAY' ? $points : [] };
	return '' unless @p;
	my $span = ($now // 0) - ($start // 0);
	$span = 1 if $span <= 0;
	my ($min, $max) = ($p[0]->{'v'}, $p[0]->{'v'});
	foreach my $pt ( @p ) {
		$min = $pt->{'v'} if $pt->{'v'} < $min;
		$max = $pt->{'v'} if $pt->{'v'} > $max;
	}
	my $pad = ($max - $min) * 0.12;
	$pad = 0.01 unless $pad > 0;
	$min -= $pad;
	$max += $pad;
	my $top = 6;
	my $bottom = $height - 6;
	my $range = $max - $min;
	$range = 1 unless $range > 0;
	# A few pixels of inset keep the end dot and its stroke off the edge.
	my $inset = 3;
	my $plot = $width - 2 * $inset;
	my @xy;
	foreach my $pt ( @p ) {
		my $x = $inset + (($pt->{'t'} - $start) / $span) * $plot;
		$x = $inset if $x < $inset;
		$x = $width - $inset if $x > $width - $inset;
		my $y = $bottom - (($pt->{'v'} - $min) / $range) * ($bottom - $top);
		push @xy, sprintf('%.1f,%.1f', $x, $y);
	}
	my ($fx) = split /,/, $xy[0];
	my ($lx, $ly) = split /,/, $xy[-1];
	my $area = 'M ' . join(' L ', @xy) . sprintf(' L %s,%.1f L %s,%.1f Z', $lx, $bottom, $fx, $bottom);
	my $grid = '';
	foreach my $f ( 0.25, 0.5, 0.75 ) {
		my $y = $top + ($bottom - $top) * $f;
		$grid .= sprintf('<line x1="0" y1="%.1f" x2="%d" y2="%.1f" stroke="currentColor" stroke-opacity="0.10" stroke-width="1" vector-effect="non-scaling-stroke"/>', $y, $width, $y);
	}
	return '<svg class="balance_spark" viewBox="0 0 ' . $width . ' ' . $height . '" preserveAspectRatio="none" aria-hidden="true">'
		. $grid
		. '<path d="' . $area . '" fill="currentColor" fill-opacity="0.12" stroke="none"/>'
		. '<polyline points="' . join(' ', @xy) . '" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linejoin="round" stroke-linecap="round" vector-effect="non-scaling-stroke"/>'
		. '<circle cx="' . $lx . '" cy="' . $ly . '" r="2.2" fill="currentColor"/>'
		. '</svg>';
}

# One period's end. Offset 0 is the window ending now; -1 the one before it;
# +1 the first period after now, which the chart draws as a projection rather
# than a reading.
sub ai_balance_period_end {
	my ($window, $offset, $now) = @_;
	$now = &subs::rightNow() unless defined $now;
	$offset = 0 unless defined $offset && $offset =~ /^-?\d+$/;
	return $now + ($offset + 0) * &ai_window_span_ms($window, $now);
}

# The burn rate a projection should use: this window's own rate where it has
# one, otherwise the next wider window that does. A quiet hour should not turn
# a future day into a flat line when the day itself is still spending.
sub ai_balance_projection_rate {
	my ($lines, $window) = @_;
	my @order = ($window);
	push @order, grep { $_ ne $window } qw(1d 1w 1m 1y 1h);
	foreach my $w ( @order ) {
		next unless ref $lines->{$w} eq 'HASH';
		my $rate = $lines->{$w}->{'per_hour'};
		return $rate if defined $rate && $rate > 0;
	}
	return undef;
}

# A future period drawn from the last real balance and a historical rate. No
# sample can exist yet, so the line is a runway: it starts where the balance
# would be at the period's edge and stops at zero. `$start` and `$end` are that
# period's own edges, and `$now` is the last instant a real reading can hold.
sub ai_balance_projection {
	my ($points, $window, $start, $end, $rate, $now) = @_;
	$window = '1d' unless defined $window && $BALANCE_BUCKET_MS{$window};
	$now = &subs::rightNow() unless defined $now;
	$rate = 0 unless defined $rate && $rate > 0;
	my @all = sort { $a->{'t'} <=> $b->{'t'} }
		grep { ref $_ eq 'HASH' && defined $_->{'t'} && defined $_->{'v'} && $_->{'t'} <= $now }
		@{ ref $points eq 'ARRAY' ? $points : [] };
	my $last = @all ? $all[-1] : undef;
	my $span = $end - $start;
	$span = 1 unless $span > 0;
	my $span_h = $span / 3600000;
	my $balance_now = $last ? $last->{'v'} : undef;
	# carried forward from now to the period's own edge at the historical rate
	my $balance = defined $balance_now ? $balance_now - $rate * (($start - $now) / 3600000) : undef;
	$balance = 0 if defined $balance && $balance < 0;
	my @draw;
	if (defined $balance) {
		my $steps = 60;
		for my $i ( 0 .. $steps ) {
			my $t = $start + ($span * $i / $steps);
			my $v = $balance - $rate * (($t - $start) / 3600000);
			$v = 0 if $v < 0;
			push @draw, { t => $t, v => $v };
		}
	}
	my $consumption = $rate * $span_h;
	my $runway_hours = ($rate > 0 && defined $balance) ? $balance / $rate : undef;
	return {
		window => $window, span => $span, start => $start, now => $end,
		points => \@draw, first => $draw[0], last => $draw[-1],
		hours => $span_h, change => $consumption, consumption => $consumption,
		per_hour => ($rate > 0 ? $rate : undef),
		per_day => ($rate > 0 ? $rate * 24 : undef),
		balance => $balance,
		runway_hours => $runway_hours,
		runway_days => (defined $runway_hours ? $runway_hours / 24 : undef),
		expense_day => ($rate > 0 ? $rate * 24 : undef),
		expense_week => ($rate > 0 ? $rate * 168 : undef),
		expense_month => ($rate > 0 ? $rate * 24 * 30 : undef),
		topups => [], projected => 1,
		zero_at => (defined $runway_hours ? $start + $runway_hours * 3600000 : undef),
	};
}

# What the nav line above the chart says. Offset 0 is now; a past or future
# offset names the span it drew, and a future one says it is a projection.
sub ai_balance_period_label {
	my ($window, $offset, $start, $end) = @_;
	$offset = 0 unless defined $offset && $offset =~ /^-?\d+$/;
	$offset += 0;
	return &subs::ui('Now') if $offset == 0;
	my $format = ($window eq '1y') ? '%b %Y'
		: (($window eq '1w' || $window eq '1m') ? '%b %d' : '%b %d %H:%M');
	my $t0 = localtime(int(($start || 0) / 1000));
	my $t1 = localtime(int(($end || 0) / 1000));
	my $text = (ref $t0 ? $t0->strftime($format) : '') . ' – ' . (ref $t1 ? $t1->strftime($format) : '');
	return ($offset > 0 ? &subs::ui('Projected') . ' · ' : '') . $text;
}

# A minute key for the ledger's SQL, from an epoch ms instant in this machine's
# own clock, because the ledger's `minute` column is local wall-clock time.
sub ai_minute_key {
	my ($ms) = @_;
	my $t = localtime(int(($ms || 0) / 1000));
	return ref $t ? $t->strftime('%Y-%m-%d %H:%M') : '';
}

# The Sys panel's chart, assembled from the cached read. No provider call and no
# database write happen here: the route has already loaded the same report, and
# the only read is the spend ledger that puts tokens beside an hour's fall. The
# balances and the pace are shown in the house's reporting currency, converted
# at the rate snapshot the rest of the app uses; a provider whose rate is not
# loaded keeps its own currency rather than a wrong number.
#
# `$offset` steps away from now: a negative one draws an earlier period from the
# stored samples, and a positive one projects the runway forward. Both read the
# same ledger, bounded to the period drawn, so a past window is not filled with
# traffic spent after it.
sub ai_balance_chart {
	my ($report, $now, $offset) = @_;
	$report = &ai_balance_report() unless ref $report eq 'HASH';
	$now = &subs::rightNow() unless defined $now;
	$offset = 0 unless defined $offset && $offset =~ /^-?\d+$/;
	$offset += 0;
	my $history = (ref $report->{'history'} eq 'HASH') ? $report->{'history'} : {};
	my $base = &crypto_report_currency();
	# The spend ledger, read once per window for every provider at once. Its keys
	# are the same local clock units the bars use, and the earliest row is what
	# tells a bar before the ledger began apart from a bar that spent nothing. A
	# provider nobody has called yet is simply absent. A future period has no
	# ledger rows to ask for. The year reads the long-lived day rollup instead of
	# a year of per-call rows, which is far too many to group on every chart.
	my $ledger_since = &ai_spend_since();
	my $daily_since = &ai_spend_daily_since();
	my (%spend_by_window, %roles_by_window, %sessions_by_window, %days_by_window);
	foreach my $window ( @BALANCE_WINDOWS ) {
		if ($offset > 0) {
			$spend_by_window{$window} = {};
			$roles_by_window{$window} = {};
			$sessions_by_window{$window} = {};
			$days_by_window{$window} = {};
			next;
		}
		my $end = &ai_balance_period_end($window, $offset, $now);
		my $edges = &ai_balance_edges($window, $end);
		if ($window eq '1y') {
			my $since_day = @{$edges} ? substr(&ai_minute_key($edges->[0]{'start'}), 0, 10) : '';
			my $until_day = substr(&ai_minute_key($end), 0, 10);
			$spend_by_window{$window} = &ai_spend_daily_buckets('month', $since_day, $until_day);
			$days_by_window{$window} = &ai_spend_daily_buckets('day', $since_day, $until_day);
			$roles_by_window{$window} = &ai_spend_daily_roles($since_day, $until_day);
			# The rollup has no minute, so it cannot say how long the agents were
			# in use; that line is left out of the year rather than guessed.
			$sessions_by_window{$window} = {};
			next;
		}
		my $since_key = @{$edges} ? $edges->[0]->{'key'} : '';
		my $until_key = @{$edges} ? &ai_minute_key($edges->[-1]->{'end'}) : '';
		$spend_by_window{$window} = &ai_spend_buckets($BALANCE_GRANULARITY{$window}, $since_key, $until_key);
		$roles_by_window{$window} = &ai_spend_roles($since_key, $until_key);
		$sessions_by_window{$window} = &ai_spend_sessions($since_key, undef, $until_key);
	}
	# Everything the house spent in tokens, whichever account served it. A
	# balance can fall with no token count beside it - the traffic went to a
	# local or a peer's model, or came from a machine that has not recorded it
	# yet - and this is what tells a person the tokens were spent somewhere.
	my %house_tokens;
	foreach my $window ( @BALANCE_WINDOWS ) {
		my $sum = 0;
		foreach my $provider ( keys %{ $spend_by_window{$window} || {} } ) {
			foreach my $slot ( values %{ $spend_by_window{$window}->{$provider} } ) {
				$sum += $slot->{'tokens'} || 0;
			}
		}
		$house_tokens{$window} = $sum;
	}
	my $zone = localtime();
	my $tz = ref $zone ? $zone->strftime('%Z') : '';
	my (@series, @unconverted, @all_inputs);
	my (%seen_unconverted, $converted_any);
	foreach my $row ( @{ $report->{'rows'} || [] } ) {
		my $provider = $row->{'provider'} || '';
		my $points = $history->{$provider};
		next unless ref $points eq 'ARRAY' && @{$points};
		my $last = $points->[-1];
		my $from = uc($row->{'currency'} || $last->{'c'} || 'USD');
		my $rate = ($from eq $base) ? 1 : &ai_currency_rate($from, $base);
		my $converted = ($from ne $base && defined $rate && $rate > 0) ? 1 : 0;
		my @scaled;
		if ($from eq $base) {
			@scaled = @{$points};
		}
		elsif ($converted) {
			@scaled = map { { t => $_->{'t'}, v => $_->{'v'} * $rate, c => $base } } @{$points};
			$converted_any = 1;
		}
		else {
			@scaled = @{$points};
			push @unconverted, $from unless $seen_unconverted{$from}++;
		}
		my @valid = sort { $a->{'t'} <=> $b->{'t'} }
			grep { ref $_ eq 'HASH' && defined $_->{'t'} && defined $_->{'v'} } @scaled;
		# Only a balance already expressed in the house currency can join the
		# house total; a balance with no rate keeps its own line and is left out.
		push @all_inputs, \@valid if $from eq $base || $converted;
		my $earliest = @valid ? $valid[0]{'t'} : undef;
		my $balance_now;
		for ( my $i = $#valid; $i >= 0; $i-- ) {
			next unless $valid[$i]{'t'} <= $now;
			$balance_now = $valid[$i]{'v'};
			last;
		}
		# The current period's lines, for a future period's rate. Offset 0 builds
		# them in the loop below and reads them back afterwards instead.
		my %hist_lines;
		if ($offset > 0) {
			foreach my $w ( @BALANCE_WINDOWS ) { $hist_lines{$w} = &ai_balance_window(\@scaled, $w, $now); }
		}
		my %windows;
		foreach my $window ( @BALANCE_WINDOWS ) {
			my $end = &ai_balance_period_end($window, $offset, $now);
			my $projected = ($offset > 0) ? 1 : 0;
			# The year is covered by the day rollup, the rest by the per-call ledger.
			my $window_since = ($window eq '1y' && defined $daily_since) ? $daily_since : $ledger_since;
			my ($line, $bars);
			if ($projected) {
				my $rate = &ai_balance_projection_rate(\%hist_lines, $window);
				$line = &ai_balance_projection(\@scaled, $window, $end - &ai_window_span_ms($window, $now), $end, $rate, $now);
				# No bars: the projection is a line, and a bar carrying a forecast
				# would read as a reading of something that has not happened.
				$bars = { window => $window, granularity => $BALANCE_GRANULARITY{$window},
					count => 0, start => $end, end => $end, now => $end, buckets => [],
					samples => 0, total => 0, max => 0, peak => undef, tokens => 0, ledger_since => $window_since };
			}
			else {
				$line = &ai_balance_window(\@scaled, $window, $end);
				$bars = &ai_balance_buckets(\@scaled, $window, $end, $spend_by_window{$window}->{$provider} || {}, $window_since);
			}
			my $role_tokens = $roles_by_window{$window}->{$provider} || {};
			my $role_total = 0;
			$role_total += $_ for values %{$role_tokens};
			my @roles;
			if ($role_total > 0) {
				foreach my $role ( sort { $role_tokens->{$b} <=> $role_tokens->{$a} } keys %{$role_tokens} ) {
					push @roles, {
						role   => $role,
						label  => &ai_balance_role_label($role),
						tokens => $role_tokens->{$role},
						share  => ($role_tokens->{$role} / $role_total) * 100,
					};
				}
			}
			my $role_active = $sessions_by_window{$window}->{'providers'}->{$provider}->{'roles'} || {};
			# The price per thousand tokens only means something when the ledger
			# covers the whole window: a fall it did not see divided by the tokens
			# it did would read as an inflated price.
			my $tracked = (@{ $bars->{'buckets'} } && $bars->{'buckets'}->[0]{'tracked'}) ? 1 : 0;
			# How much of the fall the ledger cannot account for. The per-call
			# ledger is read by minute for this provider and window, once, and the
			# pure inference walks it beside the balance points; the year reads the
			# day rollup instead, so it never scans a year of calls. Only a window
			# whose ledger is complete can tell an external fall from one the ledger
			# simply had not started recording yet, so an untracked window says
			# nothing rather than accusing the person's other tools.
			my $external = 0;
			if (!$projected && $tracked) {
				if ($window eq '1y') {
					my $daily_days = $days_by_window{$window}->{$provider} || {};
					my %tokens_by_day = map { $_ => ($daily_days->{$_}{'tokens'} || 0) } keys %{$daily_days};
					my $split = &ai_balance_external_daily($line->{'points'}, \%tokens_by_day);
					$external = $split->{'external'} || 0;
				}
				else {
					my $since_key = &subs::ai_spend_minute_key($line->{'start'});
					my $until_key = &subs::ai_spend_minute_key($line->{'now'});
					my $minute_rows = eval {
						&subs::db_query(
							'select minute, sum(coalesce(tokens_in, 0) + coalesce(tokens_out, 0)) as tokens'
							. ' from ai_spend where provider = ? and minute >= ? and minute <= ? group by minute',
							$provider, $since_key, $until_key)->hashes;
					};
					# A read that failed is not an empty ledger: leave the external
					# figure unknown rather than blame the whole fall on other tools.
					if (ref $minute_rows eq 'ARRAY') {
						my %tokens_by_minute;
						foreach my $r ( @{$minute_rows} ) {
							my $k = $r->{'minute'};
							next unless defined $k && length $k;
							$tokens_by_minute{$k} = ($tokens_by_minute{$k} || 0) + ($r->{'tokens'} || 0);
						}
						my $split = &ai_balance_external($line->{'points'}, \%tokens_by_minute);
						$external = $split->{'external'} || 0;
					}
				}
			}
			# The money the house can claim is the fall minus what the ledger did
			# not explain; a float rounding can push it a hair below zero.
			my $jawnos_total = $bars->{'total'} - $external;
			$jawnos_total = 0 if $jawnos_total < 0;
			my $per_k = ($bars->{'tokens'} > 0 && $tracked)
				? ($jawnos_total / $bars->{'tokens'}) * 1000
				: undef;
			# Time in use, from the same ledger: the spans of the sessions the
			# calls make, so money can be read against the hour a person actually
			# spent rather than only against the calendar. A window the ledger does
			# not cover makes neither rate trustworthy.
			my $active = $sessions_by_window{$window}->{'providers'}->{$provider} || {};
			my $active_ms = $active->{'active_ms'} || 0;
			my $active_hours = $active_ms / 3600000;
			my $per_active_hour = ($tracked && $bars->{'total'} > 0 && $active_hours > 0)
				? $bars->{'total'} / $active_hours
				: undef;
			my $tokens_per_hour = ($tracked && $bars->{'tokens'} > 0 && $active_hours > 0)
				? $bars->{'tokens'} / $active_hours
				: undef;
			foreach my $role ( @roles ) {
				my $rs = $role_active->{ $role->{'role'} } || {};
				$role->{'active_ms'} = $rs->{'active_ms'} || 0;
				$role->{'sessions'}  = $rs->{'sessions'} || 0;
				next unless defined $per_k;
				# The account's money is split by the tokens each app spent, so the
				# per-agent figures add up to the provider's own.
				$role->{'cost'} = $per_k * ($role->{'tokens'} || 0) / 1000;
				$role->{'per_active_hour'} = ($role->{'cost'} > 0 && $role->{'active_ms'} > 0)
					? $role->{'cost'} / ($role->{'active_ms'} / 3600000)
					: undef;
			}
			# A named row for spend the ledger cannot place, so the panel can say
			# what left the account outside JawnOS instead of silently widening
			# an agent's share. Its tokens are zero by definition; its money is
			# the inferred external total.
			if ($external > 0.000001) {
				push @roles, {
					role      => '__external',
					label     => &subs::ui('Outside JawnOS (inferred)'),
					tokens    => 0,
					cost      => $external,
					share     => ($bars->{'total'} > 0 ? ($external / $bars->{'total'}) * 100 : 0),
					active_ms => 0,
					sessions  => 0,
				};
			}
			# When there is a price and real consumption, split by money so the
			# named roles and the external row add up to the whole fall. With no
			# price (a free or untracked provider) the token share set above is
			# the only split the ledger can support, and it is left alone.
			if (defined $per_k && $bars->{'total'} > 0) {
				foreach my $role ( @roles ) {
					next unless defined $role->{'cost'};
					$role->{'share'} = ($role->{'cost'} / $bars->{'total'}) * 100;
				}
			}
			$windows{$window} = {
				line => $line, bars => $bars, roles => \@roles, per_k => $per_k,
				external => $external, jawnos_total => $jawnos_total,
				house_tokens => $house_tokens{$window},
				active_ms => $active_ms, sessions => ($active->{'sessions'} || 0),
				per_active_hour => $per_active_hour, tokens_per_hour => $tokens_per_hour,
				house_active_ms => $sessions_by_window{$window}->{'all'}->{'active_ms'} || 0,
				projected => $projected,
			};
		}
		# What the arrows can do. Back is bounded by the oldest stored reading;
		# forward is bounded by the runway, so the arrows stop when the balance
		# would already be spent before the period starts.
		my %rate_lines;
		if ($offset > 0) { %rate_lines = %hist_lines; }
		else { foreach my $w ( @BALANCE_WINDOWS ) { $rate_lines{$w} = $windows{$w}{'line'}; } }
		foreach my $window ( @BALANCE_WINDOWS ) {
			my $wd = $windows{$window};
			my $span = &ai_window_span_ms($window, $now);
			my $span_h = $span / 3600000;
			my $rate = &ai_balance_projection_rate(\%rate_lines, $window);
			my $max_future = (defined $rate && $rate > 0 && defined $balance_now && $balance_now > 0)
				? int(($balance_now / $rate) / $span_h + 0.999999)
				: 0;
			$wd->{'projection_rate'} = $rate;
			$wd->{'offset'} = $offset;
			$wd->{'can_prev'} = (defined $earliest && $earliest < $now + ($offset - 1) * $span) ? 1 : 0;
			$wd->{'can_next'} = ($offset < 0) ? 1
				: ($offset == 0 ? (($max_future >= 1) ? 1 : 0) : (($offset < $max_future) ? 1 : 0));
			$wd->{'period_label'} = &ai_balance_period_label($window, $offset, $wd->{ 'line' }{ 'start' }, $wd->{ 'line' }{ 'now' });
		}
		push @series, {
			provider        => $provider,
			label           => ($row->{'label'} || $provider),
			currency        => ($converted ? $base : $from),
			source_currency => $from,
			source_available => $row->{'available'},
			converted       => $converted,
			rate            => ($converted ? $rate : undef),
			available       => ((defined $row->{'available'} && $converted) ? $row->{'available'} * $rate : $row->{'available'}),
			windows         => \%windows,
		};
	}
	# The house total: every account whose balance is already in the house
	# currency, carried forward to a shared clock and summed, so "All providers"
	# charts what the accounts together spend. The bars add each account's own
	# window, and the roles add its tokens and time, so the total is the sum of
	# the parts rather than a second reading of the ledger. A balance with no
	# exchange rate keeps its own line and is left out of the total.
	if ($base ne '' && @all_inputs) {
		my @included = grep { ref $_ eq 'HASH' && ($_->{'currency'} // '') eq $base } @series;
		if (@included) {
			# Carry each account's last reading forward to every instant any of
			# them was read, then add them: a step function per account, summed.
			my @lists = map { [ grep { ref $_ eq 'HASH' && defined $_->{'t'} && defined $_->{'v'} } @{ $_ } ] } @all_inputs;
			my %seen_t;
			foreach my $list (@lists) { $seen_t{ $_->{'t'} } = 1 for @{$list}; }
			my @times = sort { $a <=> $b } keys %seen_t;
			my (@all_points, @idx);
			@idx = (0) x scalar(@lists);
			foreach my $t (@times) {
				my ($sum, $have) = (0, 0);
				for my $i ( 0 .. $#lists ) {
					my $list = $lists[$i];
					while ($idx[$i] < @{$list} && $list->[ $idx[$i] ]->{'t'} <= $t) { $idx[$i]++; }
					next unless $idx[$i] > 0;
					$sum += $list->[ $idx[$i] - 1 ]->{'v'};
					$have = 1;
				}
				push @all_points, { t => $t, v => $sum, c => $base } if $have;
			}
			if (@all_points) {
				my $earliest_all = $all_points[0]{'t'};
				my $balance_now_all;
				for ( my $i = $#all_points; $i >= 0; $i-- ) {
					next unless $all_points[$i]{'t'} <= $now;
					$balance_now_all = $all_points[$i]{'v'};
					last;
				}
				my %hist_all;
				if ($offset > 0) {
					foreach my $w ( @BALANCE_WINDOWS ) { $hist_all{$w} = &ai_balance_window(\@all_points, $w, $now); }
				}
				my %windows_all;
				foreach my $window ( @BALANCE_WINDOWS ) {
					my $end = &ai_balance_period_end($window, $offset, $now);
					my $projected = ($offset > 0) ? 1 : 0;
					my $line;
					if ($projected) {
						my $rate = &ai_balance_projection_rate(\%hist_all, $window);
						$line = &ai_balance_projection(\@all_points, $window, $end - &ai_window_span_ms($window, $now), $end, $rate, $now);
					}
					else {
						$line = &ai_balance_window(\@all_points, $window, $end);
					}
					my $bars = { window => $window, granularity => $BALANCE_GRANULARITY{$window},
						count => 0, start => $end, end => $end, now => $end, buckets => [],
						samples => 0, total => 0, max => 0, peak => undef, tokens => 0, ledger_since => $ledger_since };
					if (!$projected) {
						my (@buckets, $samples);
						foreach my $s (@included) {
							my $src = $s->{'windows'}->{$window}->{'bars'} || {};
							next unless ref $src eq 'HASH' && ref $src->{'buckets'} eq 'ARRAY' && @{ $src->{'buckets'} };
							$samples += $src->{'samples'} || 0;
							for my $i ( 0 .. $#{ $src->{'buckets'} } ) {
								my $b = $src->{'buckets'}->[$i];
								my $d = $buckets[$i] ||= {
									start => $b->{'start'}, end => $b->{'end'}, key => $b->{'key'}, label => $b->{'label'},
									spend => 0, tokens => 0, calls => 0, models => {}, share => 0,
									tracked => $b->{'tracked'}, top_model => '', models_text => '',
								};
								$d->{'spend'}  += $b->{'spend'}  || 0;
								$d->{'tokens'} += $b->{'tokens'} || 0;
								$d->{'calls'}  += $b->{'calls'}  || 0;
								foreach my $model ( keys %{ $b->{'models'} || {} } ) {
									$d->{'models'}->{$model} = ($d->{'models'}->{$model} || 0) + $b->{'models'}->{$model};
								}
							}
						}
						my ($total_all, $max_all, $peak_all, $tokens_all) = (0, 0, undef, 0);
						foreach my $d ( @buckets ) {
							my @names = sort { $d->{'models'}->{$b} <=> $d->{'models'}->{$a} } grep { length $_ } keys %{ $d->{'models'} };
							$d->{'top_model'} = @names ? $names[0] : '';
							$d->{'models_text'} = (@names > 1)
								? join(' · ', map { $_ . ' ' . $d->{'models'}->{$_} } @names[ 0 .. ($#names > 2 ? 2 : $#names) ])
								: '';
							$total_all += $d->{'spend'};
							$tokens_all += $d->{'tokens'};
							if ($d->{'spend'} > $max_all) { $max_all = $d->{'spend'}; $peak_all = $d; }
						}
						foreach my $d ( @buckets ) {
							$d->{'share'} = $total_all > 0 ? ($d->{'spend'} / $total_all) * 100 : 0;
						}
						$bars = {
							window => $window, bucket_ms => $BALANCE_BUCKET_MS{$window},
							granularity => $BALANCE_GRANULARITY{$window},
							count => scalar @buckets, start => (@buckets ? $buckets[0]{'start'} : $end),
							end => (@buckets ? $buckets[-1]{'end'} : $end), now => $end,
							buckets => \@buckets, samples => $samples,
							total => $total_all, max => $max_all, peak => $peak_all,
							tokens => $tokens_all, ledger_since => $ledger_since,
						};
					}
					my $external = 0;
					foreach my $s (@included) { $external += $s->{'windows'}->{$window}->{'external'} || 0; }
					my (%role_tokens, %role_active);
					foreach my $s (@included) {
						my $rt = $roles_by_window{$window}->{ $s->{'provider'} } || {};
						$role_tokens{$_} += $rt->{$_} for keys %{$rt};
						my $ra = $sessions_by_window{$window}->{'providers'}->{ $s->{'provider'} }->{'roles'} || {};
						foreach my $role ( keys %{$ra} ) {
							$role_active{$role}->{'active_ms'} += $ra->{$role}->{'active_ms'} || 0;
							$role_active{$role}->{'sessions'}  += $ra->{$role}->{'sessions'} || 0;
						}
					}
					my $tracked = (@{ $bars->{'buckets'} } && $bars->{'buckets'}->[0]{'tracked'}) ? 1 : 0;
					my $jawnos_total = $bars->{'total'} - $external;
					$jawnos_total = 0 if $jawnos_total < 0;
					my $per_k = ($bars->{'tokens'} > 0 && $tracked)
						? ($jawnos_total / $bars->{'tokens'}) * 1000 : undef;
					my $role_total = 0;
					$role_total += $_ for values %role_tokens;
					my @roles;
					if ($role_total > 0) {
						foreach my $role ( sort { $role_tokens{$b} <=> $role_tokens{$a} } keys %role_tokens ) {
							my $r = {
								role => $role, label => &ai_balance_role_label($role),
								tokens => $role_tokens{$role}, share => ($role_tokens{$role} / $role_total) * 100,
							};
							my $rs = $role_active{$role} || {};
							$r->{'active_ms'} = $rs->{'active_ms'} || 0;
							$r->{'sessions'} = $rs->{'sessions'} || 0;
							if (defined $per_k) {
								$r->{'cost'} = $per_k * ($r->{'tokens'} || 0) / 1000;
								$r->{'per_active_hour'} = ($r->{'cost'} > 0 && $r->{'active_ms'} > 0)
									? $r->{'cost'} / ($r->{'active_ms'} / 3600000) : undef;
							}
							push @roles, $r;
						}
					}
					if ($external > 0.000001) {
						push @roles, {
							role => '__external', label => &subs::ui('Outside JawnOS (inferred)'),
							tokens => 0, cost => $external,
							share => ($bars->{'total'} > 0 ? ($external / $bars->{'total'}) * 100 : 0),
							active_ms => 0, sessions => 0,
						};
					}
					if (defined $per_k && $bars->{'total'} > 0) {
						foreach my $role ( @roles ) {
							next unless defined $role->{'cost'};
							$role->{'share'} = ($role->{'cost'} / $bars->{'total'}) * 100;
						}
					}
					my $active = $sessions_by_window{$window}->{'all'} || {};
					my $active_ms = $active->{'active_ms'} || 0;
					my $active_hours = $active_ms / 3600000;
					$windows_all{$window} = {
						line => $line, bars => $bars, roles => \@roles, per_k => $per_k,
						external => $external, jawnos_total => $jawnos_total,
						house_tokens => $house_tokens{$window},
						active_ms => $active_ms, sessions => ($active->{'sessions'} || 0),
						per_active_hour => ($tracked && $bars->{'total'} > 0 && $active_hours > 0)
							? $bars->{'total'} / $active_hours : undef,
						tokens_per_hour => ($tracked && $bars->{'tokens'} > 0 && $active_hours > 0)
							? $bars->{'tokens'} / $active_hours : undef,
						house_active_ms => ($sessions_by_window{$window}->{'all'}->{'active_ms'} || 0),
						projected => $projected,
					};
				}
				my %rate_all;
				if ($offset > 0) { %rate_all = %hist_all; }
				else { foreach my $w ( @BALANCE_WINDOWS ) { $rate_all{$w} = $windows_all{$w}{'line'}; } }
				foreach my $window ( @BALANCE_WINDOWS ) {
					my $wd = $windows_all{$window};
					my $span = &ai_window_span_ms($window, $now);
					my $span_h = $span / 3600000;
					my $rate = &ai_balance_projection_rate(\%rate_all, $window);
					my $max_future = (defined $rate && $rate > 0 && defined $balance_now_all && $balance_now_all > 0)
						? int(($balance_now_all / $rate) / $span_h + 0.999999) : 0;
					$wd->{'projection_rate'} = $rate;
					$wd->{'offset'} = $offset;
					$wd->{'can_prev'} = (defined $earliest_all && $earliest_all < $now + ($offset - 1) * $span) ? 1 : 0;
					$wd->{'can_next'} = ($offset < 0) ? 1
						: ($offset == 0 ? (($max_future >= 1) ? 1 : 0) : (($offset < $max_future) ? 1 : 0));
					$wd->{'period_label'} = &ai_balance_period_label($window, $offset, $wd->{'line'}{'start'}, $wd->{'line'}{'now'});
				}
				my ($all_available, $all_has);
				foreach my $s (@included) {
					next unless defined $s->{'available'};
					$all_available += $s->{'available'};
					$all_has = 1;
				}
				push @series, {
					provider => '__all',
					label => &subs::ui('All providers'),
					currency => $base,
					source_currency => $base,
					source_available => ($all_has ? $all_available : undef),
					converted => 0,
					rate => undef,
					available => ($all_has ? $all_available : undef),
					windows => \%windows_all,
					all => 1,
				};
			}
		}
	}
	# Each window's provider comparison: the pace of every account, so one glance
	# compares them without laying two different balances on one axis.
	foreach my $window ( @BALANCE_WINDOWS ) {
		my @compare;
		foreach my $series ( @series ) {
			# The total is not an account to compare against itself.
			next if ($series->{'provider'} || '') eq '__all';
			push @compare, {
				provider => $series->{'provider'},
				label    => $series->{'label'},
				currency => $series->{'currency'},
				per_day  => $series->{'windows'}->{$window}->{'line'}->{'per_day'},
			};
		}
		foreach my $series ( @series ) {
			$series->{'windows'}->{$window}->{'compare'} = \@compare;
		}
	}
	return {
		at          => ($report->{'at'} || 0),
		base        => $base,
		tz          => $tz,
		converted   => ($converted_any ? 1 : 0),
		unconverted => \@unconverted,
		offset      => $offset,
		windows     => [ @BALANCE_WINDOWS ],
		series      => \@series,
	};
}

# The name the panel shows for an AI role: the app the role belongs to where
# the name is known, and a tidied-up role name otherwise. An empty role is a
# call that did not say who asked (a direct ai_chat_parts), kept visible rather
# than folded into another role.
sub ai_balance_role_label {
	my ($role) = @_;
	$role = '' unless defined $role;
	return &subs::lang('configure.role_other') unless length $role;
	return $AI_ROLE_LABEL{$role} if $AI_ROLE_LABEL{$role};
	my $clean = $role;
	$clean =~ s/_assistant$//;
	$clean =~ s/_model$//;
	$clean =~ s/_/ /g;
	return ucfirst $clean;
}

# The two thresholds a person sets under the chart. A blank or unreadable box
# is off, never a zero that would fire on every hour.
sub ai_alert_settings {
	my $hour = &subs::setting_grabber({ app => '__president', setting => 'ai_alert_hour' });
	my $runway = &subs::setting_grabber({ app => '__president', setting => 'ai_alert_runway' });
	$hour = (defined $hour && $hour =~ /^\d+(?:\.\d+)?$/ && $hour > 0) ? ($hour + 0) : undef;
	$runway = (defined $runway && $runway =~ /^\d+(?:\.\d+)?$/ && $runway > 0) ? ($runway + 0) : undef;
	return { hour => $hour, runway => $runway };
}

# What the thresholds would fire on right now, in the chart's own currency. The
# hour is the last complete clock hour of the Day window - the bar in
# progress is not judged, since a partial hour can only under-report - and the
# runway is that same window's projection.
sub ai_alert_check {
	my ($report, $now) = @_;
	$report = &ai_balance_report() unless ref $report eq 'HASH';
	$now = &subs::rightNow() unless defined $now;
	my $settings = &ai_alert_settings();
	my @fired;
	return { settings => $settings, fired => \@fired }
		unless defined $settings->{'hour'} || defined $settings->{'runway'};
	my $chart = &ai_balance_chart($report, $now);
	foreach my $series ( @{ $chart->{'series'} } ) {
		# The total repeats every account's fall; an alert is per account.
		next if ($series->{'provider'} || '') eq '__all';
		# Token Plan Credits are not house-currency spending; the dollar alert
		# thresholds do not compare against them.
		next if uc($series->{'currency'} || '') eq 'CREDITS';
		next if uc($series->{'currency'} || '') eq 'CMDCREDITS';
		my $day = $series->{'windows'}->{'1d'} || {};
		my $buckets = (ref $day->{'bars'} eq 'HASH' && ref $day->{'bars'}->{'buckets'} eq 'ARRAY') ? $day->{'bars'}->{'buckets'} : [];
		my $complete = @{$buckets} >= 2 ? $buckets->[-2] : undef;
		if (defined $settings->{'hour'} && $complete && ($complete->{'spend'} || 0) > $settings->{'hour'}) {
			push @fired, {
				kind => 'hour', provider => $series->{'provider'}, label => $series->{'label'},
				currency => $series->{'currency'}, amount => $complete->{'spend'},
				limit => $settings->{'hour'}, period => $complete->{'key'},
			};
		}
		my $runway_days = $day->{'line'}->{'runway_days'};
		if (defined $settings->{'runway'} && defined $runway_days && $runway_days > 0 && $runway_days < $settings->{'runway'}) {
			my $t = localtime(int($now / 1000));
			push @fired, {
				kind => 'runway', provider => $series->{'provider'}, label => $series->{'label'},
				currency => $series->{'currency'}, days => $runway_days,
				limit => $settings->{'runway'}, period => (ref $t ? $t->strftime('%Y-%m-%d') : ''),
			};
		}
	}
	return { settings => $settings, fired => \@fired, base => $chart->{'base'} };
}

# The watch: one Handbook note per crossing, keyed by the provider and the
# period, so a standing condition does not write a note on every turn; the
# ledger is trimmed on the same turn, since it grows a row per model call.
sub ai_alert_tick {
	my ($report, $now) = @_;
	$now = &subs::rightNow() unless defined $now;
	my $check = &ai_alert_check($report, $now);
	my @written;
	# The conditions standing at the last turn. An hour that crosses is a new
	# event each hour (its key carries the hour), while a runway crosses once
	# and stays quiet until it clears - so a recovery and a later re-crossing
	# are two events, not one.
	my $state = &subs::cache_get({ app => '__president', context => 'ai_alert', subcontext => 'state' });
	my %standing = (ref $state eq 'HASH' && ref $state->{'keys'} eq 'ARRAY') ? map { $_ => 1 } @{ $state->{'keys'} } : ();
	my %current;
	foreach my $alert ( @{ $check->{'fired'} } ) {
		my $key = $alert->{'kind'} . '|' . $alert->{'provider'};
		$key .= '|' . $alert->{'period'} if $alert->{'kind'} eq 'hour';
		$current{$key} = 1;
		next if $standing{$key};
		my $money = sub { &subs::currency_money($_[0]) . ' ' . ($alert->{'currency'} || '') };
		my $text = $alert->{'kind'} eq 'hour'
			? &subs::ui(sprintf('AI balance: %s spent %s in %s, over the %s alert.',
				$alert->{'label'}, $money->($alert->{'amount'}), $alert->{'period'}, $money->($alert->{'limit'})))
			: &subs::ui(sprintf('AI balance: %s has about %s of runway left, under the %s alert.',
				$alert->{'label'}, &subs::ai_balance_span_label($alert->{'days'} * 24),
				&subs::ai_balance_span_label($alert->{'limit'} * 24)));
		&subs::db_insert('notes', {
			uuid => &subs::random_string_creator(21),
			app => 'handbook',
			text => $text,
			timestamp => $now,
			server_time => $now,
		});
		push @written, $key;
	}
	&subs::cache_set({ app => '__president', context => 'ai_alert', subcontext => 'state', warranty => '-2d' }, { keys => [ sort keys %current ] });
	# Keep a year of per-call rows, so the month window can step back through the
	# year with its tokens; the year overview reads the day rollup instead. The
	# locator inside the prune keeps its own shorter window.
	eval { &subs::ai_spend_prune(365) };
	return { fired => scalar @{ $check->{'fired'} }, written => \@written };
}

# A span in the units that read best: minutes under an hour, hours under two
# days, then days. The chart's first hours are a short line, and "3 h" says
# more than "0 d".
sub ai_balance_span_label {
	my ($hours) = @_;
	$hours = 0 unless defined $hours && $hours > 0;
	return sprintf('%.0f min', $hours * 60) if $hours < 1;
	return sprintf('%.0f h', $hours) if $hours < 48;
	return sprintf('%.0f d', $hours / 24);
}

# The runway in words rather than the chart's short abbreviations, because "About
# 10 days left at this rate" is a sentence and "10 d" is an axis label. Time::
# Duration keeps the two largest units a person needs ("10 days", "1 day and
# 6 hours"); an under-a-minute runway still names a unit.
sub ai_balance_runway_words {
	my ($hours) = @_;
	$hours = 0 unless defined $hours && $hours > 0;
	my $seconds = int($hours * 3600 + 0.5);
	return 'under a minute' if $seconds < 60;
	return duration($seconds);
}

# The moment a runway reaches zero on the machine's clock - "Dec 9, 2026
# 9:33pm" - so the runway line can name the date as well as the span. Empty
# when there is no moment to name.
sub ai_balance_runway_at_label {
	my ($ms) = @_;
	return '' unless defined $ms && $ms =~ /^-?\d+(?:\.\d+)?$/;
	my $t = localtime(int($ms / 1000));
	return '' unless ref $t;
	my $text = $t->strftime('%b %e, %Y %l:%M%P');
	$text =~ s/\s+/ /g;
	return $text;
}

# Money in a label: two decimals are right for a balance, but a slow spend is
# often cents a day and would read as 0.00, so small values keep four.
sub currency_money {
	my ($value) = @_;
	return '' unless defined $value;
	my $abs = abs($value);
	return sprintf('%.4f', $value) if $abs > 0 && $abs < 0.1;
	return sprintf('%.2f', $value);
}

# Kept for the balance chart's existing callers. New displays use currency_money.
sub ai_balance_money {
	return &currency_money($_[0]);
}

# The fiat currencies a picker may offer, and what one unit of the house
# currency is worth in each. The order is deliberate: the house currency first,
# the amount's own currency second, then the rest of the fiat table in its own
# order. A code the rate snapshot does not carry is left out - offering it would
# be a promise the conversion cannot keep. `rate` is target units per one base.
sub currency_options {
	my ($from) = @_;
	$from = uc($from || '');
	my $base = &crypto_report_currency();
	my $r = &crypto_rates_read();
	my $table = $r->{'rates'} || {};
	my $base_v = $table->{$base};
	$base_v = 1 unless defined $base_v && $base_v > 0;
	my (@codes, %seen);
	my $add = sub {
		my ($code, $given_rate) = @_;
		$code = uc($code || '');
		return unless &ai_credit_currency($code) || $code =~ /^[A-Z]{3}$/;
		return if $seen{$code}++;
		my $rate = $given_rate;
		if (!defined $rate) {
			my $v = $table->{$code};
			if ($code eq $base) { $rate = 1; }
			elsif (defined $v && $v > 0) { $rate = $base_v / $v; }
			else { return; }
		}
		return unless defined $rate && $rate > 0;
		push @codes, { code => $code, rate => $rate,
			label => ((&ai_credit_currency($code) && $code ne 'CREDITS') ? &subs::ui('Command Code credits') : $code) };
	};
	$add->($base);
	if (&ai_credit_currency($from)) {
		# Express plan credits as a unit beside the fiat currencies, in credits
		# per one base unit, so the picker can show the same balance either way.
		my $base_per_credit = &ai_currency_rate($from, $base);
		$add->($from, 1 / $base_per_credit) if defined $base_per_credit && $base_per_credit > 0;
	}
	else {
		$add->($from) if length $from;
	}
	foreach my $f ( @{ &crypto_fiat_codes() } ) { $add->($f); }
	return ($base, \@codes);
}

# An amount in its own currency as the house currency. Returns undef when no
# rate is loaded, so a caller can show the original figure instead of a guess.
sub currency_amount_base {
	my ($amount, $from, $to) = @_;
	return undef unless defined $amount;
	$from = uc($from || '');
	$to = uc($to || &crypto_report_currency());
	$from = $to unless length $from;
	return $amount if $from eq $to;
	my $rate = (&ai_credit_currency($from) || &ai_credit_currency($to))
		? &ai_currency_rate($from, $to)
		: &exchange_rate($from, $to);
	return (defined $rate && $rate > 0) ? $amount * $rate : undef;
}

# Auto-approve, kept on a leash: at most 8 auto-applies a day (each one is a
# commit and a push; a bad day must not become a hundred). Past that the
# proposals simply wait for a person, as they always did.
sub watch_auto_allowed {
	my $row = &subs::cache_get({ app => '__president', context => 'watch_auto', subcontext => &watch_tokens_day() });
	return ((ref $row eq 'HASH' ? ($row->{'count'} || 0) : 0) < 8) ? 1 : 0;
}

sub watch_auto_count {
	my $row = &subs::cache_get({ app => '__president', context => 'watch_auto', subcontext => &watch_tokens_day() }) || {};
	&subs::cache_set(
		{ app => '__president', context => 'watch_auto', subcontext => &watch_tokens_day(), warranty => '-2d' },
		{ count => ($row->{'count'} || 0) + 1 }
	);
}

# An auto-applied fix writes whole files; if any of them has uncommitted work in
# the tree, writing would swallow it, so auto-approve stands down and leaves the
# proposal for a person (the log says why).
sub auto_apply_clean {
	my ($row) = @_;
	my $files = eval { decode_json $row->{'files'} } || {};
	my @names = sort grep { &error_watch_path($_) } keys %{$files};
	return 0 unless @names;
	my $repo = &error_watch_repo();
	my @q = map { &subs::shell_quote($_) } @names;
	my $dirty = `cd "$repo" && git status --porcelain -- @q 2>&1`;
	return 0 if defined $dirty && $dirty =~ /\S/;
	return 1;
}

# Apply one staged fix: write its files, check the Perl, then the finishing
# routine - bump, commit only what was written (plus VERSION), push. A failure
# at the check puts every file back and nothing is committed. Both the panel's
# Apply and the watch's auto-approve come through here.
sub staged_fix_apply {
	my ($uuid) = @_;
	my $row = &subs::db_select('staged_fixes', undef, { uuid => $uuid })->hash;
	return { error => 'no such caught error' } unless $row;
	return { error => 'nothing is staged on that row yet' } unless (($row->{'status'} // '') eq 'proposed');
	my $files = eval { decode_json $row->{'files'} } || {};
	my @names = sort keys %{$files};
	return { error => 'that proposal stages no files' } unless @names;
	my $repo = &error_watch_repo();
	my (%backup, %touched);
	foreach my $rel ( @names ) {
		my $abs = &error_watch_path($rel);
		return { error => 'refused: ' . $rel . ' is outside the repo' } unless $abs;
		$backup{$abs} = -f $abs ? scalar read_file($abs) : undef;
		my $content = $files->{$rel};
		$content = '' unless defined $content;
		require File::Basename;
		my $dir = File::Basename::dirname($abs);
		if (!-d $dir) { require File::Path; File::Path::make_path($dir); }
		eval { write_file($abs, $content) };
		if ($@) {
			foreach my $done ( keys %backup ) {
				if (defined $backup{$done}) { eval { write_file($done, $backup{$done}) }; }
				else { unlink $done; }
			}
			return { error => 'could not write ' . $rel };
		}
		$touched{$rel} = 1;
	}
	# the whole change must pass the verifier before it ships: Perl compiles,
	# JavaScript parses, templates compile, and no file was truncated - the checks
	# a person would run by hand, run for them. On failure every file goes back
	# and nothing is committed. (A proposal that reaches here has already been
	# checked once, as it was staged; this is the check on what is truly on disk.)
	my ($verify, $vcode) = ('', 0);
	my $filelist = join(' ', map { &subs::shell_quote($_) } sort keys %touched);
	if ($filelist && -f "$repo/scripts/verify_change.pl") {
		$verify = `cd "$repo" && perl scripts/verify_change.pl $filelist 2>&1`;
		$vcode = $? >> 8;
	}
	if ($vcode != 0) {
		foreach my $abs ( keys %backup ) {
			if (defined $backup{$abs}) { eval { write_file($abs, $backup{$abs}) }; }
			else { unlink $abs; }
		}
		# the IDE panel renders checks as a list of { path, output }; keep that shape
		my (@entries, $cur);
		foreach my $line (split /\n/, ($verify // '')) {
			if ($line =~ /^FAIL\s+(\S+)/) { $cur = { path => $1, output => '' }; push @entries, $cur; }
			elsif ($cur && $line =~ /^\s+(\S.*)$/) { $cur->{'output'} .= ($cur->{'output'} ? '; ' : '') . $1; }
		}
		push @entries, { path => 'verifier', output => substr(($verify // ''), 0, 1000) } unless @entries;
		return { error => 'the change did not pass verification; nothing was applied', checks => \@entries };
	}
	# the finishing routine: bump, then commit only what was written (plus
	# VERSION - never someone else's work in progress), then push
	my $bump = `cd "$repo" && perl scripts/version_bump.pl 2>&1`;
	$bump = '' unless defined $bump;
	$bump =~ s/\s+$//;
	return { error => 'the version bump failed: ' . ($bump || 'no output'), written => [ sort keys %touched ] } unless $bump =~ /^\d+\.\d+\.\d+$/;
	my $version = eval { read_file("$repo/VERSION") } || '';
	$version =~ s/\s+$//;
	my $msg = $row->{'summary'} || $row->{'signature'} || 'error watch fix';
	$msg =~ s/["`\$\\]/ /g;
	$msg =~ s/\s+/ /g;
	$msg =~ s/^\s+|\s+$//g;
	my @add = map { &subs::shell_quote($_) } sort keys %touched;
	push @add, &subs::shell_quote('VERSION');
	my $commit = `cd "$repo" && git add -- @add 2>&1 && git commit -m "v$version - $msg" 2>&1`;
	$commit = '' unless defined $commit;
	$commit = substr($commit, 0, 1200);
	my $push = `cd "$repo" && git push 2>&1`;
	$push = '' unless defined $push;
	$push = substr($push, 0, 800);
	# the note is also the fixed list's record: when it shipped, and as what - the
	# review list under Configure's auto-heal tick reads it back
	&subs::db_update('staged_fixes', { status => 'applied', note => 'applied ' . &subs::rightNow() . ' as v' . $version }, { uuid => $uuid });
	return { applied => $uuid, version => $version, bump => $bump, commit => $commit, push => $push };
}

sub error_watch_is_error {
	my $line = shift;
	$line = '' unless defined $line;
	return 0 if $line =~ $error_watch_noise;
	# The master's report of a tree death is a fault even though its wording has
	# no error word in it. Deliberate restarts suppress 'See it's dead', and the
	# END line 'They dead' on a deliberate restart is not matched here.
	return 1 if $line =~ /tree exited on its own|See it's dead/;
	return 1 if $line =~ /\b(?:failed|failure|fatal|panic|abort(?:ed)?|died|denied|malformed|corrupt|not ok|couldn't|could not|can't|cannot|unable to|uninitialized|undefined|out of memory|segmentation|core dumped|database is locked|no such (?:file|table|column)|too many|refused|error)\b/i;
	return 0;
}

# One invariant name per distinct error: control codes, addresses and numbers
# (line numbers, pids, ports, counts) are blanked, so a flood of one fault
# collapses to a single staged row.
sub error_signature {
	my $text = shift;
	$text = '' unless defined $text;
	$text =~ s/\e\[[0-9;?]*[A-Za-z]//g;
	$text =~ s/\r//g;
	# a per-occurrence correlator ([GXJwplb_HcnT]) is not part of the fault: a
	# bracketed 8+ char token carrying an upper-case letter is blanked, so the
	# same fault logged twice does not stage twice
	$text =~ s/\[(?=[A-Za-z0-9_-]{8,}\])(?:[A-Za-z0-9_-]*[A-Z])[A-Za-z0-9_-]*\]/[ID]/g;
	$text =~ s/0x[0-9a-fA-F]+/0xADDR/g;
	$text =~ s/\b\d+\b/N/g;
	$text =~ s/\s+/ /g;
	$text =~ s/^\s+|\s+$//g;
	return substr($text, 0, 300);
}

sub error_watch_read_new {
	my ($path, $source) = @_;
	return () unless defined $path && -f $path;
	unless ($error_watch_state_loaded) { &error_watch_state_load(); $error_watch_state_loaded = 1; }
	my $size = -s $path;
	unless (defined $error_watch_state{$source}) {
		# a fresh source starts at its beginning; the long-lived manager.log
		# starts at its end - never replay history
		$error_watch_state{$source} = ($source eq 'log') ? $size : 0;
	}
	my $offset = $error_watch_state{$source};
	if (defined $size && $size < $offset) {
		# truncated out from under us: take the new file from its start
		$offset = $error_watch_state{$source} = 0;
		$error_watch_partial{$source} = '';
	}
	open(my $fh, '<', $path) or return ();
	seek($fh, $offset, 0) or do { close $fh; return (); };
	my $chunk = '';
	read($fh, $chunk, 262144);
	close $fh;
	return () unless defined $chunk && length $chunk;
	$error_watch_state{$source} = $offset + length $chunk;
	&error_watch_state_save();
	my $buffer = ($error_watch_partial{$source} // '') . $chunk;
	my @lines = split /\n/, $buffer, -1;
	$error_watch_partial{$source} = pop @lines;   # keep the unterminated tail
	return @lines;
}

# The tree's console stream rides the master's log bus, not a file. The cursor
# is a byte sequence (`pty_seq`) kept in the same offsets file as the file
# readers: a tree restart resumes exactly where it left off, while a master
# restart wipes that file and the new sequence starts at 0. Its own key means a
# pre-bus byte offset can never be read as a sequence.
sub log_bus_read_new {
	require JawnOS::LogBus;
	unless ($error_watch_state_loaded) { &error_watch_state_load(); $error_watch_state_loaded = 1; }
	my $path = &subs::home('~/.president/log');
	my $since = $error_watch_state{'pty_seq'} // 0;
	my $reply = JawnOS::LogBus::client_read($path, $since, 262144);
	return () unless $reply;
	# Our cursor is ahead of this master (the offsets file outlived a master
	# boot): take the new stream from its beginning.
	if ($reply->{'reset'}) {
		$error_watch_state{'pty_seq'} = 0;
		&error_watch_state_save();
		$reply = JawnOS::LogBus::client_read($path, 0, 262144);
		return () unless $reply;
	}
	if ($reply->{'dropped'}) {
		# The ring overwrote bytes while the watcher was busy. Say so in
		# manager.log (which this same watch also reads) rather than pretend the
		# stream was complete.
		eval { $log->warn('log bus: ' . $reply->{'dropped'} . ' byte(s) dropped before sequence ' . $reply->{'earliest'}) } if defined $log;
	}
	$error_watch_state{'pty_seq'} = $reply->{'to'};
	&error_watch_state_save();
	my $bytes = $reply->{'bytes'} // '';
	return () unless length $bytes;
	my $buffer = ($error_watch_partial{'pty_seq'} // '') . $bytes;
	my @lines = split /\n/, $buffer, -1;
	$error_watch_partial{'pty_seq'} = pop @lines;
	return @lines;
}

# A Perl warning is two lines - the message, then " at ./file line N." - so a
# matched line swallows the source location that follows it before it is caught.
sub error_watch_catch {
	my @lines = @_;
	my (@caught, $pending);
	foreach my $line ( @lines ) {
		if (defined $pending && $line =~ /^\s*at\s+\S+\s+line\s+\d+\.?\s*$/) {
			$pending .= ' ' . $line;
			next;
		}
		if (defined $pending) { push @caught, $pending; undef $pending; }
		next unless &error_watch_is_error($line);
		$pending = $line;
	}
	push @caught, $pending if defined $pending;
	return @caught;
}

# Record one caught fault: a new row when its signature is new, a tally bump on
# the row already carrying it. Shared by the log watch and the browser's fatal
# JavaScript reporter (the signature may come from a shorter text than the
# sample - a JS fault's stack must not make every occurrence a new signature).
sub staged_fix_note {
	my ($params) = @_;
	my $sample = $params->{'sample'} // '';
	my $sig = &error_signature(defined $params->{'signature_text'} ? $params->{'signature_text'} : $sample);
	return {} unless length $sig;
	my $tally = (($params->{'tally'} || 1) + 0) || 1;
	my $existing = &subs::db_select('staged_fixes', [ 'uuid', 'tally' ], { signature => $sig })->hashes->[0];
	if ($existing) {
		&subs::db_update('staged_fixes', {
			tally => ($existing->{'tally'} || 0) + $tally,
			last_seen => &subs::rightNow(),
		}, { uuid => $existing->{'uuid'} });
		return { uuid => $existing->{'uuid'}, signature => $sig };
	}
	my $uuid = &subs::random_string_creator(40);
	&subs::db_insert('staged_fixes', {
		uuid => $uuid,
		source => ($params->{'source'} || 'pty'),
		signature => $sig,
		sample => substr($sample, 0, 2000),
		tally => $tally,
		status => 'new',
		last_seen => &subs::rightNow(),
	});
	return { uuid => $uuid, signature => $sig, status => 'new' };
}

# ---- the records watch ------------------------------------------------------
# The database's half of the self-heal, and the mirror of the error watch: a
# fixed, deterministic audit of the appointments table for the fault classes
# that corrupt the person's numbers. A stop press closes ONE session, but two
# bugs left rows ended by a press that was not their own (one stop applied to
# several open sessions) or wrote the same event once per machine. The judgement
# - which row to keep, what to repair - is the Coding agent's, staged and
# approved the way a code fix is (staged_records). Nothing here writes.
sub records_audit_prompt {
	return join "\n",
		'You are the Records Watch for JawnOS. You audit the appointments table for a fault class that has been corrupting the person\'s numbers, and you reconcile what you find. Nothing is written until a person approves it.',
		'',
		'A stop press closes ONE session. Two faults planted wrong rows: (1) one stop was applied to several open sessions, so an old session took its end from a press that was not its own; (2) the same event was written once per machine and the mesh kept every copy.',
		'',
		'You are handed a fixed report. For each entry:',
		'- SWEEP (rows share app + stop_timestamp): at most one row is the session that press closed. If the app sets a duration, the real row is the one whose |duration| is nearest it; otherwise the one whose start is nearest the press. Every other row was ended by a press that was not its own: repair each to its own end when the app sets a duration (start + duration), else tombstone it.',
		'- DUPES (identical app/type/timestamp/stop_timestamp): keep one, tombstone the rest.',
		'- ORPHAN (start/record, stop_seen null): do NOT stop it - it may be real and still running. Leave it unless the app sets a duration and it has run far past that, in which case repair it to start + duration.',
		'- IMPOSSIBLE (a stop before its own start): repair to a sane end or tombstone.',
		'- WRONG-END (an older session whose span contains a newer session\'s start of the same app): the older row was ended by a press that belonged to the newer one, so it ran on. Repair it to its own start + the app\'s length when the app sets one; leave it alone when it has no length or the person says it is real.',
		'',
		'Rules that must not be broken:',
		'- Do NOT judge by duration length alone: home is legitimately a full day, a walk an hour. Compare against the app\'s own history and its configured duration, never a fixed threshold.',
		'- Do NOT trust one machine over another. The correct end is whichever press actually stopped that session; where machines disagree, prefer the value that matches the app\'s configured duration.',
		'- Leave alone anything started in the last ten minutes, anything a person corrected by hand (a note, an edited time), and any row that is still running.',
		'- Writes ride the app\'s own routes: delete_app tombstones a duplicate so the whole mesh agrees, and the appointment\'s own stop path repairs an end.',
		'',
		'Answer with a JSON list of proposed actions, one per row: {"action":"keep"|"tombstone"|"repair","app":..,"uuid":..,"stop_timestamp":..,"duration":..,"why":".."}. Say which row you keep per group and why, and list what you leave alone and why. Write nothing else.';
}

# An app the person has said is genuinely, surprisingly long-lived (a home stay, an
# eight-month ailment). Length alone can never tell a real session from a swept one,
# so the audit must be able to be told to leave an app alone entirely. Stored per
# machine as a JSON list of app names (mail/records_exempt).
sub records_exempt {
	my $raw = &subs::setting_grabber({ app => 'mail', setting => 'records_exempt' }) // '';
	my $saved = length($raw) ? eval { decode_json $raw } : undef;
	$saved = [] unless ref $saved eq 'ARRAY';
	my %apps;
	foreach my $a ( @{$saved} ) { $apps{$a} = 1 if defined $a && length $a; }
	return \%apps;
}

sub records_exempt_add {
	my ($app) = @_;
	return 0 unless defined $app && length $app;
	my $exempt = &records_exempt();
	$exempt->{$app} = 1;
	&subs::setting_setter({ app => 'mail', setting => 'records_exempt', value => encode_json([ sort keys %{$exempt} ]) });
	return 1;
}

# A millisecond date that a bridge reader mistook for a span of minutes was
# subtracted from the writing moment, so the row landed millions of years in the
# past. The arithmetic inverts exactly: the original stamp is
# (ost - timestamp) / 60000. Only the unmistakable magnitude is touched, and
# only when the recovered value is a real date, so no other odd row is rewritten.
sub records_bad_date_fix {
	my ($row, $now) = @_;
	$now = &rightNow() unless $now;
	my $floor = 946684800000;    # 2000-01-01: nothing in the house is older
	my $bad = $row->{'timestamp'};
	return undef unless defined $bad && $bad =~ /^-?\d+$/ && $bad < -1000000000000000;
	my $anchor = (defined $row->{'ost'} && $row->{'ost'} =~ /^\d{10,}$/) ? $row->{'ost'} : $row->{'server_time'};
	return undef unless defined $anchor && $anchor =~ /^\d{10,}$/;
	my $real = int(($anchor - $bad) / 60000 + 0.5);
	return undef unless $real >= $floor && $real <= $now + 86400000;
	my $fix = { timestamp => $real };
	my $stop = $row->{'stop_timestamp'};
	if (defined $stop && $stop =~ /^-?\d+$/ && $stop < -1000000000000000) {
		my $real_stop = int(($anchor - $stop) / 60000 + 0.5);
		$fix->{'stop_timestamp'} = ($real_stop >= $floor && $real_stop <= $now + 86400000) ? $real_stop : $real;
	}
	return $fix;
}

# The bad-date rows and what to do with each. Most are not new records: the
# check re-read the same last ten messages and thirty calls on every pass, and a
# mangled stamp never matched the row it had already written, so it wrote the
# event again. Keep one row per event - the sane record when one exists, else the
# first bad row - and tombstone the re-writes instead of repairing a duplicate
# into view.
sub records_bad_dates_scan {
	my ($now, $exempt) = @_;
	$now = &rightNow() unless $now;
	$exempt ||= &records_exempt();
	my @out;
	my $bad = &db_query('select rowid, uuid, app, type, timestamp, stop_timestamp, ost, server_time from appointments
		where cast(timestamp as integer) < -1000000000000000
		   or (stop_timestamp is not null and cast(stop_timestamp as integer) < -1000000000000000)
		order by rowid asc')->hashes;
	my %kept_bad;
	foreach my $r ( @{$bad} ) {
		next if $exempt->{ $r->{'app'} };
		my $fix = &records_bad_date_fix($r, $now);
		next unless $fix;
		my $real = $fix->{'timestamp'};
		my $dup = &db_query('select uuid from appointments where app = ? and type = ? and cast(timestamp as integer) between ? and ? limit 1',
			$r->{'app'}, $r->{'type'}, $real - 1000, $real + 1000)->hashes->[0];
		if ($dup) {
			push @out, { %{$r}, fix => $fix, suggested => 'tombstone', why => 'a re-write of a record already stored' };
			next;
		}
		my $event = ($r->{'app'} || '') . '|' . ($r->{'type'} || '');
		if (grep { abs($_ - $real) <= 1000 } @{ $kept_bad{$event} || [] }) {
			push @out, { %{$r}, fix => $fix, suggested => 'tombstone', why => 'a re-write of the record kept from the same batch' };
			next;
		}
		push @{$kept_bad{$event}}, $real;
		push @out, { %{$r}, fix => $fix, suggested => 'repair', why => 'a millisecond date was read as a span of minutes' };
	}
	return \@out;
}

# The same bridge bug wrote the mailbox row beside the appointment: sms_list_check
# inserted both with the mangled stamp. Mailbox has no stop_timestamp, so only
# timestamp is inverted. A sealed body is encrypted with a random container, so
# two writes of one message never share the same bytes; an unreadable body is
# therefore matched on the event (phone, sender, status, the same second), while
# a readable body must agree.
sub records_mailbox_body_readable {
	my ($body) = @_;
	return 0 unless defined $body && length $body;
	# a sealed note is long, has no whitespace and is base64 (with the container
	# markers); anything else - an ordinary message, a short word - is readable
	return 0 if length($body) >= 60 && $body !~ /\s/ && $body =~ m{^[A-Za-z0-9+/=:_-]+$};
	return 1;
}

sub records_mailbox_same_event {
	my ($a, $b) = @_;
	return 0 unless ref $a eq 'HASH' && ref $b eq 'HASH';
	foreach my $f (qw(phone manager_file status)) {
		my $x = defined $a->{$f} ? $a->{$f} : '';
		my $y = defined $b->{$f} ? $b->{$f} : '';
		return 0 unless $x eq $y;
	}
	my $readable_a = &records_mailbox_body_readable($a->{'body'});
	my $readable_b = &records_mailbox_body_readable($b->{'body'});
	return 0 if $readable_a != $readable_b;
	return 1 unless $readable_a;    # both sealed: the ciphertext says nothing
	return (defined $a->{'body'} && defined $b->{'body'} && $a->{'body'} eq $b->{'body'}) ? 1 : 0;
}

# ---- codebase growth ---------------------------------------------------------
# The authored line count (scripts/loc.pl --json), kept in the same synced
# ai_balance_reading row as the provider balances. The elected balance reader
# samples it at most once an hour, so every machine draws the same line and a
# phone that slept through a sample still opens the same chart.

sub ai_code_parse {
	my ($text) = @_;
	return undef unless defined $text && length $text;
	my $doc = eval { decode_json($text) };
	return undef unless ref $doc eq 'HASH' && ref $doc->{'total'} eq 'HASH';
	my $total = $doc->{'total'};
	my $code = $total->{'code'};
	return undef unless defined $code && $code =~ /^\d+$/;
	my $num = sub {
		my ($v) = @_;
		return (defined $v && $v =~ /^\d+$/) ? $v + 0 : undef;
	};
	return {
		code  => $code + 0,
		lines => $num->($total->{'lines'}),
		files => $num->($total->{'files'}),
	};
}

sub ai_code_point {
	my ($count, $t, $sha, $dirty) = @_;
	return undef unless ref $count eq 'HASH' && defined $count->{'code'};
	my $point = { t => 0 + (defined $t ? $t : &subs::rightNow()), v => 0 + $count->{'code'} };
	$point->{'f'} = 0 + $count->{'files'} if defined $count->{'files'};
	if (defined $sha && length $sha) {
		$sha =~ s/\s+//g;
		$point->{'sha'} = $sha if length $sha;
	}
	$point->{'dirty'} = 1 if $dirty;
	return $point;
}

# Fold a fresh count into the stored history. Same thinning as the balance: a
# point inside the last day is kept at its own instant, older ones one an hour,
# one per three hours, one a day; nothing past 400 days. A count inside five
# minutes replaces the last point, so a manual read and the job's own turn do
# not draw two points at the same minute.
sub ai_code_merge {
	my ($cur, $point, $now) = @_;
	$now = &subs::rightNow() unless defined $now;
	my @points = sort { $a->{'t'} <=> $b->{'t'} }
		grep { ref $_ eq 'HASH' && defined $_->{'t'} && defined $_->{'v'} }
		@{ ref $cur eq 'ARRAY' ? $cur : [] };
	my $floor = $now - 400 * 24 * 60 * 60 * 1000;
	@points = grep { ($_->{'t'} || 0) >= $floor } @points;
	return \@points unless ref $point eq 'HASH' && defined $point->{'t'};
	my $last = $points[-1];
	if ($last && $point->{'t'} - ($last->{'t'} || 0) < 300000) {
		$points[-1] = { %{$last}, %{$point} };
		return \@points;
	}
	push @points, { %{$point} };
	my (%slot, @kept);
	foreach my $p ( @points ) {
		my $key = &ai_balance_thin_key($p->{'t'}, $now);
		if (!defined $key) { push @kept, $p; next; }
		next if $slot{$key}++;
		push @kept, $p;
	}
	return \@kept;
}

sub ai_code_history {
	my ($report) = @_;
	$report = &ai_balance_report() unless ref $report eq 'HASH';
	my $code = $report->{'code'};
	return [] unless ref $code eq 'HASH' && ref $code->{'points'} eq 'ARRAY';
	return $code->{'points'};
}

# Seed the growth history from the QA night's own long trend, so a house that
# has been counting for months draws that history at once instead of starting
# empty until two hourly samples land. The file is the one qa/loc_nightly.sh
# appends; a machine without it seeds nothing.
sub ai_code_seed {
	my ($file) = @_;
	$file = &subs::home('~/jawnos-qa') . '/reports/loc/trend.jsonl' unless defined $file && length $file;
	open(my $fh, '<', $file) or return [];
	my %by;
	while (defined(my $line = <$fh>)) {
		my $row = eval { decode_json($line) };
		next unless ref $row eq 'HASH';
		my ($y, $mo, $d, $h, $mi, $s) = ($row->{'stamp'} // '') =~ /^(\d{4})(\d{2})(\d{2})T(\d{2})(\d{2})(\d{2})Z$/;
		next unless $y;
		my $code = $row->{'authored_code'};
		next unless defined $code && $code =~ /^\d+$/;
		my %point = ( t => timegm($s, $mi, $h, $d, $mo - 1, $y) * 1000, v => $code + 0 );
		my $files = $row->{'authored_files'};
		$point{'f'} = $files + 0 if defined $files && $files =~ /^\d+$/;
		$point{'sha'} = $row->{'sha'} if defined $row->{'sha'} && length $row->{'sha'};
		$point{'dirty'} = 1 if $row->{'dirty'};
		# a later line for the same stamp wins, as the QA reader does
		$by{ $point{'t'} } = \%point;
	}
	close $fh;
	return [ map { $by{$_} } sort { $a <=> $b } keys %by ];
}

# Count the checkout and record the point in the shared row. The count script is
# the same one the nightly QA job runs, so the panel and a person read the same
# number; a machine without a git checkout has nothing to count and says so.
sub ai_code_capture {
	my ($now, $opts) = @_;
	$opts ||= {};
	$now = &subs::rightNow() unless defined $now && $now =~ /^\d+$/;
	my $root = (defined $opts->{'root'} && length $opts->{'root'}) ? $opts->{'root'} : $CODE_ROOT;
	return { ok => 0, error => 'no checkout' } unless defined $root && length $root;
	my $script = File::Spec->catfile($root, 'scripts', 'loc.pl');
	return { ok => 0, error => 'no loc.pl' } unless -f $script;
	return { ok => 0, error => 'not a git checkout' } unless -e File::Spec->catdir($root, '.git');
	my $run = eval {
		&subs::subprocessor_command([$^X, $script, '--json'], {
			name => 'ai code count', cwd => $root, warranty => '90s', stderr => 'inherit',
		});
	};
	return { ok => 0, error => 'the count did not run' } unless ref $run eq 'HASH' && $run->{'ok'};
	my $count = &ai_code_parse($run->{'output'});
	return { ok => 0, error => ($run->{'timed_out'} ? 'the count timed out' : 'the count failed') } unless $count;
	# Name the tree: loc.pl reads tracked files as they are on disk, so a dirty
	# checkout is counting edits nobody committed.
	my $head = eval {
		&subs::subprocessor_command(['git', '-C', $root, 'rev-parse', '--short', 'HEAD'], {
			name => 'ai code head', cwd => $root, warranty => '15s', stderr => 'inherit',
		});
	};
	my $sha = (ref $head eq 'HASH' && $head->{'ok'}) ? ($head->{'output'} // '') : '';
	my $status = eval {
		&subs::subprocessor_command(['git', '-C', $root, 'status', '--porcelain'], {
			name => 'ai code status', cwd => $root, warranty => '15s', stderr => 'inherit',
		});
	};
	my $dirty = (ref $status eq 'HASH' && $status->{'ok'} && length($status->{'output'} // '')) ? 1 : 0;
	my $cur = &ai_balance_report();
	my $old = (ref $cur->{'code'} eq 'HASH') ? $cur->{'code'}{'points'} : undef;
	$old = &ai_code_seed() if ref $old ne 'ARRAY' || !@{$old};
	my $points = &ai_code_merge($old, &ai_code_point($count, $now, $sha, $dirty), $now);
	my $code = { at => $now, points => $points };
	my $found = eval { &subs::db_select_simple('ai_balance_reading', ['uuid'], { uuid => 'ai_balance_reading' }) };
	my $existing = $found ? $found->hashes->[0] : undef;
	if ($existing && $existing->{'uuid'}) {
		# One key, one statement: a balance read running beside this cannot be
		# overwritten by the count, and a crash leaves the old history intact.
		&subs::db_query(
			"update ai_balance_reading set data = json_set(data, '\$.code', json(?)), timestamp = ?, server_time = ?"
				. " where uuid = 'ai_balance_reading' and json_valid(data)",
			encode_json($code), $now, $now
		);
	}
	else {
		my $doc = { %{$cur} };
		$doc->{'code'} = $code;
		&subs::db_insert('ai_balance_reading', {
			uuid        => 'ai_balance_reading',
			data        => encode_json($doc),
			timestamp   => $now,
			server_time => $now,
		});
	}
	&ai_balance_push($now);
	return { ok => 1, at => $now, code => $count->{'code'}, files => $count->{'files'} };
}

# Sample the count no more often than once an hour. Called by ai_balance_refresh
# on the elected balance reader, so one machine counts for the house.
sub ai_code_refresh {
	my ($now, $opts) = @_;
	$opts ||= {};
	$now = &subs::rightNow() unless defined $now && $now =~ /^\d+$/;
	my $cur = &ai_balance_report();
	my $at = (ref $cur->{'code'} eq 'HASH') ? ($cur->{'code'}{'at'} || 0) : 0;
	return 0 if $at > 0 && ($now - $at) < $CODE_SAMPLE_MS && !$opts->{'force'};
	my $res = &ai_code_capture($now, $opts);
	return (ref $res eq 'HASH' && $res->{'ok'}) ? 1 : 0;
}

# One window of the growth line: the authored lines between the first and the
# last sample the window covers, and the pace that implies.
sub ai_code_window {
	my ($points, $window, $now) = @_;
	$window = '1d' unless defined $window && grep { $_ eq $window } @CODE_WINDOWS;
	$now = &subs::rightNow() unless defined $now;
	my $span = &ai_window_span_ms($window, $now);
	my $edges = &ai_balance_edges($window, $now);
	my $start = @{$edges} ? $edges->[0]{'start'} : $now - $span;
	my @all = sort { $a->{'t'} <=> $b->{'t'} }
		grep { ref $_ eq 'HASH' && defined $_->{'t'} && defined $_->{'v'} && $_->{'t'} <= $now }
		@{ ref $points eq 'ARRAY' ? $points : [] };
	my @in = grep { $_->{'t'} >= $start } @all;
	my $wd = { window => $window, span => $span, start => $start, now => $now, points => [] };
	return $wd unless @in;
	my @draw = @in;
	my ($anchor) = reverse grep { $_->{'t'} < $start } @all;
	if ($anchor && $in[0]{'t'} > $start) {
		my $dt = $in[0]{'t'} - $anchor->{'t'};
		my $v = $anchor->{'v'};
		$v += ($in[0]{'v'} - $anchor->{'v'}) * (($start - $anchor->{'t'}) / $dt) if $dt > 0;
		unshift @draw, { t => $start, v => $v };
	}
	my $first = $draw[0];
	my $last = $draw[-1];
	my $hours = ($last->{'t'} - $first->{'t'}) / 3600000;
	my $growth = $last->{'v'} - $first->{'v'};
	$wd->{'points'} = \@draw;
	$wd->{'first'} = $first;
	$wd->{'last'} = $last;
	$wd->{'hours'} = $hours;
	$wd->{'growth'} = $growth;
	$wd->{'per_day'} = $hours > 0 ? $growth / $hours * 24 : undef;
	$wd->{'code'} = $last->{'v'};
	$wd->{'files'} = $last->{'f'};
	return $wd;
}

# One bar per clock unit, carrying the net change observed inside it. The
# change between two readings is booked to the bar that holds the later one,
# the same way a long balance gap is.
sub ai_code_buckets {
	my ($points, $window, $now) = @_;
	$window = '1d' unless defined $window && grep { $_ eq $window } @CODE_WINDOWS;
	$now = &subs::rightNow() unless defined $now;
	my $edges = &ai_balance_edges($window, $now);
	my @buckets = map {
		{ start => $_->{'start'}, end => $_->{'end'}, key => $_->{'key'}, label => $_->{'label'}, gain => 0, code => undef }
	} @{$edges};
	my %out = ( window => $window, count => scalar @buckets, buckets => \@buckets,
		samples => 0, total => 0, max_pos => 0, max_neg => 0, now => $now );
	return \%out unless @buckets;
	my $first = $buckets[0]{'start'};
	my @all = sort { $a->{'t'} <=> $b->{'t'} }
		grep { ref $_ eq 'HASH' && defined $_->{'t'} && defined $_->{'v'} && $_->{'t'} <= $now }
		@{ ref $points eq 'ARRAY' ? $points : [] };
	my @in = grep { $_->{'t'} >= $first } @all;
	my @draw = @in;
	my ($anchor) = reverse grep { $_->{'t'} < $first } @all;
	if ($anchor && @in && $in[0]{'t'} > $first) {
		my $dt = $in[0]{'t'} - $anchor->{'t'};
		my $v = $anchor->{'v'};
		$v += ($in[0]{'v'} - $anchor->{'v'}) * (($first - $anchor->{'t'}) / $dt) if $dt > 0;
		unshift @draw, { t => $first, v => $v };
	}
	for my $i ( 1 .. $#draw ) {
		my $delta = $draw[$i]{'v'} - $draw[ $i - 1 ]{'v'};
		my $t = $draw[$i]{'t'};
		my ($bucket) = grep { $_->{'start'} < $t && $t <= $_->{'end'} } @buckets;
		$bucket ||= $buckets[-1] if $t > $buckets[-1]{'end'};
		$bucket ||= $buckets[0];
		$bucket->{'gain'} += $delta;
		$bucket->{'code'} = $draw[$i]{'v'};
	}
	my ($total, $max_pos, $max_neg) = (0, 0, 0);
	foreach my $bucket ( @buckets ) {
		my $gain = $bucket->{'gain'} || 0;
		$total += $gain;
		$max_pos = $gain if $gain > $max_pos;
		$max_neg = -$gain if $gain < -$max_neg;
	}
	$out{'samples'} = scalar @in;
	$out{'total'} = $total;
	$out{'max_pos'} = $max_pos;
	$out{'max_neg'} = $max_neg;
	return \%out;
}

# The windows the card draws: a line for the authored count and bars for the net
# change in each clock unit. Nothing here calls a provider or the count script;
# it reads the history the elected reader already stored.
sub ai_code_chart {
	my ($report, $now) = @_;
	$report = &ai_balance_report() unless ref $report eq 'HASH';
	$now = &subs::rightNow() unless defined $now;
	my $points = &ai_code_history($report);
	my @valid = sort { $a->{'t'} <=> $b->{'t'} }
		grep { ref $_ eq 'HASH' && defined $_->{'t'} && defined $_->{'v'} } @{$points};
	my $last = @valid ? $valid[-1] : undef;
	my %windows;
	foreach my $window ( @CODE_WINDOWS ) {
		my $line = &ai_code_window(\@valid, $window, $now);
		my $bars = &ai_code_buckets(\@valid, $window, $now);
		$windows{$window} = { line => $line, bars => $bars };
	}
	my $code = (ref $report->{'code'} eq 'HASH') ? $report->{'code'} : {};
	my $zone = localtime();
	return {
		at           => $code->{'at'} || ($last ? $last->{'t'} : 0),
		code         => $last ? $last->{'v'} : undef,
		files        => $last ? $last->{'f'} : undef,
		sha          => $last ? $last->{'sha'} : undef,
		points       => \@valid,
		windows      => \%windows,
		windows_list => [ @CODE_WINDOWS ],
		tz           => ref $zone ? $zone->strftime('%Z') : '',
	};
}

# The net change per bar, drawn above and below a zero line so a night that
# removed lines is visible rather than flattened to nothing.
sub ai_code_bars {
	my ($bars, $width, $height) = @_;
	$width ||= 320;
	$height ||= 48;
	my $buckets = (ref $bars eq 'HASH' && ref $bars->{'buckets'} eq 'ARRAY') ? $bars->{'buckets'} : [];
	my $count = scalar @{$buckets};
	return '' unless $count;
	my $max_pos = (ref $bars eq 'HASH') ? ($bars->{'max_pos'} || 0) : 0;
	my $max_neg = (ref $bars eq 'HASH') ? ($bars->{'max_neg'} || 0) : 0;
	my $range = $max_pos + $max_neg;
	return '' unless $range > 0;
	my $top = 3;
	my $bottom = $height - 1;
	my $plot = $width / $count;
	my $gap = $plot > 6 ? 1.5 : 0.5;
	my $zero = $top + ($max_pos / $range) * ($bottom - $top);
	my @rects;
	for my $i ( 0 .. $count - 1 ) {
		my $bucket = $buckets->[$i];
		my $gain = $bucket->{'gain'} || 0;
		next unless abs($gain) > 0.000001;
		my ($y, $h);
		if ($gain > 0) {
			$h = $max_pos > 0 ? ($gain / $max_pos) * ($zero - $top) : 0;
			$h = 0.8 if $h < 0.8;
			$y = $zero - $h;
		}
		else {
			$h = $max_neg > 0 ? (-$gain / $max_neg) * ($bottom - $zero) : 0;
			$h = 0.8 if $h < 0.8;
			$y = $zero;
		}
		my $x = $i * $plot + $gap / 2;
		my $w = $plot - $gap;
		my $label = $bucket->{'label'} // '';
		push @rects, sprintf(
			'<rect class="%s" data-bk="%s" data-label="%s" data-gain="%d" x="%.2f" y="%.2f" width="%.2f" height="%.2f" rx="%.2f"><title>%s: %+d</title></rect>',
			($gain > 0 ? 'gain' : 'loss'), xml_escape($bucket->{'key'} // ''), xml_escape($label), $gain,
			$x, $y, $w, $h, ($w < 3 ? 0 : 1), xml_escape($label), $gain
		);
	}
	my $base = sprintf('<line x1="0" y1="%.1f" x2="%d" y2="%.1f" stroke="currentColor" stroke-opacity="0.18" stroke-width="1" vector-effect="non-scaling-stroke"/>', $zero, $width, $zero);
	return '<svg class="balance_bars code_bars" viewBox="0 0 ' . $width . ' ' . $height . '" preserveAspectRatio="none" aria-hidden="true">'
		. $base . join('', @rects) . '</svg>';
}

1;
