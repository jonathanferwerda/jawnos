# tests-for: lib/JawnOS/Domain/Device2.pm lib/JawnOS/Domain/Ai2.pm lib/JawnOS/Controller/manager_misc13.pm templates/marker.html.ep public/js/manager/marker/02_input_panel.js public/js/manager/model_picker.js templates/configure/plat_setting_list.html.ep perl/help/topics_apps.pl perl/help/topics_configure.pl
# covers:    the NSFW model capability and Marker's NSFW content box: the house
#            NSFW models list, the uncensored name markers, a custom endpoint
#            capability, the catalogue mark, the picker filter and the server
#            gate.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/../lib";
use File::Slurp qw(read_file);
use Test::More;

require JawnOS::Domain::Device2;
require JawnOS::Domain::Ai2;

my $root = "$FindBin::Bin/..";

# --- the NSFW models list reads like the blocked list -------------------------
{
	my $stored;
	local *subs::setting_grabber = sub {
		my ($p) = @_;
		return $stored if ($p->{'setting'} || '') eq 'ai_model_nsfw';
		return undef;
	};
	$stored = '["dolphin3:latest","custom_my_endpoint:*","dolphin3:latest","bad value"]';
	is_deeply(subs::ai_model_nsfw(), [ 'dolphin3:latest', 'custom_my_endpoint:*' ],
		'the NSFW list is trimmed, deduped and validated');
	$stored = "dolphin3:latest, venice:llama\ncustom_my_endpoint:my-model";
	is_deeply(subs::ai_model_nsfw(), [ 'dolphin3:latest', 'venice:llama', 'custom_my_endpoint:my-model' ],
		'a comma or newline list is read too');
	$stored = undef;
	is_deeply(subs::ai_model_nsfw(), [], 'no saved row is an empty list');
}

# --- capability markers -------------------------------------------------------
sub caps { return join '+', subs::ai_model_caps_by_name($_[0]) }
is(caps('dolphin3:latest'), 'chat+nsfw', 'a dolphin model allows adult content');
is(caps('llama3-uncensored'), 'chat+nsfw', 'an uncensored name allows adult content');
is(caps('qwen2.5-abliterated'), 'chat+nsfw', 'an abliterated name allows adult content');
is(caps('my-model-unfiltered'), 'chat+nsfw', 'an unfiltered name allows adult content');
is(caps('llama-3.3-70b-instruct'), 'chat', 'an ordinary model is not marked NSFW');
is(join('+', subs::_ai_custom_model_caps({ name => 'plain-model', capabilities => { nsfw => 1 } }, 'plain-model')), 'chat+nsfw',
	'a custom endpoint can declare the nsfw capability');
is(join('+', subs::_ai_custom_model_caps({ name => 'plain-model', capabilities => { chat_completions => 1 } }, 'plain-model')), 'chat',
	'a custom endpoint without it is not marked NSFW');

# --- who is allowed, and marking the catalogue --------------------------------
{
	my $stored = 'custom_my_endpoint:*';
	local *subs::setting_grabber = sub {
		my ($p) = @_;
		return $stored if ($p->{'setting'} || '') eq 'ai_model_nsfw';
		return undef;
	};
	local *subs::ai_provider_is_custom = sub { return $_[0] eq 'custom_my_endpoint' ? 1 : 0 };
	local *subs::ai_custom_model_spec = sub {
		my ($m) = @_;
		return { name => 'my-model-1', capabilities => { chat_completions => 1, nsfw => 1 } }
			if $m eq 'custom_my_endpoint:my-model-1';
		return undef;
	};
	ok(subs::ai_model_nsfw_allowed('custom_my_endpoint:my-model-1'), 'a listed model is allowed');
	ok(subs::ai_model_nsfw_allowed('dolphin3:latest'), 'an uncensored name is allowed');
	ok(!subs::ai_model_nsfw_allowed('@cf/leonardo/phoenix-1.0'), 'a filtered Cloudflare model is not');
	ok(!subs::ai_model_nsfw_allowed('opencode:claude-fable-5'), 'an ordinary provider model is not');

	# A custom endpoint that declares nsfw without being on the house list.
	$stored = '';
	local *subs::ai_model_nsfw = sub { return [] };
	ok(subs::ai_model_nsfw_allowed('custom_my_endpoint:my-model-1'),
		'a custom endpoint declaring nsfw is allowed without the list');
	local *subs::ai_model_nsfw = sub { return [ 'custom_my_endpoint:my-model-1' ] };

	my $groups = [
		{ id => 'custom_my_endpoint', label => 'Custom', models => [
			{ value => 'custom_my_endpoint:other-model', name => 'other-model', caps => [ 'chat' ] },
		] },
		{ id => 'custom', label => 'Custom', models => [
			{ value => 'custom_my_endpoint:my-model-1', name => 'my-model-1', caps => [ 'chat' ] },
		] },
		{ id => 'cloudflare', label => 'Cloudflare', models => [
			{ value => '@cf/leonardo/phoenix-1.0', name => 'phoenix', caps => [ 'image' ] },
		] },
	];
	subs::ai_model_nsfw_mark($groups);
	is_deeply($groups->[0]->{'models'}->[0]->{'caps'}, [ 'chat' ], 'an unlisted model keeps its caps');
	is_deeply($groups->[1]->{'models'}->[0]->{'caps'}, [ 'chat', 'nsfw' ], 'a listed model gains the nsfw cap');
	is_deeply($groups->[2]->{'models'}->[0]->{'caps'}, [ 'image' ], 'a filtered model stays unmarked');
}

# --- the UI, the Plat box and the help topics ---------------------------------
my $page = read_file("$root/templates/marker.html.ep");
my $panel = read_file("$root/public/js/manager/marker/02_input_panel.js");
my $picker = read_file("$root/public/js/manager/model_picker.js");
my $plat = read_file("$root/templates/configure/plat_setting_list.html.ep");
my $apps_help = read_file("$root/perl/help/topics_apps.pl");
my $conf_help = read_file("$root/perl/help/topics_configure.pl");
like($page, qr/id="marker_ai_nsfw"/, 'the AI fold has an NSFW checkbox');
like($page, qr/hint="<%= &subs::ui\('Show only models that allow adult content; leave it unticked for harmless pictures'\) %>"/,
	'with a hint saying what it does');
like($page, qr/<%= &subs::ui\('NSFW content'\) %>/, 'and the NSFW content label');
like($panel, qr/function markerAiNsfwOn/, 'the panel reads the NSFW checkbox');
like($panel, qr/\(m\.caps \|\| \[\]\)\.indexOf\('nsfw'\) < 0/, 'and hides models that are not marked NSFW');
like($panel, qr/jawnosT\('No NSFW model is available'\)/, 'showing a placeholder when none is offered');
like($panel, qr/\.on\('change', '#marker_ai_nsfw'/, 'ticking NSFW refills the picker');
like($panel, qr/nsfw: markerAiNsfwOn\(\) \? 1 : 0/, 'and the request carries the NSFW flag');
like($picker, qr/\.ai_blocked_input, \.ai_nsfw_input/, 'the NSFW models box saves like the blocked one');
like($plat, qr/id="ai_nsfw_models"[^>]*setting="ai_model_nsfw"/, 'the Plat panel has an NSFW models box');
like($plat, qr/&subs::ai_model_nsfw\(\)/, 'filled from the house list');
like($apps_help, qr/NSFW content box narrows the Model list/, 'the Marker topic explains the NSFW box');
like($apps_help, qr/Configure → Plat → AI → NSFW models/, 'and names the Plat NSFW models list');
like($conf_help, qr/NSFW models card/, 'the Configure topic describes the NSFW models card');

done_testing();
