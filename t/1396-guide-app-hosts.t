# tests-for: lib/JawnOS/Domain/GuideAppHost.pm lib/JawnOS/Controller/manager_health_app.pm lib/JawnOS/Routes/manager_health_app.pm lib/JawnOS/Controller/manager_intelligence.pm lib/JawnOS/Routes/manager_intelligence.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/TheJawn.pm perl/help.pl public/js/manager/help.js public/js/manager/thejawn_companion.js public/js/manager/health.js templates/manager.html.ep
# covers:    the app-host map - the shipped character for each app, unmapped apps
#            falling to Alien, house-wide reassignment (including by character
#            display name), the enabled switch, the app-aware persona and
#            conversation key, and the wellness GET/POST replies the desktop
#            companion and the Guide's app_host action use.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

require JawnOS::Domain::Loader;
require JawnOS::Domain::GuideCharacters;
require JawnOS::Domain::GuideAppHost;
require JawnOS::Domain::Guide;
require JawnOS::Domain::TheJawn;

my $root = JawnOSTest::root();

# The settings rows the app host writes are house-wide. Keep the test off the
# real database and make each write visible to the next read, exactly as the
# settings table would.
my %settings;
my $setting_key = sub {
	my ($opts) = @_;
	return join("\x1f", $opts->{'app'} // '', $opts->{'setting'} // '', $opts->{'device'} // '');
};
local *subs::setting_grabber = sub {
	my ($opts) = @_;
	return $settings{ $setting_key->($opts) };
};
local *subs::setting_setter = sub {
	my ($opts) = @_;
	$settings{ $setting_key->($opts) } = $opts->{'value'};
	return 1;
};
local *subs::log_writer = sub { return 1 };

subtest 'the shipped map answers each app with the agreed character' => sub {
	my $map = subs::guide_app_host_map();
	is($map->{'health'}, 'doctor', 'Health is the Doctor');
	is($map->{'controllers'}, 'scarapy', 'the controller roster is Scarapy');
	is($map->{'controller'}, 'alien', 'the handheld controller home is Alien');
	is($map->{'cards'}, 'scarapy', 'Cards is Scarapy');
	is($map->{'market'}, 'strawbeery', 'Market is Strawbeery');
	is($map->{'budget'}, 'strawbeery', 'Accounting/Budget is Strawbeery');
	is($map->{'internet'}, 'leonard', 'Internet is Leo-nard');
	is($map->{'terminal'}, 'leonard', 'Terminal is Leo-nard');
	is($map->{'travel'}, 'alien', 'Travel is Alien');
};

subtest 'app names and character names normalise to the ids the map uses' => sub {
	is(subs::guide_app_host_normalize_app('the health app'), 'health', 'a spoken app name finds Health');
	is(subs::guide_app_host_normalize_app('Health'), 'health', 'case does not matter');
	is(subs::guide_app_host_normalize_app('accounting'), 'budget', 'Accounting is the budget app');
	is(subs::guide_app_host_normalize_app('shopping'), 'market', 'shopping is the Market app');
	is(subs::guide_app_host_normalize_app('office'), 'office_app', 'Office keeps its app id');
	is(subs::guide_app_host_normalize_app('the controllers app'), 'controllers', 'Controllers keeps the plural id');
	is(subs::guide_app_host_normalize_app('not an app'), '', 'an unknown name is not invented');

	is(subs::guide_app_host_normalize_character('The Doctor'), 'doctor', 'the Doctor display name finds the id');
	is(subs::guide_app_host_normalize_character("Lily's boyfriend"), 'lilys_boyfriend', 'an apostrophe name finds the id');
	is(subs::guide_app_host_normalize_character('Leo-nard'), 'leonard', 'the hyphenated name finds Leo-nard');
	is(subs::guide_app_host_normalize_character('Shuffle'), '', 'Shuffle is a house mode, not an app host');
};

subtest 'every non-empty app has a face, and an unknown app is Alien' => sub {
	is(subs::guide_app_host_for('health'), 'doctor', 'a mapped app uses its character');
	is(subs::guide_app_host_for('a_new_app'), 'alien', 'an app with no default falls to Alien');
	is(subs::guide_app_host_for(''), '', 'no app means the house choice, not Alien');
};

subtest 'a character can be put in charge of an app and the default restored' => sub {
	my $set = subs::guide_app_host_assign({
		app => 'market', character => 'Appetite Advocate', by => 'test',
	});
	ok($set->{'ok'}, 'the assignment saves');
	is($set->{'app'}, 'market', 'the app is canonical');
	is($set->{'character'}, 'appetite_advocate', 'the display name became the character id');
	is(subs::guide_app_host_for('market'), 'appetite_advocate', 'the app now answers with the new host');

	my $back = subs::guide_app_host_assign({ app => 'market', character => '', by => 'test' });
	ok($back->{'ok'}, 'an empty character removes the override');
	is(subs::guide_app_host_for('market'), 'strawbeery', 'the shipped default is visible again');

	my $bad = subs::guide_app_host_assign({ app => 'not an app', character => 'doctor' });
	ok(!$bad->{'ok'}, 'an unknown app is refused rather than stored');
};

subtest 'the follow switch and the house fallback' => sub {
	ok(subs::guide_app_hosts_enabled(), 'app hosts are on by default');
	$settings{ $setting_key->({ app => 'health', setting => 'guide_character', device => 'all' }) } = 'jawn';
	is(subs::guide_active_character({ app => 'health' }), 'doctor', 'Health selects the Doctor');
	is(subs::guide_active_character({ app => '' }), 'jawn', 'the desktop keeps the house choice');

	subs::guide_app_host_set_enabled('off');
	ok(!subs::guide_app_hosts_enabled(), 'the switch turns the feature off');
	is(subs::guide_active_character({ app => 'health' }), 'jawn', 'with app hosts off, Health keeps the house character');
	subs::guide_app_host_set_enabled('on');
};

subtest 'the speaking persona and ambient conversation follow the app host' => sub {
	my $persona = subs::the_jawn_speaking_persona({ app => 'health' });
	is(ref $persona, 'HASH', 'the speaking persona is built');
	is($persona->{'name'}, subs::guide_character_data('doctor')->{'name'}, 'Health speaks as the Doctor');

	my $key = subs::guide_conversation_key({
		base => 'thejawn_bubble', app => 'health', device => 'test-device',
	});
	is($key, 'character:doctor:device:test-device', 'the ambient thread belongs to the app host');
};

# The controller helper is exercised with a small stand-in: the real route only
# needs param, render and render_to_string for these two ops.
package AppHostFakeController;
sub new {
	my ($class, $params) = @_;
	return bless({ params => $params || {}, json => undef }, $class);
}
sub param {
	my ($self, $name) = @_;
	return $self->{'params'}{$name};
}
sub render_to_string { return '<svg data-character="fake"></svg>' }
sub render {
	my ($self, $kind, $value) = @_;
	$self->{'json'} = $value if $kind eq 'json';
	return;
}

package main;

require JawnOS::Controller::manager_health_app;
require JawnOS::Routes::manager_health_app;
require JawnOS::Controller::manager_intelligence;
require JawnOS::Routes::manager_intelligence;

subtest 'the wellness app_host GET and POST replies' => sub {
	my $c = AppHostFakeController->new({ app_host => 'health' });
	Manager::action_92311($c);
	my $get = $c->{'json'} || {};
	is($get->{'ok'}, 1, 'the GET answers ok');
	is($get->{'source'}, 'app', 'Health has an app host');
	is($get->{'character'}, 'doctor', 'the resolved character is the Doctor');
	ok(length($get->{'html'} || ''), 'the rig rides with the reply');

	my $unknown = AppHostFakeController->new({ app_host => 'a_new_app' });
	Manager::action_92311($unknown);
	is($unknown->{'json'}{'character'}, 'alien', 'an unknown app is hosted by Alien');

	my $post = AppHostFakeController->new({
		op => 'app_host', app => 'market', value => 'appetite_advocate',
	});
	Manager::action_92407($post);
	my $saved = $post->{'json'} || {};
	ok($saved->{'ok'}, 'the POST saves the assignment');
	ok($saved->{'assigned'}, 'the reply is marked assigned');
	is($saved->{'character'}, 'appetite_advocate', 'the reply carries the new host');

	my $you = AppHostFakeController->new({ op => 'app_host', app => 'health' });
	Manager::action_92407($you);
	is($you->{'json'}{'character'}, 'doctor', 'an omitted character is the character speaking for that app');

	my $toggle = AppHostFakeController->new({ op => 'app_hosts', value => 'off' });
	Manager::action_92407($toggle);
	ok($toggle->{'json'}{'ok'}, 'the switch writes');
	is($toggle->{'json'}{'enabled'}, 0, 'off is reported back');
	subs::guide_app_host_set_enabled('on');
};

subtest 'the route row and the prompt wires carry the app' => sub {
	my @routes = JawnOS::Routes::manager_intelligence::routes();
	ok(scalar(grep { $_->[1] eq 'post' && $_->[2] eq '/manager/intelligence/guide' && $_->[3] eq 'action_92407' } @routes),
		'the Intelligence Guide POST route handles the app host ops');

	my $help = read_file("$root/lib/JawnOS/Controller/manager_help.pm");
	like($help, qr/the_jawn_block\('guide',\s*\{[^}]*app\s*=>\s*\$window_app/s,
		'the ask prompt names the app in front');
	like($help, qr/guide_conversation_key\(\{[^}]*app\s*=>\s*\$window_app/s,
		'the ambient conversation key follows the app host');

	my $help_pl = read_file("$root/perl/help.pl");
	like($help_pl, qr/\$persona_app/, 'the action prompt takes the persona app');
};

subtest 'the client adopts and follows the app host' => sub {
	my $companion = read_file("$root/public/js/manager/thejawn_companion.js");
	like($companion, qr/function thejawnCompanionAdoptCharacter\s*\(/, 'the companion adopts a host reply');
	like($companion, qr/function thejawnCompanionFollowApp\s*\(/, 'the companion follows the front app');
	like($companion, qr/app_host=/, 'it reads the wellness app_host reply');
	like($companion, qr/data-face-choice/, 'the mounted face is kept apart from the house choice');
	like($companion, qr/thejawnCompanionAppHostActive && String\(detail\.value/, 'a house shuffle does not rename an app host');

	my $help_js = read_file("$root/public/js/manager/help.js");
	like($help_js, qr/a\.action === 'app_host'/, 'the Guide action assigns a host');
	like($help_js, qr/op: 'app_host'/, 'it posts through the Guide op');
	like($help_js, qr/thejawnCompanionCharacterId/, 'an unnamed "you" uses the character on the glass');

	my $health_js = read_file("$root/public/js/manager/guide.js");
	like($health_js, qr/thejawnCompanionFollowApp\(true\)/, 'a house-character change re-checks the app in front');
	like($health_js, qr/#health_guide_app_hosts/, 'the Intelligence Guide pill carries the per-app Guide switch');
	like($health_js, qr/op: 'app_hosts'/, 'the switch writes through the Guide op');
	my $health_ep = read_file("$root/templates/apps/intelligence/guide.html.ep");
	like($health_ep, qr/id="health_guide_app_hosts"/, 'the checkbox is on the Guide pill');
	like($health_ep, qr/Let each app choose the Guide/, 'and says what it does');
	my $intel_ep = read_file("$root/templates/apps/intelligence.html.ep");
	like($intel_ep, qr/\.health_persona_field\[hidden\]\s*\{\s*display:\s*none/, 'a hidden persona row really hides');
	like($health_ep, qr/id="health_guide_shuffle_row"[^>]*hidden/, 'the shuffle cadence starts hidden for a non-Shuffle character');
	like($health_ep, qr/id="health_guide_transition"/, 'the Guide pill carries the character-change transition picker');
	like($health_ep, qr/id="health_guide_relocate_transition"/, 'and the relocation transition checkbox');
	like($health_js, qr/op: 'guide_character_transition'/, 'the transition picker writes through its Guide op');
	like($health_js, qr/op: 'guide_character_relocate_transition'/, 'the relocation checkbox writes through its op');
	like(read_file("$root/lib/JawnOS/Controller/manager_intelligence.pm"), qr/op eq 'guide_character_transition'/, 'the controller owns the transition op');
	like(read_file("$root/lib/JawnOS/Controller/manager_intelligence.pm"), qr/op eq 'guide_character_relocate_transition'/, 'and the relocation op');

	my $manager_ep = read_file("$root/templates/manager.html.ep");
	like($manager_ep, qr/class="assistant_speaker"/, 'the Guide header names the speaker');
	like($manager_ep, qr/class="assistant_panels/, 'the Guide header opens the chat-panel list');
	like(read_file("$root/public/js/manager/agents.js"), qr/function jawnosGuidePanelsLoad\s*\(/,
		'the panel list is built from the open Guide panels');
	like(read_file("$root/public/js/manager/agents.js"), qr/\x27with \x27 \+ speaker/,
		'and every row says who it is with');
	like($companion, qr/assistant_speaker_name/, 'a persona change updates the header speaker too');
};

done_testing();
