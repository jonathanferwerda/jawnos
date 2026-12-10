# tests-for: lib/JawnOS/Domain/Warehouse.pm
# covers:    a task write whose uuid is not in the list, or whose name/uuid is
#            missing, leaves the checklist untouched and writes no warning; a
#            child entry with no uuid is skipped; a cyclic task chain stops at
#            the depth guard instead of recursing forever; a real write still
#            updates the entry.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use Mojo::JSON qw(encode_json);
use JawnOSTest;

{
	package GuardCtx;
	sub new { bless {}, shift }
	sub param { return undef }
}

# A query object the writer's appointment path can call without a database.
{
	package GuardRows;
	sub new { my ($class, $rows) = @_; bless { rows => $rows }, $class }
	sub hashes { $_[0]->{'rows'} }
}

my %lists;
my $grab_calls = 0;
my @appointments;
my @deletes;

{
	no warnings 'redefine';
	local *subs::setting_grabber = sub {
		my ($request) = @_;
		$grab_calls++;
		return undef unless (($request->{'setting'} // '') eq 'tasks');
		my $app = $request->{'app'};
		return encode_json($lists{$app}) if defined $app && exists $lists{$app};
		return undef;
	};
	local *subs::settings_grabber = sub { return { colour => '#abc', duration => '5m', worth => '' } };
	local *subs::db_query = sub { return GuardRows->new([]) };
	local *subs::rightNow = sub { return 9_999_999_999 };
	local *subs::unformat_name = sub { return $_[0] };
	local *Manager::appointment_writer = sub {
		push @appointments, { %{$_[1]} };
		return { uuid => 'written', server_time => 1 };
	};
	local *Manager::delete_app = sub { push @deletes, [ @_ ]; return 1 };

	my @warnings;
	local $SIG{__WARN__} = sub { push @warnings, $_[0] };

	# ------------------------------------------------------- an unknown uuid
	$lists{'shower'} = [
		{ uuid => 'tw', task => 'washing', appt => 'off', colour => '#abc', completed => 'off' },
	];
	$grab_calls = 0;
	@warnings = ();
	my $unchanged = &subs::task_writer(GuardCtx->new, {
		papp => 'shower',
		app => 'shower',
		timestamp => 1,
		uuid => 'gone',
		name => 'completed',
		value => 'off',
		server_time => 1,
	});
	is_deeply($unchanged, $lists{'shower'}, 'an unknown uuid leaves the checklist untouched');
	is($grab_calls, 1, 'and the parent walk is not entered');
	is(scalar @warnings, 0, 'no warning is written');

	# -------------------------------------- a child entry that carries no uuid
	$lists{'shower'} = [
		{ uuid => 'tw', task => 'washing', appt => 'off', colour => '#abc', completed => 'off' },
	];
	$lists{'washing'} = [ { task => 'rinse', colour => '#def' } ];
	$grab_calls = 0;
	@warnings = ();
	my $childless = &subs::task_writer(GuardCtx->new, {
		papp => 'shower',
		app => 'shower',
		timestamp => 1,
		uuid => 'tw',
		name => 'completed',
		value => 'off',
		server_time => 1,
	});
	is(scalar @warnings, 0, 'a child without a uuid writes no warning');
	is($grab_calls, 2, 'the parent list is read once, then the walk stops');
	ok(ref $childless eq 'ARRAY', 'the writer still returns the list');

	# ----------------------------------------- no name or no uuid at all
	my $before = [ { uuid => 'tw', task => 'washing', appt => 'off', colour => '#abc', completed => 'off' } ];
	$lists{'shower'} = [ { %{$before->[0]} } ];
	@warnings = ();
	my $nameless = &subs::task_writer(GuardCtx->new, {
		papp => 'shower',
		app => 'shower',
		timestamp => 1,
		uuid => 'tw',
		name => undef,
		value => 'off',
		server_time => 1,
	});
	is_deeply($nameless, $before, 'a write with no name leaves the checklist untouched');
	my $uuidless = &subs::task_writer(GuardCtx->new, {
		papp => 'shower',
		app => 'shower',
		timestamp => 1,
		uuid => undef,
		name => 'completed',
		value => 'off',
		server_time => 1,
	});
	is_deeply($uuidless, $before, 'a write with no uuid leaves the checklist untouched');
	is(scalar @warnings, 0, 'still no warning');

	# ------------------------------------------------------ a real write works
	$lists{'shower'} = [ { uuid => 'tw', task => 'washing', appt => 'off', colour => '#abc', completed => 'off' } ];
	$lists{'washing'} = [];
	@warnings = ();
	my $written = &subs::task_writer(GuardCtx->new, {
		papp => 'shower',
		app => 'shower',
		timestamp => 1,
		uuid => 'tw',
		name => 'completed',
		value => 'on',
		server_time => 1,
	});
	my ($entry) = grep { $_->{'uuid'} eq 'tw' } @{$written};
	is($entry->{'completed'}, 'on', 'a real write still updates the checklist');
	is(scalar @warnings, 0, 'and writes no warning');

	# ----------------------------------------- a cycle in the task chain
	$lists{'alpha'} = [ { uuid => 'a', task => 'beta', appt => 'off', colour => '#abc' } ];
	$lists{'beta'}  = [ { uuid => 'b', task => 'alpha', appt => 'off', colour => '#abc' } ];
	$grab_calls = 0;
	@warnings = ();
	my $cycled;
	my $returned = eval {
		local $SIG{ALRM} = sub { die "task_writer did not stop\n" };
		alarm 10;
		$cycled = &subs::task_writer(GuardCtx->new, {
			papp => 'alpha',
			app => 'alpha',
			timestamp => 1,
			uuid => 'a',
			name => 'completed',
			value => 'off',
			server_time => 1,
		});
		alarm 0;
		1;
	};
	alarm 0;
	ok($returned, 'a cyclic task chain returns instead of recursing forever') or diag($@);
	ok(ref $cycled eq 'ARRAY', 'and still returns a checklist');
	cmp_ok($grab_calls, '<=', 70, 'the walk stops at the depth guard');
	is(scalar @warnings, 0, 'and writes no warning');
	is(scalar @appointments, 0, 'and no appointment');
	is(scalar @deletes, 0, 'and no delete');
}

done_testing();
