# tests-for: lib/JawnOS/Domain/Feel.pm lib/JawnOS/Domain/Guide.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/manager_health_app.pm templates/apps/health.html.ep templates/apps/intelligence/guide.html.ep public/js/manager/health.js perl/help/topics_apps.pl
# covers:    the Guide conversation as an affect input: an explicit feeling is
#            noted once per feeling per conversation per day, a neutral message
#            writes nothing, the switch starts on and turns the read off, the
#            completed Guide turn is the hook (Guide window only), and the
#            duplicate portrait is gone from Now while the Guide pill keeps it.

use strict;
use warnings;
use utf8;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

local $ENV{HOME} = sandbox();

subs::preload($_) for qw(
	setting_grabber setting_setter rightNow device_setter update_database db_query db_insert
);
require(root() . '/lib/JawnOS/Domain/Feel.pm');

local $subs::device = 'guide-feel-test';
subs::setting_setter({ app => '__president', setting => 'schema_version', value => 'guide-feel-test' });
subs::update_database({});
subs::db_query('delete from settings where app = ?', 'health');

my $NOW = 1_800_000_000_000;
local *subs::rightNow = sub { $NOW };
local *subs::controller_builder = sub { return {} };
my @writes;
local *subs::health_feel_write = sub {
	my ($c, $p) = @_;
	push @writes, { %{ $p || {} } };
	return { ok => 1, appointment => { uuid => 'feel-' . scalar @writes } };
};

is(subs::health_guide_feel_on(), 1, 'the Guide read starts on when nothing is chosen');

subtest 'an explicit feeling is noted once per conversation per day' => sub {
	@writes = ();
	my $r = subs::health_guide_feel({ question => "it's been a long day", conversation => 'c1', surface => 'act' });
	ok($r->{'ok'}, 'the stated feeling is noted');
	is_deeply($r->{'feelings'}, ['tired'], 'as tired');
	is(scalar @writes, 1, 'one row is written');
	is($writes[0]{'source'}, 'guide', 'from the Guide');
	is($writes[0]{'subtype'}, 'emotional', 'as an emotional feeling');

	my $again = subs::health_guide_feel({ question => 'long day again', conversation => 'c1', surface => 'act' });
	ok(!$again->{'ok'}, 'the same feeling is not written twice in a conversation');
	is($again->{'skipped'}, 'already', 'it is skipped as already noted');
	is(scalar @writes, 1, 'no second row');
};

subtest 'more than one feeling in a sentence is split' => sub {
	@writes = ();
	my $r = subs::health_guide_feel({ question => "I'm so stressed and a bit anxious", conversation => 'c2', surface => 'act' });
	my @named = @{ $r->{'feelings'} || [] };
	ok((grep { $_ eq 'stressed' } @named), 'stressed is named');
	ok((grep { $_ eq 'anxious' } @named), 'anxious is named');
	# The physical symptom read (HealthVocabulary) truly runs now: the dead
	# defined-&subs:: guard hid it in a fresh worker (job 00001233), so the
	# sentence also books one physical row for the symptom word it names.
	is(scalar(grep { ($_->{'subtype'} // '') eq 'emotional' } @writes), 2, 'one emotional row each');
	cmp_ok(scalar @writes, '>=', 2, 'at least one row per feeling (plus any physical symptom read)');
};

subtest 'a neutral message writes nothing' => sub {
	@writes = ();
	my $r = subs::health_guide_feel({ question => 'what is the weather tomorrow?', conversation => 'c3', surface => 'act' });
	ok(!$r->{'ok'}, 'no feeling is invented');
	is($r->{'skipped'}, 'no-feeling', 'and it says why');
	is(scalar @writes, 0, 'nothing is written');
};

subtest 'the switch turns the read off' => sub {
	subs::setting_setter({ app => 'health', setting => 'guide_feel', device => 'all', value => 'off' });
	@writes = ();
	is(subs::health_guide_feel_on(), 0, 'the switch reads off');
	my $r = subs::health_guide_feel({ question => "I'm exhausted", conversation => 'c4', surface => 'act' });
	is($r->{'skipped'}, 'off', 'the read is skipped');
	is(scalar @writes, 0, 'and writes nothing');
	subs::setting_setter({ app => 'health', setting => 'guide_feel', device => 'all', value => 'on' });
	is(subs::health_guide_feel_on(), 1, 'and back on');
};

subtest 'the completed Guide turn is the hook, and only the Guide window' => sub {
	my $guide = read_file(root() . '/lib/JawnOS/Domain/Guide.pm');
	like($guide, qr/health_guide_feel/, 'the completed-turn insert calls the reader');
	like($guide, qr/\$row\{'surface'\} \/\/ ''\) eq 'act'/, 'only the Guide window surface');
};

subtest 'the switch, topic and portrait are wired' => sub {
	my $controller = read_file(root() . '/lib/JawnOS/Controller/manager_health_app.pm');
	like($controller, qr/sub _health_guide_feel_on/, 'the controller has the gate');
	like($controller, qr/op eq 'guide_feel'/, 'and saves the switch');
	my $topic = read_file(root() . '/perl/help/topics_apps.pl');
	like($topic, qr/Read my mood from[\s\S]*The Guide reads a feeling/, 'the help topic names the switch');
	my $template = read_file(root() . '/templates/apps/health.html.ep');
	like($template, qr/id="health_guide_feel"/, 'the Mood panel carries the switch');
	unlike($template, qr/id="health_thejawn"/, 'the duplicate portrait is gone from Now');
	my $guide = read_file(root() . '/templates/apps/intelligence/guide.html.ep');
	like($guide, qr/id="health_guide_face"/, 'the Guide pill keeps its portrait');
	my $js = read_file(root() . '/public/js/manager/health.js');
	like($js, qr/#health_guide_feel/, 'the script posts the switch');
	unlike($js, qr/#health_thejawn\s+svg/, 'and no longer mounts the removed portrait');
};

done_testing();
