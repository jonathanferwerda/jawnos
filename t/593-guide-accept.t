# tests-for: lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Routes/manager_help.pm templates/apps/help.html.ep public/js/manager/help.js public/js/manager/help/04_lessons.js perl/help/topics_devices.pl qa/coding_night/agent-index.md
# covers:    Accepting or dismissing a learned rule from the Help window.
#           guide_rule_signature normalizes the trigger words. POST
#           /manager/help/lesson/accept writes a rule through guide_rule_remember,
#           rejects an empty match or rule, and returns the rule. POST
#           /manager/help/lesson/dismiss keeps the signature in the synced
#           setting. guide_rule_candidates hides a candidate that was accepted
#           or dismissed, and offers it again once the setting is cleared. The
#           Help template and its lessons part carry the control, the editable
#           rule, both posts and the empty state, and the help topic names them.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use Mojo::JSON qw(encode_json);
use JawnOSTest;

require './perl/help.pl';

# The domain layer is lazy: load the real definitions before the route actions
# call them, then the controller as a package Manager file (as t/590 does).
subs::preload($_) for qw(
	guide_turn_open guide_turn_recent guide_turn_lessons guide_rule_candidates
	guide_rules_read guide_rules_write guide_rule_remember guide_rule_forget
	guide_rule_signature guide_rule_dismissed_read guide_rule_dismissed_write
	guide_rule_dismiss update_database
);
require(root() . '/lib/JawnOS/Controller/manager_help.pm');

# The sandbox database is a snapshot: force one schema pass so guide_turn exists,
# and empty the two settings this test owns before it writes anything.
subs::setting_setter({ app => '__president', setting => 'schema_version', value => 'guide-accept-test' });
subs::update_database({});
subs::db_query('delete from guide_turn');
subs::guide_rules_write([]);
subs::guide_rule_dismissed_write([]);

{
	package GuideAcceptTestController;
	sub new { my ($class, %args) = @_; return bless { %args, rendered => undef }, $class }
	sub param { return $_[0]->{'param'}->{ $_[1] } }
	sub render {
		my ($self, %args) = @_;
		$self->{'rendered'} = $args{'json'};
		return 1;
	}
}

sub accept_lesson {
	my (%param) = @_;
	my $c = GuideAcceptTestController->new(param => \%param);
	Manager::action_37717($c);
	return $c->{'rendered'};
}

sub dismiss_lesson {
	my (%param) = @_;
	my $c = GuideAcceptTestController->new(param => \%param);
	Manager::action_37718($c);
	return $c->{'rendered'};
}

# --------------------------------------------------------------- the signature
is(subs::guide_rule_signature(['Play', 'music']), 'music|play',
	'the signature lowercases and sorts the trigger words');
is(subs::guide_rule_signature('music, play'), 'music|play',
	'a comma list is the same signature');
is(subs::guide_rule_signature('play music'), 'music|play',
	'a space list is the same signature');
is(subs::guide_rule_signature(['play', 'Play', 'music']), 'music|play',
	'a repeated word is counted once');
is(subs::guide_rule_signature([]), '', 'no words has no signature');

# --------------------------------------------------------------- accept
subs::guide_rules_write([]);
my $out = accept_lesson(
	match => encode_json(['coordinates', 'latitude']),
	rule => 'When they ask about coordinates, give the latitude first.',
	app => 'map',
);
is($out->{'ok'}, 1, 'accept answers ok');
is($out->{'rule'}, 'When they ask about coordinates, give the latitude first.',
	'accept returns the rule it stored');
my $rows = subs::guide_rules_read();
is(scalar @{$rows}, 1, 'the rule was written');
is_deeply($rows->[0]{'match'}, ['coordinates', 'latitude'],
	'the candidate match became the trigger words');
is($rows->[0]{'rule'}, 'When they ask about coordinates, give the latitude first.',
	'the edited rule is stored');
is($rows->[0]{'app'}, 'map', 'the candidate app scopes the rule');

# A comma/space string from a caller that has no JSON works too.
subs::guide_rules_write([]);
$out = accept_lesson(match => 'play, music', rule => 'Open Music and press Play.');
is($out->{'ok'}, 1, 'a comma list is accepted');
$rows = subs::guide_rules_read();
is(scalar @{$rows}, 1, 'the string form writes one rule');
is_deeply($rows->[0]{'match'}, ['play', 'music'],
	'the comma/space string becomes separate trigger words');

subs::guide_rules_write([]);
$out = accept_lesson(match => '', rule => 'Say something.');
is($out->{'ok'}, 0, 'an empty match is rejected');
like($out->{'error'}, qr/words/i, 'the empty match explains what is missing');
$out = accept_lesson(match => 'play', rule => "   \n ");
is($out->{'ok'}, 0, 'an empty rule is rejected');
like($out->{'error'}, qr/rule/i, 'the empty rule explains what is missing');
is(scalar @{ subs::guide_rules_read() }, 0, 'a rejected accept writes nothing');

# --------------------------------------------------------------- candidates
my $t = 1800000000000;
subs::db_query('delete from guide_turn');
subs::guide_rules_write([]);
subs::guide_rule_dismissed_write([]);
for my $i (1 .. 3) {
	subs::guide_turn_open({ surface => 'ask', path => 'model', topic => 'music',
		timestamp => $t + $i, question => 'how do I play music?',
		answer => 'Open Music and press Play.', verdict => 1 });
}
for my $i (1 .. 2) {
	subs::guide_turn_open({ surface => 'ask', path => 'model', topic => 'mail',
		timestamp => $t + 20 + $i, question => 'how do I send mail?',
		answer => 'Open Mail and press Compose.', verdict => 0 });
}

my $cand = subs::guide_rule_candidates();
my ($good_c) = grep {
	($_->{'app'} // '') eq 'music' && ($_->{'good'} // 0) >= 2
		&& join(' ', @{ $_->{'match'} }) =~ /play music/
} @{$cand};
ok($good_c, 'the repeated good shape is a candidate');
is($good_c->{'signature'}, 'music|play', 'the candidate carries its signature');
my ($mail_c) = grep { ($_->{'app'} // '') eq 'mail' } @{$cand};
ok($mail_c, 'the repeated bad shape is its own candidate');

# Accept the good candidate through the route, exactly as the window does.
$out = accept_lesson(
	match => encode_json($good_c->{'match'}),
	rule => 'When they ask about music, open Music and press Play.',
	app => $good_c->{'app'},
);
is($out->{'ok'}, 1, 'the candidate is accepted');
like($out->{'rule'}, qr/open Music and press Play/, 'the edited rule comes back');
$rows = subs::guide_rules_read();
ok((grep { ($_->{'rule'} // '') =~ /open Music and press Play/ } @{$rows}),
	'the accepted candidate is now a rule');
my $after_accept = subs::guide_rule_candidates();
ok(!(grep { ($_->{'signature'} // '') eq 'music|play' } @{$after_accept}),
	'an accepted candidate is not offered again');
ok((grep { ($_->{'app'} // '') eq 'mail' } @{$after_accept}),
	'an unrelated candidate is still offered');

# Dismiss the other candidate by its signature.
my $mail_sig = $mail_c->{'signature'};
$out = dismiss_lesson(signature => $mail_sig);
is($out->{'ok'}, 1, 'dismiss answers ok');
ok((grep { $_ eq $mail_sig } @{ subs::guide_rule_dismissed_read() }),
	'the signature is kept in the dismissed setting');
my $after_dismiss = subs::guide_rule_candidates();
ok(!(grep { ($_->{'signature'} // '') eq $mail_sig } @{$after_dismiss}),
	'a dismissed candidate is not offered again');

subs::guide_rule_dismissed_write([]);
$out = dismiss_lesson(match => encode_json($mail_c->{'match'}));
is($out->{'ok'}, 1, 'the match fallback dismisses the same words');
ok((grep { $_ eq $mail_sig } @{ subs::guide_rule_dismissed_read() }),
	'the fallback stores the normalized signature');

subs::guide_rule_dismissed_write([]);
$out = dismiss_lesson(signature => '');
is($out->{'ok'}, 0, 'an empty dismissal is rejected');

# Clearing both settings proves the filtering is what hid the candidates.
subs::guide_rules_write([]);
subs::guide_rule_dismissed_write([]);
my $restored = subs::guide_rule_candidates();
ok((grep { ($_->{'signature'} // '') eq 'music|play' } @{$restored}),
	'the accepted candidate returns once its rule is gone');
ok((grep { ($_->{'signature'} // '') eq $mail_sig } @{$restored}),
	'the dismissed candidate returns once the setting is cleared');

# --------------------------------------------------------------- the window
my $repo = root();
my $tpl = read_file("$repo/templates/apps/help.html.ep");
like($tpl, qr/id="help_lessons_open"/, 'the rail carries the What I\'ve learned control');
like($tpl, qr/help_lessons_panel/, 'the window has a dedicated lessons panel');
like($tpl, qr/id="help_lessons_back"/, 'the panel has a Back to the topics control');
like($tpl, qr/What I've learned/, 'the control is labelled in words a person reads');

my $js = read_file("$repo/public/js/manager/help/04_lessons.js");
like($js, qr{/manager/help/lessons}, 'the panel fetches the candidates');
like($js, qr{/manager/help/lesson/accept}, 'Accept posts to the accept route');
like($js, qr{/manager/help/lesson/dismiss}, 'Dismiss posts to the dismiss route');
like($js, qr/help_lesson_rule/, 'the row has an editable rule input');
like($js, qr/c\.rule/, 'the input is filled from the candidate rule');
like($js, qr/Nothing to accept yet/, 'the empty state is written');
like($js, qr/Noted .*follow that/s, 'accepting confirms in words');
like($js, qr/jawnosT\('Accept'\)/, 'Accept is translatable');
like($js, qr/jawnosT\('Dismiss'\)/, 'Dismiss is translatable');

my $index = read_file("$repo/public/js/manager/help.js");
like($index, qr/04_lessons\.js/, 'the Help split manifest names the new part');

# --------------------------------------------------------------- the topic
my $topic = $help::topic{'help_app'};
ok($topic, 'the Help app topic exists');
my @controls = @{ $topic->{'controls'} || [] };
ok((grep { $_ eq "What I've learned" } @controls), 'the topic names the button');
ok((grep { $_ eq 'Accept' } @controls), 'the topic names Accept');
ok((grep { $_ eq 'Dismiss' } @controls), 'the topic names Dismiss');
my $body = join ' ', @{ $topic->{'body'} || [] };
like($body, qr/What I've learned/, 'the topic explains the button');
like($body, qr/Accept/, 'and accepting a rule');
my %labels = map { $_ => 1 } help::fixed_labels(help::resolve_files('help_app'));
ok($labels{"What I've learned"}, 'the button is an on-screen control');
ok($labels{'Accept'}, 'Accept is an on-screen control');
ok($labels{'Dismiss'}, 'Dismiss is an on-screen control');

# --------------------------------------------------------------- the contract
require 'JawnOS/Routes.pm';
my %route = map { lc($_->[1]) . ' ' . $_->[2] => $_->[3] } @{ JawnOS::Routes->table };
is($route{'post /manager/help/lesson/accept'}, 'action_37717',
	'the accept route names its action');
is($route{'post /manager/help/lesson/dismiss'}, 'action_37718',
	'the dismiss route names its action');
ok(defined &Manager::action_37717, 'the accept action exists');
ok(defined &Manager::action_37718, 'the dismiss action exists');

my $loader = read_file("$repo/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/\bguide_rule_signature\b/, 'the loader exposes guide_rule_signature');
like($loader, qr/\bguide_rule_dismissed_read\b/, 'the loader exposes guide_rule_dismissed_read');
like($loader, qr/\bguide_rule_dismissed_write\b/, 'the loader exposes guide_rule_dismissed_write');
like($loader, qr/\bguide_rule_dismiss\b/, 'the loader exposes guide_rule_dismiss');

done_testing();
