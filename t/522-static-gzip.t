# tests-for: lib/JawnOS.pm
# covers:    Static css/js/svg from public are served from a sidecar gzip or
#            compressed in process, while images stay raw; every handled file
#            response revalidates so a stale sidecar cannot pin old bytes.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/../lib";
use Test::More;
use Mojolicious;
use Mojo::Home;
use Test::Mojo;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use IO::Compress::Gzip qw(gzip $GzipError);
use IO::Uncompress::Gunzip qw(gunzip $GunzipError);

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

my $tmp = tempdir(CLEANUP => 1);
my $public = "$tmp/public";
make_path("$public/css", "$public/js", "$public/images");
$subs::HOME_DIR = "$tmp/sidehome";
my $sidecar_dir = "$subs::HOME_DIR/.president/asset_gz";
make_path("$sidecar_dir/css");

sub write_raw {
	my ($path, $bytes) = @_;
	open my $fh, '>:raw', $path or die "write $path: $!";
	print {$fh} $bytes;
	close $fh;
}

sub slurp_raw {
	my ($path) = @_;
	open my $fh, '<:raw', $path or die "read $path: $!";
	local $/;
	my $bytes = <$fh>;
	close $fh;
	return $bytes;
}

sub gzip_bytes {
	my ($bytes) = @_;
	my $out = '';
	gzip(\$bytes => \$out) or die $GzipError;
	return $out;
}

sub inflated {
	my ($bytes) = @_;
	my $out = '';
	return undef unless defined $bytes && gunzip(\$bytes => \$out);
	return $out;
}

my $css = "/* fixture */\n" . ('body { color: #123456; }' . "\n") x 80;
my $stale_css = "/* stale */\n" . ('.stale { margin: 1px; }' . "\n") x 80;
my $js = "console.log('fixture');\n" . ('var x = 1;' . "\n") x 100;
my $png = "\x89PNG\r\n\x1a\n" . ('x' x 1500);
my $html = '<html><body>' . ('word ' x 900) . '</body></html>';
ok(length($css) > 1024, 'the stylesheet fixture is over a kilobyte');
write_raw("$public/css/x.css", $css);
write_raw("$public/css/stale.css", $stale_css);
write_raw("$public/js/app.js", $js);
write_raw("$public/images/logo.png", $png);

my $app = Mojolicious->new;
$app->home(Mojo::Home->new($tmp));
$app->static->paths([$public]);
JawnOS::install_response_compression($app);
$app->routes->get('/css/x.css' => sub { shift->reply->static('css/x.css') });
$app->routes->get('/css/stale.css' => sub { shift->reply->static('css/stale.css') });
$app->routes->get('/js/app.js' => sub { shift->reply->static('js/app.js') });
$app->routes->get('/images/logo.png' => sub { shift->reply->static('images/logo.png') });
$app->routes->get('/page' => sub { shift->render(text => $html) });

my $t = Test::Mojo->new($app);

# The UA decompresses a gzip response and drops Content-Encoding by default.
# This probes the wire form: we send Accept-Encoding by hand, so turning the
# UA's own decompression off leaves the header and the bytes intact.
$t->ua->transactor->compressed(0);

# --- identity ----------------------------------------------------------------
$t->get_ok('/css/x.css')->status_is(200);
is($t->tx->res->headers->content_encoding, undef,
	'no Accept-Encoding means no Content-Encoding');
is($t->tx->res->body, $css, 'the identity body is the file untouched');
like($t->tx->res->headers->cache_control // '', qr/no-cache/,
	'a static stylesheet revalidates');

# --- a matching sidecar is served --------------------------------------------
my $src_mtime = (stat "$public/css/x.css")[9];
write_raw("$sidecar_dir/css/x.css.gz", gzip_bytes($css));
utime($src_mtime + 10, $src_mtime + 10, "$sidecar_dir/css/x.css.gz")
	or die "utime sidecar: $!";
$t->get_ok('/css/x.css', { 'Accept-Encoding' => 'gzip' })->status_is(200);
is($t->tx->res->headers->content_encoding, 'gzip', 'the sidecar response is gzipped');
like($t->tx->res->headers->vary // '', qr/Accept-Encoding/i, 'Vary names Accept-Encoding');
like($t->tx->res->headers->cache_control // '', qr/no-cache/,
	'a compressed static file still revalidates');
is(inflated($t->tx->res->body), $css, 'a matching sidecar inflates to the file');

# Prove the sidecar's own bytes were used: a sentinel payload cannot come from
# re-compressing the source.
write_raw("$sidecar_dir/css/x.css.gz", gzip_bytes('/* sidecar sentinel */'));
utime($src_mtime + 20, $src_mtime + 20, "$sidecar_dir/css/x.css.gz")
	or die "utime sentinel: $!";
$t->get_ok('/css/x.css', { 'Accept-Encoding' => 'gzip' })->status_is(200);
is(inflated($t->tx->res->body), '/* sidecar sentinel */',
	'the new sidecar bytes are served, not the source');

# --- a stale sidecar is ignored ----------------------------------------------
my $stale_mtime = (stat "$public/css/stale.css")[9];
write_raw("$sidecar_dir/css/stale.css.gz", gzip_bytes('/* sidecar sentinel */'));
utime($stale_mtime - 10, $stale_mtime - 10, "$sidecar_dir/css/stale.css.gz")
	or die "utime stale: $!";
$t->get_ok('/css/stale.css', { 'Accept-Encoding' => 'gzip' })->status_is(200);
is(inflated($t->tx->res->body), $stale_css,
	'a sidecar older than its source is ignored and the file is re-gzipped');

# --- a missing sidecar falls back to in-process gzip -------------------------
$t->get_ok('/js/app.js', { 'Accept-Encoding' => 'gzip' })->status_is(200);
is($t->tx->res->headers->content_encoding, 'gzip', 'a script with no sidecar is gzipped');
is(inflated($t->tx->res->body), $js, 'the in-process gzip inflates to the file');
like($t->tx->res->headers->cache_control // '', qr/no-cache/,
	'a compiled static script revalidates');

# --- media is never slurped --------------------------------------------------
$t->get_ok('/images/logo.png', { 'Accept-Encoding' => 'gzip' })->status_is(200);
is($t->tx->res->headers->content_encoding, undef, 'an image is never gzipped here');
is($t->tx->res->body, $png, 'the image bytes pass through untouched');

# --- rendered HTML still compresses ------------------------------------------
$t->get_ok('/page', { 'Accept-Encoding' => 'gzip' })->status_is(200);
is($t->tx->res->headers->content_encoding, 'gzip', 'a rendered page is still gzipped');
is(inflated($t->tx->res->body), $html, 'the memory-asset path is unchanged');

done_testing();
