package JawnOS::DB;

# JawnOS::DB - the house database adapter seam (jawnql slice 3 remainder,
# job 00000896; docs/jawnql.md decisions 18 and 23).
#
# It mirrors the Mojo::SQLite / SQL::Abstract surface the tree actually uses:
#   query($sql, @binds)                -> results (hashes/arrays/hash/rows/...)
#   insert($table, $data)              -> results
#   update($table, $data, $where)      -> results
#   delete($table, $where)             -> results
#   select($table, $cols, $where, ...) -> results
# plus dbh()/db()/sqlite() for the SQLite handle paths.
#
# Engine selection (slice 10 default flip): an explicit engine/database_engine
# wins - database_engine => 'sqlite' is the opt-out and an unknown engine is
# refused. With no explicit engine, jawnql is preferred when a run_ir backend
# or a jawnql_socket is configured (and house_connection still falls back to
# SQLite when that socket is absent or unreachable); otherwise SQLite is the
# engine. (JawnOS::Platform / Domain::Key.pm decide which wins from the
# environment; engine_for() is the pure selection rule.)
#
# On the jawnql engine every statement lowers to the typed logical query IR
# that engine/crates/jawnql-planner defines (Plan/Expr in
# engine/crates/jawnql-planner/src/lib.rs):
#   - insert/update/delete are direct typed CRUD plans; no SQL is generated
#     or parsed (decision 18).
#   - the typed From/Select/Where/OrderBy/Limit builder emits the same IR.
#   - raw SQL is parsed by the corpus subset below and lowered to the same IR
#     through a per-connection prepared-plan cache keyed by the SQL text; a
#     bind parameter is instantiated as a Literal in the cached plan template
#     (the generation-aware invalidation hook is bump_generation()).
# The IR executor itself is injected as `backend` (an object with run_ir($plan)
# or a coderef); the concrete service/FFI transport lands with the
# jawnql-service IR body slice. A backend may also provide raw_sql($sql,@binds)
# to take statements outside the subset. Without a backend the jawnql engine
# refuses loudly instead of silently falling back to SQLite.
#
# Result objects mirror Mojo::SQLite::Results: hashes/arrays return
# Mojo::Collection objects, hash/array return the first row, columns lists the
# result column names, rows is the affected row count (or SELECT row count),
# last_insert_id defaults to 0, text tablifies the arrays.

use strict;
use warnings;
use Carp qw(croak);
use Mojo::Collection;

our $VERSION = '0.01';
our $IR_VERSION = 1;

sub engine_for {
	my @args = @_;
	shift @args if @args && defined $args[0] && !ref $args[0] && $args[0] eq __PACKAGE__;
	my %opt = @args;
	my $engine = exists $opt{'engine'} ? $opt{'engine'} : $opt{'database_engine'};
	$engine = defined $engine ? lc "$engine" : '';
	$engine =~ s/^\s+|\s+$//g;
	if (!length $engine) {
		# Slice 10 default flip: with no explicit engine, prefer jawnql when a
		# run_ir backend or a jawnql socket is configured; house_connection still
		# falls back to SQLite when the socket is unreachable. An explicit
		# database_engine=sqlite is the opt-out and wins over a configured socket.
		my $backend = $opt{'backend'};
		my $configured = 0;
		$configured = 1 if ref $backend eq 'CODE';
		$configured = 1 if !$configured && ref $backend && eval { $backend->can('run_ir') };
		$configured = 1 if !$configured && defined $opt{'jawnql_socket'}
			&& !ref $opt{'jawnql_socket'} && length "$opt{'jawnql_socket'}";
		return $configured ? 'jawnql' : 'sqlite';
	}
	croak "JawnOS::DB: unknown database engine '$engine' (expected sqlite or jawnql)"
		unless $engine eq 'sqlite' || $engine eq 'jawnql';
	return $engine;
}

sub new {
	my ($class, %opt) = @_;
	my $engine = &engine_for(%opt);
	my $self = bless {
		dbfile        => $opt{'dbfile'},
		engine        => $engine,
		backend       => $opt{'backend'},
		plan_cache    => {},
		plan_hits     => 0,
		plan_misses   => 0,
		plan_generation => 1,
	}, $class;
	if ($engine eq 'sqlite') {
		my $sql = $opt{'sqlite'};
		if (!$sql) {
			croak 'JawnOS::DB: dbfile is required for the sqlite engine'
				unless defined $opt{'dbfile'} && length $opt{'dbfile'};
			$sql = &_open_sqlite($opt{'dbfile'});
		}
		$self->{sqlite} = $sql;
		$self->{db} = $sql->db;
	}
	elsif ($opt{'sqlite'}) {
		# A caller-supplied SQLite handle stays attached; otherwise the fallback
		# handle is opened lazily by sqlite()/db()/dbh() (slice 10 remainder, job
		# 00001111) so a jawnql connection does not need SQLite eagerly.
		$self->{sqlite} = $opt{'sqlite'};
		$self->{db} = $opt{'sqlite'}->db;
	}
	return $self;
}

# The SQLite fallback connection: the one place that opens the file. The
# adapter owns the handle so call sites (database_grabber included) never
# construct a Mojo::SQLite connection themselves. A missing SQLite module is
# reported clearly: the jawnql engine does not need it until the rollback path
# asks for the SQLite handle (slice 10 remainder, job 00001111).
sub _open_sqlite {
	my ($dbfile) = @_;
	my $ok = eval { require Mojo::SQLite; 1 };
	croak 'JawnOS::DB: SQLite is not installed (Mojo::SQLite/DBD::SQLite missing); '
		. 'the jawnql engine does not need it - install Mojo::SQLite for the SQLite engine or rollback path'
		unless $ok;
	my $sql = Mojo::SQLite->new('sqlite:' . $dbfile, sqlite_use_immediate_transaction => 0);
	$sql->options({ AutoCommit => 1 });
	return $sql;
}

# The SQLite fallback handle is opened lazily: a jawnql connection keeps only
# its dbfile until a caller asks for the sqlite handle (rollback path,
# sqlite()/db()/dbh()/abstract()).
sub _ensure_sqlite {
	my $self = shift;
	return $self->{sqlite} if $self->{sqlite};
	my $dbfile = $self->{dbfile};
	return undef unless defined $dbfile && length $dbfile;
	my $sql = &_open_sqlite($dbfile);
	$self->{sqlite} = $sql;
	$self->{db} = $sql->db;
	return $sql;
}

sub engine   { $_[0]{engine} }
sub dbfile   { $_[0]{dbfile} }
sub backend  { $_[0]{backend} }
sub sqlite   { my $self = shift; return $self->_ensure_sqlite }
sub db       { my $self = shift; return $self->{db} if $self->{db}; $self->_ensure_sqlite; return $self->{db} }
sub dbh      { my $self = shift; my $db = $self->db; return $db ? $db->dbh : undef; }
sub abstract { my $self = shift; my $sql = $self->sqlite; return $sql ? $sql->abstract : undef; }

sub _sqlite_db {
	my $self = shift;
	my $db = $self->db;
	croak 'JawnOS::DB: the sqlite engine has no connection' unless $db;
	return $db;
}

# ---------------------------------------------------------------- public surface

# Build the live house connection adapter (slice 10 default flip): an explicit
# engine wins (database_engine => 'sqlite' is the opt-out); with no engine,
# jawnql is preferred when a run_ir backend or jawnql_socket is configured and
# connects, and SQLite stays the fallback whenever no run_ir backend is
# available (absent or unreachable daemon). With engine => 'jawnql' and no
# explicit backend, jawnql_socket (or host/port) constructs the
# DBD::JawnQL::Backend over the local jawnqld; a daemon that cannot be reached
# falls back to SQLite exactly like a missing backend.
sub house_connection {
	my ($class, %opt) = @_;
	my $engine = &engine_for(%opt);
	my $backend = $opt{'backend'};
	if ($engine eq 'jawnql' && !(ref $backend && ($backend->can('run_ir') || ref $backend eq 'CODE'))
		&& $opt{'jawnql_socket'}) {
		$backend = eval {
			require DBD::JawnQL;
			DBD::JawnQL::Backend->new(socket => $opt{'jawnql_socket'});
		};
		$backend = undef if $@;
	}
	if ($engine eq 'jawnql' && !(ref $backend && ($backend->can('run_ir') || ref $backend eq 'CODE'))) {
		$engine = 'sqlite';
		$backend = undef;
	}
	# Open the SQLite fallback handle only for the SQLite engine (slice 10
	# remainder, job 00001111): a jawnql connection opens it lazily only when a
	# caller asks for sqlite()/dbh() (the rollback path).
	my $sql = $opt{'sqlite'};
	if (!$sql && $engine eq 'sqlite') {
		croak 'JawnOS::DB: house_connection needs a sqlite connection or dbfile'
			unless defined $opt{'dbfile'} && length $opt{'dbfile'};
		$sql = &_open_sqlite($opt{'dbfile'});
	}
	return $class->new(
		dbfile  => $opt{'dbfile'},
		sqlite  => $sql,
		engine  => $engine,
		backend => $backend,
	);
}

sub query {
	my ($self, $sql, @binds) = @_;
	if ($self->engine eq 'sqlite') {
		return $self->_sqlite_db->query($sql, @binds);
	}
	my ($plan, $meta);
	my $ok = eval { ($plan, $meta) = $self->plan_for_sql($sql, \@binds); 1 };
	unless ($ok) {
		my $err = $@;
		my $backend = $self->{backend};
		if (ref $backend && $backend->can('raw_sql')) {
			return $self->_results_from_backend($backend->raw_sql($sql, @binds), { columns => undef });
		}
		die $err;
	}
	return $self->_run_ir($plan, $meta);
}

sub insert {
	my ($self, $table, $data, @rest) = @_;
	return $self->_sqlite_db->insert($table, $data, @rest) if $self->engine eq 'sqlite';
	$self->_need_jawnql_backend('insert');
	croak 'JawnOS::DB: insert needs a table name' unless defined $table && length $table;
	my @rows = ref $data eq 'ARRAY' ? @$data : ($data);
	croak 'JawnOS::DB: insert needs a hashref row' unless @rows && !grep { ref $_ ne 'HASH' } @rows;
	my %keys;
	$keys{$_}++ for map { keys %$_ } @rows;
	my @cols = sort keys %keys;
	croak 'JawnOS::DB: insert row has no columns' unless @cols;
	my @values = map { my $r = $_; [ map { $r->{$_} } @cols ] } @rows;
	my $plan = {
		plan    => 'insert',
		table   => $table,
		columns => \@cols,
		rows    => \@values,
	};
	return $self->_run_ir($plan, { columns => [] });
}

sub update {
	my ($self, $table, $data, $where, @rest) = @_;
	return $self->_sqlite_db->update($table, $data, $where, @rest) if $self->engine eq 'sqlite';
	$self->_need_jawnql_backend('update');
	croak 'JawnOS::DB: update needs a table name' unless defined $table && length $table;
	croak 'JawnOS::DB: update needs a hashref of assignments' unless ref $data eq 'HASH' && %$data;
	my @assignments = map { [ $_, $data->{$_} ] } sort keys %$data;
	my $predicate = &_condition_to_expr($where);
	my $plan = {
		plan        => 'update',
		table       => $table,
		assignments => \@assignments,
		predicate   => $predicate,
	};
	return $self->_run_ir($plan, { columns => [] });
}

sub delete {
	my ($self, $table, $where, @rest) = @_;
	return $self->_sqlite_db->delete($table, $where, @rest) if $self->engine eq 'sqlite';
	$self->_need_jawnql_backend('delete');
	croak 'JawnOS::DB: delete needs a table name' unless defined $table && length $table;
	my $predicate = &_condition_to_expr($where);
	my $plan = {
		plan      => 'delete',
		table     => $table,
		predicate => $predicate,
	};
	return $self->_run_ir($plan, { columns => [] });
}

sub tx {
	my ($self, $callback) = @_;
	croak 'JawnOS::DB: tx needs a coderef' unless ref $callback eq 'CODE';
	if ($self->engine eq 'sqlite') {
		my $tx = $self->_sqlite_db->begin;
		my $out = eval { my $result = $callback->($self); $tx->commit; $result };
		die $@ if $@;
		return $out;
	}
	my $backend = $self->{backend};
	if (ref $backend && $backend->can('tx')) {
		return $backend->tx(sub { return $callback->($self) });
	}
	if (ref $backend
		&& $backend->can('begin_work') && $backend->can('commit') && $backend->can('rollback')) {
		$backend->begin_work;
		my $out = eval { my $result = $callback->($self); $backend->commit; $result };
		if (my $error = $@) {
			eval { $backend->rollback };
			die $error;
		}
		return $out;
	}
	croak 'JawnOS::DB: the jawnql engine needs a backend with tx or begin_work/commit/rollback for tx';
}

sub select {
	my $self = shift;
	return $self->_sqlite_db->select(@_) if $self->engine eq 'sqlite';
	my ($table, $columns, $where, $order) = @_;
	$self->_need_jawnql_backend('select');
	croak 'JawnOS::DB: select needs a table name' unless defined $table && length $table;
	my $q = $self->from($table);
	if (defined $columns
		&& ((ref $columns eq 'ARRAY' && @$columns) || (defined $columns && !ref $columns && $columns =~ /\S/))) {
		$q->select($columns);
	}
	if (defined $where) {
		croak 'JawnOS::DB: select WHERE must be a hashref' unless ref $where eq 'HASH';
		$q->where($where) if %$where;
	}
	if (defined $order
		&& ((ref $order eq 'ARRAY' && @$order) || (defined $order && !ref $order && $order =~ /\S/))) {
		$q->order_by($order);
	}
	return $q->run;
}

sub from {
	my ($self, $table) = @_;
	croak 'JawnOS::DB: from needs a table name' unless defined $table && length $table;
	return JawnOS::DB::Query->new(db => $self, table => $table);
}

# ---------------------------------------------------------------- jawnql IR plumbing

sub _need_jawnql_backend {
	my ($self, $what) = @_;
	my $backend = $self->{backend};
	return 1 if ref $backend eq 'CODE';
	return 1 if ref $backend && $backend->can('run_ir');
	croak "JawnOS::DB: the jawnql engine needs a backend with run_ir for $what (IR executor seam not wired)";
}

sub _run_ir {
	my ($self, $plan, $meta) = @_;
	$self->_need_jawnql_backend('query');
	my $backend = $self->{backend};
	my $out = ref $backend eq 'CODE' ? $backend->($plan) : $backend->run_ir($plan);
	return $self->_results_from_backend($out, $meta);
}

sub _results_from_backend {
	my ($self, $out, $meta) = @_;
	croak 'JawnOS::DB: the jawnql backend returned ' . (ref $out eq 'HASH' ? 'no result' : 'a non-hash result')
		unless ref $out eq 'HASH';
	croak 'JawnOS::DB: the jawnql backend returned an error: ' . ($out->{'error'} // 'unknown')
		if exists $out->{'error'} && defined $out->{'error'};
	my $cols = ref $out->{'columns'} eq 'ARRAY' ? [ @{$out->{'columns'}} ]
		: (ref $meta eq 'HASH' && ref $meta->{'columns'} eq 'ARRAY' ? [ @{$meta->{'columns'}} ] : []);
	my $rows = ref $out->{'rows'} eq 'ARRAY' ? $out->{'rows'} : [];
	my @hash_rows;
	if (@$rows && ref $rows->[0] eq 'HASH') {
		push @hash_rows, { %$_ } for @$rows;
		$cols = [ sort keys %{$rows->[0]} ] unless @$cols;
	}
	else {
		for my $row (@$rows) {
			my @values = ref $row eq 'ARRAY' ? @$row : ($row);
			my %hash;
			@hash{@$cols} = @values;
			push @hash_rows, \%hash;
		}
	}
	my $affected = exists $out->{'rows_affected'} ? $out->{'rows_affected'} : undef;
	# Mojo::SQLite::Results->rows is the affected-row count: 0 for a SELECT
	# (DBD::SQLite's sth->rows after a fetch), the write's count for DML.
	my $count = defined $affected ? $affected : 0;
	return JawnOS::DB::Results->new(
		columns         => $cols,
		data            => \@hash_rows,
		rows            => $count,
		last_insert_id  => (defined $out->{'last_insert_id'} ? $out->{'last_insert_id'} : 0),
	);
}

# Lower a raw SQL string to the logical IR through the per-connection plan
# cache. The cache holds the parsed template (bind parameters are Param nodes);
# each call instantiates a fresh plan with the bound values as Literals.
sub plan_for_sql {
	my ($self, $sql, $binds) = @_;
	croak 'JawnOS::DB: query needs SQL text' unless defined $sql && $sql =~ /\S/;
	my $template = $self->{plan_cache}{$sql};
	if (!$template) {
		$template = &_parse_sql_subset($sql);
		$self->{plan_cache}{$sql} = $template;
		$self->{plan_misses}++;
	}
	else {
		$self->{plan_hits}++;
	}
	return &_instantiate_plan($template, $binds || []);
}

sub plan_cache_stats {
	my ($self) = @_;
	return {
		hits       => $self->{plan_hits} || 0,
		misses     => $self->{plan_misses} || 0,
		size       => scalar(keys %{$self->{plan_cache} || {}}),
		generation => $self->{plan_generation} || 1,
	};
}

# Schema generation moved (DDL/ALTER): the cached plans are stale.
sub bump_generation {
	my ($self) = @_;
	$self->{plan_generation} = ($self->{plan_generation} || 1) + 1;
	$self->{plan_cache} = {};
	return $self->{plan_generation};
}

# ---------------------------------------------------------------- condition lowering

# SQL::Abstract-style condition hash -> IR Expr (decision 23). Accepts:
#   { col => scalar }            -> Eq(col, Literal)
#   { col => undef }             -> IsNull(col)
#   { col => { '>=' => 2 } }     -> Ge(col, Literal 2)   (=, !=, <, <=, >, >=, like, glob)
#   { col => [ 1, 2 ] }          -> OR of Eq(col, Literal n)
#   { '-and' => [ ... ] }        -> AND of conditions
#   { '-or'  => [ ... ] }        -> OR of conditions
sub _condition_to_expr {
	my ($cond) = @_;
	return undef unless defined $cond;
	croak 'JawnOS::DB: WHERE condition must be a hashref' unless ref $cond eq 'HASH';
	my @parts;
	for my $key (sort keys %$cond) {
		my $value = $cond->{$key};
		if ($key eq '-and' || $key eq '-or') {
			my @sub = map { &_condition_to_expr($_) } (ref $value eq 'ARRAY' ? @$value : ($value));
			@sub = grep { defined } @sub;
			next unless @sub;
			my $expr = shift @sub;
			$expr = { type => 'binary', op => ($key eq '-and' ? 'And' : 'Or'), left => $expr, right => $_ } for @sub;
			push @parts, $expr;
			next;
		}
		croak "JawnOS::DB: invalid column name '$key' in WHERE"
			unless $key =~ /^[A-Za-z_][A-Za-z0-9_]*$/;
		my $col = { type => 'column', name => $key };
		if (!defined $value) {
			push @parts, { type => 'unary', op => 'IsNull', expr => $col };
		}
		elsif (ref $value eq 'ARRAY') {
			my @eq = map { {
				type  => 'binary', op => 'Eq',
				left  => $col,
				right => { type => 'literal', value => $_ },
			} } @$value;
			if (!@eq) {
				push @parts, {
					type => 'binary', op => 'Eq',
					left => { type => 'literal', value => 1 },
					right => { type => 'literal', value => 0 },
				};
			}
			else {
				my $expr = shift @eq;
				$expr = { type => 'binary', op => 'Or', left => $expr, right => $_ } for @eq;
				push @parts, $expr;
			}
		}
		elsif (ref $value eq 'HASH') {
			croak "JawnOS::DB: empty operator condition on '$key'" unless %$value;
			for my $op (sort keys %$value) {
				my $bop = {
					'=' => 'Eq', '==' => 'Eq', '!=' => 'Ne', '<>' => 'Ne',
					'<' => 'Lt', '<=' => 'Le', '>' => 'Gt', '>=' => 'Ge',
					'like' => 'Like', 'glob' => 'Glob',
				}->{lc $op};
				croak "JawnOS::DB: unsupported WHERE operator '$op' on '$key'" unless $bop;
				push @parts, {
					type  => 'binary', op => $bop,
					left  => $col,
					right => { type => 'literal', value => $value->{$op} },
				};
			}
		}
		else {
			push @parts, {
				type  => 'binary', op => 'Eq',
				left  => $col,
				right => { type => 'literal', value => $value },
			};
		}
	}
	return undef unless @parts;
	my $expr = shift @parts;
	$expr = { type => 'binary', op => 'And', left => $expr, right => $_ } for @parts;
	return $expr;
}

# ---------------------------------------------------------------- SQL subset parser

# The corpus subset: SELECT <cols|*> FROM <table> [WHERE <pred>]
# [ORDER BY <col> [ASC|DESC], ...] [LIMIT n [OFFSET m]].
# <pred> is AND/OR/parenthesised equality, comparison, LIKE, IS [NOT] NULL and
# [NOT] IN (...) over column identifiers, ? bind parameters and SQL literals.
# Anything else is refused (or handed to backend->raw_sql when it exists).
sub _tokenize_sql {
	my ($sql) = @_;
	my @tokens;
	pos($sql) = 0;
	while (1) {
		$sql =~ /\G\s+/gc;
		last if (pos($sql) // 0) >= length($sql);
		if ($sql =~ /\G(\?)/gc) { push @tokens, ['param', '?']; next }
		if ($sql =~ /\G'((?:''|[^'])*)'/gc) {
			my $s = $1;
			$s =~ s/''/'/g;
			push @tokens, ['string', $s];
			next;
		}
		if ($sql =~ /\G(-?\d+(?:\.\d+)?)/gc) { push @tokens, ['number', $1]; next }
		if ($sql =~ /\G"((?:""|[^"])*)"/gc) {
			my $s = $1;
			$s =~ s/""/"/g;
			push @tokens, ['ident', $s];
			next;
		}
		if ($sql =~ /\G([A-Za-z_][A-Za-z0-9_]*)/gc) { push @tokens, ['word', $1]; next }
		if ($sql =~ /\G(<=|>=|<>|!=|\.\.|=|<|>)/gc) { push @tokens, ['op', $1]; next }
		if ($sql =~ /\G([(),*])/gc) { push @tokens, ['sym', $1]; next }
		croak 'JawnOS::DB SQL subset: unexpected input at: ' . substr($sql, pos($sql) // 0, 24);
	}
	return \@tokens;
}

sub _parse_sql_subset {
	my ($sql) = @_;
	my $tokens = &_tokenize_sql($sql);
	my $state = { tokens => $tokens, i => 0, params => 0 };

	my $peek = sub { return $state->{tokens}[ $state->{i} ] };
	my $take = sub { return $state->{tokens}[ $state->{i}++ ] };
	my $is_word = sub {
		my ($word) = @_;
		my $tok = $peek->();
		return 0 unless $tok && $tok->[0] eq 'word';
		return uc($tok->[1]) eq uc($word) ? 1 : 0;
	};
	my $want_word = sub {
		my ($word) = @_;
		croak 'JawnOS::DB SQL subset: expected ' . uc($word) unless $is_word->($word);
		$take->();
	};
	my $is_sym = sub {
		my ($sym) = @_;
		my $tok = $peek->();
		return $tok && $tok->[0] eq 'sym' && $tok->[1] eq $sym ? 1 : 0;
	};
	my $want_sym = sub {
		my ($sym) = @_;
		croak "JawnOS::DB SQL subset: expected '$sym'" unless $is_sym->($sym);
		$take->();
	};
	my $ident = sub {
		my $tok = $take->();
		croak 'JawnOS::DB SQL subset: expected an identifier' unless $tok;
		my ($kind, $value) = @$tok;
		return $value if $kind eq 'ident';
		if ($kind eq 'word' && $value !~ /^(?:select|from|where|and|or|is|null|not|in|order|by|asc|desc|limit|offset|as|like|glob)$/i) {
			return $value;
		}
		croak "JawnOS::DB SQL subset: expected an identifier, got '$value'";
	};
	my $value = sub {
		my $tok = $take->();
		croak 'JawnOS::DB SQL subset: expected a value' unless $tok;
		my ($kind, $raw) = @$tok;
		return { type => 'param', index => $state->{params}++ } if $kind eq 'param';
		return { type => 'literal', value => $raw } if $kind eq 'string';
		return { type => 'literal', value => 0 + $raw } if $kind eq 'number';
		if ($kind eq 'word') {
			my $up = uc $raw;
			return { type => 'literal', value => undef } if $up eq 'NULL';
			return { type => 'literal', value => 1 } if $up eq 'TRUE';
			return { type => 'literal', value => 0 } if $up eq 'FALSE';
		}
		croak 'JawnOS::DB SQL subset: expected a literal or ?';
	};

	my $or_expr;
	my $and_expr;
	my $prim;
	$prim = sub {
		if ($is_sym->('(')) {
			$take->();
			my $expr = $or_expr->();
			$want_sym->(')');
			return $expr;
		}
		my $name = $ident->();
		my $col = { type => 'column', name => $name };
		if ($is_word->('IS')) {
			$take->();
			my $negated = 0;
			if ($is_word->('NOT')) { $take->(); $negated = 1 }
			$want_word->('NULL');
			return { type => 'unary', op => ($negated ? 'IsNotNull' : 'IsNull'), expr => $col };
		}
		my $negated = 0;
		if ($is_word->('NOT')) { $take->(); $negated = 1 }
		if ($is_word->('IN')) {
			$take->();
			$want_sym->('(');
			my @values;
			while (1) {
				push @values, $value->();
				last unless $is_sym->(',');
				$take->();
			}
			$want_sym->(')');
			croak 'JawnOS::DB SQL subset: IN needs at least one value' unless @values;
			my @eq = map { {
				type => 'binary', op => 'Eq', left => $col, right => $_,
			} } @values;
			my $expr = shift @eq;
			$expr = { type => 'binary', op => 'Or', left => $expr, right => $_ } for @eq;
			return $negated ? { type => 'unary', op => 'Not', expr => $expr } : $expr;
		}
		croak 'JawnOS::DB SQL subset: NOT must be followed by IN' if $negated;
		if ($is_word->('LIKE') || $is_word->('GLOB')) {
			my $op = uc($take->()->[1]) eq 'LIKE' ? 'Like' : 'Glob';
			return { type => 'binary', op => $op, left => $col, right => $value->() };
		}
		my $tok = $take->();
		croak "JawnOS::DB SQL subset: expected an operator after '$name'" unless $tok && $tok->[0] eq 'op';
		my $bop = {
			'=' => 'Eq', '!=' => 'Ne', '<>' => 'Ne',
			'<' => 'Lt', '<=' => 'Le', '>' => 'Gt', '>=' => 'Ge',
		}->{$tok->[1]};
		croak "JawnOS::DB SQL subset: unsupported operator '$tok->[1]'" unless $bop;
		return { type => 'binary', op => $bop, left => $col, right => $value->() };
	};
	$and_expr = sub {
		my $expr = $prim->();
		while ($is_word->('AND')) {
			$take->();
			$expr = { type => 'binary', op => 'And', left => $expr, right => $prim->() };
		}
		return $expr;
	};
	$or_expr = sub {
		my $expr = $and_expr->();
		while ($is_word->('OR')) {
			$take->();
			$expr = { type => 'binary', op => 'Or', left => $expr, right => $and_expr->() };
		}
		return $expr;
	};

	$want_word->('SELECT');
	my (@columns, @aliases);
	my $star = 0;
	if ($is_sym->('*')) {
		$take->();
		$star = 1;
	}
	else {
		while (1) {
			my $name = $ident->();
			my $alias = $name;
			if ($is_word->('AS')) {
				$take->();
				$alias = $ident->();
			}
			push @columns, $name;
			push @aliases, $alias;
			last unless $is_sym->(',');
			$take->();
		}
	}
	$want_word->('FROM');
	my $table = $ident->();
	my $predicate;
	if ($is_word->('WHERE')) {
		$take->();
		$predicate = $or_expr->();
	}
	my @order;
	if ($is_word->('ORDER')) {
		$take->();
		$want_word->('BY');
		while (1) {
			my $name = $ident->();
			my $desc = 0;
			if ($is_word->('ASC')) { $take->(); }
			elsif ($is_word->('DESC')) { $take->(); $desc = 1; }
			push @order, { expr => { type => 'column', name => $name }, desc => $desc };
			last unless $is_sym->(',');
			$take->();
		}
	}
	my ($limit, $offset);
	if ($is_word->('LIMIT')) {
		$take->();
		my $tok = $take->();
		croak 'JawnOS::DB SQL subset: LIMIT needs a non-negative integer'
			unless $tok && $tok->[0] eq 'number' && $tok->[1] =~ /^\d+$/;
		$limit = 0 + $tok->[1];
	}
	if ($is_word->('OFFSET')) {
		$take->();
		my $tok = $take->();
		croak 'JawnOS::DB SQL subset: OFFSET needs a non-negative integer'
			unless $tok && $tok->[0] eq 'number' && $tok->[1] =~ /^\d+$/;
		$offset = 0 + $tok->[1];
	}
	croak 'JawnOS::DB SQL subset: unexpected token after statement' if $peek->();
	return {
		kind      => 'select',
		table     => $table,
		star      => $star,
		columns   => \@columns,
		aliases   => \@aliases,
		predicate => $predicate,
		order     => \@order,
		limit     => $limit,
		offset    => $offset,
		params    => $state->{params},
	};
}

sub _instantiate_plan {
	my ($template, $binds) = @_;
	$binds ||= [];
	my $need = $template->{'params'} || 0;
	croak 'JawnOS::DB: the SQL needs ' . $need . ' bind parameter(s), got ' . scalar(@$binds)
		unless $need == scalar(@$binds);
	my $predicate = $template->{'predicate'} ? &_subst_params($template->{'predicate'}, $binds) : undef;
	my $plan = {
		plan    => 'scan',
		table   => $template->{'table'},
		# Scan every column so a WHERE can test a column the SELECT does not
		# project (the same shape the SQL lowering produces); the project
		# node below picks the result columns.
		columns => [],
	};
	$plan = { plan => 'filter', input => $plan, predicate => $predicate } if $predicate;
	$plan = {
		plan    => 'project',
		input   => $plan,
		columns => [ map { { type => 'column', name => $_ } } @{$template->{'columns'}} ],
	} unless $template->{'star'};
	$plan = { plan => 'order', input => $plan, keys => $template->{'order'} } if @{$template->{'order'} || []};
	if (defined $template->{'limit'} || defined $template->{'offset'}) {
		$plan = {
			plan   => 'limit',
			input  => $plan,
			limit  => 0 + ($template->{'limit'} // 0),
			offset => 0 + ($template->{'offset'} // 0),
		};
	}
	my $meta = { columns => ($template->{'star'} ? undef : [ @{$template->{'aliases'}} ]) };
	return ($plan, $meta);
}

sub _subst_params {
	my ($node, $binds) = @_;
	if (ref $node eq 'HASH') {
		return { type => 'literal', value => $binds->[ $node->{'index'} ] }
			if ($node->{'type'} // '') eq 'param';
		my %out;
		$out{$_} = &_subst_params($node->{$_}, $binds) for keys %$node;
		return \%out;
	}
	if (ref $node eq 'ARRAY') {
		return [ map { &_subst_params($_, $binds) } @$node ];
	}
	return $node;
}

# --- statefs namespace shim (j-kernel slice 7) ----------------------------
# Existing JawnOS code names a state entry as a POSIX-like path
# (/settings/clock_timezone, /media/photo.raw) or as the URI form
# jawnos-state:///notes/1. These pure helpers apply the same path rules as
# jawnql-service's statefs module (engine/crates/jawnql-service/src/statefs.rs):
# absolute, no . or .. segments, no empty or trailing segments, segments in
# [A-Za-z0-9._-] up to 64 bytes. The kernel never parses JawnQL; the
# jawnql-service state filesystem resolves these paths to typed objects and
# content-addressed blobs on the state partition.
sub statefs_normalize_path {
	my ($path) = @_;
	return undef unless defined $path && $path =~ /\A\//;
	return '/' if $path eq '/';
	return undef if $path =~ m{/\z};
	my @segments = split m{/}, substr($path, 1), -1;
	my @out;
	for my $segment (@segments) {
		return undef if !length $segment || $segment eq '.' || $segment eq '..';
		return undef if length $segment > 64;
		return undef if $segment !~ /\A[A-Za-z0-9._-]+\z/;
		push @out, $segment;
	}
	return '/' . join('/', @out);
}

sub statefs_uri {
	my ($path) = @_;
	my $normal = statefs_normalize_path($path);
	die "statefs_uri: bad path\n" unless defined $normal;
	return 'jawnos-state://' . $normal;
}

sub statefs_parse_uri {
	my ($uri) = @_;
	return undef unless defined $uri && $uri =~ m{\Ajawnos-state://(/.*)\z}s;
	return statefs_normalize_path($1);
}

sub statefs_kind_for_path {
	my ($path) = @_;
	my $normal = statefs_normalize_path($path);
	return undef unless defined $normal;
	return 'blob' if $normal =~ m{^/media/};
	return 'json' if $normal =~ /\.json\z/;
	return 'text';
}

# ---------------------------------------------------------------- results

package JawnOS::DB::Results;

use Mojo::Base -base;
use Mojo::Collection;

has columns => sub { [] };
has data => sub { [] };
has rows => 0;
has last_insert_id => 0;

sub hashes { my ($self) = @_; return Mojo::Collection->new(@{$self->data || []}) }
sub arrays {
	my ($self) = @_;
	my $cols = $self->columns || [];
	my @rows = map { my $row = $_; [ map { $row->{$_} } @$cols ] } @{$self->data || []};
	return Mojo::Collection->new(@rows);
}
sub hash { my ($self) = @_; my $row = ($self->data || [])->[0]; return $row ? { %$row } : undef }
sub array { my ($self) = @_; my $arrays = $self->arrays; return $arrays->[0] }
sub text { my ($self) = @_; require Mojo::Util; return Mojo::Util::tablify($self->arrays) }

# ---------------------------------------------------------------- typed query builder

package JawnOS::DB::Query;

use Mojo::Base -base;
use Carp qw(croak);

has 'db';
has 'table';
has 'columns';
has 'predicate';
has 'order_keys';
has 'limit_n';
has 'offset_n';

sub select {
	my ($self, $columns) = @_;
	my @cols = ref $columns eq 'ARRAY' ? @$columns : (defined $columns ? split /\s*,\s*/, $columns : ());
	@cols = map { my $c = "$_"; $c =~ s/^\s+|\s+$//g; $c } grep { defined && /\S/ } @cols;
	$self->columns([ @cols ]);
	return $self;
}

sub where {
	my ($self, $cond) = @_;
	my $pred = &JawnOS::DB::_condition_to_expr($cond);
	return $self unless $pred;
	my $old = $self->predicate;
	$self->predicate($old ? { type => 'binary', op => 'And', left => $old, right => $pred } : $pred);
	return $self;
}

sub _order_key {
	my ($name, $dir) = @_;
	croak "JawnOS::DB: invalid ORDER BY column '$name'"
		unless defined $name && $name =~ /^[A-Za-z_][A-Za-z0-9_]*$/;
	$dir = 'ASC' unless defined $dir && length $dir;
	$dir = uc "$dir";
	croak "JawnOS::DB: ORDER BY direction must be ASC or DESC, got '$dir'"
		unless $dir eq 'ASC' || $dir eq 'DESC';
	return { expr => { type => 'column', name => $name }, desc => ($dir eq 'DESC' ? 1 : 0) };
}

sub order_by {
	my ($self, @args) = @_;
	my @entries;
	for my $arg (@args) {
		if (ref $arg eq 'ARRAY') {
			if (@$arg == 2 && !ref $arg->[0] && defined $arg->[1] && !ref $arg->[1]
				&& "$arg->[1]" =~ /^(?:asc|desc)$/i) {
				push @entries, [ $arg->[0], $arg->[1] ];
			}
			else {
				push @entries, $_ for @$arg;
			}
		}
		else {
			push @entries, $arg;
		}
	}
	my @keys;
	for my $entry (@entries) {
		if (ref $entry eq 'ARRAY') {
			push @keys, &_order_key($entry->[0], $entry->[1]);
		}
		elsif (ref $entry eq 'HASH') {
			push @keys, &_order_key($_, $entry->{$_}) for sort keys %$entry;
		}
		else {
			my ($name, $dir) = ("$entry" =~ /^\s*([A-Za-z_][A-Za-z0-9_]*)(?:\s+(ASC|DESC))?\s*$/i)
				? ($1, $2) : ();
			croak "JawnOS::DB: bad ORDER BY '$entry'" unless defined $name;
			push @keys, &_order_key($name, $dir);
		}
	}
	$self->order_keys(\@keys);
	return $self;
}

sub limit {
	my ($self, $n) = @_;
	$self->limit_n(defined $n ? 0 + $n : undef);
	return $self;
}

sub offset {
	my ($self, $n) = @_;
	$self->offset_n(defined $n ? 0 + $n : undef);
	return $self;
}

sub _select_expr {
	my ($raw) = @_;
	my ($name, $alias) = ("$raw" =~ /^\s*([A-Za-z_][A-Za-z0-9_]*)(?:\s+AS\s+([A-Za-z_][A-Za-z0-9_]*))?\s*$/i)
		? ($1, $2) : ();
	croak "JawnOS::DB: unsupported select expression '$raw'" unless defined $name;
	return ($name, $alias);
}

sub result_columns {
	my ($self) = @_;
	my $columns = $self->columns;
	return undef unless $columns && @$columns;
	my @out;
	for my $raw (@$columns) {
		my ($name, $alias) = &_select_expr($raw);
		push @out, (defined $alias ? $alias : $name);
	}
	return \@out;
}

sub plan {
	my ($self) = @_;
	my $columns = $self->columns;
	my $star = (!$columns || !@$columns) ? 1 : 0;
	my @names;
	if (!$star) {
		for my $raw (@$columns) {
			my ($name) = &_select_expr($raw);
			push @names, $name;
		}
	}
	my $plan = {
		plan    => 'scan',
		table   => $self->table,
		# Scan every column so a where() may test a column the select() does
		# not project (the SQL-lowered plan has the same shape); the project
		# node below picks the result columns.
		columns => [],
	};
	if (my $pred = $self->predicate) {
		$plan = { plan => 'filter', input => $plan, predicate => $pred };
	}
	unless ($star) {
		$plan = {
			plan    => 'project',
			input   => $plan,
			columns => [ map { { type => 'column', name => $_ } } @names ],
		};
	}
	if (my $orders = $self->order_keys) {
		$plan = { plan => 'order', input => $plan, keys => $orders } if @$orders;
	}
	if (defined $self->limit_n || defined $self->offset_n) {
		$plan = {
			plan   => 'limit',
			input  => $plan,
			limit  => 0 + ($self->limit_n || 0),
			offset => 0 + ($self->offset_n || 0),
		};
	}
	return $plan;
}

sub run {
	my ($self) = @_;
	return $self->db->_run_ir($self->plan, { columns => $self->result_columns });
}

sub all { shift->run }

1;

=head1 NAME

JawnOS::DB - Mojo::SQLite/SQL::Abstract compatible adapter with the jawnql IR path

=head1 SYNOPSIS

  my $db = JawnOS::DB->new(dbfile => '/path/jawnos.db');          # SQLite default
  my $db = JawnOS::DB->new(engine => 'jawnql', backend => $b);    # opt-in
  $db->query('select * from people where id = ?', 1)->hashes;
  $db->insert('people', { id => 1, name => 'Ada' })->last_insert_id;
  $db->from('people')->select('id, name')->where({ app => 'jawn' })
     ->order_by('name DESC')->limit(10)->run;

=head1 DESCRIPTION

Mirrors the used Mojo::SQLite / SQL::Abstract surface (C<query>, C<insert>,
C<update>, C<delete>, C<select>, results C<hashes>/C<arrays>/C<hash>/C<rows>/
C<last_insert_id>) for both the default SQLite engine and the opt-in jawnql
engine (C<database_engine=jawnql>). The jawnql path lowers direct CRUD to typed
logical IR plans without generating or parsing SQL, lowers raw SQL through a
corpus subset and a per-connection prepared-plan cache, and runs the plans
through the injected IR executor backend. C<tx($callback)> runs the callback in
a transaction: the SQLite engine uses Mojo::SQLite's transaction guard
(commit on success, rollback on error), and the jawnql engine uses the
backend's C<tx> or C<begin_work>/C<commit>/C<rollback>. See docs/jawnql.md
decisions 18 and 23 and the "Compatibility adapter" section.

=cut
