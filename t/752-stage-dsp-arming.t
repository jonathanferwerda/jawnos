# tests-for: lib/JawnOS/Stage/Dsp.pm perl/Music/04_music_websockets.pl
# covers:    The per-machine pending plan a Stage recall leaves for the next
#            Music/Studio transport: a plan written under one machine, read back
#            only for that machine, a malformed row ignored, and the pure master
#            merge (missing inserts added, same `name` overridden, Music's other
#            EQ/normalization controls kept). The Music route is checked
#            statically because loading perl/Music/04_music_websockets.pl needs
#            the running Manager app; the merge itself is tested directly.

use strict;
use warnings;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);

use JawnOSTest;
use JawnOS::Stage::Dsp ();

my $root = root();

subs::preload($_) for qw(
	ui format_name unformat_name setting_grabber setting_setter rightNow
	signatorial_designer db_query db_delete random_string_creator tombstone_writer
);

local *subs::signatorial_designer = sub { return 'stage-dsp-arming-machine' };

sub control_value {
	my ($controls, $name) = @_;
	for my $control ( @{ $controls || [] } ) {
		return $control->{'value'} if ($control->{'name'} // '') eq $name;
	}
	return undef;
}

sub control_names {
	my ($controls) = @_;
	return [ map { $_->{'name'} } @{ $controls || [] } ];
}

# ------------------------------------------------------- pending plan per machine
{
	my $dialogue = JawnOS::Stage::Dsp::stage_mode_dsp({
		mode   => 'dialogue',
		values => { center => 4, drc => 'compressed' },
	});
	my $saved = JawnOS::Stage::Dsp::stage_dsp_remember($dialogue, {});
	ok($saved->{'ok'}, 'a plan is remembered for this machine');
	is($saved->{'machine'}, 'stage-dsp-arming-machine', 'the row names this machine');
	is($saved->{'mode'}, 'dialogue', 'the mode is kept');

	my $pending = JawnOS::Stage::Dsp::stage_dsp_pending({});
	ok($pending, 'the plan reads back');
	is($pending->{'mode'}, 'dialogue', 'with its mode');
	is(control_value($pending->{'controls'}, 'master_eq.b1k'), 4,
		'and its controls');
	ok(defined $pending->{'updated'} && length $pending->{'updated'},
		'and an updated stamp');

	# Another machine's plan is a different row, even from the same build.
	my $party = JawnOS::Stage::Dsp::stage_mode_dsp({
		mode   => 'party',
		values => { bass => 3 },
	});
	my $other = JawnOS::Stage::Dsp::stage_dsp_remember($party, { machine => 'stage-dsp-other-machine' });
	ok($other->{'ok'}, 'a plan is remembered for another machine');
	is($other->{'machine'}, 'stage-dsp-other-machine', 'under its own machine key');

	is(JawnOS::Stage::Dsp::stage_dsp_pending({})->{'mode'}, 'dialogue',
		'this machine still reads its own plan');
	is(JawnOS::Stage::Dsp::stage_dsp_pending({ machine => 'stage-dsp-other-machine' })->{'mode'},
		'party', 'and the target machine reads its own');

	# A pending plan is not invented for a machine that has none.
	is(JawnOS::Stage::Dsp::stage_dsp_pending({ machine => 'stage-dsp-no-plan-machine' }),
		undef, 'a machine with no row has no pending plan');
}

# ------------------------------------------------------- a malformed row is ignored
{
	subs::setting_setter({
		app     => 'stage',
		setting => 'stage_dsp_plan',
		device  => 'stage-dsp-arming-machine',
		value   => '{"mode":"action","controls":',
	});
	my $pending = eval { JawnOS::Stage::Dsp::stage_dsp_pending({}) };
	is($@, '', 'a malformed row does not die');
	is($pending, undef, 'and reads as no plan');

	subs::setting_setter({
		app     => 'stage',
		setting => 'stage_dsp_plan',
		device  => 'stage-dsp-arming-machine',
		value   => '[]',
	});
	is(JawnOS::Stage::Dsp::stage_dsp_pending({}), undef,
		'a non-object row is ignored too');

	# Restore a good plan for the merge tests below.
	my $plan = JawnOS::Stage::Dsp::stage_mode_dsp({
		mode   => 'action',
		values => { bass => 2, drc => 'wide' },
	});
	ok(JawnOS::Stage::Dsp::stage_dsp_remember($plan, {})->{'ok'}, 'a good plan is restored');
}

# ------------------------------------------------------- the pure master merge
{
	my $music_master = [ 'master_eq', 'master_maximizer' ];
	my $music_values = [
		{ name => 'master_eq.b32',              value => 1 },
		{ name => 'master_eq.b125',             value => 0 },
		{ name => 'master_eq.b2k',              value => -2 },
		{ name => 'master_maximizer.loudness',  value => 0.66 },
		{ name => 'master_maximizer.ceiling',   value => -1 },
	];

	my $plan = JawnOS::Stage::Dsp::stage_mode_dsp({
		mode   => 'action',
		values => { bass => 2, drc => 'wide' },
	});
	my $merged = JawnOS::Stage::Dsp::stage_dsp_merge_master(
		$music_master, $music_values, $plan,
	);

	ok(ref $merged eq 'HASH', 'the merge returns a hash');
	my @master = @{ $merged->{'master'} };
	my %seen;
	$seen{$_}++ for @master;
	is($seen{'master_comp'}, 1, 'the plan compressor insert is added once');
	is($seen{'master_limiter'}, 1, 'the plan limiter insert is added once');
	is($seen{'master_eq'}, 1, 'and Music master_eq is not duplicated');
	is($seen{'master_maximizer'}, 1, 'nor Music master_maximizer');

	my $values = $merged->{'values'};
	is(control_value($values, 'master_eq.b125'), 2,
		'Stage overrides the same Music control name');
	is(control_value($values, 'master_maximizer.loudness'), 0,
		'and overrides Music normalization by name');
	is(control_value($values, 'master_eq.b32'), 1,
		'Music controls Stage does not name are kept');
	is(control_value($values, 'master_eq.b2k'), -2,
		'and every other Music EQ band stays');
	is(control_value($values, 'master_eq.b250'), 2,
		'a plan control Music did not carry is added');
	is(control_value($values, 'master_comp.thresh'), -18,
		'including a new insert control');
	is(control_value($values, 'master_limiter.ceiling'), 0,
		'and the limiter ceiling');

	is_deeply($music_values,
		[
			{ name => 'master_eq.b32',             value => 1 },
			{ name => 'master_eq.b125',            value => 0 },
			{ name => 'master_eq.b2k',             value => -2 },
			{ name => 'master_maximizer.loudness', value => 0.66 },
			{ name => 'master_maximizer.ceiling',  value => -1 },
		],
		'the caller\'s arrays are not modified');

	my $empty = JawnOS::Stage::Dsp::stage_dsp_merge_master(
		[ 'master_eq' ], [ { name => 'master_eq.b32', value => 3 } ],
		{ ok => 1, controls => [] },
	);
	is_deeply($empty->{'master'}, [ 'master_eq' ], 'a neutral plan adds no insert');
	is_deeply($empty->{'values'}, [ { name => 'master_eq.b32', value => 3 } ],
		'and no control');
}

# ------------------------------------------------------- Music reads the plan
{
	my $route = read_file("$root/perl/Music/04_music_websockets.pl");
	like($route, qr/JawnOS::Stage::Dsp::stage_dsp_pending\(\{\}\)/,
		'the Music master values read the pending plan once');
	like($route, qr/stage_dsp_merge_master\(\\\@master, \\\@values, \$pending\)/,
		'and merge it into the master names and values');
	unlike($route, qr/stage_dsp_remember/, 'Music never writes a Stage plan');
}

done_testing();
