# tests-for: lib/JawnOS/Domain/Ai2.pm lib/JawnOS/Domain/Device2.pm lib/JawnOS/Domain/Loader.pm perl/crew.pl
# covers:    Ollama's cloud is called directly at ollama.com with the house API
#            key, so a device with no daemon can use it; the public catalogue,
#            the one house-wide list of enabled cloud models, and the
#            evaluation readiness check that reads the same key.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use Mojo::JSON qw(encode_json);
use JawnOSTest;

# The domain layer is lazy: load the real definitions before the local *subs::
# stubs below, or a later module load would replace them.
subs::preload($_) for qw(
	ai_model_provider ai_model_bucket ai_model_paid ai_model_caps
	ai_wire_message ai_ollama_cloud_catalogue_from_doc ai_ollama_cloud_names
	ai_ollama_cloud_models ai_ollama_cloud_set ai_model_catalogue
	ai_provider_ready pen_model_list cloudflare_model_list ai_chat_raw
	ai_key_settings settings_grabber suds_grabber evaluation_model_available
);

{ package TestRows; sub hashes { return [] } }

# --- the transport ----------------------------------------------------------
is(subs::ai_model_provider('ollama_cloud:gemma4:31b'), 'ollama_cloud',
	'a cloud model routes to the direct Ollama transport');
is(subs::ai_model_provider('ollama_cloud:deepseek-v4.1-flash:1017'), 'ollama_cloud',
	'including a dated snapshot whose id has its own colon');
is(subs::ai_model_provider('ollama:gemma4:31b'), 'ollama',
	'a local model still goes to the local daemon');
is(subs::ai_model_provider('gemma4:31b'), 'ollama',
	'and so does a bare Ollama id');
is(subs::ai_model_bucket('ollama_cloud:gemma4:31b'), 'ollama_cloud',
	'the cloud transport has its own budget bucket');
is(subs::ai_model_paid('ollama_cloud:gemma4:31b'), 1,
	'and is billable, so the bucket guard applies');

# The evaluation readiness check must recognise the same cloud model the role
# chooser placed. Before this, choose_model said the cloud model was available
# and evaluation_model_available said it was not, so a phone with the key still
# answered "no evaluation agent is reachable".
{
	no warnings 'redefine';
	local *subs::ai_provider_ready = sub { 1 };
	ok(subs::evaluation_model_available('ollama_cloud:deepseek-v4.1-flash:1017'),
		'a cloud model is available when the house has the Ollama key');
	local *subs::ai_provider_ready = sub { 0 };
	ok(!subs::evaluation_model_available('ollama_cloud:deepseek-v4.1-flash:1017'),
		'and not when the key is missing');
}

# The direct API takes the same message shape as the local daemon, images
# included, or a cloud vision model would silently lose them.
is_deeply(
	subs::ai_wire_message('ollama_cloud', { role => 'user', content => 'look', images => ['abc'] }),
	{ role => 'user', content => 'look', images => ['abc'] },
	'the cloud transport carries images the way Ollama does');

# Before any key is entered the call stops with a readable reason and never
# reaches the network.
{
	no warnings 'redefine', 'once';
	local *subs::ai_key_settings = sub { ['ollama_key'] };
	local *subs::settings_grabber = sub { {} };
	local *subs::suds_grabber = sub { {} };
	my ($body, $err) = subs::ai_chat_raw('ollama_cloud:gemma4:31b',
		[{ role => 'user', content => 'hi' }], '', 'test', {});
	is($body, undef, 'a cloud call with no key returns no body');
	like($err, qr/no Ollama API key is set/, 'and says the key is what is missing');
}

# --- the public catalogue ---------------------------------------------------
my $doc = {
	models => [
		{ name => 'gemma4:31b', size => 62546177752, capabilities => [qw(completion vision)],
			modified_at => '2026-04-02T09:00:00-08:00' },
		{ name => 'kimi-k3', capabilities => [qw(completion thinking)] },
		# the direct API and the app both spell a name differently, so the
		# parser accepts either key
		{ model => 'gpt-oss:120b', capabilities => [qw(completion)] },
		{ name => 'not a model', capabilities => [] },
		{ name => 'gemma4:31b', capabilities => [qw(completion)] },
	],
};
my $models = subs::ai_ollama_cloud_catalogue_from_doc($doc);
is(scalar @{$models}, 3, 'three usable rows survive, the duplicate and the bad name do not');
is($models->[0]->{'name'}, 'gemma4:31b', 'a row keeps its name');
is_deeply($models->[0]->{'capabilities'}, [qw(completion vision)], 'and its capabilities');
is($models->[0]->{'size'}, 62546177752, 'and its size when reported');
is($models->[2]->{'name'}, 'gpt-oss:120b', 'a row that only carries `model` is still read');
is_deeply(subs::ai_ollama_cloud_catalogue_from_doc(undef), [], 'no document is an empty catalogue');
is_deeply(subs::ai_ollama_cloud_catalogue_from_doc({ models => 'no' }), [], 'a malformed models key is empty');

# --- the house list ---------------------------------------------------------
is_deeply(subs::ai_ollama_cloud_names('["gemma4:31b","gemma4:31b","not a model","kimi-k3"]'),
	[ 'gemma4:31b', 'kimi-k3' ],
	'a JSON list is deduped and a name with a space is refused');
is_deeply(subs::ai_ollama_cloud_names([ 'a:1', 'a:1', '', undef ]), [ 'a:1' ],
	'an array is accepted and blank entries are dropped');
is_deeply(subs::ai_ollama_cloud_names('gemma4:31b, kimi-k3'), [ 'gemma4:31b', 'kimi-k3' ],
	'a comma list is tolerated');
my $quoted = encode_json(encode_json([ 'gemma4:31b' ]));
is_deeply(subs::ai_ollama_cloud_names($quoted), [ 'gemma4:31b' ],
	'a value a generic settings write JSON-quoted is read one level deeper');
is_deeply(subs::ai_ollama_cloud_names(undef), [], 'no setting is an empty list');

is_deeply(subs::ai_ollama_cloud_set([ 'gemma4:31b', 'kimi-k3' ]),
	[ 'gemma4:31b', 'kimi-k3' ], 'the setter returns what it stored');
is_deeply(subs::ai_ollama_cloud_models(), [ 'gemma4:31b', 'kimi-k3' ],
	'and the house reads the same list back');
is_deeply(subs::ai_ollama_cloud_set([ 'kimi-k3' ]), [ 'kimi-k3' ],
	'a later save replaces the list');
is_deeply(subs::ai_ollama_cloud_models(), [ 'kimi-k3' ], 'without leaving the old row behind');
subs::ai_ollama_cloud_set([]);
is_deeply(subs::ai_ollama_cloud_models(), [], 'an empty list is a real answer, not a missing row');

# --- the picker -------------------------------------------------------------
{
	no warnings 'redefine', 'once';
	local *subs::pen_model_list = sub { [ { name => 'llama3.2', model => 'llama3.2' } ] };
	local *subs::cloudflare_model_list = sub { [] };
	local *subs::db_select = sub { bless {}, 'TestRows' };
	local *subs::ai_provider_ready = sub { return $_[0] eq 'ollama_cloud' ? 1 : 0 };
	local *subs::ai_ollama_cloud_models = sub { [ 'gemma4:31b', 'kimi-k3' ] };
	local *subs::ai_ollama_cloud_catalogue = sub { [
		{ name => 'gemma4:31b', capabilities => [qw(completion vision)] },
		{ name => 'kimi-k3', capabilities => [qw(completion thinking)] },
	] };

	my $catalogue = subs::ai_model_catalogue('chat');
	my ($local_group) = grep { ($_->{'id'} || '') eq 'ollama' } @{$catalogue};
	my ($cloud_group) = grep { ($_->{'id'} || '') eq 'ollama_cloud' } @{$catalogue};
	ok($local_group, 'the local Ollama group is still offered');
	ok($cloud_group, 'the cloud group joins it');
	my %index;
	for my $i ( 0 .. $#{$catalogue} ) { $index{ $catalogue->[$i]->{'id'} } = $i }
	cmp_ok($index{'ollama'}, '<', $index{'ollama_cloud'},
		'the machine-local models are listed before the cloud ones');
	is_deeply(
		[ map { $_->{'value'} } @{ $cloud_group->{'models'} } ],
		[ 'ollama_cloud:gemma4:31b', 'ollama_cloud:kimi-k3' ],
		'each enabled model is addressed by the direct transport and its upstream id');
	is_deeply($cloud_group->{'models'}[0]->{'caps'}, [qw(chat vision)],
		'the catalogue capabilities say the model sees');
	is_deeply($cloud_group->{'models'}[1]->{'caps'}, ['chat'],
		'and a text-only model stays text');

	my $vision = subs::ai_model_catalogue('vision');
	my ($vision_cloud) = grep { ($_->{'id'} || '') eq 'ollama_cloud' } @{$vision};
	ok($vision_cloud, 'the cloud group is offered to a role that needs vision');
	is_deeply([ map { $_->{'value'} } @{ $vision_cloud->{'models'} } ],
		[ 'ollama_cloud:gemma4:31b' ],
		'and holds only the model that can see');
}

done_testing();
