#!/usr/bin/perl
# media_agent.pl - the house-side bridge for the MCP server's jawnos_media tool.
#
#   perl scripts/media_agent.pl --request FILE --result FILE
#
# Reads one JSON request { op, path, question?, language?, frames?, ocr?,
# max_seconds?, max_text?, base64? } and writes one JSON result to FILE.
# Ops:
#   vision        prepare an image and describe it through the Vision role
#   video_vision  sample frames from a video into a contact sheet and describe it
#   transcribe    transcribe an audio file or a video's audio track locally
#   probe         media metadata only (never boots the house)
#   inspect       full media_agent_inspect (boots the house for Vision/transcription)
#
# The result goes to FILE so boot warnings on stderr or house logging cannot
# corrupt the answer the MCP server parses (the same shape as
# scripts/agent_subagent.pl). Boots the house (perl/Manager.pl with PURPOSE
# empty) only for the ops that need the Vision role or the speech engines.
#
# Exit: 0 ok, 1 the call failed (error in the result file), 2 usage.
use strict;
use warnings;
use utf8;

binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');

use Cwd qw(abs_path);
use FindBin qw($RealBin);
use Getopt::Long qw(GetOptions);
use JSON::PP ();

my ($request_path, $result_path, $help);
GetOptions(
	'request=s' => \$request_path,
	'result=s'  => \$result_path,
	'help|h'    => \$help,
) or exit 2;
if ($help || !defined $request_path || !length $request_path
	|| !defined $result_path || !length $result_path) {
	print STDERR "usage: perl scripts/media_agent.pl --request FILE --result FILE\n";
	exit 2;
}

my $JSON = JSON::PP->new->utf8->canonical;

sub emit_result {
	my ($href) = @_;
	my $bytes = $JSON->encode($href) . "\n";
	my $tmp = "$result_path.tmp.$$";
	open(my $fh, '>:raw', $tmp) or return 0;
	my $ok = print $fh $bytes;
	$ok = close($fh) && $ok;
	unless ($ok && rename($tmp, $result_path)) {
		unlink $tmp;
		return 0;
	}
	return 1;
}

sub fail_result {
	my ($msg) = @_;
	$msg = 'the media bridge failed' unless defined $msg && length $msg;
	$msg =~ s/\s+$//;
	emit_result({ ok => 0, error => $msg, sections => [], notes => [] });
	exit 1;
}

sub as_bool {
	my ($v, $default) = @_;
	return $default unless defined $v && !ref $v;
	return 0 if "$v" =~ /^(?:0|false|no|off)\z/i;
	return 1 if "$v" =~ /^(?:1|true|yes|on)\z/i;
	return $default;
}

sub boot_house {
	my $home = $ENV{'JAWNOS_MEDIA_HOME'};
	$home = "$RealBin/.." unless defined $home && length $home && -d $home;
	$home = abs_path($home) if defined $home && length $home;
	my $repo = defined $home && length $home ? $home : abs_path("$RealBin/..");
	chdir($repo) or return (0, "cannot chdir to $repo: $!");
	$ENV{'PURPOSE'} = '';
	my $booted = eval { require './perl/Manager.pl'; 1 };
	return (0, 'no house here (perl/Manager.pl did not load): ' . ($@ || 'unknown error')) unless $booted;
	return (1, undef);
}

my $raw = '';
{
	open(my $rfh, '<:raw', $request_path) or fail_result("cannot read request: $!");
	local $/;
	$raw = <$rfh> // '';
	close $rfh;
}
my $req = eval { $JSON->decode($raw) };
fail_result('request is not a JSON object') unless ref $req eq 'HASH';
my $op = (defined $req->{'op'} && !ref $req->{'op'}) ? "$req->{'op'}" : 'inspect';
my $path = (defined $req->{'path'} && !ref $req->{'path'}) ? "$req->{'path'}" : '';
fail_result('request needs a path') unless length $path;
fail_result("no such file: $path") unless -f $path;

my $need_house = $op eq 'vision' || $op eq 'video_vision' || $op eq 'transcribe' || $op eq 'inspect';
if ($need_house) {
	my ($ok, $err) = boot_house();
	fail_result($err) unless $ok;
}
my $load_ok = eval { require './lib/JawnOS/Domain/Loader.pm'; 1 };
# The loader is booted by Manager.pl with the house; a probe run loads the
# module directly so metadata never needs the house.
unless ($need_house && $load_ok) {
	my $mod = "$RealBin/../lib/JawnOS/Domain/MediaAgent.pm";
	my $loaded = eval { require $mod; 1 };
	fail_result("cannot load MediaAgent: $@") unless $loaded;
}
unless (defined &subs::media_agent_probe) {
	my $loaded = eval { require "$RealBin/../lib/JawnOS/Domain/MediaAgent.pm"; 1 };
	fail_result("cannot load MediaAgent: $@") unless $loaded;
}

my $question = (defined $req->{'question'} && !ref $req->{'question'}) ? "$req->{'question'}" : '';
my $language = (defined $req->{'language'} && !ref $req->{'language'} && $req->{'language'} =~ /^[a-z]{2,3}$/)
	? "$req->{'language'}" : 'en';
my $frames = (defined $req->{'frames'} && !ref $req->{'frames'} && $req->{'frames'} =~ /^\d+$/)
	? $req->{'frames'} + 0 : 9;
my $max_seconds = (defined $req->{'max_seconds'} && !ref $req->{'max_seconds'} && $req->{'max_seconds'} =~ /^\d+$/)
	? $req->{'max_seconds'} + 0 : 0;
my $max_text = (defined $req->{'max_text'} && !ref $req->{'max_text'} && $req->{'max_text'} =~ /^\d+$/)
	? $req->{'max_text'} + 0 : 20000;

my %res;
if ($op eq 'probe') {
	my $p = &subs::media_agent_probe($path);
	%res = ( ok => ref $p eq 'HASH' && $p->{'ok'} ? 1 : 0, op => 'probe', probe => $p,
		error => (ref $p eq 'HASH' ? $p->{'error'} : 'probe failed') );
}
elsif ($op eq 'vision') {
	my $grab = &subs::media_agent_image_grab($path);
	fail_result('image preview failed: ' . ($grab->{'error'} // 'unknown error'))
		unless ref $grab eq 'HASH' && $grab->{'ok'};
	my $text = &subs::media_agent_image_describe($grab, { question => $question, ocr => 0 });
	%res = ( ok => 1, op => 'vision', text => $text, width => $grab->{'width'}, height => $grab->{'height'} );
}
elsif ($op eq 'video_vision') {
	my $grab = &subs::media_agent_video_frames($path, { frames => $frames });
	fail_result('video frames failed: ' . ($grab->{'error'} // 'unknown error'))
		unless ref $grab eq 'HASH' && $grab->{'ok'};
	my $text = &subs::media_agent_image_describe($grab, { question => $question, ocr => 0, context => 'video_frames' });
	%res = ( ok => 1, op => 'video_vision', text => $text, frames => $grab->{'frames'}, duration => $grab->{'duration'} );
}
elsif ($op eq 'transcribe') {
	my $tr = &subs::media_agent_transcribe($path, { language => $language, max_seconds => $max_seconds });
	%res = ( ok => (ref $tr eq 'HASH' && $tr->{'ok'} ? 1 : 0), op => 'transcribe',
		text => (ref $tr eq 'HASH' ? ($tr->{'text'} // '') : ''),
		engine => (ref $tr eq 'HASH' ? ($tr->{'engine'} // '') : ''),
		notes => (ref $tr eq 'HASH' ? ($tr->{'notes'} || []) : []),
		error => (ref $tr eq 'HASH' ? ($tr->{'error'} // '') : 'transcription failed') );
}
elsif ($op eq 'inspect') {
	my $r = &subs::media_agent_inspect($path, {
		describe => (as_bool($req->{'describe'}, 1) ? 1 : 0),
		transcribe => (as_bool($req->{'transcribe'}, 1) ? 1 : 0),
		ocr => (as_bool($req->{'ocr'}, 1) ? 1 : 0),
		question => $question,
		language => $language,
		frames => $frames,
		max_seconds => $max_seconds,
		max_text => $max_text,
		base64 => (as_bool($req->{'base64'}, 0) ? 1 : 0),
	});
	%res = ( ok => (ref $r eq 'HASH' && $r->{'ok'} ? 1 : 0), op => 'inspect',
		kind => (ref $r eq 'HASH' ? $r->{'kind'} : ''), mime => (ref $r eq 'HASH' ? $r->{'mime'} : ''),
		bytes => (ref $r eq 'HASH' ? $r->{'bytes'} : 0),
		lines => (ref $r eq 'HASH' ? ($r->{'lines'} || []) : []),
		sections => (ref $r eq 'HASH' ? ($r->{'sections'} || []) : []),
		notes => (ref $r eq 'HASH' ? ($r->{'notes'} || []) : []),
		text => (ref $r eq 'HASH' ? ($r->{'text'} // '') : ''),
		transcript => (ref $r eq 'HASH' ? ($r->{'transcript'} // '') : ''),
		error => (ref $r eq 'HASH' ? ($r->{'error'} // '') : 'inspect failed'),
		rendered => (ref $r eq 'HASH' && $r->{'ok'} ? &subs::media_agent_render($r) : ''),
	);
}
else {
	fail_result("unknown media op '$op'");
}

emit_result(\%res) or fail_result("cannot write result to $result_path");
exit($res{'ok'} ? 0 : 1);
