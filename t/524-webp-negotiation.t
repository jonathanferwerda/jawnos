# tests-for: lib/JawnOS.pm
# covers:    A public PNG or an icon-set SVG is replaced by its lossless WebP
#            cache sidecar when the browser accepts image/webp; otherwise, and
#            on a stale or missing sidecar, the source is served untouched.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/../lib";
use Test::More;
use Mojolicious;
use Mojo::Home;
use Test::Mojo;
use Mojo::Date;
use File::Temp qw(tempdir);
use File::Path qw(make_path);

# The sidecar resolver asks subs::home, which the app loads from the domain
# layer. A tiny stand-in keeps the probe off the real ~/.president.
package subs;

our $HOME_DIR = '';

sub home {
	my ($path) = @_;
	$path //= '';
	$path =~ s{^~}{$HOME_DIR};
	return $path;
}

package main;

require JawnOS;

# --- the Accept header -------------------------------------------------------
ok(JawnOS::webp_accepted('image/webp'), 'explicit image/webp is accepted');
ok(JawnOS::webp_accepted('image/avif,image/webp,image/apng,image/*,*/*;q=0.8'),
	'a browser list naming image/webp is accepted');
ok(JawnOS::webp_accepted('image/*'), 'the image wildcard is accepted');
ok(!JawnOS::webp_accepted('image/webp;q=0'), 'image/webp;q=0 is a refusal');
ok(!JawnOS::webp_accepted('image/webp;q=0, image/*;q=1'),
	'an explicit refusal beats the wildcard');
ok(!JawnOS::webp_accepted('image/png'), 'a PNG-only list is not WebP');
ok(!JawnOS::webp_accepted(''), 'an empty Accept is not WebP');

# --- the sidecar path --------------------------------------------------------
my $base = '/tmp/webp-base';
is(JawnOS::static_webp_sidecar_path('/x/public/images/logo.png', $base),
	"$base/public/images/logo.png.webp", 'the public-relative path is mirrored');
is(JawnOS::static_webp_sidecar_path('/x/public/icons/a b.png', $base),
	"$base/public/icons/a b.png.webp", 'a space in a filename survives');
ok(!defined JawnOS::static_webp_sidecar_path('', $base), 'an empty path has no sidecar');

# --- the response hook -------------------------------------------------------
my $tmp = tempdir(CLEANUP => 1);
my $public = "$tmp/public";
make_path("$public/images");
$subs::HOME_DIR = "$tmp/sidehome";
my $sidecar = "$subs::HOME_DIR/.president/asset_webp/public/images/logo.png.webp";
make_path("$subs::HOME_DIR/.president/asset_webp/public/images");

sub write_raw {
	my ($path, $bytes) = @_;
	open my $fh, '>:raw', $path or die "write $path: $!";
	print {$fh} $bytes;
	close $fh;
}

my $png  = "\x89PNG\r\n\x1a\n" . ('p' x 200);
my $webp = "RIFF\x10\x00\x00\x00WEBP" . ('w' x 100);
write_raw("$public/images/logo.png", $png);
write_raw($sidecar, $webp);
my $src_mtime = (stat "$public/images/logo.png")[9];
utime($src_mtime + 10, $src_mtime + 10, $sidecar) or die "utime sidecar: $!";

my $app = Mojolicious->new;
$app->home(Mojo::Home->new($tmp));
$app->static->paths([$public]);
JawnOS::install_webp_negotiation($app);
$app->routes->get('/images/logo.png' => sub { shift->reply->static('images/logo.png') });

# The icon-set SVG reference uses the same sidecar path; the server returns the
# rasterized WebP with the .svg URL, so the browser builds no SVG document.
my $svg_bytes = '<svg xmlns="http://www.w3.org/2000/svg" width="512" height="512" viewBox="0 0 512 512"><rect width="512" height="512" fill="#333"/></svg>';
my $svg_sidecar = "$subs::HOME_DIR/.president/asset_webp/public/images/icon.svg.webp";
write_raw("$public/images/icon.svg", $svg_bytes);
write_raw($svg_sidecar, $webp);
my $svg_mtime = (stat "$public/images/icon.svg")[9];
utime($svg_mtime + 10, $svg_mtime + 10, $svg_sidecar) or die "utime svg sidecar: $!";
$app->routes->get('/images/icon.svg' => sub { shift->reply->static('images/icon.svg') });

# A percent-encoded name (the built-in Mr. President icon) must resolve too.
my $space_svg = "$public/images/icon space.svg";
my $space_sidecar = "$subs::HOME_DIR/.president/asset_webp/public/images/icon space.svg.webp";
write_raw($space_svg, $svg_bytes);
write_raw($space_sidecar, $webp);
my $space_mtime = (stat $space_svg)[9];
utime($space_mtime + 10, $space_mtime + 10, $space_sidecar) or die "utime space sidecar: $!";
$app->routes->get('/images/icon space.svg' => sub { shift->reply->static('images/icon space.svg') });

my $t = Test::Mojo->new($app);

$t->get_ok('/images/logo.png', { Accept => 'image/webp' })->status_is(200);
is($t->tx->res->headers->content_type, 'image/webp',
	'the WebP representation is chosen');
like($t->tx->res->headers->vary // '', qr/Accept/i, 'Vary names Accept');
is($t->tx->res->body, $webp, 'the sidecar bytes are served, not the PNG');
my $webp_etag = $t->tx->res->headers->etag;
my $webp_lm   = $t->tx->res->headers->last_modified;

$t->get_ok('/images/logo.png')->status_is(200);
is($t->tx->res->headers->content_type, 'image/png',
	'a browser without WebP gets the PNG');
is($t->tx->res->body, $png, 'the PNG is untouched');
isnt($webp_etag, $t->tx->res->headers->etag,
	'the WebP representation has its own ETag');
isnt($webp_lm, $t->tx->res->headers->last_modified,
	'and its own Last-Modified');

$t->get_ok('/images/logo.png', { Accept => 'image/webp;q=0' })->status_is(200);
is($t->tx->res->headers->content_type, 'image/png', 'q=0 is a refusal');

# A sidecar older than its source is never trusted: a replaced PNG must reach
# the screen, even before the cache is rebuilt.
utime($src_mtime - 10, $src_mtime - 10, $sidecar) or die "utime stale: $!";
$t->get_ok('/images/logo.png', { Accept => 'image/webp' })->status_is(200);
is($t->tx->res->headers->content_type, 'image/png', 'an older sidecar is ignored');
is($t->tx->res->body, $png, 'the stale sidecar is never served');

# A missing sidecar is the normal state on a machine that has not run the
# cache pass; it must not cost the image.
unlink $sidecar;
$t->get_ok('/images/logo.png', { Accept => 'image/webp' })->status_is(200);
is($t->tx->res->headers->content_type, 'image/png', 'no sidecar means no WebP');
is($t->tx->res->body, $png, 'the PNG is served');

# --- the icon-set SVG reference ------------------------------------------------
$t->get_ok('/images/icon.svg', { Accept => 'image/webp' })->status_is(200);
is($t->tx->res->headers->content_type, 'image/webp',
	'the SVG reference serves its WebP sidecar');
is($t->tx->res->body, $webp, 'the raster bytes are served, not the SVG');
my $svg_webp_etag = $t->tx->res->headers->etag;
my $svg_webp_lm   = $t->tx->res->headers->last_modified;
$t->get_ok('/images/icon.svg')->status_is(200);
is($t->tx->res->headers->content_type, 'image/svg+xml',
	'a browser without WebP gets the SVG');
is($t->tx->res->body, $svg_bytes, 'the SVG is untouched');
my $svg_etag = $t->tx->res->headers->etag;
isnt($svg_webp_etag, $svg_etag,
	'the SVG sidecar ETag differs from the SVG ETag');
isnt($svg_webp_lm, $t->tx->res->headers->last_modified,
	'and its Last-Modified differs from the SVG');

# A rebuilt sidecar changes the representation at the same URL; a browser
# revalidating with the old validators must see a fresh response, not 304.
my $webp2 = "RIFF\x10\x00\x00\x00WEBP" . ('W' x 100);
write_raw($svg_sidecar, $webp2);
utime($svg_mtime + 20, $svg_mtime + 20, $svg_sidecar) or die "utime rebuilt sidecar: $!";
$t->get_ok('/images/icon.svg', { Accept => 'image/webp' })->status_is(200);
is($t->tx->res->body, $webp2, 'the rebuilt sidecar is served');
my $rebuilt_etag = $t->tx->res->headers->etag;
isnt($rebuilt_etag, $svg_webp_etag, 'the rebuilt sidecar changes the ETag');
isnt($t->tx->res->headers->last_modified, $svg_webp_lm,
	'and its Last-Modified');

# The browser revalidates with the validator stored with its cached WebP, which
# before the rebuild was the source SVG's ETag. The static handler would answer
# 304 for the SVG; the WebP hook must instead see the sidecar's validators and
# send the rebuilt raster.
$t->get_ok('/images/icon.svg', { Accept => 'image/webp', 'If-None-Match' => $svg_etag })
	->status_is(200);
is($t->tx->res->headers->content_type, 'image/webp',
	'an old source ETag still gets the WebP sidecar');
is($t->tx->res->body, $webp2, 'the rebuilt raster is served, not 304');
$t->get_ok('/images/icon.svg', { Accept => 'image/webp',
	'If-Modified-Since' => Mojo::Date->new($svg_mtime)->to_string })->status_is(200);
is($t->tx->res->body, $webp2, 'an old source date still gets the rebuilt raster');

# A client holding the new sidecar validator gets a real 304 with the WebP type.
$t->get_ok('/images/icon.svg', { Accept => 'image/webp', 'If-None-Match' => $rebuilt_etag })
	->status_is(304);
is($t->tx->res->headers->content_type, 'image/webp',
	'304 names the WebP representation');

# A client without WebP still gets the normal 304 from the source validators.
$t->get_ok('/images/icon.svg', { 'If-None-Match' => $svg_etag })->status_is(304);
is($t->tx->res->headers->content_type, 'image/svg+xml',
	'and the SVG keeps its own 304');

# A percent-encoded filename (Mr. President.svg) must resolve the source on the
# 304 path and serve the sidecar, not the SVG's 304.
$t->get_ok('/images/icon%20space.svg')->status_is(200);
my $space_etag = $t->tx->res->headers->etag;
$t->get_ok('/images/icon%20space.svg', { Accept => 'image/webp', 'If-None-Match' => $space_etag })
	->status_is(200);
is($t->tx->res->headers->content_type, 'image/webp',
	'a percent-encoded name resolves its WebP sidecar');
is($t->tx->res->body, $webp, 'and serves the raster');

done_testing();
