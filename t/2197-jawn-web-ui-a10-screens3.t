#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/UiIntelligence.pm lib/JawnOS/Domain/UiProtocol.pm lib/JawnOS/Domain/Loader.pm
# covers:    A10.4 protocol screen: the Intelligence app's read-only overview
#            (subs::intelligence_summary): the three token windows, the house
#            daily budget, the provider split, the tight agents/evaluations and
#            the recent calls, with refresh and scroll actions.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/../lib", "$FindBin::Bin/lib", "t/lib";
use Test::More;
use JawnOSTest;

ok(subs::ui_protocol_known('intelligence'), 'intelligence is a known protocol screen');
ok(!subs::ui_protocol_local('intelligence'), 'intelligence reads live Manager state');
like('intelligence', qr/^intelligence$/, 'covered with the A10 screen batch');

my $state = {
	today_tokens => '1,200', today_calls => '3',
	week_tokens => '5,000', month_tokens => '9,000',
	budget_spent => '10', budget_cap => '100', budget_percent => '10.5',
	providers => [ { label => 'OpenAI', tokens => '700' } ],
	top_agents => [ { label => 'Guide', tokens => '400' } ],
	top_evaluations => [ { label => 'House', tokens => '300' } ],
	recent => [ { minute => '2026-12-27 15:00', provider => 'OpenAI', model => 'gpt', role => 'Guide', tokens => '150' } ],
	scroll => 0,
};

my $ui = subs::ui_protocol_state('intelligence', 480, 320, $state, 1);
my %it = map { ($_->{id} // '') => $_ } @{ $ui->{items} || [] };
is($it{title}{text}, 'Intelligence', 'the title names the app');
like($it{summary_0}{text}, qr/Tokens today: 1,200 \(3 calls\)/, 'tokens today line');
like($it{summary_1}{text}, qr/Tokens, 7 days: 5,000/, 'tokens 7 days line');
like($it{summary_2}{text}, qr/Tokens, 30 days: 9,000/, 'tokens 30 days line');
like($it{summary_3}{text}, qr/House daily budget: 10 of 100 \(10\.5%\)/, 'budget line');
is($it{intelligence}{role}, 'list', 'a scrollable list of split and calls');
like($it{line_0}{text}, qr/Provider: OpenAI 700/, 'the provider split is the first row');
like($it{line_1}{text}, qr/Agent: Guide 400/, 'then the top agents');
like($it{line_2}{text}, qr/Evaluation: House 300/, 'then the top evaluations');
like($it{line_3}{text}, qr/Call 2026-12-27 15:00 OpenAI gpt 150/, 'then the recent calls');
is($it{refresh}{action}, 'intelligence.refresh', 'the refresh button asks for a fresh state');

my $empty = subs::ui_protocol_state('intelligence', 480, 320, {
	providers => [], top_agents => [], top_evaluations => [], recent => [],
}, 2);
my %e = map { ($_->{id} // '') => $_ } @{ $empty->{items} || [] };
like($e{empty}{text}, qr/No calls recorded yet\./, 'an empty ledger shows the placeholder');

my $press = subs::ui_protocol_action('intelligence',
	{ type => 'action', kind => 'press', target => 'refresh', value => 'intelligence.refresh' });
ok($press->{handled} && $press->{force}, 'refresh asks for fresh state');

my $scroll = subs::ui_protocol_action('intelligence',
	{ type => 'action', kind => 'scroll', target => 'intelligence', value => '16' });
ok($scroll->{handled}, 'wheel scroll is handled');
my $key = subs::ui_protocol_action('intelligence',
	{ type => 'action', kind => 'key', target => 'intelligence', value => 'Down' });
ok($key->{handled}, 'the Down key scrolls the list');

{
	no warnings 'once';
	local *subs::intelligence_summary = sub {
		return {
			today  => { tokens => 1200, calls => 3 },
			week   => { tokens => 5000, calls => 9 },
			month  => { tokens => 9000, calls => 20 },
			budget => { spent => 10, cap => 100, percent => 10.5 },
			providers => [ { provider => 'openai', tokens => 700 } ],
			top_agents => [ { name => 'Guide', tokens => 400 } ],
			top_evaluations => [ { scope => '__president', tokens_30d => 300 } ],
			recent => [ { minute => '2026-12-27 15:00', provider_label => 'OpenAI',
				model => 'gpt', role_label => 'Guide', tokens_in => 100, tokens_out => 50 } ],
		};
	};
	my $live = subs::ui_protocol_state('intelligence', 480, 320, undef, 20);
	my %li = map { ($_->{id} // '') => $_ } @{ $live->{items} || [] };
	like($li{summary_0}{text}, qr/Tokens today: 1,200 \(3 calls\)/, 'the source reads intelligence_summary tokens');
	like($li{summary_3}{text}, qr/House daily budget: 10 of 100 \(10\.5%\)/, 'and its budget');
	like($li{line_0}{text}, qr/Provider: openai 700/, 'and the provider split');
	like($li{line_1}{text}, qr/Agent: Guide 400/, 'and the top agents');
	like($li{line_2}{text}, qr/Evaluation: __president 300/, 'and the top evaluations');
	like($li{line_3}{text}, qr/Call 2026-12-27 15:00 OpenAI gpt 150/, 'and the recent calls');
}

done_testing();  # A10.4 Intelligence protocol screen
