#!/usr/bin/perl
# Render one Guide character data file through templates/persona/character.html.ep
# and refuse it if persona_face.js could not animate the result. Used while
# authoring the cast in lib/JawnOS/Domain/Characters/.
#
#   perl scripts/guide_character_check.pl froggoli
#   perl scripts/guide_character_check.pl lib/JawnOS/Domain/Characters/sun.json
#
# On success it writes .shots/characters/<id>.svg and a Chromium-rendered PNG
# (ImageMagick is the fallback) so the art can be looked at. Add --t=SECONDS
# (and optionally --act=NAME) to render a still frame through the real motion
# engine, which is how a tongue or a tail is checked.

use strict;
use warnings;
use Cwd qw(abs_path);
use File::Basename qw(dirname);
use File::Path qw(make_path);
use File::Spec;
use JSON::PP ();
use MIME::Base64 qw(encode_base64);
use Mojo::Template;

my $root = abs_path(File::Spec->catdir(dirname(__FILE__), '..'));
my ($arg, $pose_t, $pose_act, $style_arg) = (undef, undef, '', '');
while (@ARGV) {
	my $next = shift @ARGV;
	if ($next =~ /^--t=(.+)$/) { $pose_t = $1; }
	elsif ($next eq '--t') { $pose_t = shift @ARGV; }
	elsif ($next =~ /^--act=(.+)$/) { $pose_act = $1; }
	elsif ($next eq '--act') { $pose_act = shift @ARGV; }
	elsif ($next eq '--style') { $style_arg = shift @ARGV; }
	elsif ($next =~ /^--style=(.+)$/) { $style_arg = $1; }
	elsif (!defined $arg) { $arg = $next; }
}
$style_arg = '' unless defined $style_arg && !ref $style_arg;
$style_arg = lc $style_arg;
die "usage: $0 <id|path-to-json> [--t=SECONDS] [--act=NAME]\n" unless defined $arg && length $arg;
$pose_act = '' unless defined $pose_act && $pose_act =~ /^[a-z]+$/;

# Jawn keeps his own hand-written template (templates/persona/face.html.ep)
# rather than a data file; it renders on its own, so check it the same way.
my $is_jawn = ($arg eq 'jawn') ? 1 : 0;
my ($file, $data);
if ($is_jawn) {
	# Cartoon Jawn is the restored vector face; semi-realistic is the raster one.
	my $jawn_style = (length($style_arg) && $style_arg ne 'cartoon') ? 'raster' : 'vector';
	$data = { id => 'jawn', name => 'Jawn', style => $jawn_style, default_outfit => 'doctor' };
}
else {
	$file = $arg =~ /\.json$/ ? $arg
		: length($style_arg) && $style_arg ne 'cartoon'
			? File::Spec->catfile($root, 'lib/JawnOS/Domain/Characters', $style_arg, "$arg.json")
			: File::Spec->catfile($root, 'lib/JawnOS/Domain/Characters', "$arg.json");
	die "no such character data file: $file\n" unless -f $file;

	my $raw = do { local $/; open my $fh, '<', $file or die "$file: $!\n"; <$fh> };
	$data = eval { JSON::PP->new->utf8->decode($raw) };
	die "$file is not valid JSON: $@\n" if $@ || ref $data ne 'HASH';
}

my $style = (defined $data->{style} && !ref $data->{style}) ? lc $data->{style} : 'vector';
my $raster = $style eq 'raster' ? 1 : 0;
my @errors;
push @errors, 'id is missing' unless defined $data->{id} && !ref $data->{id} && $data->{id} =~ /\A[a-z][a-z0-9_]*\z/;
push @errors, 'name is missing' unless defined $data->{name} && !ref $data->{name} && length $data->{name};
if (!$is_jawn && !$raster) {
	push @errors, 'body_path is missing' unless defined $data->{body_path} && !ref $data->{body_path} && length $data->{body_path};
	push @errors, 'body_path must start with M and end with Z'
		unless defined $data->{body_path} && !ref $data->{body_path}
			&& $data->{body_path} =~ /\A\s*M\b/ && $data->{body_path} =~ /Z\s*\z/;
}
if (!$is_jawn) {
	push @errors, 'clothes must be an object with a non-empty "plain" outfit'
		unless ref $data->{clothes} eq 'HASH'
			&& defined $data->{clothes}{plain} && !ref $data->{clothes}{plain}
			&& $data->{clothes}{plain} =~ /\S/;
}
my $default = defined $data->{default_outfit} ? $data->{default_outfit} : 'plain';
push @errors, "default_outfit \"$default\" has no clothes group"
	unless $is_jawn || (ref $data->{clothes} eq 'HASH' && defined $data->{clothes}{$default});
push @errors, 'palette.body is missing' unless $is_jawn || (ref $data->{palette} eq 'HASH' && defined $data->{palette}{body});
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
	my $jawn_face = 'face.html.ep';
	if ($is_jawn && length($style_arg) && $style_arg ne 'cartoon') {
		my $styled = File::Spec->catfile($root, 'templates/persona', 'face_' . ($style_arg =~ tr/-/_/r) . '.html.ep');
		$jawn_face = 'face_' . ($style_arg =~ tr/-/_/r) . '.html.ep' if -f $styled;
	}
	my $path = $is_jawn
		? File::Spec->catfile($root, 'templates/persona', $jawn_face)
		: File::Spec->catfile($root, 'templates/persona/character.html.ep');
	open my $fh, '<', $path
		or die "cannot read the character template: $!\n";
	<$fh>;
};
my $svg = $is_jawn
	? eval { Mojo::Template->new(autoescape => 1)->render($template) }
	: eval { Mojo::Template->new(vars => 1, auto_escape => 1)->render($template, { character => $data }) };
die "the template did not render: $@\n" if $@ || !defined $svg;

my @required = (
	'id="thejawn-rig"',
	'id="thejawn-outfit"', 'id="thejawn-accessories"',
	'data-character="' . $data->{id} . '"',
	'data-outfit="' . $default . '"',
);
if ($raster) {
	push @required, 'data-style="raster"';
	my $face = ref $data->{face} eq 'HASH' ? $data->{face} : {};
	my $eyes = ref $face->{eyes} eq 'HASH' ? $face->{eyes} : {};
	if (grep { ref $eyes->{$_} eq 'HASH' && ($eyes->{$_}{iris} || '') =~ /\S/ } qw(left right)) {
		push @required, 'id="thejawn-eyes"', 'id="thejawn-eye-left"', 'id="thejawn-eye-right"',
			'id="thejawn-pupil-left"', 'id="thejawn-pupil-right"',
			'id="thejawn-lid-left"', 'id="thejawn-lid-right"';
	}
	if ((ref $face->{mouth} eq 'HASH' ? ($face->{mouth}{layer} || '') : '') =~ /\S/) {
		push @required, 'id="thejawn-mouth"', 'id="thejawn-mouth-fill-clip"', 'id="thejawn-mouth-layer"';
	}
	my $arms = ref $data->{arms} eq 'HASH' ? $data->{arms} : {};
	if (grep { ref $arms->{$_} eq 'HASH' && ($arms->{$_}{art} || '') =~ /\S/ } qw(left right)) {
		push @required, 'id="thejawn-arms"', 'data-arm-mode="raster"';
	}
	for my $side (qw(left right)) {
		push @required, 'id="thejawn-arm-' . $side . '"'
			if ref $arms->{$side} eq 'HASH' && ($arms->{$side}{art} || '') =~ /\S/;
	}
}
elsif ($is_jawn) {
	# The vector Jawn face cuts its mouth through the body with a mask, so
	# it has no mouth-fill or fill-clip layer for the engine to restyle.
	push @required,
		'id="thejawn-body-path"', 'id="thejawn-body"',
		'id="thejawn-mouth-mask"', 'id="thejawn-mouth"', 'id="thejawn-mouth-rim"',
		'id="thejawn-warm"', 'id="thejawn-cool"',
		'id="thejawn-eyes"', 'id="thejawn-sclera-left"', 'id="thejawn-sclera-right"',
		'id="thejawn-pupil-dot-left"', 'id="thejawn-pupil-dot-right"',
		'id="thejawn-lid-left"', 'id="thejawn-lid-right"',
		'id="thejawn-brow-left"', 'id="thejawn-brow-right"',
		'id="thejawn-arms"', 'id="thejawn-arm-left"', 'id="thejawn-arm-right"';
}
else {
	push @required,
		'id="thejawn-body-path"', 'id="thejawn-body"',
		'id="thejawn-mouth-mask"', 'id="thejawn-mouth"', 'id="thejawn-mouth-rim"',
		'id="thejawn-mouth-fill"', 'id="thejawn-mouth-fill-clip"',
		'id="thejawn-eyes"', 'id="thejawn-sclera-left"', 'id="thejawn-sclera-right"',
		'id="thejawn-pupil-dot-left"', 'id="thejawn-pupil-dot-right"',
		'id="thejawn-lid-left"', 'id="thejawn-lid-right"',
		'id="thejawn-brow-left"', 'id="thejawn-brow-right"',
		'id="thejawn-arms"', 'id="thejawn-arm-left"', 'id="thejawn-arm-right"';
}
my @missing = grep { index($svg, $_) < 0 } @required;
if (@missing) {
	print STDERR "$file rendered an unusable rig; missing:\n";
	print STDERR "  - $_\n" for @missing;
	exit 1;
}

# A raster rig points at web-root PNGs (/images/...); a file:// preview cannot
# load those through the web root, so inline them as data URIs in the preview
# copy (the validated template output above is left untouched).
sub _inline_raster_layers {
	my ($markup, $webroot) = @_;
	$markup =~ s{href=(['"])/([^'"]+?\.png)\1}{
		my ($q, $rel) = ($1, $2);
		my $path = File::Spec->catfile($webroot, 'public', split m{/}, $rel);
		my $bytes;
		if (open my $fh, '<:raw', $path) {
			local $/;
			$bytes = <$fh>;
			close $fh;
		}
		defined $bytes
			? 'href=' . $q . 'data:image/png;base64,' . encode_base64($bytes, '') . $q
			: "href=$q/$rel$q";
	}ge;
	return $markup;
}
my $preview_svg = $raster ? _inline_raster_layers($svg, $root) : $svg;

my $out_dir = File::Spec->catdir($root, '.shots', 'characters');
make_path($out_dir);
my $svg_path = File::Spec->catfile($out_dir, "$data->{id}.svg");
open my $out, '>', $svg_path or die "$svg_path: $!\n";
print $out $preview_svg;
close $out;

my $png_path = File::Spec->catfile($out_dir, "$data->{id}.png");
# Chromium is the same renderer the desktop uses (Qt WebEngine is Chromium), so
# the preview tells the truth about <use>, masks and the mouth cut. ImageMagick
# is only the fallback on a box without it.
my $chrome = `command -v chromium 2>/dev/null`;
chomp $chrome if defined $chrome;
my $convert = `command -v convert 2>/dev/null`;
chomp $convert if defined $convert;
my $still_url = "file://$svg_path";
if ($raster) {
	# A painted rig needs the engine's first apply (rest gaze, lid travel, mouth
	# lens) before the still looks like the live face, so mount it in HTML.
	my $html_path = File::Spec->catfile($out_dir, "$data->{id}-still.html");
	my $js_url = 'file://' . File::Spec->catfile($root, 'public/js/manager/persona_face.js');
	my $html = '<!doctype html><html><head><meta charset="utf-8">'
		. '<style>html,body{margin:0;background:#fff}svg{display:block;width:400px;height:480px}</style>'
		. '</head><body>' . $preview_svg
		. '<script src="' . $js_url . '"></script>'
		. '<script>var svg=document.querySelector("svg");'
		. 'var p=thejawnFaceState("calm",0,{reducedMotion:true});'
		. 'thejawnFaceApply(svg,p,{outfit:svg.getAttribute("data-default-outfit")});</script>'
		. '</body></html>';
	open my $sf, '>', $html_path or die "$html_path: $!\n";
	print $sf $html;
	close $sf;
	$still_url = "file://$html_path";
}
if ($chrome && length $chrome) {
	system("$chrome --headless --disable-gpu --no-sandbox --hide-scrollbars "
		. "--window-size=400,480 --screenshot='$png_path' '$still_url' >/dev/null 2>&1");
}
elsif ($convert && length $convert) {
	system($convert, $svg_path, '-background', 'white', '-flatten', $png_path);
}

# A still frame at a chosen second, mounted by the real engine: this is how a
# tongue flick or a tail swing is looked at without waiting for the loop.
my $pose_png;
if (defined $pose_t && $pose_t =~ /^-?\d+(?:\.\d+)?$/) {
	my $html_path = File::Spec->catfile($out_dir, "$data->{id}-pose.html");
	my $js_url = 'file://' . File::Spec->catfile($root, 'public/js/manager/persona_face.js');
	my $act_js = length $pose_act ? "'$pose_act'" : 'null';
	my $html = '<!doctype html><html><head><meta charset="utf-8">'
		. '<style>html,body{margin:0;background:#fff}svg{display:block;width:400px;height:480px}</style>'
		. '</head><body>' . $preview_svg
		. '<script src="' . $js_url . '"></script>'
		. '<script>var svg=document.querySelector("svg");'
		. 'var p=thejawnFaceState("calm",' . $pose_t . ',{reducedMotion:false,act:' . $act_js . ',actPhase:0.5});'
		. 'thejawnFaceApply(svg,p,{outfit:svg.getAttribute("data-default-outfit")});</script>'
		. '</body></html>';
	open my $hf, '>', $html_path or die "$html_path: $!\n";
	print $hf $html;
	close $hf;
	if ($chrome && length $chrome) {
		$pose_png = File::Spec->catfile($out_dir, "$data->{id}-pose.png");
		system("$chrome --headless --disable-gpu --no-sandbox --hide-scrollbars "
			. "--window-size=400,480 --screenshot='$pose_png' 'file://$html_path' >/dev/null 2>&1");
	}
}

print "$data->{id}: ok ($svg_path";
print ", $png_path" if -f $png_path;
print ", $pose_png" if defined $pose_png && -f $pose_png;
print ")\n";
