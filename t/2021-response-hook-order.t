# tests-for: lib/JawnOS.pm
# covers:    after_dispatch is emitted in reverse registration order, so the
#            WebP hook is registered AFTER compression and therefore runs FIRST;
#            an icon-set SVG reaches it as a file asset and its WebP sidecar
#            wins over a gzip of the SVG. Also pins static_gzip_type and the
#            WebP sidecar path helper.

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
use B ();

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

# --- which static files may be gzipped ---------------------------------------
ok(JawnOS::static_gzip_type('image/svg+xml'),
	'an SVG file asset is a static gzip type (the bug target)');
ok(JawnOS::static_gzip_type('text/css; charset=utf-8'),
	'a stylesheet is a static gzip type');
ok(JawnOS::static_gzip_type('application/javascript'),
	'a script is a static gzip type');
ok(!JawnOS::static_gzip_type('image/png'), 'a PNG is never slurped for gzip');
ok(!JawnOS::static_gzip_type('application/octet-stream'),
	'octet-stream is not a static gzip type');

# --- the WebP sidecar path ---------------------------------------------------
my $base = '/tmp/webp-order-base';
is(JawnOS::static_webp_sidecar_path('/x/public/icons/a.svg', $base),
	"$base/public/icons/a.svg.webp",
	'an icon SVG resolves to its public-relative WebP sidecar');

# --- registration order ------------------------------------------------------
# Identify each hook by the source line of the anonymous sub it installs. The
# two installers live in the same file, so these lines are stable references;
# this needs no DB and never boots the app.
sub sub_line {
	my ($code) = @_;
	return B::svref_2object($code)->START->line;
}

my $compress_probe = Mojolicious->new;
JawnOS::install_response_compression($compress_probe);
my $webp_probe = Mojolicious->new;
JawnOS::install_webp_negotiation($webp_probe);

my $compress_line = sub_line($compress_probe->plugins->{events}{after_dispatch}[0]);
my $webp_line = sub_line($webp_probe->plugins->{events}{after_dispatch}[0]);
isnt($compress_line, $webp_line, 'the two installers register distinct hooks');

# The order startup uses: compression first, WebP last. Under the reverse emit
# the last registered runs first, so WebP runs first.
my $app = Mojolicious->new;
JawnOS::install_response_compression($app);
JawnOS::install_webp_negotiation($app);
my $hooks = $app->plugins->{events}{after_dispatch};
is(scalar @$hooks, 2, 'both response hooks are installed');
is(sub_line($hooks->[0]), $compress_line, 'compression is registered first');
is(sub_line($hooks->[1]), $webp_line, 'WebP is registered after compression');
cmp_ok($hooks->[1], '!=', $hooks->[0], 'the hooks are distinct coderefs');

# --- the intended behaviour, end to end --------------------------------------
my $tmp = tempdir(CLEANUP => 1);
my $public = "$tmp/public";
make_path("$public/icons");
$subs::HOME_DIR = "$tmp/sidehome";
my $webp_dir = "$subs::HOME_DIR/.president/asset_webp/public/icons";
make_path($webp_dir);

sub write_raw {
	my ($path, $bytes) = @_;
	open my $fh, '>:raw', $path or die "write $path: $!";
	print {$fh} $bytes;
	close $fh;
}

# Longer than the 512-byte gzip floor, so a mis-ordered hook really would gzip.
my $svg = '<svg xmlns="http://www.w3.org/2000/svg" width="512" height="512" viewBox="0 0 512 512">'
	. ('<rect x="1" y="1" width="10" height="10" fill="#333"/>' x 20) . '</svg>';
my $webp = "RIFF\x10\x00\x00\x00WEBP" . ('w' x 100);
ok(length($svg) >= 512, 'the SVG fixture is over the gzip floor');
write_raw("$public/icons/a.svg", $svg);
write_raw("$webp_dir/a.svg.webp", $webp);
my $src_mtime = (stat "$public/icons/a.svg")[9];
utime($src_mtime + 10, $src_mtime + 10, "$webp_dir/a.svg.webp") or die "utime sidecar: $!";

sub build_app {
	my ($compress_first) = @_;
	my $app = Mojolicious->new;
	$app->home(Mojo::Home->new($tmp));
	$app->static->paths([$public]);
	if ($compress_first) {
		# The startup order: compression first, WebP last (so WebP runs first).
		JawnOS::install_response_compression($app);
		JawnOS::install_webp_negotiation($app);
	} else {
		# The inverted order, kept only to show the regression would be caught.
		JawnOS::install_webp_negotiation($app);
		JawnOS::install_response_compression($app);
	}
	$app->routes->get('/icons/a.svg' => sub { shift->reply->static('icons/a.svg') });
	return $app;
}

my $t = Test::Mojo->new(build_app(1));
# Send both Accept headers by hand: the WebP sidecar must beat a gzip of the SVG.
$t->ua->transactor->compressed(0);
$t->get_ok('/icons/a.svg' => {
	Accept => 'image/webp,*/*',
	'Accept-Encoding' => 'gzip',
})->status_is(200);
is($t->tx->res->headers->content_type, 'image/webp',
	'the WebP sidecar is chosen before the SVG can be gzipped');
is($t->tx->res->headers->content_encoding, undef,
	'the WebP body is not gzipped');
is($t->tx->res->body, $webp, 'the sidecar bytes are served, not the SVG');

# The inverted order proves the ordering matters: compression runs first, turns
# the SVG into a gzipped memory body, and the WebP hook can no longer see a file
# asset. This is exactly the bug the startup order avoids.
my $buggy = Test::Mojo->new(build_app(0));
$buggy->ua->transactor->compressed(0);
$buggy->get_ok('/icons/a.svg' => {
	Accept => 'image/webp,*/*',
	'Accept-Encoding' => 'gzip',
})->status_is(200);
is($buggy->tx->res->headers->content_type, 'image/svg+xml',
	'inverted order serves the SVG type, never the sidecar');
is($buggy->tx->res->headers->content_encoding, 'gzip',
	'inverted order gzips the SVG into a memory body first');

done_testing();
