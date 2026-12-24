# tests-for: lib/JawnOS/Manager/Part28.pm lib/JawnOS/Manager/Part29.pm lib/JawnOS/Manager/Index.pm lib/JawnOS/Manager/Declarations.pm perl/Music/09_remote_control.pl
# covers:    A program step that plays music on a named machine relays to that
#            machine's own library through /music/play_search, exactly as the
#            top-level play does. The shared helper is called from
#            _guide_primitive_execute, so the step never searches or plays here
#            and never recurses back into itself. A bare nested play with a
#            machine resumes the peer through /music/transport; a step with no
#            machine keeps the local search and player.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;

require './perl/gb/03_engines_and_tools.pl';
require './perl/help.pl';
require 'JawnOS/Manager/Part28.pm';
require 'JawnOS/Manager/Part29.pm';
require JawnOS::Domain::Loader;
subs::preload('guide_resolve_action');

package ProgramPlayController;
sub new { return bless {}, shift }

package main;

sub run_program {
	my ($steps, $over) = @_;
	$over ||= {};
	my (@sent, @local_searches, @console);
	local *Manager::guide_resolve_action = sub { return $_[0] };
	local *help::learned_verbs = sub { return [] };
	local *help::binding_verb_names = sub { return [] };
	local *Manager::_guide_definition_lookup = sub { return undef };
	local *subs::setting_grabber = sub { return 'on' };
	local *Manager::remote_machine_by_words = $over->{'remote_machine_by_words'} || sub {
		my $w = lc($_[0] // '');
		$w =~ s/^\s*(?:the|my|a|an)\s+//;
		return $w eq 'laptop' ? 'uuid-laptop' : '';
	};
	local *Manager::music_remote_row = $over->{'music_remote_row'} || sub {
		return { uuid => 'uuid-laptop', hostname => 'Laptop', fqdn => 'laptop.local',
			signatorial => 'sig-laptop', connection => 'active' };
	};
	local *subs::signatorial_designer = sub { return 'sig-phone' };
	local *Manager::music_remote_send = $over->{'music_remote_send'} || sub {
		my ($c, $uuid, $path, $params) = @_;
		push @sent, { uuid => $uuid, path => $path, params => { %{ $params || {} } } };
		return { ok => 1, title => 'Elliott Smith', count => 1, add => 0 };
	};
	local *Manager::help_music_file = sub {
		push @local_searches, 1;
		return { found => 1, kind => 'track', title => 'Local Song',
			file => '/music/local.mp3', files => [ '/music/local.mp3' ],
			start => '/music/local.mp3', same_order => 1, add => 0 };
	};
	local *Websocket::console_command = sub {
		my ($cmd, @args) = @_;
		push @console, [ $cmd, @args ];
		return 'console';
	};
	local *Websocket::send = sub { return 1 };

	my $result = Manager::_guide_program_execute(ProgramPlayController->new, {
		action => 'program', steps => $steps,
	}, {});
	return ($result, \@sent, \@local_searches, \@console);
}

# ---- a named play inside a program relays, never plays here ----------------
{
	my ($r, $sent, $local, $console) = run_program([
		{ action => 'play_music', query => 'elliott smith', machine => 'the laptop' },
	]);
	is($r->{'ok'}, 1, 'the program runs its named-play step');
	like($r->{'speech'} // '', qr/now playing Elliott Smith on Laptop/i,
		'the step speaks the peer answer');
	is(scalar @{$sent}, 1, 'the step relays exactly once (no recursion)');
	is($sent->[0]{'path'}, '/music/play_search', 'to the peer search route');
	is($sent->[0]{'params'}{'query'}, 'elliott smith', 'with the query');
	is($sent->[0]{'params'}{'shuffle'}, 0, 'with shuffle');
	is($sent->[0]{'params'}{'add'}, 0, 'and add');
	is(scalar @{$local}, 0, 'this machine did not search its library');
	is(scalar @{$console}, 0, 'and did not play here');
}

# ---- a bare nested play with a machine resumes the peer --------------------
{
	my ($r, $sent, $local, $console) = run_program([
		{ action => 'play_music', query => 'music', machine => 'the laptop' },
	]);
	is($r->{'ok'}, 1, 'the program runs its bare-play step');
	is($r->{'speech'}, 'Resumed the music on Laptop.', 'the step resumes the peer');
	is(scalar @{$sent}, 1, 'the step relays exactly once');
	is($sent->[0]{'path'}, '/music/transport', 'through the peer transport route');
	is($sent->[0]{'params'}{'action'}, 'play', 'with the play action');
	is(scalar @{$local}, 0, 'no local search');
	is(scalar @{$console}, 0, 'and no local play');
}

# ---- a program step with no machine keeps the local path -------------------
{
	my ($r, $sent, $local, $console) = run_program([
		{ action => 'play_music', query => 'elliott smith' },
	]);
	is($r->{'ok'}, 1, 'the program runs its no-machine step');
	is(scalar @{$sent}, 0, 'with no relay');
	is(scalar @{$local}, 1, 'the local library is searched');
	is(scalar @{$console}, 1, 'and the local player is asked');
}

# ---- the shared helper returns a structured success ------------------------
{
	my @sent;
	local *Manager::remote_machine_by_words = sub { return 'uuid-laptop' };
	local *Manager::music_remote_row = sub {
		return { uuid => 'uuid-laptop', hostname => 'Laptop', fqdn => 'laptop.local',
			signatorial => 'sig-laptop', connection => 'active' };
	};
	local *subs::signatorial_designer = sub { return 'sig-phone' };
	local *Manager::music_remote_send = sub {
		my ($c, $uuid, $path, $params) = @_;
		push @sent, { uuid => $uuid, path => $path, params => { %{ $params || {} } } };
		return { ok => 1, title => 'Elliott Smith', count => 1, add => 0 };
	};
	my $result = Manager::guide_play_music_machine_result(ProgramPlayController->new,
		{ query => 'elliott smith', machine => 'the laptop' });
	is(ref $result, 'HASH', 'a named play returns a structured result');
	is($result->{'ok'}, 1, 'marked ok');
	is($result->{'machine'}, 'Laptop', 'names the machine');
	is($result->{'path'}, '/music/play_search', 'names the relay path');
	like($result->{'speech'}, qr/now playing Elliott Smith on Laptop/i, 'with the speech');
	is(scalar @sent, 1, 'one relay');
}

# ---- the shared helper returns a structured refusal ------------------------
{
	local *Manager::remote_machine_by_words = sub { return '' };
	local *Manager::music_remote_row = sub { return undef };
	my $result = Manager::guide_play_music_machine_result(ProgramPlayController->new,
		{ query => 'elliott smith', machine => 'the attic' });
	is(ref $result, 'HASH', 'an unknown machine returns a structured result');
	is($result->{'ok'}, 0, 'marked not ok');
	is($result->{'machine'}, 'the attic', 'names the machine asked for');
	like($result->{'speech'}, qr/could not find a reachable machine/, 'the speech says what happened');
}

# ---- a bad machine marks its program step failed ---------------------------
{
	my ($r, $sent, $local, $console) = run_program(
		[ { action => 'play_music', query => 'elliott smith', machine => 'the attic' } ],
		{
			remote_machine_by_words => sub { return '' },
			music_remote_row => sub { return undef },
		},
	);
	is($r->{'ok'}, 0, 'the program is not ok');
	is($r->{'failed_step'}, 1, 'the bad machine fails step 1');
	like($r->{'error'} // '', qr/reachable machine/, 'and names the reason');
	is(scalar @{$sent}, 0, 'nothing is relayed');
	is(scalar @{$local}, 0, 'nothing is searched here');
}

# ---- a successful named play lets the program continue ---------------------
{
	my ($r, $sent, $local, $console) = run_program([
		{ action => 'play_music', query => 'elliott smith', machine => 'the laptop' },
		{ action => 'say', text => 'Enjoy.' },
	]);
	is($r->{'ok'}, 1, 'the program continues after the named play');
	is($r->{'steps'}, 2, 'both steps ran');
	like($r->{'speech'} // '', qr/now playing Elliott Smith on Laptop.*Enjoy\./i,
		'both speeches are carried');
}

# ---- a local play failure is a structured result for a program step --------
{
	local *Manager::guide_resolve_action = sub { return $_[0] };
	local *help::learned_verbs = sub { return [] };
	local *help::binding_verb_names = sub { return [] };
	local *Manager::_guide_definition_lookup = sub { return undef };
	local *subs::setting_grabber = sub { return 'on' };
	local *Manager::remote_machine_by_words = sub { return '' };
	local *Manager::music_remote_row = sub { return undef };
	local *subs::signatorial_designer = sub { return 'sig-phone' };
	local *Manager::help_music_file = sub { return { found => 0 } };

	my $miss = Manager::remote_command_execute(ProgramPlayController->new,
		{ action => 'play_music', query => 'elliott smith' }, { structured => 1 });
	is(ref $miss, 'HASH', 'a structured local library miss returns a result hash');
	is($miss->{'ok'}, 0, 'the local miss is marked not ok');
	like($miss->{'speech'} // '', qr/found nothing to play/i, 'the speech carries the miss');

	my $bare = Manager::remote_command_execute(ProgramPlayController->new,
		{ action => 'play_music', query => 'elliott smith' });
	ok(!ref($bare), 'without the structured opt the answer is the speech string');
	like($bare, qr/found nothing to play/i, 'the string answer is unchanged');
}

done_testing();
