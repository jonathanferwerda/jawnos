# tests-for: lib/JawnOS/Domain/Warehouse.pm
# covers:    task_grabber reads the child-app settings it uses (tasks, colour,
#            uuid) in one bulk query, and only asks settings_grabber for a child
#            that has a colour or tasks row, is a machine app, or is named for
#            the first time. A flat list with 180 uuid-only children must not
#            pay 180 reads on every task write.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use Mojo::JSON qw(encode_json);
use JawnOSTest;

require "$FindBin::Bin/../lib/JawnOS/Domain/Warehouse.pm";

{
	package TaskChildView;
	sub render_to_string { return '' }
}

my (@queries, %grab, @tasks);
for my $i (1 .. 180) {
	push @tasks, { uuid => "p$i", task => 'child_plain', timestamp => $i,
		completed => 'off', duration => 0, occurences => 0 };
}
for my $i (1 .. 10) {
	push @tasks, { uuid => "c$i", task => 'child_colour', timestamp => 1_000 + $i,
		completed => 'off', duration => 0, occurences => 0 };
}
for my $i (1 .. 5) {
	push @tasks, { uuid => "t$i", task => 'child_tasks', timestamp => 2_000 + $i,
		completed => 'off', duration => 0, occurences => 0 };
}
for my $i (1 .. 5) {
	push @tasks, { uuid => "n$i", task => 'child_new', timestamp => 3_000 + $i,
		completed => 'off', duration => 0, occurences => 0 };
}
for my $i (1 .. 5) {
	push @tasks, { uuid => "l$i", timestamp => 4_000 + $i,
		completed => 'off', duration => 0, occurences => 0 };
}

{
	no warnings 'redefine';
	no warnings 'once';
	local *subs::settings_grabber = sub {
		my ($request) = @_;
		$grab{$request->{'app'} // ''}++;
		return { colour => '#123456' } if ($request->{'app'} // '') eq 'child_colour';
		return { tasks => '[]' }        if ($request->{'app'} // '') eq 'child_tasks';
		return {};
	};
	local *subs::setting_grabber = sub {
		my ($request) = @_;
		return encode_json(\@tasks) if ($request->{'app'} // '') eq 'shopping_list';
		return undef;
	};
	local *subs::task_expiry_scan = sub { return $_[1] };
	local *subs::rightNow = sub { return 10_000 };
	local *subs::unformat_name = sub { return $_[0] };
	local *subs::duration_sayer = sub { return $_[0] };
	local *subs::time_abbrev_translator = sub { return 0 };
	local *subs::random_colour_grabber = sub { return '000000' };
	local *subs::setting_deleter = sub { return 1 };
	local *subs::controller_builder = sub { return bless {}, 'TaskChildView' };
	local *subs::setting_app_is_machine = sub { return 0 };
	local *subs::device_setter = sub { return 'computer' };
	local $gb::budget_modes = { duration => 1, occurences => 1 };
	local *subs::db_raw = sub {
		my ($sql, @args) = @_;
		push @queries, [ $sql, @args ];
		return [
			{ app => 'child_plain',  setting => 'uuid',   value => 'u1' },
			{ app => 'child_colour', setting => 'colour', value => '#123456' },
			{ app => 'child_tasks',  setting => 'tasks',  value => '[]' },
		];
	};

	my $got = &subs::task_grabber('shopping_list');
	ok(ref $got eq 'HASH', 'the list renders');
	is(scalar @queries, 1, 'one bulk settings query for the whole list');
	like($queries[0][0], qr/setting in \(\?,\?,\?\)/,
		'the bulk read asks for tasks, colour and uuid together');
	like($queries[0][0], qr/app in \(/, 'for every child app in the list');
	is($grab{'shopping_list'}, 1, 'the parent settings are read once');
	is($grab{'child_colour'}, 1, 'a child with a colour goes through settings_grabber');
	is($grab{'child_tasks'}, 1, 'a child with a tasks row does too');
	is($grab{'child_plain'}, undef, 'a child that holds only a uuid is not read');
	is($grab{'child_new'}, 1, 'a new child still gets its uuid row');
	my ($coloured) = grep { ($_->{'task'} // '') eq 'child_colour' } @{ $got->{'tasks'} || [] };
	is($coloured->{'colour'}, '#123456', 'the child colour still overrides the row');
}

done_testing();
