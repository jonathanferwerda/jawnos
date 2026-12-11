# tests-for: public/js/manager/market.js public/js/manager/market/01_tabs_and_receipts.js public/js/manager/warehouse.js public/js/store.js
# covers:    Market, Store and Warehouse keep their view in a slot keyed by the
#            `.wind` id and query the DOM through that window. The shopping list,
#            stock records, cart/orders, chosen customer and settings stay shared,
#            and the standalone /store page still initializes the document once.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $root = repo_root();
my $market = read_file("$root/public/js/manager/market.js");
my $market_parts = read_file("$root/public/js/manager/market/01_tabs_and_receipts.js");
my $warehouse = read_file("$root/public/js/manager/warehouse.js");
my $store = read_file("$root/public/js/store.js");

# --- Market ------------------------------------------------------------------
like($market, qr/var marketWindows = \{\};/, 'Market keeps one state slot per window');
like($market, qr/function marketState\(win\)/, 'resolved by its own state slot');
like($market, qr/var id = w\.length \? \(w\.attr\('id'\) \|\| ''\) : '';/, 'the slot is keyed by the .wind id');
like($market, qr/function marketSelect\(win, selector\)/, 'and every lookup goes through the window');
like($market, qr/w\[0\]\.querySelectorAll\(selector\)/, 'inner ids are queried inside that window');
like($market, qr/st\.tab = 'list';/, 'the opener writes the tab into the window slot');
like($market, qr/marketApply\(win\);/, 'and applies it to that window');
like($market, qr/marketSelect\(w, '#market_body'\)\.replaceWith\(fresh\);/, 'a reload paints only the window it belongs to');
unlike($market, qr/^var marketTab = /m, 'the page-wide Market tab is gone');
unlike($market, qr/^var marketVendor = /m, 'and so is the page-wide vendor');

like($market_parts, qr/var win = marketWindowFor\(this\);/, 'a tab press resolves its window');
like($market_parts, qr/marketSelect\(win, '#market_receipt_panel'\)/, 'the receipt panel is the window\'s own');
like($market_parts, qr/marketReceiptPanel\(html, win\)/, 'and the panel helper takes the window');
like($market, qr/carts, receipts and settings are the\n\/\/ house's records and stay shared/, 'the shared Market truth is named in a comment');

# --- Warehouse ---------------------------------------------------------------
like($warehouse, qr/var warehouseWindows = \{\};/, 'Warehouse keeps one state slot per window');
like($warehouse, qr/function warehouseState\(win\)/, 'resolved by its own state slot');
like($warehouse, qr/var id = w\.length \? \(w\.attr\('id'\) \|\| ''\) : '';/, 'keyed by the .wind id');
like($warehouse, qr/function warehouseSelect\(win, selector\)/, 'with every lookup scoped to the window');
like($warehouse, qr/warehouseSelect\(w, '#warehouse_results'\)/, 'a reload paints the window\'s own listing');
like($warehouse, qr/warehouseListingReload\(search, win\)/, 'the debounce carries its window');
like($warehouse, qr/st\.searchTimer = setTimeout/, 'so two windows keep two timers');
like($warehouse, qr/\.closest\('\.warehouse_stock_prompt'\)\.find\('#warehouse_stock_add'\)/, 'the stock sheet is read from its own box');
like($warehouse, qr/the stock, the ledger and the\n\/\/ display\/place settings are the house's own records and stay shared/, 'the shared Warehouse truth is named in a comment');

# --- Store -------------------------------------------------------------------
like($store, qr/var storeStates = \{\};/, 'Store keeps one state slot per window');
like($store, qr/function storeStateFor\(win\)/, 'resolved by its own state slot');
like($store, qr/var id = w\.length \? \(w\.attr\('id'\) \|\| ''\) : 'page';/, 'keyed by the .wind id, or the standalone page');
like($store, qr/function storeSelect\(win, selector\)/, 'with every lookup scoped to the window');
like($store, qr/if \(!w\.length\) \{ return \$\(selector\); \}/, 'no window falls back to the standalone document');
like($store, qr/function storeApplyFilters\(win\)/, 'filtering takes the window');
like($store, qr/function storeCategoryOpener\(category, keep_search, win\)/, 'the category opener takes the window');
like($store, qr/function storeItem\(item, quote, win\)/, 'the item detail takes the window');
like($store, qr/if \(typeof jawnos_builtin_apps === 'undefined'\) \{ storeInitializer\(\); \}/, 'only the standalone store initializes itself on ready');
like($store, qr/The cart, the chosen customer and the quote are page-wide/, 'the shared cart and customer are named in a comment');

done_testing();
