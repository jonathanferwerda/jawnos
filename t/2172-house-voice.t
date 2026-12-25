# tests-for: qa/voice/voice_corpus.json qa/voice/fallback_inventory.json scripts/voice_charm_eval.pl docs/house-voice.md docs/ferwerda-charm-roadmap.md public/js/manager/embedded/06_prompt_calibration.js public/js/manager/help/01_music_speech.js public/js/manager/help/02_converse_coding_wiring.js lib/JawnOS/Controller/manager_help.pm t/751-phone-prosody.t t/753-embedded-prompt-ui.t t/660-guide-confirm-resume.t t/661-guide-music-resume.t perl/help/topics_devices.pl t/2172-house-voice.t
# covers:    Ferwerda Charm Slice 4: the curated house voice corpus, the
#            advisory label evaluator (flat/corporate/verbose/cruel/on_brand),
#            the canonical no-usable-speech line with retry and text path, the
#            inventory of high-value fallback moments, and the copy synced into
#            the embedded pin editor, Guide listen/transcription and Music voice
#            paths plus the help topic.

use strict;
use warnings;
use utf8;

use Cwd qw(abs_path);
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use FindBin;
use JSON::PP ();
use Test::More;

my $root = abs_path("$FindBin::Bin/..");
sub read_utf8 {
	my ($path) = @_;
	my $text = read_file($path);
	utf8::decode($text);
	return $text;
}
my $script = "$root/scripts/voice_charm_eval.pl";
ok(-f $script, 'scripts/voice_charm_eval.pl exists');
is(system($^X, '-c', $script), 0, 'the evaluator compiles');

sub run_eval {
	my (@args) = @_;
	my $cmd = join(' ', $^X, $script, map { "'$_'" } @args);
	my $out = `$cmd 2>&1`;
	return ($? >> 8, $out);
}

# --- the curated corpus ------------------------------------------------------
my ($rc, $out) = run_eval('--json');
is($rc, 0, 'corpus evaluation exits 0');
my $doc = eval { JSON::PP->new->utf8->decode($out) };
is(ref $doc, 'HASH', 'the evaluation prints one JSON object');
is($doc->{'mode'}, 'corpus', 'in corpus mode');
ok($doc->{'advisory'}, 'the evaluation marks itself advisory');
is($doc->{'summary'}{'total'}, 20, 'twenty curated lines');
is($doc->{'summary'}{'matched'}, 20, 'every curated line matches its label');
my %labels = map { ($_->{'expected'} => 1) } @{ $doc->{'entries'} };
for my $label (qw(voice_flat voice_corporate voice_verbose voice_cruel voice_on_brand)) {
	ok($labels{$label}, "the corpus covers $label");
}

my ($no_speech) = grep { ($_->{'id'} // '') eq 'onbrand/no-speech' } @{ $doc->{'entries'} };
ok($no_speech, 'the canonical no-speech line is in the corpus');
is($no_speech->{'advisory'}, 'voice_on_brand', 'and evaluates as on brand');
like($no_speech->{'why'} // '', qr/retry.*text/i, 'with the retry and text path noted');
my ($bare) = grep { ($_->{'id'} // '') eq 'cruel/mumbling-bare' } @{ $doc->{'entries'} };
ok($bare, 'the unbounded mumbling line is a negative example');
is($bare->{'advisory'}, 'voice_cruel', 'a bare mumble without a next step is cruel, not on brand');

# --- single-line classification ---------------------------------------------
for my $case (
	[ 'No Guide model is set. Pick one under Configure, Plat, then try again.', 'voice_on_brand', 'a plain specific line is on brand without a joke' ],
	[ 'An error occurred.', 'voice_flat', 'a bare failure is flat' ],
	[ 'You are stupid.', 'voice_cruel', 'an insult aimed at the person is cruel' ],
	[ 'We apologize for the inconvenience. Unfortunately, we are unable to complete your request at this time.', 'voice_corporate', 'corporate apology is corporate' ],
) {
	my ($trc, $tout) = run_eval('--text', $case->[0], '--json');
	is($trc, 0, 'text mode exits 0');
	my $t = eval { JSON::PP->new->utf8->decode($tout) };
	is($t->{'label'}, $case->[1], $case->[2]);
}

# --- advisory: a mismatch is reported, never blocking ------------------------
my $dir = tempdir(CLEANUP => 1);
write_file("$dir/mismatch.json", JSON::PP->new->utf8->encode({
	entries => [ {
		id => 'mismatch', label => 'voice_flat',
		text => 'No Guide model is set. Pick one under Configure, Plat, then try again.',
	} ],
}));
($rc, $out) = run_eval('--corpus', "$dir/mismatch.json", '--json');
is($rc, 0, 'a label mismatch still exits 0 (advisory only)');
my $m = eval { JSON::PP->new->utf8->decode($out) };
is($m->{'entries'}[0]{'match'}, JSON::PP::false, 'the mismatch is reported');
is($m->{'entries'}[0]{'advisory'}, 'voice_on_brand', 'and the advisory label is shown');

# --- the fallback inventory --------------------------------------------------
($rc, $out) = run_eval('--inventory', '--json');
is($rc, 0, 'inventory evaluation exits 0');
my $inv = eval { JSON::PP->new->utf8->decode($out) };
is(ref $inv, 'HASH', 'the inventory prints JSON');
is_deeply($inv->{'missing_moments'}, [], 'every required moment is inventoried');
my %required = map { ($_->{'moment'} => 1) } @{ $inv->{'moments'} };
for my $moment ('misunderstood prompt', 'no usable speech', 'no model selected',
	'remote machine offline/error', 'timeout', 'permission denied', 'playback failure') {
	ok($required{$moment}, "the inventory covers $moment");
}
for my $row (@{ $inv->{'moments'} }) {
	ok(($row->{'disposition'} // '') =~ /^(?:house_voice|accepted)$/,
		"$row->{'moment'} has a disposition");
	ok(length($row->{'why'} // ''), "$row->{'moment'} carries a reason");
	ok($row->{'file_exists'}, "$row->{'file'} exists");
	ok($row->{'text_found'}, "$row->{'file'} carries the inventoried text");
}

# --- the canonical line is mirrored by both helpers --------------------------
my $line = "You're just mumbling — no usable words in that clip. Try again, or type it.";
my $mh = read_utf8("$root/lib/JawnOS/Controller/manager_help.pm");
my $js = read_utf8("$root/public/js/manager/help/02_converse_coding_wiring.js");
like($mh, qr/sub help_voice_no_speech_line\b/, 'the server helper is defined');
like($mh, qr/help_voice_no_speech_line\(\)/, 'the listen route uses the helper');
like($js, qr/function helpVoiceNoSpeechLine\(\)/, 'the browser helper is defined');
like($mh, qr/\Q$line\E/, 'the server carries the canonical line');
like($js, qr/\Q$line\E/, 'the browser carries the canonical line');
unlike($mh, qr/I could not make out any words/, 'the old no-words line is gone');
unlike($js, qr/I could not make out any words/, 'and the browser fallback no longer carries it');

# --- the copy landed in the high-value surfaces ------------------------------
my $prompt_js = read_utf8("$root/public/js/manager/embedded/06_prompt_calibration.js");
like($prompt_js, qr/That prompt did not compile into an action\./,
	'the pin editor says the prompt did not compile');
like($prompt_js, qr/No Guide model is set\. Pick one under Configure, Plat, then try again\./,
	'and the no-model copy names Configure, Plat');
unlike($prompt_js, qr/I did not understand that prompt\./, 'the flat prompt refusal is gone');
my $music = read_utf8("$root/public/js/manager/help/01_music_speech.js");
like($music, qr/I asked the player to play, but it stayed paused\. Try again\./,
	'the music resume copy names the paused player and the retry');
my $help = read_utf8("$root/perl/help/topics_devices.pl");
like($help, qr/If a clip comes back as mumbling - no usable words - the Guide says so once and offers both a retry and typing the request instead/,
	'the Guide help topic explains the no-usable-speech line and its limits');
like($help, qr/never for an accent, a stutter or a request it misunderstood/,
	'and says when the line must not be used');

# --- docs keep the boundary and the evaluator --------------------------------
my $house = read_utf8("$root/docs/house-voice.md");
like($house, qr/never at identity,\s+speech, ability, accent or knowledge/s,
	'the house voice doc states the boundary');
like($house, qr/scripts\/voice_charm_eval\.pl/, 'the doc names the evaluator');
like($house, qr/advisory only/i, 'and that it is advisory only');
like(read_utf8("$root/docs/ferwerda-charm-roadmap.md"), qr/Slice 4.*\n/s,
	'the charm roadmap keeps the slice record');

done_testing();
