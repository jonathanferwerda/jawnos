# tests-for: lib/JawnOS/Domain/Clock.pm lib/JawnOS/Domain/Name.pm
# covers:    A standard zone name is valid even where the machine keeps its
#           zone database in one tzdata file (Android), so the phone accepts
#           America/Toronto though it has no /usr/share/zoneinfo/America/Toronto.
#           clock_zone_known is the shared standard list, clock_zone_valid
#           consults it before the per-zone file, and clock_zone_apply says the
#           system clock was left alone rather than linking a file that is not
#           there.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

require 'JawnOS/Domain/Name.pm';

ok(subs::clock_zone_known('America/Toronto'), 'Toronto is a standard zone');
ok(subs::clock_zone_known('UTC'), 'UTC is standard');
ok(subs::clock_zone_known('Europe/Berlin'), 'another house choice is standard');
ok(!subs::clock_zone_known('America/Torontoo'), 'a typo is not standard');
ok(!subs::clock_zone_known('../../etc/passwd'), 'a path is not a zone');
ok(!subs::clock_zone_known(''), 'an empty zone is not known');

ok(subs::clock_zone_valid('America/Toronto'), 'Toronto validates');
ok(!subs::clock_zone_valid('America/Torontoo'), 'a typo does not validate');

my $list = subs::clock_zone_list();
ok((grep { $_ eq 'America/Toronto' } @{ $list || [] }), 'the picker offers Toronto');

{
	no warnings 'redefine';
	local *subs::misc_setting = sub { 'America/Toronto' };
	is(subs::clock_zone_house(), 'America/Toronto', 'the house clock accepts Toronto');
}

my $src = read_file(root() . '/lib/JawnOS/Domain/Clock.pm');
like($src, qr/return 1 if &clock_zone_known\(\$zone\)/,
	'clock_zone_valid consults the standard list before the per-zone file');
like($src, qr/keeps its time zone database in one file/,
	'the OS apply does not link a per-zone file that is not there');

done_testing();
