# tests-for: lib/JawnOS/Domain/Ai2.pm lib/JawnOS/Domain/Device2.pm lib/JawnOS/Domain/Coding.pm lib/JawnOS/Domain/Loader.pm templates/configure/plat_setting_list.html.ep public/js/manager/model_picker.js perl/help/topics_functions.pl perl/help/topics_configure.pl
# covers:    the house-wide blocked-model list that hides expensive models from
#            every picker, its matching rules, the catalogue signature, the
#            Alibaba/GLM/Kimi thinking recognition and the Provider access box.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/../lib";
use File::Slurp qw(read_file);
use JSON::PP ();
use Test::More;

require JawnOS::Domain::Device2;
require JawnOS::Domain::Ai2;
require JawnOS::Domain::Coding;

{ package TestRows; sub hashes { return [] } }

my $root = "$FindBin::Bin/..";

# --- the blocked setting reads and writes cleanly ----------------------------
{
	my ($stored, $written);
	local *subs::setting_grabber = sub {
		my ($p) = @_;
		return $stored if ($p->{'setting'} || '') eq 'ai_model_blocked';
		return undef;
	};
	local *subs::setting_setter = sub { $written = $_[0]; return 1; };

	$stored = '["alibaba:qwen4-max","openai:gpt-6*","alibaba:qwen4-max","bad value"]';
	is_deeply(subs::ai_model_blocked(), [ 'alibaba:qwen4-max', 'openai:gpt-6*' ],
		'the list is trimmed, deduped and validated');

	$stored = "alibaba:qwen4-max, openai:gpt-5.5-pro\nminimax-m2.5";
	is_deeply(subs::ai_model_blocked(),
		[ 'alibaba:qwen4-max', 'openai:gpt-5.5-pro', 'minimax-m2.5' ],
		'a comma or newline list is read too');

	$stored = JSON::PP->new->encode(JSON::PP->new->encode([ 'alibaba:qwen4-max' ]));
	is_deeply(subs::ai_model_blocked(), [ 'alibaba:qwen4-max' ],
		'a double-encoded array is read too');

	$stored = undef;
	is_deeply(subs::ai_model_blocked(), [], 'no saved row is an empty list');

	my $saved = subs::ai_model_blocked_set([ 'alibaba:qwen4-max', 'bad value', 'alibaba:qwen4-max' ]);
	is_deeply($saved, [ 'alibaba:qwen4-max' ], 'the setter cleans the list before saving');
	is($written->{'app'}, 'mail', 'blocked models belong to the mail settings');
	is($written->{'setting'}, 'ai_model_blocked', 'under their own setting');
	is($written->{'device'}, 'all', 'and are house-wide');
	is_deeply(JSON::PP->new->decode($written->{'value'}), [ 'alibaba:qwen4-max' ],
		'stored as a JSON array');
}

# --- matching: exact id, bare name, prefix wildcard, case-insensitive --------
{
	my $blocked = [ 'alibaba:qwen4-max', 'deepseek-v4.1-flash', 'openai:gpt-6*', 'ZHIPU/GLM-5.3' ];
	ok(subs::ai_model_blocked_match('alibaba:qwen4-max', 'qwen4-max', $blocked),
		'an exact provider:model id matches');
	ok(subs::ai_model_blocked_match('alibaba:qwen3.8-flash', 'deepseek-v4.1-flash', $blocked),
		'a bare model name matches on another provider');
	ok(subs::ai_model_blocked_match('openai:gpt-6-sol', 'gpt-6-sol', $blocked),
		'a prefix ending in * matches its family');
	ok(subs::ai_model_blocked_match('alibaba:something', 'ZHIPU/GLM-5.3', $blocked),
		'matching ignores case');
	ok(!subs::ai_model_blocked_match('alibaba:qwen3.8-flash', 'qwen3.8-flash', $blocked),
		'an unlisted model stays offered');
	ok(!subs::ai_model_blocked_match(undef, undef, $blocked),
		'an empty row is not blocked');
}

# --- the catalogue drops blocked rows and the signature moves -----------------
{
	no warnings 'redefine';
	local *subs::ai_providers = sub {
		return [ { id => 'alibaba', label => 'Alibaba',
			models => [ qw/qwen4-max qwen3.8-flash deepseek-v4.1-flash/ ],
			trial_models => [ qw/qwen4-max qwen3.8-flash/ ] } ];
	};
	local *subs::ai_provider_ready = sub { return 0 };
	local *subs::pen_model_list = sub { return [] };
	local *subs::cloudflare_model_list = sub { return [] };
	local *subs::db_select = sub { return bless {}, 'TestRows' };
	local *subs::setting_grabber = sub {
		my ($p) = @_;
		return '["alibaba:qwen4-max","deepseek-v4.1-flash"]'
			if ($p->{'setting'} || '') eq 'ai_model_blocked';
		return undef;
	};
	my $cat = subs::ai_model_catalogue('chat');
	my ($ali) = grep { ($_->{'id'} || '') eq 'alibaba' } @{$cat};
	is_deeply([ map { $_->{'value'} } @{ $ali->{'models'} } ], [ 'alibaba:qwen3.8-flash' ],
		'blocked models are removed from every catalogue');
	my $sig1 = subs::ai_catalogue_signature();
	local *subs::setting_grabber = sub {
		my ($p) = @_;
		return '["alibaba:qwen4-max"]'
			if ($p->{'setting'} || '') eq 'ai_model_blocked';
		return undef;
	};
	my $sig2 = subs::ai_catalogue_signature();
	isnt($sig1, $sig2, 'the catalogue signature moves when the blocked list changes');
}

# --- Coding's own thinking check recognises the Alibaba families ------------
is(subs::coding_model_thinks('alibaba:qwen4-max'), 1, 'Coding sees Qwen4 on Alibaba as reasoning');
is(subs::coding_model_thinks('alibaba:glm-5.3'), 1, 'Coding sees GLM on Alibaba as reasoning');
is(subs::coding_model_thinks('alibaba:kimi-k2.7-code'), 1, 'Coding sees Kimi on Alibaba as reasoning');
is(subs::coding_model_thinks('alibaba:minimax-m2.5'), 1, 'Coding sees MiniMax on Alibaba as reasoning');

# --- the Provider access box, its handler, loader and help ------------------
my $tpl = read_file("$root/templates/configure/plat_setting_list.html.ep");
like($tpl, qr/id="ai_blocked_card"/, 'Provider access carries a blocked models card');
like($tpl, qr/id="ai_blocked_models"/, 'with a textarea for the list');
like($tpl, qr/setting="ai_model_blocked"/, 'saved under the blocked setting');
like($tpl, qr/class="ai_blocked_input"[^>]*device="all"/s, 'and marked house-wide');

my $js = read_file("$root/public/js/manager/model_picker.js");
like($js, qr/\.ai_blocked_input/, 'the blocked box has a change handler');
like($js, qr/setting: box\.attr\('setting'\) \|\| 'ai_model_blocked'/,
	'which posts the blocked setting');
like($js, qr/device: box\.attr\('device'\) \|\| 'all'/, 'house-wide');

my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
for my $name (qw(ai_model_blocked ai_model_blocked_set ai_model_blocked_match)) {
	like($loader, qr/\b\Q$name\E\b/, "$name is in the domain loader map");
}

my $fn = read_file("$root/perl/help/topics_functions.pl");
like($fn, qr/Blocked models card/, 'the model picker help describes the blocked card');
my $cfg = read_file("$root/perl/help/topics_configure.pl");
like($cfg, qr/Blocked models card/, 'the Configure help describes the blocked card');

my $ai2 = read_file("$root/lib/JawnOS/Domain/Ai2.pm");
like($ai2, qr/openai\|deepseek\|openrouter\|opencode\|alibaba/,
	'Alibaba asks the stream for usage accounting');

done_testing();
