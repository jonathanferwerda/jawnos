# tests-for: lib/JawnOS/Domain/Log.pm lib/JawnOS/Manager/Part26.pm lib/JawnOS/Domain/GuideTravel.pm lib/JawnOS/Controller/manager_travel.pm
# covers:    a still-running span begun before the view's scope must stay
#            visible: a start written with a duration (a music play) carries
#            its scheduled end in stop_timestamp while it runs, so "running"
#            is a start whose end is past the window's start (or no end),
#            never stop_timestamp-is-null alone. Stopped rows change type
#            to 'stop', which keeps finished spans out. The old null test
#            dropped a long movie from every small-scope view once its start
#            left the window, even though it was still playing.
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
my $p26  = read_file("$root/lib/JawnOS/Manager/Part26.pm");
my $gt   = read_file("$root/lib/JawnOS/Domain/GuideTravel.pm");
my $mt   = read_file("$root/lib/JawnOS/Controller/manager_travel.pm");

like($log, qr/\(type in \(\?,\?\) and ' \. \$tint \. ' <= \? and \(stop_timestamp is null or stop_timestamp = \\'\\' or ' \. \$stopint \. ' > \?\)\)/,
	'the viewer stick line is an overlap test, not a null-stop test');
like($log, qr/my \$presence = "\(.*?AND type IN \(\?,\?\) AND \$tint <= \?\)\)"/,
	'the details presence test shares the overlap rule');
like($p26, qr/or stop_timestamp > \?\) and type in \(\?,\?\) and timestamp > 0 and timestamp <= \?\)/,
	'travel_atlas_appointments counts a scheduled-end span as running');
like($gt, qr/or cast\(stop_timestamp as integer\) > \?\) and type in \('start','record'\)/,
	'guide travel trips count a scheduled-end span as running');
like($mt, qr/or stop_timestamp > \?\) and type in \(\?,\?\) and timestamp > 0 and timestamp <= \?\)/,
	'the travel controller counts a scheduled-end span as running');

# The SQL shapes themselves, against a fixture window [2000,3000]: the
# running movie (began 1000, scheduled end 4600, never stopped) is the row
# the old null test dropped.
{
	my $dbh = DBI->connect('dbi:SQLite:dbname=:memory:', '', '', { RaiseError => 1 });
	$dbh->do('create table appointments (app text, timestamp text, stop_timestamp text, type text, stop_seen text)');
	my @rows = (
		[ 'movie',  '01000', '04600', 'start', undef ],
		[ 'music2', '00900', undef,   'start', undef ],
		[ 'old1',   '00500', '01500', 'stop',  'yes' ],
		[ 'inview', '02100', '02900', 'stop',  'yes' ],
		[ 'spanin', '01500', '02500', 'stop',  'yes' ],
		[ 'old3',   '00200', '00800', 'stop',  'yes' ],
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
		keys %{ $seen->('select app from appointments where stop_timestamp is null and type in (?,?) and timestamp <= ?', 'start', 'record', $fetch_end) },
	);
	is_deeply([sort keys %old], [qw/inview music2 spanin/],
		'fixture check: the old null-stop rule drops the running movie');
	my %new;
	$new{$_} = 1 for (
		keys %{ $seen->('select app from appointments where timestamp between ? and ?', $t, $fetch_end) },
		keys %{ $seen->('select app from appointments where stop_timestamp between ? and ?', $t, $fetch_end) },
		keys %{ $seen->(q{select app from appointments where type in ('start','record') and timestamp <= ? and (stop_timestamp is null or stop_timestamp = '' or stop_timestamp > ?)}, $fetch_end, $t) },
	);
	is_deeply([sort keys %new], [qw/inview movie music2 spanin/],
		'the overlap rule keeps the running movie begun before the scope');
}

done_testing();
