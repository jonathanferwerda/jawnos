#!/usr/bin/perl
# tests-for: lib/JawnOS/Manager/Part12.pm lib/JawnOS/Controller/manager_phone.pm
# covers:    The blacklist edge case of a blocked number later named: the block
#            stays on the number, phone_blocked shows the person's current name
#            once the number is named (over a blank or stale blacklist label),
#            ticket_blacklist_numbers still hands the number to the phone,
#            ticket_blacklist_block still dedupes on the number, and the
#            number's cancelled calls stay out of Recent. Pins that the
#            controller's ignore event files a blocked call as a cancelled
#            phone appointment under the caller's app.

use strict;
use warnings;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;

require(root() . '/lib/JawnOS/Manager/Part12.pm');

subs::preload($_) for qw(
	ui format_name unformat_name setting_grabber setting_setter rightNow
	signatorial_designer db_query db_insert db_update db_delete
	random_string_creator tombstone_writer
);

my $digits = '2125550100';
my $number = "+1 ($digits)";

Manager::ticket_blacklist_save([]);

# ---------------------------------------------------- blocked, not yet named
my $clean = Manager::ticket_blacklist_block($number, '', 'blocked call');
is($clean, $digits, 'the number blocks clean to its digits');
my $blocked = Manager::phone_blocked();
is(scalar @{$blocked}, 1, 'the blocked list has the number');
is($blocked->[0]{'number'}, $digits, 'keyed on the number');
is($blocked->[0]{'name'}, '', 'with no name before it is named');
is_deeply(Manager::ticket_blacklist_numbers(), [$digits],
	'the phone is handed the blocked number');

# ----------------------------------------------- the blocked number is named
subs::setting_setter({ app => 'alice', setting => 'phone', value => $digits });

$blocked = Manager::phone_blocked();
is(scalar @{$blocked}, 1, 'naming the number keeps it blocked');
is($blocked->[0]{'number'}, $digits, 'the block stays on the number');
is($blocked->[0]{'name'}, 'Alice', 'and shows the person\'s name');
is_deeply(Manager::ticket_blacklist_numbers(), [$digits],
	'the phone still refuses the named person\'s number');

my $again = Manager::ticket_blacklist_block($digits, '', 'again');
is($again, $digits, 'blocking the same number again still answers it');
is(scalar @{Manager::ticket_blacklist()}, 1, 'without doubling the blacklist entry');

# ------------------------------------------------------------ stale label
my $other = '2125550199';
Manager::ticket_blacklist_block("+1 ($other)", 'Old Label', 'from the desk');
subs::setting_setter({ app => 'bob', setting => 'phone', value => $other });
my ($bob) = grep { $_->{'number'} eq $other } @{ Manager::phone_blocked() };
ok($bob, 'the stale-label number is still blocked');
is($bob->{'name'}, 'Bob', 'and the named person replaces the stale blacklist label');

# ------------------------------------------------- cancelled calls stay hidden
my @calls = (
	{ app => 'Alice', subtype => 'phone', type => 'cancel', account => $digits, uuid => 'blocked-cancel' },
	{ app => 'phone', subtype => 'phone', type => 'cancel', account => '2125550177', uuid => 'stranger-cancel' },
);
my $blocked_numbers = [ map { $_->{'number'} } @{ Manager::phone_blocked() } ];
my $recent = Manager::phone_recent_unblocked(\@calls, $blocked_numbers);
is_deeply([ map { $_->{'uuid'} } @{$recent} ], ['stranger-cancel'],
	'the named blocked number\'s cancelled call stays out of Recent');
is($calls[0]{'type'}, 'cancel', 'and its call remains filed as cancelled');

# ------------------------------------------ the ignore event files the cancel
{
	open(my $fh, '<', root() . '/lib/JawnOS/Controller/manager_phone.pm') or die "open manager_phone.pm: $!";
	local $/;
	my $source = <$fh>;
	close $fh;
	my ($ignore) = $source =~ /(if \(\$event eq 'ignore'\) \{.*?\n\t\})/s;
	ok($ignore, 'the phone call route has the ignore event');
	like($ignore // '', qr/app => \$app/, 'filing the blocked call under the caller\'s app');
	like($ignore // '', qr/type => 'cancel'/, 'as a cancelled appointment');
	like($source, qr/\$app = &subs::phone_number_app\(\$number\) \|\| 'phone'/,
		'with the app resolved from the number (the person once named)');
}

done_testing();
