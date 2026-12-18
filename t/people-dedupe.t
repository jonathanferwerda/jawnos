# tests-for: lib/JawnOS/Domain/People.pm lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/Migrations.pm lib/JawnOS/Manager/Part20.pm database/schema.sql scripts/people_dedupe.pl
# covers:    One person per human. A rename leaves the old app key and the new
#            one under one construct_uuid, so people keyed by app held two rows
#            for the same person; people_construct_apps names one owner and the
#            rest as aliases, and people_person_merge moves the references
#            before the row is marked removed. people_duplicate_groups is the
#            dry-run the script prints, with the oldest row canonical (the rule
#            _self_identity_fresh already uses). The index keeps a later sync
#            from making another row for the same app key.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

subs::preload('people_construct_apps');
subs::preload('people_duplicate_groups');
subs::preload('people_person_merge');

my $root = root();

# --- one app key per construct ------------------------------------------------

{
	my $index = {
		person_apps => [ 'jon_ferwerda', 'jonathan_ferwerda', 'elise_dekker', 'plain' ],
		apps => {
			jon_ferwerda      => { construct_uuid => 'Zq2ggKHT' },
			jonathan_ferwerda => { construct_uuid => 'Zq2ggKHT' },
			elise_dekker      => { construct_uuid => 'other' },
			plain             => {},
		},
	};
	my $got = subs::people_construct_apps($index, {});
	is_deeply(
		[ sort @{ $got->{'person_apps'} } ],
		[ 'elise_dekker', 'jon_ferwerda', 'plain' ],
		'two app keys of one construct yield one person app, deterministically'
	);
	is_deeply($got->{'alias'}, { jonathan_ferwerda => 'jon_ferwerda' },
		'the older alias points at the construct owner');

	# the app that already owns a row keeps it, so a rerun never moves the identity
	my $again = subs::people_construct_apps($index, { jonathan_ferwerda => 1 });
	is_deeply($again->{'alias'}, { jon_ferwerda => 'jonathan_ferwerda' },
		'an app that already has a person row wins the construct');
}

# --- duplicate groups --------------------------------------------------------

{
	my $rows = [
		{ uuid => 'c', app => 'elise_dekker', name => 'Elise Dekker', status => 'active', created => '3' },
		{ uuid => 'a', app => 'elise_dekker', name => 'Elise Dekker', status => 'active', created => '1' },
		{ uuid => 'b', app => 'elise_dekker', name => 'Elise Dekker', status => 'active', created => '2' },
		{ uuid => 'd', app => 'ben_prins',    name => 'Ben Prins',    status => 'active', created => '1' },
		{ uuid => 'e', app => '',             name => 'Jon Ferwerda', status => 'active', created => '9' },
		{ uuid => 'f', app => '',             name => 'jon  ferwerda', status => 'active', created => '8' },
		{ uuid => 'g', app => 'elise_dekker', name => 'Elise Dekker', status => 'removed', created => '0' },
	];
	my $plan = subs::people_duplicate_groups($rows);
	is(scalar @{ $plan->{'app_groups'} }, 1, 'only the app with several active rows is a group');
	is($plan->{'app_groups'}[0]{'canonical'}, 'a', 'the oldest row is the canonical one');
	is_deeply($plan->{'app_groups'}[0]{'duplicates'}, [ 'b', 'c' ], 'the newer rows are the duplicates');
	my ($jon) = grep { $_->{'name'} eq 'jon ferwerda' } @{ $plan->{'name_groups'} };
	ok($jon, 'the two spellings of one person are one name group');
	is($jon->{'count'}, 2, 'both spellings count');
	is_deeply($jon->{'uuids'}, [ 'e', 'f' ], 'both rows are named');
}

# --- merge refuses the shapes that would lose a person ----------------------

is(subs::people_person_merge('', 'x')->{'error'}, 'missing_person', 'an empty from is refused');
is(subs::people_person_merge('x', 'x')->{'error'}, 'same_person', 'merging a row into itself is refused');

# --- the guard is in the schema and the migration ---------------------------

my $schema = read_file("$root/database/schema.sql");
like($schema, qr/create unique index if not exists idx4_people_app on people \(app\) where status = 'active' and app is not null and app <> ''/i,
	'the schema pins one people row per app key');

my $migrations = read_file("$root/lib/JawnOS/Domain/Migrations.pm");
like($migrations, qr/idx4_people_app/, 'an existing database gains the same index');

my $sync = read_file("$root/lib/JawnOS/Manager/Part20.pm");
like($sync, qr/people_construct_apps\(\$index/, 'the sync collapses a construct left with two app keys');
like($sync, qr/people_person_merge\(\$row->\{'uuid'\}/, 'the sync moves an alias row\'s references');

my $script = read_file("$root/scripts/people_dedupe.pl");
like($script, qr/--apply/, 'the repair is a dry run unless --apply is given');
like($script, qr/status => 'removed'|people_person_merge/, 'rows are marked removed, never deleted');

done_testing();
