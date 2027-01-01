package Manager;

# Manager helpers, part 4 of 37. Moved out of Manager.pl so a
# helper can be read and changed without opening 24k lines. The package is
# still Manager, and lib/JawnOS/Manager/Index.pm maps every sub name here to
# this file; Manager.pm loads it on the first call.
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'uninitialized';
no warnings 'once';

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
use File::Basename qw(dirname);
use File::Slurp;
use File::Type;
use File::Copy;
use POSIX ();
use Fcntl qw(:flock O_CREAT O_EXCL O_WRONLY);
use Number::Format qw/:subs/;
use SQL::Abstract;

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

our ($APP, $ws_live_window, $encoder, $decoder, $tuuid, $thread_uuid, $universal_splitter, $database, $sql, $remote_input_clipboard, $config_file, $config, $logfile, $log, $environment, $random_caching_string, $duty_file, $main_process, $device, $user_agent, %time_machine_guide_cache, @media_unlock_apps, %help_search_tables, %media_type_for_ext, %file_relay_down, @appointments, @results, %market_payment_family, @manager_bundle_files, $manager_bundle_cache, $js_minifier, %app_release_sha, %folders_desk_not_app, $jg_body, $remote_input_geometry_at, $remote_input_geometry_cache, %remote_input_ua, %remote_input_ws, %remote_input_rm, %remote_input_ws_failed, $public_ip_memo, $coding_protocols, $coding_protocols_mtime, $app_schema_done, $fingerprint_checked_at, $fingerprint_ok, %padlock_time_memo, %credential_browser_app, %app_gate_shadow_seen, $ws_server, %mailws_untrusted_rate);

# A video frame thumbnail - a poster, or a chapter's own frame - is the one
# thumbnail that costs an ffmpeg decode, and a 1 GB video can outlast the
# browser. The Music shelf asks for one poster per card and the chapter strip
# asks for one frame per chapter, several at once, so a slow or stuck decode
# held request workers and starved /play. This keeps that decode off the
# request: the card is answered with a placeholder, a child runs the exact
# pipeline the request used to run, and a later view reads the cache it writes.
# A marker beside the cache stops two requests extracting the same frame twice;
# one left by a killed child is abandoned after the command's own bound. It is a
# closure, not an indexed helper, because it is reached only from this part.
our $video_poster_off_request_path;
$video_poster_off_request_path = sub {
	my ($cache_file, $command) = @_;
	return 0 unless defined $cache_file && length $cache_file;
	return 0 unless defined $command && length $command;
	my $marker = $cache_file . '.lock';
	my $fh;
	unless (sysopen($fh, $marker, O_CREAT | O_EXCL | O_WRONLY, 0600)) {
		# a live sibling is already extracting this frame; an old marker was
		# left by a child killed before it could clean up
		my @st = stat($marker);
		return 0 unless @st && time() - $st[9] > 60;
		unlink $marker;
		return 0 unless sysopen($fh, $marker, O_CREAT | O_EXCL | O_WRONLY, 0600);
	}
	close $fh;
	&subs::subprocessor(sub {
		Mojo::IOLoop->reset;
		# One frame decode per machine, the same slot /file_open's request
		# path takes. This child may wait (the card was already answered), so a
		# season of 26 cards starts one ffmpeg, not 26.
		my $slot = &thumb_generation_slot();
		my $waited = 0;
		until ($slot || $waited >= 120) {
			select(undef, undef, undef, 1);
			$waited++;
			# keep the claim fresh so another request does not reclaim it while
			# this child waits its turn
			eval { utime undef, undef, $marker };
			$slot = &thumb_generation_slot();
		}
		my $bytes = $slot ? eval { &run_thumb_command($command) } : undef;
		close($slot) if $slot;
		if (defined $bytes && length $bytes) {
			# write beside the cache and move it into place, so a reader never
			# sees a half-written poster
			my $tmp = $cache_file . '.tmp' . &subs::random_string_creator(6);
			if (write_file($tmp, $bytes)) { rename $tmp, $cache_file or unlink $tmp; }
		}
		unlink $marker;
	}, { name => 'video poster' });
	return 1;
};

sub rock_and_roll($c) {
	my $man = 'rejected';
	my $file = $c->param('file');
	# A refusal is not a picture. The 200 "no"/"none" this route answers while a
	# session is momentarily unreadable is heuristically cacheable, so the phone's
	# WebView kept the blank icon for the same /file_open URL after the session (or
	# the file) came back. A refusal is never cached; a success path sets its own
	# cache header (a thumb's private max-age, a track's no-cache).
	my $refuse = sub {
		$c->res->headers->cache_control('no-store, max-age=0');
		$c->render(text => $_[0]);
	};
	# A pinned peer is a house machine: the archive rail already trusts one by
	# signature, and a remote library's covers and tracks come through this same
	# relay. Its stored session cookie dies with that machine's own tree, so a
	# track used to answer "no" while the signed manifest still worked. The
	# signature is the stronger proof, so it admits a file read on its own.
	my $peer_signed = &app_peer_ok($c) ? 1 : 0;
	# A private app's files are not served outside a private place, and inside one
	# they wait for a fingerprint: the private grant, or the Gallery/Folders/Music
	# padlock on this screen. The check is before the peer relay and before as_is,
	# so no route variant bypasses it. A signed peer relay is allowed through
	# because the asking machine already applied the same rule to its own screen.
	my $requested_file = $c->param('file') || $c->param('track') || '';
	my $private_owner = &subs::unformat_name($c->param('app') || '');
	$private_owner = &folders_owning_app($requested_file) unless length $private_owner;
	if (length $private_owner && &subs::app_private_now($private_owner)) {
		my $relay_trusted = $peer_signed && (($c->param('remoted') || '') eq 'yes' || ($c->param('subprocess') || '') eq 'yes');
		if (!$relay_trusted && (!&subs::private_reachable_now() || !&media_grant_open($c))) {
			$refuse->('none');
			return;
		}
	}
	if ($c->param('remote_uuid') && $c->param('remoted') ne 'yes') {
		# a track is streamed; everything else on this relay is a bounded body
		if ($c->req->url->path eq '/play') {
			&remote_relay_media($c);
			return;
		}
		my $ru = $c->param('remote_uuid');
		# A peer that just timed out on a picture is not asked again for a minute.
		# Without this, a gallery of covers kept on an unreachable machine asked
		# the same dead peer once per image, and each attempt held a worker for the
		# connect timeout - exactly how a picture grid froze the whole manager.
		if ($file_relay_down{$ru} && &subs::rightNow() - $file_relay_down{$ru} < 60) {
			$refuse->('none');
			return;
		}
		$c->param('subprocess' => 'yes');
		my $result = &remote_relay_request($c);
		if (defined $result && length $result) {
			delete $file_relay_down{$ru};
			# Relayed bytes carry no type or cache header at all, so the browser
			# had to fetch every cover again on each window open. Name the type and
			# let the picture be cached the way a local thumb is.
			my $type = &subs::plaintext_verdict(substr($result, 0, 65536));
			$c->res->headers->content_type($type) if defined $type && length $type;
			$c->res->headers->cache_control('private, max-age=3600');
			$c->render(data => $result);
		}
		else {
			$file_relay_down{$ru} = &subs::rightNow() if $c->stash('remote_relay_error');
			$refuse->('none');
		}
		return;
	}
	# A thumbnail is a fixed frame of a file, so it can be cached; letting the
	# browser hold it keeps a repeat visit to the music library (which asks for a
	# thumbnail per song) from re-requesting every one. Captured before an existing
	# thumbnail swaps the file out and clears the parameter. The header itself is
	# set only on a successful response, so a rejected or 'none' one is not cached.
	my $wants_thumb = ($c->param('thumb') ? 1 : 0);
	# A hover preview asks for one frame at a position. It must be generated at
	# that position, not answered from the track's one cached cover thumbnail,
	# and it must not replace that cover.
	my $hover_position = $c->param('position');
	$hover_position = undef unless defined $hover_position && $hover_position =~ /^\d+(?:\.\d+)?$/;
	my ($db,$database,$sql) = &subs::database_grabber();

	my $mag;
	if ($peer_signed) {
		$man = 'approved';
	}
	elsif ( $c->session('authentication') ne 'approved' ) {
		my $uuid = $c->param('uuid');
		my $fq = &subs::db_query('select * from magazine where uuid = ?',$uuid );
		$mag = $fq->hashes->[0];
		if ($mag->{'status'} eq 'publish') {
			my $public = &subs::setting_grabber({ app => &subs::unformat_name($mag->{'title'}), setting => 'public' });

			if ($public eq 'on' && $mag->{'content'} =~ /\Q$file\E/) {
				$man = 'approved';
			}
		}
	}
	else {
		$man = &authentication_passer($c);
	}
	if ($man eq 'approved') {
		my $tdir = $gb::tmp_dir;

		# Mojo has already decoded the query string, so use the parameter as-is. A
		# second uri_decode corrupts any name containing a literal %xx sequence
		# (100%20.mp3 -> 100 .mp3), which is exactly how a track failed to open.
		$file = $c->param('track') unless $file;
		my $on_demand_entry;
		my $appt_identity;
		if ($c->param('appt_uuid') && $c->param('file_uuid') && $c->param('app')) {
			my $appt = &subs::db_select('appointments', undef, { uuid => $c->param('appt_uuid'), app => $c->param('app') })->hashes->[0];
			my $files = eval { return decode_json $appt->{'file'} } || [];
			foreach my $f ( @{$files} ) {
				if (($f->{'uuid'} || '') eq $c->param('file_uuid')) {
					$file = $f->{'f'} if !$file || !-e $file;
					$on_demand_entry = $f;
					$appt_identity = {
						appt_uuid => $c->param('appt_uuid'),
						file_uuid => $c->param('file_uuid'),
						app => $c->param('app'),
					};
				}
			}
		}
		# A file this machine did not keep (files on demand) is fetched from the
		# machine that has it, once, and kept here: a picture opened twice should
		# cost one fetch. The appointment entry carries the source; a request that
		# names only the path (the Gallery, the music shelf) reads it back from the
		# cache row the merge wrote. media_fetch_on_demand asks the server first,
		# then the machine the row came from, then the other peers, and gives up
		# quietly. A row whose path differs on each machine (an MMS picture kept
		# under /sdcard/DCIM on the phone and ~/Pictures on the laptop) also carries
		# its appointment and file uuid, so the peer resolves its own path.
		my $source;
		if (length $file && !-e $file) {
			$source = ref $on_demand_entry eq 'HASH' ? $on_demand_entry : &subs::files_cache_source($file);
			my $found_source = ref $source eq 'HASH' && defined $source->{'remote_f'} && length $source->{'remote_f'};
			if (!$found_source && $appt_identity) {
				$source = { %{ ref $source eq 'HASH' ? $source : {} }, %{$appt_identity} };
			}
			elsif (!$found_source && &subs::media_path_allowed($file, 1)) {
				$source = { %{ ref $source eq 'HASH' ? $source : {} }, remote_f => $file };
			}
			# The appointment identity and the stored remote path are both useful:
			# the peer uses the path when it matches and its own appointment row
			# when it does not.
			if (ref $source eq 'HASH' && $appt_identity) {
				$source = { %{$source}, %{$appt_identity} };
			}
		}
		# Everything below serves the file. It is a closure because a file this
		# machine does not have is fetched asynchronously, and this route's
		# answer has to wait for that fetch without holding the worker: the
		# event loop serves other requests meanwhile.
		my $serve = sub {
		my @ext = split /\./, $file;
		my $ext = $ext[-1];
		my $timestamp = $c->param('timestamp') || &subs::rightNow();
		my $filename = $file;
		# A path named by the request is not a licence to read any file: the
		# media this route serves lives in the house's own roots.
		unless (&subs::media_path_allowed($file)) {
			$refuse->('not found');
			return;
		}
	#	return 'no' unless -e &subs::terminal_name($file);

		# as_is returns a file's bytes as-is. It is a relay for the app's own
		# files, not a general file reader: resolve the path and keep it inside
		# the app home (or the temp dir) or it is refused.
		# as_is hands back a whole file's bytes. A ticket below house level is a
		# visitor: it may see the apps it was shown, not whatever path it names in
		# the house's home - config, secrets, the database. A signed peer is the
		# house's own machine and keeps the relay.
		if ($c->param('as_is') && !$peer_signed && &subs::guest_browser_session($c->session('privilege'), $c->session('source'))) {
			$refuse->('not found');
			return;
		}
		if ($c->param('as_is')) {
			my @roots = grep { defined && length } (&subs::home('~'), $gb::tmp_dir);
			my $within = 0;
			for my $root (@roots) {
				$within = 1 if &subs::path_is_within($file, $root);
			}
			# A signed peer asking for the raw sealed bytes of a photo also passes
			# the media roots (the phone's shared store is not inside its home), so
			# a picture filed under a different path on each machine can be copied
			# to the machine that does not keep every file locally.
			if (!$within && $peer_signed && ($c->param('remoted') || '') eq 'yes') {
				$within = &subs::media_path_allowed($file) ? 1 : 0;
			}
			if ($within && -f $file) {
				my $data = read_file($file);
				$data = encode_base64 $data;
				$data ? $c->render(data => $data) : $c->render(text => 'none');
				return;
			}
			$refuse->('not found');
			return;
		}
		my $app = &subs::unformat_name($c->param('app'));
		my $writer = {
			timestamp => $timestamp,
			app => &subs::unformat_name($mag->{'title'}) || $app,
			file => encode_json([ $file ]),
			uuid => $mag->{'uuid'},
			type => 'file'
		};
		my @file_split = split /\//, $file;
		my $file_match = $file_split[-1];
		my $appt_q;
		if ($c->param('app_uuid')) {
			$appt_q = &subs::db_query('select * from appointments where uuid=? and app=? LIMIT 1',$c->param('app_uuid'), $app);
		}
		else {
			$appt_q = &subs::db_query('select * from appointments where file like ? and app=? and (server_time=? or timestamp=?) LIMIT 1','%' . $file_match . '%', $app,$timestamp,$timestamp);
		}
		my $appter = $appt_q->hashes;
		my $appt_server_time = $appter->[0]->{'server_time'};
		my $atf = eval { return decode_json $appter->[0]->{'file'} } || [];
		my $file_data = {};
		my $thumbnail_size = &subs::setting_grabber({ app => 'misc', setting => 'thumbnail_size' }) || 'none';
		foreach my $af ( @{$atf} ) {
			if ($file eq $af->{'f'}) {
				$appt_server_time = $af->{'server_time'};
				$file_data = $af;

				if ($af->{'thumb'} && $c->param('thumb') && $thumbnail_size ne 'none' && !defined $hover_position) {
					if (-e $af->{'thumb'} && (-s $af->{'thumb'}) > 100) {
						$file = $af->{'thumb'};
						$c->param('thumb' => undef);
					}
				}
			}
		}
		# A request that names the path (an app's main image, a cover, a card in a
		# listing) may carry no stamp, so no row here matches it and no stored
		# thumb is named. The thumb written beside the file is still its own:
		# serve that instead of decrypting the photo again. Without this the
		# decode, the seal and the three-pass shred repeated on every redraw,
		# because the answer could not be recorded without a row.
		my $thumb_cached = 0;
		if ($wants_thumb && $thumbnail_size ne 'none' && !defined $hover_position
			&& (!$file_data->{'thumb'} || !-e $file_data->{'thumb'} || (-s $file_data->{'thumb'}) <= 100)) {
			my $cached = &thumb_cache_path($file);
			if (defined $cached && -e $cached && (-s $cached) > 100) {
				$file = $cached;
				$c->param('thumb' => undef);
				$thumb_cached = 1;
			}
		}
		# A conditional request for an unchanged file stops here: no key walk, no
		# decryption, no body. The duty path is an internal collection (mail, file
		# information) and always wants the bytes, so it skips the revalidation.
		# A byte-range request is never answered 304: a media element asking for a
		# slice needs the bytes, and an empty 304 leaves it unable to seek.
		if (!$c->param('duty') && !$c->req->headers->range && $c->req->url->path ne '/play' && $file && -e $file && (!$wants_thumb || ($file_data->{'thumb'} && -e $file_data->{'thumb'}))) {
			my $cc = $wants_thumb ? 'private, max-age=3600' : 'private, no-cache';
			if (&file_response_cache_headers($c, $file, $cc)) {
				$c->res->code(304);
				$c->res->body('');
				return;
			}
		}
		# Do not decrypt an original and run ImageMagick while every other
		# worker is doing the same; a taken slot answers immediately instead.
		# A sealed video's poster is the one thumb an appointment uuid may not own:
		# the Music shelf asks for it by path, with no app_uuid/timestamp, so
		# file_data above stays empty and the old uuid test never fired. The shelf
		# then ran one full decode per card, in parallel, and a slow 1 GB video
		# pinned the workers /play needed. Give the sealed video the same slot, so
		# one generation runs and the rest of the cards answer a placeholder the
		# browser retries.
		my $sealed_video_thumb = ($wants_thumb && $thumbnail_size ne 'none'
			&& $file =~ /\.(?:mp4|m4v|webm|mpg|mpeg|mov|mkv|avi|ts|m2ts|3gp|3g2|ogv|flv|wmv)\.enc$/i) ? 1 : 0;
		my $thumb_slot;
		if ($sealed_video_thumb
			|| ($wants_thumb && $thumbnail_size ne 'none' && !$thumb_cached && $file =~ /\.enc$/i
				&& (!$file_data->{'thumb'} || !-e $file_data->{'thumb'} || (-s $file_data->{'thumb'}) <= 100))) {
			$thumb_slot = &thumb_generation_slot();
			unless ($thumb_slot) {
				&thumb_placeholder($c);
				return;
			}
		}
		# /play is a media element walking a file, not a download: answer it in a
		# bounded slice so each response completes and its connection is reused.
		# The browser aborts a whole-file response after a couple of megabytes and
		# then waits for the next range; a held response is what starved the video.
		# The ahead/clone tap is the exception: its reader (the gapless preload
		# element and the fetch/decode that buffer-leads crossfade 0) asks for one
		# fixed whole-file range and treats the body as the entire track, so a
		# slice there cuts every audio track off at the cap (~87 s at 192 kbps) and
		# the queue advances early. It keeps the whole file.
		my $is_play = ($c->req->url->path eq '/play') ? 1 : 0;
		my $play_whole = (($c->param('ahead') // $c->param('clone') // '') eq '1') ? 1 : 0;
		my $play_range;
		my $play_total;
		if ($is_play && -e $file && ($c->param('remoted') // '') ne 'yes' && !$c->param('duty') && !$c->param('loudness') && !$wants_thumb && $file !~ /\.pdf(?:\.enc)?$/i) {
			$play_total = (-s $file || 0);
			$play_total -= 16 if $file =~ /\.enc$/i && $play_total > 16;
			$play_range = &subs::media_range_plan($c->req->headers->range, $play_total, $play_whole ? $play_total : undef);
			unless ($play_range) {
				$c->res->code(416);
				$c->res->headers->content_range('bytes */' . $play_total);
				$c->res->headers->accept_ranges('bytes');
				$c->res->body('');
				return;
			}
		}
		if ($file =~ /\.enc$/gi) {
			# A measured track is answered before any decryption: the key walks and
			# the whole-file decrypt a sealed track needs are exactly what a cache
			# hit should skip.
			if ($c->param('loudness')) {
				if (my $cached = &media_loudness_cached($file)) {
					$c->render(json => { ok => 1, cached => 1, %{$cached} });
					return;
				}
			}
			my $encryption_standard = $appter->[0]->{'encryption_standard'} || &subs::setting_grabber({ app => 'misc', setting => 'encryption_standard' }) || "aes-256-ctr";
			my @encryption_standards = ( $encryption_standard );
			if (!$appter->[0]->{'uuid'}) {
				my @file_splitter = split /\//, $file;

				# app=? is served by idx2_appts, so this leading-wildcard LIKE only
				# walks this app's rows; the first query above already uses a multi-index
				# OR on (app,server_time)/(app,timestamp). No table scan.
				$appt_q = &subs::db_query('select * from appointments where app = ? and file is not null and file like ?',$app,'%' . $file_splitter[-1] . '%' );
				my $apptser = $appt_q->hashes;
				# no `my` here: the timestamp found below belongs to the outer scope
				# and is what the credential history is filtered by.
				$appt_server_time = $apptser->[0]->{'server_time'};
				foreach my $at ( @{$apptser} ) {
					my $at_standard = $at->{'encryption_standard'};
					if (defined $at_standard && length $at_standard && !grep { $_ eq $at_standard } @encryption_standards) {
						push @encryption_standards, $at_standard;
					}
					my $atf = eval { return decode_json $at->{'file'} } || [];
					foreach my $af ( @{$atf} ) {
						if ($file eq ($af->{'file'} // $af->{'f'} // '')) {
							$appt_server_time = $af->{'server_time'};
							$file_data = $af;
							if ($af->{'thumb'} && $wants_thumb && $thumbnail_size ne 'none' && !defined $hover_position) {
								if (-e $af->{'thumb'} && (-s $af->{'thumb'}) > 100) {
									$file = $af->{'thumb'};
									$c->param('thumb' => undef);
								}
							}
						}
					}
				}
			}

			unless ($appt_server_time) {
				if (-e $file) {
					my @stat = stat($file);
					$appt_server_time = $stat[10] * 1000;
				}
			}
			my $suds = &subs::suds_grabber();
			# A file sealed before a rotation is under the retired key, whose
			# 'oldkey' row is stamped at the rotation; keep that row whatever the
			# appointment's timestamp, so a pre-rotation file still opens.
			my $passwords = &subs::db_query('select * from security where level != ? and level != ? and (level = ? or timestamp <= ?) order by timestamp DESC','padlock','door','oldkey',$appt_server_time);
			# Decrypt each stored credential once, then let sealed_file_open try them
			# against a 16 KB prefix instead of the whole file.
			my @secrets;
			# The current key is a candidate of its own: a file sealed while the
			# person was closing a window used the session suds, which need not be
			# one of the stored credentials below. WebM/thumb files here are sealed
			# with it, and without it they could not be opened at all.
			push @secrets, $suds if defined $suds && length $suds;
			foreach my $p ( @{ $passwords->hashes } ) {
				my $secret = &subs::decrypter($suds, $p->{'credential'}, $appt_server_time);
				push @secrets, $secret if defined $secret && length $secret;
			}
			# One Range is enough: read only the part the client asked for. A
			# thumbnail needs the whole file for ffmpeg/magick, and a PDF is handed
			# to the viewer whole, so those keep the full open. A /play range is
			# already the bounded slice planned above.
			my $range = $play_range;
			my $range_header = $c->req->headers->range;
			if (!$is_play && !$c->param('duty') && !$wants_thumb && $file !~ /\.pdf(?:\.enc)?$/i && defined $range_header && length $range_header) {
				if ($range_header =~ m/^bytes=(\d+)-(\d*)/) {
					my ($start, $end) = ($1, $2);
					if (!defined $end || !length $end) { $range = [ $start, undef ] }
					elsif ($end >= $start) { $range = [ $start, $end - $start + 1 ] }
				}
			}
			my $inspect = sub {
				# the plaintext's own magic, never the path: a webm that File::Type
				# calls octet-stream must still reject a wrong credential
				return &subs::plaintext_verdict($_[0]);
			};
			# A whole-file request for a big sealed file streams: the key is known
			# after the prefix probe, so the body can start before it is all decrypted.
			# A video thumbnail asks for the same pieces, but only to decrypt the head
			# of the file for ffmpeg rather than the whole thing.
			my $video_thumb = ($wants_thumb && $file =~ /\.(?:mp4|webm|mpg|mpeg|mov|mkv|avi)\.enc$/i) ? 1 : 0;
			my $want_stream = (!$range && ($video_thumb || (!$c->param('duty') && !$wants_thumb)) && $file !~ /\.pdf(?:\.enc)?$/i && (-s $file || 0) >= 2 * 1024 * 1024) ? 1 : 0;
			my $opened = &subs::sealed_file_open($file, \@secrets, \@encryption_standards, 1, $inspect, $range, $want_stream);
			if ($c->param('loudness') && $opened && !$opened->{'unsatisfiable'}) {
				my $base = $file;
				$base =~ s/\.enc$//i;
				my $ext = ($base =~ /\.([^.\/]+)$/) ? $1 : 'bin';
				my $tmp = $tdir . '/loudness_' . &subs::random_string_creator(20) . '.' . $ext;
				my $ok = 0;
				if ($opened->{'stream'}) { $ok = &sealed_file_to_path($opened, $tmp); }
				elsif (defined $opened->{'data'}) {
					write_file($tmp, $opened->{'data'});
					$ok = (-s $tmp) ? 1 : 0;
				}
				if ($ok) { &media_loudness_response($c, $tmp, $file); }
				else { $c->render(json => { ok => 0 }); }
				unlink $tmp;
				return;
			}
			if ($opened && $opened->{'stream'} && !$video_thumb) {
				if (&stream_sealed_file($c, $opened, $file, 'private, no-cache')) { return }
				# the stream could not start: fall back to the buffered body
				my $data = &subs::note_open_container($opened->{'container'}, $opened->{'secret'}, $opened->{'standard'}, 1);
				$c->render_file(data => $data) if defined $data && length $data;
				return;
			}
			if ($opened && $opened->{'unsatisfiable'}) {
				$c->res->code(416);
				$c->res->headers->content_range('bytes */' . $opened->{'total'});
				$c->res->headers->accept_ranges('bytes');
				$c->res->body('');
				return;
			}
			if ($opened) {
				my $data = $opened->{'data'};
				my $fd = $opened->{'verdict'};
				my $secret = $opened->{'secret'};
				my $filename = $file;
				$filename =~ s/\.enc$//i;
				my @ext = split /\./, $file;
				my $ext = $ext[-2];
				if ($c->param('duty')) {
							# The data URI is only read for images (the adopt list and the
							# file information card); building it for a video or PDF copied
							# the whole file for nothing.
							my $image;
							if (defined $fd && ($fd =~ m{^image/} || $file =~ /\.(?:jpe?g|png|bmp|gif|webp|tiff?)\.enc$/i)) {
								$image = 'data:' . $fd . ';base64,' . encode_base64($data,'');
							}
							return {
								data => $data,
								image => $image,
								fd => $fd,
								timestamp => $appt_server_time,
								ext => $ext
							};
						}
						elsif ($fd =~ /pdf/) {
							&file_response_headers($c, $file, 'private, no-cache');
							$data ? $c->render(format => 'pdf', data => $data) : $c->render(text => 'none');
							return;
						}
						else {
							my $full_data = $data;
							if ($c->param('thumb') eq 'ya') {

								my @filename = split /\./, $file;
								my $ext = $filename[-2];
								if (defined $hover_position || !(-e $file_data->{'thumb'} && (-s $file_data->{'thumb'}) > 100)) {
									my $filename = $tdir . '/' .&subs::random_string_creator(20) . '.' . $ext;
									if ($file =~ /webm/i) { $fd = 'video/webm'; }
									# The plaintext is already in hand for an image; for a sealed video
									# only the head is decrypted, and a prefix that yields no frame
									# falls back to the whole file below.
									if ($opened->{'stream'}) {
										&sealed_thumb_prefix($filename, $opened, 8 * 1024 * 1024);
									}
									else {
										write_file($filename, $full_data) if defined $full_data && length $full_data;
									}

									if ($file_data->{'type'} eq 'video' || grep { $_ eq $ext } qw/mp4 m4v webm mpg mpeg mov mkv avi ts m2ts 3gp 3g2 ogv flv wmv/ ) {
										my $seek = defined $hover_position ? sprintf('%.3f', $hover_position) : &subs::thumbnail_seek_position($c->param('duration'));
										my $command2 = 'ffmpeg -nostdin -ss ' . &subs::shell_quote($seek) . ' -f ' . &subs::shell_quote($ext) . ' -i ' . &subs::shell_quote($filename) . ' -vframes 1 -c:v png -f image2pipe - | magick - -resize ' . &subs::shell_quote($thumbnail_size) . ' - ';
										$file_data->{'type'} = 'video';
										# A stuck decode on a 1 GB sealed video must not hold the request
										# for twenty seconds. Give the frame a short shared budget and
										# answer the card with the placeholder the browser retries; the
										# whole-file decrypt after it is the expensive part on a big
										# file, so only try it while budget remains.
										my $thumb_deadline = time() + 3;
										$data = &native_thumb_png($filename, $thumbnail_size);
										$data = &run_thumb_command($command2, 3) unless defined $data && length $data;
										my $left = $thumb_deadline - time();
										if ($opened->{'stream'} && (!defined $data || !length $data) && $left > 0) {
											my $whole;
											eval {
												local $SIG{ALRM} = sub { die "sealed thumb decrypt timed out\n" };
												alarm($left > 1 ? int($left) : 1);
												$whole = &subs::note_open_container($opened->{'container'}, $opened->{'secret'}, $opened->{'standard'}, 1);
												alarm 0;
											};
											alarm 0;
											if (defined $whole && length $whole) {
												write_file($filename, $whole);
												$left = $thumb_deadline - time();
												$data = &run_thumb_command($command2, $left > 1 ? int($left) : 1);
											}
										}
										if (!defined $data || !length $data) {
											# no frame within the budget: do not hand back the raw
											# decrypted bytes as a picture, and do not leave the
											# decrypted temp behind
											&subs::subprocessor(sub {
												Mojo::IOLoop->reset;
												system('shred', '-n', '1', '-u', $filename);
											}, { name => 'thumb shredder' });
											close($thumb_slot) if $thumb_slot;
											&thumb_placeholder($c);
											return;
										}
									}
									elsif ($file_data->{'type'} eq 'image' || grep { $_ eq $ext } qw/bmp tiff jpg png/) {
										if ($opened->{'stream'}) {
											my $whole = &subs::note_open_container($opened->{'container'}, $opened->{'secret'}, $opened->{'standard'}, 1);
											write_file($filename, $whole) if defined $whole && length $whole;
										}
										my $command2 = 'magick ' . &subs::shell_quote($filename) . ' -auto-orient -strip -resize ' . &subs::shell_quote($thumbnail_size) . ' -';
										$file_data->{'type'} = 'image';
										$data = &native_thumb_png($filename, $thumbnail_size);
										$data = &run_thumb_command($command2) unless defined $data && length $data;
									}
									# A path-only name (an app's main image, a cover, a card) has no
									# appointment to record a thumb against. Write it under the name
									# its own file gives it, so the next request for that path is a
									# cache hit instead of another whole decode and three-pass shred.
									if (!$file_data->{'uuid'} && $data && $thumbnail_size ne 'none' && !defined $hover_position) {
										my $cache = &thumb_cache_path($file);
										if (defined $cache) {
											my @cf = split '/', $cache;
											pop @cf;
											system('mkdir', '-p', join('/', @cf));
											my $ctmp = $tdir . '/' . &subs::random_string_creator(20) . '.png';
											write_file($ctmp, $data);
											&subs::seal_file($ctmp, $cache, $secret, $encryption_standard);
											&subs::secure_unlink($ctmp);
										}
									}
									if ($file_data->{'uuid'} && $data && $thumbnail_size ne 'none' && !defined $hover_position) {
										pop @file_split;
										my $folder = join '/', @file_split;
										$folder = $folder . '/.thumbs';
											system('mkdir', '-p', $folder);
										my $worker_id = &subs::random_string_creator(10);
										my $priority = $folder . '/priority.txt';
										my $pr = eval { return decode_json read_file($priority) } || {};
										my $busy = $pr->{$appter->[0]->{'uuid'}} || {};
										if (($busy->{'state'} // '') eq 'working'
											&& ($busy->{'time'} // 0) >= &subs::rightNow() - 6000) {
											# Another worker is storing this appointment's thumbnail. Never
											# sleep in the request: the sleep holds a prefork worker and
											# the browser's connection, and a library of cards then
											# times out behind the first one. Answer the placeholder
											# the browser retries; the working entry clears when the
											# other worker finishes.
											close($thumb_slot) if $thumb_slot;
											&thumb_placeholder($c);
											return;
										}
										$pr->{$appter->[0]->{'uuid'}}->{'state'} = 'working';
										$pr->{$appter->[0]->{'uuid'}}->{'time'} = &subs::rightNow();
										$pr->{$appter->[0]->{'uuid'}}->{'worker'} = $worker_id;
										my $jpr = encode_json $pr;
										write_file($priority, $jpr);
										my $path = &thumb_cache_path($file) // ($folder . '/' . &subs::random_string_creator(23) . '.png.enc');

										$file_data->{'thumb'} = $path;
										$file_data->{'server_time'} = &subs::rightNow();
										$file_data = &subs::file_media_information($file_data,$filename);
										write_file($filename, $data);
										&subs::seal_file($filename, $path, $secret, $encryption_standard);
										&subs::media_entry_measure($file_data, $path, 'thumbnail', 'thumb');
										my $appt = &subs::db_select('appointments', undef, { uuid => $appter->[0]->{'uuid'}, app => $appter->[0]->{'app'} })->hashes->[0];
										$atf = eval { return decode_json $appt->{'file'} } || [];
										my @natf = grep { $_->{'uuid'} eq $file_data->{'uuid'} } @{$atf};
											if ($natf[0]->{'thumb'} && $natf[0]->{'thumb'} ne $path && -e $natf[0]->{'thumb'}) { system('shred', '-u', $natf[0]->{'thumb'}); }
										@{$atf} = grep { $_->{'uuid'} ne $file_data->{'uuid'} } @{$atf};

										push @{$atf}, $file_data;
										my $jdata = encode_json $atf;
										&subs::db_update('appointments', { server_time => &subs::rightNow(), file => $jdata }, { uuid => $appter->[0]->{'uuid'}, app => $appter->[0]->{'app'} });
										$pr = eval { return decode_json read_file($priority) } || {};
										delete $pr->{$appter->[0]->{'uuid'}};
											if (scalar keys %{$pr} == 0) { system('shred', '-u', $priority); }
										else {
											$jpr = encode_json $pr;
											write_file($priority, $jpr);
										}
									}
									&subs::subprocessor(sub {
								    Mojo::IOLoop->reset;

											# The plaintext is a copy: the original stays sealed. On btrfs-over-LUKS
											# a multi-pass overwrite is reflinked away and costs a real write per
											# pass, so one pass and the unlink is the honest cleanup.
											system('shred', '-n', '1', '-u', $filename);
									}, { name => 'thumb shredder' });
								}
							}
							close($thumb_slot) if $thumb_slot;
							if (defined $hover_position && ($file_data->{'type'} // '') eq 'video') {
								$c->res->headers->cache_control('private, max-age=3600') if $data;
								$data ? $c->render_file(data => $data, content_type => 'image/png') : $c->render(text => 'none');
								return;
							}
							$data = $full_data unless (defined $data && length $data);
							$c->res->headers->accept_ranges('bytes');
							&file_response_headers($c, $file, $wants_thumb ? 'private, max-age=3600' : 'private, no-cache');
							my %media_args = &media_render_args($file, $fd);
							# A generated thumbnail is not always the container's format:
							# the phone's bridge answers a PNG while the source is a JPEG.
							# A body drawn under the source's type can decode as a fragment,
							# so name the bytes the thumbnail really is.
							if ($wants_thumb && defined $data && length $data) {
								my $thumb_type = &subs::plaintext_verdict(substr($data, 0, 65536));
								$media_args{'content_type'} = $thumb_type if defined $thumb_type && $thumb_type =~ m{^image/};
							}
							if (defined $opened->{'total'} && defined $opened->{'start'}) {
								# The slice is already decrypted. Drop the request's Range so the
								# render helper does not slice it a second time, and send 206.
								my $last_byte = $opened->{'start'} + $opened->{'length'} - 1;
								$c->res->headers->content_range('bytes ' . $opened->{'start'} . '-' . $last_byte . '/' . $opened->{'total'});
								$c->req->headers->remove('Range');
								$data ? $c->render_file(data => $data, status => 206, %media_args) : $c->render(text => 'none');
							}
							else {
								$data ? $c->render_file(data => $data, %media_args) : $c->render(text => 'none');
							}
							return;
						}
					}
		}
		elsif ($c->param('loudness') && -e $file) {
			&media_loudness_response($c, $file, $file);
			return;
		}
		elsif ($c->param('duty')) {
			my $data = read_file($file);
			my $fd = &subs::plaintext_verdict(substr($data, 0, 65536)) || 'application/octet-stream';
			my @ext = split /\./, $file;
			my $ext = $ext[-1];
			my $server_time;
			if (-e $file) {
				my @stat = stat($file);
				$server_time = $stat[10] * 1000;
			}
			return {
				data => $data,
				image => 'data:' . $fd . ';base64,' . encode_base64($data,''),
				fd => $fd,
				timestamp => $server_time,
				ext => $ext
			};
		}
		elsif ($device eq 'mobile') {
			if (-e $file) {
				&file_response_headers($c, $file, $wants_thumb ? 'private, max-age=3600' : 'private, no-cache');
				if ($c->param('subtitle')) {
					# Existing sidecars are read as they are; a container that carries a
					# text subtitle stream is extracted once, beside the file. The helper
					# picks a text stream, so an image subtitle (PGS, VobSub) is never
					# written out as a webvtt the browser cannot read.
					my $sub_file = &subs::music_subtitle_sidecar($file);
					&subs::music_subtitle_extract($file, $sub_file)
						unless &subs::music_subtitle_ready($file);
					if (&subs::music_subtitle_ready($file)) {
						my $text = read_file($sub_file) // '';
						$c->render(data => &subs::music_subtitle_clean_vtt($text, dirname($file)), content_type => 'text/vtt', content_disposition => 'inline');
						return;
					}
					return $c->reply->not_found;
				}
				if ($c->param('thumb')) {
					my $data;
					if ($file_data->{'uuid'} && ! -e $file_data->{'thumb'} && $thumbnail_size ne 'none') {
						my ($destination,$asset,$type) = &subs::file_device_renamer({ file => $file, app => $appter->[0]->{'app'}, type => $file_data->{'type'}, is_thumb => 1 });
						$file_data->{'type'} = $type;
						$file_data->{'thumb'} = $destination . $asset;

						$file_data = &thumbnail_creator($file_data);
						$data = ($file_data->{'thumb'} && -e $file_data->{'thumb'}) ? read_file($file_data->{'thumb'}) : undef;
						if ($data) { $c->render(data => $data); } else { &thumb_placeholder($c); }
						return;
					}
					else {
						my $filename = $tdir . '/' . &subs::random_string_creator(20) . '.png';
						my $command = 'ffmpeg -nostdin -ss 00:01:30.010 -i ' . &subs::shell_quote($file) . ' -vframes 1 -c:v png -f image2pipe - | magick - -resize 200x200 -';
						my $data = &native_thumb_png($file, 200);
						$data = &run_thumb_command($command) unless defined $data && length $data;
						if ($c->param('position')) {
							$data ? $c->render_file(data => $data, content_type => 'image/png') : $c->render(text => 'none');
						}
						else {
							$data ? $c->render_file(data => $data) : $c->render(text => 'none');
						}
						return;
					}
				}
				elsif (grep { $ext eq $_ } qw/xcf tiff/) {
					my $c_command = 'magick ' . &subs::shell_quote($file . '[0]') . ' -alpha on -background none -flatten -resize 256x256 png:-';
					my $converted = &native_thumb_png($file, 256);
					$converted = `$c_command` unless defined $converted && length $converted;
					my $data =  $converted;
					$c->render_file(data => $data);
				}
				else {
					# filepath streams the file and supports Range; reading it into a
					# scalar copied the whole thing and then copied it again into the asset.
					# The FUSE-backed storage paths take the manual streamer above.
					if ($file && $file =~ m{^/(?:sdcard|storage)/} && &stream_fuse_media($c, $file, $play_range)) { return; }
					$file ? $c->render_file('filepath' => $file, &media_render_args($file, undef)) : $c->render(text => 'none');
					return;
				}
			}
		}
		else {
			if (-e $file) {
				&file_response_headers($c, $file, $wants_thumb ? 'private, max-age=3600' : 'private, no-cache');
				if ($c->param('subtitle')) {
					# Existing sidecars are read as they are; a container that carries a
					# text subtitle stream is extracted once, beside the file. The helper
					# picks a text stream, so an image subtitle (PGS, VobSub) is never
					# written out as a webvtt the browser cannot read.
					my $sub_file = &subs::music_subtitle_sidecar($file);
					&subs::music_subtitle_extract($file, $sub_file)
						unless &subs::music_subtitle_ready($file);
					if (&subs::music_subtitle_ready($file)) {
						my $text = read_file($sub_file) // '';
						$c->render(data => &subs::music_subtitle_clean_vtt($text, dirname($file)), content_type => 'text/vtt', content_disposition => 'inline');
						return;
					}
					return $c->reply->not_found;
				}
				if ($c->param('thumb')) {
					my $data;
					if ($file_data->{'uuid'} && ! -e $file_data->{'thumb'} && $thumbnail_size ne 'none') {
						my ($destination,$asset,$type) = &subs::file_device_renamer({ file => $file, app => $appter->[0]->{'app'}, type => $file_data->{'type'}, is_thumb => 1 });
						$file_data->{'type'} = $type;
						$file_data->{'thumb'} = $destination . $asset;

						$file_data = &thumbnail_creator($file_data);
						$data = ($file_data->{'thumb'} && -e $file_data->{'thumb'}) ? read_file($file_data->{'thumb'}) : undef;
						if ($data) { $c->render(data => $data); } else { &thumb_placeholder($c); }
						return;
					}
					else {
						my $filename = $tdir . '/' . &subs::random_string_creator(20) . '.png';
						my $duration = $c->param('duration');
						my @folder = split /\//, $file;
						my $tfile = pop @folder;
						my $folder = join '/', @folder;
						my $thumb_folder = $folder . '/.thumbs';
						system('mkdir', '-p', $thumb_folder) unless -e $thumb_folder;
						my @tfile = split /\./, $tfile;
						pop @tfile;
						my $is_chapter = (($c->param('chapter') // '') eq 'ya') ? 1 : 0;
						if ($is_chapter) {
							# An autogenerated chapter is named after the first line spoken
							# in it, so its title can hold a slash or any other character a
							# path refuses. Keep it one component, and add the chapter's
							# own start so two chapters opening on the same line never
							# share one cache file.
							my $chapter_title = $c->param('id');
							$chapter_title = '' unless defined $chapter_title && !ref $chapter_title;
							# the detector caps a spoken title at 60; keep the cache name bounded
							$chapter_title = substr($chapter_title, 0, 60) if length $chapter_title > 60;
							my $chapter_id = &subs::path_name($chapter_title);
							my $chapter_at = $c->param('start_time');
							$chapter_at = '' unless defined $chapter_at && $chapter_at =~ /^\d+(?:\.\d+)?$/;
							$tfile = join '.', @tfile;
							$tfile .= ' ' . $chapter_id if length $chapter_id;
							$tfile .= ' ' . $chapter_at if length $chapter_at;
							$tfile .= '.png';
							if ($c->param('end_time')) {
								$duration = (($c->param('end_time') - $c->param('start_time')) / 2 + $c->param('start_time'));
							}
							else {
								$duration = $c->param('start_time') + 5;
							}
						}
						else {
							$tfile = (join '.', @tfile) . '.png';
						}
						$tfile = $thumb_folder . '/' . $tfile;
						if ( -e $tfile && !$c->param('position')) {
							$data = read_file($tfile);
						}
						elsif (!$c->param('position')
							&& (($file_data->{'type'} // '') eq 'video' || ($ext // '') =~ /^(?:mp4|m4v|webm|mpg|mpeg|mov|mkv|avi|ts|m2ts|3gp|3g2|ogv|flv|wmv)$/i)) {
							# A frame extraction on a large video can outlast the browser.
							# Do the frame once, in a child, and answer this card now; the
							# next view reads the cache. A cover and a chapter both take
							# this single-flight child: a season's chapter strip asks for
							# several frames at once, and running them inline held request
							# workers until /play and the health poll starved - the restart
							# loop the poster path was moved out of the request to avoid.
							# A hover (position) still asks for its own frame inline.
							my $seek = $is_chapter ? $duration : &subs::thumbnail_seek_position($c->param('duration'));
							my $command = 'ffmpeg -nostdin -ss ' . &subs::shell_quote($seek) . ' -i ' . &subs::shell_quote($file) . ' -vframes 1 -c:v png -f image2pipe - | magick - -resize 200x200 -';
							my $native = &native_thumb_png($file, 200);
							if (defined $native && length $native) {
								# the device bridge answered without a decode
								write_file($tfile, $native);
								$data = $native;
							}
							else {
								&$video_poster_off_request_path($tfile, $command);
								&thumb_placeholder($c);
								return;
							}
						}
						else {
							my $save = 1;
							if ($c->param('position')) {
								$duration = $c->param('position');
								$save = 0;
							}
							elsif (!$is_chapter) {
								$duration = &subs::thumbnail_seek_position($duration);
							}
							my $command = 'ffmpeg -nostdin -ss ' . &subs::shell_quote($duration) . ' -i ' . &subs::shell_quote($file) . ' -vframes 1 -c:v png -f image2pipe - | magick - -resize 200x200 -';
							$data = &native_thumb_png($file, 200);
							$data = &run_thumb_command($command) unless defined $data && length $data;

							write_file($tfile, $data) if $save == 1 && defined $data && length $data;
						}
					}
					# Name the bytes the thumbnail really is: render_file defaults a
					# filename-less body to application/x-download, which leaves an <img>
					# to sniff (and a chapter tile looks blank when it will not).
					my $thumb_type = (defined $data && length $data)
						? &subs::plaintext_verdict(substr($data, 0, 65536)) : undef;
					$data ? $c->render_file(data => $data,
						(defined $thumb_type && $thumb_type =~ m{^image/}) ? (content_type => $thumb_type) : ())
						: $c->render(text => 'none');
					return;
				}
				elsif (grep { $ext eq $_ } qw/xcf tiff/) {
					my $c_command = 'magick ' . &subs::shell_quote($file . '[0]') . ' -alpha on -background none -flatten -resize 256x256 png:-';
					my $converted = &native_thumb_png($file, 256);
					$converted = `$c_command` unless defined $converted && length $converted;
					my $data =  $converted;
					$c->render_file(data => $data);
				}
				else {
					# /play walks the file in bounded slices, so the response this
					# request asked for is finished before the browser abandons it.
					if ($file && $is_play && $play_range) {
						my ($start, $len) = @{$play_range};
						my $data = '';
						if (open my $fh, '<:raw', $file) {
							seek($fh, $start, 0);
							read($fh, $data, $len);
							close $fh;
						}
						if (defined $data && length $data) {
							my $total = $play_total || (-s $file);
							$c->res->headers->content_range('bytes ' . $start . '-' . ($start + length($data) - 1) . '/' . $total);
							$c->res->headers->accept_ranges('bytes');
							&file_response_headers($c, $file, 'private, no-cache');
							# the slice is already the Range; render_file must not slice it again
							$c->req->headers->remove('Range');
							$c->render_file(data => $data, status => 206, &media_render_args($file, undef));
						}
						else { $c->render(text => 'none'); }
						return;
					}
					if ($file && $file =~ m{^/(?:sdcard|storage)/} && &stream_fuse_media($c, $file, $play_range)) { return; }
					$file ? $c->render_file('filepath' => $file, &media_render_args($file, undef)) : $c->render(text => 'none');
					return;
				}
			}

			else {
				$c->render('text' => '');
				return;
			}
		}
		# A path this machine does not have (a photo kept on another machine, or
		# one that moved) used to fall out of the branches with no answer at all,
		# leaving the request open until the client gave up. One stale album
		# cover could pin a worker that way, and a few of them pinned the pool.
		unless ($c->res->body) {
			$c->res->code(404);
			$refuse->('not found');
		}
		};
		# A file kept on another machine is fetched on demand. The fetch (a
		# connect and a body read) blocks, so it runs in a child; the parent is
		# free to answer the rest of the page. The serve closure runs when the
		# child returns, whether it wrote the file or not.
		my $source_named = ref $source eq 'HASH'
			&& ((defined $source->{'remote_f'} && length $source->{'remote_f'})
				|| ($source->{'appt_uuid'} && $source->{'file_uuid'} && $source->{'app'}));
		if ($source_named) {
			# Ask the house without blocking this worker: the event loop keeps
			# serving while the peer answers. The promise resolves 1 (written) or
			# 0 (absent/throttled); either way the serve closure finishes the
			# request.
			$c->render_later;
			&subs::request_busy_release($c);
			my $finish = sub {
				# The browser gives up on a slow fetch and destroys the request;
				# rendering into it only logs "Transaction already destroyed" for
				# every retry.
				return unless eval { $c->tx };
				eval { $serve->(); 1 } or do {
					my $why = $@ || 'the file could not be served';
					eval { $log->error('files on demand: ' . ($why =~ s/\s+/ /gr)) } if $log;
					eval { $refuse->('not found') };
				};
				return;
			};
			my $fetch = eval { &subs::media_fetch_on_demand_p($file, $source) };
			unless ($fetch) {
				eval { $log->error('files on demand: could not start: ' . ($@ || 'unknown')) } if $log;
				$finish->(); return;
			}
			$fetch->then(sub { $finish->() }, sub { $finish->() });
			return;
		}
		$serve->();
		return;
	}
	else {
		# the gate may already have answered (a locked request for a file is
		# denied by the lock page); do not replace that answer with 'no'
		$refuse->('no') unless $c->res->code && $c->res->code == 423;
		return;
	}
}

1;
