# tests-for: lib/JawnOS/Domain/Resolve.pm
# covers:    A saved birthday is found when the person resolver passes an app key
#           (jordan_blake) as well as a display name (Jordan Blake): underscores
#           read as spaces before the list lookup, so the exact key and the
#           word-subset fallback both see "jordan blake".

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;

&subs::preload($_) for qw(saved_birthdays saved_birthday_ms unformat_name resolve_when);

package TRes;
sub hashes { return $_[0]->{'rows'} }
package main;

my $list = "Jordan Blake = 1990-03-05\nSomeone Else = 2000-01-02";
local *subs::db_query = sub { return bless { rows => [ { value => $list } ] }, 'TRes' };
local *subs::setting_grabber = sub { return undef };

my $now = ts(2024, 1, 1, 12, 0, 0);
my $expected = ts(1990, 3, 5, 12, 0, 0);

is(subs::saved_birthday_ms('jordan_blake', $now), $expected,
	'an app key finds the saved birthday');
is(subs::saved_birthday_ms('Jordan Blake', $now), $expected,
	'the display name still finds it');
is(subs::saved_birthday_ms('jordan blake', $now), $expected,
	'the lowercased, spaced form still works');
is(subs::saved_birthday_ms('Nobody Here', $now), undef,
	'a name not in the list resolves to nothing');

done_testing();
