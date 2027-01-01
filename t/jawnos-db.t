# tests-for: lib/JawnOS/DB.pm lib/JawnOS/Domain/Key.pm
# covers:    JawnOS::DB direct-CRUD, transaction and result-shape parity
#            between the default SQLite engine and the opt-in jawnql path:
#            insert/update/delete direct CRUD plans, hashes/arrays/hash/array/
#            columns/rows/last_insert_id/text result shapes against SQLite,
#            tx commit/rollback parity, and the prepared-plan cache.
use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/../lib", "t/lib";
use Test::More;
use File::Temp qw(tempdir);
use JawnOS::DB;

{
	package ParityBackend;
	sub new {
		my ($class, %opt) = @_;
		return bless {
			calls  => [],
			next   => $opt{next} || [],
			events => [],
			next_tx => $opt{next_tx},
		}, $class;
	}
	sub push_result { my ($self, $result) = @_; push @{ $self->{next} }, $result; return $self }
	sub run_ir {
		my ($self, $plan) = @_;
		push @{ $self->{calls} }, $plan;
		return shift(@{ $self->{next} }) || { rows => [] };
	}
	sub calls { return @{ $_[0]{calls} } }
	sub begin_work { push @{ $_[0]{events} }, 'begin' }
	sub commit     { push @{ $_[0]{events} }, 'commit' }
	sub rollback   { push @{ $_[0]{events} }, 'rollback' }
}

{
	package TxMethodBackend;
	sub new { return bless { tx_calls => 0 }, shift }
	sub run_ir { return { rows => [] } }
	sub tx { my ($self, $cb) = @_; $self->{tx_calls}++; return $cb->() }
}

# ------------------------------------------------------------ SQLite baseline
my $dir = tempdir(CLEANUP => 1);
my $file = "$dir/parity.db";
my $sdb = JawnOS::DB->new(dbfile => $file);
$sdb->query('CREATE TABLE people (id INTEGER PRIMARY KEY, name TEXT, app TEXT)');
my $sql_ins = $sdb->insert('people', { name => 'Ada', app => 'house' });
is($sql_ins->rows, 1, 'SQLite insert reports one affected row');
is($sql_ins->last_insert_id, 1, 'SQLite insert reports the rowid');
$sdb->insert('people', { name => 'Grace', app => 'other' });
my $sql_sel = $sdb->query('SELECT id, name FROM people WHERE app = ? ORDER BY id', 'house');
is($sql_sel->rows, 0, 'SQLite SELECT result reports zero affected rows');
my $sql_upd = $sdb->update('people', { name => 'Ada L' }, { id => 1 });
is($sql_upd->rows, 1, 'SQLite update reports one affected row');
my $sql_del = $sdb->delete('people', { app => 'other' });
is($sql_del->rows, 1, 'SQLite delete reports one affected row');
is($sdb->query('SELECT count(*) AS n FROM people')->hash->{n}, 1, 'SQLite leaves the surviving row');
$sdb->delete('people', {});
$sdb->insert('people', { id => 1, name => 'Ada', app => 'house' });

# ------------------------------------------------------------ jawnql direct CRUD parity
my $backend = ParityBackend->new;
my $jdb = JawnOS::DB->new(database_engine => 'jawnql', backend => $backend);
$backend->push_result({ rows_affected => 1, last_insert_id => 1 });
my $j_ins = $jdb->insert('people', { name => 'Ada', app => 'house' });
is_deeply([ $j_ins->rows, $j_ins->last_insert_id ], [ $sql_ins->rows, $sql_ins->last_insert_id ],
	'direct insert reports the same affected rows and last_insert_id as SQLite');
my @calls = $backend->calls;
is_deeply($calls[0], {
	plan    => 'insert',
	table   => 'people',
	columns => [ 'app', 'name' ],
	rows    => [ [ 'house', 'Ada' ] ],
}, 'insert is the direct typed CRUD plan with no SQL');
is($jdb->plan_cache_stats->{size}, 0, 'direct CRUD does not touch the prepared-plan cache');

$backend->push_result({ rows_affected => 1 });
my $j_upd = $jdb->update('people', { name => 'Ada L' }, { id => 1 });
is($j_upd->rows, $sql_upd->rows, 'direct update reports the same affected rows as SQLite');
@calls = $backend->calls;
is($calls[1]{plan}, 'update', 'update is the direct typed CRUD plan');
is_deeply($calls[1]{assignments}, [ [ 'name', 'Ada L' ] ], 'update carries typed assignments');
$backend->push_result({ rows_affected => 1 });
my $j_del = $jdb->delete('people', { app => 'other' });
is($j_del->rows, $sql_del->rows, 'direct delete reports the same affected rows as SQLite');
@calls = $backend->calls;
is($calls[2]{plan}, 'delete', 'delete is the direct typed CRUD plan');

# ------------------------------------------------------------ result-shape parity
my $j_rows = ParityBackend->new(next => [
	{ columns => [ 'id', 'name' ], rows => [ [ 1, 'Ada' ] ] },
]);
my $jseldb = JawnOS::DB->new(engine => 'jawnql', backend => $j_rows);
my $j_sel = $jseldb->query('SELECT id, name FROM people WHERE app = ? ORDER BY id', 'house');
$sql_sel = $sdb->query('SELECT id, name FROM people WHERE app = ? ORDER BY id', 'house');
is_deeply([ map { { %$_ } } @{ $j_sel->hashes } ], [ map { { %$_ } } @{ $sql_sel->hashes } ],
	'hashes matches SQLite for the same result columns and rows');
is_deeply([ map { [@$_] } @{ $j_sel->arrays } ], [ map { [@$_] } @{ $sdb->query('SELECT id, name FROM people WHERE app = ? ORDER BY id', 'house')->arrays } ],
	'arrays matches SQLite positionally');
is_deeply($j_sel->hash, $sdb->query('SELECT id, name FROM people WHERE app = ? ORDER BY id', 'house')->hash,
	'hash matches SQLite for the first row');
is_deeply($j_sel->array, $sdb->query('SELECT id, name FROM people WHERE app = ? ORDER BY id', 'house')->array,
	'array matches SQLite for the first row');
is_deeply($j_sel->columns, $sql_sel->columns, 'columns matches SQLite in order');
is($j_sel->rows, 0, 'SELECT rows is 0 like SQLite');
is($sdb->query('SELECT id, name FROM people WHERE app = ? ORDER BY id', 'house')->rows, 0,
	'SQLite SELECT rows is 0 too');
is($j_sel->text, $sdb->query('SELECT id, name FROM people WHERE app = ? ORDER BY id', 'house')->text,
	'text tablifies identically');
is($j_sel->last_insert_id, $sql_ins->last_insert_id - 1, 'SELECT last_insert_id defaults to 0 like SQLite');

# ------------------------------------------------------------ transaction parity
is($sdb->tx(sub {
	my ($db) = @_;
	$db->insert('people', { id => 2, name => 'Grace', app => 'other' });
	return 'committed';
}), 'committed', 'SQLite tx returns the callback result');
is($sdb->query('SELECT count(*) AS n FROM people WHERE id = 2')->hash->{n}, 1,
	'SQLite tx commit persists the direct insert');
eval { $sdb->tx(sub {
	my ($db) = @_;
	$db->insert('people', { id => 3, name => 'Linus', app => 'other' });
	die "boom\n";
}) };
like($@, qr/boom/, 'SQLite tx rethrows the callback error');
is($sdb->query('SELECT count(*) AS n FROM people WHERE id = 3')->hash->{n}, 0,
	'SQLite tx rolls back on error');

my $txb = ParityBackend->new(next => [
	{ rows_affected => 1, last_insert_id => 2 },
	{ rows_affected => 1, last_insert_id => 3 },
]);
my $txdb = JawnOS::DB->new(engine => 'jawnql', backend => $txb);
is($txdb->tx(sub {
	my ($db) = @_;
	$db->insert('people', { id => 2, name => 'Grace' });
	return 'committed';
}), 'committed', 'jawnql tx returns the callback result');
is_deeply($txb->{events}, [ 'begin', 'commit' ], 'jawnql tx begins and commits through the backend');
eval { $txdb->tx(sub {
	my ($db) = @_;
	$db->insert('people', { id => 3, name => 'Linus' });
	die "boom\n";
}) };
like($@, qr/boom/, 'jawnql tx rethrows the callback error');
is_deeply($txb->{events}, [ 'begin', 'commit', 'begin', 'rollback' ],
	'jawnql tx rolls back through the backend on error');
is(scalar(@{ $txb->{calls} }), 2, 'the direct CRUD plans ran inside the transaction callback');
{
	my $tmb = TxMethodBackend->new;
	my $mdb = JawnOS::DB->new(engine => 'jawnql', backend => $tmb);
	is($mdb->tx(sub { 'ok' }), 'ok', 'a backend tx method is used when present');
	is($tmb->{tx_calls}, 1, 'the backend tx method ran once');
	my $plain = JawnOS::DB->new(engine => 'jawnql', backend => bless({}, 'NoTxBackend'));
	eval { $plain->tx(sub { 1 }) };
	like($@, qr/needs a backend with tx/, 'a backend without transactions refuses tx loudly');
}

# ------------------------------------------------------------ prepared-plan cache parity
my $cacheb = ParityBackend->new(next => [
	{ columns => [ 'id', 'name' ], rows => [ [ 1, 'Ada' ] ] },
	{ columns => [ 'id', 'name' ], rows => [ [ 2, 'Grace' ] ] },
]);
my $cdb = JawnOS::DB->new(engine => 'jawnql', backend => $cacheb);
$cdb->insert('people', { name => 'Ada' });
is($cdb->plan_cache_stats->{misses}, 0, 'direct insert bypasses the SQL plan cache');
my $sql = 'SELECT id, name FROM people WHERE app = ?';
$cdb->query($sql, 'house');
is($cdb->plan_cache_stats->{misses}, 1, 'first raw SQL run is a miss');
is($cdb->plan_cache_stats->{hits}, 0, 'no hit yet');
$cdb->query($sql, 'other');
is($cdb->plan_cache_stats->{hits}, 1, 'the same SQL text is a hit with a new bind');
is($cdb->plan_cache_stats->{size}, 1, 'one prepared template is cached');
my @plans = $cacheb->calls;
is_deeply($plans[-1]{input}{predicate}, {
	type  => 'binary', op => 'Eq',
	left  => { type => 'column', name => 'app' },
	right => { type => 'literal', value => 'other' },
}, 'the cached template instantiates the new bind as a Literal');
my $gen = $cdb->bump_generation;
is($gen, 2, 'bump_generation advances the schema generation');
is($cdb->plan_cache_stats->{size}, 0, 'the generation change clears cached plans');
is($cdb->plan_cache_stats->{generation}, 2, 'the new generation is recorded');

{
	my $created = $cdb->tx(sub { $cdb->insert('people', { name => 'tx' }) });
	ok(defined $created, 'tx works without a cycle on a cache with plans');
}

{
	my $slack = JawnOS::DB->house_connection(dbfile => $file, sqlite => $sdb->sqlite, engine => 'jawnql');
	is($slack->engine, 'sqlite', 'house_connection falls back to SQLite with no jawnql run_ir backend');
	my $jawnql = JawnOS::DB->house_connection(
		dbfile => $file, sqlite => $sdb->sqlite, engine => 'jawnql',
		backend => ParityBackend->new(next => []),
	);
	is($jawnql->engine, 'jawnql', 'house_connection uses jawnql when a run_ir backend is supplied');
	is(JawnOS::DB->house_connection(dbfile => $file, sqlite => $sdb->sqlite)->engine,
		'sqlite', 'house_connection defaults to SQLite');
	is(JawnOS::DB->house_connection(
		dbfile => $file, sqlite => $sdb->sqlite, engine => 'jawnql',
		jawnql_socket => '/nonexistent/jawnqld.sock')->engine,
		'sqlite', 'house_connection falls back to SQLite when the jawnql socket is unreachable');
		is(JawnOS::DB->engine_for(), 'sqlite', 'with no jawnql backend or socket the default stays SQLite');
		is(JawnOS::DB->engine_for(jawnql_socket => '/tmp/jawnqld.sock'), 'jawnql',
			'the default prefers jawnql when a jawnql socket is configured');
		is(JawnOS::DB->engine_for(backend => ParityBackend->new(next => [])), 'jawnql',
			'the default prefers jawnql when a run_ir backend is configured');
		is(JawnOS::DB->engine_for(engine => 'sqlite', jawnql_socket => '/tmp/jawnqld.sock'), 'sqlite',
			'an explicit sqlite opt-out wins over a configured jawnql socket');
		my $def_jawnql = JawnOS::DB->house_connection(
			dbfile => $file, sqlite => $sdb->sqlite,
			backend => ParityBackend->new(next => []),
		);
		is($def_jawnql->engine, 'jawnql', 'house_connection defaults to jawnql when a run_ir backend connects');
		is(JawnOS::DB->house_connection(
			dbfile => $file, sqlite => $sdb->sqlite,
			jawnql_socket => '/nonexistent/jawnqld.sock')->engine,
			'sqlite', 'the default falls back to SQLite when the configured jawnql socket is unreachable');
		is(JawnOS::DB->house_connection(
			dbfile => $file, sqlite => $sdb->sqlite, engine => 'sqlite',
			backend => ParityBackend->new(next => []))->engine,
			'sqlite', 'an explicit sqlite opt-out wins over a configured jawnql backend');
		my $lazy = JawnOS::DB->house_connection(
			dbfile => $file, backend => ParityBackend->new(next => []),
		);
		is($lazy->engine, 'jawnql', 'house_connection takes jawnql from dbfile plus a run_ir backend');
		ok(!defined $lazy->{sqlite} && !defined $lazy->{db}, 'a jawnql connection opens no SQLite handle eagerly');
		ok($lazy->sqlite && $lazy->dbh, 'sqlite()/dbh() open the SQLite fallback lazily on demand');
		my $no_db = JawnOS::DB->house_connection(
			dbfile => '/nonexistent/never-created.db',
			backend => ParityBackend->new(next => []),
		);
		is($no_db->engine, 'jawnql', 'a jawnql connection does not need the SQLite file to exist');
		ok(!defined $no_db->{sqlite}, 'no SQLite handle is opened for the missing fallback file');
		my $opened = JawnOS::DB->house_connection(dbfile => $file);
		is($opened->engine, 'sqlite', 'house_connection opens the SQLite fallback from dbfile alone');
		ok($opened->sqlite && $opened->dbh, 'house_connection creates the SQLite handle and dbh itself');
		is($opened->query('SELECT count(*) AS n FROM people')->hash->{n},
			$sdb->query('SELECT count(*) AS n FROM people')->hash->{n},
			'the adapter-opened dbfile connection reads the database');
}
{
	open my $kfh, '<', "$FindBin::Bin/../lib/JawnOS/Domain/Key.pm" or die $!;
	local $/;
	my $key = <$kfh>;
	like($key, qr/JawnOS::DB->house_connection\(/, 'database_grabber opens the connection through the JawnOS::DB adapter');
	like($key, qr/db => \$adapter,/, 'database_grabber hands callers the adapter');
	like($key, qr/JAWNOS_JAWNQL_SOCKET/, 'database_grabber passes the jawnql socket option through');
	unlike($key, qr/Mojo::SQLite->new/, 'database_grabber does not construct a Mojo::SQLite handle itself');
	unlike($key, qr/^use Mojo::SQLite;/m, 'Key.pm does not import Mojo::SQLite directly');
}

done_testing();
