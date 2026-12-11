#!/usr/bin/perl
# Render one Guide character data file through templates/persona/character.html.ep
# and refuse it if persona_face.js could not animate the result. Used while
# authoring the cast in lib/JawnOS/Domain/Characters/.
#
#   perl scripts/guide_character_check.pl froggoli
#   perl scripts/guide_character_check.pl lib/JawnOS/Domain/Characters/sun.json
#
# On success it writes .shots/characters/<id>.svg (and a PNG beside it when
# ImageMagick is installed) so the art can be looked at.

use strict;
use warnings;
use Cwd qw(abs_path);
use File::Basename qw(dirname);
use File::Path qw(make_path);
use File::Spec;
use JSON::PP ();
use Mojo::Template;

my $root = abs_path(File::Spec->catdir(dirname(__FILE__), '..'));
my $arg = shift @ARGV;
die "usage: $0 <id|path-to-json>\n" unless defined $arg && length $arg;

my $file = $arg =~ /\.json$/ ? $arg
	: File::Spec->catfile($root, 'lib/JawnOS/Domain/Characters', "$arg.json");
die "no such character data file: $file\n" unless -f $file;

my $raw = do { local $/; open my $fh, '<', $file or die "$file: $!\n"; <$fh> };
my $data = eval { JSON::PP->new->utf8->decode($raw) };
die "$file is not valid JSON: $@\n" if $@ || ref $data ne 'HASH';

my @errors;
push @errors, 'id is missing' unless defined $data->{id} && !ref $data->{id} && $data->{id} =~ /\A[a-z][a-z0-9_]*\z/;
push @errors, 'name is missing' unless defined $data->{name} && !ref $data->{name} && length $data->{name};
push @errors, 'body_path is missing' unless defined $data->{body_path} && !ref $data->{body_path} && length $data->{body_path};
push @errors, 'body_path must start with M and end with Z'
	unless defined $data->{body_path} && !ref $data->{body_path}
		&& $data->{body_path} =~ /\A\s*M\b/ && $data->{body_path} =~ /Z\s*\z/;
push @errors, 'clothes must be an object with a non-empty "plain" outfit'
	unless ref $data->{clothes} eq 'HASH'
		&& defined $data->{clothes}{plain} && !ref $data->{clothes}{plain}
		&& $data->{clothes}{plain} =~ /\S/;
my $default = defined $data->{default_outfit} ? $data->{default_outfit} : 'plain';
push @errors, "default_outfit \"$default\" has no clothes group"
	unless ref $data->{clothes} eq 'HASH' && defined $data->{clothes}{$default};
push @errors, 'palette.body is missing' unless ref $data->{palette} eq 'HASH' && defined $data->{palette}{body};
push @errors, 'decor/clothes/accessories must be strings or objects, not nested arrays'
	for grep { ref $data->{$_} eq 'ARRAY' } qw(decor clothes accessories);
push @errors, 'the mouth must stay inside the canvas'
	if (defined $data->{mouth_cy} && $data->{mouth_cy} =~ /\A-?\d+(?:\.\d+)?\z/ && ($data->{mouth_cy} < 140 || $data->{mouth_cy} > 200));

if (@errors) {
	print STDERR "$file:\n  - $_\n" for @errors;
	exit 1;
}

my $template = do {
	local $/;
	open my $fh, '<', File::Spec->catfile($root, 'templates/persona/character.html.ep')
		or die "cannot read the character template: $!\n";
	<$fh>;
};
my $svg = eval { Mojo::Template->new(vars => 1, auto_escape => 1)->render($template, { character => $data }) };
die "the template did not render: $@\n" if $@ || !defined $svg;

my @required = (
	'id="thejawn-rig"', 'id="thejawn-body-path"', 'id="thejawn-body"',
	'id="thejawn-mouth-mask"', 'id="thejawn-mouth"', 'id="thejawn-mouth-rim"',
	'id="thejawn-eyes"', 'id="thejawn-sclera-left"', 'id="thejawn-sclera-right"',
	'id="thejawn-pupil-dot-left"', 'id="thejawn-pupil-dot-right"',
	'id="thejawn-lid-left"', 'id="thejawn-lid-right"',
	'id="thejawn-brow-left"', 'id="thejawn-brow-right"',
	'id="thejawn-outfit"', 'id="thejawn-accessories"',
	'id="thejawn-arms"', 'id="thejawn-arm-left"', 'id="thejawn-arm-right"',
	'data-character="' . $data->{id} . '"',
	'data-outfit="' . $default . '"',
);
my @missing = grep { index($svg, $_) < 0 } @required;
if (@missing) {
	print STDERR "$file rendered an unusable rig; missing:\n";
	print STDERR "  - $_\n" for @missing;
	exit 1;
}

my $out_dir = File::Spec->catdir($root, '.shots', 'characters');
make_path($out_dir);
my $svg_path = File::Spec->catfile($out_dir, "$data->{id}.svg");
open my $out, '>', $svg_path or die "$svg_path: $!\n";
print $out $svg;
close $out;

my $png_path = File::Spec->catfile($out_dir, "$data->{id}.png");
# Chromium is the same renderer the desktop uses (Qt WebEngine is Chromium), so
# the preview tells the truth about <use>, masks and the mouth cut. ImageMagick
# is only the fallback on a box without it.
my $chrome = `command -v chromium 2>/dev/null`;
chomp $chrome if defined $chrome;
my $convert = `command -v convert 2>/dev/null`;
chomp $convert if defined $convert;
if ($chrome && length $chrome) {
	system("$chrome --headless --disable-gpu --no-sandbox --hide-scrollbars "
		. "--window-size=400,480 --screenshot='$png_path' 'file://$svg_path' >/dev/null 2>&1");
}
elsif ($convert && length $convert) {
	system($convert, $svg_path, '-background', 'white', '-flatten', $png_path);
}

print "$data->{id}: ok ($svg_path";
print ", $png_path" if -f $png_path;
print ")\n";
