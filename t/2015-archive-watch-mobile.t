# tests-for: lib/JawnOS/Domain/Device.pm lib/JawnOS/Domain/Loader.pm perl/President.pl
# covers:    A neighbour row without an ip no longer warns once per row on every device_lister
#            poll: neighbour_own_ip() answers '' for it and the lister asks that instead of
#            comparing an undef. And a phone no longer forks the archive drive's watch, which
#            it can never host.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

subs::preload('neighbour_own_ip');

# ---- the row without an ip matches nothing, and says so quietly -------------
my $address = {
	eth0 => { ip => '192.168.1.106' },
	lo   => { ip => '127.0.0.1' },
};

is( &subs::neighbour_own_ip($address, { ip => '192.168.1.106' }), '192.168.1.106',
	'a neighbour carrying this machine\'s own address is itself' );
is( &subs::neighbour_own_ip($address, { ip_address => '192.168.1.106' }), '192.168.1.106',
	'a row that names it as ip_address is itself too' );
is( &subs::neighbour_own_ip($address, { ip => '10.0.0.9' }), '',
	'somebody else is not' );

my @warnings;
{
	local $SIG{'__WARN__'} = sub { push @warnings, @_ };
	is( &subs::neighbour_own_ip($address, {}), '', 'a row with no ip is nobody' );
	is( &subs::neighbour_own_ip($address, { ip => undef }), '', 'nor is a row whose ip is undef' );
}
is_deeply( \@warnings, [], 'neither warned: the undef compare is what wrote one line a second' );

is( &subs::neighbour_own_ip(undef, { ip => '192.168.1.106' }), '', 'an address that is not a hash is answered, not died on' );
is( &subs::neighbour_own_ip({ eth0 => 'not a hash' }, { ip => '192.168.1.106' }), '', 'and so is an interface row that is not a hash' );

# ---- the lister asks it, and the old compare is gone ------------------------
my $device = read_file("$FindBin::Bin/../lib/JawnOS/Domain/Device.pm");
like( $device, qr/\$n->\{'me'\} = 'me' if length &neighbour_own_ip\(\$d->\{'address'\}, \$n\);/,
	'device_lister marks a neighbour as itself through the helper' );
unlike( $device, qr/\$d->\{'address'\}->\{\$_\}->\{'ip'\} eq \$n->\{'ip'\}/,
	'the unguarded compare is gone' );

# ---- a phone does not fork the archive drive's watch ------------------------
my $president = read_file("$FindBin::Bin/../perl/President.pl");
like( $president, qr/job_archive_watch.*?\n\s*unless \$device eq 'mobile';/s,
	'the archive watch is skipped on a phone' );
like( $president, qr/job_minion_worker/,
	'the archive queue worker is still started on a phone (its own files still archive)' );

done_testing();
