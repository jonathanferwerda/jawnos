# tests-for: perl/gb/03_engines_and_tools.pl perl/gb/09_voice_actions_house.pl perl/help/topics_business.pl lib/JawnOS/Routes.pm
# covers:    The Store's app-action family: `find` and `orders` are read-only
#           GETs, `sell` and `sale` are writes that ring an item onto the open
#           order and complete it, every entry names a route the server actually
#           dispatches, the store help topic belongs to the store app, and each
#           speech reads only the JSON answer it is given - the count, up to
#           three item prices, the open order count and their total, the order
#           total after a line, and the completed sale - without dying on a
#           missing or malformed field.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require 'JawnOS/Routes.pm';

# ------------------------------------------------------------ the registry
my %by_do;
foreach my $a ( @gb::app_actions ) {
	next unless (($a->{'app'} // '') eq 'store');
	$by_do{ $a->{'do'} } = $a;
}
is_deeply([ sort keys %by_do ], [ 'find', 'orders', 'sale', 'sales_today', 'sell', 'shifts_today' ], 'the Store declares its reads and the two register writes');

foreach my $do ( sort keys %by_do ) {
	my $a = $by_do{$do};
	my $kind = ($do eq 'find' || $do eq 'orders' || $do eq 'sales_today' || $do eq 'shifts_today') ? 'read' : 'write';
	is($a->{'kind'}, $kind, "store $do is a $kind");
	is(lc($a->{'method'}), $kind eq 'read' ? 'get' : 'post', "store $do uses " . uc($kind eq 'read' ? 'get' : 'post'));
	my $r = JawnOS::Routes->lookup($a->{'method'}, $a->{'route'});
	ok($r, "store $do names a route the server dispatches");
	like(($r->{'action'} // ''), qr/^action_\d+$/, "store $do resolves to a controller action") if $r;
	ok(ref $a->{'speech'} eq 'CODE', "store $do can speak its result");
}

is(help::get('store')->{'app'}, 'store', 'the store help topic belongs to the store app');

# ------------------------------------------------------------ find
my $find = $by_do{'find'} or BAIL_OUT('no store find entry');
my $said = $find->{'speech'}->({ items => [
	{ name => 'Coffee', price => '4.50' },
	{ name => 'Tea',    price => '3.00' },
]});
like($said, qr/\b2 items\b/, 'find counts two items');
like($said, qr/Coffee at 4\.50/, 'find names an item and its price');

$said = $find->{'speech'}->({ items => [] }, { search => 'zzz' });
like($said, qr/Nothing in the Store/, 'an empty find says nothing was found');
like($said, qr/"zzz"/, 'and repeats what was searched for');

$said = $find->{'speech'}->({ items => [ { name => 'Only' } ] });
like($said, qr/\b1 item\b/, 'find says one item, singular');
unlike($said, qr/ at /, 'an item with no price is named without one');

$said = $find->{'speech'}->();
ok(defined $said && length $said, 'find survives a missing answer');

# ------------------------------------------------------------ orders
my $orders = $by_do{'orders'} or BAIL_OUT('no store orders entry');
$said = $orders->{'speech'}->({ orders => [] });
like($said, qr/register is clear/i, 'an empty register says it is clear');

$said = $orders->{'speech'}->({ orders => [
	{ totals => { total => 5.25 } },
	{ totals => { total => 4.75 } },
]});
like($said, qr/\b2 orders are open\b/, 'orders counts the open orders');
like($said, qr/10\.00/, 'orders sums the open totals');

$said = $orders->{'speech'}->({ orders => [ { totals => { total => 7 } } ] });
like($said, qr/\b1 order is open\b/, 'one order reads as a single order');

$said = $orders->{'speech'}->({ orders => [ {} ] });
like($said, qr/\b1 order is open\b/, 'an order with no totals still counts');
unlike($said, qr/total/i, 'and is not given a made-up total');

$said = $orders->{'speech'}->();
ok(defined $said && length $said, 'orders survives a missing answer');

# ------------------------------------------------------------ the register writes
my $sell = $by_do{'sell'} or BAIL_OUT('no store sell entry');
$said = $sell->{'speech'}->({ order => { totals => { total => 4.5 } } }, { name => 'coffee', id => 'o1' });
like($said, qr/I rang up Coffee on the open order, which now totals 4\.50/, 'sell speaks the line and the order total');
$said = $sell->{'speech'}->({}, {});
ok(defined $said && length $said, 'sell survives a missing answer');

my $sale = $by_do{'sale'} or BAIL_OUT('no store sale entry');
$said = $sale->{'speech'}->({ sale => { total => 9, items => [ {}, {} ] } }, {});
like($said, qr/I completed the sale of 2 items for 9\.00/, 'sale speaks the count and the total');
$said = $sale->{'speech'}->({}, {});
ok(defined $said && length $said, 'sale survives a missing answer');

done_testing();
