# tests-for: lib/JawnOS/DB.pm
# covers:    JawnOS::DB adapter: the used Mojo::SQLite/SQL::Abstract surface
#            shapes (query/insert/update/delete/select, hashes/arrays/hash/
#            rows/last_insert_id), the SQLite default and jawnql opt-in
#            selection, direct typed CRUD IR plans that bypass SQL, the typed
#            query builder and the SQL-subset prepared-plan cache.
use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/../lib", "t/lib";
use Test::More;
use File::Temp qw(tempdir);
use JawnOS::DB;

# ------------------------------------------------------------ test backends
{
	package DBTestBackend;
	sub new { my ($class, %opt) = @_; return bless { calls => [], next => $opt{next} || [] }, $class }
	sub push_result { my ($self, $result) = @_; push @{$self->{next}}, $result; return $self }
	sub run_ir {
		my ($self, $plan) = @_;
		push @{$self->{calls}}, $plan;
		return shift(@{$self->{next}}) || { rows => [] };
	}
	sub calls { return @{$_[0]{calls}} }

	package DBRawBackend;
	sub new { my ($self) = @_; return bless { raw => [], calls => [] }, $self }
	sub run_ir { my ($self, $plan) = @_; push @{$self->{calls}}, $plan; die "DBRawBackend: run_ir is not used\n" }
	sub raw_sql {
		my ($self, $sql, @binds) = @_;
		push @{$self->{raw}}, [ $sql, @binds ];
		return { columns => ['n'], rows => [[7]] };
	}
	sub raw_calls { return @{$_[0]{raw}} }
}

# ------------------------------------------------------------ engine selection
is(JawnOS::DB->engine_for(), 'sqlite', 'absent setting keeps SQLite the default');
is(JawnOS::DB->engine_for(database_engine => ''), 'sqlite', 'an empty database_engine setting stays SQLite');
is(JawnOS::DB->engine_for(database_engine => 'sqlite'), 'sqlite', 'database_engine=sqlite stays SQLite');
is(JawnOS::DB->engine_for(database_engine => 'JAWNQL'), 'jawnql', 'database_engine=jawnql is the opt-in');
is(JawnOS::DB->engine_for(engine => 'jawnql'), 'jawnql', 'engine => jawnql is the opt-in');
is(JawnOS::DB->engine_for(engine => 'sqlite', database_engine => 'jawnql'), 'sqlite', 'an explicit engine wins');
is(JawnOS::DB->engine_for(jawnql_socket => '/tmp/jawnqld.sock'), 'jawnql',
	'the default prefers jawnql when a jawnql socket is configured');
is(JawnOS::DB->engine_for(database_engine => 'sqlite', jawnql_socket => '/tmp/jawnqld.sock'), 'sqlite',
	'an explicit database_engine=sqlite opt-out wins over a configured jawnql socket');
{
	my $ok = eval { JawnOS::DB->new(engine => 'wat') };
	ok(!$ok, 'an unknown engine is refused');
	like($@, qr/unknown database engine/, 'the refusal names the engine');
}

# ------------------------------------------------------------ SQLite default
my $dir = tempdir(CLEANUP => 1);
my $file = "$dir/adapter.db";
my $sdb = JawnOS::DB->new(dbfile => $file);
is($sdb->engine, 'sqlite', 'new() defaults to the SQLite engine');
ok($sdb->dbh, 'SQLite dbh accessor is present');
ok($sdb->db, 'SQLite db accessor is present');
ok($sdb->sqlite, 'SQLite connection accessor is present');
$sdb->query('CREATE TABLE people (id INTEGER PRIMARY KEY, name TEXT, app TEXT)');

my $ins = $sdb->insert('people', { name => 'Ada', app => 'jawn' });
ok($ins, 'sqlite insert returns a result object');
is($ins->rows, 1, 'sqlite insert reports the affected row');
is($ins->last_insert_id, 1, 'sqlite insert reports last_insert_id');
my $ins2 = $sdb->insert('people', { name => 'Grace', app => 'other' });
is($ins2->last_insert_id, 2, 'the second insert reports its own id');

my $sel = $sdb->query('SELECT id, name FROM people WHERE app = ? ORDER BY id', 'jawn');
is_deeply($sel->hashes->[0], { id => 1, name => 'Ada' }, 'query hashes returns column hashes');
is_deeply($sdb->query('SELECT id, name FROM people WHERE app = ? ORDER BY id', 'jawn')->arrays->[0], [ 1, 'Ada' ], 'query arrays returns positional rows');
is_deeply($sdb->query('SELECT id, name FROM people WHERE app = ? ORDER BY id', 'jawn')->hash, { id => 1, name => 'Ada' }, 'query hash returns the first row');
is_deeply($sdb->query('SELECT id, name FROM people WHERE app = ? ORDER BY id', 'jawn')->columns, [ 'id', 'name' ], 'query columns lists the result columns in order');
is($sdb->query('SELECT id, name FROM people WHERE app = ? ORDER BY id', 'jawn')->rows, 0, 'a SELECT result reports zero affected rows like Mojo::SQLite::Results');

my $named = $sdb->select('people', ['name'], { app => 'jawn' });
my @names = map { $_->{name} } @{ $named->hashes };
is_deeply(\@names, ['Ada'], 'sqlite select delegates to SQL::Abstract');

my $upd = $sdb->update('people', { name => 'Ada L' }, { id => 1 });
is($upd->rows, 1, 'sqlite update reports its affected row');
my $del = $sdb->delete('people', { app => 'other' });
is($del->rows, 1, 'sqlite delete reports its affected row');
is($sdb->query('SELECT count(*) AS n FROM people')->hash->{n}, 1, 'only the surviving row remains');

# ------------------------------------------------------------ jawnql direct CRUD
my $fake = DBTestBackend->new;
my $jdb = JawnOS::DB->new(database_engine => 'jawnql', backend => $fake);
is($jdb->engine, 'jawnql', 'database_engine=jawnql builds the jawnql adapter');
is($jdb->dbh, undef, 'the jawnql engine has no DBI handle');

$fake->push_result({ rows_affected => 1, last_insert_id => 42 });
my $jins = $jdb->insert('people', { name => 'Ada', id => 1 });
is($jins->rows, 1, 'direct insert reports its affected row');
is($jins->last_insert_id, 42, 'direct insert reports the backend last_insert_id');
my @calls = $fake->calls;
is_deeply($calls[0], {
	plan    => 'insert',
	table   => 'people',
	columns => [ 'id', 'name' ],
	rows    => [ [ 1, 'Ada' ] ],
}, 'insert is a direct typed CRUD plan, no SQL generated or parsed');

$fake->push_result({ rows_affected => 2 });
my $jupd = $jdb->update('people', { name => 'Grace' }, { id => 1 });
is($jupd->rows, 2, 'direct update reports its affected rows');
@calls = $fake->calls;
is_deeply($calls[1], {
	plan        => 'update',
	table       => 'people',
	assignments => [ [ 'name', 'Grace' ] ],
	predicate   => {
		type  => 'binary', op => 'Eq',
		left  => { type => 'column', name => 'id' },
		right => { type => 'literal', value => 1 },
	},
}, 'update bypasses SQL with a typed assignment list and predicate');

$fake->push_result({ rows_affected => 1 });
my $jdel = $jdb->delete('people', { app => 'other' });
is($jdel->rows, 1, 'direct delete reports its affected rows');
@calls = $fake->calls;
is_deeply($calls[2], {
	plan      => 'delete',
	table     => 'people',
	predicate => {
		type  => 'binary', op => 'Eq',
		left  => { type => 'column', name => 'app' },
		right => { type => 'literal', value => 'other' },
	},
}, 'delete bypasses SQL with a typed predicate');

# multi-row insert keeps a deterministic column order across rows
$fake->push_result({ rows_affected => 2, last_insert_id => 0 });
$jdb->insert('people', [ { name => 'A' }, { id => 2, name => 'B' } ]);
@calls = $fake->calls;
is_deeply($calls[3], {
	plan    => 'insert',
	table   => 'people',
	columns => [ 'id', 'name' ],
	rows    => [ [ undef, 'A' ], [ 2, 'B' ] ],
}, 'multi-row insert uses the union of columns in sorted order');

# a backend error refuses loudly instead of pretending the write landed
{
	my $errb = DBTestBackend->new(next => [ { error => 'storage is read-only' } ]);
	my $edb = JawnOS::DB->new(engine => 'jawnql', backend => $errb);
	eval { $edb->delete('people', { id => 1 }) };
	like($@, qr/storage is read-only/, 'a backend error surfaces with its reason');
}

# no backend refuses loudly instead of falling back to SQLite
{
	my $nb = JawnOS::DB->new(engine => 'jawnql');
	eval { $nb->insert('people', { id => 1 }) };
	like($@, qr/needs a backend/, 'the jawnql engine without a backend refuses');
}

# ------------------------------------------------------------ typed query builder
my $q = $jdb->from('people')
	->select('id, name')
	->where({ app => 'jawn', deleted => undef })
	->order_by('name DESC')
	->limit(10)
	->offset(5);
is_deeply($q->plan, {
	plan   => 'limit',
	limit  => 10,
	offset => 5,
	input  => {
		plan => 'order',
		keys => [ { expr => { type => 'column', name => 'name' }, desc => 1 } ],
		input => {
			plan    => 'project',
			columns => [
				{ type => 'column', name => 'id' },
				{ type => 'column', name => 'name' },
			],
			input => {
				plan      => 'filter',
				predicate => {
					type => 'binary', op => 'And',
					left  => {
						type  => 'binary', op => 'Eq',
						left  => { type => 'column', name => 'app' },
						right => { type => 'literal', value => 'jawn' },
					},
					right => {
						type => 'unary', op => 'IsNull',
						expr => { type => 'column', name => 'deleted' },
					},
				},
				input => { plan => 'scan', table => 'people', columns => [] },
			},
		},
	},
}, 'the typed builder lowers to the Scan/Filter/Project/Order/Limit IR');

$fake->push_result({
	columns => [ 'id', 'name' ],
	rows    => [ [ 1, 'Ada' ], [ 2, 'Grace' ] ],
});
my $qres = $q->run;
is_deeply($qres->hashes->[1], { id => 2, name => 'Grace' }, 'builder result hashes match the columns');
is_deeply($qres->arrays->[0], [ 1, 'Ada' ], 'builder result arrays are positional');
is_deeply($qres->columns, [ 'id', 'name' ], 'builder result columns come from the select list');

# condition forms: operator hashes, arrays (IN), -or and multiple-operator AND
is_deeply(delete_builder_plan({ score => { '>=' => 10, '<' => 20 } }), {
	plan      => 'filter',
	predicate => {
		type => 'binary', op => 'And',
		left  => {
			type  => 'binary', op => 'Lt',
			left  => { type => 'column', name => 'score' },
			right => { type => 'literal', value => 20 },
		},
		right => {
			type  => 'binary', op => 'Ge',
			left  => { type => 'column', name => 'score' },
			right => { type => 'literal', value => 10 },
		},
	},
	input => { plan => 'scan', table => 'people', columns => [] },
}, 'an operator hash ANDs its comparisons in operator order');

sub delete_builder_plan {
	my ($where) = @_;
	my $b = DBTestBackend->new(next => [ { rows => [] } ]);
	my $db = JawnOS::DB->new(engine => 'jawnql', backend => $b);
	$db->from('people')->where($where)->run;
	my @c = $b->calls;
	return $c[0];
}

# ------------------------------------------------------------ raw SQL subset + plan cache
my $sql = 'SELECT id, name AS label FROM people WHERE app = ? AND deleted IS NULL ORDER BY name DESC LIMIT 2';
$fake->push_result({ columns => [ 'id', 'label' ], rows => [ [ 1, 'Ada' ] ] });
my $sr = $jdb->query($sql, 'jawn');
is_deeply($sr->hashes->[0], { id => 1, label => 'Ada' }, 'raw SQL returns hashes with the select alias');
is_deeply($sr->arrays->[0], [ 1, 'Ada' ], 'raw SQL returns positional arrays');
my $stats = $jdb->plan_cache_stats;
is($stats->{misses}, 1, 'the first run of a SQL string is a plan cache miss');
is($stats->{hits}, 0, 'no plan cache hits yet');
is($stats->{size}, 1, 'one prepared plan is cached');
is($stats->{generation}, 1, 'the plan cache starts at generation 1');

@calls = $fake->calls;
is_deeply($calls[-1], {
	plan => 'limit',
	limit => 2,
	offset => 0,
	input => {
		plan => 'order',
		keys => [ { expr => { type => 'column', name => 'name' }, desc => 1 } ],
		input => {
			plan    => 'project',
			columns => [
				{ type => 'column', name => 'id' },
				{ type => 'column', name => 'name' },
			],
			input => {
				plan      => 'filter',
				predicate => {
					type => 'binary', op => 'And',
					left  => {
						type  => 'binary', op => 'Eq',
						left  => { type => 'column', name => 'app' },
						right => { type => 'literal', value => 'jawn' },
					},
					right => {
						type => 'unary', op => 'IsNull',
						expr => { type => 'column', name => 'deleted' },
					},
				},
				input => { plan => 'scan', table => 'people', columns => [] },
			},
		},
	},
}, 'raw SQL lowers to the same logical IR with the bound value as a Literal');

$fake->push_result({ rows => [ [ 2, 'Grace' ] ] });
my $sr2 = $jdb->query($sql, 'other');
is_deeply($sr2->hashes->[0], { id => 2, label => 'Grace' },
	'the cached plan result columns come from the select list when the backend omits columns');
$stats = $jdb->plan_cache_stats;
is($stats->{hits}, 1, 'the identical SQL string is a plan cache hit');
is($stats->{misses}, 1, 'and no new miss is counted');
@calls = $fake->calls;
is_deeply($calls[-1]{input}{input}{input}{predicate}{left}{right},
	{ type => 'literal', value => 'other' },
	'a cache hit instantiates the bind value into the cached plan template');

my $gen = $jdb->bump_generation;
is($gen, 2, 'bump_generation advances the schema generation');
$stats = $jdb->plan_cache_stats;
is($stats->{size}, 0, 'a generation change drops the cached plans');
is($stats->{generation}, 2, 'and records the new generation');
$fake->push_result({ rows => [ [ 3, 'Linus' ] ] });
$jdb->query($sql, 'third');
$stats = $jdb->plan_cache_stats;
is($stats->{misses}, 2, 'the next query after a generation change is a fresh miss');
is($stats->{size}, 1, 'and is cached again');

# OR / IN / comparison lowering
$fake->push_result({ columns => ['id'], rows => [] });
$jdb->query('SELECT * FROM people WHERE age >= ? OR id IN (?, ?)', 18, 1, 2);
@calls = $fake->calls;
is_deeply($calls[-1], {
	plan      => 'filter',
	predicate => {
		type => 'binary', op => 'Or',
		left  => {
			type  => 'binary', op => 'Ge',
			left  => { type => 'column', name => 'age' },
			right => { type => 'literal', value => 18 },
		},
		right => {
			type => 'binary', op => 'Or',
			left  => {
				type  => 'binary', op => 'Eq',
				left  => { type => 'column', name => 'id' },
				right => { type => 'literal', value => 1 },
			},
			right => {
				type  => 'binary', op => 'Eq',
				left  => { type => 'column', name => 'id' },
				right => { type => 'literal', value => 2 },
			},
		},
	},
	input => { plan => 'scan', table => 'people', columns => [] },
}, 'OR, IN and a comparison lower left-deep with wildcard column projection');

# bind count mismatch is a clear error
eval { $jdb->query('SELECT id FROM people WHERE id = ?', 1, 2) };
like($@, qr/bind parameter/, 'a bind count mismatch is refused with a clear message');

# SQL outside the subset is refused unless the backend offers raw_sql
eval { $jdb->query('SELECT count(*) FROM people') };
like($@, qr/SQL subset/, 'SQL outside the corpus subset is refused by the adapter');
my $rawb = DBRawBackend->new;
my $rdb = JawnOS::DB->new(engine => 'jawnql', backend => $rawb);
my $rawres = $rdb->query('SELECT count(*) AS n FROM people');
is($rawres->hash->{n}, 7, 'a backend raw_sql handles statements outside the subset');
my @rawcalls = $rawb->raw_calls;
is($rawcalls[0][0], 'SELECT count(*) AS n FROM people', 'raw_sql receives the original SQL text');

# ------------------------------------------------------------ jawnql select()
{
	my $b = DBTestBackend->new(next => [ { columns => ['name'], rows => [ ['Ada'] ] } ]);
	my $db = JawnOS::DB->new(engine => 'jawnql', backend => $b);
	my $res = $db->select('people', ['name'], { app => 'jawn' }, ['name ASC']);
	is_deeply($res->hash, { name => 'Ada' }, 'jawnql select() runs the typed builder');
	my @c = $b->calls;
	is_deeply($c[0], {
		plan => 'order',
		keys => [ { expr => { type => 'column', name => 'name' }, desc => 0 } ],
		input => {
			plan    => 'project',
			columns => [ { type => 'column', name => 'name' } ],
			input   => {
				plan      => 'filter',
				predicate => {
					type  => 'binary', op => 'Eq',
					left  => { type => 'column', name => 'app' },
					right => { type => 'literal', value => 'jawn' },
				},
				input => { plan => 'scan', table => 'people', columns => [] },
			},
		},
	}, 'select() lowers through the same builder IR');
}

# job 00001352: the select() builder (and the SQL subset) scans every column so
# a where() on a column the select list does not name resolves on the service
# (the SQL-lowered plan has the same scan-all-then-filter shape).
{
	my $b = DBTestBackend->new(next => [ { columns => ['name'], rows => [ ['Ada'] ] } ]);
	my $db = JawnOS::DB->new(engine => 'jawnql', backend => $b);
	$db->select('people', ['name'], { app => 'phone' });
	my @c = $b->calls;
	is_deeply($c[0], {
		plan    => 'project',
		columns => [ { type => 'column', name => 'name' } ],
		input   => {
			plan      => 'filter',
			predicate => {
				type  => 'binary', op => 'Eq',
				left  => { type => 'column', name => 'app' },
				right => { type => 'literal', value => 'phone' },
			},
			input => { plan => 'scan', table => 'people', columns => [] },
		},
	}, 'a where() on a column outside the select list scans every column');
}

# ------------------------------------------------------------ result defaults
{
	my $empty = JawnOS::DB::Results->new(columns => ['a']);
	is($empty->rows, 0, 'an empty result has zero rows');
	is($empty->last_insert_id, 0, 'last_insert_id defaults to 0 like Mojo::SQLite::Results');
	is($empty->hash, undef, 'an empty result has no first row');
	is(scalar(@{ $empty->hashes }), 0, 'an empty result has no hash rows');
}

done_testing();
