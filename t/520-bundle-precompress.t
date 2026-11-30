# tests-for: lib/JawnOS/Controller/js_misc.pm lib/JawnOS/Manager/Part08.pm lib/JawnOS/Manager/Index.pm lib/JawnOS/Manager/Declarations.pm scripts/prebuild_bundle.pl
# covers:    the persisted bundle cache: two-line signatures, gzip sidecars,
#            content ETags that survive an mtime-only checkout, and the one-time
#            no-minifier warning

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/../lib", "$FindBin::Bin/lib", "lib";
use Test::More;
use Cwd qw(getcwd);
use File::Path qw(make_path);
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use IO::Compress::Gzip qw(gzip);
use IO::Uncompress::Gunzip qw(gunzip $GunzipError);
use Mojolicious;
use Mojo::Message::Request;
use Mojo::Message::Response;
use Mojo::Util qw(md5_sum);
use Test::Mojo;

# The bundle route builds 3 MB of JavaScript and serves it from a cache under
# ~/.president. The cache used to be one line (the stat signature) and the
# gzip body lived only in the worker that made it. These pin the three additions
# that make a pull cheap: a gzip sidecar, a content hash on line 2, and a
# builder the prebuild script shares with the route.
#
# Loading the whole Manager would boot the app (config, database, hooks). The
# helpers below are pure file work, so Part08 is loaded directly and the tree is
# a temp directory; the prebuild script is pinned by source (it calls these same
# helpers) and by `perl -c`, which the runner does not do here.

my $loaded = eval {
	local $SIG{__WARN__} = sub {};
	require JawnOS::Manager::Part08;
	require JawnOS::Controller::js_misc;
	1;
};
plan skip_all => "Manager::Part08 and js_misc could not load without the app: $@" unless $loaded;

# The real helper expands an index and the parts folder beside it. Standalone
# Part08 does not load the domain layer, so keep the same contract here.
unless (defined &subs::js_part_files) {
	*subs::js_part_files = sub {
		my $rel = shift // '';
		$rel =~ s{^/+}{};
		$rel = 'public/' . $rel unless $rel =~ m{^public/};
		return () unless -f $rel;
		my @files = ($rel);
		(my $dir = $rel) =~ s{\.js$}{};
		push @files, sort grep { -f } glob("$dir/*.js") if -d $dir;
		return @files;
	};
}

# A Controller-shaped object is all the serving helper reads: req, res and the
# response methods Mojo::Message already provides.
{
	package FakeCtl;
	sub new { my ($class, $req, $res) = @_; return bless { req => $req, res => $res }, $class }
	sub req { return $_[0]->{'req'} }
	sub res { return $_[0]->{'res'} }
}

{
	package FakeLog;
	sub new { return bless { warns => [] }, shift }
	sub warn { my ($self, $msg) = @_; push @{ $self->{'warns'} }, $msg; return }
	sub warns { return @{ $_[0]->{'warns'} } }
}

sub controller {
	my (%opt) = @_;
	my $req = Mojo::Message::Request->new;
	my $res = Mojo::Message::Response->new;
	$req->headers->accept_encoding($opt{'accept_encoding'}) if defined $opt{'accept_encoding'};
	$req->headers->if_none_match($opt{'if_none_match'}) if defined $opt{'if_none_match'};
	return FakeCtl->new($req, $res);
}

my $tree = tempdir(CLEANUP => 1);
make_path("$tree/public/js/demo");
write_file("$tree/public/js/demo.js", "var demo = 1;\n");
write_file("$tree/public/js/demo/01_part.js", "var demoPart = 2;\n");
my $cache = "$tree/cache";

{
	my $oldcwd = getcwd();
	chdir $tree or die "chdir $tree: $!\n";
	local @Manager::manager_core_files = ('/js/demo.js');
	# Never shell out to a minifier here: the bytes are what matters.
	local $Manager::js_minifier = '';

	my ($sig, $files) = Manager::manager_bundle_signature();
	is_deeply($files, ['public/js/demo.js', 'public/js/demo/01_part.js'],
		'the signature walks the index and its parts in name order');

	my ($body, $ready_sig, $hash) = Manager::manager_bundle_prepare({
		sig => $sig, files => $files, cache_dir => $cache,
	});
	is($ready_sig, $sig, 'prepare returns the signature it wrote');
	is($hash, md5_sum($body), 'prepare returns the md5 of the built payload');

	my ($path, $sigpath) = Manager::manager_bundle_paths($cache);
	ok(-s $path, 'the payload is on disk');
	my ($line1, $line2) = Manager::manager_sig_read($sigpath);
	is($line1, $sig, 'sig line 1 is the source stat signature');
	is($line2, md5_sum($body), 'sig line 2 is the content hash');

	ok(-s $path . '.gz', 'the gzip sidecar is written');
	my ($gz_sig) = Manager::manager_sig_read($path . '.gz.sig');
	is($gz_sig, $sig, 'the gzip sidecar records the same stat signature');

	is(Manager::manager_gzip_sidecar_read($path, 'a-different-sig'), undef,
		'a sidecar whose signature does not match is never served');
	my $gz = Manager::manager_gzip_sidecar_read($path, $sig);
	ok(defined $gz && length $gz, 'the sidecar is read when the signature matches');
	my $plain = '';
	gunzip(\$gz => \$plain) or die "gunzip sidecar: $GunzipError\n";
	is($plain, $body, 'the sidecar decompresses to the stored payload');

	# An mtime-only change (a no-op checkout): the stat signature moves, the
	# bytes do not, and the content hash must stay put.
	my $mtime = (stat "$tree/public/js/demo.js")[9];
	utime($mtime + 42, $mtime + 42, "$tree/public/js/demo.js")
		or die "utime: $!\n";
	my ($sig2, $files2) = Manager::manager_bundle_signature();
	isnt($sig2, $sig, 'moving an mtime changes the stat signature');
	my ($body2, undef, $hash2) = Manager::manager_bundle_prepare({
		sig => $sig2, files => $files2, cache_dir => $cache,
	});
	is($hash2, $hash, 'the content hash survives the mtime-only change');
	is(Manager::manager_asset_etag($hash2, 0), Manager::manager_asset_etag($hash, 0),
		'the plain ETag is stable across the mtime-only change');
	is(Manager::manager_asset_etag($hash2, 1), Manager::manager_asset_etag($hash, 1),
		'the gzip ETag is stable too');

	# A matching validator is answered from the two small files. Delete the
	# payload and make the builder die: a body read would fall through to it.
	my $etag = Manager::manager_asset_etag($hash2, 1);
	unlink $path or die "unlink $path: $!\n";
	my $fast = controller(accept_encoding => 'gzip', if_none_match => $etag);
	my ($code, undef) = Manager::manager_asset_serve($fast, {
		sig   => $sig2,
		paths => [$path, $sigpath],
		build => sub { die "the payload was read despite a matching ETag\n" },
	});
	is($code, 304, 'a matching content ETag answers 304 without reading the payload');
	is($fast->res->headers->etag, $etag, 'the 304 carries the content ETag');
	is($fast->res->body, '', 'the 304 carries no body');

	# Put the payload back by rebuilding, then move an mtime again. The stored
	# stat signature no longer matches, so the builder runs, but the content
	# hash it produces is the same and the browser still gets a 304.
	Manager::manager_bundle_prepare({ sig => $sig2, files => $files2, cache_dir => $cache });
	utime($mtime + 100, $mtime + 100, "$tree/public/js/demo.js") or die "utime: $!\n";
	my ($sig3, $files3) = Manager::manager_bundle_signature();
	isnt($sig3, $sig2, 'the second mtime move changes the stat signature');
	my $plain_etag = Manager::manager_asset_etag($hash2, 0);
	my $slow = controller(if_none_match => $plain_etag);
	my $built = 0;
	($code, undef) = Manager::manager_asset_serve($slow, {
		sig   => $sig3,
		paths => [$path, $sigpath],
		build => sub {
			$built++;
			my ($built_body, undef, $built_hash) = Manager::manager_bundle_prepare({
				sig => $sig3, files => $files3, cache_dir => $cache,
			});
			return ($built_body, $built_hash);
		},
	});
	is($built, 1, 'a stale stat signature rebuilds the payload');
	is($code, 304, 'the rebuilt content hash still matches, so the browser gets 304');

	# A normal gzip request is served from the persisted sidecar, not re-gzipped.
	my $gzreq = controller(accept_encoding => 'gzip');
	($code, undef) = Manager::manager_asset_serve($gzreq, {
		sig   => $sig3,
		paths => [$path, $sigpath],
		build => sub { die "the sidecar should have been used\n" },
	});
	is($code, 200, 'a fresh gzip request is served');
	is($gzreq->res->headers->content_encoding, 'gzip', 'the response is gzip encoded');
	my $served_gz = $gzreq->res->body;
	my $served_plain = '';
	gunzip(\$served_gz => \$served_plain) or die "gunzip response: $GunzipError\n";
	is($served_plain, read_file($path), 'the sidecar bytes are the stored payload');

	# An old one-line sig has no content hash. The payload is still valid, so
	# the helper records the hash once instead of rebuilding.
	write_file($sigpath, $sig3 . "\n");
	my ($old_sig, $old_hash) = Manager::manager_sig_read($sigpath);
	is($old_sig, $sig3, 'the old signature still matches');
	is($old_hash, '', 'the old signature has no content hash');
	my $oldsig = controller;
	($code, undef) = Manager::manager_asset_serve($oldsig, {
		sig   => $sig3,
		paths => [$path, $sigpath],
		build => sub { die "an old sig with a matching payload must not rebuild\n" },
	});
	is($code, 200, 'the old signature still serves the stored payload');
	my ($new_line1, $new_line2) = Manager::manager_sig_read($sigpath);
	is($new_line1, $sig3, 'the old sig keeps its stat signature');
	is($new_line2, md5_sum(read_file($path)), 'the old sig gains the content hash once');

	# The route itself, with the core list reduced to one temp file so the real
	# 3.2 MB bundle is never built. The path cache is redirected through
	# subs::home, which is what manager_bundle_paths consults.
	{
		my $httpcache = "$tree/httpcache";
		local *subs::home = sub { return $httpcache };
		my $app = Mojolicious->new;
		$app->routes->get('/js/manager/bundle.js' => \&Manager::action_7407);
		my $t = Test::Mojo->new($app);
		$t->get_ok('/js/manager/bundle.js')->status_is(200)
			->header_is('Content-Type' => 'application/javascript');
		my $etag = $t->tx->res->headers->etag;
		like($etag // '', qr/^"[0-9a-f]{32}"$/, 'the route sends a quoted content ETag');
		my $served = $t->tx->res->body;
		like($served, qr/var demo = 1;/, 'the route serves the built bundle');
		$t->get_ok('/js/manager/bundle.js', { 'If-None-Match' => $etag })->status_is(304);
		# Test::Mojo's user agent decodes a gzip response and drops the header,
		# so the proof that the wire was gzipped lives in the helper test above;
		# here the body must decode back to the same bundle.
		$t->get_ok('/js/manager/bundle.js', { 'Accept-Encoding' => 'gzip' })->status_is(200);
		is($t->tx->res->body, $served, 'a gzip request decodes to the same bundle');
	}

	chdir $oldcwd or die "chdir $oldcwd: $!\n";
}

# The warning is one line per worker, not one per request.
{
	local $ENV{PATH} = '';
	local $ENV{HOME} = $tree;
	local $ENV{JAWN_JS_MINIFIER} = '/nonexistent/terser';
	local $Manager::js_minifier = undef;
	local $Manager::js_minifier_warned = 0;
	my $log = FakeLog->new;
	local $Manager::log = $log;
	is(Manager::js_minifier_command(), '', 'no minifier is found in the empty environment');
	is(Manager::js_minifier_command(), '', 'the miss is memoised in the package');
	my @warns = $log->warns;
	is(scalar @warns, 1, 'the no-minifier warning is logged once');
	like($warns[0] // '', qr/no JS minifier found/, 'the warning names the missing minifier');
}

# The prebuild script is the pull-time caller. It loads the tree (Manager.pl)
# under the same helpers the route uses.
{
	my $script = read_file("$FindBin::Bin/../scripts/prebuild_bundle.pl");
	like($script, qr/--if-stale/, 'prebuild_bundle.pl has --if-stale');
	like($script, qr/--quiet/, 'prebuild_bundle.pl has --quiet');
	like($script, qr/Manager::manager_bundle_signature/, 'it computes the route signature');
	like($script, qr/Manager::manager_bundle_prepare/, 'it builds through the route helper');
	like($script, qr/Manager::manager_sig_read/, 'it checks the stored signature before rebuilding');
}

done_testing();
