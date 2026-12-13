# tests-for: lib/JawnOS/Domain/Feel.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_health_app.pm templates/apps/health.html.ep public/js/manager/health.js perl/help/topics_apps.pl
# covers:    The automatic feeling reads share one Sources control. A house-wide
#            `health/feel_sources` JSON list decides the Guide, spoken-turn and
#            coding reads together; absent or unreadable falls back to each
#            source's old per-source row, so an existing house keeps exactly
#            what it had. Defaults preserve today: the Guide and spoken turns
#            on, the coding agent off. The Mood panel saves the whole group in
#            one op, and a malformed list never silently stops every read.

use strict;
use warnings;
use utf8;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use Mojo::JSON qw(decode_json encode_json);
use JawnOSTest;

local $ENV{HOME} = sandbox();

subs::preload($_) for qw(
	setting_grabber setting_setter rightNow device_setter update_database db_query db_insert
);
require(root() . '/lib/JawnOS/Domain/Feel.pm');

local $subs::device = 'feel-sources-test';
subs::setting_setter({ app => '__president', setting => 'schema_version', value => 'feel-sources-test' });
subs::update_database({});
subs::db_query('delete from settings where app = ?', 'health');

local *subs::rightNow = sub { return 1_800_000_000_000 };

sub clear_health { subs::db_query('delete from settings where app = ?', 'health'); return }
sub set_health {
	my ($setting, $value) = @_;
	subs::setting_setter({ app => 'health', setting => $setting, device => 'all', value => $value });
	return;
}

# ---------------------------------------------------------------- the defaults
clear_health();
is(subs::health_feel_sources(), undef, 'no saved Sources list yet');
is(subs::health_guide_feel_on(), 1, 'the Guide read starts on');
is(subs::health_voice_feel_on(), 1, 'the spoken turn read starts on');
is(subs::health_coding_feel_on(), 0, 'the coding agent read starts off');

# ----------------------------------------------------------- one list, one write
set_health('feel_sources', encode_json([qw(guide)]));
is(subs::health_guide_feel_on(), 1, 'ticking only the Guide keeps it on');
is(subs::health_voice_feel_on(), 0, 'and turns the spoken turn off');
is(subs::health_coding_feel_on(), 0, 'while the coding agent stays off');

set_health('feel_sources', encode_json([qw(voice)]));
is(subs::health_guide_feel_on(), 0, 'removing the Guide leaves the other source alone');
is(subs::health_voice_feel_on(), 1, 'the spoken turn stays on');
is(subs::health_coding_feel_on(), 0, 'and the coding agent is still off');

set_health('feel_sources', encode_json([qw(guide voice coding)]));
is(subs::health_guide_feel_on(), 1, 'the Guide is back on');
is(subs::health_voice_feel_on(), 1, 'the spoken turn is still on');
is(subs::health_coding_feel_on(), 1, 'and the coding agent joins');

set_health('feel_sources', '[]');
is(subs::health_guide_feel_on(), 0, 'an empty list turns the Guide read off');
is(subs::health_voice_feel_on(), 0, 'and the spoken turn read');
is(subs::health_coding_feel_on(), 0, 'and the coding read');

set_health('feel_sources', encode_json([qw(coding coding guide)]));
is_deeply(subs::health_feel_sources(), [qw(guide coding)], 'duplicates drop and order is canonical');
is(subs::health_voice_feel_on(), 0, 'the missing source is off');

# ------------------------------------------------------- an older house's rows
clear_health();
is(subs::health_guide_feel_on(), 1, 'an old house with no rows keeps the Guide read on');
is(subs::health_voice_feel_on(), 1, 'and the spoken turn read on');
is(subs::health_coding_feel_on(), 0, 'and the coding read off');

set_health('guide_feel', 'off');
set_health('voice_feel', 'off');
set_health('coding_feel', 'on');
is(subs::health_guide_feel_on(), 0, 'the old Guide row still decides');
is(subs::health_voice_feel_on(), 0, 'the old spoken-turn row still decides');
is(subs::health_coding_feel_on(), 1, 'and the old coding row still decides');

set_health('guide_feel', 'on');
set_health('voice_feel', 'sideways');
set_health('coding_feel', 'off');
is(subs::health_guide_feel_on(), 1, 'an old guide_feel on reads on');
is(subs::health_voice_feel_on(), 1, 'a malformed old voice_feel still reads on');
is(subs::health_coding_feel_on(), 0, 'and an old coding row that is not on reads off');

# A saved list outranks the old rows, whichever way they disagree.
set_health('feel_sources', encode_json([qw(guide)]));
is(subs::health_guide_feel_on(), 1, 'the new list keeps the Guide on');
is(subs::health_voice_feel_on(), 0, 'even though the old voice row is on');
is(subs::health_coding_feel_on(), 0, 'and the old coding row is off');

# ------------------------------------------------------- a damaged row is safe
clear_health();
set_health('guide_feel', 'off');
set_health('voice_feel', 'off');
set_health('coding_feel', 'on');
for my $bad ('not json', '{"guide":1}', '[', '', ' ') {
	set_health('feel_sources', $bad);
	is(subs::health_guide_feel_on(), 0, "a damaged list ($bad) falls back to the old Guide row");
	is(subs::health_voice_feel_on(), 0, 'and to the old spoken-turn row');
	is(subs::health_coding_feel_on(), 1, 'and to the old coding row');
}
set_health('feel_sources', encode_json(['nonsense']));
is(subs::health_guide_feel_on(), 0, 'a list of only unknown keys falls back too');
is(subs::health_coding_feel_on(), 1, 'rather than silently stopping every read');

# A hand-written comma list is read as well as the panel's JSON.
set_health('feel_sources', 'voice, coding');
is_deeply(subs::health_feel_sources(), [qw(voice coding)], 'a comma list is accepted');
is(subs::health_guide_feel_on(), 0, 'and decides the Guide read');
is(subs::health_voice_feel_on(), 1, 'and the spoken turn read');
is(subs::health_coding_feel_on(), 1, 'and the coding read');

# ------------------------------------------------------- each reader honours it
clear_health();
set_health('feel_sources', '[]');
is(subs::health_guide_feel({ question => "I'm exhausted", conversation => 's-off' })->{'skipped'},
	'off', 'the Guide reader is skipped when the list is empty');
is(subs::health_coding_feel({ conversation => 's-off', messages => [ { role => 'user', content => 'ugh' } ] })->{'skipped'},
	'off', 'the coding reader is skipped when the list is empty');
is(subs::health_voice_feel_turn({ question => "I'm exhausted" })->{'skipped'},
	'off', 'the spoken-turn reader is skipped when the list is empty');

set_health('feel_sources', encode_json([qw(voice)]));
is(subs::health_guide_feel({ question => "I'm exhausted", conversation => 's-guide-off' })->{'skipped'},
	'off', 'the Guide reader still refuses when only voice is ticked');
is(subs::health_coding_feel({ conversation => 's-coding-off', messages => [ { role => 'user', content => 'ugh' } ] })->{'skipped'},
	'off', 'the coding reader refuses when only voice is ticked');

# ------------------------------------------------------------- the panel writes
{
	package FakeFeelSourcesRows;
	sub new { my ($class, $rows) = @_; return bless { rows => $rows }, $class }
	sub hashes { $_[0]->{'rows'} }
	package FakeFeelSourcesC;
	sub new { my ($class, %params) = @_; return bless { params => { %params }, json => undef }, $class }
	sub param { my ($self, $name) = @_; return $self->{'params'}{$name} }
	sub render { my ($self, %how) = @_; $self->{'json'} = $how{'json'}; return }
	package main;

	my @writes;
	local *Manager::media_unlock_open = sub { 1 };
	local *subs::setting_grabber = sub { return undef };
	local *subs::setting_setter = sub {
		my ($opts) = @_;
		push @writes, { %{ $opts } };
		return {};
	};

	require(root() . '/lib/JawnOS/Controller/manager_health_app.pm');

	my $c = FakeFeelSourcesC->new(op => 'feel_sources', sources => encode_json([qw(coding guide nonsense guide)]));
	Manager::action_92331($c);
	is($c->{'json'}{'ok'}, 1, 'the Sources op answers ok');
	is_deeply($c->{'json'}{'sources'}, [qw(guide coding)], 'and returns the normalised list');
	is(scalar @writes, 1, 'one setting write for the whole group');
	is($writes[0]{'setting'}, 'feel_sources', 'it names the new house setting');
	is($writes[0]{'device'}, 'all', 'and is house-wide');
	is_deeply(decode_json($writes[0]{'value'}), [qw(guide coding)], 'the saved value is the JSON list');

	my $c_empty = FakeFeelSourcesC->new(op => 'feel_sources', sources => '[]');
	Manager::action_92331($c_empty);
	is_deeply(decode_json($writes[-1]{'value'}), [], 'an empty selection is saved as an empty list');

	# The old per-source ops still land for an older page's compatibility.
	my $c_old = FakeFeelSourcesC->new(op => 'guide_feel', value => 'off');
	Manager::action_92331($c_old);
	is($writes[-1]{'setting'}, 'guide_feel', 'the old Guide op still writes its row');
	is($writes[-1]{'value'}, 'off', 'with the value it posted');
}

# ------------------------------------------------------------- the same list
my $controller = read_file(root() . '/lib/JawnOS/Controller/manager_health_app.pm');
my $domain = read_file(root() . '/lib/JawnOS/Domain/Feel.pm');
my ($ctl_list) = $controller =~ /our \@health_feel_source_ids = qw\(([^)]*)\)/;
my ($dom_list) = $domain =~ /my \@feel_source_ids = qw\(([^)]*)\)/;
is_deeply([ split ' ', ($ctl_list // '') ], [ split ' ', ($dom_list // '') ],
	'the window and the gate share one closed source list');

# ------------------------------------------------------------ the page and help
my $template = read_file(root() . '/templates/apps/health.html.ep');
like($template, qr/id="health_feel_sources"/, 'the Mood panel groups the reads');
like($template, qr/<legend>[^<]*<%=[^%]*Read my mood from/, 'under one Read my mood from legend');
like($template, qr/class="health_feel_source" value="guide"[^>]*id="health_guide_feel"/,
	'the Guide is a member of the one group');
like($template, qr/class="health_feel_source" value="voice"[^>]*id="health_voice_feel"/,
	'and the spoken turn');
like($template, qr/class="health_feel_source" value="coding"[^>]*id="health_coding_feel"/,
	'and the coding agent');

my $js = read_file(root() . '/public/js/manager/health.js');
like($js, qr/#health_guide_feel, #health_voice_feel, #health_coding_feel/, 'the script reads the whole group');
like($js, qr/op: 'feel_sources'/, 'and posts the one Sources op');
like($js, qr/sources: JSON\.stringify\(picked\)/, 'with the ticked sources as a JSON list');

my $topic = read_file(root() . '/perl/help/topics_apps.pl');
like($topic, qr/Read my mood from', 'The Guide', 'Spoken turns', 'The coding agent'/,
	'the help controls name the group and its members');
like($topic, qr/Read my mood from groups the three automatic reads/, 'the paragraph explains the group');
like($topic, qr/The coding agent starts unticked/, 'and keeps the coding default on screen');
like($topic, qr/Unticking any source stops that read at once and leaves the others as they are/,
	'and says one tick never disturbs another');

my $loader = read_file(root() . '/lib/JawnOS/Domain/Loader.pm');
like($loader, qr/\bhealth_feel_sources\b/, 'the new domain read is registered with the loader');
like($loader, qr/\bhealth_feel_source_on\b/, 'and the per-source gate');

done_testing();
