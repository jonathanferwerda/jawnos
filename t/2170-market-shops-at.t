# tests-for: public/js/manager/market.js public/js/manager/market/01_tabs_and_receipts.js templates/market/market.html.ep perl/help/topics_business.pl docs/roadmap-handoff.md
# covers:    Market shows the learned vendor/list shops-at links as an editable
#            Shops at section; an edit writes the same market_lists setting the
#            server learns, so the Here: lists and a vendor's place follow.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use Mojo::Template;
use Mojo::JSON qw(encode_json);
use RepoSource;

my $root = repo_root();
my $tpl = read_file("$root/templates/market/market.html.ep");
my $js = read_file("$root/public/js/manager/market/01_tabs_and_receipts.js");
my $help = read_file("$root/perl/help/topics_business.pl");

# --- the template reads the learned links ------------------------------------
like($tpl, qr/&subs::setting_grabber\(\{ app => 'market', setting => 'market_lists' \}\)/,
	'the template reads the learned market_lists map');
like($tpl, qr/my \$shops_at = \{\};/,
	'the template defaults the learned links to an empty map');

# --- the editable section is in the Market template --------------------------
like($tpl, qr/id="market_shops_open"[^>]*hint="<%= &subs::ui\('Edit which shops each list is shopped at'\) %>"/,
	'the top bar opens the Shops at section');
like($tpl, qr/id="market_shops"[^>]*data-shops-at="<%= encode_json\(\$shops_at\) %>"/,
	'the section carries the learned links');
like($tpl, qr/class="market_shops_row" data-list="<%= \$k %>" data-name=/,
	'each list is one editable row');
like($tpl, qr/foreach my \$v \( \@linked \)/,
	'a row shows the shops linked to its list');
like($tpl, qr/class="market_shops_chip" data-vendor="<%= \$v %>"/,
	'a linked shop is a removable chip');
like($tpl, qr/class="market_shops_remove"/,
	'each chip has a remove button');
like($tpl, qr/class="market_shops_vendor"/,
	'a row offers a shop picker');
like($tpl, qr/<option value="<%= \$v %>"<% if \(\$links->\{\$v\}\) \{ %> disabled<% } %>/,
	'shops already linked to the list are disabled in the picker');
like($tpl, qr/class="market_shops_add"/,
	'each row has an Add button');

# --- a rendered Market shows the linked shops --------------------------------
{
	no warnings 'redefine';
	local *subs::ui = sub { return defined $_[0] ? $_[0] : '' };
	local *subs::format_name = sub { return defined $_[0] ? $_[0] : '' };
	local *subs::setting_grabber = sub {
		return encode_json({ house => { name => 'House', vendors => { CornerShop => 1 } } });
	};
	my $html = Mojo::Template->new(vars => 1, auto_escape => 1)->render(
		$tpl,
		{
			list => [], vendors => [ 'CornerShop', 'OtherShop' ], vendor => '',
			lists => { house => { name => 'House' }, fare => { name => 'Fare' } },
			nearby => [], receipts => [], scan_feeds => [],
		},
	);
	like($html, qr/id="market_shops" data-shops-at="[^"]*CornerShop/,
		'the rendered section carries the linked shops');
	like($html, qr/class="market_shops_chip" data-vendor="CornerShop"/,
		'a linked shop renders as a chip');
	like($html, qr/<option value="CornerShop" disabled>CornerShop<\/option>/,
		'and is disabled in the picker');
	like($html, qr/No shops linked yet\./,
		'a list with no shops says so');
}

# --- an edit writes the same setting the server learns -----------------------
like($js, qr/\$\(document\)\.on\('click', '#market_shops_open'/,
	'the Shops at button opens the section');
like($js, qr/\$\(document\)\.on\('click', '#market_shops_close'/,
	'the section closes');
like($js, qr/function marketShopsRead\(win\)/,
	'the section reads its data-shops-at map');
like($js, qr/function marketShopsSave\(win, listKey, change\)/,
	'an edit saves through one helper');
like($js, qr/settingSetter\(\{ app: 'market', setting: 'market_lists', value: encoded, force: true \}\)/,
	'a shops-at edit writes the market_lists setting through settingSetter');
like($js, qr/vendors\[vendor\] = 1/,
	'Add links the chosen shop to the list');
like($js, qr/delete vendors\[vendor\]/,
	'Remove unlinks the shop from the list');
like($js, qr/\$\(document\)\.on\('click', '\.market_shops_add'/,
	'the Add button is wired');
like($js, qr/\$\(document\)\.on\('click', '\.market_shops_remove'/,
	'the Remove button is wired');

# --- the help topic describes the new section --------------------------------
like($help, qr/Press Shops at to see and edit the links between each list and the shops it is shopped at/,
	'the Market help topic names the editable Shops at section');
like($help, qr/Edit which shops each list is shopped at/,
	'the topic control list names the Shops at hint');

done_testing();
