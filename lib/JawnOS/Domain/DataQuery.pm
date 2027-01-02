package subs;

# DataQuery: the typed read engine behind a general data question.
#
# A caller (the Guide action, a future report) hands over a small plan, never a
# SQL string: which catalogued table, which metric, which columns, filters, a
# range, a grouping, an order and a limit. Every table and column is checked
# against DataCatalog before any SQL exists; only a name the live schema already
# returned is ever quoted, and every caller value is bound. A plan carrying an
# unknown table, column, metric, operator, order direction or key is refused by
# name instead of being interpreted.
#
# The public shape:
#   data_query_run($plan, %opts)  -> { ok, columns, rows, row_count, truncated,
#                                      provenance, error } (executes)
#   data_query_sql($plan)         -> { ok, sql, bind, error } (builds only)
#   data_query_plan_refine($previous, { from, to })
#                                 -> the previous plan with its range moved, or
#                                    undef when it cannot carry one
#   data_query_prompt_facts()     -> compact plan/table/unit summary for a prompt
#
# A refusal names the catalogue's own spelling for what it could not find
# (valid tables, that table's columns, the metrics) in a bounded line, so a
# model corrects in one step instead of guessing again.
#
# Plan:
#   { table => 'appointments',
#     metric => 'count'|'rows'|'sum'|'avg'|'min'|'max'|'duration',
#     column => 'duration',
#     filters => [ { column => 'app', op => '=', value => 'x' } ],
#     range => { column => 'timestamp', from => ..., to => ... },
#     group => [ 'app' ],
#     order => { column => 'timestamp', dir => 'desc' },
#     limit => 50 }
#
# `duration` is the elapsed span of a table that carries both `timestamp` and
# `stop_timestamp`: SUM(MAX(0, stop_timestamp - timestamp)) in milliseconds.
# It takes no column (the two columns are named by the metric) and honours the
# same filters, range, group, order and limit as every other metric. A table
# missing either column is refused by name.
#
# Allowed filter ops: = != < <= > >= in like not_like. `in` takes an arrayref;
# `like`/`not_like` take a string. The default limit is 50 and the hard cap is
# 200; the executor fetches one extra row so `truncated` is honest.
#
# Time/unit coercion follows the hints DataCatalog already carries: an `epoch_ms`
# column accepts epoch seconds/milliseconds, `YYYY-MM-DDTHH:MM:SSZ` or
# `YYYY-MM-DD` and is stored as milliseconds; a `duration` (ms) or money column
# accepts a number. A value that does not fit its column is a named error.
#
# Privacy is a row gate, not the model's job. `%opts` may carry `app_allow` (an
# arrayref of app names) - an `app IN (...)` predicate is added when the table
# has an `app` column - and `visible_app` (a coderef) which drops rows after the
# read. A table without an `app` column has no row-level gate.
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';

use Time::Local qw(timegm);
use JSON::PP ();
use Encode ();

our $DATA_QUERY_PROMPT_FACTS;

my %DATA_QUERY_METRIC = map { $_ => 1 } qw(count rows sum avg min max duration);
my %DATA_QUERY_OP = map { $_ => 1 } qw(= != < <= > >= in like not_like);
my %DATA_QUERY_PLAN_KEY = map { $_ => 1 } qw(table metric column filters range group order limit);
my %DATA_QUERY_FILTER_KEY = map { $_ => 1 } qw(column op value);
my %DATA_QUERY_RANGE_KEY = map { $_ => 1 } qw(column from to);
my %DATA_QUERY_ORDER_KEY = map { $_ => 1 } qw(column dir);

my $DATA_QUERY_LIMIT_DEFAULT = 50;
my $DATA_QUERY_LIMIT_MAX = 200;

# A refusal names the catalogue's own names so a model corrects in one step; a
# long schema is cut, never dumped into a prompt or a ledger row.
my $DATA_QUERY_ERROR_MAX = 700;
my $DATA_QUERY_TABLE_LIST_MAX = 30;
my $DATA_QUERY_COLUMN_LIST_MAX = 24;

# --- the public entry points -------------------------------------------------

# Execute a validated plan. The result always carries every key, so a caller can
# read `error` without a second test; `provenance` records the SQL that ran.
sub data_query_run($plan, %opts) {
	my $built = _data_query_build($plan, \%opts);
	unless ($built->{'ok'}) {
		return {
			ok => 0, columns => [], rows => [], row_count => 0,
			truncated => 0, provenance => {}, error => $built->{'error'},
		};
	}

	my $db = ref $opts{'db'} ? $opts{'db'} : (&subs::database_grabber())[0];
	return _data_query_result_error($built, 'the database is not available')
		unless $db;

	my $engine = eval { $db->can('engine') ? ($db->engine // '') : '' } // '';
	my $use_ir = ($engine eq 'jawnql' && $db->can('_run_ir')) ? 1 : 0;
	$built->{'provenance'}{'engine'} = $use_ir ? 'jawnql' : 'sqlite';
	my $results = $use_ir
		? eval { $db->_run_ir($built->{'ir'}, { columns => $built->{'ir_columns'} }) }
		: eval { $db->query($built->{'sql'}, @{ $built->{'bind'} }) };
	return _data_query_result_error($built, 'query failed: ' . _data_query_error_text($@))
		if $@ || !$results;

	my $all = eval { $results->hashes };
	return _data_query_result_error($built, 'query failed: ' . _data_query_error_text($@))
		if $@;

	# The SQL asks for limit+1 so `truncated` means "there was another row", not
	# "the caller happened to land on the cap". `hashes` returns a Mojo::Collection
	# (or an arrayref), both of which list-dereference.
	my @rows = $all ? @$all : ();
	my $truncated = 0;
	if (@rows > $built->{'limit'}) {
		$truncated = 1;
		@rows = @rows[ 0 .. $built->{'limit'} - 1 ];
	}

	# The row-level visibility gate; SQL already restricted which apps could be
	# read when app_allow was given, and this drops anything the caller's own
	# visibility rule still refuses.
	my $dropped = 0;
	if (ref $opts{'visible_app'} eq 'CODE' && $built->{'has_app'}) {
		my @kept;
		for my $row (@rows) {
			if (exists $row->{'app'} && !$opts{'visible_app'}->($row->{'app'})) {
				$dropped++;
				next;
			}
			push @kept, $row;
		}
		@rows = @kept;
	}

	my %provenance = %{ $built->{'provenance'} };
	$provenance{'dropped'} = $dropped if $dropped;

	return {
		ok         => 1,
		columns    => $built->{'columns'},
		rows       => \@rows,
		row_count  => scalar @rows,
		truncated  => $truncated ? 1 : 0,
		provenance => \%provenance,
		error      => undef,
	};
}

# Build the SQL and binds without touching the database. Tests and logs use this
# to prove what the engine would run, and the Guide's action can show it.
sub data_query_sql($plan) {
	my $built = _data_query_build($plan, {});
	return {
		ok => 0, sql => undef, bind => [],
		error => $built->{'error'},
	} unless $built->{'ok'};
	return {
		ok => 1, sql => $built->{'sql'}, bind => $built->{'bind'},
		error => undef,
	};
}

# A compact block for the Guide's system prompt: the plan shape, the main tables
# and their columns, the house words DataCatalog maps, and the unit/time hints.
# Kept well under 2 KB and cached: the catalogue reads are PRAGMA-only and this
# is asked once per process.
sub data_query_prompt_facts() {
	return $DATA_QUERY_PROMPT_FACTS if defined $DATA_QUERY_PROMPT_FACTS;

	my @main = qw(
		appointments appointments_timeofday notes people settings mailbox warehouse
		staged_appointments continent usage_sessions store_shift tickets devices
	);
	my @tables;
	for my $table (@main) {
		my $spec = &subs::data_catalog_table($table) or next;
		my @columns = map { $_->{'name'} } @{ $spec->{'columns'} || [] };
		next unless @columns;
		# Eight columns keeps the block useful without naming every LONGTEXT
		# bookkeeping field the model never asks about.
		@columns = @columns[ 0 .. 7 ] if @columns > 8;
		push @tables, $table . '(' . join(',', @columns) . ')';
	}

	my %synonym;
	for my $word (qw(person appointment calendar money place note task measure device)) {
		my $hits = &subs::data_catalog_search($word);
		next unless ref $hits eq 'ARRAY' && @$hits;
		my $table = $hits->[0]->{'table'};
		$synonym{$word} = $table if defined $table && length $table;
	}

	my $text = 'Data query plan: {table, metric: count|rows|sum|avg|min|max|duration, column, '
		. 'filters:[{column,op,value}], range:{column,from,to}, group:[column], '
		. 'order:{column,dir}, limit}. '
		. 'duration sums MAX(0, stop_timestamp - timestamp) in ms and takes no column. '
		. 'Ops: = != < <= > >= in like not_like; in takes an array. '
		. 'limit defaults to 50, max 200. '
		. 'Tables: ' . join(' ', @tables) . '. '
		. 'House words: ' . join(', ', map { $_ . '=' . $synonym{$_} } sort keys %synonym) . '. '
		. 'Units/time: timestamp/created/... are epoch ms; duration/idle_ms are ms; '
		. 'total/amount/balance are dollars. appointments_timeofday.avg_start_min is '
		. 'minutes after midnight for one app and kind. steps_daily is one row per '
		. 'day of the person\'s steps (day, steps, readings), house walking '
		. 'included. steps_per_session is one row per action session '
		. '(steps_best, estimated); steps_best is measured or an estimate, '
		. 'say about. steps_in_session '
		. 'is one row per reading with its session. A date accepts epoch ms, ISO Z, '
		. 'or YYYY-MM-DD. Read-only: never insert, update or delete.';

	$DATA_QUERY_PROMPT_FACTS = $text;
	return $text;
}

# --- validation and SQL ------------------------------------------------------

# Validate the plan and return either { ok => 0, error } or a built statement:
# { ok, sql, bind, columns, limit, has_app, provenance }. Nothing here executes;
# data_query_run is the only caller that does.
sub _data_query_build($plan, $opts) {
	$opts = {} unless ref $opts eq 'HASH';
	return _data_query_fail('a query plan must be a hash')
		unless ref $plan eq 'HASH';

	for my $key (sort keys %$plan) {
		return _data_query_fail("unknown plan key '$key'")
			unless $DATA_QUERY_PLAN_KEY{$key};
	}

	my $table = $plan->{'table'};
	unless (defined $table && !ref $table && length $table) {
		my $valid = _data_query_valid_tables($DATA_QUERY_TABLE_LIST_MAX);
		return _data_query_fail('the plan needs a table'
			. (length $valid ? '; valid tables: ' . $valid : ''));
	}
	my $table_spec = &subs::data_catalog_table($table)
		or return _data_query_fail(_data_query_unknown_table($table));

	my $metric = lc($plan->{'metric'} // 'rows');
	return _data_query_fail(_data_query_unknown_metric($metric))
		unless $DATA_QUERY_METRIC{$metric};

	my $column = $plan->{'column'};
	my $column_spec;
	if (defined $column && length $column) {
		$column_spec = _data_query_column($table, $column)
			or return _data_query_fail(_data_query_unknown_column($table, $column));
	}
	if ($metric =~ /\A(?:sum|avg|min|max)\z/ && !$column_spec) {
		return _data_query_fail("metric '$metric' needs a column; valid columns: "
			. _data_query_valid_columns($table, $DATA_QUERY_COLUMN_LIST_MAX));
	}
	if ($metric eq 'duration') {
		return _data_query_fail("metric 'duration' does not take a column")
			if defined $column && length $column;
		_data_query_column($table, 'timestamp')
			or return _data_query_fail("metric 'duration' needs a timestamp column on table '$table'; valid columns: "
				. _data_query_valid_columns($table, $DATA_QUERY_COLUMN_LIST_MAX));
		_data_query_column($table, 'stop_timestamp')
			or return _data_query_fail("metric 'duration' needs a stop_timestamp column on table '$table'; valid columns: "
				. _data_query_valid_columns($table, $DATA_QUERY_COLUMN_LIST_MAX));
	}

	my @where;
	my @bind;
	my @where_ir;

	# Filters
	my $filters = $plan->{'filters'};
	if (defined $filters) {
		return _data_query_fail("'filters' must be an array")
			unless ref $filters eq 'ARRAY';
		for my $filter (@$filters) {
			my $error = _data_query_filter($table, $filter, \@where, \@bind, \@where_ir);
			return _data_query_fail($error) if defined $error;
		}
	}

	# Range
	my $range = $plan->{'range'};
	if (defined $range) {
		return _data_query_fail("'range' must be a hash")
			unless ref $range eq 'HASH';
		for my $key (sort keys %$range) {
			return _data_query_fail("unknown range key '$key'")
				unless $DATA_QUERY_RANGE_KEY{$key};
		}
		my $range_col = $range->{'column'};
		return _data_query_fail('the range needs a column')
			unless defined $range_col && !ref $range_col && length $range_col;
		my $range_spec = _data_query_column($table, $range_col)
			or return _data_query_fail(_data_query_unknown_column($table, $range_col));
		return _data_query_fail("range on '$range_col' needs from or to")
			unless defined $range->{'from'} || defined $range->{'to'};
		my $quote = _data_query_quote($range_col);
		for my $end (qw(from to)) {
			next unless defined $range->{$end};
			my ($ok, $value) = _data_query_value($range_spec, $range->{$end});
			return _data_query_fail($value) unless $ok;
			push @where, $quote . ($end eq 'from' ? ' >= ?' : ' <= ?');
			push @where_ir, {
				type  => 'binary',
				op    => ($end eq 'from' ? 'Ge' : 'Le'),
				left  => { type => 'column', name => $range_col },
				right => { type => 'literal', value => $value },
			};
			push @bind, $value;
		}
	}

	# Grouping
	my @group;
	my $group = $plan->{'group'};
	if (defined $group) {
		return _data_query_fail("'group' must be an array")
			unless ref $group eq 'ARRAY';
		my %seen;
		for my $name (@$group) {
			return _data_query_fail('a group column must be a name')
				unless defined $name && !ref $name && length $name;
			_data_query_column($table, $name)
				or return _data_query_fail(_data_query_unknown_column($table, $name));
			next if $seen{$name}++;
			push @group, $name;
		}
		if (@group && $metric eq 'rows') {
			return _data_query_fail("group needs a count/sum/avg/min/max metric");
		}
	}

	# The row-level app scope: only a table that carries `app` can be narrowed.
	my $has_app = _data_query_column($table, 'app') ? 1 : 0;
	my $app_scope = 0;
	if ($has_app && ref $opts->{'app_allow'} eq 'ARRAY') {
		$app_scope = 1;
		my @allowed = @{ $opts->{'app_allow'} };
		if (@allowed) {
			push @where, _data_query_quote('app')
				. ' IN (' . join(', ', ('?') x @allowed) . ')';
			push @bind, @allowed;
			my @eq = map { {
				type  => 'binary', op => 'Eq',
				left  => { type => 'column', name => 'app' },
				right => { type => 'literal', value => $_ },
			} } @allowed;
			my $expr = shift @eq;
			$expr = { type => 'binary', op => 'Or', left => $expr, right => $_ } for @eq;
			push @where_ir, $expr;
		}
		else {
			# An empty allowlist must read nothing, and `IN ()` is not SQL.
			push @where, '0 = 1';
			push @where_ir, {
				type  => 'binary', op => 'Eq',
				left  => { type => 'literal', value => 1 },
				right => { type => 'literal', value => 0 },
			};
		}
	}

	# The select list, in output order: group columns first, then the metric.
	my @select;
	push @select, map { _data_query_quote($_) } @group;
	my @columns = @group;
	my $alias;
	my $agg_expr;
	if ($metric eq 'rows') {
		push @select, '*';
		@columns = map { $_->{'name'} } @{ $table_spec->{'columns'} || [] };
	}
	elsif ($metric eq 'count') {
		$alias = 'count';
		$agg_expr = {
			type => 'aggregate', kind => 'Count',
			expr => { type => 'literal', value => 1 },
		};
		push @select, 'count(*) AS ' . _data_query_quote($alias);
		push @columns, $alias;
	}
	elsif ($metric eq 'duration') {
		# The one metric whose two columns are named by the metric itself. The
		# clamp keeps a reversed or equal pair at zero instead of subtracting a
		# negative span; SUM skips a row whose stop is NULL (never stopped).
		$alias = 'duration_ms';
		# SUM(MAX(0, stop_timestamp - timestamp)): Sum over the scalar max of
		# zero and the span, so a reversed pair contributes nothing.
		$agg_expr = {
			type => 'aggregate', kind => 'Sum',
			expr => {
				type => 'function', name => 'max', distinct => 0,
				args => [
					{ type => 'literal', value => 0 },
					{
						type  => 'binary', op => 'Sub',
						left  => { type => 'column', name => 'stop_timestamp' },
						right => { type => 'column', name => 'timestamp' },
					},
				],
			},
		};
		push @select, 'SUM(MAX(0, ' . _data_query_quote('stop_timestamp') . ' - '
			. _data_query_quote('timestamp') . ')) AS ' . _data_query_quote($alias);
		push @columns, $alias;
	}
	else {
		$alias = _data_query_alias($metric, $column);
		$agg_expr = {
			type => 'aggregate', kind => ucfirst($metric),
			expr => { type => 'column', name => $column },
		};
		push @select, uc($metric) . '(' . _data_query_quote($column) . ') AS '
			. _data_query_quote($alias);
		push @columns, $alias;
	}

	# Ordering: a catalogued column or one of the selected aggregate aliases.
	my ($order_column, $order_dir);
	my $order = $plan->{'order'};
	if (defined $order) {
		return _data_query_fail("'order' must be a hash")
			unless ref $order eq 'HASH';
		for my $key (sort keys %$order) {
			return _data_query_fail("unknown order key '$key'")
				unless $DATA_QUERY_ORDER_KEY{$key};
		}
		$order_column = $order->{'column'};
		return _data_query_fail('the order needs a column')
			unless defined $order_column && !ref $order_column && length $order_column;
		my $known = _data_query_column($table, $order_column)
			|| (defined $alias && $order_column eq $alias);
		return _data_query_fail("unknown order column '$order_column' on table '$table'"
				. _data_query_column_hint($table))
			unless $known;
		$order_dir = lc($order->{'dir'} // 'asc');
		$order_dir = 'asc' if $order_dir eq '';
		return _data_query_fail("unknown order direction '$order_dir'")
			unless $order_dir eq 'asc' || $order_dir eq 'desc';
	}

	my $limit = _data_query_limit($plan->{'limit'});

	my $sql = 'SELECT ' . join(', ', @select) . ' FROM ' . _data_query_quote($table);
	$sql .= ' WHERE ' . join(' AND ', @where) if @where;
	$sql .= ' GROUP BY ' . join(', ', map { _data_query_quote($_) } @group) if @group;
	$sql .= ' ORDER BY ' . _data_query_quote($order_column) . ' ' . uc($order_dir)
		if defined $order_column;
	$sql .= ' LIMIT ?';

	# One past the limit proves whether more rows existed.
	my @all_bind = (@bind, $limit + 1);

	# Lower the validated plan to the same typed logical query IR the engine's
	# SQL lowering and DB.pm's corpus-subset parser build. The jawnql engine
	# runs this through the adapter's IR executor; SQLite keeps the SQL above.
	my $where_expr;
	for my $expr (@where_ir) {
		$where_expr = $where_expr
			? { type => 'binary', op => 'And', left => $where_expr, right => $expr }
			: $expr;
	}
	my $ir = { plan => 'scan', table => $table, columns => [] };
	$ir = { plan => 'filter', input => $ir, predicate => $where_expr } if $where_expr;
	if (defined $agg_expr) {
		my @group_ir = map { { type => 'column', name => $_ } } @group;
		$ir = {
			plan     => 'aggregate', input => $ir,
			group_by => \@group_ir,
			aggs     => [ $agg_expr ],
		};
		$ir = {
			plan    => 'project',
			input   => $ir,
			columns => [ @group_ir, $agg_expr ],
		};
	}
	if (defined $order_column) {
		my $order_expr = (defined $alias && $order_column eq $alias)
			? $agg_expr
			: { type => 'column', name => $order_column };
		$ir = {
			plan  => 'order',
			input => $ir,
			keys  => [ { expr => $order_expr, desc => ($order_dir eq 'desc' ? 1 : 0) } ],
		};
	}
	$ir = { plan => 'limit', input => $ir, limit => $limit + 1, offset => 0 };

	return {
		ok      => 1,
		sql     => $sql,
		bind    => \@all_bind,
		columns => \@columns,
		limit   => $limit,
		has_app => $has_app,
		ir        => $ir,
		ir_columns => \@columns,
		provenance => {
			table   => $table,
			metric  => $metric,
			column  => $column,
			filters => $plan->{'filters'} || [],
			range   => $plan->{'range'},
			group   => \@group,
			order   => defined $order_column
				? { column => $order_column, dir => $order_dir } : undef,
			limit   => $limit,
			app_scope => $app_scope,
			sql     => $sql,
			bind    => \@all_bind,
		},
	};
}

# One filter turns into one predicate, or a named error. `in` needs an arrayref,
# `like`/`not_like` a string, and every other op a single coerced value.
sub _data_query_filter($table, $filter, $where, $bind, $where_ir) {
	$where_ir = [] unless ref $where_ir eq 'ARRAY';
	return 'each filter must be a hash' unless ref $filter eq 'HASH';
	for my $key (sort keys %$filter) {
		return "unknown filter key '$key'" unless $DATA_QUERY_FILTER_KEY{$key};
	}
	my $column = $filter->{'column'};
	return 'a filter needs a column'
		unless defined $column && !ref $column && length $column;
	my $spec = _data_query_column($table, $column)
		or return _data_query_unknown_column($table, $column);
	my $op = lc($filter->{'op'} // '');
	return "unknown filter operator '$op'" unless $DATA_QUERY_OP{$op};
	return "filter on '$column' needs a value" unless exists $filter->{'value'};
	my $value = $filter->{'value'};
	my $quote = _data_query_quote($column);
	my $col_ir = { type => 'column', name => $column };

	if ($op eq 'in') {
		return "filter 'in' on '$column' needs an array"
			unless ref $value eq 'ARRAY';
		my @values;
		for my $item (@$value) {
			my ($ok, $normal) = _data_query_value($spec, $item);
			return $normal unless $ok;
			push @values, $normal;
		}
		if (@values) {
			push @$where, $quote . ' IN (' . join(', ', ('?') x @values) . ')';
			my @eq_ir = map { { type => 'binary', op => 'Eq', left => $col_ir, right => { type => 'literal', value => $_ } } } @values;
			my $in_ir = shift @eq_ir;
			$in_ir = { type => 'binary', op => 'Or', left => $in_ir, right => $_ } for @eq_ir;
			push @$where_ir, $in_ir;
			push @$bind, @values;
		}
		else {
			# An empty IN list matches nothing; `IN ()` is a syntax error.
			push @$where, '0 = 1';
			push @$where_ir, {
				type  => 'binary', op => 'Eq',
				left  => { type => 'literal', value => 1 },
				right => { type => 'literal', value => 0 },
			};
		}
		return undef;
	}

	if ($op eq 'like' || $op eq 'not_like') {
		return "filter '$op' on '$column' needs a string value"
			if ref $value || !defined $value;
		push @$where, $quote . ($op eq 'like' ? ' LIKE ?' : ' NOT LIKE ?');
		push @$bind, $value;
		my $like_ir = {
			type  => 'binary', op => 'Like',
			left  => $col_ir,
			right => { type => 'literal', value => $value },
		};
		push @$where_ir, ($op eq 'like' ? $like_ir : { type => 'unary', op => 'Not', expr => $like_ir });
		return undef;
	}

	my ($ok, $normal) = _data_query_value($spec, $value);
	return $normal unless $ok;
	my $sql_op = $op eq '!=' ? '<>' : $op;
	push @$where, $quote . " $sql_op ?";
	push @$bind, $normal;
	my $ir_op = {
		'=' => 'Eq', '!=' => 'Ne', '<' => 'Lt', '<=' => 'Le', '>' => 'Gt', '>=' => 'Ge',
	}->{$op};
	push @$where_ir, {
		type  => 'binary', op => $ir_op,
		left  => $col_ir,
		right => { type => 'literal', value => $normal },
	};
	return undef;
}

# A verified column spec, or undef. Every identifier passes through here first.
sub _data_query_column($table, $column) {
	return undef unless defined $column && !ref $column && length $column;
	return &subs::data_catalog_column($table, $column);
}

# Coerce one value for a column. Returns (1, value) or (0, named_error). An
# epoch-millisecond column is converted; a duration/money column must be a
# number; anything else is passed through as text.
sub _data_query_value($spec, $value) {
	my $name = $spec->{'table'} . '.' . $spec->{'name'};
	my $time = $spec->{'time'} // '';
	my $unit = $spec->{'unit'} // '';

	if ($time eq 'epoch_ms') {
		my ($ok, $out) = _data_query_epoch_ms($value);
		return $ok ? (1, $out) : (0, $name . ' ' . $out);
	}
	if ($time eq 'duration' || $unit eq 'dollars') {
		my ($ok, $out) = _data_query_numeric($value);
		return $ok ? (1, $out) : (0, $name . ' ' . $out);
	}
	return (0, $name . ' needs a value') unless defined $value && !ref $value;
	return (1, $value);
}

# `epoch_ms` accepts a 10+ digit epoch number (seconds or milliseconds), an ISO
# timestamp ending in Z, or a bare date. Everything becomes milliseconds. A
# 13+ digit number is already milliseconds; a 10-12 digit one is seconds.
sub _data_query_epoch_ms($value) {
	return (0, 'is not an epoch time or date')
		unless defined $value && !ref $value && length $value;
	my $text = $value;
	$text =~ s/\A\s+//;
	$text =~ s/\s+\z//;

	if ($text =~ /\A(\d{10,})(?:\.\d+)?\z/) {
		my $digits = $1;
		return (1, length($digits) >= 13 ? int($digits) : int($digits) * 1000);
	}
	if ($text =~ /\A(\d{4})-(\d{2})-(\d{2})[T ](\d{2}):(\d{2}):(\d{2})(?:\.\d+)?Z?\z/) {
		my ($y, $mo, $d, $h, $mi, $s) = ($1, $2, $3, $4, $5, $6);
		return (0, 'is not a valid date')
			unless _data_query_date_ok($y, $mo, $d, $h, $mi, $s);
		return (1, timegm($s, $mi, $h, $d, $mo - 1, $y) * 1000);
	}
	if ($text =~ /\A(\d{4})-(\d{2})-(\d{2})\z/) {
		my ($y, $mo, $d) = ($1, $2, $3);
		return (0, 'is not a valid date')
			unless _data_query_date_ok($y, $mo, $d, 0, 0, 0);
		return (1, timegm(0, 0, 0, $d, $mo - 1, $y) * 1000);
	}
	return (0, 'is not an epoch time or date');
}

sub _data_query_date_ok($year, $month, $day, $hour, $minute, $second) {
	return 0 unless $month >= 1 && $month <= 12;
	return 0 unless $day >= 1 && $day <= 31;
	return 0 unless $hour >= 0 && $hour <= 23;
	return 0 unless $minute >= 0 && $minute <= 59;
	return 0 unless $second >= 0 && $second <= 60;
	return 1;
}

sub _data_query_numeric($value) {
	return (0, 'is not a number')
		unless defined $value && !ref $value
			&& $value =~ /\A[-+]?(?:\d+(?:\.\d*)?|\.\d+)\z/;
	return (1, 0 + $value);
}

# The output name of an aggregate, e.g. sum_duration. Kept stable so an order
# plan can name it and a reader can recognise it.
sub _data_query_alias($metric, $column) {
	return $metric . '_' . $column;
}

# Default 50, hard cap 200. A missing or unusable limit is the default; anything
# over the cap is cut to it.
sub _data_query_limit($value) {
	return $DATA_QUERY_LIMIT_DEFAULT
		unless defined $value && !ref $value && $value =~ /\A\d+\z/;
	my $limit = int($value);
	return $DATA_QUERY_LIMIT_DEFAULT if $limit < 1;
	return $DATA_QUERY_LIMIT_MAX if $limit > $DATA_QUERY_LIMIT_MAX;
	return $limit;
}

# A catalogued identifier, safely quoted. The name is only ever one DataCatalog
# returned, but the quotes are escaped anyway so the helper is safe on its own.
sub _data_query_quote($name) {
	my $quoted = $name;
	$quoted =~ s/"/""/g;
	return '"' . $quoted . '"';
}

sub _data_query_fail($error) {
	my $text = (defined $error && length "$error") ? "$error" : 'the plan was refused';
	if (length($text) > $DATA_QUERY_ERROR_MAX) {
		$text = substr($text, 0, $DATA_QUERY_ERROR_MAX - 3) . '...';
	}
	return { ok => 0, error => $text, sql => undef, bind => [] };
}

# --- the catalogue's own names, for a one-step correction --------------------

# A bounded comma list: the first $max names, then how many were cut. Every
# refusal below uses this, so no schema ever reaches a prompt whole.
sub _data_query_brief_list($names, $max) {
	my @all = grep { defined $_ && !ref $_ && length $_ } @{ ref $names eq 'ARRAY' ? $names : [] };
	return '' unless @all;
	my $cap = (defined $max && $max > 0) ? $max : scalar @all;
	my @shown = @all > $cap ? @all[ 0 .. $cap - 1 ] : @all;
	my $text = join(', ', @shown);
	$text .= ' (and ' . (scalar(@all) - $cap) . ' more)' if @all > $cap;
	return $text;
}

sub _data_query_valid_tables($max) {
	my $tables = &subs::data_catalog_tables();
	return '' unless ref $tables eq 'ARRAY' && @$tables;
	# FTS5 shadow tables (appointments_fts_data, ..._config, ..._docsize,
	# ..._idx) and SQLite's own sqlite_* tables are not data-query targets; a
	# refusal hint that spent its bounded line on them crowded out the real
	# tables once the schema grew (job 00001416).
	my @valid = grep {
		defined $_ && !ref $_ && length $_
			&& $_ !~ /_fts_(?:data|idx|content|docsize|config)\z/
			&& $_ !~ /\Asqlite_/
	} @$tables;
	return '' unless @valid;
	return _data_query_brief_list(\@valid, $max);
}

sub _data_query_valid_columns($table, $max) {
	my $spec = &subs::data_catalog_table($table);
	return '' unless ref $spec eq 'HASH' && ref $spec->{'columns'} eq 'ARRAY';
	return _data_query_brief_list([ map { $_->{'name'} } @{ $spec->{'columns'} } ], $max);
}

# The tail of an unknown-column refusal: the table's own columns. Empty when the
# catalogue cannot answer, so the caller's sentence still reads whole.
sub _data_query_column_hint($table) {
	my $valid = _data_query_valid_columns($table, $DATA_QUERY_COLUMN_LIST_MAX);
	return length $valid ? '; valid columns: ' . $valid : '';
}

sub _data_query_unknown_table($table) {
	my $valid = _data_query_valid_tables($DATA_QUERY_TABLE_LIST_MAX);
	return "unknown table '$table'" . (length $valid ? '; valid tables: ' . $valid : '');
}

sub _data_query_unknown_column($table, $column) {
	return "unknown column '$column' on table '$table'" . _data_query_column_hint($table);
}

sub _data_query_unknown_metric($metric) {
	return "unknown metric '$metric'; valid metrics: "
		. join(', ', sort keys %DATA_QUERY_METRIC);
}

# --- refining the previous plan ---------------------------------------------

# A follow-up that only moves the period ("just this week's") refines the plan
# the previous turn ran instead of accepting the model's default table. The
# previous plan's table, metric, column, filters, group, order and limit
# survive; only the range moves. Returns a new plan, or undef when the previous
# plan cannot carry a range (unknown table, no time column) - the caller then
# runs the plan it already has, and the engine's refusal names what is wrong.
sub data_query_plan_refine($previous, $range) {
	return undef unless ref $previous eq 'HASH' && ref $range eq 'HASH';
	my ($from, $to) = ($range->{'from'}, $range->{'to'});
	return undef unless defined $from && defined $to
		&& !ref $from && !ref $to && length "$from" && length "$to";

	my %plan;
	for my $key (sort keys %$previous) {
		next unless $DATA_QUERY_PLAN_KEY{$key};
		$plan{$key} = $previous->{$key};
	}
	my $table = $plan{'table'};
	return undef unless defined $table && !ref $table && length $table;
	return undef unless &subs::data_catalog_table($table);

	my $column = _data_query_range_column($table, $plan{'range'}, "$from", "$to");
	return undef unless defined $column;

	$plan{'range'} = { column => $column, from => "$from", to => "$to" };
	return \%plan;
}

# Which column the moved range lands on. The previous range's own column wins
# when it can carry the new values: an epoch-millisecond column accepts both a
# date and an instant, and a plain date column accepts the planner's ISO dates.
# Otherwise the first epoch-millisecond column the table carries, or undef.
sub _data_query_range_column($table, $previous_range, $from, $to) {
	my $previous = ref $previous_range eq 'HASH' ? $previous_range->{'column'} : undef;
	if (defined $previous && !ref $previous && length $previous) {
		my $spec = &subs::data_catalog_column($table, $previous);
		if (ref $spec eq 'HASH') {
			my $date_only = $from =~ /\A\d{4}-\d{2}-\d{2}\z/
				&& $to =~ /\A\d{4}-\d{2}-\d{2}\z/;
			return $spec->{'name'}
				if ($spec->{'time'} // '') eq 'epoch_ms' || $date_only;
		}
	}
	for my $name (qw(timestamp created started opened_at server_time stop_timestamp)) {
		my $spec = &subs::data_catalog_column($table, $name);
		next unless ref $spec eq 'HASH' && ($spec->{'time'} // '') eq 'epoch_ms';
		return $spec->{'name'};
	}
	return undef;
}

# An execution failure still returns the full result shape, with the SQL that
# was attempted in provenance so a log can say what was refused.
sub _data_query_result_error($built, $error) {
	return {
		ok         => 0,
		columns    => $built->{'columns'} || [],
		rows       => [],
		row_count  => 0,
		truncated  => 0,
		provenance => $built->{'provenance'} || {},
		error      => $error,
	};
}

sub _data_query_error_text($error) {
	my $text = defined $error ? $error : '';
	$text =~ s/\s+/ /g;
	$text =~ s/\A\s+|\s+\z//g;
	$text = 'unknown database error' unless length $text;
	return $text;
}

# ---- the Guide/voice data action --------------------------------------------
# The one execution path for a `data` action, shared by the typed verb route and
# the spoken brain. The model's common shape mistakes are normalized before the
# engine validates; the engine's rows become the observation the Guide speaks,
# with durations and money formatted for a person. A refusal keeps the named
# error and the plan's keys, never its values, so the next report can say what
# was wrong without carrying an app name or date.
sub data_plan_normalize_action($action) {
	return {} unless ref $action eq 'HASH';
	my %plan = map { exists $action->{$_} ? ($_ => $action->{$_}) : () }
		qw(table metric column filters range group order limit);
	if (defined $plan{'metric'} && !ref $plan{'metric'} && lc($plan{'metric'}) eq 'duration') {
		delete $plan{'column'};
	}
	$plan{'filters'} = [ $plan{'filters'} ] if ref $plan{'filters'} eq 'HASH';
	$plan{'group'} = [ $plan{'group'} ]
		if defined $plan{'group'} && !ref $plan{'group'} && length $plan{'group'};
	return \%plan;
}

sub data_action_execute($action, %opts) {
	my $normalized = &data_plan_normalize_action($action);
	my %plan = %{ $normalized || {} };
	my $resolved = eval { &subs::data_plan_resolve_bounds(\%plan) };
	%plan = %{$resolved} if ref $resolved eq 'HASH';
	my $device = defined $opts{'device'} ? "$opts{'device'}" : (eval { &subs::device_setter() } || '');
	my $visible = $opts{'visible_app'};
	if (ref $visible ne 'CODE') {
		$visible = sub { eval { &Manager::help_app_visible($_[0], $device) } ? 1 : 0 };
	}
	my $r = eval { &subs::data_query_run(\%plan, { device => $device, visible_app => $visible }) };
	my $died = $@;
	unless (ref $r eq 'HASH' && $r->{'ok'}) {
		my $named = (ref $r eq 'HASH' && defined $r->{'error'})
			? "$r->{'error'}"
			: (defined $died && length $died ? $died : 'the query did not run');
		$named =~ s/\s+at\s+\S+\s+line\s+\d+\.?\s*$//;
		return {
			ok => 0,
			plan => \%plan,
			observation => 'Data query failed: ' . $named,
			error => $named,
			outcome => 'failed',
			terminal => 0,
		};
	}
	my $table = $plan{'table'} // '';
	$table = 'records' unless length $table;
	my $rows = ref $r->{'rows'} eq 'ARRAY' ? $r->{'rows'} : [];
	my $rc = defined $r->{'row_count'} ? $r->{'row_count'} : scalar @{$rows};
	my $obs = 'Read the ' . $table . ' table: ' . $rc . ' row' . ($rc == 1 ? '' : 's') . '.';
	my $cols = ref $r->{'columns'} eq 'ARRAY' ? $r->{'columns'} : [];
	$obs .= ' Columns: ' . join(', ', @{$cols}) . '.' if @{$cols};
	my $range = ref $plan{'range'} eq 'HASH' ? $plan{'range'} : undef;
	$obs .= ' From ' . $range->{'from'} . ' to ' . $range->{'to'} . '.'
		if $range && length($range->{'from'} // '') && length($range->{'to'} // '');
	my $prov = $r->{'provenance'};
	$obs .= ' ' . $prov if defined $prov && !ref $prov && length "$prov";
	my $kind = sub {
		my ($col) = @_;
		(my $base = defined $col ? "$col" : '') =~ s/^(?:count|sum|avg|min|max)_//;
		$base = $col unless length $base;
		my $spec = eval { &subs::data_catalog_column($table, $base) };
		if (ref $spec eq 'HASH') {
			return 'duration' if ($spec->{'unit'} // '') eq 'ms' || ($spec->{'time'} // '') eq 'duration';
			return 'dollars' if ($spec->{'unit'} // '') eq 'dollars';
		}
		return 'duration' if $base =~ /_ms\z/ || ($col // '') =~ /_ms\z/;
		return 'cents' if $base =~ /_cents\z/ || ($col // '') =~ /_cents\z/;
		return 'raw';
	};
	my $number = sub {
		my ($v) = @_;
		return undef unless defined $v && !ref $v
			&& $v =~ /\A[-+]?(?:\d+(?:\.\d*)?|\.\d+)\z/;
		return 0 + $v;
	};
	my $cell = sub {
		my ($col, $value, $row) = @_;
		return '' unless defined $value;
		my $name = defined $col ? "$col" : '';
		return ($value ? 'estimated' : 'measured') if $name eq 'estimated';
		my $type = $kind->($col);
		my $text;
		if ($type eq 'duration') {
			my $n = $number->($value);
			if (!defined $n) {
				$text = "$value";
			}
			else {
				my $sign = $n < 0 ? '-' : '';
				my $secs = int(abs($n) / 1000);
				my $h = int($secs / 3600);
				my $m = int(($secs % 3600) / 60);
				my $s = $secs % 60;
				$text = $sign . $h . 'h ' . $m . 'm' if $h > 0;
				$text = $sign . $m . 'm' if !defined $text && $m > 0;
				$text = $sign . $s . 's' if !defined $text;
			}
		}
		elsif ($type eq 'dollars' || $type eq 'cents') {
			my $n = $number->($value);
			if (!defined $n) {
				$text = "$value";
			}
			else {
				$n = $n / 100 if $type eq 'cents';
				$text = sprintf('$%.2f', $n);
			}
		}
		else {
			$text = "$value";
		}
		if (ref $row eq 'HASH' && $row->{'estimated'} && $name =~ /(?:^|_)steps_best\z/) {
			$text = '~' . $text;
		}
		return $text;
	};
	my @shown = @{$rows};
	@shown = @shown[0 .. 9] if @shown > 10;
	foreach my $row ( @shown ) {
		if (ref $row eq 'HASH') {
			$obs .= "\n" . join(' | ', map { $cell->($_, $row->{$_}, $row) } @{$cols});
		}
		elsif (ref $row eq 'ARRAY') {
			$obs .= "\n" . join(' | ', map { $cell->($cols->[$_] // '', $row->[$_], undef) } 0 .. $#$row);
		}
	}
	$obs .= "\n..." if @{$rows} > 10;
	if ($table eq 'steps_per_session' && ($plan{'column'} // '') eq 'steps_best') {
		$obs .= "\nA session with no step readings is estimated from that activity's measured rate; say about or estimated, not an exact count.";
	}
	return {
		ok => 1,
		plan => \%plan,
		observation => $obs,
		outcome => 'ran',
		terminal => 1,
	};
}

# --- JSON1 / JSON path expressions (slice 6b seam 4a) ----------------------
#
# The JSON1-over-text side of the live SQLite read path: a caller names a
# column (or table.column), a document path and a JSON1 operation, and these
# helpers build one validated SQL fragment (or the json_each table source).
# The Rust engine's jawnql-functions::json_doc implements the same SQLite
# JSON1 semantics over native JDoc DOCUMENT blobs; this is the legacy JSON
# text side. Every helper returns { ok => 1, sql => ..., bind => [...] }
# (data_query_json_path returns { ok => 1, path => ... }), and a refusal is
# { ok => 0, error => ... } with sql undef and an empty bind list.
#
# Paths: a.b, $.a.b[0], $."a.b", $["a.b"] and $.'a.b' all normalize to the
# SQLite path spelling ($.a.b[0], $."a.b"); a non-identifier key is quoted
# in the path and every path is emitted as a validated SQL string literal.

sub _data_query_json_ident($name) {
	return undef unless defined $name && !ref $name && length $name;
	my @parts = split /\./, $name, -1;
	return undef if @parts < 1 || @parts > 2;
	for my $part (@parts) {
		return undef unless $part =~ /\A[A-Za-z_][A-Za-z0-9_]*\z/;
	}
	return join('.', map { _data_query_quote($_) } @parts);
}

sub _data_query_json_simple_key($key) {
	return defined $key && $key =~ /\A[A-Za-z_][A-Za-z0-9_]*\z/;
}

sub _data_query_json_escape_key($key) {
	my $out = '';
	for my $ch (split //, $key) {
		if ($ch eq '"') { $out .= '\\"'; }
		elsif ($ch eq '\\') { $out .= '\\\\'; }
		elsif ($ch eq "\n") { $out .= '\\n'; }
		elsif ($ch eq "\r") { $out .= '\\r'; }
		elsif ($ch eq "\t") { $out .= '\\t'; }
		elsif ($ch eq "\b") { $out .= '\\b'; }
		elsif ($ch eq "\f") { $out .= '\\f'; }
		elsif (ord($ch) < 0x20) { $out .= sprintf('\\u%04x', ord($ch)); }
		else { $out .= $ch; }
	}
	return $out;
}

sub _data_query_json_literal($text) {
	my $out = $text;
	$out =~ s/'/''/g;
	return "'" . $out . "'";
}

# Read a quoted key starting at $at (the opening quote); returns
# (ok, key_or_error, next_position).
sub _data_query_json_quoted($text, $at) {
	my $quote = substr($text, $at, 1);
	my $pos = $at + 1;
	my $out = '';
	my $len = length $text;
	while ($pos < $len) {
		my $ch = substr($text, $pos, 1);
		if ($ch eq $quote) {
			return (1, $out, $pos + 1);
		}
		if ($ch eq '\\') {
			$pos++;
			return (0, 'unterminated escape in quoted key', $pos) if $pos >= $len;
			my $esc = substr($text, $pos, 1);
			my %map = ('"' => '"', "'" => "'", '\\' => '\\', '/' => '/', 'n' => "\n", 'r' => "\r", 't' => "\t", 'b' => "\b", 'f' => "\f");
			if (exists $map{$esc}) { $out .= $map{$esc}; }
			elsif ($esc eq 'u') {
				return (0, 'short \\u escape in quoted key', $pos) if $pos + 4 >= $len;
				my $hex = substr($text, $pos + 1, 4);
				return (0, 'bad \\u escape in quoted key', $pos) unless $hex =~ /\A[0-9A-Fa-f]{4}\z/;
				$out .= chr(hex($hex));
				$pos += 4;
			}
			else {
				return (0, "unknown escape \\$esc in quoted key", $pos);
			}
			$pos++;
			next;
		}
		$out .= $ch;
		$pos++;
	}
	return (0, 'unterminated quoted key', $pos);
}

# Normalize a document path to the SQLite JSON path spelling ($.a.b[0]).
sub data_query_json_path($path) {
	return _data_query_fail('a JSON path needs a non-empty string')
		if ref $path || !defined $path || !length $path;
	my $text = $path;
	my $len = length $text;
	my $pos = 0;
	my @segments;
	$pos = 1 if substr($text, 0, 1) eq '$';
	while ($pos < $len) {
		my $ch = substr($text, $pos, 1);
		if (!$pos && $path !~ /\A\$/) {
			my $end = $pos;
			$end++ while $end < $len && substr($text, $end, 1) ne '.' && substr($text, $end, 1) ne '[';
			my $key = substr($text, $pos, $end - $pos);
			return _data_query_fail("invalid JSON path '$path': empty key") unless length $key;
			push @segments, [ 'key', $key ];
			$pos = $end;
			next;
		}
		if ($ch eq '.') {
			$pos++;
			return _data_query_fail("invalid JSON path '$path': trailing '.'") if $pos >= $len;
			my $next = substr($text, $pos, 1);
			if ($next eq '"' || $next eq "'") {
				my ($ok, $key, $newpos) = _data_query_json_quoted($text, $pos);
				return _data_query_fail("invalid JSON path '$path': $key") unless $ok;
				push @segments, [ 'key', $key ];
				$pos = $newpos;
			}
			elsif ($next eq '.' || $next eq '[') {
				return _data_query_fail("invalid JSON path '$path': empty key");
			}
			else {
				my $start = $pos;
				$pos++ while $pos < $len && substr($text, $pos, 1) ne '.' && substr($text, $pos, 1) ne '[';
				my $key = substr($text, $start, $pos - $start);
				return _data_query_fail("invalid JSON path '$path': empty key") unless length $key;
				push @segments, [ 'key', $key ];
			}
			next;
		}
		if ($ch eq '[') {
			$pos++;
			return _data_query_fail("invalid JSON path '$path': unterminated '['") if $pos >= $len;
			my $next = substr($text, $pos, 1);
			if ($next eq '"' || $next eq "'") {
				my ($ok, $key, $newpos) = _data_query_json_quoted($text, $pos);
				return _data_query_fail("invalid JSON path '$path': $key") unless $ok;
				$pos = $newpos;
				return _data_query_fail("invalid JSON path '$path': expected ']'")
					unless $pos < $len && substr($text, $pos, 1) eq ']';
				$pos++;
				push @segments, [ 'key', $key ];
			}
			else {
				my $start = $pos;
				$pos++ while $pos < $len && substr($text, $pos, 1) ne ']';
				return _data_query_fail("invalid JSON path '$path': unterminated '['") if $pos >= $len;
				my $digits = substr($text, $start, $pos - $start);
				return _data_query_fail("invalid JSON path '$path': bad array index '$digits'")
					unless $digits =~ /\A\d+\z/;
				$pos++;
				push @segments, [ 'index', 0 + $digits ];
			}
			next;
		}
		return _data_query_fail("invalid JSON path '$path': unexpected '$ch'");
	}
	my $out = '$';
	for my $seg (@segments) {
		if ($seg->[0] eq 'index') {
			$out .= '[' . $seg->[1] . ']';
		}
		elsif (_data_query_json_simple_key($seg->[1])) {
			$out .= '.' . $seg->[1];
		}
		else {
			$out .= '."' . _data_query_json_escape_key($seg->[1]) . '"';
		}
	}
	return { ok => 1, path => $out };
}

# SQL expression for json_extract / ->> (text) / -> (json) over a column.
sub data_query_json_extract_sql($column, $path, %opts) {
	for my $key (sort keys %opts) {
		return _data_query_fail("unknown JSON option '$key'")
			unless $key eq 'text' || $key eq 'json';
	}
	return _data_query_fail('choose one of text or json, not both')
		if ($opts{'text'} && $opts{'json'});
	my $quoted = _data_query_json_ident($column);
	return _data_query_fail('a JSON extract needs a valid column name') unless defined $quoted;
	my $norm = data_query_json_path($path);
	return $norm unless $norm->{'ok'};
	my $literal = _data_query_json_literal($norm->{'path'});
	my $sql = $opts{'text'} ? "($quoted ->> $literal)"
		: $opts{'json'} ? "($quoted -> $literal)"
		: "json_extract($quoted, $literal)";
	return { ok => 1, sql => $sql, bind => [] };
}

sub data_query_json_type_sql($column, $path = undef) {
	my $quoted = _data_query_json_ident($column);
	return _data_query_fail('a JSON type needs a valid column name') unless defined $quoted;
	if (defined $path) {
		my $norm = data_query_json_path($path);
		return $norm unless $norm->{'ok'};
		return { ok => 1, sql => "json_type($quoted, " . _data_query_json_literal($norm->{'path'}) . ')' , bind => [] };
	}
	return { ok => 1, sql => "json_type($quoted)", bind => [] };
}

sub data_query_json_valid_sql($column) {
	my $quoted = _data_query_json_ident($column);
	return _data_query_fail('a JSON validity check needs a valid column name') unless defined $quoted;
	return { ok => 1, sql => "json_valid($quoted)", bind => [] };
}

sub data_query_json_each_sql($column, $path = undef, %opts) {
	for my $key (sort keys %opts) {
		return _data_query_fail("unknown JSON option '$key'") unless $key eq 'alias';
	}
	my $quoted = _data_query_json_ident($column);
	return _data_query_fail('json_each needs a valid column name') unless defined $quoted;
	my $source;
	if (defined $path) {
		my $norm = data_query_json_path($path);
		return $norm unless $norm->{'ok'};
		$source = "json_each($quoted, " . _data_query_json_literal($norm->{'path'}) . ')';
	}
	else {
		$source = "json_each($quoted)";
	}
	if (defined $opts{'alias'}) {
		my $alias = $opts{'alias'};
		return _data_query_fail('json_each alias must be a simple identifier')
			if ref $alias || !defined $alias || $alias !~ /\A[A-Za-z_][A-Za-z0-9_]*\z/;
		$source .= ' AS ' . _data_query_quote($alias);
	}
	return { ok => 1, sql => $source, bind => [] };
}

# json_object from [key, value] pairs; values are bound parameters.
sub data_query_json_object_sql(@pairs) {
	my (@fragments, @bind);
	for my $pair (@pairs) {
		return _data_query_fail('json_object pairs are [key, value] arrays')
			unless ref $pair eq 'ARRAY' && @$pair == 2;
		my ($key, $value) = @$pair;
		return _data_query_fail('a json_object key must be a string')
			if ref $key || !defined $key;
		return _data_query_fail('a json_object value must be a scalar')
			if ref $value;
		push @fragments, _data_query_json_literal($key) . ', ?';
		push @bind, $value;
	}
	return { ok => 1, sql => 'json_object(' . join(', ', @fragments) . ')', bind => \@bind };
}

# json_array from scalar values; values are bound parameters.
sub data_query_json_array_sql(@values) {
	my @bind;
	for my $value (@values) {
		return _data_query_fail('a json_array value must be a scalar') if ref $value;
		push @bind, $value;
	}
	return { ok => 1, sql => 'json_array(' . join(', ', ('?') x @bind) . ')', bind => \@bind };
}

# --- native JDoc document coercion (jawnql decision 22) ----------------------

# A native DOCUMENT reaches Perl as canonical JDoc v1 bytes (stored in a BLOB),
# while legacy JSON columns still carry JSON text. These helpers recognise and
# coerce both forms so a Perl caller can read a document as data or JSON text
# without knowing which form the engine handed it; no MariaDB COLUMN_* or
# column-ID registry is involved. Off-page values need a document store, so a
# read of one is refused rather than guessed.

sub data_query_is_jdoc($value) {
	return 0 unless defined $value && !ref $value && length($value) >= 36;
	return 0 unless substr($value, 0, 2) eq 'JD';
	return 0 unless ord(substr($value, 2, 1)) == 1;
	return 0 unless ord(substr($value, 3, 1)) & 0x01;
	return 0 unless unpack('V', substr($value, 4, 4)) == length($value);
	return 1;
}

# Coerce a document value (Perl hash/array, JSON text or JDoc bytes) to a Perl
# value: { ok, kind, value } or { ok => 0, error }.
sub data_query_document_value($value) {
	return { ok => 1, kind => 'null', value => undef } unless defined $value;
	if (ref $value) {
		return { ok => 1, kind => 'perl', value => $value }
			if ref $value eq 'HASH' || ref $value eq 'ARRAY';
		return _data_query_fail('a document value must be a hash, array, JSON text or JDoc bytes');
	}
	if (&data_query_is_jdoc($value)) {
		my $decoded = _data_query_jdoc_decode($value);
		return $decoded unless $decoded->{'ok'};
		return { ok => 1, kind => 'jdoc', value => $decoded->{'value'} };
	}
	my $decoded = eval { JSON::PP->new->utf8->decode($value) };
	return _data_query_fail('a document value is neither JDoc nor valid JSON text') if $@;
	return { ok => 1, kind => 'json', value => $decoded };
}

# Coerce a document value to the legacy JSON text edge: { ok, kind, json }.
sub data_query_document_json($value) {
	my $doc = &data_query_document_value($value);
	return $doc unless $doc->{'ok'};
	my $json = eval { JSON::PP->new->utf8->canonical->allow_nonref->encode($doc->{'value'}) };
	return _data_query_fail('the document value could not be encoded as JSON') unless defined $json;
	return { ok => 1, kind => $doc->{'kind'}, json => $json };
}

# Decode canonical JDoc v1 bytes to a Perl value. Inline values are decoded;
# off-page string/bytes references (0x86/0x87) need the document store and fail
# with a named error.
sub _data_query_jdoc_decode($bytes) {
	my $len = length $bytes;
	return _data_query_fail('not a JDoc document')
		unless $len >= 36 && substr($bytes, 0, 2) eq 'JD';
	return _data_query_fail('unsupported JDoc version')
		unless ord(substr($bytes, 2, 1)) == 1;
	return _data_query_fail('JDoc is not canonical')
		unless ord(substr($bytes, 3, 1)) & 0x01;
	return _data_query_fail('JDoc total_len does not match the bytes')
		unless unpack('V', substr($bytes, 4, 4)) == $len;
	my $root = unpack('V', substr($bytes, 8, 4));
	my $key_count = unpack('V', substr($bytes, 12, 4));
	my $keys_offset = unpack('V', substr($bytes, 16, 4));
	return _data_query_fail('JDoc root offset is out of range')
		if $root < 36 || $root >= $len;
	my @keys;
	if ($key_count) {
		return _data_query_fail('JDoc key table is out of range')
			if $keys_offset < 36 || $keys_offset + 4 + 4 * $key_count > $len;
		return _data_query_fail('JDoc key count mismatch')
			unless unpack('V', substr($bytes, $keys_offset, 4)) == $key_count;
		my @offsets = unpack('V' . $key_count, substr($bytes, $keys_offset + 4, 4 * $key_count));
		for my $offset (@offsets) {
			my $at = $keys_offset + $offset;
			return _data_query_fail('JDoc key entry is out of range') if $at + 2 > $len;
			my $blen = unpack('v', substr($bytes, $at, 2));
			return _data_query_fail('JDoc key entry is out of range') if $at + 2 + $blen > $len;
			my $raw = substr($bytes, $at + 2, $blen);
			my $key = eval { Encode::decode('UTF-8', $raw, Encode::FB_CROAK) };
			return _data_query_fail('JDoc key is not valid UTF-8') unless defined $key;
			push @keys, $key;
		}
	}
	my $value = _data_query_jdoc_value($bytes, $root, \@keys, 0);
	return $value unless $value->{'ok'};
	return { ok => 1, value => $value->{'value'} };
}

sub _data_query_jdoc_value($bytes, $abs, $keys, $depth) {
	return _data_query_fail('JDoc nesting is too deep') if $depth > 64;
	my $len = length $bytes;
	return _data_query_fail('JDoc value offset is out of range') if $abs < 0 || $abs >= $len;
	my $tag = ord(substr($bytes, $abs, 1));
	my $at = $abs + 1;
	return { ok => 1, value => undef } if $tag == 0x00;
	return { ok => 1, value => JSON::PP::false() } if $tag == 0x01;
	return { ok => 1, value => JSON::PP::true() } if $tag == 0x02;
	if ($tag == 0x03 || $tag == 0x09) {
		my ($n) = _data_query_jdoc_varint($bytes, $at);
		return _data_query_fail('truncated JDoc integer') unless defined $n;
		return { ok => 1, value => ($n >> 1) ^ (-($n & 1)) };
	}
	if ($tag == 0x04) {
		return _data_query_fail('truncated JDoc float') if $at + 8 > $len;
		my $n = unpack('d<', substr($bytes, $at, 8));
		my $inf = 9**9**9;
		return _data_query_fail('JDoc float is not finite') if $n != $n || $n == $inf || $n == -$inf;
		$n = 0 if $n == 0;
		return { ok => 1, value => $n };
	}
	if ($tag == 0x05) {
		return _data_query_fail('truncated JDoc decimal') if $at + 2 > $len;
		my $scale = ord(substr($bytes, $at, 1));
		my $sign = ord(substr($bytes, $at + 1, 1));
		return _data_query_fail('bad JDoc decimal sign') if $sign > 1;
		my ($mag) = _data_query_jdoc_varint($bytes, $at + 2);
		return _data_query_fail('truncated JDoc decimal magnitude') unless defined $mag;
		my $text = "$mag";
		if ($scale > 0) {
			$text = ('0' x ($scale + 1 - length($text))) . $text if length($text) <= $scale;
			substr($text, length($text) - $scale, 0) = '.';
		}
		$text = '-' . $text if $sign && $text =~ /[1-9]/;
		return { ok => 1, value => 0 + $text };
	}
	if ($tag == 0x06 || $tag == 0x07) {
		my ($blen, $next) = _data_query_jdoc_varint($bytes, $at);
		return _data_query_fail('truncated JDoc string') unless defined $blen;
		return _data_query_fail('JDoc inline string is over the 65535-byte cap') if $blen > 65535;
		return _data_query_fail('JDoc string is out of range') if $next + $blen > $len;
		my $raw = substr($bytes, $next, $blen);
		return { ok => 1, value => unpack('H*', $raw) } if $tag == 0x07;
		my $str = eval { Encode::decode('UTF-8', $raw, Encode::FB_CROAK) };
		return _data_query_fail('JDoc string is not valid UTF-8') unless defined $str;
		return { ok => 1, value => $str };
	}
	if ($tag == 0x08) {
		return _data_query_fail('truncated JDoc uuid') if $at + 16 > $len;
		my $hex = unpack('H*', substr($bytes, $at, 16));
		return { ok => 1, value =>
			join('-', substr($hex, 0, 8), substr($hex, 8, 4), substr($hex, 12, 4), substr($hex, 16, 4), substr($hex, 20, 12)) };
	}
	if ($tag == 0x86 || $tag == 0x87) {
		return _data_query_fail('off-page JDoc value requires a document store');
	}
	if ($tag == 0x0A || $tag == 0x0B) {
		return _data_query_fail('truncated JDoc container') if $at + 8 > $len;
		my $count = unpack('V', substr($bytes, $at, 4));
		my $entries_at = unpack('V', substr($bytes, $at + 4, 4));
		my $cap = $tag == 0x0A ? 1_000_000 : 100_000;
		return _data_query_fail('JDoc container is over its limit') if $count > $cap;
		return _data_query_fail('JDoc container entry table is out of range')
			if $entries_at < 9 || $abs + $entries_at + ($tag == 0x0A ? 4 : 8) * $count > $len;
		if ($tag == 0x0A) {
			my @offsets = $count ? unpack('V' . $count, substr($bytes, $abs + $entries_at, 4 * $count)) : ();
			my @values;
			for my $offset (@offsets) {
				my $item = _data_query_jdoc_value($bytes, $abs + $offset, $keys, $depth + 1);
				return $item unless $item->{'ok'};
				push @values, $item->{'value'};
			}
			return { ok => 1, value => \@values };
		}
		my %object;
		for my $i (0 .. $count - 1) {
			my ($key_index, $value_offset) = unpack('VV', substr($bytes, $abs + $entries_at + 8 * $i, 8));
			return _data_query_fail('JDoc object key index is out of range') if $key_index >= @$keys;
			my $item = _data_query_jdoc_value($bytes, $abs + $value_offset, $keys, $depth + 1);
			return $item unless $item->{'ok'};
			$object{$keys->[$key_index]} = $item->{'value'};
		}
		return { ok => 1, value => \%object };
	}
	return _data_query_fail(sprintf('unknown JDoc value tag 0x%02x', $tag));
}

# Minimal ULEB128 varint (canonical: no trailing zero byte).
sub _data_query_jdoc_varint($bytes, $at) {
	my $len = length $bytes;
	my ($value, $shift, $i) = (0, 0, 0);
	while (1) {
		return () if $at + $i >= $len || $i > 9;
		my $b = ord(substr($bytes, $at + $i, 1));
		$value += ($b & 0x7F) * (2 ** $shift);
		$shift += 7;
		$i++;
		next if $b & 0x80;
		return () if $i > 1 && $b == 0;
		return ($value, $at + $i);
	}
}

1;
