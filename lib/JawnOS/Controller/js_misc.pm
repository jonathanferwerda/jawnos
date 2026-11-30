package Manager;

# js_misc: route actions moved out of Manager.pl, one sub per route so a
# route can be read and changed without opening the whole file. The package
# is still Manager, so unqualified calls to its helpers and its package
# state work exactly as they did in the single file.
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'uninitialized';
no warnings 'once';

use strict;
use warnings ;#'uninitialized';
use Mojo::Promise;
use Mojo::UserAgent;
use Time::Local;
use Time::Piece;
use Time::Duration;
use Date::Parse;
use Clone qw(clone);
use Mojolicious::Static;
use Mojo::Log;
use Mojo::Transaction::WebSocket;
use Mojo::Parameters;
use Mojo::DOM;
use Mojo::URL;
use Mojo::JSON qw(decode_json encode_json);
use URI::Encode qw(uri_encode uri_decode);
use List::Util qw(shuffle);
use Data::Dumper;
use Mojo::Util qw/md5_sum html_unescape xml_escape term_escape quote unquote secure_compare url_escape url_unescape network_contains punycode_decode punycode_encode b64_decode b64_encode/;
use File::Find;
use File::Slurp;
use File::Type;
use File::Copy;
use POSIX ();
use Fcntl qw(:flock O_CREAT O_EXCL O_WRONLY);
use Number::Format qw/:subs/;
use SQL::Abstract;
use Mojo::SQLite;
use Mojo::IOLoop;

use Mojolicious::Sessions;
use Mojo::Server::Daemon;
use Mojolicious::Renderer;
use Crypt::Simple;
use CryptX;
use HTML::Strip;
use HTML::Parser;
use Data::UUID;
use Storable;
use Math::Trig qw(cartesian_to_spherical spherical_to_cartesian great_circle_distance rad2deg deg2rad great_circle_bearing great_circle_direction great_circle_destination);
use MIME::Base64;
use Sereal::Encoder qw(encode_sereal SRL_SNAPPY SRL_ZSTD);
use Sereal::Decoder qw(decode_sereal);
use Minion;

use IPC::Open2 qw(open2);

our ($APP, $ws_live_window, $encoder, $decoder, $tuuid, $thread_uuid, $universal_splitter, $database, $sql, $remote_input_clipboard, $config_file, $config, $logfile, $log, $environment, $random_caching_string, $duty_file, $main_process, $device, $user_agent, %time_machine_guide_cache, @media_unlock_apps, %help_search_tables, %media_type_for_ext, %file_relay_down, @appointments, @results, %market_payment_family, @manager_bundle_files, @manager_core_files, @manager_layout_files, %manager_app_scripts, %manager_app_entry, %manager_toggle_apps, $manager_bundle_cache, %manager_chunk_cache, %manager_gzip_cache, $js_minifier, %app_release_sha, %folders_desk_not_app, $jg_body, $remote_input_geometry_at, $remote_input_geometry_cache, %remote_input_ua, %remote_input_ws, %remote_input_rm, %remote_input_ws_failed, $public_ip_memo, $coding_protocols, $coding_protocols_mtime, $app_schema_done, $fingerprint_checked_at, $fingerprint_ok, %padlock_time_memo, %credential_browser_app, %app_gate_shadow_seen, $ws_server, %mailws_untrusted_rate);

# The page loads this one bundle up front: the scripts every window needs. An
# app's own scripts are not in it any more; they arrive from /js/manager/app.js
# when the app is first opened (see %manager_app_scripts). The canvas layouts'
# printers are not in it either: they come from /js/manager/layout.js for a
# canvas view, and the desk never asks for them (see @manager_layout_files).
# GET /js/manager/bundle.js
sub action_7407 {
	my $c = shift;
	# An app's index file may carry a folder of parts beside it; the helper
	# returns the index first, then the parts in name order. A file reached
	# twice would execute its top-level handlers twice, so the signature walk
	# keeps the first sighting and drops the repeat.
	my ($sig, $files) = manager_bundle_signature();
	my ($path, $sigpath) = manager_bundle_paths();
	my ($code, $entry) = manager_asset_serve($c, {
		sig   => $sig,
		paths => [$path, $sigpath],
		memo  => $manager_bundle_cache,
		build => sub {
			my ($body, $built_sig, $hash) = manager_bundle_prepare({ sig => $sig, files => $files });
			return ($body, $hash);
		}
	});
	$manager_bundle_cache = $entry;
	return $c->rendered($code);
}

# The app chunks. `files` is a comma-separated list of bundle entries; the route
# expands each index's parts and memoises the concatenation on disk. It is served
# as the readable text (gzip handles the wire size): terser on a cold first open
# made a small app wait seconds for a chunk the browser could parse at once. The
# list is capped and every entry must be one of the manager's own scripts, so the
# route cannot be pointed at an arbitrary path.
# GET /js/manager/app.js?files=...
sub action_7408 {
	my $c = shift;
	my %allowed = map { $_ => 1 } @manager_bundle_files;
	my @entries;
	my %seen;
	foreach my $rel (split /,/, ($c->param('files') // '')) {
		next unless length $rel && $allowed{$rel} && !$seen{$rel}++;
		push @entries, $rel;
		last if @entries >= 24;
	}
	unless (@entries) {
		$c->res->code(400);
		$c->res->headers->content_type('text/plain');
		$c->res->body("unknown script list\n");
		return $c->rendered(400);
	}
	my @files;
	my %filed;
	foreach my $rel (@entries) {
		# An entry that is itself a part of another entry's folder (the store
		# cart lives under public/js/store/, brought in by store.js) must not
		# be concatenated twice: two copies would bind ``$(document).on``
		# handlers twice and one click would run it twice.
		foreach my $file (&subs::js_part_files('public' . $rel)) {
			next if $filed{$file}++;
			push @files, $file;
		}
	}
	# plain1: invalidate chunks built by the minifying version of this route
	my $sig = 'plain1;' . join ';', map {
		my @st = stat($_);
		$_ . ':' . ($st[9] // 0) . ':' . ($st[7] // 0);
	} @files;
	my ($path, $sigpath) = manager_chunk_paths(md5_sum($sig));
	my ($code, $entry) = manager_asset_serve($c, {
		sig   => $sig,
		paths => [$path, $sigpath],
		memo  => $manager_chunk_cache{$sig},
		build => sub {
			my $raw = '';
			foreach my $file (@files) {
				my $src = eval { read_file($file) } // '';
				(my $label = $file) =~ s{^public}{};
				$raw .= "\n;/* $label */\n" . $src . "\n;\n";
			}
			return $raw;
		}
	});
	$manager_chunk_cache{$sig} = $entry;
	return $c->rendered($code);
}

# The canvas layouts' printers. The desk draws none of them, so they are not in
# the core bundle; a canvas layout asks for this one chunk at boot (lazy.js) and
# its first calculator() draw waits for it. Built like the core bundle and not
# like an app chunk: it is minified (a cold view waits on it before its first
# paint), gzipped by the same helper, and memoised by a file signature, so one
# printer edit rebuilds it and nothing else does.
# GET /js/manager/layout.js
sub action_7409 {
	my $c = shift;
	my @files;
	my $sig = 'layout1;';
	foreach my $rel (@manager_layout_files) {
		my @parts = &subs::js_part_files('public' . $rel);
		push @files, @parts;
		foreach my $file (@parts) {
			my @st = stat($file);
			$sig .= $file . ':' . ($st[9] // 0) . ':' . ($st[7] // 0) . ';';
		}
	}
	my ($path, $sigpath) = manager_chunk_paths('layout_' . md5_sum($sig));
	my ($code, $entry) = manager_asset_serve($c, {
		sig   => $sig,
		paths => [$path, $sigpath],
		memo  => $manager_chunk_cache{$sig},
		build => sub {
			my $raw = '';
			foreach my $file (@files) {
				my $src = eval { read_file($file) } // '';
				(my $label = $file) =~ s{^public}{};
				$raw .= "\n;/* $label */\n" . $src . "\n;\n";
			}
			my $body = js_minify($raw);
			return $body;
		}
	});
	$manager_chunk_cache{$sig} = $entry;
	return $c->rendered($code);
}

1;
