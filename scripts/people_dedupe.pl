#!/usr/bin/env perl
# people_dedupe.pl - find and merge duplicate person rows.
#
#   perl scripts/people_dedupe.pl [--json]
#   perl scripts/people_dedupe.pl --apply
#   perl scripts/people_dedupe.pl --apply --into UUID --name "Jon Ferwerda"
#
# The default is the dry run: every app key that owns more than one active row,
# which row is kept, which rows would merge into it, and how many references
# each of those rows holds. --apply moves those references, marks the duplicate
# rows `removed` (never deletes: the uuid is an audit trail) and creates the
# one-row-per-app index. --into merges every active row whose name matches a
# --name into that person, which is how one human left with two names - a
# rename that kept the old app key - is put back together.
#
# Two causes, and why they are not the same repair:
#   * three bulk sync passes before the app guard (2026-10) made one row per app
#     per pass; those rows are unreferenced and the oldest is the identity.
#   * a rename leaves the old app key and the new one under one construct_uuid,
#     each with its own people row; people_link_sync now treats the extra app as
#     an alias, and this script merges the rows it already made.
# docs/AGENTS-records.md.
use strict;
use warnings;
use FindBin;
chdir "$FindBin::Bin/.." or die "cannot find the jawnos root: $!";
require Mojo::JSON;
require './perl/subroutines.pl';

my (@names, $into, $set_name);
my ($json, $apply) = (0, 0);
for (my $i = 0; $i < @ARGV; $i++) {
	$json = 1 if $ARGV[$i] eq '--json';
	$apply = 1 if $ARGV[$i] eq '--apply';
	$into = $ARGV[$i + 1] // '' if $ARGV[$i] eq '--into';
	$set_name = $ARGV[$i + 1] // '' if $ARGV[$i] eq '--set-name';
	push @names, $ARGV[$i + 1] // '' if $ARGV[$i] eq '--name';
}
@names = grep { defined $_ && length $_ } @names;

my @REFS = (
	[ 'mailbox',        'contact' ],
	[ 'pen_messages',   'contact' ],
	[ 'tickets',        'person_uuid' ],
	[ 'paired_devices', 'person_uuid' ],
	[ 'voice_profile',  'person_uuid' ],
	[ 'face_profile',  'person_uuid' ],
);

sub refs_for {
	my ($uuid) = @_;
	return {} unless defined $uuid && length $uuid;
	my %out;
	foreach my $ref ( @REFS ) {
		my ($table, $column) = @{$ref};
		my $n = eval { subs::db_query("select count(*) as n from $table where $column = ?", $uuid)->hash->{'n'} } || 0;
		$out{$table} = $n + 0 if $n;
	}
	return \%out;
}

sub active_rows {
	return [ grep { ref $_ eq 'HASH' && (($_->{'status'} // '') eq 'active') }
		@{ subs::db_select('people', undef, {})->hashes } ];
}

my $rows = active_rows();
my $plan = subs::people_duplicate_groups($rows);
my @app_groups = @{ $plan->{'app_groups'} || [] };
my @name_groups = @{ $plan->{'name_groups'} || [] };
if (@names) {
	my %want = map { subs::_self_norm($_) => 1 } @names;
	@name_groups = grep { $want{ $_->{'name'} } } @name_groups;
}

my $index_ready = eval {
	subs::db_query("select name from sqlite_master where type = 'index' and name = 'idx4_people_app'")->hash;
} ? 1 : 0;

if ($json) {
	print Mojo::JSON::encode_json({
		people            => scalar @{$rows},
		app_groups        => \@app_groups,
		name_groups       => \@name_groups,
		index_present     => $index_ready,
		applied           => 0,
	}), "\n";
	exit 0;
}

my $refs_of_group = sub {
	my ($uuids) = @_;
	my %total;
	foreach my $uuid ( @{$uuids} ) {
		my $refs = refs_for($uuid);
		$total{$_} += $refs->{$_} for keys %{$refs};
	}
	return \%total;
};

my @app_total;
foreach my $group ( @app_groups ) {
	my $refs = $refs_of_group->([ $group->{'canonical'}, @{ $group->{'duplicates'} } ]);
	push @app_total, { %{$group}, refs => $refs };
}

printf "people: %d active rows\n", scalar @{$rows};
printf "app keys with duplicate rows: %d (%d rows would merge)\n",
	scalar @app_total, 0 + eval { my $n = 0; $n += scalar @{ $_->{'duplicates'} } for @app_total; $n };
foreach my $group ( @app_total ) {
	my $refs = $group->{'refs'};
	my $sum = 0;
	$sum += $refs->{$_} for keys %{$refs};
	printf "  %-28s keep %s  merge %s  (%s)\n",
		$group->{'app'}, $group->{'canonical'},
		join(',', @{ $group->{'duplicates'} }),
		$sum ? join(', ', map { $_ . ' ' . $refs->{$_} } sort keys %{$refs}) : 'no references';
}

printf "names with more than one active row: %d\n", scalar @name_groups;
foreach my $group ( @name_groups ) {
	my $refs = $refs_of_group->($group->{'uuids'});
	my $sum = 0;
	$sum += $refs->{$_} for keys %{$refs};
	printf "  %-28s %3d rows  apps: %s  (%s)\n",
		$group->{'name'}, $group->{'count'},
		join(',', map { length $_ ? $_ : 'login' } @{ $group->{'apps'} }),
		$sum ? join(', ', map { $_ . ' ' . $refs->{$_} } sort keys %{$refs}) : 'no references';
}
printf "one-row-per-app index: %s\n", $index_ready ? 'present' : 'missing';

unless ($apply) {
	print "\ndry run. --apply merges these rows (references move, rows become 'removed').\n";
	exit 0;
}

# The named merge runs first: it names the row that should own every app key of
# one human, so the app groups below then find that row already canonical.
my ($merged, $moved, @errors) = (0, 0);
if (length $into) {
	my $target = eval { subs::db_select('people', [ 'uuid', 'status' ], { uuid => $into })->hash };
	unless ($target) {
		die "people_dedupe: --into $into is not a person\n";
	}
	foreach my $group ( @name_groups ) {
		foreach my $uuid ( @{ $group->{'uuids'} } ) {
			next if $uuid eq $into;
			my $res = eval { subs::people_person_merge($uuid, $into) };
			if (ref $res eq 'HASH' && $res->{'ok'}) {
				$merged++;
				$moved += $_ for values %{ $res->{'moved'} || {} };
			}
			else {
				push @errors, ($res->{'error'} // 'merge failed') . ' ' . $uuid;
			}
		}
	}
	if (length $set_name) {
		subs::db_update('people', { name => $set_name, server_time => subs::rightNow() }, { uuid => $into });
	}
	$rows = active_rows();
	$plan = subs::people_duplicate_groups($rows);
	@app_groups = @{ $plan->{'app_groups'} || [] };
}

foreach my $group ( @app_groups ) {
	my $target = $group->{'canonical'};
	if (length $into && $into eq $target) {
		# already the named owner
	}
	foreach my $uuid ( @{ $group->{'duplicates'} } ) {
		my $res = eval { subs::people_person_merge($uuid, $target) };
		if (ref $res eq 'HASH' && $res->{'ok'}) {
			$merged++;
			$moved += $_ for values %{ $res->{'moved'} || {} };
		}
		else {
			push @errors, ($res->{'error'} // 'merge failed') . ' ' . $uuid;
		}
	}
}

my $indexed = 0;
{
	my $ok = eval {
		subs::db_query("create unique index if not exists idx4_people_app on people (app) where status = 'active' and app is not null and app <> ''");
		1;
	};
	my $present = eval {
		subs::db_query("select name from sqlite_master where type = 'index' and name = 'idx4_people_app'")->hash;
	};
	$indexed = ($ok && $present) ? 1 : 0;
}

printf "\nmerged %d row(s), moved %d reference(s)\n", $merged, $moved;
printf "one-row-per-app index: %s\n", $indexed ? 'present' : 'NOT created (duplicates remain?)';
print "error: $_\n" for @errors;
exit(@errors ? 1 : 0);
