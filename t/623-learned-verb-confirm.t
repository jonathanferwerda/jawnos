# tests-for: lib/JawnOS/Manager/Part29.pm lib/JawnOS/Domain/Ai.pm
# covers:    A learned verb that reaches an admin primitive (set_setting,
#           run_command, toggle, stage) is held for a voice turn's next yes
#           instead of running unasked at Everything. The same hold appears in
#           the Guide's Staged panel and runs on the screen's confirmation; the
#           house Confirmation Requirement still turns the hold off.

use strict;
use warnings;
use utf8;
$| = 1;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;
use Mojolicious;
use Mojo::Transaction::HTTP;

require 'JawnOS/Manager/Part29.pm';

my $learned = {
	name => 'house_lights_off',
	desc => 'turn the house lights off',
	primitive => 'set_setting',
	params => { app => 'house', setting => 'toggle', value => 'off' },
};

my @set;
my $confirm = 'on';
local *help::learned_verbs = sub { return [ $learned ] };
local *subs::agent_tool_active_bindings = sub { return [] };
local *subs::setting_grabber = sub {
	my ($h) = @_;
	return $confirm if (($h && $h->{'setting'}) // '') eq 'guide_confirm';
	return '';
};
local *subs::setting_setter = sub { my ($h) = @_; push @set, $h; return 1 };
local *subs::run_command = sub { return 1 };
local *Manager::media_unlock_device = sub { return 'device123' };
local *Manager::help_app_visible = sub { return 1 };

my $fake = Mojolicious->new(quiet => 1);
my $controller = sub {
	my $tx = Mojo::Transaction::HTTP->new;
	$tx->req->method('GET');
	$tx->req->url->path('/manager/help/act');
	return $fake->build_controller($tx);
};
my $c = $controller->();

# ---- a held voice write ----------------------------------------------------
my $held = Manager::guide_verb_execute($c, { action => 'house_lights_off' },
	{ voice => 1, chip_id => 'watch-test' });
ok(ref $held eq 'HASH' && $held->{'confirm'}, 'a learned write is proposed, not run');
ok(defined $held->{'staged'} && $held->{'staged'} =~ /^[a-f0-9]{24}$/,
	'and the proposal is held for the next answer');
like($held->{'speech'}, qr/turn the house lights off/, 'the proposal names what it would do');
like($held->{'speech'}, qr/Say yes to confirm/, 'and tells the person how to confirm');
is(scalar @set, 0, 'the setting is not written while it waits');

# The held row is a learnable verb, not an app action, and it is visible in the
# Guide's Staged panel.
my $list = Manager::app_action_pending_list($c, 'device123');
ok(scalar @{ $list || [] }, 'the Guide Staged list shows the held verb');
my $pending = Manager::app_action_pending_take({ chip_id => 'watch-test' });
ok($pending && ($pending->{'kind'} // '') eq 'verb', 'the held row is a learned verb');
is($pending->{'action'}, 'house_lights_off', 'and names the verb');

# ---- the screen's confirmation runs it -------------------------------------
my $held2 = Manager::guide_verb_execute($c, { action => 'house_lights_off' },
	{ voice => 1, chip_id => 'watch-test' });
my $confirmed = Manager::app_action_pending_confirm($c, $held2->{'staged'});
ok($confirmed && $confirmed->{'ok'}, 'the Staged panel can confirm the held verb');
is(scalar @set, 1, 'and the setting is written once');
is($set[0]->{'app'}, 'house', 'the learned verb keeps its configured app');
is($set[0]->{'setting'}, 'toggle', 'and its configured setting');

# ---- the voice resume path -------------------------------------------------
# The next "yes" is the voice_brain branch: it takes the row and calls
# guide_verb_execute with resume, voice and the device's controls.
@set = ();
my $held3 = Manager::guide_verb_execute($c, { action => 'house_lights_off' },
	{ voice => 1, chip_id => 'watch-test' });
my $taken = Manager::app_action_pending_take({ chip_id => 'watch-test' });
ok($taken && ($taken->{'kind'} // '') eq 'verb', 'the voice yes takes the verb row');
my %act = %{ $taken->{'args'} || {} };
$act{'action'} = $taken->{'action'};
my $resumed = Manager::guide_verb_execute($c, \%act, {
	voice => 1, resume => 1, chip_id => 'watch-test',
	voice_controls => { level => 'full', types => { system => 1 } },
});
ok(defined $resumed && !ref $resumed, 'the resume runs the learned verb');
is(scalar @set, 1, 'and writes the setting once');

# ---- the house switch still matters ----------------------------------------
@set = ();
$confirm = 'off';
my $auto = Manager::guide_verb_execute($c, { action => 'house_lights_off' },
	{ voice => 1, chip_id => 'watch-test' });
ok(defined $auto && !ref $auto, 'with the Confirmation Requirement off it runs at once');
is(scalar @set, 1, 'and writes the setting');
$confirm = 'on';

# ---- a device that may not reach system actions ----------------------------
@set = ();
my $denied = Manager::guide_verb_execute($c, { action => 'house_lights_off' },
	{ voice => 1, chip_id => 'watch-test',
	  voice_controls => { level => 'act', types => { system => 1 } } });
like($denied, qr/turned off/, 'a learned verb is refused before Everything');
is(scalar @set, 0, 'and nothing is written');

done_testing();
