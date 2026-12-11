# tests-for: lib/JawnOS/Domain/VoiceFunnel.pm lib/JawnOS/Domain/Ai.pm perl/help.pl
# covers:    the voice funnel and the Guide act path share one app-action
#           selection: the question's intent (and a ledger-write shape) adds
#           the app whose action the person asked for even when another topic
#           or window is in front. The embedded device's controls remain the
#           only ceiling, so a denied records/apps selection names no action.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;
require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require JawnOS::Domain::Loader;

my $ledger = q{i sold a tablet to a facebook marketplace user for $275, there was no tax on it};

# ---------------------------------------------------------------- the selection
{
	my $apps = help::action_apps_for({ text => $ledger, app => 'music' });
	is_deeply($apps, [ 'music', 'budget' ],
		'the front app stays first and the ledger intent adds Accounting');
	my $plain = help::action_apps_for({ text => 'pause it', app => 'music' });
	is_deeply($plain, ['music'], 'a follow-up with no ledger shape stays on the window app');
}

# ---------------------------------------------------------------- the voice block
{
	my $block = subs::voice_funnel_prompt_block({ ok => 0 }, undef, $ledger);
	like($block, qr/APP ACTIONS for budget/, 'a voice turn with no topic still gets Accounting');
	like($block, qr/"record_spend"/, 'and the ledger transaction write');
	like($block, qr/income/, 'with the income direction');

	my $music = subs::voice_funnel_prompt_block(
		{ ok => 1, app => 'music', title => 'Music', briefing => 'Music is playing.' },
		undef, $ledger);
	like($music, qr/APP ACTIONS for music/, 'the matched Music topic is still there');
	like($music, qr/APP ACTIONS for budget/, 'and Accounting rides beside it');

	my $plain = subs::voice_funnel_prompt_block(
		{ ok => 1, app => 'music', title => 'Music', briefing => 'Music is playing.' },
		undef, 'pause it');
	like($plain, qr/APP ACTIONS for music/, 'a plain follow-up keeps Music');
	unlike($plain, qr/APP ACTIONS for budget/, 'and does not add Accounting');
}

# ---------------------------------------------------------------- the device ceiling
{
	my $denied = subs::voice_funnel_prompt_block(
		{ ok => 0 },
		{ level => 'full', types => { records => 0 } },
		$ledger);
	unlike($denied, qr/"record_spend"/, 'a device with records off is told no ledger write');

	my $allowed = subs::voice_funnel_prompt_block(
		{ ok => 0 },
		{ level => 'full', types => { records => 1 } },
		$ledger);
	like($allowed, qr/"record_spend"/, 'the same device with records on is offered it');

	my $answers = subs::voice_funnel_prompt_block(
		{ ok => 0 },
		{ level => 'answers', types => { records => 1 } },
		$ledger);
	unlike($answers, qr/"record_spend"/, 'answers-only never names a write');
}

done_testing();
