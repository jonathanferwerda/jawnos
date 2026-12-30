# tests-for: lib/JawnOS/Domain/GuideContract.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/MemoryIndex.pm lib/JawnOS/Controller/manager_help.pm perl/help.pl perl/jobs.pl
# covers:    the Guide's small contract: the six core verbs, six record verbs,
#           the house verbs stop and generate, and the teaching verbs alias and
#           unalias, a contract object normalized to the legacy action the
#           executor runs (including the general reminder shape, the
#           appointment lifecycle, media generation and teaching a word), a
#           plan's steps normalized recursively, the semantic/lexical/learned/
#           record candidates ranked and cached, the app list from the candidates,
#           the one-band score mapping and the lifted top-app action, the
#           typed Guide's and voice's prompt using the contract (and the legacy
#           rollback), voice-control filtering of the contract shapes, its
#           guide_confirm-off variant, the memory tick
#           staying off on a phone, and the teaching verbs asking for a missing
#           word or target.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Temp qw(tempdir);
use JawnOSTest;
use File::Slurp qw(read_file);

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require JawnOS::Domain::Loader;
require JawnOS::Domain::Guide;
require JawnOS::Domain::Semantic;
# Preload MemoryIndex so its real memory_index_query is defined before a
# candidate block localizes it; otherwise the seam wrapper's autoload
# would install the real query over the stub (job 00000889).
require JawnOS::Domain::MemoryIndex;
require JawnOS::Domain::VoiceFunnel;

my $dir = tempdir(CLEANUP => 1);

# ---------------------------------------------------------------- the verbs
{
	my $verbs = subs::guide_contract_verbs();
	is_deeply($verbs, [qw(answer ask search read act plan create update delete undo promote discard stop generate alias unalias)],
		'the contract is six core verbs, six record verbs, two house verbs and two teaching verbs');
}

# ---------------------------------------------------------------- normalization
{
	my $a = subs::guide_contract_normalize({ verb => 'answer', text => 'It is Tuesday.' });
	is($a->{'action'}, 'say', 'answer becomes say');
	is($a->{'text'}, 'It is Tuesday.', 'with its text');

	$a = subs::guide_contract_normalize({ verb => 'ask', text => 'Which Alex?' });
	is($a->{'action'}, 'ask', 'ask stays ask');

	$a = subs::guide_contract_normalize({ verb => 'search', query => 'the green tile' });
	is($a->{'action'}, 'find', 'search becomes find');
	is($a->{'query'}, 'the green tile', 'with its query');

	$a = subs::guide_contract_normalize({
		verb => 'read', app => 'budget', do => 'account_balance', params => { account => 'libro' },
	});
	is($a->{'action'}, 'app', 'a known app read becomes the app bridge');
	is($a->{'do'}, 'account_balance', 'with its do');
	is($a->{'params'}{'account'}, 'libro', 'and its params');

	$a = subs::guide_contract_normalize({ verb => 'read', kind => 'note', text => 'kitchen' });
	is($a->{'action'}, 'records', 'a record read becomes the records tool');
	is($a->{'kind'}, 'note', 'with its kind');

	$a = subs::guide_contract_normalize({
		verb => 'read', table => 'appointments', metric => 'count',
		filters => [ { column => 'app', op => '=', value => 'music' } ],
	});
	is($a->{'action'}, 'data', 'a table read becomes the data action');
	is($a->{'metric'}, 'count', 'with its metric');
	is(ref $a->{'filters'}, 'ARRAY', 'and its filters');

	$a = subs::guide_contract_normalize({
		verb => 'act', app => 'market', do => 'add_item', params => { text => 'milk' },
	});
	is($a->{'action'}, 'app', 'act becomes the app bridge');
	is($a->{'do'}, 'add_item', 'with its do');
	is($a->{'params'}{'text'}, 'milk', 'and its params');

	$a = subs::guide_contract_normalize({ verb => 'act', app => 'configure', do => 'open' });
	is($a->{'action'}, 'open_app', 'act open becomes open_app');
	is($a->{'app'}, 'configure', 'for the named app');

	$a = subs::guide_contract_normalize({ verb => 'act', app => 'music', do => 'close' });
	is($a->{'action'}, 'close_app', 'act close becomes close_app');

	$a = subs::guide_contract_normalize({
		verb => 'act', app => 'music', do => 'play_music', params => { query => 'Friends' },
	});
	is($a->{'action'}, 'play_music', 'act play_music becomes the named-media tool');
	is($a->{'query'}, 'Friends', 'with its query');

	$a = subs::guide_contract_normalize({
		verb => 'act', do => 'remind', text => 'buy milk', when => 'tomorrow at nine',
	});
	is($a->{'action'}, 'remind', 'act remind becomes the legacy remind action');
	is($a->{'text'}, 'buy milk', 'with its text');
	is($a->{'when'}, 'tomorrow at nine', 'and the when in the person\'s words');
	ok(!exists $a->{'app'}, 'a reminder needs no app');

	$a = subs::guide_contract_normalize({ verb => 'act', do => 'remind', text => 'buy milk' });
	is($a->{'action'}, 'ask', 'a reminder without a when asks for the time');
	like($a->{'text'}, qr/when/i, 'naming the missing time');

	$a = subs::guide_contract_normalize({
		verb => 'act', do => 'remind', text => 'take out the trash',
		when => 'tomorrow at nine', app => 'garbage',
	});
	is($a->{'action'}, 'remind', 'a reminder may name an app at the top level');
	is($a->{'app'}, 'garbage', 'and carries it');

	$a = subs::guide_contract_normalize({
		verb => 'act', do => 'remind', text => 'take out the trash',
		when => 'tomorrow at nine', params => { app => 'garbage' },
	});
	is($a->{'action'}, 'remind', 'a reminder may name an app in params');
	is($a->{'app'}, 'garbage', 'and carries it');

	$a = subs::guide_contract_normalize({
		verb => 'act', do => 'remind', text => 'take out the trash', when => 'tomorrow at nine',
		params => { silent => 1, kind => 'notification', machines => 'all',
			chime => 1, speak => 1, until => 'for the next 2 months' },
	});
	is($a->{'action'}, 'remind', 'a reminder carries the optional delivery fields');
	is($a->{'silent'}, 1, 'with silent');
	is($a->{'kind'}, 'notification', 'with kind');
	is($a->{'machines'}, 'all', 'with machines');
	is($a->{'chime'}, 1, 'with chime');
	is($a->{'speak'}, 1, 'with speak');
	is($a->{'until'}, 'for the next 2 months', 'with until');

	$a = subs::guide_contract_normalize({
		verb => 'act', do => 'open_url', url => 'https://facebook.com', browser => 'chromium',
	});
	is($a->{'action'}, 'open_url', 'act open_url becomes the open_url tool');
	is($a->{'url'}, 'https://facebook.com', 'with its address');
	is($a->{'browser'}, 'chromium', 'and the named browser');

	$a = subs::guide_contract_normalize({ verb => 'act', do => 'open_url' });
	is($a->{'action'}, 'ask', 'open_url without an address asks');
	like($a->{'text'}, qr/address/i, 'naming the missing address');

	$a = subs::guide_contract_normalize({ verb => 'act', do => 'open_url', browser => 'chromium' });
	is($a->{'action'}, 'open_url', 'open_url with only a browser opens the browser');
	is($a->{'browser'}, 'chromium', 'with the named browser');
	ok(!exists $a->{'url'}, 'and no address');

	$a = subs::guide_contract_normalize({ verb => 'act', do => 'browser', action => 'read' });
	is($a->{'action'}, 'browser', 'act browser read becomes the browser action');
	is($a->{'do'}, 'read', 'with do read');
	$a = subs::guide_contract_normalize({ verb => 'act', do => 'browser', action => 'click',
		target => 'b3', expect => { title_contains => 'Tubitv' } });
	is($a->{'do'}, 'click', 'browser click carries click');
	is($a->{'target'}, 'b3', 'with its control key');
	is($a->{'expect'}{'title_contains'}, 'Tubitv', 'and the expectation');
	$a = subs::guide_contract_normalize({ verb => 'act', do => 'browser', action => 'fill',
		target => 'f1', text => 'Donnie Darko' });
	is($a->{'do'}, 'fill', 'browser fill carries fill');
	is($a->{'text'}, 'Donnie Darko', 'with the text');
	$a = subs::guide_contract_normalize({ verb => 'act', do => 'browser', action => 'search',
		query => 'Donnie Darko Tubi' });
	is($a->{'do'}, 'search', 'browser search carries search');
	is($a->{'query'}, 'Donnie Darko Tubi', 'with the query');
	$a = subs::guide_contract_normalize({ verb => 'act', do => 'browser', action => 'scroll', direction => 'up' });
	is($a->{'direction'}, 'up', 'browser scroll carries its direction');
	$a = subs::guide_contract_normalize({ verb => 'act', do => 'browser', action => 'hover', target => 'b2' });
	is($a->{'do'}, 'hover', 'browser hover carries hover');
	is($a->{'target'}, 'b2', 'with its control');
	$a = subs::guide_contract_normalize({ verb => 'act', do => 'browser', action => 'select',
		target => 'f2', text => 'HD' });
	is($a->{'do'}, 'select', 'browser select carries select');
	is($a->{'text'}, 'HD', 'with the option');
	$a = subs::guide_contract_normalize({ verb => 'act', do => 'browser', action => 'key',
		key => 'Enter', mods => 'shift' });
	is($a->{'do'}, 'key', 'browser key carries key');
	is($a->{'key'}, 'enter', 'with the key name lowered');
	is($a->{'mods'}, 'shift', 'and the modifier');
	$a = subs::guide_contract_normalize({ verb => 'act', do => 'browser', action => 'key' });
	is($a->{'action'}, 'ask', 'a browser key with no key asks');
	$a = subs::guide_contract_normalize({ verb => 'act', do => 'browser', action => 'sitemap',
		site => 'tubitv.com', query => 'Coraline' });
	is($a->{'action'}, 'browser', 'browser sitemap becomes the browser action');
	is($a->{'do'}, 'sitemap', 'with do sitemap');
	is($a->{'site'}, 'tubitv.com', 'with the site domain');
	is($a->{'query'}, 'Coraline', 'and the title');
	$a = subs::guide_contract_normalize({ verb => 'act', do => 'browser', action => 'site_map',
		site => 'tubitv.com', query => 'Coraline' });
	is($a->{'do'}, 'sitemap', 'site_map aliases sitemap');
	$a = subs::guide_contract_normalize({ verb => 'act', do => 'browser', action => 'sitemap', query => 'Coraline' });
	is($a->{'action'}, 'ask', 'a sitemap lookup with no site asks');
	like($a->{'text'}, qr/Which site should I check the sitemap on/, 'asking for the site');
	$a = subs::guide_contract_normalize({ verb => 'act', do => 'browser', action => 'sitemap', site => 'tubitv.com' });
	is($a->{'action'}, 'ask', 'a sitemap lookup with no title asks');
	like($a->{'text'}, qr/What should I find in the sitemap/, 'asking for the title');
	$a = subs::guide_contract_normalize({ verb => 'act', do => 'browser', action => 'click' });
	is($a->{'action'}, 'ask', 'a browser click with no target asks');
	$a = subs::guide_contract_normalize({ verb => 'act', do => 'browser', action => 'open' });
	is($a->{'action'}, 'ask', 'a browser open with no url asks');
	$a = subs::guide_contract_normalize({ verb => 'act', do => 'browser' });
	is($a->{'action'}, 'ask', 'a browser act with no action asks');

	$a = subs::guide_contract_normalize({ verb => 'act', do => 'screen', action => 'read' });
	is($a->{'action'}, 'screen_context', 'act screen read becomes screen_context');

	$a = subs::guide_contract_normalize({ verb => 'act', do => 'screen', action => 'scroll', direction => 'down' });
	is($a->{'action'}, 'accessibility_action', 'act screen scroll becomes the screen action');
	is($a->{'do'}, 'scroll_forward', 'with scroll_forward for down');

	$a = subs::guide_contract_normalize({ verb => 'act', do => 'screen', action => 'scroll_up' });
	is($a->{'do'}, 'scroll_backward', 'scroll_up maps to scroll_backward');

	$a = subs::guide_contract_normalize({ verb => 'act', do => 'screen', action => 'click', target => 'n12' });
	is($a->{'action'}, 'accessibility_action', 'act screen click becomes the screen action');
	is($a->{'do'}, 'click', 'with click');
	is($a->{'resource_id'}, 'n12', 'and the node id as resource_id');

	$a = subs::guide_contract_normalize({ verb => 'act', do => 'screen', action => 'click' });
	is($a->{'action'}, 'ask', 'a click with no node asks');
	like($a->{'text'}, qr/which screen item/i, 'naming the missing item');

	$a = subs::guide_contract_normalize({
		verb => 'act', do => 'screen', action => 'set_text', text => 'hello', target => 'd9',
	});
	is($a->{'do'}, 'set_text', 'set_text carries its action');
	is($a->{'text'}, 'hello', 'with the text to type');
	is($a->{'resource_id'}, 'd9', 'and the optional node');

	$a = subs::guide_contract_normalize({ verb => 'act', do => 'screen', action => 'back' });
	is($a->{'do'}, 'back', 'back stays back');

	# The reminder branch leaves the other general act shapes alone.
	my @unchanged = (
		[ { verb => 'act', app => 'configure', do => 'open' }, 'open_app', 'open' ],
		[ { verb => 'act', app => 'music', do => 'close' }, 'close_app', 'close' ],
		[ { verb => 'act', app => 'music', do => 'play_music', params => { query => 'Friends' } }, 'play_music', 'play_music' ],
		[ { verb => 'act', app => 'market', do => 'add_item' }, 'app', 'the app bridge' ],
	);
	foreach my $case ( @unchanged ) {
		is(subs::guide_contract_normalize($case->[0])->{'action'}, $case->[1],
			"$case->[2] still normalizes as before");
	}
	is(subs::guide_contract_normalize({ verb => 'plan', steps => [
		{ verb => 'act', app => 'market', do => 'add_item' },
		{ verb => 'act', do => 'remind', text => 'buy it', when => 'tomorrow at nine' },
	] })->{'steps'}[1]{'action'}, 'remind', 'a plan keeps the reminder step');

	$a = subs::guide_contract_normalize({
		verb => 'plan',
		steps => [
			{ verb => 'act', app => 'market', do => 'add_item', params => { text => 'milk' } },
			{ verb => 'answer', text => 'Added.' },
		],
	});
	is($a->{'action'}, 'program', 'plan becomes a program');
	is(scalar @{ $a->{'steps'} }, 2, 'with both steps');
	is($a->{'steps'}[0]{'action'}, 'app', 'and the first step normalized');
	is($a->{'steps'}[1]{'action'}, 'say', 'and the second');

	my $multi = subs::guide_contract_normalize({
		verb => 'plan',
		steps => [
			{ verb => 'act', app => 'music', do => 'transport', params => { action => 'play' } },
			{ verb => 'act', app => 'sound', do => 'set_target', params => { volume => '30' } },
			{ verb => 'act', app => 'music', do => 'fullscreen', params => { value => '1' } },
		],
	});
	is($multi->{'action'}, 'program', 'the play/volume/fullscreen plan becomes a program');
	is(scalar @{ $multi->{'steps'} }, 3, 'with all three steps');
	is($multi->{'steps'}[0]{'app'}, 'music', 'the play step keeps music');
	is($multi->{'steps'}[0]{'do'}, 'transport', 'and its transport do');
	is($multi->{'steps'}[1]{'app'}, 'sound', 'the volume step keeps sound');
	is($multi->{'steps'}[1]{'do'}, 'set_target', 'and its set_target do');
	is($multi->{'steps'}[1]{'params'}{'volume'}, '30', 'with the level');
	is($multi->{'steps'}[2]{'do'}, 'fullscreen', 'the fullscreen step keeps its do');
	is($multi->{'steps'}[2]{'params'}{'value'}, '1', 'with the required value');

	my $legacy = { action => 'play_music', query => 'friends' };
	is_deeply(subs::guide_contract_normalize($legacy), $legacy, 'a legacy action passes through untouched');
}

# ---------------------------------------------------------------- record verbs
{
	my $a = subs::guide_contract_normalize({
		verb => 'create', app => 'meditate', title => 'evening sit',
		when => 'in 3 hours', type => 'start', duration => '20 minutes',
	});
	is($a->{'action'}, 'create', 'create stays create');
	is($a->{'app'}, 'meditate', 'with its app');
	is($a->{'title'}, 'evening sit', 'with its title');
	is($a->{'when'}, 'in 3 hours', 'with the person\'s when');
	is($a->{'type'}, 'start', 'with its type');
	is($a->{'duration'}, '20 minutes', 'with its duration');
	ok(!exists $a->{'params'}, 'and no params bag');

	$a = subs::guide_contract_normalize({
		verb => 'create', params => { app => 'meditate', when => 'in 3 hours' },
	});
	is($a->{'action'}, 'create', 'create reads params');
	is($a->{'app'}, 'meditate', 'with the app from params');
	is($a->{'when'}, 'in 3 hours', 'and the when from params');

	$a = subs::guide_contract_normalize({
		verb => 'update', app => 'email test', title => 'email test', delay => '5 minutes',
		when => 'tomorrow at nine', duration => '10 minutes', notes => 'call first',
	});
	is($a->{'action'}, 'update', 'update stays update');
	is($a->{'app'}, 'email test', 'named by app');
	is($a->{'title'}, 'email test', 'with its title');
	is($a->{'delay'}, '5 minutes', 'with its delay');
	is($a->{'when'}, 'tomorrow at nine', 'or its when');
	is($a->{'duration'}, '10 minutes', 'with its duration');
	is($a->{'notes'}, 'call first', 'with its notes');

	$a = subs::guide_contract_normalize({
		verb => 'update', params => { app => 'email test', delay => '5 minutes' },
	});
	is($a->{'action'}, 'update', 'update reads params');
	is($a->{'app'}, 'email test', 'with the app from params');
	is($a->{'delay'}, '5 minutes', 'and the delay from params');

	$a = subs::guide_contract_normalize({
		verb => 'delete', app => 'email test', title => 'email test',
		when => 'yesterday at 3:30pm', which => 'upcoming',
	});
	is($a->{'action'}, 'delete', 'delete stays delete');
	is($a->{'app'}, 'email test', 'named by app');
	is($a->{'which'}, 'upcoming', 'with which');
	is($a->{'when'}, 'yesterday at 3:30pm', 'or when');
	is($a->{'title'}, 'email test', 'and the title');

	$a = subs::guide_contract_normalize({
		verb => 'delete', params => { app => 'email test', which => 'last' },
	});
	is($a->{'action'}, 'delete', 'delete reads params');
	is($a->{'app'}, 'email test', 'with the app from params');
	is($a->{'which'}, 'last', 'and which from params');

	foreach my $v (qw(undo promote discard)) {
		$a = subs::guide_contract_normalize({ verb => $v });
		is($a->{'action'}, $v, "$v stays $v");
		is_deeply([ sort keys %{$a} ], ['action'], "$v carries no fields");
	}

	# A missing app asks; the executor and guide_resolve_target handle an
	# ambiguous name and a brand-new one, so the contract does not validate
	# further.
	foreach my $v (qw(create update delete)) {
		$a = subs::guide_contract_normalize({ verb => $v, title => 'something' });
		is($a->{'action'}, 'ask', "$v without an app asks");
		is($a->{'text'}, 'Which appointment?', 'with the short question');
	}
	$a = subs::guide_contract_normalize({ verb => 'create', app => 'a brand new app', when => 'tomorrow' });
	is($a->{'action'}, 'create', 'create accepts a brand-new app name');
	is($a->{'app'}, 'a brand new app', 'and carries it');

	# The design exists because act + do already owns "delete".
	$a = subs::guide_contract_normalize({ verb => 'act', app => 'notes', do => 'delete' });
	is($a->{'action'}, 'app', 'an act do delete stays an app action');
	is($a->{'app'}, 'notes', 'with the app');
	is($a->{'do'}, 'delete', 'and the do');
}

# ---------------------------------------------------------------- house verbs
{
	my $a = subs::guide_contract_normalize({
		verb => 'stop', app => 'email test', when => 'in 10 minutes', title => 'email test',
	});
	is($a->{'action'}, 'stop', 'stop stays stop');
	is($a->{'app'}, 'email test', 'with the app it stops');
	is($a->{'when'}, 'in 10 minutes', 'with the optional when');
	is($a->{'title'}, 'email test', 'and the optional title');
	ok(!exists $a->{'params'}, 'and no params bag');

	$a = subs::guide_contract_normalize({
		verb => 'stop', params => { app => 'email test', when => 'at 5pm' },
	});
	is($a->{'action'}, 'stop', 'stop reads params');
	is($a->{'app'}, 'email test', 'with the app from params');
	is($a->{'when'}, 'at 5pm', 'and the when from params');

	$a = subs::guide_contract_normalize({ verb => 'stop' });
	is($a->{'action'}, 'ask', 'stop without an app asks');
	is($a->{'text'}, 'Which app?', 'with the short question');

	$a = subs::guide_contract_normalize({
		verb => 'generate', kind => 'image', prompt => 'a red barn at dawn',
		app => 'kitchen renovation',
	});
	is($a->{'action'}, 'generate', 'generate stays generate');
	is($a->{'kind'}, 'image', 'with its kind');
	is($a->{'prompt'}, 'a red barn at dawn', 'with its self-contained prompt');
	is($a->{'app'}, 'kitchen renovation', 'and the optional appointment it belongs to');
	ok(!exists $a->{'params'}, 'with no params bag');

	$a = subs::guide_contract_normalize({
		verb => 'generate', params => { kind => 'Audio', prompt => 'rain on a tin roof' },
	});
	is($a->{'action'}, 'generate', 'generate reads params');
	is($a->{'kind'}, 'audio', 'lower-cases its kind');
	is($a->{'prompt'}, 'rain on a tin roof', 'with the prompt from params');
	ok(!exists $a->{'app'}, 'app stays optional');

	$a = subs::guide_contract_normalize({ verb => 'generate', prompt => 'a red barn' });
	is($a->{'action'}, 'ask', 'generate without a kind asks');
	like($a->{'text'}, qr/image, a sound or a video/, 'naming the three kinds');

	$a = subs::guide_contract_normalize({ verb => 'generate', kind => 'image' });
	is($a->{'action'}, 'ask', 'generate without a prompt asks');
	is($a->{'text'}, 'What should I make?', 'what to make');

	# Neither house verb is staged: the executor runs them at once.
	$a = subs::guide_contract_normalize({ verb => 'stop', app => 'email test' });
	ok(!exists $a->{'pending'} && !exists $a->{'staged'}, 'stop carries no staging fields');
}

# ---------------------------------------------------------------- teaching verbs
{
	my $a = subs::guide_contract_normalize({ verb => 'alias', alias => 'Zzz', target => 'sleep' });
	is($a->{'action'}, 'alias', 'alias stays alias');
	is($a->{'alias'}, 'Zzz', 'with the word exactly as the person said it');
	is($a->{'target'}, 'sleep', 'and the thing it names');
	is_deeply([ sort keys %{$a} ], [qw(action alias target)], 'and exactly the action and the two fields the controller reads');

	$a = subs::guide_contract_normalize({
		verb => 'alias', params => { alias => 'zzz', target => 'the test lamp' },
	});
	is($a->{'action'}, 'alias', 'alias reads params');
	is($a->{'alias'}, 'zzz', 'with the word from params');
	is($a->{'target'}, 'the test lamp', 'and the target from params');

	$a = subs::guide_contract_normalize({ verb => 'unalias', alias => 'zzz' });
	is($a->{'action'}, 'unalias', 'unalias stays unalias');
	is($a->{'alias'}, 'zzz', 'with the word to forget');
	is_deeply([ sort keys %{$a} ], [qw(action alias)], 'and only the action and its word');

	# One missing value asks for that value; the contract never invents the word
	# or the target. An ambiguous target is asked about downstream, never here.
	$a = subs::guide_contract_normalize({ verb => 'alias', target => 'sleep' });
	is($a->{'action'}, 'ask', 'alias without a word asks');
	is($a->{'text'}, 'What should I call it?', 'with one short question');
	$a = subs::guide_contract_normalize({ verb => 'alias', alias => 'zzz' });
	is($a->{'action'}, 'ask', 'alias without a target asks');
	is($a->{'text'}, 'What does "zzz" mean?', 'naming the word and never guessing the target');
	$a = subs::guide_contract_normalize({ verb => 'unalias' });
	is($a->{'action'}, 'ask', 'unalias without a word asks');
	is($a->{'text'}, 'Which word should I forget?', 'which word to forget');

	# Teaching a word is a machine-local write answered in words, not a staged
	# appointment change.
	$a = subs::guide_contract_normalize({ verb => 'alias', alias => 'zzz', target => 'sleep' });
	ok(!exists $a->{'pending'} && !exists $a->{'staged'}, 'alias carries no staging fields');
	$a = subs::guide_contract_normalize({ verb => 'unalias', alias => 'zzz' });
	ok(!exists $a->{'pending'} && !exists $a->{'staged'}, 'unalias carries no staging fields');
}

# ---------------------------------------------------------------- candidates
{
	no warnings 'redefine';
	local *subs::voice_funnel_scope = sub { return {
		ok => 1, app => 'music', action => 'play', score => 0.91, why => 'lexical' } };
	local *subs::semantic_query = sub { return { ok => 1, matches => [
		{ app => 'budget', action => 'record_spend', score => 0.88, kind => 'action' },
		{ app => 'music', action => '', score => 0.71, kind => 'topic' },
	] } };
	local *subs::guide_turn_action_fast = sub { return { action => 'money', score => 0.75 } };
	local *subs::memory_index_path = sub { return "$dir/candidates.db" };
	local *subs::memory_index_query = sub { return { ok => 1, matches => [
		{ app => 'notes', source => 'note', uuid => 'n1', title => 'Kitchen tile', when => 'December 01, 2026', score => 0.80 },
	] } };
	open(my $fh, '>', "$dir/candidates.db") or die $!;
	close $fh;

	my $route = subs::guide_contract_candidates('when did I last decide the kitchen tile', { limit => 6 });
	ok($route->{'ok'}, 'the resolver finds candidates');
	my @kind = map { $_->{'kind'} } @{ $route->{'candidates'} };
	ok(grep({ $_ eq 'lexical' } @kind), 'the lexical scope is a candidate');
	ok(grep({ $_ eq 'action' } @kind), 'the semantic action is a candidate');
	ok(grep({ $_ eq 'learned' } @kind), 'the learned verb is a candidate');
	ok(grep({ $_ eq 'record' } @kind), 'the record-memory hit is a candidate');
	my ($record) = grep { ($_->{'kind'} // '') eq 'record' } @{ $route->{'candidates'} };
	is($record->{'record_kind'} // '', 'note', 'a note record candidate carries its read kind');
	is($record->{'source'} // '', 'note', 'and the index source');
	is($record->{'title'} // '', 'Kitchen tile', 'with the record title');

	{
		local *subs::memory_index_query = sub { return { ok => 1, matches => [
			{ app => 'health', source => 'appointment', uuid => 'a1', title => 'Clinic visit', when => 'December 02, 2026', score => 0.93 },
		] } };
		my $appt = subs::guide_contract_candidates('when is my next appointment with the test clinic', { limit => 3 });
		my ($rec) = grep { ($_->{'kind'} // '') eq 'record' } @{ $appt->{'candidates'} };
		is($rec->{'record_kind'} // '', 'appointment', 'an appointment record candidate reads as an appointment');
	}

	my $again = subs::guide_contract_candidates('when did I last decide the kitchen tile', { limit => 6 });
	is(scalar @{ $again->{'candidates'} }, scalar @{ $route->{'candidates'} }, 'a repeat question is cached');

	my $apps = subs::guide_contract_candidate_apps($route->{'candidates'}, 3);
	ok(ref $apps eq 'ARRAY' && @{$apps}, 'the candidate apps are listed');
	ok(!grep({ $_ eq 'notes' } @{$apps}), 'a record is not offered as an app');

	my $no_memory = subs::guide_contract_candidates('when did I last decide the kitchen tile', {
		limit => 6, memory => 0,
	});
	ok(!grep({ ($_->{'kind'} // '') eq 'record' } @{ $no_memory->{'candidates'} }),
		'the memory candidates can be turned off');
}

# ---------------------------------------------------------------- candidates via the seam
{
	# Job 00000889: the resolver reads the semantic and memory indexes through
	# the retrieval seam wrappers, not the raw queries. Stubbing only the
	# wrappers must be enough to offer both an action and a record.
	no warnings 'redefine';
	local *subs::voice_funnel_scope = sub { return { ok => 0 } };
	local *subs::semantic_index_retrieve = sub { return { ok => 1, pointers => [
		{ app => 'budget', action => 'record_spend', action_kind => 'write', score => 0.88, kind => 'action' },
	] } };
	local *subs::guide_turn_action_fast = sub { return undef };
	local *subs::memory_index_path = sub { return "$dir/candidates.db" };
	local *subs::memory_index_retrieve = sub { return { ok => 1, pointers => [
		{ app => 'notes', source => 'note', uuid => 'n9', title => 'Seam tile', when => 'December 03, 2026', score => 0.80 },
	] } };
	my $seam = subs::guide_contract_candidates('when did I last decide the seam tile', { limit => 6 });
	ok($seam->{'ok'}, 'the resolver finds seam candidates');
	my ($action) = grep { ($_->{'kind'} // '') eq 'action' } @{ $seam->{'candidates'} };
	is($action->{'do'} // '', 'record_spend', 'the seam action pointer is offered');
	is($action->{'action_kind'} // '', 'write', 'with its action kind through the seam');
	my ($record) = grep { ($_->{'kind'} // '') eq 'record' } @{ $seam->{'candidates'} };
	is($record->{'uuid'} // '', 'n9', 'the seam memory pointer is offered as a record');
}

# ---------------------------------------------------------------- the score band
{
	no warnings 'redefine';
	# The lexical matcher counts words (tens); the semantic index returns a cosine
	# (0-1). Before the band they shared one sort, so the bare lexical app led even
	# when the app's own runnable action was the better hint.
	local *subs::voice_funnel_scope = sub { return {
		ok => 1, app => 'music', score => 99, why => 'match' } };
	local *subs::semantic_query = sub { return { ok => 1, matches => [
		{ app => 'music', action => 'transport', score => 0.62, kind => 'action' },
		{ app => 'budget', action => '', score => 0.50, kind => 'topic' },
	] } };
	local *subs::guide_turn_action_fast = sub { return undef };
	local *subs::memory_index_path = sub { return '' };
	my $band = subs::guide_contract_candidates('the test hall plays the next track', { memory => 0, limit => 4 });
	my @c = @{ $band->{'candidates'} };
	is($c[0]{'kind'}, 'action', "the top app's action leads the list");
	is($c[0]{'app'}, 'music', 'for the app the words named');
	is($c[0]{'do'}, 'transport', 'and names the runnable action');
	is(sprintf('%.2f', $c[0]{'score'}), '0.89', 'lifted just above the bare app hint');
	is($c[1]{'kind'}, 'lexical', 'the bare app hint stays beside it');
	is(sprintf('%.2f', $c[1]{'score'}), '0.88', 'and a crude word match is capped into the band');
	cmp_ok($band->{'confidence'}, '>', 0.3, 'confidence compares the subjects, not the hint order');
}

{
	no warnings 'redefine';
	# The learned score is a sum over recent turns, so it is unbounded and must
	# saturate rather than divide linearly into the band.
	local *subs::voice_funnel_scope = sub { return { ok => 0 } };
	local *subs::semantic_query = sub { return { ok => 0 } };
	local *subs::guide_turn_action_fast = sub { return { action => 'money', score => 8.904 } };
	local *subs::memory_index_path = sub { return '' };
	my $learn = subs::guide_contract_candidates('a learned verb score test', { memory => 0, limit => 2 });
	my ($c) = @{ $learn->{'candidates'} };
	is($c->{'kind'}, 'learned', 'the learned verb is the only candidate');
	cmp_ok($c->{'score'}, '<=', 0.88, 'its unbounded sum saturates into the band');
}

# ---------------------------------------------------------------- the setting
{
	no warnings 'redefine';
	local *subs::setting_grabber = sub { return 'off' };
	is(subs::guide_contract_enabled('guide'), 0, 'an explicit off disables the typed Guide');
	local *subs::setting_grabber = sub { return 'on' };
	is(subs::guide_contract_enabled('voice'), 1, 'an explicit on enables any surface');
	local *subs::setting_grabber = sub { return undef };
	is(subs::guide_contract_enabled('guide'), 1, 'the typed Guide is on by default');
	is(subs::guide_contract_enabled('associate'), 1, 'and so is its window associate');
	is(subs::guide_contract_enabled('voice'), 1, 'the voice now uses the contract by default');
}

# ---------------------------------------------------------------- the prompt
{
	no warnings 'redefine';
	local *help::learned_tool_lines = sub { return '' };
	local *help::prompt_rules = sub { return '' };
	local *subs::setting_grabber = sub { return undef };
	local *subs::guide_contract_candidates = sub { return { ok => 1, candidates => [
		{ kind => 'action', app => 'music', do => 'transport', score => 0.9, why => 'semantic-action' },
	] } };

	my $prompt = help::guide_contract_prompt('guide', 'music', 'principal', 'pause the music', 0);
	like($prompt, qr/Choose one verb: answer, ask, search, read, act, plan, create, update, delete, undo, promote, discard, stop, generate, alias, unalias/,
		'the prompt names the sixteen verbs');
	like($prompt, qr/\{"verb":"search"/, 'and the search shape');
	like($prompt, qr/\{"verb":"act"/, 'and the act shape');
	like($prompt, qr/\{"verb":"act","app":"<app>","do":"open"\}/,
		'the open shape is a placeholder, never a literal app to copy');
	like($prompt, qr/\{"verb":"act","app":"<app>","do":"close"\}/,
		'and the close shape is a placeholder too');
	like($prompt, qr/\{"verb":"act","do":"browser","action":"read"\}/,
		'the browser read shape is offered');
	like($prompt, qr/\{"verb":"act","do":"browser","action":"click","target":"b3"\}/,
		'and the browser action shape');
	like($prompt, qr/For the JawnOS browser use act with do "browser"/,
		'with the browser rule');
	unlike($prompt, qr/"app":"configure","do":"open"/,
		'so open music cannot copy configure from the example');
	like($prompt, qr/for open and close the app is the app the person named/,
		'and the act rule says the app comes from their words');
	like($prompt, qr/\{"verb":"create","app":"meditate"/, 'and the create shape');
	like($prompt, qr/\{"verb":"update","app":"email test","delay":"5 minutes"\}/, 'and the update shape');
	like($prompt, qr/\{"verb":"delete","app":"email test","which":"upcoming"\}/, 'and the delete shape');
	like($prompt, qr/\{"verb":"undo"\}/, 'and the undo shape');
	like($prompt, qr/\{"verb":"promote"\}/, 'and the promote shape');
	like($prompt, qr/\{"verb":"discard"\}/, 'and the discard shape');
	like($prompt, qr/\{"verb":"stop","app":"email test","when":"in 10 minutes"\}/, 'and the stop shape');
	like($prompt, qr/\{"verb":"generate","kind":"image","prompt":"a red barn at dawn","app":"kitchen renovation"\}/,
		'and the generate shape');
	like($prompt, qr/\{"verb":"alias","alias":"zzz","target":"sleep"\}/, 'and the alias shape');
	like($prompt, qr/\{"verb":"unalias","alias":"zzz"\}/, 'and the unalias shape');
	like($prompt, qr/Use alias to remember a word/, 'alias teaches a word');
	like($prompt, qr/ambiguous target is asked about, never guessed/, 'and never guesses the target');
	like($prompt, qr/It acts at once and is not staged/, 'stop is described as not staged');
	like($prompt, qr/kind is image, audio or video/, 'generate names the three media kinds');
	like($prompt, qr/notes\/delete/, 'and names the app-action collision');
	like($prompt, qr/Example plan shape \(one sentence, three things, in the order said - this is a shape, never copy or repeat it in your reply\)/,
		'and the plan example, labelled a shape never to repeat');
	like($prompt, qr/"volume","value":0.3/, 'with the level the person said');
	like($prompt, qr/CANDIDATES from the house/, 'and the candidate block');
	like($prompt, qr/music\/transport/, 'naming the semantic candidate');
	like($prompt, qr/Use search only to find/, 'the search rule finds, it does not read a record');
	like($prompt, qr/A question about a record[^\n]*is read with kind, never search/,
		'a question about a record is read with kind');
	like($prompt, qr/appointment, note, person, place, measure or evaluation/,
		'and the prompt names every record kind');
	like($prompt, qr/Use ask only when/, 'a clarifying question is ask');
	like($prompt, qr/name an app only when it appears in the candidate list/,
		'and a which-app question does not guess');
	like($prompt, qr/FALLBACK VERBS/, 'the contract prompt carries the escalation fallback block');
	like($prompt, qr/"action":"capabilities"/, 'offering the capability lookup');
	like($prompt, qr/"action":"consult_coding"/, 'the read-only Coding agent consult');
	like($prompt, qr/"action":"request_tool"/, 'and the missing-ability request');
	like($prompt, qr/capabilities is a lookup for choosing an action, never the answer/,
		'and says the lookup is never the answer');
	like($prompt, qr/use consult_coding to ask the Coding agent/,
		'and routes an unknown value, route or control to the Coding agent');
	like($prompt, qr/Only after they agree, use request_tool/,
		'and waits for agreement before requesting an ability');

	# The prompt asks the record index too, and a matched record is offered as a
	# read by the kind the index found, never as a bare app.
	my $mem_seen;
	my $record_prompt;
	{
		local *subs::guide_contract_candidates = sub {
			my ($text, $opts) = @_;
			$mem_seen = ref $opts eq 'HASH' ? $opts->{'memory'} : undef;
			return { ok => 1, candidates => [ {
				kind => 'record', app => 'notes', do => '',
				record_kind => 'note', source => 'note',
				title => 'Kitchen tile', when => 'December 01, 2026',
				score => 0.8, why => 'memory',
			} ] };
		};
		$record_prompt = help::guide_contract_prompt('guide', '', 'principal',
			'what did we decide about the kitchen tile', 0);
	}
	is($mem_seen, 1, 'the prompt asks the candidate resolver for records');
	like($record_prompt, qr/read kind=note "Kitchen tile" \(December 01, 2026\) \(memory\)/,
		'a matched record is offered as a read by its kind');
	unlike($record_prompt, qr/notes\s+\(memory\)/, 'and never as a bare app');

	{
		local *subs::setting_grabber = sub { return 'off' };
		my $auto = help::guide_contract_prompt('guide', 'music', 'principal', '', 0);
		like($auto, qr/save it at once/, 'guide_confirm off says create saves at once');
		like($auto, qr/The Confirmation Requirement is off/, 'and says the requirement is off');
		like($auto, qr/stages a proposal/, 'and keeps delete staged under its own tick');
		unlike($auto, qr/\{"verb":"promote"\}/, 'and does not offer promote');
		unlike($auto, qr/\{"verb":"discard"\}/, 'and does not offer discard');
		unlike($auto, qr/Choose one verb: [^\n]*promote/, 'nor name them in the header');
		like($auto, qr/Choose one verb: [^\n]*stop, generate, alias, unalias/, 'but the header still names stop, generate, alias and unalias');
	}

	my $typed = help::actions_prompt(undef, 0, 'pause the music', undef, 'guide', 'music', 'principal', '', 1);
	like($typed, qr/\{"verb":"answer"/, 'the typed Guide uses the contract');
	my $lines = help::guide_contract_action_lines('market');
	like($lines, qr/"add_item" \(act\)/, 'the contract action block names act for a write');
	like($lines, qr/required: text/, 'and marks the required slot');
	my $legacy_lines = help::app_action_lines('market');
	like($legacy_lines, qr/"add_item" \(write\)/, 'the old block still names write');
	my $system = '';
	help::append_action_lines(\$system, ['market'], { contract => 1 });
	like($system, qr/"add_item" \(act\)/, 'the turned-on block is contract-shaped');
	unlike($system, qr/TIER 3 - OPERATOR CONTRACT/, 'and does not append the old tier-3 contract');
	my $voice = help::actions_prompt(undef, 0, 'pause the music', undef, 'voice', 'music', 'principal', '', 1);
	like($voice, qr/\{"verb":"answer"/, 'the voice uses the contract by default');
	unlike($voice, qr/\{"action":"say"/, 'and not the legacy shape');
	my $voice_old = help::actions_prompt(undef, 0, 'pause the music', undef, 'voice', 'music', 'principal', '', 0);
	like($voice_old, qr/\{"action":"say"/, 'the rollback keeps the legacy list');
	unlike($voice_old, qr/\{"verb":"answer"/, 'and does not get the contract');
	my $voice_scoped = help::actions_prompt(
		{ map { $_ => 1 } qw(say ask find app records) },
		0, 'pause the music', 1, 'voice', 'music', 'principal', '', 1);
	like($voice_scoped, qr/\{"verb":"answer"/, 'a filtered voice contract still offers the read/answer core');
	unlike($voice_scoped, qr/\{"verb":"stop"/, 'and omits a verb the device cannot run');
	unlike($voice_scoped, qr/\{"verb":"generate"/, 'nor generation');
	unlike($voice_scoped, qr/\{"verb":"create"/, 'nor a record write');
	unlike($voice_scoped, qr/\{"verb":"read","table"/, 'nor a data read the device does not allow');
	like($voice_scoped, qr/\{"verb":"read","kind"/, 'while a record read is still offered');
	unlike($voice_scoped, qr/FALLBACK VERBS/, 'nor a fallback verb the device cannot run');
	my $voice_legacy = help::actions_prompt(
		{ map { $_ => 1 } qw(say ask find app records remote schedule translate show_place open_gallery capabilities forget_rule close_windows) },
		0, 'tell the table to play', 1, 'voice', '', 'full', '', 1);
	like($voice_legacy, qr/VOICE LEGACY VERBS/, 'a voice contract prompt carries the small legacy block');
	like($voice_legacy, qr/"action":"remote"/, 'naming remote control');
	like($voice_legacy, qr/"action":"show_place"/, 'naming show_place');
	like($voice_legacy, qr/"action":"forget_rule"/, 'naming forget_rule');
	like($voice_legacy, qr/"action":"close_windows"/, 'naming close_windows');
	like($voice_legacy, qr/FALLBACK VERBS/, 'the capability lookup is in the shared fallback block');
	unlike($voice_legacy, qr/"action":"consult_coding"/, 'and the consult stays out when the device does not offer it');
	unlike($voice_legacy, qr/"action":"generate"/, 'but not a legacy verb the device cannot run');
	my $voice_fallback = help::actions_prompt(
		{ map { $_ => 1 } qw(say ask capabilities consult_coding request_tool) },
		0, 'do the unknown thing', 1, 'voice', '', 'full', '', 1);
	like($voice_fallback, qr/FALLBACK VERBS/, 'a device that offers the fallbacks gets the block');
	like($voice_fallback, qr/"action":"consult_coding"/, 'including the Coding agent consult');
	like($voice_fallback, qr/"action":"request_tool"/, 'and the ability request');
	my $voice_nolegacy = help::actions_prompt({ say => 1, ask => 1 }, 0, '', 1, 'voice', '', 'full', '', 1);
	unlike($voice_nolegacy, qr/VOICE LEGACY VERBS/, 'no legacy block appears when the device offers none of them');
}

# ---------------------------------------------------------------- the tick guard
{
	no warnings 'redefine';
	local *subs::setting_grabber = sub { return undef };
	local *subs::device_setter = sub { return 'server' };
	is(subs::memory_index_enabled(), 1, 'a server builds the memory index');
	local *subs::device_setter = sub { return 'computer' };
	is(subs::memory_index_enabled(), 1, 'and so does a computer');
	local *subs::device_setter = sub { return 'mobile' };
	is(subs::memory_index_enabled(), 0, 'a phone does not');
	local *subs::setting_grabber = sub { return 'on' };
	is(subs::memory_index_enabled(), 1, 'an explicit on overrides the device');
}

# A page-agent turn must not mix the old prompt with the contract action block.
{
	my $ctl = read_file("$FindBin::Bin/../lib/JawnOS/Controller/manager_help.pm");
	like($ctl, qr/\$contract = 0 if \$page_available;/, 'a page turn turns the contract off');
	like($ctl, qr/contract => \$contract/, 'and the action block follows the same flag');
}

done_testing();
