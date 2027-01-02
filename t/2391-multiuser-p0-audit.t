# tests-for: scripts/multiuser_p0_audit.pl
# covers:    the multi-user identity pre-flight (P0) audit is read-only and
#            reports person ids, house_uuid, duplicate app identities, sc_*
#            references and a device-local settings proposal.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Temp qw(tempdir);
use DBI;
use JSON::PP qw(decode_json);
use Digest::MD5 qw(md5_hex);

sub slurp_raw {
	my ($file) = @_;
	open my $fh, '<:raw', $file or die $!;
	local $/;
	my $data = <$fh>;
	close $fh;
	return defined $data ? $data : '';
}

my $dir = tempdir(CLEANUP => 1);
my $db = "$dir/p0.db";
my $dbh = DBI->connect("dbi:SQLite:dbname=$db", '', '', { RaiseError => 1, PrintError => 0 });
$dbh->do(q{create table settings (setting VARCHAR(50), value VARCHAR(50), timestamp VARCHAR(25), id INTEGER PRIMARY KEY, app VARCHAR(50), server_time VARCHAR(500), browser_tab_id VARCHAR(255), uuid VARCHAR(255) unique, ost VARCHAR(25), subsetting VARCHAR(255), seed VARCHAR(5), device VARCHAR(255))});
$dbh->do(q{create table people (uuid VARCHAR(255) unique, name VARCHAR(255), privilege VARCHAR(25), status VARCHAR(25), created VARCHAR(255), ost VARCHAR(25), server_time VARCHAR(255), app VARCHAR(255))});
my $s = $dbh->prepare(q{insert into settings (app, setting, value, device) values (?,?,?,?)});
my $p = $dbh->prepare(q{insert into people (uuid, name, privilege, status, app) values (?,?,?,?,?)});

# people rows and person apps (settings pos = person)
$p->execute('p-uuid-1', 'Alice', 'citizen', 'active', 'alice_app');
$p->execute('p-uuid-2', 'Alice', 'citizen', 'active', 'alice_alias');
$p->execute('p-uuid-3', 'Bob', 'citizen', 'active', 'bob_app');
$p->execute('p-uuid-4', 'Desk', 'citizen', 'active', '');
$p->execute('p-uuid-5', 'Alice', 'citizen', 'removed', 'alice_app');
$p->execute('p-uuid-d1', 'Sam', 'citizen', 'active', 'sam_app1');
$p->execute('p-uuid-d2', 'Sam2', 'citizen', 'active', 'sam_app1');
$p->execute('p-uuid-6', 'Dave', 'citizen', 'active', 'dave_app');
for my $a (qw(alice_app bob_app carol_app dave_app)) {
	$s->execute($a, 'pos', 'person', 'computer');
}

# app identity values (settings setting = uuid)
for my $row (
	['alice_app', 'U-ALICE', 'computer'], ['alice_app', 'U-ALICE', 'laptop'],
	['bob_app', 'U-BOB', 'computer'], ['carol_app', 'U-CAROL', 'computer'],
	['dave_app', 'U-D1', 'computer'], ['dave_app', 'U-D2', 'laptop'],
	['app_multi', 'U-M1', 'computer'], ['app_multi', 'U-M2', 'laptop'],
	['app_shared1', 'U-SHARED', 'computer'], ['app_shared2', 'U-SHARED', 'computer'],
	['song', 'U-MOJI', 'computer'], ["song\x{e9}", 'U-MOJI', 'computer'],
	['idea1', 'U-IDEA1', 'computer'], ['note1', 'U-NOTE1', 'computer'],
	['health', 'U-HEALTH', 'computer'], ['music', 'U-MUSIC', 'computer'],
	['testing_garden', 'U-TG', 'computer'],
) {
	$s->execute($row->[0], 'uuid', $row->[1], $row->[2]);
}

# an app with a setting but no uuid row
$s->execute('no_uuid_app', 'colour', '#ffffff', 'computer');

# the only house_uuid is a fixture value
$s->execute('testing_garden', 'house_uuid', 'fixturehouse0000000000000000001', 'computer');

# sc_* references: one duplicate entry, one unresolved uuid, one people uuid
$s->execute('idea1', 'sc_idea', '["U-ALICE","U-BOB","U-MISSING","U-ALICE"]', 'computer');
$s->execute('note1', 'sc_person', '["p-uuid-1"]', 'computer');
$s->execute('idea1', 'sc_bad', 'not json', 'computer');

# operational settings whose value differs across devices
$s->execute('music', 'layout', 'a', 'computer');
$s->execute('music', 'layout', 'b', 'laptop');
$s->execute('health', 'thejawn_companion_size', 'small', 'computer');
$s->execute('health', 'thejawn_companion_size', 'large', 'laptop');
$s->execute('health', 'thejawn_companion_status', 'on', 'computer');
$s->execute('health', 'thejawn_companion_status', 'off', 'laptop');
$s->finish;
$p->finish;
$dbh->disconnect;

my $script = "$FindBin::Bin/../scripts/multiuser_p0_audit.pl";
my $before = md5_hex(slurp_raw($db));
my $out = qx{$^X "$script" --db "$db" --json 2>&1};
my $rc = $? >> 8;
is($rc, 0, 'the audit runs against a database') or diag($out);
is(md5_hex(slurp_raw($db)), $before, 'the audit does not modify the database');

my $j = eval { decode_json($out) };
ok(ref $j eq 'HASH', 'the audit prints JSON') or diag(substr($out, 0, 300));
ok($j->{'read_only'}, 'the audit reports itself read-only');

# people / person ids
is($j->{'people'}{'total_rows'}, 8, 'all people rows are counted');
is($j->{'people'}{'active_rows'}, 7, 'active people rows are counted');
is($j->{'people'}{'person_apps'}, 4, 'person apps come from pos/mab = person');
is($j->{'people'}{'active_with_person_app'}, 3, 'active people rows on a person app');
is($j->{'people'}{'active_without_app'}, 1, 'active people rows without an app are reported');
is(scalar @{ $j->{'people'}{'duplicate_active_app_keys'} }, 1, 'duplicate active app keys are reported');
is($j->{'people'}{'duplicate_active_app_keys'}[0]{'app'}, 'sam_app1', 'the duplicate app key is named');
is(scalar @{ $j->{'people'}{'names_with_multiple_active_rows'} }, 1, 'names with multiple active rows are reported');
is($j->{'people'}{'names_with_multiple_active_rows'}[0]{'name'}, 'Alice', 'the duplicate name is named');
is_deeply($j->{'people'}{'person_apps_without_active_people_row'}, ['carol_app'], 'a person app with no active people row is named');
is($j->{'people'}{'person_apps_with_multiple_uuids_across_devices'}[0]{'app'}, 'dave_app', 'a person app whose uuid differs across devices is reported');
is($j->{'people'}{'people_uuid_matching_an_app_uuid'}, 0, 'no people row uuid is an app identity uuid');
ok(!$j->{'people'}{'canonical_person_id'}, 'no canonical person id is present yet');
like($j->{'people'}{'proposal'}, qr/canonical person_id/, 'the audit proposes a canonical person id');

# house_uuid
is(scalar @{ $j->{'house'}{'house_uuid_rows'} }, 1, 'house_uuid rows are reported');
ok($j->{'house'}{'house_uuid_rows'}[0]{'value_is_fixture'}, 'a fixture house_uuid is flagged');
ok(!$j->{'house'}{'real_house_uuid_present'}, 'no production house_uuid is present');
is($j->{'house'}{'fixture_house_uuid_rows'}, 1, 'the fixture count is reported');

# app identity values
is($j->{'app_identity'}{'apps_with_uuid'}, 14, 'apps with a uuid setting are counted');
is($j->{'app_identity'}{'uuid_rows'}, 17, 'uuid rows are counted');
is($j->{'app_identity'}{'distinct_uuids'}, 14, 'distinct uuid values are counted');
is_deeply($j->{'app_identity'}{'apps_missing_uuid'}, ['no_uuid_app'], 'an app missing a uuid is named');
is(scalar @{ $j->{'app_identity'}{'apps_with_multiple_uuids_across_devices'} }, 2, 'apps whose uuid differs across devices are counted');
is($j->{'app_identity'}{'shared_uuid_groups'}->[0]{'count'}, 2, 'a shared uuid group has two apps');
is($j->{'app_identity'}{'encoding_variant_groups'}, 1, 'an encoding-variant app key group is told apart');
is($j->{'app_identity'}{'distinct_app_collision_groups'}, 1, 'a distinct-app uuid collision is told apart');

# sc_* references
is($j->{'sc_references'}{'total_rows'}, 3, 'sc_* rows are counted');
is($j->{'sc_references'}{'invalid_json_rows'}, 1, 'an invalid sc_* value is reported');
is($j->{'sc_references'}{'total_refs'}, 5, 'sc_* references are counted');
is($j->{'sc_references'}{'distinct_refs'}, 4, 'distinct sc_* references are counted');
is($j->{'sc_references'}{'duplicate_entries_within_arrays'}, 1, 'duplicate entries within one array are counted');
is($j->{'sc_references'}{'resolved_to_app_uuid_setting'}, 2, 'references resolving to an app uuid are counted');
is($j->{'sc_references'}{'resolved_to_people_uuid'}, 1, 'references resolving to a people uuid are counted');
is($j->{'sc_references'}{'unresolved_distinct'}, 1, 'unresolved references are counted');
is($j->{'sc_references'}{'unresolved_sample'}[0], 'U-MISSING', 'the unresolved reference is shown');

# device-local settings proposal
is($j->{'device_local'}{'unique_checked_rows'}, 0, 'no app has the unique flag checked');
is($j->{'device_local'}{'varying_app_setting_pairs_across_devices'}, 3, 'device-varying operational setting pairs are counted');
is($j->{'device_local'}{'top_varying_apps'}[0]{'app'}, 'health', 'the top varying app is named');
is($j->{'device_local'}{'top_varying_apps'}[0]{'varying_settings'}, 2, 'its varying setting count is reported');
is_deeply($j->{'device_local'}{'sync_excluded_settings'}, [qw(open_tabs scrollTop jopen dimensions)], 'the sync-excluded keys are listed');
ok(grep({ $_ eq 'open_tabs' } @{ $j->{'device_local'}{'proposed_device_local_keys'} }),
	'open_tabs is in the proposed device-local keys');

# a real house_uuid is recognised once one is present
$dbh = DBI->connect("dbi:SQLite:dbname=$db", '', '', { RaiseError => 1, PrintError => 0 });
$dbh->do(q{insert into settings (app, setting, value, device) values ('real_house', 'uuid', 'U-RH', 'computer')});
$dbh->do(q{insert into settings (app, setting, value, device) values ('real_house', 'house_uuid', 'REALHOUSE0000000000000000001', 'computer')});
$dbh->disconnect;
my $out2 = qx{$^X "$script" --db "$db" --json 2>&1};
my $j2 = eval { decode_json($out2) };
ok($j2->{'house'}{'real_house_uuid_present'}, 'a production house_uuid is recognised');
is($j2->{'house'}{'fixture_house_uuid_rows'}, 1, 'the fixture house_uuid is still counted');

# usage and a missing database
my $help = qx{$^X "$script" --help 2>&1};
is($? >> 8, 0, '--help exits 0');
like($help, qr/Read-only multi-user identity pre-flight/, '--help prints the usage');
my $missing = qx{$^X "$script" --db "$dir/nope.db" 2>&1};
is($? >> 8, 2, 'a missing database exits 2');

done_testing();
