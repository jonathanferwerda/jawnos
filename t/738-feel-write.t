# tests-for: lib/JawnOS/Domain/Feel.pm lib/JawnOS/Domain/Ai.pm lib/JawnOS/Controller/manager_health_app.pm
# covers:    The shared feeling writer files a pos=feel appointment with clamped
#            intensity/polarity and the subject person; its vocabulary matches
#            the controller the window validates with; and the voice brain calls
#            it directly, before the media-padlocked app-action bridge.

use strict;
use warnings;
no warnings 'once';
use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use JSON::PP qw(decode_json);

require "$FindBin::Bin/../lib/JawnOS/Domain/Feel.pm";

my $root = "$FindBin::Bin/..";

# ---------------------------------------------------------------- the write
my @wrote;
{
	no warnings 'redefine';
	local *Manager::appointment_writer = sub { my ($c, $a) = @_; push @wrote, $a; return { uuid => 'feel-1' }; };
	local *subs::setting_setter = sub { return 1 };
	local *subs::setting_grabber = sub { return '' };
	local *subs::rightNow = sub { 1_764_000_000_000 };
	local *subs::random_string_creator = sub { 'r' x ($_[0] || 11) };
	local *subs::unformat_name = sub { my $s = lc($_[0] // ''); $s =~ s/[^a-z0-9]+/_/g; $s =~ s/^_+|_+$//g; return $s; };
	local *subs::health_person_app = sub { return ($_[0] // '') eq 'jon_ferwerda' ? 'jon_ferwerda' : ''; };
	local *subs::health_subject = sub { return 'jon_ferwerda' };

	my $r = &subs::health_feel_write(undef, {
		feeling => 'Tired and sore!', subtype => 'physical',
		intensity => 120, polarity => -5, source => 'voice',
		notes => 'I feel wiped', person => 'jon_ferwerda',
	});
	ok($r->{'ok'}, 'the writer reports ok');
	is(scalar @wrote, 1, 'one appointment is written');
	my $a = $wrote[0] || {};
	is($a->{'app'}, 'tired_and_sore', 'the feeling is slugged into its app');
	is($a->{'pos'}, 'feel', 'the appointment is a feel');
	is($a->{'source'}, 'voice', 'the source is kept');
	my $m = eval { decode_json($a->{'measures'}) } || [];
	is($m->[0]{'intensity'}, '60', 'an out-of-range intensity falls back');
	is($m->[0]{'polarity'}, '50', 'an out-of-range polarity falls back');
	my $d = eval { decode_json($a->{'data'}) } || {};
	is($d->{'subtype'}, 'physical', 'the subtype is kept');
	is($d->{'person'}, 'jon_ferwerda', 'the subject person is kept');
	is($r->{'appointment'}->{'feeling'}, 'tired_and_sore', 'the writer returns the feeling');
}
{
	no warnings 'redefine';
	local *Manager::appointment_writer = sub { return { uuid => 'feel-2' } };
	local *subs::setting_setter = sub { return 1 };
	local *subs::health_subject = sub { return '' };
	my $r = &subs::health_feel_write(undef, { feeling => '', intensity => 10 });
	ok(!$r->{'ok'}, 'a feeling with no name is refused');
	like($r->{'error'}, qr/name/, 'and says why');
}

# Prosody fills the intensity when the words did not, and the features are kept.
{
	no warnings 'redefine';
	my @w;
	local *Manager::appointment_writer = sub { my ($c, $a) = @_; push @w, $a; return { uuid => 'feel-p' }; };
	local *subs::setting_setter = sub { return 1 };
	local *subs::rightNow = sub { 1_764_000_000_000 };
	local *subs::random_string_creator = sub { 'r' x ($_[0] || 11) };
	local *subs::unformat_name = sub { my $s = lc($_[0] // ''); $s =~ s/[^a-z0-9]+/_/g; $s =~ s/^_+|_+$//g; return $s; };
	local *subs::health_person_app = sub { return '' };
	local *subs::health_subject = sub { return '' };
	local *subs::health_feel_calibration = sub { return { a => 0, b => 250, n => 0, source => 'default' } };
	my $r = &subs::health_feel_write(undef, {
		feeling => 'tired', source => 'voice',
		prosody => { ok => 1, rms => 0.2, peak => 0.3, zcr => 0.1, seconds => 1.2, format => 1 },
	});
	ok($r->{'ok'}, 'a feeling with prosody writes');
	my $m = eval { decode_json($w[0]{'measures'}) } || [];
	is($m->[0]{'intensity'}, '50', 'prosody fills an unstated intensity (0.2 rms * 250)');
	my $d = eval { decode_json($w[0]{'data'}) } || {};
	is($d->{'intensity_source'}, 'prosody', 'and the row says where the intensity came from');
	is($d->{'prosody'}{'rms'}, 0.2, 'the features are kept on the row');
}
{
	no warnings 'redefine';
	my @w;
	local *Manager::appointment_writer = sub { my ($c, $a) = @_; push @w, $a; return { uuid => 'feel-q' }; };
	local *subs::setting_setter = sub { return 1 };
	local *subs::rightNow = sub { 1_764_000_000_000 };
	local *subs::random_string_creator = sub { 'r' x ($_[0] || 11) };
	local *subs::unformat_name = sub { my $s = lc($_[0] // ''); $s =~ s/[^a-z0-9]+/_/g; $s =~ s/^_+|_+$//g; return $s; };
	local *subs::health_person_app = sub { return '' };
	local *subs::health_subject = sub { return '' };

	my $r = &subs::health_feel_write(undef, {
		feeling => 'tired', intensity => 90, source => 'voice',
		prosody => { ok => 1, rms => 0.2 },
	});
	my $m = eval { decode_json($w[0]{'measures'}) } || [];
	is($m->[0]{'intensity'}, '90', 'a stated intensity beats prosody');
	my $d = eval { decode_json($w[0]{'data'}) } || {};
	is($d->{'intensity_source'}, 'words', 'and the row says the words set it');
}

# The calibration is a line through the stated (rms, intensity) pairs.
{
	no warnings 'redefine';
	local *subs::rightNow = sub { 2_000_000 };
	local *subs::db_raw = sub {
		return [
			{ measures => '[{"intensity":"30"}]', data => '{"intensity_source":"words","prosody":{"rms":0.1},"person":"cal_a"}' },
			{ measures => '[{"intensity":"55"}]', data => '{"intensity_source":"words","prosody":{"rms":0.2},"person":"cal_a"}' },
			{ measures => '[{"intensity":"80"}]', data => '{"intensity_source":"words","prosody":{"rms":0.3},"person":"cal_a"}' },
			{ measures => '[{"intensity":"100"}]', data => '{"intensity_source":"words","prosody":{"rms":0.4},"person":"cal_a"}' },
		];
	};
	my $cal = &subs::health_feel_calibration('cal_a');
	is($cal->{'source'}, 'fit', 'four stated pairs calibrate the line');
	cmp_ok($cal->{'b'}, '>', 0, 'the slope is positive');
	is($cal->{'n'}, 4, 'the fit counts its pairs');
	my $def = &subs::_feel_fit([ [ 0.1, 30 ] ]);
	is($def->{'source'}, 'default', 'one pair keeps the default line');
	is($def->{'b'}, 250, 'the default slope is 250');
}

# Every voice turn is logged, not only a spoken feeling.
{
	no warnings 'redefine';
	my %store;
	local *subs::setting_grabber = sub { my ($o) = @_; return $store{ $o->{'app'} . '/' . $o->{'setting'} } // '' };
	local *subs::setting_setter = sub { my ($o) = @_; $store{ $o->{'app'} . '/' . $o->{'setting'} } = $o->{'value'}; return 1 };
	local *subs::rightNow = sub { 2_000_000 };

	&subs::health_prosody_log({ ok => 1, rms => 0.10, peak => 0.2, zcr => 0.05, seconds => 1.0, format => 1 }, { ts => 1_000_000, chip_id => 'w' });
	&subs::health_prosody_log({ ok => 1, rms => 0.30, peak => 0.4, zcr => 0.10, seconds => 3.0, format => 1 }, { ts => 1_000_001, chip_id => 'w' });
	is(&subs::health_prosody_log({ ok => 0 }, {}), 0, 'a clip with no reading is not logged');
	my $recent = &subs::health_prosody_recent(0);
	is(scalar @{$recent}, 2, 'the log keeps both turns');
	my $sum = &subs::health_prosody_summary(0);
	is($sum->{'n'}, 2, 'the summary counts the turns');
	is($sum->{'mean_rms'}, 0.2, 'the mean energy is averaged');
	cmp_ok($sum->{'mean_seconds'}, '>', 0, 'and the average length is reported');
}

# ------------------------------------------- the window uses this one copy
my $controller = read_file("$root/lib/JawnOS/Controller/manager_health_app.pm");
unlike($controller, qr/our %health_zone_names/, 'the controller no longer keeps its own zone list');
unlike($controller, qr/our %health_kind_names/, 'nor its own kind list');
unlike($controller, qr/our %health_zone_alias/, 'nor its own alias map');
like($controller, qr/subs::health_zone_names\(\)/, 'it asks the Domain for the zones');
like($controller, qr/subs::health_kind_names\(\)/, 'and the kinds');
like($controller, qr/subs::health_zone_alias\(\)/, 'and the aliases');
is(&subs::health_zone_alias()->{'left_arm'}, 'upper_arm_left', 'the old arm zone maps to its part');

# --------------------------------------------- the voice brain calls the writer
my $ai = read_file("$root/lib/JawnOS/Domain/Ai.pm");
my $feel_at = index($ai, 'health_feel_write');
my $bridge_at = index($ai, '# The app-action bridge');
ok($feel_at >= 0, 'the voice brain names the writer');
ok($bridge_at >= 0 && $feel_at < $bridge_at,
	'and calls it before the media-padlocked app-action bridge');
like($ai, qr/\$meta->\{'prosody'\}\s*=\s*\$p/, 'the ingest keeps the prosody on the turn');
like($ai, qr/prosody => \$meta->\{'prosody'\}/, 'the brain hands prosody to the writer');

done_testing();
