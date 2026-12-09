# tests-for: lib/JawnOS/Domain/Feel.pm lib/JawnOS/Controller/manager_health_app.pm lib/JawnOS/Domain/Ai.pm lib/JawnOS/Controller/manager_help.pm public/js/manager/health.js templates/apps/health.html.ep perl/help/topics_apps.pl
# covers:    The prosody source selector: the closed source list shared by the
#            gate and the window, the log refusing a disabled source (absent
#            allows all, empty refuses all), the feeling writer dropping a
#            disabled source's acoustic data, the voice and Guide source tags,
#            the None/Always/key save normalisation, the Mood select and the
#            once-a-day spoken-hint checkbox with their JavaScript save ops, the
#            chip -> person memo reading `devices` once, and the help topic.

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use JSON::PP qw(encode_json decode_json);

my $root = "$FindBin::Bin/..";

require "$root/lib/JawnOS/Domain/Feel.pm";
require "$root/lib/JawnOS/Controller/manager_health_app.pm";

# The smallest stand-in for Mojo::SQLite::Results that Feel.pm touches.
package FakeResults;
sub new {
	my ($class, $rows) = @_;
	return bless { rows => ref $rows eq 'ARRAY' ? $rows : [] }, $class;
}
sub hashes { return $_[0]{'rows'} }
sub hash { return $_[0]{'rows'}[0] }
package main;

my @keys = qw(keyboard guide recording call other);

# ------------------------------------------------------- the shared source list
my $feel_src = read_file("$root/lib/JawnOS/Domain/Feel.pm");
my $ctl_src = read_file("$root/lib/JawnOS/Controller/manager_health_app.pm");
my ($feel_keys) = $feel_src =~ /my \@prosody_source_ids = qw\(([^)]*)\)/;
my ($ctl_keys) = $ctl_src =~ /our \@health_prosody_source_ids = qw\(([^)]*)\)/;
is_deeply([ split ' ', ($feel_keys // '') ], \@keys,
	'Feel.pm names the five actual source keys');
is_deeply([ split ' ', ($ctl_keys // '') ], \@keys,
	'the controller names the same five keys');
is_deeply([ split ' ', ($feel_keys // '') ], [ split ' ', ($ctl_keys // '') ],
	'the gate and the window cannot drift');
like($feel_src, qr/\$meta->\{'prosody_source'\} \/\/ 'other'/,
	'the gate defaults an unnamed source to other');
like($feel_src, qr/setting => 'prosody_sources'/,
	'and reads health/prosody_sources');
like($ctl_src, qr/health_prosody_sources_normalise/,
	'the controller normalises the specials before saving');
like($ctl_src, qr/setting => 'prosody_sources',[^\n]*device => 'all'/,
	'the source setting is house-wide');
like($ctl_src, qr/setting => 'initiative_voice',[^\n]*device => 'all'/,
	'the initiative switch is house-wide');
like($feel_src, qr/setting => 'prosody_sources',[^\n]*device => 'all'/,
	'the gate reads the house row');

# --------------------------------------------------------------- the log gate
sub log_turn {
	my ($sources_raw, $source) = @_;
	my %store;
	$store{'health/prosody_sources'} = $sources_raw if defined $sources_raw;
	my $dir = tempdir(CLEANUP => 1);
	my $ok;
	{
		no warnings 'redefine';
		local *subs::runtime_dir = sub { return $dir };
		local *subs::setting_grabber = sub {
			my ($o) = @_;
			return $store{ $o->{'app'} . '/' . $o->{'setting'} } // '';
		};
		local *subs::setting_setter = sub {
			my ($o) = @_;
			$store{ $o->{'app'} . '/' . $o->{'setting'} } = $o->{'value'};
			return 1;
		};
		local *subs::rightNow = sub { return 5000 };
		%subs::PROSODY_PERSON_MEMO = ();
		my %meta = ( ts => 4999 );
		$meta{'prosody_source'} = $source if defined $source;
		$ok = &subs::health_prosody_log({ ok => 1, rms => 0.2 }, \%meta);
	}
	my $rows = $store{'health/voice_prosody'}
		? (decode_json($store{'health/voice_prosody'}) || []) : [];
	return ($ok, scalar @{$rows});
}

is((log_turn(undef, 'recording'))[0], 1,
	'an absent setting keeps every source (today\'s behaviour)');
is((log_turn(undef, undef))[0], 1,
	'an unnamed source defaults to other, and absent keeps it');
is((log_turn('[]', 'recording'))[0], 0,
	'an empty list refuses every source');
is((log_turn('[]', undef))[0], 0,
	'an empty list refuses the default other too');
is((log_turn('["keyboard"]', 'recording'))[0], 0,
	'a disabled source is refused');
is((log_turn('["keyboard"]', undef))[0], 0,
	'a default other source is refused when only keyboard is kept');
is((log_turn('["recording"]', 'recording'))[0], 1,
	'an enabled source is logged');
is((log_turn('["other"]', undef))[0], 1,
	'the stored other key allows the default source');
{
	my $ok = &subs::health_prosody_log({ ok => 0, rms => 0.2 }, { prosody_source => 'recording' });
	is($ok, 0, 'the p validation still refuses a bad reading first');
}

# ------------------------------------------------------- the feeling gate
sub feel_with {
	my ($sources_raw, $source) = @_;
	my %store;
	$store{'health/prosody_sources'} = $sources_raw if defined $sources_raw;
	my ($result, $captured);
	{
		no warnings 'redefine';
		local *subs::setting_grabber = sub {
			my ($o) = @_;
			return $store{ $o->{'app'} . '/' . $o->{'setting'} } // '';
		};
		local *subs::setting_setter = sub { return 1 };
		local *subs::rightNow = sub { return 5000 };
		local *subs::unformat_name = sub { return $_[0] // '' };
		local *subs::health_subject = sub { return 'alice' };
		local *subs::random_string_creator = sub { return 'x' x 11 };
		local *Manager::appointment_writer = sub {
			my ($c, $appt) = @_;
			$captured = $appt;
			return { uuid => 'appt-uuid-1' };
		};
		my %p = (
			feeling => 'tired', intensity => 60, source => 'voice',
			prosody => { ok => 1, rms => 0.5, peak => 0.6, zcr => 0.1, seconds => 1, format => 1 },
		);
		$p{'prosody_source'} = $source if defined $source;
		$result = &subs::health_feel_write({}, \%p);
	}
	my $data = $captured ? (decode_json($captured->{'data'}) || {}) : {};
	return ($result, $data);
}

{
	my ($r, $data) = feel_with('["keyboard"]', 'recording');
	is($r->{'ok'}, 1, 'a feeling still writes when its source is disabled');
	ok(!exists $data->{'prosody'}, 'a disabled source keeps no acoustic data on the feeling');
}
{
	my ($r, $data) = feel_with('["recording"]', 'recording');
	is($r->{'ok'}, 1, 'a feeling with an enabled source writes');
	ok(ref $data->{'prosody'} eq 'HASH', 'and keeps its acoustic data');
	is($data->{'prosody'}{'rms'}, 0.5, 'with the reading itself');
}
{
	my ($r, $data) = feel_with(undef, undef);
	is($r->{'ok'}, 1, 'an absent setting writes a default-source feeling');
	ok(ref $data->{'prosody'} eq 'HASH', 'and keeps its acoustic data');
}

# ------------------------------------------------------- save normalisation
is_deeply(&Manager::_health_prosody_sources_normalise(['none']), [],
	'None saves an empty list');
is_deeply(&Manager::_health_prosody_sources_normalise(['always']), \@keys,
	'Always saves every actual key');
is_deeply(&Manager::_health_prosody_sources_normalise(['recording', 'keyboard']),
	[qw(keyboard recording)], 'specific keys save in canonical order');
is_deeply(&Manager::_health_prosody_sources_normalise(['bogus', 'guide']),
	['guide'], 'an unknown key is dropped');
is_deeply(&Manager::_health_prosody_sources_normalise([]), [],
	'an empty selection saves None');
is_deeply(&Manager::_health_prosody_sources_normalise(['keyboard', 'none', 'always']),
	[], 'None wins over the other selections');
is_deeply(&Manager::_health_prosody_sources_normalise(['always', 'keyboard']),
	\@keys, 'Always wins over the actual keys');

{
	no warnings 'redefine';
	my $stored = '';
	local *subs::setting_grabber = sub { return $stored };
	is_deeply(&Manager::_health_prosody_sources_current(), \@keys,
		'an absent stored value draws Always');
	$stored = '[]';
	is_deeply(&Manager::_health_prosody_sources_current(), [],
		'an empty stored value draws None');
	$stored = encode_json(['recording']);
	is_deeply(&Manager::_health_prosody_sources_current(), ['recording'],
		'a stored list draws its keys');
}

# --------------------------------------------------------- the producer tags
my $ai_src = read_file("$root/lib/JawnOS/Domain/Ai.pm");
like($ai_src, qr/\$meta->\{'prosody_source'\}\s*=\s*'recording'/,
	'voice_ingest tags a whole clip as recording');
like($ai_src, qr/prosody_source\s*=>\s*\(\$meta->\{'prosody_source'\}\s*\/\/\s*'recording'\)/,
	'the voice brain passes the source to the feeling writer');

my $help_src = read_file("$root/lib/JawnOS/Controller/manager_help.pm");
like($help_src, qr/my \$src = \$c->param\('source'\) \|\| '';/,
	'/manager/help/listen reads the producer source');
like($help_src, qr/prosody_source\s*=>\s*\(\$src eq 'keyboard' \? 'keyboard' : 'guide'\)/,
	'and tags keyboard or guide');

# --------------------------------------------------------------- the window
my $tpl = read_file("$root/templates/apps/health.html.ep");
like($tpl, qr/id="health_prosody_sources"/, 'the Mood panel draws the source selector');
like($tpl, qr/id="health_initiative_voice"/, 'and the once-a-day hint checkbox');
for my $label ( ['None', 'none'], ['Always', 'always'], ['Soft keyboard', 'keyboard'],
	['Guide and associate', 'guide'], ['Recordings', 'recording'], ['Calls', 'call'], ['Other', 'other'] )
{
	my ($text, $value) = @{$label};
	like($tpl, qr/<option value="\Q$value\E">.*?subs::ui\('\Q$text\E'\)/s,
		"the selector offers $text");
}
like($tpl, qr/subs::ui\('Speak the rest hint'\)/,
	'the checkbox is labelled to speak the rest hint');
like($tpl, qr/id="health_prosody_sources_json"/,
	'the current selection reaches the page as JSON');

my $js = read_file("$root/public/js/manager/health.js");
like($js, qr/health_prosody_sources_json/, 'the window reads the stored selection');
like($js, qr/op: 'prosody_sources'/, 'a selector change posts the prosody_sources op');
like($js, qr/sources: JSON\.stringify\(selected\)/,
	'and posts the selected list as JSON');
like($js, qr/op: 'initiative_voice'/, 'the checkbox posts the initiative_voice op');
like($js, qr/value: .*'on'.*'off'/, 'and saves on or off');

# ------------------------------------------------------------ the chip memo
{
	my $device_reads = 0;
	my $like_param;
	no warnings 'redefine';
	local *subs::person_for_device = sub {
		my ($id) = @_;
		return $id eq 'machine-x' ? { app => 'erin' } : undef;
	};
	local *subs::db_select = sub {
		my ($table, $columns, $params) = @_;
		if ($table eq 'devices') {
			$device_reads++;
			$like_param = $params if ref $params eq 'HASH';
			return FakeResults->new([ {
				uuid => 'machine-x', hostname => 'host-x', name => 'Desk',
				chip_ids => encode_json([ { id => 'memo-chip', name => 'Watch' } ]),
			} ]);
		}
		return FakeResults->new([]);
	};
	%subs::PROSODY_PERSON_MEMO = ();
	my $first = &subs::_prosody_log_person({ chip_id => 'memo-chip' });
	my $second = &subs::_prosody_log_person({ chip_id => 'memo-chip' });
	is($first, 'erin', 'the chip resolves through the devices row');
	is($second, 'erin', 'and the second identical chip agrees');
	is($device_reads, 1, 'two identical chips read devices once');
	ok($like_param && ref $like_param->{'chip_ids'} eq 'HASH'
		&& ($like_param->{'chip_ids'}{'-like'} // '') eq '%"id":"memo-chip"%',
		'the devices read is narrowed to the chip id');

	# A miss is cached briefly, then forgotten so a later pairing can land.
	%subs::PROSODY_PERSON_MEMO = ();
	$device_reads = 0;
	is(&subs::_prosody_log_person({ chip_id => 'ghost-chip' }), '',
		'a chip no row names has no person');
	my $miss_reads = $device_reads;
	&subs::_prosody_log_person({ chip_id => 'ghost-chip' });
	is($device_reads, $miss_reads, 'the miss is remembered, not rescanned');
	$subs::PROSODY_PERSON_MEMO{'ghost-chip'}{'at'} -= 3600;
	&subs::_prosody_log_person({ chip_id => 'ghost-chip' });
	cmp_ok($device_reads, '>', $miss_reads, 'an expired miss is looked up again');
}

# --------------------------------------------------------------- the help
my $topics = read_file("$root/perl/help/topics_apps.pl");
my ($health_topic) = $topics =~ /(\$topic\{'health'\} = \{.*?\n\t\};)/s;
ok(defined $health_topic, 'the health help topic is present');
for my $word ('None', 'Always', 'Soft keyboard', 'Guide and associate',
	'Recordings', 'Calls', 'Other', 'Unprompted lines a day', 'More like this', 'Less often')
{
	like($health_topic // '', qr/\Q$word\E/, "the help topic names $word");
}

done_testing();
