#!/usr/bin/perl
# multiuser_p0_audit.pl - multi-user identity pre-flight (P0), read-only.
#
#   perl scripts/multiuser_p0_audit.pl [--db PATH] [--json]
#
# The multi-user P0 phase (docs/roadmap-handoff.md "Phases (rough, one
# developer)" and "Identity, UUIDs, and the active context") is a read-only
# audit before any identity row is written. This script reports:
#
#   - person ids: active people rows, the person apps (settings pos or mab =
#     person), duplicate active app keys and duplicate names, person apps with
#     no active people row, and whether a canonical person id exists (a
#     people row uuid is not the app's per-device settings uuid);
#   - house_uuid: every house_uuid setting row and whether a non-fixture
#     (production) value is present;
#   - app identity values: apps with a settings uuid, apps missing one, apps
#     whose uuid differs across devices, and uuid values shared by more than
#     one app (encoding-variant app keys are told apart from distinct apps);
#   - sc_* references: rows/refs per setting, duplicate entries within an
#     array, and whether each referenced uuid resolves to a settings uuid or a
#     people uuid or is unresolved;
#   - the device-local proposal: apps with the `unique` flag checked, the
#     app+setting pairs whose values differ across devices, the hard-coded
#     house-local keys in lib/JawnOS/Domain/Backup.pm, and a proposed list.
#
# Strictly read-only: the database is opened with PRAGMA query_only = 1 and
# the script never writes a row, a setting or a file. Findings and the dated
# record are docs/multiuser-p0.md.
#
# Exit 0 when the audit ran (findings are not failures), 2 on usage/setup errors.
use strict;
use warnings;
use utf8;

use FindBin qw($Bin);
use lib "$Bin/../lib";

use File::Spec ();
use Getopt::Long qw(GetOptions);
use JSON::PP ();
use JawnOS::DB;

binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');

my %opt;
GetOptions(\%opt, 'db=s', 'json', 'help|h') or usage(2);
usage(0) if $opt{'help'};

my $DB_PATH = defined $opt{'db'} && length $opt{'db'}
	? $opt{'db'} : './database/jawnos.db';
$DB_PATH = File::Spec->rel2abs($DB_PATH)
	unless File::Spec->file_name_is_absolute($DB_PATH);
unless (-e $DB_PATH) {
	print STDERR "multi-user P0 audit: no database at $DB_PATH - run this from the house's own tree or pass --db\n";
	exit 2;
}

my $DB = JawnOS::DB->new(dbfile => $DB_PATH);
unless (eval { $DB->query('PRAGMA query_only = 1'); 1 }) {
	print STDERR 'multi-user P0 audit: could not open ' . $DB_PATH . " read-only: $@\n";
	exit 2;
}

sub usage {
	my ($code) = @_;
	my $out = $code ? \*STDERR : \*STDOUT;
	print $out <<'USAGE';
  perl scripts/multiuser_p0_audit.pl [--db PATH] [--json]

  Read-only multi-user identity pre-flight (P0): person ids, house_uuid, app
  identity values, duplicate app identities, sc_* references and a
  device-local settings proposal. Never writes a row, a setting or a file.

  --db PATH   the database to read (default ./database/jawnos.db)
  --json      machine-readable JSON
  --help      this text
USAGE
	exit $code;
}

sub qrows {
	my ($sql, @binds) = @_;
	my $res = eval { $DB->query($sql, @binds) };
	return [] unless $res;
	my $h = eval { $res->hashes->to_array };
	return ref $h eq 'ARRAY' ? $h : [];
}
sub qone {
	my ($sql, @binds) = @_;
	my $res = eval { $DB->query($sql, @binds) };
	return {} unless $res;
	my $h = eval { $res->hash };
	return ref $h eq 'HASH' ? $h : {};
}
sub has_table {
	my ($name) = @_;
	return qone("select 1 as ok from sqlite_master where type='table' and name=?", $name)->{'ok'} ? 1 : 0;
}
sub has_col {
	my ($table, $col) = @_;
	return 0 unless has_table($table);
	for my $c ( @{ qrows('PRAGMA table_info(' . $table . ')') } ) {
		return 1 if ($c->{'name'} // '') eq $col;
	}
	return 0;
}
sub bool { return $_[0] ? JSON::PP::true : JSON::PP::false }
sub uniq_list {
	my %s;
	$s{$_} = 1 for grep { defined $_ && length $_ } @_;
	return [ sort keys %s ];
}
sub fold_name {
	my ($s) = @_;
	$s = lc(defined $s ? $s : '');
	$s =~ s/[^\x00-\x7f]+//g;
	$s =~ s/[^a-z0-9]+/ /g;
	$s =~ s/^\s+|\s+$//g;
	return $s;
}
sub mojibake_name {
	my ($s) = @_;
	return 0 unless defined $s;
	return ($s =~ /[\x{00c2}\x{00c3}\x{00c4}\x{00c5}\x{00e2}\x{00e3}\x{FFFD}]/) ? 1 : 0;
}

sub house_local_settings {
	my $file = "$Bin/../lib/JawnOS/Domain/Backup.pm";
	open my $fh, '<:raw', $file or return ();
	my $text = do { local $/; <$fh> };
	close $fh;
	return () unless defined $text && $text =~ /our\s+\@house_local_settings\s*=\s*qw\(([^)]*)\)\s*;/s;
	return grep { length $_ } split /\s+/, $1;
}

my $NOW = time();

# ---- people / person ids ----------------------------------------------------
my $people_ok = has_table('people') && has_col('people', 'uuid');
my @active = $people_ok
	? @{ qrows("select uuid, app, name, privilege, status from people where status='active'") }
	: ();
my @person_apps = @{ qrows("select distinct app from settings where setting in ('pos','mab') and value='person' order by app") };
my %is_person_app = map { ($_->{'app'} // '') => 1 } grep { defined $_->{'app'} && length $_->{'app'} } @person_apps;
my (%by_app, %by_name);
for my $r (@active) {
	my $app = defined $r->{'app'} ? $r->{'app'} : '';
	my $name = defined $r->{'name'} ? $r->{'name'} : '';
	push @{ $by_app{$app} }, $r if length $app;
	push @{ $by_name{$name} }, $r if length $name;
}
my @dup_apps = map {
	{ app => $_, count => scalar @{ $by_app{$_} }, uuids => [ map { $_->{'uuid'} } @{ $by_app{$_} } ] }
} grep { @{ $by_app{$_} } > 1 } sort keys %by_app;
my @dup_names = map {
	{ name => $_, count => scalar @{ $by_name{$_} }, apps => [ map { $_->{'app'} // '' } @{ $by_name{$_} } ] }
} grep { @{ $by_name{$_} } > 1 } sort keys %by_name;
my @active_person_apps = grep { $is_person_app{ $_->{'app'} // '' } } @active;
my @active_no_app = grep { !defined $_->{'app'} || $_->{'app'} eq '' } @active;
my %app_has_active = map { ($_->{'app'} // '') => 1 } grep { defined $_->{'app'} && length $_->{'app'} } @active;
my @person_apps_without_people = grep { !$app_has_active{ $_->{'app'} // '' } } @person_apps;
my %people_uuid = map { ($_->{'uuid'} // '') => 1 } grep { defined $_->{'uuid'} && length $_->{'uuid'} } @active;
my @person_app_uuid_variants = @{ qrows(
	"select app, count(distinct value) as n, group_concat(device, char(31)) as devices from settings"
	. " where setting='uuid' and app in (select app from settings where setting in ('pos','mab') and value='person')"
	. " group by app having n > 1 order by n desc, app"
) };
my %settings_uuid = map { ($_->{'value'} // '') => 1 } grep { defined $_->{'value'} && length $_->{'value'} } @{ qrows("select distinct value from settings where setting='uuid'") };
my $people_uuid_in_app_uuid = scalar grep { $people_uuid{$_} } keys %settings_uuid;
my $P = {
	people_table => bool($people_ok),
	total_rows => $people_ok ? (qone('select count(*) as n from people')->{'n'} // 0) + 0 : 0,
	active_rows => scalar @active,
	person_apps => scalar keys %is_person_app,
	active_with_person_app => scalar @active_person_apps,
	active_without_app => scalar @active_no_app,
	duplicate_active_app_keys => \@dup_apps,
	names_with_multiple_active_rows => \@dup_names,
	person_apps_without_active_people_row => [ map { $_->{'app'} } @person_apps_without_people ],
	person_apps_with_multiple_uuids_across_devices => [
		map {
			{ app => $_->{'app'}, distinct => ($_->{'n'} // 0) + 0, devices => uniq_list(split /\x1f/, ($_->{'devices'} // '')) }
		} @person_app_uuid_variants
	],
	people_uuid_matching_an_app_uuid => $people_uuid_in_app_uuid,
	canonical_person_id => bool(0),
	proposal => 'mint one canonical person_id per person (one record reused across clubs/teams) and keep the app name + aka as aliases; the per-device settings.uuid is an app identity value, not the person id',
};

# ---- house_uuid -------------------------------------------------------------
my @house_rows = @{ qrows("select app, value, device from settings where setting='house_uuid' order by app, device") };
my @house_real = grep { my $v = $_->{'value'} // ''; length $v && $v !~ /^fixture/i } @house_rows;
my @house_fixture = grep { ($_->{'value'} // '') =~ /^fixture/i } @house_rows;
my $H = {
	house_uuid_rows => [
		map {
			{
				app => $_->{'app'},
				device => $_->{'device'},
				value_is_fixture => bool((($_->{'value'} // '') =~ /^fixture/i)),
				value_present => bool(length($_->{'value'} // '') > 0),
				value_length => length($_->{'value'} // ''),
			}
		} @house_rows
	],
	real_house_uuid_present => bool(scalar @house_real),
	fixture_house_uuid_rows => scalar @house_fixture,
	proposal => 'mint one stable house_uuid per house (not a fixture value) and bind it to the house owner person id and keypair; no write during P0',
};

# ---- app identity values ----------------------------------------------------
my $A_agg = qone("select count(*) as rows, count(distinct app) as apps, count(distinct value) as uuids from settings where setting='uuid'");
my %has_uuid = map { ($_->{'app'} // '') => 1 } @{ qrows("select distinct app from settings where setting='uuid' and app is not null and app<>''") };
my @all_apps = @{ qrows("select distinct app from settings where app is not null and app<>'' order by app") };
my @missing_uuid = map { $_->{'app'} } grep { !$has_uuid{ $_->{'app'} // '' } } @all_apps;
my @multi_uuid = @{ qrows(
	"select app, count(distinct value) as n, group_concat(device, char(31)) as devices from settings where setting='uuid' group by app having n > 1 order by n desc, app"
) };
my @shared = @{ qrows(
	"select value, count(distinct app) as n, group_concat(app, char(31)) as apps from settings where setting='uuid' group by value having n > 1 order by n desc"
) };
my @shared_groups = map {
	my @names = @{ uniq_list(split /\x1f/, ($_->{'apps'} // '')) };
	my %fold = map { fold_name($_) => 1 } @names;
	my @mojibake = grep { mojibake_name($_) } @names;
	{
		uuid_prefix => substr(($_->{'value'} // ''), 0, 12),
		apps => \@names,
		count => scalar @names,
		encoding_variants => bool(scalar(keys %fold) == 1 && scalar(@names) > 1),
		mojibake_names => scalar @mojibake,
	}
} @shared;
my $enc_groups = scalar grep { $_->{'encoding_variants'} } @shared_groups;
my $APP = {
	apps_with_uuid => ($A_agg->{'apps'} // 0) + 0,
	uuid_rows => ($A_agg->{'rows'} // 0) + 0,
	distinct_uuids => ($A_agg->{'uuids'} // 0) + 0,
	apps_missing_uuid => \@missing_uuid,
	apps_with_multiple_uuids_across_devices => [
		map {
			{ app => $_->{'app'}, distinct => ($_->{'n'} // 0) + 0, devices => uniq_list(split /\x1f/, ($_->{'devices'} // '')) }
		} @multi_uuid
	],
	shared_uuid_groups => \@shared_groups,
	encoding_variant_groups => $enc_groups,
	distinct_app_collision_groups => (scalar @shared_groups) - $enc_groups,
};

# ---- sc_* references --------------------------------------------------------
my @sc_rows = @{ qrows("select setting, value from settings where setting like 'sc\\_%' escape '\\'") };
my %known_uuid = %settings_uuid;
my %known_person = $people_ok
	? map { ($_->{'uuid'} // '') => 1 } grep { defined $_->{'uuid'} && length $_->{'uuid'} } @{ qrows("select distinct uuid from people") }
	: ();
my ($total_refs, $bad_json, $dup_within) = (0, 0, 0);
my (%distinct, %resolved_uuid, %resolved_person, %unresolved, %per_setting);
my $json = JSON::PP->new;
for my $r (@sc_rows) {
	my $set = $r->{'setting'} // '';
	my $vals = eval { $json->decode(defined $r->{'value'} ? $r->{'value'} : '') };
	if (ref $vals ne 'ARRAY') { $bad_json++; next; }
	my %seen;
	$per_setting{$set}{'rows'}++;
	$per_setting{$set}{'refs'} += scalar @$vals;
	for my $u (@$vals) {
		next if ref $u;
		$u = "$u";
		$total_refs++;
		$dup_within++ if $seen{$u}++;
		$distinct{$u} = 1;
		if ($known_uuid{$u}) { $resolved_uuid{$u} = 1 }
		elsif ($known_person{$u}) { $resolved_person{$u} = 1 }
		else { $unresolved{$u} = 1 }
	}
}
my @unresolved_keys = sort keys %unresolved;
my @unresolved_sample = map { substr($_, 0, 12) } @unresolved_keys[0 .. (@unresolved_keys > 10 ? 9 : $#unresolved_keys)];
my $SC = {
	total_rows => scalar @sc_rows,
	invalid_json_rows => $bad_json,
	settings => [
		map { { setting => $_, rows => ($per_setting{$_}{'rows'} // 0) + 0, refs => ($per_setting{$_}{'refs'} // 0) + 0 } }
		sort keys %per_setting
	],
	total_refs => $total_refs,
	distinct_refs => scalar keys %distinct,
	duplicate_entries_within_arrays => $dup_within,
	resolved_to_app_uuid_setting => scalar keys %resolved_uuid,
	resolved_to_people_uuid => scalar keys %resolved_person,
	unresolved_distinct => scalar keys %unresolved,
	unresolved_sample => \@unresolved_sample,
};

# ---- device-local settings proposal ----------------------------------------
my $unique_agg = qone("select count(*) as n from settings where setting='unique' and value='checked'");
my @unique_apps = map { $_->{'app'} } @{ qrows("select distinct app from settings where setting='unique' and value='checked' and app is not null and app<>'' order by app") };
my @varying = @{ qrows(
	"select app, setting, count(distinct value) as n, count(distinct device) as devices from settings"
	. " where device is not null and device<>'all' and setting<>'uuid' group by app, setting having n > 1 order by n desc, app, setting"
) };
my %vary_by_app;
$vary_by_app{ $_->{'app'} // '' }++ for @varying;
my @top_varying = map { { app => $_, varying_settings => $vary_by_app{$_} } }
	sort { $vary_by_app{$b} <=> $vary_by_app{$a} || $a cmp $b } grep { length $_ } keys %vary_by_app;
@top_varying = @top_varying[0 .. (@top_varying > 15 ? 14 : $#top_varying)] if @top_varying;
my @house_local = house_local_settings();
my @sync_excluded = grep { my $s = $_; grep { $_ eq $s } qw(open_tabs scrollTop jopen dimensions) } @house_local;
my $D = {
	unique_checked_rows => ($unique_agg->{'n'} // 0) + 0,
	apps_with_unique_checked => \@unique_apps,
	varying_app_setting_pairs_across_devices => scalar @varying,
	top_varying_apps => \@top_varying,
	hard_coded_house_local_settings => \@house_local,
	sync_excluded_settings => \@sync_excluded,
	proposed_device_local_keys => \@house_local,
	proposed_unique_apps => [ map { $_->{'app'} } @top_varying ],
	note => 'the app unique flag (settings setting=unique checked) marks an app whose operational settings are device-local; the identity row (uuid, pos, mab, name, aka) must always merge even for a unique app; the hard-coded house-local keys are the other device-local cases',
};

my $RESULT = {
	schema => 'multiuser-p0-audit-v1',
	generated_epoch => $NOW,
	read_only => bool(1),
	people => $P,
	house => $H,
	app_identity => $APP,
	sc_references => $SC,
	device_local => $D,
};

if ($opt{'json'}) {
	print JSON::PP->new->canonical->pretty->encode($RESULT);
	exit 0;
}

print "multi-user identity pre-flight (P0) - read-only\n";
print "database: $DB_PATH\n\n";
printf "PEOPLE: %d active rows, %d person apps, %d active rows on a person app, %d active rows without an app\n",
	$P->{'active_rows'}, $P->{'person_apps'}, $P->{'active_with_person_app'}, $P->{'active_without_app'};
printf "  duplicate active app keys: %d; names with >1 active row: %d; person apps with no active people row: %d\n",
	scalar @dup_apps, scalar @dup_names, scalar @person_apps_without_people;
printf "  canonical person_id present: %s; people.uuid matching an app uuid: %d\n",
	$P->{'canonical_person_id'} ? 'yes' : 'no', $people_uuid_in_app_uuid;
printf "HOUSE: house_uuid rows %d (fixture %d, production %s)\n",
	scalar @house_rows, scalar @house_fixture, $H->{'real_house_uuid_present'} ? 'yes' : 'no';
printf "APP IDENTITY: %d apps with uuid (%d rows, %d distinct uuids); %d apps missing uuid\n",
	$APP->{'apps_with_uuid'}, $APP->{'uuid_rows'}, $APP->{'distinct_uuids'}, scalar @missing_uuid;
printf "  apps whose uuid differs across devices: %d; uuid values shared by >1 app: %d (%d encoding-variant, %d distinct-app collision)\n",
	scalar @multi_uuid, scalar @shared_groups, $enc_groups, $APP->{'distinct_app_collision_groups'};
printf "SC_* REFERENCES: %d rows, %d refs, %d distinct, %d duplicate entries within arrays\n",
	$SC->{'total_rows'}, $total_refs, $SC->{'distinct_refs'}, $dup_within;
printf "  resolved to an app uuid: %d; resolved to a people uuid: %d; unresolved: %d distinct\n",
	$SC->{'resolved_to_app_uuid_setting'}, $SC->{'resolved_to_people_uuid'}, $SC->{'unresolved_distinct'};
printf "DEVICE-LOCAL: unique=checked rows %d (apps: %s); app+setting pairs varying across devices %d\n",
	$D->{'unique_checked_rows'}, (@unique_apps ? join(', ', @unique_apps) : 'none'), scalar @varying;
printf "  hard-coded house-local keys: %s\n", (@house_local ? join(', ', @house_local) : 'none');
printf "  proposed unique apps (varying across devices): %s\n", (@top_varying ? join(', ', map { $_->{'app'} } @top_varying) : 'none');
print "\nNo row, setting or file was written.\n";
exit 0;
