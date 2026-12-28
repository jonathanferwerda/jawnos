# tests-for: lib/JawnOS/Domain/Log.pm lib/JawnOS/Controller/manager_misc6.pm
# covers:    a stopped span that covers the whole view (its start before the
#            window and its stop past the reach) must still be fetched and
#            counted, so the timeline/background printer draws it when the
#            time machine sits between the two timestamps even though neither
#            timestamp falls inside the 10-minute scope window. Stopped rows
#            change type to 'stop', so the running (start/record) line has
#            already let them go.
use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use DBI;

my $root = "$FindBin::Bin/..";
my $log  = read_file("$root/lib/JawnOS/Domain/Log.pm");
my $misc = read_file("$root/lib/JawnOS/Controller/manager_misc6.pm");

like($log, qr/\$stopint \. ' > \? and ' \. \$tint \. ' < \?\)'/,
	'the viewer fetches a stopped span that covers the whole window');
like($log, qr/appointments indexed by idx9_appts/,
	'that line rides the stop_timestamp index for an empty live seek');
like($misc, qr/defined \$e \? \(\$s < \$window_end && \$e > \$period\)/,
	'the present filter counts a stopped span that overlaps the window');

# The SQL shape against a fixture window [2000,3000]: a walk whose start is
# before the window and stop is past the reach is the row the old three tests
# dropped.
{
	my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1 });
	$dbh->do('create table appointments (app text, timestamp text, stop_timestamp text, type text, stop_seen text)');
	my @rows = (
		[ 'walk',   '01000', '04600', 'stop',  'yes' ],
		[ 'old1',   '00500', '01500', 'stop',  'yes' ],
		[ 'inview', '02500', '04600', 'stop',  'yes' ],
		[ 'movie',  '01000', '04600', 'start', undef ],
	);
	$dbh->do('insert into appointments values (?,?,?,?,?)', undef, @{$_}) for @rows;
	my ($t, $fetch_end) = ('02000', '03000');
	my $seen = sub {
		my ($sql, @vars) = @_;
		my $got = {};
		my $rows = $dbh->selectall_arrayref($sql, undef, @vars);
		$got->{$_->[0]} = 1 for @$rows;
		return $got;
	};
	my %old;
	$old{$_} = 1 for (
		keys %{ $seen->('select app from appointments where timestamp between ? and ?', $t, $fetch_end) },
		keys %{ $seen->('select app from appointments where stop_timestamp between ? and ?', $t, $fetch_end) },
		keys %{ $seen->('select app from appointments where type in (?,?) and timestamp <= ? and (stop_timestamp is null or stop_timestamp = \'\' or stop_timestamp > ?)', 'start', 'record', $fetch_end, $t) },
	);
	is_deeply([sort keys %old], [qw/inview movie/],
		'fixture check: the old tests drop the covering walk');

	my %new = %old;
	$new{$_} = 1 for keys %{ $seen->('select app from appointments where stop_timestamp > ? and timestamp < ?', $fetch_end, $t) };
	is_deeply([sort keys %new], [qw/inview movie walk/],
		'the overlap line keeps the stopped walk begun before the scope');
}

done_testing();
