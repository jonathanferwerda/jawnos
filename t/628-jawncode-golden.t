# tests-for: lib/JawnOS/Domain/CapabilityLang.pm lib/JawnOS/Domain/Loader.pm perl/gb/app_actions.jawncode perl/gb/app_actions_generated.pl perl/gb/03_engines_and_tools.pl perl/gb/09_voice_actions_house.pl perl/gb/10_voice_actions_comms.pl perl/gb/11_voice_actions_system.pl perl/gb/12_voice_actions_errand.pl perl/gb/13_voice_actions_media.pl perl/help.pl
# covers:    The golden compile: every @gb::app_actions row and every
#            @gb::guide_tools entry is emitted as jawncode, compiled, and
#            compared with the live contract (name, effect/kind, slot/param
#            names, and the write confirmation), including each write's
#            verify clause: a plain spec and a per-parameter variant both
#            survive the round trip. This proves the language can
#            express the whole registry before it becomes the source of truth.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;

# JawnOSTest loads subroutines.pl, which loads gb.pl and the domain layer. These
# requires are the same files the app uses; when already in %INC they are a
# no-op.
require './perl/gb/03_engines_and_tools.pl';
require './perl/gb/09_voice_actions_house.pl';
require './perl/gb/10_voice_actions_comms.pl';
require './perl/gb/11_voice_actions_system.pl';
require './perl/gb/12_voice_actions_errand.pl';
require './perl/gb/13_voice_actions_media.pl';
require './perl/help.pl';

# Mirrors the controller's two lexical maps (lib/JawnOS/Controller/manager_help.pm
# around lines 578-587). A tool in neither map is terminal or meta; its kind is
# not compared, only its compilation.
my %READ = map { $_ => 1 } qw(
	records brief recall agenda note task measure history person place travel
	weather media translate translate_page translate_languages find lookup
	play_music show_place where_when inventory_query warehouse_query budget_query accounting_query market_query email_query gallery_query news_query store_query office_query music_query people_query travel_query appointments_query studio_query synth_query phone_query chat_query embedded_query folders_query network_query health_query security_query notifications_query stage_query ide_query power_query clock_query screen_context );
my %WRITE = map { $_ => 1 } qw(
	create update delete promote discard stop app page remote remind schedule
	generate undo request_tool accessibility_action );
my $tool_kind = sub {
	my ($name) = @_;
	return 'read' if $READ{$name};
	return 'write' if $WRITE{$name};
	return undef;
};

my @apps = @gb::app_actions;
my @tools = @gb::guide_tools;
ok(scalar @apps >= 150, 'the app-action registry is loaded (' . scalar(@apps) . ')');
ok(scalar @tools >= 40, 'the guide-tool registry is loaded (' . scalar(@tools) . ')');

my %contract_cache;
my $contract = sub {
	my ($app, $do) = @_;
	my $c = $contract_cache{$app} ||= help::capability_contract($app);
	my ($row) = grep {
		($_->{source} // '') eq 'app' && ($_->{do} // '') eq $do
	} @{ $c->{capabilities} || [] };
	return $row;
};
my $app_group = sub { my ($app) = @_; return subs::voice_action_group({ app => $app }); };
my $tool_group = sub { my ($name) = @_; return subs::voice_verb_group($name); };

my $golden = subs::capability_lang_golden_compile(
	\@apps, \@tools,
	tool_kind  => $tool_kind,
	contract   => $contract,
	app_group  => $app_group,
	tool_group => $tool_group,
);
ok($golden->{ok}, 'every registry entry compiles through jawncode')
	or diag explain $golden->{mismatches};

is(
	scalar @{ $golden->{capabilities} || [] },
	scalar(@apps) + scalar(@tools),
	'one compiled capability per registry entry',
);

my %ir = map { $_->{name} => $_ } @{ $golden->{capabilities} || [] };

# The contract's own view of a sample must agree with the compiled record.
foreach my $pair ( [qw(power plan)], [qw(sound set_target)], [qw(market add_item)] ) {
	my ($app, $do) = @$pair;
	my $contract = help::capability_contract($app);
	my ($row) = grep {
		($_->{source} // '') eq 'app' && ($_->{do} // '') eq $do
	} @{ $contract->{capabilities} || [] };
	ok($row, "$app/$do is in capability_contract") or next;
	my $name = $app . '_' . $do;
	my $cap = $ir{$name};
	ok($cap, "$name compiled") or next;
	is($cap->{effect}, $row->{kind}, "$name keeps its kind");
	is_deeply(
		[ sort keys %{ $cap->{slots} || {} } ],
		[ sort keys %{ $row->{params} || {} } ],
		"$name keeps its parameter names",
	);
	is(
		length($cap->{confirm} // '') ? 1 : 0,
		(($row->{kind} // '') eq 'write' ? 1 : 0),
		"$name confirms exactly when it writes",
	);
}

# A guide tool keeps its argument names and its kind.
my ($measure_row) = grep { ($_->{name} // '') eq 'measure' } @gb::guide_tools;
my $measure = $ir{'measure'};
ok($measure, 'the measure tool compiled');
is_deeply(
	[ sort keys %{ $measure->{slots} || {} } ],
	[ sort keys %{ (ref $measure_row eq 'HASH' ? $measure_row->{args} : {}) || {} } ],
	'the measure tool keeps its argument names',
);
is($measure->{effect}, 'read', 'the measure tool is a read');

# The derived contract fields and the real voice group are carried too.
my $plan = $ir{'power_plan'};
is($plan->{route}, '/manager/power/plan', 'the route is carried');
is($plan->{method}, 'post', 'the method is carried');
ok(length($plan->{returns} // ''), 'the return is carried');
is(scalar @{ $plan->{answers} || [] }, 2, 'two example answers are carried');
is($plan->{cost}, 'fast', 'the cost is carried');
is($plan->{scope}, 'local', 'the scope is carried');
is($plan->{group}, subs::voice_action_group({ app => 'power' }), 'the voice group is carried');
is($ir{'handbook_plant'}{cost}, 'model', 'a model-cost action is marked');

# A capability's declared machine kinds survive the golden compile.
is_deeply($ir{'sound_set_volume'}{applies}, [qw(computer server mobile)],
	'the volume action keeps its machine kinds');
is_deeply($ir{'music_transport'}{applies}, [qw(computer server mobile)],
	'the music transport keeps its machine kinds');
is_deeply($ir{'embedded_ota'}{applies}, [qw(computer server mobile)],
	'the board firmware push runs on the manager, not the board');
is_deeply($ir{'power_plan'}{applies}, [],
	'a capability without an applies clause carries an empty list');

# A write's read-back spec is a clause: plain, or selected by one parameter.
my $sound_verify = $ir{'sound_set_volume'}{verify};
is_deeply($sound_verify, {
	do => 'volume', field => 'volume', equals => '$volume', needs => 'volume',
	miss => 'the volume did not change',
}, 'sound/set_volume carries its plain verify clause');

my $spend_verify = $ir{'budget_record_spend'}{verify};
is_deeply($spend_verify, {
	do => 'transaction_information',
	field => 'transaction.uuid',
	equals => '$result.uuid',
	read_params => { uuid => '$result.uuid' },
	miss => 'the transaction was not recorded',
}, 'budget/record_spend reads its transaction back by the uuid the write returned');
my $tx_info = $ir{'budget_transaction_information'};
ok($tx_info, 'the budget transaction read-back capability compiled');
is($tx_info->{effect}, 'read', 'the transaction read-back is a read');
is($tx_info->{route}, '/manager/transaction/information',
	'the transaction read-back names its route');
is($tx_info->{method}, 'get', 'the transaction read-back is a GET');
like($golden->{source}, qr/\(read_param uuid "\$result\.uuid"\)/,
	'the emitted source carries the read-param clause');
my $music_verify = $ir{'music_transport'}{verify};
is($music_verify->{'by'}, 'action', 'the music transport verify names its selector');
is($music_verify->{'variants'}{'play'}{equals}, 1,
	'play verifies the player is playing');
is($music_verify->{'variants'}{'resume'}{miss}, 'the player did not resume',
	'resume keeps its own miss sentence');
is($music_verify->{'variants'}{'pause'}{equals}, 0,
	'pause verifies the player is not playing');
is($music_verify->{'variants'}{'stop'}{equals}, 0,
	'stop verifies the player is not playing');
ok(!$ir{'power_plan'}{verify}, 'a capability without a verify clause carries none');
like($golden->{source}, qr/\(verify\n/, 'the emitted source carries the verify clause');

# Every app-action row carries a speech coderef; the IR carries only its
# presence, never the code. Guide tools have none.
is(
	scalar(grep { length($_->{speech} // '') } values %ir),
	scalar(@apps),
	'every app-action row marks its speech',
);

# The five hand-written policy rows are atomic route/function capabilities, not
# composed bodies. The golden compare checks their contract fields.
my @policy = help::capability_policy();
ok(scalar @policy >= 5, 'the policy rows are loaded (' . scalar(@policy) . ')');
my $pgolden = subs::capability_lang_golden_policy(\@policy);
ok($pgolden->{ok}, 'every policy row compiles through jawncode')
	or diag explain $pgolden->{mismatches};
is(
	scalar @{ $pgolden->{capabilities} || [] },
	scalar(@policy),
	'one compiled capability per policy row',
);
my %pir = map { $_->{name} => $_ } @{ $pgolden->{capabilities} || [] };
my $remote_policy = $pir{'remote_control'};
ok($remote_policy, 'the remote-control policy compiled');
is($remote_policy->{source}, 'remote_control', 'the policy keeps its source');
is($remote_policy->{function}, 'remote_command_send', 'the function is carried');
is($remote_policy->{route}, '/manager/remote_command/send', 'the route is carried');
is($remote_policy->{permission}, 'trusted', 'the Trusted rung is carried');
is($remote_policy->{scope}, 'peer', 'the peer scope is carried');
my $page_policy = $pir{'page'};
ok($page_policy, 'the page policy compiled');
is($page_policy->{function}, 'page', 'the page function is carried');
is($page_policy->{confirm}, '1', 'the page confirm is carried as presence');
my $extract_policy = $pir{'web_measure_extract'};
ok($extract_policy, 'the web-measure extract policy compiled');
is($extract_policy->{cost}, 'batch', 'the batch cost is carried');
is($extract_policy->{effect}, 'read', 'the extract is a read');

# The emitted source round-trips through the reader: the compiler saw exactly
# one form per registry entry, not a concatenation accident.
my $read_back = subs::capability_lang_read($golden->{source});
ok($read_back->{ok}, 'the emitted source parses');
is(scalar @{ $read_back->{forms} || [] }, scalar(@apps) + scalar(@tools),
	'one define-capability form per registry entry');

done_testing();
