package RepoSource;

# The app used to be one file. A source-grep test that read Manager.pl has to
# read everything Manager.pl became, or it stops seeing the code it pins:
#
#   Manager.pl                 the launcher (config-free, ~25 lines)
#   lib/JawnOS.pm              the application class (startup)
#   lib/JawnOS/Manager.pm      package Manager: config, state, helpers, hooks
#   lib/JawnOS/Routes.pm       the route table
#   lib/JawnOS/Routes/*.pm     one manifest per route group
#   lib/JawnOS/Controller/*.pm package Manager: the route actions
#
# The domain layer (lib/JawnOS/Domain, package subs) is still the split of
# subroutines.pl, so it is NOT included here: a test that used to read
# subroutines.pl reads that file plus the Domain modules on its own.
#
# Exports: repo_root()       the checkout root, absolute
#          manager_source()  those six groups, concatenated

use strict;
use warnings;
use Exporter 'import';
use Cwd       qw(abs_path);
use File::Basename qw(dirname);

our @EXPORT_OK = qw(repo_root manager_source template_source js_source language_source help_source music_source module_source);
our @EXPORT    = qw(repo_root manager_source template_source js_source language_source help_source music_source module_source);

sub repo_root { abs_path(dirname(__FILE__) . '/../..') }

sub manager_source {
	my $root  = repo_root();
	my @files = (
		"$root/perl/Manager.pl",
		"$root/lib/JawnOS.pm",
		"$root/lib/JawnOS/Manager.pm",
		"$root/lib/JawnOS/Routes.pm",
		sort(glob("$root/lib/JawnOS/Routes/*.pm")),
		sort(glob("$root/lib/JawnOS/Controller/*.pm")),
		sort(glob("$root/lib/JawnOS/Manager/*.pm")),
	);
	my $text = '';
	for my $file (@files) {
		open(my $fh, '<', $file) or die "$file: $!";
		local $/;
		$text .= <$fh> . "\n";
	}
	return $text;
}

# A big page is composed from partials now: templates/apps/video.html.ep holds
# the locals and includes templates/apps/video/*.html.ep. A source-grep test that
# pins a page's markup reads the page AND its fragments, the way it spreads over
# the pieces of a split .pl. Give it the path without the extension.
sub template_source {
	my $rel  = shift;
	$rel =~ s/\.html\.ep$//;
	my $root  = repo_root();
	my $page  = "$root/templates/$rel.html.ep";
	my @files = (-f $page ? ($page) : ());
	push @files, sort grep { -f } glob("$root/templates/$rel/*.html.ep");
	my $text = '';
	for my $file (@files) {
		open(my $fh, '<', $file) or die "$file: $!";
		local $/;
		$text .= <$fh> . "\n";
	}
	return $text;
}

# A big script follows the same shape as a big page: the old path is the index
# (its first part), and the rest live in a folder of the same name in numeric
# order. A source-grep test that pins a script reads all of it, so moving a
# function into a part does not silently stop the check.
# A Domain module may be split into its index plus numbered sibling modules
# (Coding.pm + Coding2.pm); a source-grep test reads all of them.
sub module_source {
	my $rel = shift;
	$rel =~ s{^/+}{};
	my $root = repo_root();
	my $index = "$root/$rel";
	my @files = -f $index ? ($index) : ();
	(my $stem = $rel) =~ s{\.pm$}{};
	push @files, sort grep { -f } glob("$root/${stem}[0-9]*.pm");
	my $text = '';
	for my $file (@files) {
		open(my $fh, '<', $file) or die "$file: $!";
		local $/;
		$text .= <$fh> . "\n";
		close $fh;
	}
	return $text;
}

sub js_source {
	my $rel = shift;
	$rel =~ s{^/+}{};
	$rel = 'public/' . $rel unless $rel =~ m{^public/};
	my $root = repo_root();
	my $index = "$root/$rel";
	my @files = (-f $index ? ($index) : ());
	(my $dir = $index) =~ s{\.js$}{};
	push @files, sort grep { -f } glob("$dir/*.js") if -d $dir;
	my $text = '';
	for my $file (@files) {
		open(my $fh, '<', $file) or die "$file: $!";
		local $/;
		$text .= <$fh> . "\n";
	}
	return $text;
}

# Two data files follow the same shape: the old path is the index, and the
# entries moved into a folder of the same name (one file per interface
# language, one file per help section). A source-grep test that pins a label or
# a topic reads all of it, so a split does not silently stop the check.
sub language_source { _split_source( 'perl/language.pl', 'perl/language' ) }
sub help_source     { _split_source( 'perl/help.pl',     'perl/help' ) }
sub music_source    { _split_source( 'perl/Music.pl',    'perl/Music' ) }

sub _split_source {
	my ( $index, $dir ) = @_;
	my $root  = repo_root();
	my @files = -f "$root/$index" ? ("$root/$index") : ();
	push @files, sort grep { -f } glob("$root/$dir/*.pl") if -d "$root/$dir";
	my $text = '';
	for my $file (@files) {
		open(my $fh, '<', $file) or die "$file: $!";
		local $/;
		$text .= <$fh> . "\n";
	}
	return $text;
}

1;
