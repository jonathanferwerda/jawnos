# tests-for: lib/JawnOS/Domain/SubtitleGlossary.pm scripts/subtitle_glossary.pl lib/JawnOS/Domain/Loader.pm
# covers:    A per-show subtitle glossary: the plain text file beside the
#            episodes, the prompt and `wrong => right` parser/writer, the
#            generated fallback and the model-backed generation with strict
#            validation, cue-text-only application, the read-or-generate cache,
#            the domain loader entries and the by-hand script's flags.

use strict;
use warnings;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use Encode qw(decode);
use File::Path qw(make_path);
use File::Slurp qw(read_file);
use File::Temp qw(tempdir);
use JSON::PP ();
use RepoSource;

my $root = repo_root();
require JawnOS::Domain::Loader;
require "$root/lib/JawnOS/Domain/SubtitleGlossary.pm";

sub write_bytes {
	my ($path, $text) = @_;
	my $bytes = $text;
	utf8::encode($bytes) if utf8::is_utf8($bytes);
	open(my $fh, '>:raw', $path) or die "$path: $!";
	print {$fh} $bytes;
	close($fh);
	return $path;
}

sub read_text {
	my ($path) = @_;
	open(my $fh, '<:raw', $path) or return undef;
	local $/;
	my $bytes = <$fh>;
	close($fh);
	$bytes = '' unless defined $bytes;
	my $text = eval { decode('UTF-8', $bytes) };
	return defined $text ? $text : $bytes;
}

sub make_show {
	my ($base, $name, @episodes) = @_;
	my $dir = "$base/$name";
	make_path($dir);
	for my $episode (@episodes) {
		write_bytes("$dir/$episode", 'x');
	}
	return $dir;
}

# --- path, parse, write, read ------------------------------------------------
my $tmp = tempdir(CLEANUP => 1);
my $show = make_show($tmp, 'Star Trek The Next Generation', 'S01E01.mkv', 'S01E02.mkv');

is(subs::subtitle_glossary_path($show), "$show/subtitles.glossary",
	'a glossary sits beside the episodes, spaces and all');
is(subs::subtitle_glossary_path(''), '', 'no folder has no path');

my $raw = <<'GLOSSARY';
# JawnOS subtitle glossary
# a comment with Wolf in it

prompt: Star Trek: The Next Generation. Captain Jean-Luc Picard, Commander William Riker, Lieutenant Worf.
Wolf => Worf
  Rieker   =>   Riker
Wolf => Worf
Bad => Bad
=> nobody
nobody =>
GLOSSARY
my $parsed = subs::subtitle_glossary_parse($raw);
is($parsed->{'prompt'},
	'Star Trek: The Next Generation. Captain Jean-Luc Picard, Commander William Riker, Lieutenant Worf.',
	'the prompt line is read');
is_deeply($parsed->{'replacements'}, { Wolf => 'Worf', Rieker => 'Riker' },
	'whole replacement lines are read; identity and empty pairs are dropped');

my $file_text = subs::subtitle_glossary_file_text($parsed);
like($file_text, qr/\A# JawnOS subtitle glossary\n/, 'the file starts with a comment header');
like($file_text, qr/^prompt: Star Trek: The Next Generation\./m, 'the prompt is written back');
like($file_text, qr/^Rieker => Riker$/m, 'replacements are written back');
like($file_text, qr/^Wolf => Worf$/m, 'with their canonical spelling');
is_deeply(subs::subtitle_glossary_parse($file_text), $parsed,
	'parse -> file text -> parse is a round trip');

my $utf8 = subs::subtitle_glossary_parse("prompt: Deep Space Nine - Zoë\nZoey => Zoë\n");
is($utf8->{'replacements'}->{'Zoey'}, 'Zoë', 'UTF-8 values survive the parser');

my $show_glossary = "$show/subtitles.glossary";
write_bytes($show_glossary, $file_text);
my $read = subs::subtitle_glossary_read($show);
is($read->{'source'}, 'file', 'an existing file is read as source file');
is($read->{'path'}, $show_glossary, 'the path is reported');
is($read->{'error'}, '', 'a readable file has no error');
is_deeply($read->{'replacements'}, { Wolf => 'Worf', Rieker => 'Riker' }, 'its replacements are read');

my $none = subs::subtitle_glossary_read("$tmp/No Glossary");
is($none->{'source'}, 'none', 'a folder with no glossary answers none');
is($none->{'error'}, '', 'and that is not an error');
is_deeply($none->{'replacements'}, {}, 'with no replacements');

# --- applying to VTT cue text only -------------------------------------------
my $vtt = <<'VTT';
WEBVTT
Kind: captions
Language: en

NOTE Wolf is not the captain of this ship

1
00:00:01.000 --> 00:00:02.000
Wolf meets Rieker.

2
00:00:03.000 --> 00:00:04.000
Wolfgang and wolf stay put.

00:00:05.000 --> 00:00:06.000
Rieker, report to the bridge.
VTT
my $applied = subs::subtitle_glossary_apply($show, $vtt);
like($applied, qr/^Worf meets Riker\.$/m, 'cue text replacements are case-sensitive and whole-word');
unlike($applied, qr/^Wolf meets Rieker\.$/m, 'the misspelling is gone from cue text');
like($applied, qr/Wolfgang and wolf stay put\./, 'whole-word matching leaves Wolfgang and lowercase wolf alone');
like($applied, qr/^WEBVTT$/m, 'the WEBVTT header is preserved');
like($applied, qr/^Kind: captions$/m, 'header metadata is preserved');
like($applied, qr/^NOTE Wolf is not the captain of this ship$/m, 'a NOTE block is preserved untouched');
like($applied, qr/^00:00:01\.000 --> 00:00:02\.000$/m, 'a timestamp line is preserved');
like($applied, qr/^1$/m, 'a cue identifier is preserved');
is((subs::subtitle_glossary_apply($show, $vtt) =~ tr/\n//), ($vtt =~ tr/\n//),
	'line count is unchanged');

my $crlf = "WEBVTT\r\n\r\n00:00:01.000 --> 00:00:02.000\r\nWolf runs.\r\n";
my $crlf_out = subs::subtitle_glossary_apply($show, $crlf);
like($crlf_out, qr/^Worf runs\.\r$/m, 'CRLF cue text is replaced');
like($crlf_out, qr/\r\n/, 'CRLF line endings are preserved');

my $bare = "WEBVTT\n\n00:00:01.000 --> 00:00:02.000\nWolf runs.\n";
is(subs::subtitle_glossary_apply("$tmp/No Glossary", $bare), $bare,
	'with no glossary the text is returned unchanged');
is(subs::subtitle_glossary_apply($show, ''), '', 'empty text stays empty');

# --- generation: --no-ai fallback --------------------------------------------
my $ds9 = make_show($tmp, 'Deep Space Nine', 'S01E01.mkv', 'S01E02.mkv');
my $no_ai = subs::subtitle_glossary_generate($ds9, { no_ai => 1 });
is($no_ai->{'ok'}, 1, '--no-ai writes a glossary');
is($no_ai->{'ai'}, 0, 'without asking a model');
is($no_ai->{'fallback'}, 1, 'and names it a fallback');
is($no_ai->{'source'}, 'generated', 'the source is generated');
like($no_ai->{'prompt'}, qr/Deep Space Nine/, 'the prompt names the show');
is_deeply($no_ai->{'replacements'}, {}, 'the fallback has no replacements');
ok(-e "$ds9/subtitles.glossary", 'the file exists');
opendir(my $ds9_dh, $ds9) or die "$ds9: $!";
my @ds9_entries = grep { /^subtitles\.glossary\.tmp\./ } readdir($ds9_dh);
closedir($ds9_dh);
is(scalar @ds9_entries, 0, 'no temporary file is left behind');

my $ds9_read = subs::subtitle_glossary_read($ds9);
is($ds9_read->{'source'}, 'file', 'the fallback file can be read back');
like($ds9_read->{'prompt'}, qr/Deep Space Nine/, 'with the same prompt');

# --- generation: a failing model still writes a useful fallback --------------
my $failing = make_show($tmp, 'Failure Show', 'Episode One.mkv');
{
	local *subs::ai_chat_role = sub { return (undef, 'no chatbot_model is set') };
	my $failed = subs::subtitle_glossary_generate($failing, { force => 1 });
	is($failed->{'ok'}, 0, 'a model failure reports ok 0');
	is($failed->{'ai'}, 0, 'and says no model answered');
	like($failed->{'error'}, qr/no chatbot_model is set/, 'the error is the model error');
	like($failed->{'prompt'}, qr/Failure Show/, 'but the prompt still names the show');
	ok(-e "$failing/subtitles.glossary", 'and the fallback file is written');
	is_deeply($failed->{'replacements'}, {}, 'with no replacements');
}

# --- generation: a strict JSON answer is validated and written ----------------
my $success = make_show($tmp, 'Success Show', 'Pilot.mkv');
my $answer = JSON::PP->new->canonical->encode({
	prompt => 'Success Show. Captain Jane Doe and Commander John Roe.',
	replacements => {
		Wolf         => 'Worf',
		Rieker       => 'Riker',
		the          => 'teh',
		and          => '&',
		Same         => 'Same',
		''           => 'nobody',
		'Jain Doe'   => 'Jane Doe',
	},
});
my $calls = 0;
{
	local *subs::ai_chat_role = sub {
		$calls++;
		return ($answer, undef);
	};
	my $generated = subs::subtitle_glossary_generate($success, { force => 1 });
	is($calls, 1, 'the model is called once');
	is($generated->{'ok'}, 1, 'a valid JSON answer is accepted');
	is($generated->{'ai'}, 1, 'and is marked as a model answer');
	is($generated->{'fallback'}, 0, 'not a fallback');
	is($generated->{'prompt'}, 'Success Show. Captain Jane Doe and Commander John Roe.',
		'the prompt is kept');
	is_deeply($generated->{'replacements'},
		{ Wolf => 'Worf', Rieker => 'Riker', 'Jain Doe' => 'Jane Doe' },
		'stopwords, identity and empty pairs are dropped');
	like(read_text("$success/subtitles.glossary"), qr/^Wolf => Worf$/m,
		'the validated answer is on disk');
}

# --- generation: the caps -----------------------------------------------------
my $caps = make_show($tmp, 'Caps Show', 'One.mkv');
my %many = map { ('Bad' . $_) => ('Good' . $_) } (1 .. 50);
my $caps_answer = JSON::PP->new->canonical->encode({
	prompt => ('x' x 2000),
	replacements => \%many,
});
{
	local *subs::ai_chat_role = sub { return ($caps_answer, undef) };
	my $capped = subs::subtitle_glossary_generate($caps, { force => 1 });
	is(length $capped->{'prompt'}, 1200, 'the prompt is capped at 1200 characters');
	is(scalar keys %{ $capped->{'replacements'} }, 40, 'the replacements are capped at 40');
}

# --- generation: the variant instruction reaches the model -------------------
my $variant_show = make_show($tmp, 'Variant Show', 'Pilot.mkv');
my ($sent_system, $sent_user) = ('', '');
{
	local *subs::ai_chat_role = sub {
		my ($role, $messages) = @_;
		($sent_system, $sent_user) = map { $_->{'content'} } @{$messages};
		return ('{"prompt":"Variant Show.","replacements":{"Wolf":"Worf"}}', undef);
	};
	subs::subtitle_glossary_generate($variant_show, { force => 1 });
}
like($sent_user, qr/1-3 likely ASR/i, 'the ask requires 1-3 likely ASR misspellings');
like($sent_user, qr/Worf:\s*Wolf/, 'with a Worf -> Wolf example');
like($sent_user, qr/Ryker,\s*Reiker,\s*riker/, 'and Riker variants including a lowercase one');
like($sent_user, qr/Geordi:\s*Jordi/, 'and a Geordi -> Jordi example');
like($sent_user, qr/lowercase/i, 'lowercase variants are called out');
like($sent_user, qr/existing subtitle names/i, 'the existing subtitle names are evidence');
like($sent_user, qr/1200/, 'the prompt cap is still stated');
like($sent_user, qr/at or under 40/, 'the replacement cap is still stated');
like($sent_user, qr/empty/i, 'an empty map is still allowed');
like($sent_system, qr/strict JSON/i, 'the strict-JSON contract is unchanged');

# --- read-or-generate: the file is the cache ---------------------------------
my $cache = make_show($tmp, 'Cache Show', 'One.mkv');
my $cache_calls = 0;
{
	local *subs::ai_chat_role = sub {
		$cache_calls++;
		return ('{"prompt":"Cache Show.","replacements":{"Woolf":"Wolf"}}', undef);
	};
	my $first = subs::subtitle_glossary_for($cache);
	is($first->{'source'}, 'generated', 'the first call for a folder generates');
	is($cache_calls, 1, 'and asks the model once');
	my $second = subs::subtitle_glossary_for($cache);
	is($second->{'source'}, 'file', 'the second call reads the file it wrote');
	is($cache_calls, 1, 'so a season does not ask again');
	is_deeply($second->{'replacements'}, { Woolf => 'Wolf' }, 'the cached replacements are read');
}
is(subs::subtitle_glossary_apply($cache, "WEBVTT\n\n00:00:01.000 --> 00:00:02.000\nWoolf runs.\n"),
	"WEBVTT\n\n00:00:01.000 --> 00:00:02.000\nWolf runs.\n",
	'a generated glossary applies to the next transcript');

# --- the loader --------------------------------------------------------------
for my $name (qw(
	subtitle_glossary_path subtitle_glossary_read subtitle_glossary_parse
	subtitle_glossary_file_text subtitle_glossary_generate
	subtitle_glossary_for subtitle_glossary_apply
	_subtitle_glossary_text _subtitle_glossary_normalize _subtitle_glossary_write
	_subtitle_glossary_decode_json _subtitle_glossary_show_title
	_subtitle_glossary_episode_names _subtitle_glossary_sample_names
	_subtitle_glossary_seed
)) {
	ok(subs::provides($name), "$name is in the domain loader");
}
my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like($loader, qr/JawnOS::Domain::SubtitleGlossary' for qw\([^)]*\bsubtitle_glossary_for\b/s,
	'the loader names Domain::SubtitleGlossary');

# --- the script --------------------------------------------------------------
my $script = read_file("$root/scripts/subtitle_glossary.pl");
for my $flag (qw(--folder --force --no-ai --print --json)) {
	like($script, qr/\Q$flag\E/, "the script accepts $flag");
}
like($script, qr{subtitle_glossary_generate}, 'the script calls the domain generator');
like($script, qr{require '\./perl/subroutines\.pl'}, 'the script loads the tree it sits in');
like($script, qr/exit\(\$ready \? 0 : 1\)/, 'the script exits on whether the file is there');
like($script, qr/binmode\(STDOUT, ':encoding\(UTF-8\)'\)/,
	'the script gives STDOUT a UTF-8 layer before printing');

# --- the script prints valid UTF-8 even for a wide prompt --------------------
# The script requires the whole app for its helpers, which needs config.json.
# Preload the domain layer and mark the app require satisfied so this run stays
# hermetic; -CA makes the folder argument a decoded (wide) string, the shape a
# model-returned prompt has, so printing it would warn without the UTF-8 layer.
my $run_name_bytes = "Zo\x{c3}\x{ab} \x{e5}\x{a1}\x{94} Show";
my $run_name = decode('UTF-8', $run_name_bytes);
my $run_show = "$tmp/$run_name_bytes";
make_path($run_show);
write_bytes("$run_show/S01E01.mkv", 'x');
my $preload = "$tmp/preload-stub";
make_path($preload);
write_bytes("$preload/Preload.pm", <<'PRELOAD');
package Preload;
use strict;
use warnings;
BEGIN {
	require JawnOS::Domain::Loader;
	require JawnOS::Domain::SubtitleGlossary;
	$INC{'./perl/subroutines.pl'} = 1;
}
1;
PRELOAD

my $run_err = "$tmp/glossary-stderr.txt";
open(my $err_fh, '>', $run_err) or die "$run_err: $!";
require IPC::Open3;
my $pid = IPC::Open3::open3(my $in, my $out, $err_fh,
	$^X, '-CA', "-I$root/lib", "-I$preload", '-MPreload',
	"$root/scripts/subtitle_glossary.pl", '--folder', $run_show, '--no-ai');
close($in);
my $stdout = do { local $/; <$out> };
close($out);
waitpid($pid, 0);
my $code = $? >> 8;
close($err_fh);

is($code, 0, 'the script exits 0 for a --no-ai glossary');
my $stderr = read_text($run_err) // '';
unlike($stderr, qr/Wide character in print/, 'printing a wide prompt no longer warns');
my $stdout_text = eval { decode('UTF-8', $stdout // '') };
ok(defined $stdout_text, 'the JSON report is valid UTF-8');
my $report = eval { JSON::PP->new->decode($stdout_text // '') };
is(ref $report, 'HASH', 'the report is JSON with the same shape');
is($report->{'prompt'}, $run_name, 'the wide prompt survives the JSON output');
is($report->{'ok'}, 1, 'the report says the glossary was written');

is(subs::subtitle_glossary_read($run_show)->{'prompt'}, $run_name,
	'the written glossary holds the same wide prompt');

done_testing();
