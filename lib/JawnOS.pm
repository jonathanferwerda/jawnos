package JawnOS;

# The application object: full Mojolicious, one class. The route actions live in
# lib/JawnOS/Controller (package Manager, a Mojolicious::Controller subclass),
# the bootstrap, helpers and package state in lib/JawnOS/Manager.pm, and the
# route table in lib/JawnOS/Routes.

use Mojo::Base 'Mojolicious';

use Mojo::Util ();
use Time::HiRes ();

# Response compression. A rendered app window is ~42 KB of HTML and gzips to
# ~10 KB; before this only the JS bundle compressed, so every dynamic text
# response is squeezed here instead of in each route.
my %GZIP_TYPE = map { $_ => 1 } qw(
	text/html text/plain text/css text/xml text/javascript
	application/javascript application/json application/xml image/svg+xml
);

# Static files that may be compressed from a sidecar or in process. This is
# narrower than %GZIP_TYPE on purpose: images, audio, video, fonts and large
# media must never be slurped for this.
my %STATIC_GZIP_TYPE = map { $_ => 1 } qw(
	text/css text/javascript application/javascript image/svg+xml
);

# In-process gzip memo, keyed by "path:mtime:size". A changed file gets a new
# key, so a stale entry is never served.
my %STATIC_GZIP_CACHE;

sub gzip_type_ok {
	my ($type) = @_;
	return 0 unless defined $type && length $type;
	$type = lc $type;
	$type =~ s/;.*//s;
	$type =~ s/\s+//g;
	return $GZIP_TYPE{$type} ? 1 : 0;
}

# Accept-Encoding is a q-value list: `gzip;q=0` is a refusal, and a bare
# /\bgzip\b/ match would read it as consent.
sub gzip_accepted {
	my ($header) = @_;
	return 0 unless defined $header && length $header;
	my $wildcard;
	for my $entry (split /,/, $header) {
		$entry =~ s/^\s+//;
		$entry =~ s/\s+$//;
		next unless length $entry;
		my ($token) = split /;/, $entry, 2;
		$token = lc $token;
		$token =~ s/\s+$//;
		my $q = 1;
		$q = $1 + 0 if $entry =~ /(?:^|;)\s*q\s*=\s*([0-9.]+)/i;
		return $q > 0 ? 1 : 0 if $token eq 'gzip';
		$wildcard = $q if $token eq '*';
	}
	return defined $wildcard && $wildcard > 0 ? 1 : 0;
}

# Accept is a q-value list too: `image/webp;q=0` is a refusal. An explicit
# image/webp wins over the image/* wildcard, the same rule gzip_accepted uses.
sub webp_accepted {
	my ($header) = @_;
	return 0 unless defined $header && length $header;
	my $wildcard;
	for my $entry (split /,/, $header) {
		$entry =~ s/^\s+//;
		$entry =~ s/\s+$//;
		next unless length $entry;
		my ($token) = split /;/, $entry, 2;
		$token = lc $token;
		$token =~ s/\s+$//;
		my $q = 1;
		$q = $1 + 0 if $entry =~ /(?:^|;)\s*q\s*=\s*([0-9.]+)/i;
		return $q > 0 ? 1 : 0 if $token eq 'image/webp';
		$wildcard = $q if $token eq 'image/*';
	}
	return defined $wildcard && $wildcard > 0 ? 1 : 0;
}

# Pure: decide and compress from the five response facts (plus the request
# method, which HEAD needs) so the rule is testable without booting the app.
# Returns the gzip bytes, or undef to leave the response untouched.
sub gzip_body_for {
	my ($accept_encoding, $status, $content_type, $existing_encoding, $body, $method) = @_;
	return undef unless defined $status && "$status" eq '200';
	$method = 'GET' unless defined $method && length $method;
	return undef if uc $method eq 'HEAD';
	return undef if defined $existing_encoding && length $existing_encoding;
	return undef unless gzip_accepted($accept_encoding);
	return undef unless gzip_type_ok($content_type);
	# 512 bytes matches the after_dispatch hook this replaced in perl/hooks.pl,
	# so a response the old hook squeezed is not left raw here.
	return undef if !defined $body || ref $body || length $body < 512;
	my $bytes = $body;
	# Mojo puts a body's internal bytes on the wire, so wide text is encoded
	# the same way before it is compressed.
	utf8::encode($bytes) if utf8::is_utf8($bytes);
	my $out = '';
	my $ok = eval {
		require IO::Compress::Gzip;
		IO::Compress::Gzip::gzip(\$bytes => \$out);
	};
	return undef unless $ok && length $out;
	# Never trade bytes for a bigger body: the removed hook checked this too.
	return undef unless length($out) < length($bytes);
	return $out;
}

# The `?string=` token a layout appends to an asset URL. scripts/compress_assets.pl
# writes a content digest of the stylesheets and scripts after a pull, so an
# update that changes no asset keeps the browser's copy at the same URL instead
# of re-downloading it. A tree with no manifest (a hand checkout, a fresh
# machine) falls back to the version, which is correct, only coarser. Pure, so
# the fallback and the shape check are testable without a tree.
sub asset_version_token {
	my ($path, $fallback) = @_;
	$fallback = '' unless defined $fallback;
	my $token = '';
	if (defined $path && length $path && -s $path) {
		my $text = '';
		eval {
			open(my $fh, '<', $path) or die "$path: $!";
			local $/;
			$text = <$fh>;
			close $fh;
		};
		$token = lc $1 if defined $text && $text =~ /^\s*([0-9A-Fa-f]{16,64})\s*$/;
	}
	return length $token ? $token : $fallback;
}

# One enforced Content-Security-Policy for the app's own HTML pages, installed
# by an after_dispatch hook in perl/hooks.pl. `script-src` trusts the session
# nonce and nothing else inline: an inline <script> or an on*= handler that does
# not name the nonce is refused, so an injected script cannot run. Eval and
# blob: stay for the app's own fragments and Cesium's workers; `style-src` still
# allows inline style (out of scope). External script stays same-origin, and
# 'strict-dynamic' is deliberately not used: 'self' admits the scripts the
# bundle loads, only inline needs the nonce, and a route that renders untrusted
# HTML cannot inherit a nonce it did not ask for.
#
# The directives mirror the app's real needs: ws:/wss: for the manager socket,
# https: for peer machines, remote media and the saved-web pages, data:/blob:
# for generated images and recorded audio, and no object/embed at all.
sub _csp_directives {
	my ($script_src) = @_;
	return (
		"default-src 'self'",
		# Cesium makes each worker from a blob: module that imports the same-origin
		# Workers/<name>.js under CESIUM_BASE_URL, and the worker then loads its own
		# code from a blob as well. Without these two directives worker-src falls
		# back to script-src, the blob is refused, and the globe stays a black stage
		# with CSP violations in the console. A blob can only be made by a same-origin
		# script, and anything the worker imports still obeys script-src 'self', so
		# no third-party origin is admitted.
		$script_src,
		"worker-src 'self' blob:",
		"style-src 'self' 'unsafe-inline'",
		"img-src 'self' data: blob: https:",
		"media-src 'self' data: blob: https:",
		"connect-src 'self' ws: wss: https:",
		"font-src 'self' data:",
		"frame-src 'self' https:",
		"object-src 'none'",
		"base-uri 'self'",
		"form-action 'self'",
		"frame-ancestors 'self'",
	);
}

sub content_security_policy {
	my ($nonce) = @_;
	my $script_src = "script-src 'self'";
	if (defined $nonce && length $nonce) {
		(my $token = $nonce) =~ s/[^A-Za-z0-9+\/_-]//g;
		$script_src .= " 'nonce-$token'" if length $token;
	}
	$script_src .= " 'unsafe-eval' blob:";
	return join('; ', _csp_directives($script_src));
}

# A fresh nonce for one session, from the OS where it exists. The fallback is
# for a platform with no /dev/urandom: pid, clock and the PRNG stretched through
# md5. It is weaker, and named as such, but still unique per session.
sub csp_nonce_value {
	my $bytes = '';
	if (open my $fh, '<', '/dev/urandom') {
		binmode $fh;
		read($fh, $bytes, 18);
		close $fh;
	}
	if (length($bytes) != 18) {
		my $seed = join('|', $$, time, rand(), $$ ^ int(Time::HiRes::time() * 1_000_000));
		$bytes = '';
		$bytes .= md5_sum($seed . $bytes) for (1 .. 3);
		$bytes = substr($bytes, 0, 18);
	}
	return unpack 'H*', $bytes;
}

# The one helper the templates use is subs::csp_nonce() (Domain/Format.pm); it
# reads the session value perl/hooks.pl set before dispatch, so every inline
# script and the enforced header name the same value.

# Pure: whether this response is one of the app's own HTML pages and so wants
# the policy. JSON, assets, PDFs and media do not. A route that set its own
# policy keeps it: the caller passes the header's current value. `/file_open`
# is skipped because rock_and_roll serves a file's raw bytes under the default
# text/html when it cannot name a better type, so that body is data, not a page.
sub csp_applies {
	my ($content_type, $path, $existing) = @_;
	return 0 if defined $existing && length $existing;
	return 0 unless defined $content_type && length $content_type;
	my $type = lc $content_type;
	$type =~ s/;.*//s;
	$type =~ s/\s+//g;
	return 0 unless $type eq 'text/html';
	return 0 if defined $path && $path eq '/file_open';
	return 1;
}

# Set the policy on a response's headers when it belongs there. The hook calls
# this and nothing else, so the rule can be exercised on a plain Mojo::Headers
# without starting the tree. The value names the session nonce; a route that
# set its own policy keeps it. Returns 1 when it set the header.
sub apply_csp {
	my ($headers, $path, $nonce) = @_;
	return 0 unless $headers && $headers->can('content_type');
	return 0 unless csp_applies(
		$headers->content_type, $path, $headers->header('Content-Security-Policy')
	);
	$headers->header('Content-Security-Policy' => content_security_policy($nonce));
	return 1;
}

# HSTS pins this origin to https for a year. A browser ignores the header on a
# plain-http response, and we must not send it there anyway: a manager reached
# over plain http (the websocket loopback listener is the in-tree case) would
# otherwise pin a host that never spoke https. The caller passes the request's
# secure flag, so only a secure request gets it. The value is deliberately just
# max-age: no includeSubDomains, because the house serves other subdomains over
# their own certificates, and no preload, which is a one-way door. A route that
# set its own value keeps it, the same rule as the CSP.
sub strict_transport_security {
	return 'max-age=31536000';
}

sub apply_hsts {
	my ($headers, $secure) = @_;
	return 0 unless $headers && $headers->can('header');
	return 0 unless $secure;
	my $existing = $headers->header('Strict-Transport-Security');
	return 0 if defined $existing && length $existing;
	$headers->header('Strict-Transport-Security' => strict_transport_security());
	return 1;
}

sub static_gzip_type {
	my ($type) = @_;
	return 0 unless defined $type && length $type;
	$type = lc $type;
	$type =~ s/;.*//s;
	$type =~ s/\s+//g;
	return $STATIC_GZIP_TYPE{$type} ? 1 : 0;
}

# The sidecar contract shared with the staging script: everything after
# `public/` mirrors under ~/.president/asset_gz with `.gz` appended, so
# public/css/manager.css is <home>/.president/asset_gz/css/manager.css.gz.
# The app never writes one; a missing sidecar just means compress here.
sub static_sidecar_path {
	my ($path, $base) = @_;
	return undef unless defined $path && length $path;
	(my $rel = $path) =~ s{\\}{/}g;
	$rel = $1 if $rel =~ m{(?:^|/)public/(.+)$}s;
	$rel =~ s{^/+}{};
	return undef unless length $rel;
	unless (defined $base) {
		$base = eval { subs::home('~/.president/asset_gz') };
		return undef unless defined $base && length $base;
	}
	$base =~ s{/+$}{};
	return "$base/$rel.gz";
}

# The content-negotiation sidecar follows the same public-relative mirror as the
# gzip cache, with `.webp` appended: public/images/logo.png becomes
# <home>/.president/asset_webp/public/images/logo.png.webp.
sub static_webp_sidecar_path {
	my ($path, $base) = @_;
	return undef unless defined $path && length $path;
	(my $rel = $path) =~ s{\\}{/}g;
	$rel = $1 if $rel =~ m{(?:^|/)public/(.+)$}s;
	$rel =~ s{^/+}{};
	return undef unless length $rel;
	unless (defined $base) {
		$base = eval { subs::home('~/.president/asset_webp') };
		return undef unless defined $base && length $base;
	}
	$base =~ s{/+$}{};
	return "$base/public/$rel.webp";
}

sub _slurp_raw {
	my ($path) = @_;
	open my $fh, '<:raw', $path or return undef;
	local $/;
	my $bytes = <$fh>;
	close $fh;
	return $bytes;
}

sub _gzip_bytes {
	my ($bytes) = @_;
	return undef unless defined $bytes;
	my $out = '';
	my $ok = eval {
		require IO::Compress::Gzip;
		IO::Compress::Gzip::gzip(\$bytes => \$out);
	};
	return undef unless $ok && length $out;
	return $out;
}

# Compress a static css/js/svg from public, or serve its sidecar. Returns 1
# when the response was gzipped. Cache-Control is set for every such file
# response, compressed or not: asset URLs will carry a content token, so
# revalidation must stay guaranteed and a stale sidecar can never pin old
# bytes.
sub compress_public_asset {
	my ($c, $res, $asset, $type) = @_;
	return 0 unless static_gzip_type($type);
	my $path = $asset->path;
	return 0 unless defined $path && length $path;
	my $home = eval { $c->app->home };
	return 0 unless $home && $home->can('rel_file');

	require File::Spec;
	my $public = File::Spec->canonpath(File::Spec->rel2abs($home->rel_file('public')->to_string));
	my $source = File::Spec->canonpath(File::Spec->rel2abs($path));
	return 0 unless $source eq $public || index($source, "$public/") == 0;

	my $headers = $res->headers;
	$headers->cache_control('no-cache, must-revalidate');

	my $req = $c->req;
	return 0 unless uc($req->method // '') eq 'GET';
	return 0 unless ($res->code // 0) == 200;
	return 0 if defined $req->headers->range && length $req->headers->range;
	return 0 if defined $headers->content_encoding && length $headers->content_encoding;
	return 0 unless gzip_accepted($req->headers->accept_encoding);

	my ($size, $mtime) = (stat $source)[7,9];
	return 0 unless defined $size;

	my $bytes;
	my $sidecar = static_sidecar_path($source);
	if (defined $sidecar && -f $sidecar) {
		my ($side_size, $side_mtime) = (stat $sidecar)[7,9];
		if (defined $side_size && $side_size > 0
			&& defined $side_mtime && defined $mtime && $side_mtime >= $mtime) {
			$bytes = _slurp_raw($sidecar);
		}
	}
	unless (defined $bytes && length $bytes) {
		my $key = "$source:$mtime:$size";
		$bytes = $STATIC_GZIP_CACHE{$key};
		unless (defined $bytes && length $bytes) {
			my $raw = _slurp_raw($source);
			return 0 unless defined $raw;
			$bytes = _gzip_bytes($raw);
			return 0 unless defined $bytes && length $bytes;
			# A long-lived worker outlives many asset builds; the memo is a cache,
			# so dropping it is always safe and keeps memory bounded.
			%STATIC_GZIP_CACHE = () if keys(%STATIC_GZIP_CACHE) > 512;
			$STATIC_GZIP_CACHE{$key} = $bytes;
		}
	}
	return 0 unless defined $bytes && length $bytes;

	$headers->content_encoding('gzip');
	$headers->vary('Accept-Encoding');
	$headers->remove('Content-Length');
	$res->body($bytes);
	return 1;
}

# Serve a lossless WebP sidecar for a public PNG or icon-set SVG when the
# browser accepts it. The URL and the reference do not change, so this is
# invisible to the page; a missing or stale sidecar leaves the source alone.
# For an SVG this is the raster: the browser decodes a bitmap instead of
# building a full SVG document (a Window, StyleEngine and 512-square surface)
# per icon. Unlike the gzip hook this never encodes at request time: an
# ImageMagick process per image is far too expensive, so
# scripts/optimize_images.pl --webp-cache is the only writer.
sub negotiate_public_webp {
	my ($c, $res, $asset) = @_;
	my $path = $asset->path;
	return 0 unless defined $path && length $path;
	my $home = eval { $c->app->home };
	return 0 unless $home && $home->can('rel_file');
	require File::Spec;
	my $public = File::Spec->canonpath(File::Spec->rel2abs($home->rel_file('public')->to_string));
	my $source = File::Spec->canonpath(File::Spec->rel2abs($path));
	return 0 unless $source eq $public || index($source, "$public/") == 0;
	my $req = $c->req;
	return 0 unless uc($req->method // '') eq 'GET';
	my $code = $res->code // 0;
	return 0 unless $code == 200 || $code == 304;
	return 0 if defined $req->headers->range && length $req->headers->range;
	return 0 unless webp_accepted($req->headers->accept);
	my $sidecar = static_webp_sidecar_path($source);
	return 0 unless defined $sidecar && -f $sidecar;
	my ($side_size, $side_mtime) = (stat $sidecar)[7, 9];
	my ($mtime) = (stat $source)[9];
	return 0 unless defined $side_size && $side_size > 0;
	return 0 unless defined $side_mtime && defined $mtime && $side_mtime >= $mtime;
	my $bytes = _slurp_raw($sidecar);
	return 0 unless defined $bytes && length $bytes;
	my $headers = $res->headers;
	$headers->content_type('image/webp');
	$headers->vary('Accept');
	$headers->remove('Content-Length');
	$headers->cache_control('private, max-age=300, must-revalidate');
	# The validators name the representation being sent, and the client's
	# conditionals must be checked against them. The static handler checked (and
	# may have answered 304) against the source file, whose mtime does not move
	# when the mirror is rebuilt; a browser would keep the old sidecar under the
	# source's ETag. Re-evaluate the conditional on the sidecar.
	my $fresh = $c->app->static->is_fresh($c, {
		etag          => Mojo::Util::md5_sum($bytes),
		last_modified => $side_mtime,
	});
	if ($fresh) {
		$res->code(304);
		$res->body('');
		return 1;
	}
	$res->code(200);
	$res->body($bytes);
	return 1;
}

# The image representation is chosen before compression. after_dispatch runs in
# reverse registration order (Mojolicious::Controller emits it with
# emit_hook_reverse), so this hook must be registered AFTER
# install_response_compression to run first: an icon-set SVG would otherwise be
# gzipped into a memory body before this hook could see its file asset. Running
# first lets a PNG or SVG swap to its WebP sidecar; the compression hook then
# sees image/webp and leaves it alone (the gzip list is css/js/svg). A source
# with no sidecar still falls through to gzip.
sub install_webp_negotiation {
	my ($app) = @_;
	$app->hook(after_dispatch => sub {
		my $c = shift;
		my $res = $c->res;
		my $type = $res->headers->content_type;
		return unless defined $type && lc($type) =~ m{^image/(?:png|svg\+xml)\b};
		my $content = $res->content;
		my $asset = $content->isa('Mojo::Content::Single') ? $content->asset : undef;
		if (!$asset || !$asset->isa('Mojo::Asset::File')) {
			# The static handler answers a stale conditional with 304 before this
			# hook sees a file asset; resolve the source so the condition can be
			# re-evaluated against the WebP sidecar.
			return unless ($res->code // 0) == 304;
			# Decode the path: a name like "Mr. President.svg" arrives as %20,
			# which static->file does not resolve.
			my $rel = '/' . join('/', @{$c->req->url->path->parts});
			$asset = eval { $c->app->static->file($rel) };
			return unless $asset && $asset->isa('Mojo::Asset::File');
		}
		negotiate_public_webp($c, $res, $asset);
	});
}

# One after_dispatch hook compresses the finished response: rendered HTML and
# JSON come from a Mojo::Asset::Memory, static css/js/svg from a
# Mojo::Asset::File. A second hook would make the order matter.
sub install_response_compression {
	my ($app) = @_;
	$app->hook(after_dispatch => sub {
		my $c = shift;
		my $res = $c->res;
		my $headers = $res->headers;
		my $type = $headers->content_type;
		return unless gzip_type_ok($type);
		# $res->body would slurp a file asset; static media stays as it is.
		my $content = $res->content;
		my $asset = $content->isa('Mojo::Content::Single') ? $content->asset : undef;
		return unless $asset;
		if ($asset->isa('Mojo::Asset::Memory')) {
			my $gzipped = gzip_body_for(
				$c->req->headers->accept_encoding,
				$res->code, $type, $headers->content_encoding,
				$asset->slurp, $c->req->method,
			);
			return unless defined $gzipped;
			$headers->content_encoding('gzip');
			$headers->vary('Accept-Encoding');
			$headers->remove('Content-Length');
			$res->body($gzipped);
			return;
		}
		if ($asset->isa('Mojo::Asset::File')) {
			compress_public_asset($c, $res, $asset, $type);
			return;
		}
		return;
	});
}

# Slow-request threshold in milliseconds, read per request so a running worker
# follows an edited environment without a restart. Unset/empty => 250; `0`
# logs every request; a negative value disables the hook.
sub slow_request_threshold_ms {
	my ($value) = @_;
	$value = $ENV{'JAWNOS_SLOW_REQUEST_MS'} unless defined $value;
	return 250 unless defined $value && length $value;
	return 250 unless $value =~ /\A-?[0-9]+\z/;
	return $value + 0;
}

# One line, path only: the query string can hold a ticket token, and headers,
# cookies or parameters never belong in a log.
sub slow_request_line {
	my ($ms, $method, $path, $status) = @_;
	my $rounded = int(($ms // 0) + 0.5);
	$rounded = 0 if $rounded < 0;
	$method = '-' unless defined $method && length $method;
	$path = '/' unless defined $path && length $path;
	$status = 0 unless defined $status;
	return "slow request ms=$rounded method=$method path=$path status=$status";
}

sub slow_request_logger {
	my ($c) = @_;
	no warnings 'once';	# $Manager::log is declared in Manager.pm
	my $log = $Manager::log;
	return $log if ref $log && $log->can('warn');
	my $app = eval { $c->app };
	return $app->log if $app && $app->can('log');
	return undef;
}

sub _is_websocket_request {
	my ($c) = @_;
	my $tx = eval { $c->tx };
	return 1 if $tx && $tx->can('is_websocket') && $tx->is_websocket;
	my $req = eval { $c->req };
	return 1 if $req && $req->can('is_websocket') && $req->is_websocket;
	return 0;
}

# Time dispatch and log the ones over the threshold. The response is untouched
# and an exception is rethrown after it has been timed.
sub install_slow_request_hook {
	my ($app) = @_;
	$app->hook(around_dispatch => sub {
		my ($next, $c) = @_;
		my $dispatch = $next || sub { $c->app->dispatch($c) };
		# A WebSocket's dispatch returns when the handshake opens; timing it
		# would measure the socket's lifetime, not the request.
		return $dispatch->() if _is_websocket_request($c);
		my $threshold = slow_request_threshold_ms();
		return $dispatch->() if $threshold < 0;

		my $start = Time::HiRes::time();
		my $ok = eval { $dispatch->(); 1 };
		my $error = $@;
		my $ms = (Time::HiRes::time() - $start) * 1000;
		if ($ms >= $threshold) {
			my $req = $c->req;
			my $path = eval { $req->url->path->to_string };
			$path = '/' unless defined $path && length $path;
			my $status = $c->res ? $c->res->code : undef;
			my $log = slow_request_logger($c);
			$log->warn(slow_request_line($ms, $req->method, $path, $status)) if $log;
		}
		die $error unless $ok;
		return;
	});
}

sub startup {
	my $self = shift;

	# Manager.pm is the old Manager.pl without its routes: config, state,
	# helpers, the schema hook and the session settings. It calls app() while it
	# loads (plugin, hook, app->sessions), so publish the app object first.
	$Manager::APP = $self;
	require 'JawnOS/Manager.pm';

	$self->plugin('RenderFile');

	# Manager is the controller class. Mojolicious resolves `controller => 'Manager'`
	# against a namespace, and a top-level package is stored in %main::, so the
	# controller named Manager is reached as main::Manager (same stash as Manager).
	my $r = $self->routes;
	$r->namespaces(['main']);

	# Lite used the caller as the template class and had no namespace prefix;
	# keep both so templates/apps/*.ep and public/ resolve exactly as before.
	$self->static->classes->[0]   = 'Manager';
	$self->renderer->classes->[0] = 'Manager';

	# The browser DOS player is WebAssembly. Mojolicious' type table has no
	# entry for it, and a streamed compile needs the wasm type, so a browser
	# would otherwise fetch the 1.5 MB emulator as octets and compile it the
	# slow way. The vendored MediaPipe gesture loader (docs/THIRD-PARTY.md 2.27)
	# is fetched with import() from an .mjs module, which octets would refuse.
	$self->types->type(wasm => 'application/wasm');
	$self->types->type(mjs  => 'application/javascript; charset=UTF-8');

	# A ROM is not a form field: a dropped game can be a disc image or a zip, so
	# the request cap the rest of the manager lives under (Mojo's 16 MB) is
	# raised for the whole app. The upload route still refuses a file it cannot
	# name a system for, and every write is behind the house pass.
	$self->max_request_size(4 * 1024 * 1024 * 1024);

	require JawnOS::Routes;
	JawnOS::Routes->register($self, $r);

	# The tree runs inside a PTY, and the prefork request workers are background
	# process groups there: the tree leader holds the terminal's foreground
	# group. A child that reads the inherited stdin - every interactive ffmpeg
	# does, even when it is only writing a thumbnail - raises SIGTTIN, and the
	# default action stops the whole worker group. The web port then goes silent
	# until the master restarts the tree, and the same request repeats after the
	# restart. Ignore the terminal job-control stops in the worker (the rest of
	# its request group inherits the disposition), the way a daemon does. The
	# prefork manager's own TTIN/TTOU autoscale handlers live in another process
	# and are not touched; the workers reset these to DEFAULT before this hook.
	$self->hook(before_dispatch => sub {
		$SIG{TTIN} = 'IGNORE';
		$SIG{TTOU} = 'IGNORE';
		my $c = shift;
		# What every layout appends to an asset URL. A stash key is what makes
		# the content token available to the template; the bundle itself stays
		# tokenless and revalidates on its content ETag.
		{
			no warnings 'once';
			$c->stash(asset_version => $Manager::asset_version // $Manager::random_caching_string // '');
		}
	});

	# after_dispatch sees the finished response exactly once, just before it is
	# written, which is the only place every route's HTML, JSON, CSS and static
	# file meets.
	# after_dispatch is emitted in reverse registration order, so the hook
	# registered LAST runs FIRST (Mojolicious::Controller::emit_hook_reverse).
	# Register compression first and WebP last: the WebP sidecar must run first
	# so an icon-set SVG still reaches it as a file asset, not as the gzipped
	# memory body the compression hook would make of it. Do not swap these lines.
	install_response_compression($self);
	install_webp_negotiation($self);

	# around_dispatch is the only place with both ends of a request, so the
	# slow-request line is timed here rather than in each route.
	install_slow_request_hook($self);

	return $self;
}

1;
