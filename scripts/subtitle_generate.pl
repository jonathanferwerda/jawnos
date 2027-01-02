#!/usr/bin/perl
#
# subtitle_generate.pl - write the missing WebVTT sidecars for a show folder.
#
# The Music player's Generate subtitles button and its Always mode both end up
# here, through the detached runner. For each episode the sidecar is kept if it
# is already good, extracted from a text subtitle stream the container carries,
# or transcribed with whisper.cpp when it carries none. Image subtitles (PGS,
# VobSub, DVB, XSUB) are not extracted: they carry pictures, not text, and the
# browser cannot read a webvtt made from them.
#
# STDOUT carries one JSON report at the end. STDERR carries one JSON progress
# object per line when --progress is given, so the job that reads the pipe can
# move the player's bar while an episode is still being transcribed.
#
#   perl scripts/subtitle_generate.pl --json --progress [--file FILE] [--force] DIR
#
# --force (or --regenerate) ignores an existing sidecar and runs the episode
# again. A new file is written to a temporary name and renamed over the old one
# only after it validates, so a failed regeneration leaves the old sidecar in
# place.
#
# This file is meant to be called by the Music server (or by a person by hand).
# It is standalone: the shared helpers come from the domain layer.

use strict;
use warnings;

use File::Basename qw(basename);
use Getopt::Long qw(GetOptionsFromArray);
use JSON::PP ();
use FindBin;

chdir "$FindBin::Bin/.." or die "cannot find the jawnos root: $!";
require './perl/subroutines.pl';

my %opt = (json => 0, progress => 0, file => '', force => 0);
my @args = @ARGV;
my $parsed = GetOptionsFromArray(\@args, \%opt, 'json', 'progress', 'file=s', 'force', 'regenerate');
unless ($parsed) { &emit({ ok => 0, error => 'bad options' }, 2) }
$opt{'force'} = 1 if $opt{'regenerate'};
my $folder = $args[0] // '';
unless (length $folder && -d $folder) {
	&emit({ ok => 0, error => 'the show folder is not here' }, 2);
}
if (defined $opt{'file'} && length $opt{'file'} && !-f $opt{'file'}) {
	&emit({ ok => 0, error => 'the episode is not here' }, 2);
}

if ($opt{'progress'}) {
	my $old = select(STDERR);
	$| = 1;
	select($old);
}

my @queue = (length $opt{'file'}) ? ( $opt{'file'} ) : &subs::music_subtitle_episodes($folder);
my $total = scalar @queue;
my ($present, $extracted, $generated) = (0, 0, 0);
my @failed;
my $whisper = (&subs::whisper_available() || &subs::tinyasr_available()) ? 1 : 0;

# A request made while the run is in flight is a small file the worker writes.
# Read it before each episode: a file still waiting is moved to the front, and a
# file the run already passed is processed as an extra, so an explicit Replace
# is not lost. An extra does not move the season's bar, which still counts the
# original episodes.
my %is_extra;
my %force_file;
my $merge_priority = sub {
	my $taken = &subs::music_subtitle_priority_take($folder);
	return unless ref $taken eq 'ARRAY' && scalar @{$taken};
	my @rows = grep {
		ref $_ eq 'HASH' && defined $_->{'file'} && length $_->{'file'} && -f $_->{'file'}
	} @{$taken};
	return unless @rows;
	my ($next, $force_now, $extra_now) = &subs::music_subtitle_queue_merge(\@queue, \@rows, \%is_extra, \%force_file);
	@queue = @{$next};
	%is_extra = %{$extra_now};
	%force_file = %{$force_now};
};

my $done = 0;
while (1) {
	$merge_priority->();
	last unless @queue;
	my $file = shift @queue;
	my $extra = delete $is_extra{$file} ? 1 : 0;
	my $force_this = ($opt{'force'} || $force_file{$file}) ? 1 : 0;
	my $label = basename($file);
	my $before = $total > 0 ? $done / $total * 100 : 0;
	my $after = $extra ? $before : ($total > 0 ? ($done + 1) / $total * 100 : 100);

	if (!$force_this && &subs::music_subtitle_ready($file)) {
		$present++;
		&progress(phase => 'probe', done => ($extra ? $done : $done + 1), total => $total, label => $label, percent => $after);
		$done++ unless $extra;
		next;
	}

	&progress(phase => 'probe', done => $done, total => $total, label => $label, percent => $before);
	my $stream = &subs::music_subtitle_text_stream($file);
	if (defined $stream) {
		&progress(phase => 'extract', done => $done, total => $total, label => $label, percent => $before);
		if (&subs::music_subtitle_extract($file)) { $extracted++; }
		else { push @failed, { file => $file, error => 'the subtitle stream could not be extracted' }; }
	}
	elsif (!$whisper) {
		push @failed, { file => $file, error => 'no speech recogniser is installed on this machine (install whisper.cpp or tinyasr)' };
	}
	else {
		my $at = $done;
		my $callback = sub {
			my ($pct) = @_;
			$pct = 0 unless defined $pct && $pct >= 0;
			$pct = 100 if $pct > 100;
			my $percent = $extra ? $before
				: ($total > 0 ? (($at + ($pct / 100)) / $total) * 100 : 0);
			&progress(phase => 'whisper', done => $at, total => $total, label => $label, percent => $percent);
		};
		&progress(phase => 'whisper', done => $done, total => $total, label => $label, percent => $before);
		my ($ok, $error) = &subs::music_subtitle_whisper($file, undef, $callback);
		if ($ok) { $generated++; }
		else { push @failed, { file => $file, error => $error || 'the transcription failed' }; }
	}

	&progress(phase => 'probe', done => ($extra ? $done : $done + 1), total => $total, label => $label, percent => $after);
	$done++ unless $extra;
}

&progress(phase => 'done', done => $total, total => $total, percent => 100);
&emit({
	ok        => 1,
	total     => $total,
	present   => $present,
	extracted => $extracted,
	generated => $generated,
	failed    => \@failed,
	whisper   => $whisper,
});

sub progress {
	return unless $opt{'progress'};
	my %p = @_;
	print STDERR JSON::PP->new->canonical->encode(\%p), "\n";
}

sub emit {
	my ($hash, $code) = @_;
	print JSON::PP->new->canonical->encode($hash), "\n";
	exit($code // 0);
}
