#!/usr/bin/env perl
#
# subtitle_glossary.pl - write or read a show folder's subtitle glossary.
#
#   perl scripts/subtitle_glossary.pl --folder DIR [--force] [--no-ai] [--print] [--json]
#
# The glossary is <DIR>/subtitles.glossary: a visible text file with a one-line
# `prompt:` for the transcription model and `wrong => right` replacements for
# the proper names whisper mishears. The module reads an existing file; only
# --force (or no file at all) asks the model. With --no-ai the model is never
# called and a prompt-only glossary is written, so the script is safe to run on
# a machine with no network.
#
# The model sees only the show title, the episode file names and (optionally) a
# short sample of subtitle text already on disk. Audio and video are never
# opened, encoded or sent. See docs/subtitle-glossary.md.
#
# STDOUT carries the JSON report. --print adds the glossary's own text:
#   --print           text on STDOUT, JSON report on STDERR
#   --print --json    JSON report on STDOUT, text on STDERR
# Exit 0 when the glossary was written or read; 1 on an error.
#
# This file is meant to be called by a person or by the engine. It is
# standalone: the shared helpers come from the domain layer.

use strict;
use warnings;

use FindBin;
use JSON::PP ();
use Encode qw(decode);

# A model's prompt or a show name may carry wide characters. Give both output
# streams a UTF-8 layer so JSON::PP's character string is encoded on the way
# out instead of warning "Wide character in print".
binmode(STDOUT, ':encoding(UTF-8)');
binmode(STDERR, ':encoding(UTF-8)');

my %opt = (
	folder => '', force => 0, no_ai => 0,
	print => 0, json => 0, help => 0, bad => '',
);
for (my $i = 0; $i < @ARGV; $i++) {
	my $arg = $ARGV[$i];
	if ($arg eq '--folder' && defined $ARGV[$i + 1] && length $ARGV[$i + 1]) {
		$opt{'folder'} = $ARGV[++$i];
	}
	elsif ($arg =~ /^--folder=(.*)$/s) {
		$opt{'folder'} = $1;
	}
	elsif ($arg eq '--force') { $opt{'force'} = 1 }
	elsif ($arg eq '--no-ai') { $opt{'no_ai'} = 1 }
	elsif ($arg eq '--print') { $opt{'print'} = 1 }
	elsif ($arg eq '--json')  { $opt{'json'}  = 1 }
	elsif ($arg eq '--help' || $arg eq '-h') { $opt{'help'} = 1 }
	else { $opt{'bad'} = $arg }
}

if ($opt{'help'}) {
	print <<'USAGE';
subtitle_glossary.pl - read or write a show folder's subtitle glossary

  perl scripts/subtitle_glossary.pl --folder DIR [--force] [--no-ai] [--print] [--json]

  --folder DIR  the show folder (the one holding the episodes)
  --force       ask the model even when a glossary already exists
  --no-ai       never call the model; write a prompt-only glossary
  --print       also print the glossary's own text (see the header for streams)
  --json        keep the JSON report on STDOUT when --print is also given
  --help        this text

Writes <DIR>/subtitles.glossary atomically. The model sees the show title,
episode names and an optional short sample of subtitle text; it never sees
audio or video. Exit 0 when the file was written or read, 1 on an error.
USAGE
	exit 0;
}

if (length $opt{'bad'}) {
	&report({ ok => 0, error => 'unknown option: ' . $opt{'bad'} }, 1);
}

# @ARGV is bytes. Decode the folder once so a non-ASCII show name is not
# double-encoded when the JSON report or the file path carries it; a caller
# that already handed us characters (perl -CA) is left alone.
if (length $opt{'folder'} && !utf8::is_utf8($opt{'folder'})) {
	$opt{'folder'} = decode('UTF-8', $opt{'folder'});
}
unless (length $opt{'folder'}) {
	&report({ ok => 0, error => 'no --folder given' }, 1);
}
unless (-d $opt{'folder'}) {
	&report({ ok => 0, folder => $opt{'folder'}, error => 'the show folder is not here' }, 1);
}

# Every require in this tree is cwd-relative, so run from the tree root.
chdir "$FindBin::Bin/.." or &report({ ok => 0, error => 'cannot find the jawnos root' }, 1);
require './perl/subroutines.pl';

my $generated = &subs::subtitle_glossary_generate(
	$opt{'folder'},
	{ force => $opt{'force'}, no_ai => $opt{'no_ai'} },
);
$generated->{'folder'} = $opt{'folder'};

my $path  = $generated->{'path'} // '';
my $ready = length $path && -e $path ? 1 : 0;

my $report = JSON::PP->new->canonical->pretty->encode($generated);
if ($opt{'print'}) {
	my $text = &subs::subtitle_glossary_file_text({
		prompt       => $generated->{'prompt'} // '',
		replacements => $generated->{'replacements'} || {},
	});
	if ($opt{'json'}) {
		print $report;
		print STDERR $text;
	}
	else {
		print $text;
		print STDERR $report;
	}
}
else {
	print $report;
}

exit($ready ? 0 : 1);

# The JSON report, printed once, then exit. Used before the app is loaded.
sub report {
	my ($data, $code) = @_;
	print JSON::PP->new->canonical->pretty->encode($data);
	exit $code;
}
