# tests-for: public/images/wallpapers/photos/ scripts/wallpaper_photos.pl lib/JawnOS/Domain/Name.pm templates/apps/display.html.ep perl/language.pl perl/subroutines.pl perl/help/topics_apps.pl
# covers:    The staged wallpaper photographs: every row is a real 1600 px
#            CC0/public-domain JPEG with a thumbnail, a known category and an
#            attribution entry; the Display picker renders one collapsible group
#            per category; and each theme preset names a picture of its tone.
use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use JSON::PP ();
use JawnOSTest;

my $repo = root();
my $dir  = "$repo/public/images/wallpapers/photos";
my $manifest_path = "$dir/manifest.json";
my @categories = qw(buildings people cityscapes underwater animals astronomy paintings cartoons technology);
my %category = map { $_ => 1 } @categories;

ok(-f $manifest_path, 'the photo catalog manifest is committed');
my $manifest_raw = read_file($manifest_path);
my $manifest = JSON::PP->new->utf8(1)->decode($manifest_raw);
is($manifest->{'dir'}, '/images/wallpapers/photos/', 'the manifest names its URL directory');
my @images = ref $manifest->{'images'} eq 'ARRAY' ? @{ $manifest->{'images'} } : ();
is(scalar @images, 54, 'the catalog holds fifty-four photographs');

my $attr = -f "$dir/ATTRIBUTION.md" ? read_file("$dir/ATTRIBUTION.md") : '';
ok(length $attr, 'ATTRIBUTION.md is committed');
like($attr, qr/CC0/i, 'and records the CC0 licence');

my $identify = `command -v identify 2>/dev/null`;
chomp $identify if defined $identify;
my $have_identify = ($identify && -x $identify) ? 1 : 0;

my (%count, %seen);
foreach my $img (@images) {
	my $file = $img->{'file'} // '';
	ok(length($file) && $file =~ /^[A-Za-z0-9._-]+$/, "$file is a plain file name");
	ok(!$seen{$file}++, "$file is listed once");
	my $path = "$dir/$file";
	ok(-f $path, "$file exists");
	next unless -f $path;
	my $want_bytes = (defined $img->{'max_bytes'} && $img->{'max_bytes'} =~ /^\d+$/ && $img->{'max_bytes'} > 0)
		? $img->{'max_bytes'} : 300 * 1024;
	cmp_ok(-s $path, '<=', $want_bytes, "$file is within its byte budget");
	if ($have_identify) {
		my $w = `identify -format '%w' "$path" 2>/dev/null`;
		my $want_width = (defined $img->{'width'} && $img->{'width'} =~ /^\d+$/ && $img->{'width'} > 0)
			? $img->{'width'} : 1600;
		is($w, $want_width, "$file is $want_width px wide");
	}
	my $thumb = $img->{'thumb'} // '';
	ok(length($thumb) && -f "$dir/$thumb", "$file has a thumbnail");
	like($img->{'license'} // '', qr/^(?:CC0|PD|Public Domain)/i, "$file is CC0 or public domain");
	like($img->{'tone'} // '', qr/^(?:light|dark)$/, "$file has a tone");
	ok($category{ $img->{'category'} // '' }, "$file has a known category");
	ok(length($img->{'title'} // ''), "$file has a title");
	ok(length($img->{'author'} // ''), "$file has an author");
	like($img->{'source'} // '', qr{^https?://}, "$file has a source");
	like($attr, qr/\Q$file\E/, "$file is credited in ATTRIBUTION.md");
	$count{ $img->{'category'} }++;
}

foreach my $category (@categories) {
	is($count{$category}, 6, "the $category group holds six photographs");
}

my $template = read_file("$repo/templates/apps/display.html.ep");
like($template, qr/<details class="display_wallpaper_group"/,
	'the picker draws collapsible groups');
like($template, qr/data-category="<%= &subs::html_text\(\$section->\{'key'\}\) %>"/,
	'each group carries its category');
like($template, qr/\$image->\{'thumb'\} \|\| \$image->\{'url'\}/,
	'the picker loads the thumbnail, not the full picture');

require "$repo/perl/language.pl";
my $english = $language::catalog{'en'} || {};
foreach my $key (qw(display.category.buildings display.category.people
	display.category.cityscapes display.category.underwater display.category.animals
	display.category.astronomy display.category.paintings display.category.cartoons
	display.category.technology display.category.wallpapers)) {
	ok(length($english->{$key} // ''), "the English catalog labels $key");
}

my %still = map { ($_->{'file'} // '') => $_ } @{ &subs::wallpaper_landscapes() };
foreach my $slug ( @subs::theme_preset_order ) {
	my $bundle = &subs::theme_bundle($slug);
	my $value  = $bundle->{'wallpaper'} // '';
	my ($file) = $value =~ /^landscape:(.+)$/;
	ok($file && $still{$file}, "$slug names a catalog picture");
	next unless $file && $still{$file};
	my $want = ($bundle->{'scheme'} // '') =~ /Dark$/ ? 'dark' : 'light';
	is($still{$file}->{'tone'}, $want, "$slug names a $want picture");
}

my $script = "$repo/scripts/wallpaper_photos.pl";
ok(-f $script, 'the staging script is committed');
my $code = -f $script ? read_file($script) : '';
like($code, qr/--check/, 'the script checks the catalog');
like($code, qr/--stage/, 'and stages one photograph');
like($code, qr/--drop/, 'and can remove one');
like($code, qr/--width/, 'and can stage a wider picture for a high-DPI phone');
like($code, qr/--max-bytes/, 'with its own byte budget');
like($code, qr/--restage/, 'and can restage an existing row at a higher width');
like($code, qr/sub tone_for_mean/, 'the script derives a light/dark tone from the encoded picture');
like($code, qr/\$tone = tone_for_mean\(\$mean\)/, 'a staged picture takes that tone unless --tone overrides it');
like($code, qr/\$entry->\{'tone'\} = tone_for_mean\(\$mean\)/, 'and a restage refreshes the row tone it already carried');

# The one function restage shares with stage, run on its own: the 0.45 cut is
# below the midpoint so a daylight scene with dark ground stays 'light'.
{
	my ($fn) = $code =~ /(sub tone_for_mean \{.*?\n\})/s;
	ok(defined $fn, 'tone_for_mean is a self-contained function');
	$fn =~ s/tone_for_mean/tone_for_mean_test/ if defined $fn;
	my $ok = defined $fn && eval "$fn\n1;";
	ok($ok, 'the function compiles on its own') or diag($@);
	my $tone = $ok ? \&tone_for_mean_test : undef;
	is($tone ? $tone->(0.2) : 'missing', 'dark', 'a dark mean gives a dark tone');
	is($tone ? $tone->(0.44) : 'missing', 'dark', 'just under the cut is dark');
	is($tone ? $tone->(0.45) : 'missing', 'light', 'the cut itself is light');
	is($tone ? $tone->(0.8) : 'missing', 'light', 'a bright mean gives a light tone');
	is($tone ? $tone->('x') : 'missing', 'dark', 'an unreadable mean falls to dark, never a blank tone');
}

done_testing();
