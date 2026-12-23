# tests-for: lib/JawnOS/Domain/File.pm
# covers:    a cache write updates its row in place and inserts only when none exists, so an
#            interrupted write can never erase the value that was there (the balance history's month).

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use Sereal::Encoder qw(encode_sereal);
use JawnOSTest;

# The domain layer is lazy: load the real definition before the local *subs::
# stubs below, or a later module load would replace them.
subs::preload('cache_set');
subs::preload('cache_get');

# The smallest stand-in for a Mojo::SQLite::Results: what cache_set asks of it
# is ->hashes (a row lookup) and, for a write, ->rows.
package FakeRows;
sub new {
	my ($class, $rows, $hashes) = @_;
	return bless { rows => $rows, hashes => $hashes || [] }, $class;
}
sub rows   { $_[0]->{'rows'} }
sub hashes { $_[0]->{'hashes'} }

package main;

my $NOW = 1_700_000_000_000;

# cache_set reads these through the package (not lexically), so a local glob
# replaces them for the call. The write helpers are recorded so the test can
# prove what was and was not attempted.
my (@calls, $existing, $lookup_fails);
sub _install {
	@calls = ();
	local $subs::device = 'computer';
	local *subs::rightNow = sub { $NOW };
	local *subs::unformat_name = sub { $_[0] };
	local *subs::ago_calc = sub { my ($spec, $now) = @_; return defined $now ? $now : $NOW };
	local *subs::setting_grabber = sub { {} };
	local *subs::database_grabber = sub { return () };
	local *subs::random_string_creator = sub { 'fresh-uuid' };
	local *subs::db_select_simple = sub {
		push @calls, 'select';
		die "database is locked\n" if $lookup_fails;
		return FakeRows->new($existing ? 1 : 0, $existing ? [ { uuid => $existing } ] : []);
	};
	local *subs::db_update = sub {
		my ($table, $data, $where) = @_;
		push @calls, [ 'update', $table, $data, $where ];
		return FakeRows->new(1);
	};
	local *subs::db_insert = sub {
		my ($table, $data) = @_;
		push @calls, [ 'insert', $table, $data ];
		return FakeRows->new(1);
	};
	# The old implementation deleted first; any hit here is the regression.
	local *subs::db_delete = sub { push @calls, 'delete'; return FakeRows->new(1) };
	&subs::cache_set({ app => '__president', context => 'ai_balance', warranty => '-40d' }, { history => { deepseek => [ 1, 2 ] } });
}

my $printed = sub { map { ref $_ eq 'ARRAY' ? $_->[0] : $_ } @calls };

# An existing row is updated where it stands: no delete, no second row.
$existing = 'row-uuid';
$lookup_fails = 0;
{
	_install();
}
is_deeply([ $printed->() ], [ 'select', 'update' ], 'an existing row is updated in place, not deleted and re-inserted');
my ($update) = grep { ref $_ eq 'ARRAY' && $_->[0] eq 'update' } @calls;
is($update->[3]->{'uuid'}, 'row-uuid', 'the update is addressed by the row it found');
ok(defined $update->[2]->{'data'} && length $update->[2]->{'data'}, 'the serialized value is written');
is($update->[2]->{'warranty'}, $NOW, 'the warranty is written with the value');
is($update->[2]->{'server_time'}, $NOW, 'the server time is written with the value');

# No row yet: one insert, and still no delete.
$existing = undef;
$lookup_fails = 0;
{
	_install();
}
is_deeply([ $printed->() ], [ 'select', 'insert' ], 'only a missing row is inserted');
my ($insert) = grep { ref $_ eq 'ARRAY' && $_->[0] eq 'insert' } @calls;
is($insert->[2]->{'app'}, '__president', 'the insert carries the app');
is($insert->[2]->{'context'}, 'ai_balance', 'the insert carries the context');
is($insert->[2]->{'device'}, 'computer', 'the insert is per device');
is($insert->[2]->{'uuid'}, 'fresh-uuid', 'the insert mints a uuid');

# A write that cannot read the row must not erase it (and must not guess).
$existing = 'row-uuid';
$lookup_fails = 1;
{
	_install();
}
is_deeply([ $printed->() ], [ 'select' ], 'an unreadable row is left alone, not overwritten or deleted');

# --- a duplicated key answers with the newest row ---------------------------
# A rename relabelled an old wrapper or header onto an app, or two workers raced
# the insert, so one key can have two rows. The newest write is the one the app
# is wearing; a read must not return the older copy just because it came first.
{
	my @seen;
	local $subs::device = 'computer';
	local *subs::db_select_simple = sub {
		my ($table, $columns, $params) = @_;
		push @seen, { %{$params} };
		return FakeRows->new(2, [
			{ data => encode_sereal({ contents => 'old' }), uuid => 'old-row', warranty => $NOW, server_time => 1000, timestamp => 1000 },
			{ data => encode_sereal({ contents => 'new' }), uuid => 'new-row', warranty => $NOW, server_time => 2000, timestamp => 2000 },
		]);
	};
	my $got = &subs::cache_get({ app => 'coffee', context => 'template' });
	is($got->{'contents'}, 'new', 'a duplicated key answers with the newest row');
	is($seen[0]->{'device'}, 'computer', 'and the read stays scoped to this device');
}

# --- a cache write with no explicit warranty keeps a future warranty --------
# alarm_haircut deletes rows whose warranty is behind now. A missing app
# warranty setting used to resolve ago_calc('') to now, wiping the step source
# state at every hourly haircut; the house warranty (then '-10d') is used instead.
{
	my @specs;
	local $subs::device = 'computer';
	local *subs::rightNow = sub { $NOW };
	local *subs::unformat_name = sub { $_[0] };
	local *subs::ago_calc = sub { my ($spec, $when) = @_; push @specs, $spec; return $when + 10 * 24 * 3600 * 1000 };
	my $written;
	local *subs::setting_grabber = sub { my ($p) = @_; return $p->{'app'} eq 'me' ? '-10y' : undef };
	local *subs::db_select_simple = sub { FakeRows->new(0, []) };
	local *subs::db_insert = sub { my ($t, $d) = @_; $written = $d; return FakeRows->new(1) };
	local *subs::db_update = sub { FakeRows->new(1) };
	&subs::cache_set({ app => 'stepapp', context => 'state' }, { counter => 1 });
	is($specs[0], '-10y', 'a missing app warranty falls through to the house warranty, not now');
	is($written->{'warranty'}, $NOW + 10 * 24 * 3600 * 1000, 'and the stored warranty is ahead of the write');
}
{
	my @specs;
	local $subs::device = 'computer';
	local *subs::rightNow = sub { $NOW };
	local *subs::unformat_name = sub { $_[0] };
	local *subs::ago_calc = sub { my ($spec, $when) = @_; push @specs, $spec; return $when + 10 * 24 * 3600 * 1000 };
	local *subs::setting_grabber = sub { return undef };
	local *subs::db_select_simple = sub { FakeRows->new(0, []) };
	local *subs::db_insert = sub { FakeRows->new(1) };
	local *subs::db_update = sub { FakeRows->new(1) };
	&subs::cache_set({ app => 'stepapp', context => 'state' }, { counter => 1 });
	is($specs[0], '-10d', 'with no warranty setting the ten-day default is used');
}

done_testing();
