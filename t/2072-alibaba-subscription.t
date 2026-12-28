#!/usr/bin/perl
# tests-for: lib/JawnOS/Domain/Device2.pm lib/JawnOS/Domain/Ai2.pm lib/JawnOS/Domain/Ai3.pm lib/JawnOS/Domain/Intelligence.pm lib/JawnOS/Domain/Coding.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_intelligence.pm lib/JawnOS/Controller/manager_configure4.pm perl/crew.pl templates/apps/intelligence.html.ep templates/apps/intelligence/cost.html.ep public/js/manager/ide_agent.js perl/help/topics_apps.pl perl/help/topics_functions.pl
# covers:    the Alibaba Token Plan subscription provider (Alibaba (subscription)):
#            its key, prefix, chat models, token-plan wire, token/Credit/dollar
#            conversion, ledger spend report and the Intelligence Cost card.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);

require JawnOS::Domain::Device2;
require JawnOS::Domain::Ai2;
require JawnOS::Domain::Ai3;
require JawnOS::Domain::Coding;
require JawnOS::Domain::Intelligence;

my %provider = map { $_->{'id'} => $_ } @{ subs::ai_providers() };
my $sub = $provider{'alibaba_subscription'};
ok($sub, 'Alibaba subscription is offered as a provider');
is($sub->{'label'}, 'Alibaba (subscription)', 'it wears the subscription label');
is_deeply([ map { $_->[0] } @{ $sub->{'keys'} } ], ['alibaba_subscription_key'],
	'it takes one Token Plan API key');
ok(( grep { $_ eq 'alibaba_subscription_key' } subs::ai_key_settings() ),
	'the key is saved as a secret');

my %offered = map { $_ => 1 } @{ $sub->{'models'} || [] };
for my $m (qw(
	auto qwen4-max qwen3.8-max qwen3.8-flash qwen3.7-max qwen3.7-plus qwen3.6-flash
	deepseek-v4.1-flash-1214 deepseek-v4.1-flash-1017 deepseek-v4.1-flash
	deepseek-v4-pro deepseek-v4-pro-0813 deepseek-v4-flash-0731 glm-5.4 glm-5.3 glm-5.2
)) {
	ok($offered{$m}, "the subscription offers $m");
}
ok($offered{'qwen-image-3.0-pro'}, 'an image-generation model is carried on the subscription for the media roles');
ok($offered{'qwen-audio-3.0-tts-plus'}, 'a speech-synthesis model is carried too');
ok($offered{'happywan'}, 'and the video family is carried as well');
ok(!$offered{'decision-model'}, 'a decision-endpoint model is not a chat choice');
is(subs::ai_model_provider('alibaba_subscription:qwen3.8-flash'), 'alibaba_subscription',
	'an alibaba_subscription model routes to the subscription');
is(subs::ai_model_provider('alibaba:qwen3.8-flash'), 'alibaba',
	'and the pay-as-you-go Alibaba prefix still routes there');
is(subs::ai_model_paid('alibaba_subscription:qwen3.8-flash'), 1, 'a subscription model is billed');
is(subs::ai_model_trial('alibaba_subscription:qwen3.8-flash'), 0, 'and has no free trial');
is(subs::ai_model_bucket('alibaba_subscription:qwen3.8-flash'), 'alibaba_subscription',
	'on its own bucket');
is(subs::coding_model_thinks('alibaba_subscription:qwen3.8-flash'), 1,
	'Coding recognises a subscription reasoning model');
is(subs::ai_model_context_window('alibaba_subscription:qwen3.8-flash'), 262144,
	'and resolves its context window');

# A model an agent names about itself resolves to a callable provider id.
is(subs::ai_model_resolve_name('DeepSeek V4.1 Flash 1214 · $0.30/$1.20'),
	'alibaba_subscription:deepseek-v4.1-flash-1214',
	'a display label resolves to its subscription model id');
is(subs::ai_model_resolve_name('deepseek-v4.1-flash-1214'),
	'alibaba_subscription:deepseek-v4.1-flash-1214',
	'a bare model name resolves to its provider id');
is(subs::ai_model_resolve_name('alibaba_subscription:deepseek-v4.1-flash-1214'),
	'alibaba_subscription:deepseek-v4.1-flash-1214',
	'an explicit model id is kept');
is(subs::ai_model_resolve_name('  alibaba:qwen3.8-flash  '), 'alibaba:qwen3.8-flash',
	'whitespace is trimmed from an explicit id');
is(subs::ai_model_resolve_name('custom_my_endpoint:my-model'),
	'custom_my_endpoint:my-model', 'an explicit custom provider id is kept');
is(subs::ai_model_resolve_name(''), '', 'an empty name stays empty');

# The model catalogue every picker reads carries the new group and its models.
{
	package CatalogRows;
	sub new { bless { rows => $_[1] || [] }, $_[0] }
	sub hashes { return $_[0]->{'rows'} }
	package main;
	no warnings 'redefine', 'once';
	local *subs::pen_model_list = sub { [] };
	local *subs::cloudflare_model_list = sub { [] };
	local *subs::ai_opencode_catalogue_cached = sub { undef };
	local *subs::db_select = sub { CatalogRows->new([]) };
	local *subs::settings_grabber = sub { return {} };
	my $catalogue = subs::ai_model_catalogue('chat');
	my ($group) = grep { ($_->{'id'} || '') eq 'alibaba_subscription' } @{ $catalogue };
	ok($group, 'the subscription group is in the chat catalogue');
	is($group->{'label'}, 'Alibaba (subscription)', 'with the subscription label');
	is_deeply([ map { $_->{'name'} } @{ $group->{'models'} || [] } ],
		[ grep { !/^(?:qwen-image-|wan2\.7-image|qwen-audio-|wan3\.0-video|happyhorse-|happywan)/ } @{ $sub->{'models'} } ],
		'every subscription chat model reaches the picker');
	ok(!grep({ $_->{'trial'} } @{ $group->{'models'} || [] }),
		'no subscription row is marked as a free trial');
	ok(!grep({ $_->{'name'} =~ /^(?:qwen-image-|wan2\.7-image|qwen-audio-|wan3\.0-video|happyhorse-|happywan)/ } @{ $group->{'models'} || [] }),
		'and no image, audio or video model is offered as a chat choice');
}
# The media models reach the role catalogues that can use them, never chat.
{
	no warnings 'redefine', 'once';
	local *subs::pen_model_list = sub { [] };
	local *subs::cloudflare_model_list = sub { [] };
	local *subs::ai_opencode_catalogue_cached = sub { undef };
	local *subs::db_select = sub { CatalogRows->new([]) };
	local *subs::settings_grabber = sub { return {} };
for my $case (
	[ image      => [ qw(qwen-image-3.0-pro qwen-image-2.0-pro qwen-image-2.0 wan2.7-image wan2.7-image-pro) ] ],
	[ 'image-edit' => [ qw(qwen-image-3.0-pro) ] ],
	[ 'audio-gen' => [ qw(qwen-audio-3.0-tts-plus) ] ],
	[ 'video-gen' => [ qw(wan3.0-video happyhorse-1.1-t2v happyhorse-1.1-i2v happyhorse-1.1-r2v happywan) ] ],
) {
	my ($cap, $want) = @{$case};
	my $catalogue = subs::ai_model_catalogue($cap);
	my ($group) = grep { ($_->{'id'} || '') eq 'alibaba_subscription' } @{ $catalogue };
	ok($group, "the subscription group is in the $cap catalogue");
	my %have = map { $_->{'name'} => 1 } @{ ($group && $group->{'models'}) || [] };
	is_deeply([ sort grep { $have{$_} } @{$want} ], [ sort @{$want} ],
		"the $cap catalogue carries the subscription media models");
}
{
	my $chat = subs::ai_model_catalogue('chat');
	my ($group) = grep { ($_->{'id'} || '') eq 'alibaba_subscription' } @{ $chat };
	my %chat = map { $_->{'name'} => 1 } @{ ($group && $group->{'models'}) || [] };
	ok(!$chat{'qwen-image-3.0-pro'} && !$chat{'qwen-audio-3.0-tts-plus'} && !$chat{'happywan'},
		'the media models never reach the chat catalogue');
}
}

# ---- the plan and conversion ------------------------------------------------
my $plan = subs::ai_subscription_plan();
is($plan->{'price_usd'}, 43, 'the Pro plan is $43 a month');
is($plan->{'credits'}, 200000, 'for 200,000 Credits');
cmp_ok(abs($plan->{'credit_usd'} - 0.000215), '<', 1e-12,
	'so a Credit is $0.000215 of plan money');
is($plan->{'credits_per_list_usd'}, 400, 'Alibaba meters 400 Credits per $1 of list price');

my $rate = subs::ai_subscription_rate('qwen3.7-plus');
cmp_ok(abs($rate->{'credits_in_per_million'} - 160), '<', 1e-9,
	'qwen3.7-plus $0.40/M input is 160 Credits/M');
cmp_ok(abs($rate->{'credits_out_per_million'} - 640), '<', 1e-9,
	'and $1.60/M output is 640 Credits/M');
cmp_ok(abs($rate->{'usd_in_per_million'} - 0.0344), '<', 1e-9,
	'which costs $0.0344/M on the plan');
cmp_ok(abs($rate->{'usd_out_per_million'} - 0.1376), '<', 1e-9,
	'and $0.1376/M output on the plan');
ok(!defined subs::ai_subscription_rate('alibaba_subscription:auto'),
	'auto has no fixed price');
ok(!defined subs::ai_subscription_rate('openai:gpt-4o'),
	'another provider is not priced as this plan');

# Alibaba's Usage and quota worked example: qwen3.6-plus at $0.50/M input,
# 8,349 regular + 40,794 cached input tokens and 573 output tokens is about
# 3.18 Credits, matching the 10%-of-input cached rate and the 400 Credits/US$1
# scale.
my $example = subs::ai_subscription_cost('qwen3.6-plus', 8349 + 40794, 573, 40794, 0);
ok($example, 'the doc example model is priced');
cmp_ok(abs($example->{'credits'} - 3.18), '<', 0.02,
	'the worked example lands on about 3.18 Credits');

my $cost = subs::ai_subscription_cost('alibaba_subscription:qwen3.7-plus', 1_000_000, 1_000_000, 0, 0);
cmp_ok(abs($cost->{'credits'} - 800), '<', 1e-9, '1M in + 1M out is 800 Credits');
cmp_ok(abs($cost->{'usd'} - 0.172), '<', 1e-9, 'and $0.172 on the Pro plan');
my $cached = subs::ai_subscription_cost('qwen3.7-plus', 1000, 0, 1000, 0);
cmp_ok(abs($cached->{'credits'} - 0.016), '<', 1e-12, 'a cache hit is billed at 10%');
my $write = subs::ai_subscription_cost('qwen3.7-plus', 1000, 0, 0, 1000);
cmp_ok(abs($write->{'credits'} - 0.2), '<', 1e-12, 'a cache write is billed at 125%');

# ---- the ledger roll-up -----------------------------------------------------
{
	package SpendRows;
	sub new { bless { rows => $_[1] }, $_[0] }
	sub hashes { return $_[0]->{'rows'} }
	package main;
	no warnings 'redefine', 'once';
	local *subs::db_query = sub {
		my ($sql) = @_;
		return SpendRows->new([]) if $sql =~ /from settings where/;
		like($sql, qr/from ai_spend where provider = \?/, 'the spend reads the subscription provider');
		return SpendRows->new([
			{ model => 'auto', tokens_in => 100, tokens_out => 0, tokens_cached => 0, tokens_cache_write => 0, calls => 1 },
			{ model => 'qwen3.7-plus', tokens_in => 1_000_000, tokens_out => 1_000_000, tokens_cached => 0, tokens_cache_write => 0, calls => 2 },
		]);
	};
	my $spend = subs::ai_subscription_spend('2026-01-01 00:00');
	is($spend->{'provider'}, 'alibaba_subscription', 'the spend names the provider');
	is($spend->{'totals'}->{'tokens_in'}, 1_000_100, 'tokens in is summed across models');
	is($spend->{'totals'}->{'calls'}, 3, 'and calls too');
	cmp_ok(abs($spend->{'totals'}->{'credits'} - 800), '<', 1e-9, 'the priced rows add their Credits');
	cmp_ok(abs($spend->{'totals'}->{'usd'} - 0.172), '<', 1e-9, 'and their plan dollars');
	is($spend->{'models'}->[0]->{'model'}, 'qwen3.7-plus', 'the biggest priced model comes first');
	is_deeply($spend->{'unpriced'}, ['auto'], 'an unpriced model is named');
}

# ---- the Cost card's report -------------------------------------------------
{
	no warnings 'redefine', 'once';
	my $calls = 0;
	local *subs::ai_subscription_spend = sub { $calls++; return { models => [], totals => { tokens_in => 0, tokens_out => 0, calls => 0, credits => 0, usd => 0 }, unpriced => [] } };
	local *subs::ai_provider_registered = sub { return 1 };
	my $report = subs::ai_subscription_report({ now => 1_700_000_000_000 });
	is($calls, 3, 'today, week and month each read the ledger');
	is($report->{'plan'}->{'credits'}, 200000, 'the report carries the plan');
	ok($report->{'registered'}, 'and whether the key is set');
	is_deeply([ sort keys %{ $report->{'windows'} } ], [ qw(month today week) ],
		'and the three spend windows');
}

# ---- the wiring in the source ----------------------------------------------
my $root = "$FindBin::Bin/..";
my $ai2 = read_file("$root/lib/JawnOS/Domain/Ai2.pm");
like($ai2, qr/alibaba_subscription => 'https:\/\/token-plan\.ap-southeast-1\.maas\.aliyuncs\.com\/compatible-mode\/v1\/chat\/completions'/,
	'the Token Plan compatible endpoint is wired');
like($ai2, qr/alibaba_subscription => 'alibaba_subscription_key'/, 'and its own key reaches the call');
like($ai2, qr/alibaba\|alibaba_subscription\)\\z\//, 'the subscription is asked for streamed usage');
my $eval = read_file("$root/lib/JawnOS/Domain/Evaluation.pm");
like($eval, qr{/api/v1/services/aigc/multimodal-generation/generation}, 'the image generation/edit endpoint is wired');
like($eval, qr{/api/v1/services/aigc/video-generation/video-synthesis}, 'the video submit endpoint is wired');
like($eval, qr{/api/v1/tasks/}, 'the video task query endpoint is wired');
like($eval, qr{/api/v1/services/audio/tts/SpeechSynthesizer}, 'the speech synthesis endpoint is wired');
my $crew = read_file("$root/perl/crew.pl");
like($crew, qr/alibaba_subscription => 'alibaba_subscription_key'/, 'Crew resolves the subscription key');
like($crew, qr/qw\/openai anthropic google xai mistral cohere groq openrouter deepseek opencode alibaba alibaba_subscription\//,
	'and strips its prefix in the model family');
my $cfg = read_file("$root/lib/JawnOS/Controller/manager_configure4.pm");
like($cfg, qr/alibaba_key alibaba_subscription_key/, 'the new key is encrypted on save');
my $js = read_file("$root/public/js/manager/ide_agent.js");
like($js, qr/alibaba_subscription: 'Alibaba \(subscription\)'/, 'the IDE model list labels it');
my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/ai_subscription_report/, 'the domain loader maps the subscription report');
my $controller = read_file("$root/lib/JawnOS/Controller/manager_intelligence.pm");
like($controller, qr/ai_subscription => eval \{ &subs::ai_subscription_report\(\) \}/,
	'the Cost section is given the subscription report');
my $tpl = read_file("$root/templates/apps/intelligence/cost.html.ep");
like($tpl, qr/intelligence_subscription/, 'the Cost pill renders the subscription card');
like($tpl, qr/intelligence\.subscription\.credit_usd/, 'with the Credit price');
like($tpl, qr/Account-wide spend/, 'and account-wide spend windows instead of an empty-state line');
my $help = read_file("$root/perl/help/topics_apps.pl");
like($help, qr/Alibaba \(subscription\)/, 'the Intelligence help names the subscription');
my $fn = read_file("$root/perl/help/topics_functions.pl");
like($fn, qr/Alibaba \(subscription\)/, 'the provider help names the subscription');

done_testing();
