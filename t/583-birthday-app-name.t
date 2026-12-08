# tests-for: lib/JawnOS/Domain/Resolve.pm
# covers:    A saved birthday is found when the person resolver passes an app key
#           (alex_morgan) as well as a display name (Alex Morgan): underscores
#           read as spaces before the list lookup, so the exact key and the
#           word-subset fallback both see "alex morgan".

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

my $list = "Alex Morgan = 1990-03-05\nSomeone Else = 2000-01-02";
local *subs::db_query = sub { return bless { rows => [ { value => $list } ] }, 'TRes' };
local *subs::setting_grabber = sub { return undef };

my $now = ts(2024, 1, 1, 12, 0, 0);
my $expected = ts(1990, 3, 5, 12, 0, 0);

is(subs::saved_birthday_ms('alex_morgan', $now), $expected,
	'an app key finds the saved birthday');
is(subs::saved_birthday_ms('Alex Morgan', $now), $expected,
	'the display name still finds it');
is(subs::saved_birthday_ms('alex morgan', $now), $expected,
	'the lowercased, spaced form still works');
is(subs::saved_birthday_ms('Nobody Here', $now), undef,
	'a name not in the list resolves to nothing');

done_testing();
