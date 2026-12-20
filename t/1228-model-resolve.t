# tests-for: perl/crew.pl lib/JawnOS/Domain/Ai2.pm
# covers:    a conversation or role stores a model preference; the host that
#            runs the work resolves it against what it can reach. A peer model
#            runs here when this machine holds it (exact, the same family in the
#            cloud list for a :cloud alias, or a model the house holds
#            elsewhere); a cloud/API id is kept when the key is here; only
#            otherwise is it left on a peer. A plain local tag is never swapped
#            by family. The chat wrapper resolves before the call, and the peer
#            lookup survives a roster rewrite.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/../lib";
use File::Slurp qw(read_file);
use Test::More;

package FakeRows;
sub new { bless { rows => $_[1] }, $_[0] }
sub hashes { return $_[0]->{'rows'} }
package main;

my $root = "$FindBin::Bin/..";
require "$root/perl/crew.pl";

# The resolver reads one context per call; stand it in so the rules are tested
# without a live roster, a daemon or a keyring.
my $ctx;
local *crew::_choice_context = sub { return $ctx };
# Provider parsing is the app's; a small copy keeps this test self-contained.
local *subs::ai_model_provider = sub {
	my ($m) = @_;
	$m = '' unless defined $m;
	return 'cloudflare' if $m =~ /^\@cf/;
	return 'ollama_remote' if $m =~ /^\@[^\/]+\/.+$/;
	return 'ollama_cloud' if $m =~ /^ollama_cloud:/;
	return $1 if $m =~ /^([a-z_]+):/ && grep { $_ eq $1 } qw/openai anthropic google xai mistral cohere groq openrouter deepseek opencode alibaba alibaba_subscription/;
	return 'ollama';
};

sub advert {
	my ($sig, $host, @models) = @_;
	return {
		signatorial => $sig,
		abilities   => { ollama => 1, ollama_models => [ @models ], load1 => 0, hostname => $host },
	};
}

sub ctx {
	my (%o) = @_;
	return {
		abilities       => { ollama_models => $o{'local'} || [], load1 => 0, cores => 8 },
		adverts         => $o{'adverts'} || {},
		adverts_all     => $o{'adverts_all'} || [],
		cloud_models    => $o{'cloud'} || [],
		cloud_installed => $o{'cloud_installed'} || [],
		keys            => $o{'keys'} || {},
		provider_keys   => { ollama_cloud => 'ollama_key', openai => 'openai_key', deepseek => 'deepseek_key' },
		bucket_ok       => sub { 1 },
	};
}

my $table = advert('sig-table', 'Table', 'deepseek-v4.1-flash:cloud', 'llama3.3:70b');

# --- the host uses its own model ------------------------------------------
$ctx = ctx(
	cloud       => [ 'deepseek-v4.1-flash:1017' ],
	keys        => { ollama_key => 'k' },
	adverts     => { Table => $table },
	adverts_all => [ $table ],
);
{
	my ($m, $why) = &crew::resolve_model('@Table/deepseek-v4.1-flash:cloud');
	is($m, 'ollama_cloud:deepseek-v4.1-flash:1017',
		'a peer cloud alias runs on this machine\'s cloud seat');
	like($why, qr/itself/, 'and the reason says it runs here');
}
{
	$ctx = ctx(
		local       => [ 'llama3.3:70b' ],
		adverts     => { Table => $table },
		adverts_all => [ $table ],
	);
	my ($m) = &crew::resolve_model('@Table/llama3.3:70b');
	is($m, 'llama3.3:70b', 'an exact local copy wins over the peer');
}

# --- a cloud model the house already holds is usable here ------------------
{
	$ctx = ctx(
		cloud           => [ 'gpt-oss:20b' ],
		cloud_installed => [ 'deepseek-v4.1-flash:1017' ],
		keys            => { ollama_key => 'k' },
		adverts         => { Table => $table },
		adverts_all     => [ $table ],
	);
	my ($m, $why) = &crew::resolve_model('@Table/deepseek-v4.1-flash:cloud');
	is($m, 'ollama_cloud:deepseek-v4.1-flash:1017',
		'a model the house holds elsewhere runs here with the key');
	like($why, qr/itself/, 'and the reason says it runs here');
}
{
	$ctx = ctx(
		cloud           => [ 'deepseek-v4.1-flash:1017' ],
		cloud_installed => [ 'deepseek-v4.1-flash' ],
		keys            => { ollama_key => 'k' },
	);
	my ($m) = &crew::resolve_model('@Table/deepseek-v4.1-flash:cloud');
	is($m, 'ollama_cloud:deepseek-v4.1-flash:1017',
		'the curated pinned id wins over an unpinned installed one');
}

# --- the peer is kept when this machine cannot answer ---------------------
{
	$ctx = ctx(
		adverts     => { Table => $table },
		adverts_all => [ $table ],
	);
	my ($m) = &crew::resolve_model('@Table/llama3.3:70b');
	is($m, '@sig-table/llama3.3:70b', 'with no local copy the peer keeps the call');
}
{
	$ctx = ctx(
		local       => [ 'llama3.3:8b' ],
		adverts     => { Table => $table },
		adverts_all => [ $table ],
	);
	my ($m) = &crew::resolve_model('@Table/llama3.3:70b');
	is($m, '@sig-table/llama3.3:70b', 'a local 8b never stands in for a 70b');
}
{
	my $other = advert('sig-other', 'Other', 'llama3.3:70b');
	$ctx = ctx(
		adverts     => { Other => $other },
		adverts_all => [ $other ],
	);
	my ($m) = &crew::resolve_model('@Table/llama3.3:70b');
	is($m, '@sig-other/llama3.3:70b', 'the same family on another peer stands in');
}

# --- cloud and API ids are host-independent --------------------------------
{
	$ctx = ctx(cloud => [ 'deepseek-v4.1-flash:1017' ], keys => { ollama_key => 'k' });
	my ($m) = &crew::resolve_model('ollama_cloud:deepseek-v4.1-flash:1017');
	is($m, 'ollama_cloud:deepseek-v4.1-flash:1017', 'a cloud id is kept when the key is here');
}
{
	$ctx = ctx(
		cloud       => [ 'deepseek-v4.1-flash:1017' ],
		keys        => {},
		adverts     => { Table => $table },
		adverts_all => [ $table ],
	);
	my ($m) = &crew::resolve_model('ollama_cloud:deepseek-v4.1-flash:1017');
	is($m, '@sig-table/deepseek-v4.1-flash:cloud',
		'without a key the cloud call lands on a peer that holds the family');
}
{
	$ctx = ctx(keys => { openai_key => 'k' });
	my ($m) = &crew::resolve_model('openai:gpt-4o');
	is($m, 'openai:gpt-4o', 'an API model is kept when the provider key is here');
}
{
	$ctx = ctx(keys => {});
	my ($m, $why) = &crew::resolve_model('openai:gpt-4o');
	is($m, '', 'with no key the API model is not called');
	like($why, qr/no key/, 'and says the key is missing');
}
{
	$ctx = ctx(keys => {});
	my ($m, $why) = &crew::resolve_model('');
	is($m, '', 'an empty model resolves to nothing');
	like($why, qr/no model/, 'with a plain reason');
}

# --- the roster lookup survives a rewrite ---------------------------------
{
	my @reads = (
		[],
		[ { signatorial => 'sig-t', hostname => 'Table', manager => 'https://t' } ],
	);
	local *subs::db_select = sub { FakeRows->new(shift @reads || []) };
	local *crew::advert_list = sub { [] };
	my $rm = &crew::peer_machine_row('Table');
	is($rm && $rm->{'signatorial'}, 'sig-t', 'one retry reaches a row a sync was rewriting');
}
{
	local *subs::db_select = sub { FakeRows->new([ { signatorial => 'sig-t', hostname => '', manager => 'https://t' } ]) };
	local *crew::advert_list = sub { [ { signatorial => 'sig-t', abilities => { hostname => 'Table' } } ] };
	my $rm = &crew::peer_machine_row('Table');
	is($rm && $rm->{'signatorial'}, 'sig-t', 'the advert names the row when its hostname is blank');
}
{
	local *subs::db_select = sub { FakeRows->new([]) };
	local *crew::advert_list = sub { [] };
	ok(!&crew::peer_machine_row('Nope'), 'an unknown device has no row');
}

# --- the chat wrapper resolves the preference before the call --------------
my $ai2 = read_file("$root/lib/JawnOS/Domain/Ai2.pm");
like($ai2, qr/crew::resolve_model/, 'the chat wrapper loads the resolver');
like($ai2, qr/resolve_model\(\$want\)/, 'and resolves a stored model before the call');
like($ai2, qr/placed as/, 'and notes a placement that changed the model');
unlike($ai2, qr/say_it\(\(\$role \|\| 'AI'\) \. ': ' \. \$want \. ' placed as '/,
	'but does not speak the placement: a Coding run\'s first call used to announce the resolved model aloud');
like($ai2, qr/\$log->info\('AI: ' \. \(\$role \|\| 'AI'\) \. ': ' \. \$want \. ' placed as '/,
	'the placement is logged instead, once per wanted model');
like($ai2, qr/crew::peer_machine_row/, 'and dials the peer through the advert-aware roster lookup');

done_testing();
