#!/usr/bin/perl
# wallpaper_photos.pl - stage free-licensed photographs into the wallpaper
# catalog, and check the catalog that ships.
#
#   perl scripts/wallpaper_photos.pl --check
#   perl scripts/wallpaper_photos.pl --stage --commons "File:Name.jpg" \
#       --category cityscapes --slug hong-kong-typhoon [--tone dark]
#   perl scripts/wallpaper_photos.pl --stage --file /tmp/photo.jpg \
#       --category buildings --slug eye-museum \
#       --title "Eye film museum" --author "Fons Heijnsbroek" \
#       --license CC0 --source https://commons.wikimedia.org/wiki/File:...
#
# A staged photo is resized to 1600 px wide, stripped of metadata, encoded as
# JPEG (at most 300 KB), and given a 320 px thumbnail for the Display picker.
# The manifest and ATTRIBUTION.md are rewritten from the catalog every time, so
# the two can never drift.
#
# Only CC0 and public-domain files are accepted unless --allow-license names
# another licence. A Commons file is read through the API, which also supplies
# its author, licence and description page; the file itself is fetched at the
# 1600 px thumbnail size so a 10000 px original never crosses the wire.
use strict;
use warnings;
use FindBin;
use File::Basename qw(dirname basename);
use File::Path qw(make_path);
use File::Temp ();
use Mojo::JSON qw(decode_json);
use JSON::PP ();
use Mojo::UserAgent;

chdir "$FindBin::Bin/.." or die "cannot find the jawnos root: $!";

my $DIR       = 'public/images/wallpapers/photos';
my $MANIFEST  = "$DIR/manifest.json";
my $ATTR      = "$DIR/ATTRIBUTION.md";
my $URL_DIR   = '/images/wallpapers/photos/';
my $MAX_BYTES = 300 * 1024;
my $WIDTH     = 1600;
my $THUMB     = 320;

my @CATEGORIES = qw(buildings people cityscapes underwater animals astronomy paintings cartoons technology);
my %CATEGORY   = map { $_ => 1 } @CATEGORIES;

my ($check, $stage, $commons, $file, $category, $slug, $title, $author,
    $license, $source, $tone, $force, $bg, $allow_license) =
    (0, 0, '', '', '', '', '', '', '', '', '', 0, 'white', '');
my @drop;
for (my $i = 0; $i < @ARGV; $i++) {
	my $a = $ARGV[$i];
	if    ($a eq '--check') { $check = 1; next; }
	elsif ($a eq '--stage') { $stage = 1; next; }
	elsif ($a eq '--force') { $force = 1; next; }
	if    ($a eq '--commons'       && defined $ARGV[$i + 1]) { $commons       = $ARGV[++$i]; }
	elsif ($a eq '--file'          && defined $ARGV[$i + 1]) { $file          = $ARGV[++$i]; }
	elsif ($a eq '--category'      && defined $ARGV[$i + 1]) { $category      = $ARGV[++$i]; }
	elsif ($a eq '--slug'          && defined $ARGV[$i + 1]) { $slug          = $ARGV[++$i]; }
	elsif ($a eq '--title'         && defined $ARGV[$i + 1]) { $title         = $ARGV[++$i]; }
	elsif ($a eq '--author'        && defined $ARGV[$i + 1]) { $author        = $ARGV[++$i]; }
	elsif ($a eq '--license'       && defined $ARGV[$i + 1]) { $license       = $ARGV[++$i]; }
	elsif ($a eq '--source'        && defined $ARGV[$i + 1]) { $source        = $ARGV[++$i]; }
	elsif ($a eq '--tone'          && defined $ARGV[$i + 1]) { $tone          = $ARGV[++$i]; }
	elsif ($a eq '--drop') {
		while (defined $ARGV[$i + 1] && $ARGV[$i + 1] !~ /^--/) { push @drop, $ARGV[++$i]; }
	}
	elsif ($a eq '--bg'            && defined $ARGV[$i + 1]) { $bg            = $ARGV[++$i]; }
	elsif ($a eq '--allow-license' && defined $ARGV[$i + 1]) { $allow_license = $ARGV[++$i]; }
	elsif ($a eq '--help' || $a eq '-h') { usage(); exit 0; }
	else { die "unknown argument: $a\n"; }
}

usage() unless $check || $stage || @drop;
exit(drop_photos()) if @drop;
exit(check_catalog()) if $check;
exit(stage_photo());

sub usage {
	print <<'TEXT';
usage:
  perl scripts/wallpaper_photos.pl --check
  perl scripts/wallpaper_photos.pl --stage --commons "File:Name.jpg" --category CATEGORY --slug SLUG [--tone light|dark]
  perl scripts/wallpaper_photos.pl --stage --file PATH --category CATEGORY --slug SLUG --title T --author A --license CC0 --source URL

categories: buildings people cityscapes underwater animals astronomy paintings cartoons technology
TEXT
}

sub drop_photos {
	my %drop = map { $_ => 1 } @drop;
	my $manifest = read_json($MANIFEST);
	my @kept;
	foreach my $img ( @{ $manifest->{'images'} || [] } ) {
		my $file = $img->{'file'} // '';
		if ($drop{$file}) {
			unlink "$DIR/$file";
			unlink "$DIR/" . ($img->{'thumb'} // '') if length($img->{'thumb'} // '');
			print "dropped $file\n";
			next;
		}
		push @kept, $img;
	}
	$manifest->{'images'} = \@kept;
	write_json($MANIFEST, $manifest);
	write_attribution($manifest);
	return 0;
}

sub run {
	my @cmd = @_;
	system(@cmd) == 0 or die "command failed: @cmd\n";
}

sub read_json {
	my ($path) = @_;
	return {} unless -e $path;
	open(my $fh, '<:raw', $path) or die "read $path: $!";
	local $/;
	my $raw = <$fh> // '';
	close $fh;
	return {} unless $raw =~ /\S/;
	my $data = eval { JSON::PP->new->utf8(1)->decode($raw) };
	die "$path is not valid JSON\n" unless ref $data eq 'HASH';
	return $data;
}

sub write_json {
	my ($path, $data) = @_;
	my $out = JSON::PP->new->utf8(1)->pretty->encode($data);
	make_path(dirname($path));
	open(my $fh, '>:raw', $path) or die "write $path: $!";
	print $fh $out;
	close $fh;
}

sub ua {
	my $ua = Mojo::UserAgent->new;
	$ua->transactor->name('JawnOS-wallpaper-photos/1.0 (https://jawnos.org)');
	$ua->connect_timeout(20);
	$ua->request_timeout(120);
	return $ua;
}

# Fetch one Commons file's metadata and its 1600 px rendition. Wikimedia asks
# for a descriptive User-Agent and a slow cadence; a rate-limit answer is given
# several chances before it is fatal.
sub commons_meta {
	my ($ua, $title) = @_;
	$title = "File:$title" unless $title =~ /^File:/i;
	my $url = 'https://commons.wikimedia.org/w/api.php?action=query&format=json&prop=imageinfo'
		. '&iiprop=url%7Csize%7Cextmetadata&iiurlwidth=' . $WIDTH
		. '&titles=' . uri_escape($title);
	my @wait = (3, 6, 12, 24);
	my $body;
	for my $attempt (0 .. $#wait) {
		my $tx  = $ua->get($url);
		my $res = $tx->res;
		my $text = $res->body // '';
		if ($res->is_success && $text =~ /^\s*\{/) { $body = $text; last; }
		if ($text =~ /too many requests/i || ($res->code // 0) == 429) {
			sleep $wait[$attempt];
			next;
		}
		die "Commons API failed for $title: " . ($res->code // '?') . " $text\n";
	}
	die "Commons API kept rate-limiting; try again later\n" unless defined $body;
	my $data = eval { decode_json($body) };
	die "Commons API returned invalid JSON for $title\n" unless ref $data eq 'HASH';
	my @pages = values %{ $data->{'query'}{'pages'} || {} };
	die "Commons has no file named $title\n" unless @pages;
	my $info = $pages[0]{'imageinfo'}[0];
	die "Commons has no imageinfo for $title\n" unless ref $info eq 'HASH';
	my $meta = $info->{'extmetadata'} || {};
	return {
		url     => $info->{'thumburl'} || $info->{'url'},
		width   => $info->{'thumbwidth'} || $info->{'width'} || 0,
		height  => $info->{'thumbheight'} || $info->{'height'} || 0,
		title   => clean_text($meta->{'ObjectName'}{'value'}) || strip_file($title),
		author  => clean_text($meta->{'Artist'}{'value'}) || 'Unknown',
		license => clean_text($meta->{'LicenseShortName'}{'value'}) || 'Unknown',
		source  => $info->{'descriptionurl'} || "https://commons.wikimedia.org/wiki/$title",
	};
}

sub uri_escape {
	my ($s) = @_;
	$s =~ s/([^A-Za-z0-9_.~-])/sprintf('%%%02X', ord $1)/ge;
	return $s;
}

sub clean_text {
	my ($s) = @_;
	return '' unless defined $s;
	$s =~ s/<[^>]+>//g;
	$s =~ s/&amp;/&/g;
	$s =~ s/&quot;/"/g;
	$s =~ s/&#039;/'/g;
	$s =~ s/&lt;/</g;
	$s =~ s/&gt;/>/g;
	$s =~ s/\s+/ /g;
	$s =~ s/^\s+|\s+$//g;
	return $s;
}

sub strip_file {
	my ($t) = @_;
	$t =~ s/^File://i;
	$t =~ s/\.[A-Za-z0-9]+$//;
	return $t;
}

sub slugify {
	my ($s) = @_;
	$s = lc $s;
	$s =~ s/[^a-z0-9]+/-/g;
	$s =~ s/^-+|-+$//g;
	$s = substr($s, 0, 48);
	return $s;
}

sub next_name {
	my ($manifest, $category, $slug) = @_;
	my $n = 0;
	foreach my $img ( @{ $manifest->{'images'} || [] } ) {
		$n++ if ($img->{'category'} // '') eq $category;
	}
	my %used = map { ($_->{'file'} // '') => 1 } @{ $manifest->{'images'} || [] };
	for my $i ($n + 1 .. $n + 99) {
		my $name = sprintf('%s-%02d-%s.jpg', $category, $i, $slug);
		return $name unless $used{$name};
	}
	die "cannot find a free file name for $category/$slug\n";
}

sub stage_photo {
	die "--category is required\n" unless length $category;
	die "unknown category '$category' (want @CATEGORIES)\n" unless $CATEGORY{$category};
	my $manifest = read_json($MANIFEST);
	$manifest->{'dir'} = $URL_DIR unless defined $manifest->{'dir'};
	$manifest->{'images'} = [] unless ref $manifest->{'images'} eq 'ARRAY';

	my $ua = ua();
	my $temp_holder;
	if (length $commons) {
		my $meta = commons_meta($ua, $commons);
		$temp_holder = File::Temp->new(SUFFIX => '.img', TMPDIR => 1);
		$file = $temp_holder->filename;
		my $tx = $ua->get($meta->{'url'});
		die "download failed: " . ($tx->res->code // '?') . "\n" unless $tx->res->is_success;
		open(my $fh, '>:raw', $file) or die "write $file: $!";
		print $fh $tx->res->body;
		close $fh;
		$title   = $meta->{'title'}   unless length $title;
		$author  = $meta->{'author'}  unless length $author;
		$license = $meta->{'license'} unless length $license;
		$source  = $meta->{'source'}  unless length $source;
	}
	else {
		die "--file is required (or --commons)\n" unless length $file && -f $file;
		die "--title is required with --file\n" unless length $title;
		die "--license is required with --file\n" unless length $license;
		die "--source is required with --file\n" unless length $source;
		$author = 'Unknown' unless length $author;
	}
	$slug = slugify($slug || $title) unless length $slug;
	die "--slug is required\n" unless length $slug;

	my $ok_license = $license =~ /^(?:CC0|PD|Public\s*Domain)/i;
	$ok_license = 1 if length $allow_license && $license =~ /\Q$allow_license\E/i;
	die "licence '$license' is not CC0 or public domain (use --allow-license to override)\n" unless $ok_license;

	my $name = next_name($manifest, $category, $slug);
	my $out  = "$DIR/$name";
	(my $thumb = $out) =~ s/\.jpg$/.thumb.jpg/;
	make_path($DIR);

	# Resize, orient and strip metadata. A photo is flattened onto a chosen
	# background so a transparent PNG cannot turn into a black band.
	my $q = 82;
	my $bytes = 0;
	for (;;) {
		run('magick', $file,
			'-auto-orient', '-background', $bg, '-alpha', 'remove', '-alpha', 'off',
			'-colorspace', 'sRGB', '-resize', "${WIDTH}x>", '-strip',
			'-sampling-factor', '4:2:0', '-quality', $q, $out);
		$bytes = -s $out || 0;
		last if $bytes <= $MAX_BYTES;
		$q -= 4;
		if ($q < 40) {
			# A very detailed frame can miss the budget even at q40. Let the
			# JPEG encoder pick the quality that hits the cap; the width and
			# the visible picture stay the same.
			run('magick', $file,
				'-auto-orient', '-background', $bg, '-alpha', 'remove', '-alpha', 'off',
				'-colorspace', 'sRGB', '-resize', "${WIDTH}x>", '-strip',
				'-sampling-factor', '4:2:0', '-quality', 70,
				'-define', "jpeg:extent=$MAX_BYTES", $out);
			$bytes = -s $out || 0;
			last;
		}
	}
	if ($bytes > $MAX_BYTES) { unlink $out; die "cannot bring $name under $MAX_BYTES bytes\n"; }
	my $w = `identify -format '%w' "$out"`;
	die "staged image is not ${WIDTH}px wide: $w\n" unless $w =~ /^\d+$/ && $w == $WIDTH;
	run('magick', $out, '-resize', "${THUMB}x", '-strip', '-quality', 78, $thumb);

	my $mean = `magick "$out" -colorspace Gray -format '%[fx:mean]' info:`;
	chomp $mean;
	$mean = 0 unless $mean =~ /^[0-9.]+$/;
	$tone = lc $tone if length $tone;
	die "--tone must be light or dark\n" if length $tone && $tone !~ /^(?:light|dark)$/;
	$tone = $mean < 0.45 ? 'dark' : 'light' unless length $tone;

	my $entry = {
		file     => $name,
		thumb    => basename($thumb),
		title    => $title,
		author   => $author,
		license  => $license,
		source   => $source,
		category => $category,
		tone     => $tone,
	};
	$manifest->{'images'} = [ grep { ($_->{'file'} // '') ne $name } @{ $manifest->{'images'} } ]
		if $force;
	push @{ $manifest->{'images'} }, $entry;
	write_json($MANIFEST, $manifest);
	write_attribution($manifest);
	printf "staged %s (%d KB, %s, mean %.3f)\n", $name, int($bytes / 1024), $tone, $mean;
	return 0;
}

sub write_attribution {
	my ($manifest) = @_;
	my %by = map { $_ => [] } @CATEGORIES;
	foreach my $img ( @{ $manifest->{'images'} || [] } ) {
		my $c = $img->{'category'} // '';
		next unless $by{$c};
		push @{ $by{$c} }, $img;
	}
	open(my $fh, '>:encoding(UTF-8)', $ATTR) or die "write $ATTR: $!";
	print $fh "# Wallpaper photographs - attribution\n\n";
	print $fh "Every photograph here is released under **CC0 1.0** or is in the\n";
	print $fh "**public domain**. Each was resized to 1600 px wide, stripped of metadata\n";
	print $fh "and re-encoded as JPEG (at most 300 KB); a 320 px thumbnail sits beside it\n";
	print $fh "for the Display picker. Attribution is not legally required for CC0 or\n";
	print $fh "public-domain material, but the author and source are recorded here anyway.\n\n";
	print $fh "The catalog is generated and checked by `scripts/wallpaper_photos.pl`:\n";
	print $fh "`--check` validates every row, `--stage` adds one.\n\n";
	my $first = 1;
	foreach my $category (@CATEGORIES) {
		my @list = sort { ($a->{'file'} // '') cmp ($b->{'file'} // '') } @{ $by{$category} };
		next unless @list;
		print $fh "\n" unless $first;
		$first = 0;
		(my $heading = ucfirst $category) =~ s/_/ /g;
		print $fh "## $heading\n\n";
		print $fh "| File | Title | Author | Licence | Source |\n";
		print $fh "| --- | --- | --- | --- | --- |\n";
		foreach my $img (@list) {
			my $src = $img->{'source'} // '';
			$src = "<$src>" if $src =~ m{^https?://};
			print $fh '| `' . ($img->{'file'} // '') . '` | '
				. ($img->{'title'} // '') . ' | '
				. ($img->{'author'} // '') . ' | '
				. ($img->{'license'} // '') . ' | '
				. $src . " |\n";
		}
	}
	close $fh;
}

sub check_catalog {
	my $manifest = read_json($MANIFEST);
	my @images = ref $manifest->{'images'} eq 'ARRAY' ? @{ $manifest->{'images'} } : ();
	die "catalog has no images\n" unless @images;
	my $attr_text = '';
	if (-e $ATTR) {
		open(my $fh, '<:encoding(UTF-8)', $ATTR) or die "read $ATTR: $!";
		local $/;
		$attr_text = <$fh> // '';
		close $fh;
	}
	my (@errors, %seen, %count);
	foreach my $img (@images) {
		my $file     = $img->{'file'} // '';
		my $thumb    = $img->{'thumb'} // '';
		my $category = $img->{'category'} // '';
		my $tone     = $img->{'tone'} // '';
		push @errors, "$file: duplicate file name" if $seen{$file}++;
		push @errors, "$file: unknown category '$category'" unless $CATEGORY{$category};
		push @errors, "$file: tone must be light or dark" unless $tone =~ /^(?:light|dark)$/;
		push @errors, "$file: licence must be CC0 or public domain"
			unless ($img->{'license'} // '') =~ /^(?:CC0|PD|Public\s*Domain)/i;
		my $path = "$DIR/$file";
		unless (-f $path) { push @errors, "$file: missing"; next; }
		push @errors, "$file: over 300 KB" if (-s $path) > $MAX_BYTES;
		my $w = `identify -format '%w' "$path" 2>/dev/null`;
		push @errors, "$file: not 1600 px wide" unless $w =~ /^\d+$/ && $w == $WIDTH;
		push @errors, "$file: missing thumbnail $thumb"
			unless length($thumb) && -f "$DIR/$thumb";
		push @errors, "$file: not credited in ATTRIBUTION.md"
			unless index($attr_text, $file) >= 0;
		$count{$category}++;
	}
	foreach my $c (@CATEGORIES) {
		push @errors, "category $c has no photos" unless $count{$c};
	}
	if (@errors) {
		print STDERR "wallpaper catalog is not valid:\n";
		print STDERR "  $_\n" for @errors;
		return 1;
	}
	printf "wallpaper catalog OK: %d photos in %d categories\n",
		scalar(@images), scalar(keys %count);
	return 0;
}
