package JawnOS::Video::Overlay;

# The manager-side overlay rasteriser for the video engine. The Studio page
# paints text, an icon and a Marker onto a full-frame canvas and hands the
# engine a PNG; recording and broadcast have no page, so this module draws the
# same overlay from a plain specification instead.
#
# The drawing order (text, icon, Marker), the geometry, the contrast outline
# and the defaults are copied from public/js/manager/studio/24_video_overlay.js,
# so a headless render matches the browser's. ImageMagick does the pixels; it is
# located on PATH the same way perl/Music/04_music_websockets.pl locates it
# (`magick` first, then `convert`). Nothing here starts a process in the
# background and nothing here needs a Mojolicious app.
#
# render($spec) returns ($error, $rgba_path, $width, $height). The path names a
# tightly packed RGBA8 file of exactly width*height*4 bytes. On failure the
# error is one sentence and there is no path. cleanup($rgba_path) removes the
# file and the per-call directory; it is safe to repeat and refuses a path
# outside the overlay base directory.

use strict;
use warnings;

use Cwd ();
use Encode ();
use File::Basename ();
use File::Path ();
use File::Spec ();
use File::Temp ();
use MIME::Base64 ();

# The engine's own limits (perl/Music/04_music_websockets.pl).
our $max_dimension = 8192;
our $max_rgba      = 64 * 1024 * 1024;
our $max_data_url  = 8 * 1024 * 1024;
our $max_file      = 64 * 1024 * 1024;

# The families the Studio control offers. They are accepted; every one is drawn
# with DejaVu Sans, which is what the manager's ImageMagick reliably has.
my %FONT = map { $_ => 1 } (
	'sans-serif',
	'Arial, sans-serif',
	'Helvetica, sans-serif',
	'Verdana, sans-serif',
	'Trebuchet MS, sans-serif',
	'Tahoma, sans-serif',
);

my %IMAGE_EXT = map { $_ => 1 } qw(png jpg jpeg gif webp bmp tif tiff);

# --- public API -------------------------------------------------------------

sub render {
	my ($spec) = @_;
	return ('the overlay specification is not an object')
		unless ref $spec eq 'HASH';

	my $width = _whole($spec->{'width'});
	my $height = _whole($spec->{'height'});
	return ('the overlay width must be a whole number')
		unless defined $width;
	return ('the overlay height must be a whole number')
		unless defined $height;
	return ('the overlay width must be between 1 and 8192 pixels')
		unless $width >= 1 && $width <= $max_dimension;
	return ('the overlay height must be between 1 and 8192 pixels')
		unless $height >= 1 && $height <= $max_dimension;
	return ('the overlay frame is larger than the engine accepts')
		if $width * $height * 4 > $max_rgba;

	# Defaults and bounds follow the browser controls. A stray value is clamped
	# or replaced, the way an out-of-range input is, rather than failing the
	# whole overlay; only the frame size is a hard requirement.
	my $text_size    = _round(_number($spec->{'text_size'}, 36, 1, 512));
	my $text_colour  = _colour($spec->{'text_colour'});
	my $text_x       = _number($spec->{'text_x'}, 8, 0, 100);
	my $text_y       = _number($spec->{'text_y'}, 90, 0, 100);
	my $text_opacity = _number($spec->{'text_opacity'}, 1, 0, 1);
	my $icon_size    = _round(_number($spec->{'icon_size'}, 64, 8, 1024));
	my $icon_x       = _number($spec->{'icon_x'}, 88, 0, 100);
	my $icon_y       = _number($spec->{'icon_y'}, 12, 0, 100);
	my $icon_opacity = _number($spec->{'icon_opacity'}, 1, 0, 1);
	my $marker_size    = _number($spec->{'marker_size'}, 40, 1, 100);
	my $marker_x       = _number($spec->{'marker_x'}, 50, 0, 100);
	my $marker_y       = _number($spec->{'marker_y'}, 50, 0, 100);
	my $marker_opacity = _number($spec->{'marker_opacity'}, 1, 0, 1);

	# Font is validated only for its own sake; the raster always asks for
	# DejaVu Sans, then Helvetica, then ImageMagick's default.
	my $text_font = _font($spec->{'text_font'});

	my $has_text = 0;
	my $text_arg;
	if (defined $spec->{'text'} && !ref $spec->{'text'}) {
		my $text = $spec->{'text'};
		if ($text =~ /\S/) {
			my $bytes = utf8::is_utf8($text)
				? Encode::encode('UTF-8', $text)
				: $text;
			$bytes =~ tr/\0//d;
			# -annotate expands `%` and reads `@file` at the start; both have
			# to be neutralised so the person's words reach the frame.
			$bytes =~ s/%/%%/g;
			$bytes = '\\' . $bytes if $bytes =~ /\A\@/;
			$text_arg = $bytes;
			$has_text = 1;
		}
	}

	my $icon_path;
	if (defined $spec->{'icon'} && !ref $spec->{'icon'} && $spec->{'icon'} =~ /\S/) {
		my ($path, $error) = _public_asset($spec->{'icon'}, 'icon');
		return ($error) if defined $error;
		$icon_path = $path;
	}

	my $marker;
	if (defined $spec->{'marker'} && !ref $spec->{'marker'} && $spec->{'marker'} =~ /\S/) {
		$marker = _marker_source($spec->{'marker'});
		return ($marker->{'error'}) if defined $marker->{'error'};
	}

	my $work = _call_dir();
	return ('the overlay could not make a temporary folder')
		unless defined $work;

	my $marker_path;
	if ($marker) {
		if ($marker->{'kind'} eq 'path') {
			$marker_path = $marker->{'path'};
		}
		else {
			$marker_path = File::Spec->catfile($work, 'marker.png');
			unless (_write($marker_path, $marker->{'bytes'})) {
				_discard($work);
				return ('the overlay Marker could not be stored');
			}
		}
	}

	# The layer list is built in draw order: text first, then icon, then Marker.
	my @layers;

	if (defined $icon_path) {
		my ($source_w, $source_h) = _image_size($icon_path);
		unless ($source_w && $source_h) {
			_discard($work);
			return ('the overlay icon could not be read');
		}
		my $longest = $source_w > $source_h ? $source_w : $source_h;
		my $scale = $icon_size / $longest;
		my $box_w = _round($source_w * $scale);
		my $box_h = _round($source_h * $scale);
		$box_w = 1 if $box_w < 1;
		$box_h = 1 if $box_h < 1;
		push @layers, {
			path    => $icon_path,
			w       => $box_w,
			h       => $box_h,
			left    => _round($width * $icon_x / 100 - $box_w / 2),
			top     => _round($height * $icon_y / 100 - $box_h / 2),
			opacity => _opacity($icon_opacity),
		};
	}

	if (defined $marker_path) {
		my ($source_w, $source_h) = _image_size($marker_path);
		unless ($source_w && $source_h) {
			_discard($work);
			return ('the overlay Marker could not be read');
		}
		my $box_w = _round($width * $marker_size / 100);
		my $box_h = _round($box_w * $source_h / $source_w);
		$box_w = 1 if $box_w < 1;
		$box_h = 1 if $box_h < 1;
		push @layers, {
			path    => $marker_path,
			w       => $box_w,
			h       => $box_h,
			left    => _round($width * $marker_x / 100 - $box_w / 2),
			top     => _round($height * $marker_y / 100 - $box_h / 2),
			opacity => _opacity($marker_opacity),
		};
	}

	my $tool = _tool('magick') // _tool('convert');
	unless (defined $tool) {
		_discard($work);
		return ('the overlay could not be drawn (ImageMagick is required)');
	}

	my ($red, $green, $blue) = _rgb($text_colour);
	my $opacity = _opacity($text_opacity);
	my $fill = sprintf('rgba(%d,%d,%d,%s)', $red, $green, $blue, $opacity);
	my ($cr, $cg, $cb) = _contrast($red, $green, $blue);
	my $stroke = sprintf('rgba(%d,%d,%d,%s)', $cr, $cg, $cb, $opacity);
	my $stroke_width = _round($text_size / 10);
	$stroke_width = 2 if $stroke_width < 2;

	my $png = File::Spec->catfile($work, 'overlay.png');
	my @fonts = $has_text ? ('DejaVu-Sans', 'Helvetica', undef) : (undef);
	my $drawn = 0;
	for my $font (@fonts) {
		unlink $png if -e $png;
		my @command = _compose_command(
			tool        => $tool,
			width       => $width,
			height      => $height,
			has_text    => $has_text,
			font        => $font,
			pointsize   => $text_size,
			fill        => $fill,
			stroke      => $stroke,
			stroke_width => $stroke_width,
			text_x      => _round($width * $text_x / 100),
			text_y      => _round($height * $text_y / 100),
			text        => $text_arg,
			layers      => \@layers,
			output      => $png,
		);
		my $status = system(@command);
		if ($status == 0 && -f $png && -s $png) {
			$drawn = 1;
			last;
		}
	}
	unless ($drawn) {
		_discard($work);
		return ('the overlay could not be drawn (ImageMagick failed)');
	}

	my $rgba = File::Spec->catfile($work, 'overlay.rgba');
	my $converted = _convert($png, $rgba);
	unlink $png if -e $png;
	unless ($converted) {
		_discard($work);
		return ('the overlay could not be converted to RGBA (ImageMagick is required)');
	}

	my $expected = $width * $height * 4;
	my $actual = -s $rgba;
	unless (defined $actual && $actual == $expected) {
		_discard($work);
		return ('the overlay did not convert to the expected size');
	}

	return (undef, $rgba, $width, $height);
}

# Remove the RGBA file and its per-call directory. Repeating it is harmless.
# A path that is not inside the overlay base directory is refused before any
# unlink, so a stray caller cannot make this a general file remover.
sub cleanup {
	my ($path) = @_;
	return 1 unless defined $path && !ref $path && length $path;

	my $base = _base_dir(0);
	return 0 unless defined $base && -d $base;
	my $real_base = Cwd::abs_path($base);
	return 0 unless defined $real_base && length $real_base;

	my $target = Cwd::abs_path($path);
	my $parent;
	if (defined $target) {
		my ($volume, $dirs, undef) = File::Spec->splitpath($target);
		$parent = File::Spec->catpath($volume, $dirs, '');
		$parent = Cwd::abs_path($parent) // _normal_abs($parent);
	}
	else {
		$target = _normal_abs($path);
		my ($volume, $dirs, undef) = File::Spec->splitpath($target);
		$parent = _normal_abs(File::Spec->catpath($volume, $dirs, ''));
	}
	return 0 unless defined $target && _within($target, $real_base);

	unlink $target if -e $target || -l $target;

	# Only the per-call directory, never the base itself.
	if (defined $parent && $parent ne $real_base && _within($parent, $real_base)) {
		my $prefix = $real_base;
		$prefix =~ s{/+\z}{};
		my $relative = substr($parent, length($prefix) + 1);
		if (defined $relative && length $relative && $relative !~ m{/} && -d $parent) {
			eval { File::Path::remove_tree($parent, { safe => 1 }); };
		}
	}
	return 1;
}

# --- specification values ---------------------------------------------------

sub _whole {
	my ($value) = @_;
	return undef unless defined $value && !ref $value;
	return undef unless $value =~ /\A(?:0|[1-9][0-9]*)\z/;
	return 0 + $value;
}

sub _number {
	my ($value, $default, $min, $max) = @_;
	return $default unless defined $value && !ref $value
		&& $value =~ /\A-?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)\z/;
	my $number = 0 + $value;
	return $default unless $number == $number
		&& $number > -9**9**9 && $number < 9**9**9;
	$number = $min if $number < $min;
	$number = $max if $number > $max;
	return $number;
}

sub _round {
	my ($number) = @_;
	# floor(number + 0.5), the way JavaScript's Math.round ties toward +infinity,
	# so a box larger than the frame lands on the same pixel as the browser.
	my $floor = int($number);
	$floor-- if $number < $floor;
	return ($number - $floor) >= 0.5 ? $floor + 1 : $floor;
}

sub _colour {
	my ($value) = @_;
	return '#ffffff' unless defined $value && !ref $value
		&& $value =~ /\A#[0-9A-Fa-f]{6}\z/;
	return lc $value;
}

sub _font {
	my ($value) = @_;
	return 'sans-serif' unless defined $value && !ref $value && $FONT{$value};
	return $value;
}

sub _opacity {
	my ($value) = @_;
	return sprintf('%.4f', $value);
}

sub _rgb {
	my ($colour) = @_;
	return (255, 255, 255) unless defined $colour
		&& $colour =~ /\A#([0-9A-Fa-f]{2})([0-9A-Fa-f]{2})([0-9A-Fa-f]{2})\z/;
	return (hex $1, hex $2, hex $3);
}

# Black under light text and white under dark text, the same luma test the
# browser uses.
sub _contrast {
	my ($red, $green, $blue) = @_;
	my $luma = 0.2126 * $red + 0.7152 * $green + 0.0722 * $blue;
	return $luma > 140 ? (0, 0, 0) : (255, 255, 255);
}

# --- icon and Marker sources ------------------------------------------------

# A public asset is either a root-relative URL (`/images/...`) or an absolute
# path textually under public/. Both are resolved with Cwd::abs_path and then
# checked against the real public prefix, so a symlink cannot lead out.
sub _public_asset {
	my ($value, $what) = @_;
	(my $text = $value) =~ s/\A\s+|\s+\z//g;
	return (undef, "the overlay $what is not an image") unless length $text;
	return (undef, "the overlay $what is not an image") if $text =~ /\0/;

	my $public = _public_dir();
	my $label = $what eq 'marker' ? 'Marker' : $what;
	return (undef, "the overlay $label images are not available")
		unless defined $public;

	my $candidate;
	my $prefix = $public;
	$prefix =~ s{/+\z}{};
	if (index($text, $prefix . '/') == 0) {
		$candidate = $text;
	}
	elsif ($text =~ m{\A/}) {
		my $url = _percent_decode($text);
		return (undef, "the overlay $label path is not allowed") if $url =~ /\0/;
		return (undef, "the overlay $label path is not allowed")
			if grep { $_ eq '..' } split m{/}, $url, -1;
		$candidate = $prefix . $url;
	}
	else {
		return (undef, "the overlay $label must be a /images URL or a path under public");
	}

	return (undef, "the overlay $label path is not allowed")
		if grep { $_ eq '..' } split m{/}, $candidate, -1;
	return (undef, "the overlay $label is not an image")
		unless _image_extension($candidate);
	return (undef, "the overlay $label does not exist")
		unless -e $candidate && -f _;

	my $real = Cwd::abs_path($candidate);
	my $real_public = Cwd::abs_path($public);
	return (undef, "the overlay $label is not allowed")
		unless defined $real && defined $real_public;
	return (undef, "the overlay $label is not allowed")
		unless $real eq $real_public || index($real, $real_public . '/') == 0;
	return ($real, undef);
}

sub _public_dir {
	my $dir = File::Basename::dirname(__FILE__);
	my $root = Cwd::abs_path(File::Spec->catdir($dir, '..', '..', '..'));
	return undef unless defined $root && length $root;
	my $public = File::Spec->catdir($root, 'public');
	return unless -d $public;
	return $public;
}

sub _image_extension {
	my ($path) = @_;
	return 0 unless defined $path && $path =~ /\.([A-Za-z0-9]+)\z/;
	return $IMAGE_EXT{lc $1} ? 1 : 0;
}

# A Marker is a PNG data URL, a /file_open URL, or a public image. The result
# is either a readable path or bytes to write into the call directory.
sub _marker_source {
	my ($value) = @_;
	(my $text = $value) =~ s/\A\s+|\s+\z//g;
	return { error => 'the overlay Marker is not an image' } unless length $text;

	if ($text =~ /\Adata:image\/png;base64,([A-Za-z0-9+\/]+={0,2})\z/s) {
		my $encoded = $1;
		my $max_encoded = int($max_data_url * 4 / 3) + 4;
		return { error => 'the overlay Marker image is too large' }
			if length($encoded) > $max_encoded;
		my $bytes = MIME::Base64::decode_base64($encoded);
		return { error => 'the overlay Marker image is too large' }
			if !defined $bytes || length($bytes) > $max_data_url;
		return { error => 'the overlay Marker image is not a PNG' }
			unless _is_png($bytes);
		return { kind => 'bytes', bytes => $bytes };
	}

	if ($text =~ m{\A/file_open\?}) {
		return _file_open_source(substr($text, length('/file_open?')));
	}

	my ($path, $error) = _public_asset($text, 'marker');
	return { error => $error } if defined $error;
	return { kind => 'path', path => $path };
}

# /file_open?file=<absolute path>. The path must exist and be the house's own
# media; an encrypted file is opened only through the manager's existing
# helpers. Without those helpers the URL is refused, never handed ciphertext.
sub _file_open_source {
	my ($query) = @_;
	my $file;
	if (defined $query && $query =~ /(?:^|&)file=([^&]*)/) {
		$file = _query_decode($1);
	}
	return { error => 'the overlay Marker link names no file' }
		unless defined $file && length $file && $file !~ /\0/;
	return { error => 'the overlay Marker link must name an absolute path' }
		unless $file =~ m{\A/};
	return { error => 'the overlay Marker file does not exist' }
		unless -e $file && -f _;

	# Fail closed: the manager's media guard is what keeps this URL from
	# naming an arbitrary file. Without it the URL is refused, never read.
	return { error => 'the overlay Marker file cannot be read here' }
		unless _subs_available('media_path_allowed');
	my $allowed = eval { subs::media_path_allowed($file) };
	return { error => 'the overlay Marker file is not allowed' }
		unless $allowed;

	my $bytes;
	if ($file =~ /\.enc\z/i) {
		return { error => 'the overlay Marker file cannot be read here' }
			unless _subs_available('suds_grabber')
			&& _manager_available('sealed_file_bytes');
		my $suds = eval { subs::suds_grabber() };
		$bytes = eval { Manager::sealed_file_bytes($suds, $file) };
	}
	else {
		return { error => 'the overlay Marker file is too large' }
			if (-s $file) > $max_file;
		$bytes = _slurp($file);
	}

	return { error => 'the overlay Marker file could not be read' }
		unless defined $bytes;
	return { error => 'the overlay Marker image is too large' }
		if length($bytes) > $max_file;
	return { error => 'the overlay Marker image is not a PNG' }
		unless _is_png($bytes);
	return { kind => 'bytes', bytes => $bytes };
}

sub _is_png {
	my ($bytes) = @_;
	return defined $bytes && length($bytes) >= 8
		&& substr($bytes, 0, 8) eq "\x89PNG\r\n\x1a\n";
}

# A domain helper may not be loaded yet: subs AUTOLOADs on first call. The
# Loader knows every name it can provide, which is the right test; a module
# that was required directly has already defined the sub.
sub _subs_available {
	my ($name) = @_;
	return 1 if defined &subs::provides && subs::provides($name);
	no strict 'refs';
	return defined &{"subs::$name"} ? 1 : 0;
}

# Manager helpers are lazy the same way, through the Manager::Index map.
sub _manager_available {
	my ($name) = @_;
	no strict 'refs';
	no warnings 'once';
	return 1 if defined &{"Manager::$name"};
	return exists $JawnOS::Manager::Index::SUB{$name} ? 1 : 0;
}


sub _percent_decode {
	my ($text) = @_;
	$text =~ s/%([0-9A-Fa-f]{2})/chr(hex($1))/ge;
	return $text;
}

sub _query_decode {
	my ($text) = @_;
	$text =~ tr/+/ /;
	return _percent_decode($text);
}

sub _slurp {
	my ($path) = @_;
	open my $fh, '<:raw', $path or return undef;
	local $/;
	my $bytes = <$fh>;
	close $fh;
	return $bytes;
}

# --- ImageMagick ------------------------------------------------------------

# A tool on PATH, the same PATH scan the websocket overlay already does.
sub _tool {
	my ($name) = @_;
	my $path = $ENV{'PATH'} // '';
	for my $dir (split /:/, $path) {
		next unless length $dir;
		my $candidate = "$dir/$name";
		return $candidate if -f $candidate && -x _;
	}
	return undef;
}

sub _identify_tool {
	my $magick = _tool('magick');
	return ($magick, 'identify') if defined $magick;
	my $identify = _tool('identify');
	return ($identify, undef) if defined $identify;
	return ();
}

# (width, height) of an image, or an empty list when identify cannot read it.
sub _image_size {
	my ($path) = @_;
	my ($tool, $subcommand) = _identify_tool();
	return () unless defined $tool;
	my @command = defined $subcommand
		? ($tool, $subcommand, '-format', '%w %h', $path)
		: ($tool, '-format', '%w %h', $path);
	my $output = _capture(@command);
	return () unless defined $output && $output =~ /(\d+)\s+(\d+)/;
	return (0 + $1, 0 + $2);
}

# Capture a command's stdout without a shell. The list form of open keeps every
# argument separate, just as system does.
sub _capture {
	my (@command) = @_;
	open my $fh, '-|', @command or return undef;
	local $/;
	my $output = <$fh>;
	close $fh;
	return undef unless $? == 0;
	return $output;
}

sub _convert {
	my ($png, $rgba) = @_;
	unlink $rgba if -e $rgba;
	for my $name (qw(magick convert)) {
		my $tool = _tool($name);
		next unless defined $tool;
		my $status = system($tool, $png, '-depth', '8', "RGBA:$rgba");
		return 1 if $status == 0 && -f $rgba && -s $rgba;
		unlink $rgba if -e $rgba;
	}
	return 0;
}

sub _compose_command {
	my (%arg) = @_;
	my @command = (
		$arg{'tool'},
		'-size', $arg{'width'} . 'x' . $arg{'height'}, 'xc:none',
	);

	if ($arg{'has_text'}) {
		if (defined $arg{'font'}) {
			push @command, '-font', $arg{'font'};
		}
		push @command,
			'-pointsize', $arg{'pointsize'},
			'-fill', $arg{'fill'},
			'-stroke', $arg{'stroke'},
			'-strokewidth', $arg{'stroke_width'},
			'-gravity', 'NorthWest',
			'-annotate', _offset($arg{'text_x'}, $arg{'text_y'}),
			$arg{'text'};
	}

	for my $layer (@{ $arg{'layers'} || [] }) {
		push @command,
			'(', $layer->{'path'},
			'-resize', $layer->{'w'} . 'x' . $layer->{'h'} . '!',
			'-alpha', 'set',
			'-channel', 'A',
			'-evaluate', 'multiply', $layer->{'opacity'},
			'+channel',
			')',
			'-gravity', 'NorthWest',
			'-geometry', _offset($layer->{'left'}, $layer->{'top'}),
			'-composite';
	}

	push @command, 'png32:' . $arg{'output'};
	return @command;
}

# ImageMagick geometry offsets: +x+y, with a real minus for a negative value.
# A box larger than the frame legitimately has a negative left or top.
sub _offset {
	my ($x, $y) = @_;
	my $sx = $x < 0 ? '-' . abs($x) : '+' . $x;
	my $sy = $y < 0 ? '-' . abs($y) : '+' . $y;
	return $sx . $sy;
}

# --- temporary files --------------------------------------------------------

# The base is the house's ~/.president/video-overlay, the system temp dir as a
# fallback, or an explicit override (used by the test). It is created 0700.
sub _base_dir {
	my ($create) = @_;
	my @candidates;

	if (defined $ENV{'JAWNOS_VIDEO_OVERLAY_DIR'} && length $ENV{'JAWNOS_VIDEO_OVERLAY_DIR'}) {
		push @candidates, $ENV{'JAWNOS_VIDEO_OVERLAY_DIR'};
	}
	if (defined &subs::home) {
		my $president = eval { subs::home('~/.president') };
		push @candidates, File::Spec->catdir($president, 'video-overlay')
			if defined $president && length $president;
	}
	if (defined $ENV{'HOME'} && length $ENV{'HOME'}) {
		push @candidates, File::Spec->catdir($ENV{'HOME'}, '.president', 'video-overlay');
	}
	push @candidates, File::Spec->catdir(File::Spec->tmpdir, 'jawnos-video-overlay');

	for my $dir (@candidates) {
		next unless defined $dir && length $dir;
		my $absolute = File::Spec->rel2abs($dir);
		unless (-d $absolute) {
			next unless $create;
			eval { File::Path::make_path($absolute, { mode => 0700 }); };
		}
		next unless -d $absolute;
		eval { chmod 0700, $absolute; };
		next unless -w $absolute && -x $absolute;
		return Cwd::abs_path($absolute) // $absolute;
	}
	return undef;
}

sub _call_dir {
	my $base = _base_dir(1);
	return undef unless defined $base;
	my $dir = eval {
		File::Temp::tempdir('overlay-XXXXXXXX', DIR => $base, CLEANUP => 0);
	};
	return undef unless defined $dir && -d $dir;
	eval { chmod 0700, $dir; };
	return Cwd::abs_path($dir) // $dir;
}

sub _discard {
	my ($dir) = @_;
	return unless defined $dir && length $dir && -d $dir;
	my $base = _base_dir(0);
	return unless defined $base;
	my $real_base = Cwd::abs_path($base);
	my $real = Cwd::abs_path($dir);
	return unless defined $real_base && defined $real;
	return unless _within($real, $real_base) && $real ne $real_base;
	eval { File::Path::remove_tree($real, { safe => 1 }); };
	return;
}

sub _write {
	my ($path, $bytes) = @_;
	return 0 unless defined $bytes;
	open my $fh, '>:raw', $path or return 0;
	my $ok = (print {$fh} $bytes) ? 1 : 0;
	$ok = 0 unless close $fh;
	return $ok;
}

# --- path safety ------------------------------------------------------------

sub _within {
	my ($path, $base) = @_;
	return 0 unless defined $path && defined $base && length $path && length $base;
	return 1 if $path eq $base;
	my $prefix = $base;
	$prefix =~ s{/+\z}{};
	return index($path, $prefix . '/') == 0 ? 1 : 0;
}

# Collapse . and .. without touching the filesystem, so a path whose parent no
# longer exists is still judged by where it really points.
sub _normal_abs {
	my ($path) = @_;
	my $absolute = File::Spec->rel2abs($path);
	my ($volume, $dirs, $file) = File::Spec->splitpath($absolute);
	my @parts = grep { length && $_ ne '.' } split m{/}, $dirs;
	my @out;
	for my $part (@parts) {
		if ($part eq '..') {
			pop @out if @out;
			next;
		}
		push @out, $part;
	}
	if (defined $file && length $file) {
		if ($file eq '..') {
			pop @out if @out;
			$file = '';
		}
		elsif ($file eq '.') {
			$file = '';
		}
	}
	my $root = length($volume) ? $volume : '/';
	my $joined = join('/', @out);
	my $dir = $joined eq ''
		? $root
		: ($root eq '/' ? "/$joined" : "$root$joined");
	return length($file) ? "$dir/$file" : $dir;
}

1;
