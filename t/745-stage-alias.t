# tests-for: lib/JawnOS/Stage/Alias.pm lib/JawnOS/Controller/manager_stage.pm
# covers:    The scene alias/referent index: the deterministic index built from
#            stage_scene_list, exact name and room matching, a scene's explicit
#            aliases, room-only and word matching ("watch tv", "the kitchen"),
#            a short substring, no match, room narrowing, and the run action
#            resolving the alias to the scene hash before the runner.

use strict;
use warnings;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;
use JawnOS::Stage::Store ();
use JawnOS::Stage::Alias ();
use JawnOS::Stage::Runner ();

my $root = root();

subs::preload($_) for qw(
	ui format_name unformat_name setting_grabber setting_setter rightNow
	signatorial_designer access_app_for_path sound_house_level
);

require 'JawnOS/Routes.pm';
require 'JawnOS/Controller/manager_stage.pm';

# Save the two scenes the examples use, so the test does not depend on what the
# live snapshot happened to hold. The store merges into the seed when no row is
# present, so party and the other samples stay as they are.
JawnOS::Stage::Store::stage_scene_save({
	name    => 'watch_movie',
	room    => 'living room',
	mode    => 'movie',
	steps   => [],
	aliases => [ 'watch tv', 'television' ],
});
JawnOS::Stage::Store::stage_scene_save({
	name  => 'music_in_the_kitchen',
	room  => 'kitchen',
	mode  => 'music',
	steps => [],
});

# ---------------------------------------------------------------- the index
my $index = JawnOS::Stage::Alias::stage_scene_alias_list();
ok(ref $index eq 'ARRAY' && @{ $index }, 'the alias index lists stored scenes');
my ($watch) = grep { ($_->{'name'} // '') eq 'watch_movie' } @{ $index };
ok($watch, 'watch_movie is indexed');
is($watch ? $watch->{'room'} : undef, 'living_room', 'with its room key');
is_deeply($watch ? $watch->{'aliases'} : [], [ 'watch_tv', 'television' ],
	'and its aliases in the house spelling');
ok($watch && ref $watch->{'scene'} eq 'HASH', 'the entry carries the scene hash');
is($watch ? $watch->{'scene'}{'name'} : undef, 'watch_movie', 'which is the stored scene');

my $again = JawnOS::Stage::Alias::stage_scene_alias_list();
is_deeply(
	[ map { $_->{'name'} } @{ $again } ],
	[ map { $_->{'name'} } @{ $index } ],
	'the index is deterministic',
);

# --------------------------------------------------------------- exact name
{
	my $match = JawnOS::Stage::Alias::stage_scene_resolve('watch_movie', 'living room');
	ok($match, 'a stored name resolves');
	is($match->{'reason'}, 'exact', 'by exact match');
	is($match->{'scene'}{'name'}, 'watch_movie', 'to the named scene');
	is($match->{'scene'}{'room'}, 'living room', 'in the given room');
}
{
	my $match = JawnOS::Stage::Alias::stage_scene_resolve('Watch Movie');
	ok($match, 'the name a person reads resolves');
	is($match->{'reason'}, 'exact', 'by exact match after normalization');
}
{
	my $match = JawnOS::Stage::Alias::stage_scene_resolve('watch_movie', 'the living room');
	ok($match, 'the room matches with "the"');
	is($match->{'reason'}, 'exact', 'still by exact match');
}

# -------------------------------------------------------------- explicit alias
{
	my $match = JawnOS::Stage::Alias::stage_scene_resolve('Watch TV');
	ok($match, 'a scene alias resolves');
	is($match->{'reason'}, 'alias', 'by the explicit alias');
	is($match->{'scene'}{'name'}, 'watch_movie', 'to the aliasing scene');
}
{
	my $match = JawnOS::Stage::Alias::stage_scene_resolve('television', 'living room');
	ok($match, 'an alias in a room resolves');
	is($match->{'reason'}, 'alias', 'by alias');
	is($match->{'scene'}{'name'}, 'watch_movie', 'to the same scene');
}

# ------------------------------------------------------------ words and rooms
{
	my $match = JawnOS::Stage::Alias::stage_scene_resolve('the kitchen');
	ok($match, 'a room name reaches a scene');
	is($match->{'reason'}, 'words', 'by its words');
	is($match->{'scene'}{'name'}, 'music_in_the_kitchen', 'the kitchen scene');
}
{
	my $match = JawnOS::Stage::Alias::stage_scene_resolve('', 'kitchen');
	ok($match, 'a room alone reaches a scene');
	is($match->{'reason'}, 'words', 'by the room word');
	is($match->{'scene'}{'name'}, 'music_in_the_kitchen', 'the kitchen scene');
}
{
	# "watch tv" also reaches watch_movie through its words when the alias has
	# not been saved; use a different living-room scene to prove the word path.
	JawnOS::Stage::Store::stage_scene_save({
		name => 'watch_film', room => 'study', mode => 'movie', steps => [],
	});
	my $match = JawnOS::Stage::Alias::stage_scene_resolve('watch something');
	ok($match, 'a partial phrase with a scene word resolves');
	is($match->{'reason'}, 'words', 'by words');
	is($match->{'scene'}{'name'}, 'watch_movie', 'to the first matching scene by stored order');
}

# ---------------------------------------------------------------- substring
{
	JawnOS::Stage::Store::stage_scene_save({
		name => 'zebra_alias_probe', room => 'den', mode => 'movie', steps => [],
	});
	my $match = JawnOS::Stage::Alias::stage_scene_resolve('zebr');
	ok($match, 'a short fragment resolves');
	is($match->{'reason'}, 'substring', 'by a substring of the scene name');
	is($match->{'scene'}{'name'}, 'zebra_alias_probe', 'to the probe scene');
}

# ------------------------------------------------------------- no match/room
ok(!JawnOS::Stage::Alias::stage_scene_resolve('flibbertigibbet'),
	'an unknown name does not invent a scene');
ok(!JawnOS::Stage::Alias::stage_scene_resolve('watch_movie', 'kitchen'),
	'a scene name in the wrong room does not match');
ok(!JawnOS::Stage::Alias::stage_scene_resolve('party', 'kitchen'),
	'a scene in another room does not match');

# ------------------------------------------------------------- the run action
{
	package FakeStageAliasC;
	sub new {
		my ($class, $params) = @_;
		return bless { params => { %{ $params || {} } }, json => undef }, $class;
	}
	sub param { my ($self, $name) = @_; return $self->{'params'}{$name}; }
	sub render {
		my ($self, %args) = @_;
		$self->{'json'} = $args{'json'};
		return $self;
	}
}
package main;

{
	my $captured;
	local *JawnOS::Stage::Runner::stage_run_scene = sub {
		my ($c, $scene, $opts) = @_;
		$captured = { scene => $scene, opts => $opts };
		return { ok => 1, scene => ref $scene ? $scene->{'name'} : $scene, steps => [] };
	};
	my $c = FakeStageAliasC->new({ scene => 'watch tv', room => 'living room' });
	Manager::action_53101($c);
	ok($captured && ref $captured->{'scene'} eq 'HASH',
		'the run action resolves the alias to the scene hash');
	is($captured ? $captured->{'scene'}{'name'} : undef, 'watch_movie',
		'to the stored scene');
	is($captured ? $captured->{'scene'}{'room'} : undef, 'living room',
		'with the stored room');
	is($c->{'json'}{'ok'}, 1, 'the run answers ok');
	is($c->{'json'}{'alias'}{'reason'}, 'alias', 'and says how the name matched');
	is($c->{'json'}{'alias'}{'name'}, 'watch_movie', 'naming the scene');
}

{
	my $captured;
	local *JawnOS::Stage::Runner::stage_run_scene = sub {
		my ($c, $scene, $opts) = @_;
		$captured = $scene;
		return { ok => 0, scene => "$scene", steps => [] };
	};
	my $c = FakeStageAliasC->new({ scene => 'flibbertigibbet' });
	Manager::action_53101($c);
	ok($captured && !ref $captured, 'an unmatched name is passed through unchanged');
	is($captured, 'flibbertigibbet', 'the original name reaches the runner');
	ok(!exists $c->{'json'}{'alias'}, 'and no alias note is invented');
}

{
	my $captured;
	local *JawnOS::Stage::Runner::stage_run_scene = sub {
		my ($c, $scene, $opts) = @_;
		$captured = $scene;
		return { ok => 1, scene => ref $scene ? $scene->{'name'} : $scene, steps => [] };
	};
	my $c = FakeStageAliasC->new({ scene => 'watch_movie', room => 'living room' });
	Manager::action_53101($c);
	ok($captured && ref $captured eq 'HASH', 'an exact name is also passed as the scene');
	is($captured ? $captured->{'name'} : undef, 'watch_movie', 'the stored scene');
	ok(!exists $c->{'json'}{'alias'}, 'an exact match carries no alias note');
}

done_testing();
