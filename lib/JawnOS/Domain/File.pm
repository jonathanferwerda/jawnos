#!/usr/bin/perl
package subs;

# File: extracted from subroutines.pl (package subs). Loaded on
# demand by lib/JawnOS/Domain/Loader.pm.
use strict;
use warnings;
use utf8;
use feature 'signatures';
no warnings 'experimental::signatures';
no warnings 'experimental::args_array_with_signatures';

use Clone qw(clone);
use Data::Dumper;
use Date::Parse;
use Digest::SHA qw(sha256_hex);
use Encode qw(encode_utf8);
use Fcntl qw(:flock);
use File::Copy;
use File::Find;
use File::Path;
use File::Slurp;
use File::Type;
use IPC::Open2;
use JSON::PP ();
use JawnOS::Platform::Paths ();
use List::Util qw(shuffle);
use MIME::Base64;
use Math::Trig qw(cartesian_to_spherical spherical_to_cartesian great_circle_distance rad2deg deg2rad great_circle_bearing great_circle_direction great_circle_destination);
use Mojo::IOLoop;
use Mojo::Promise;
use Mojo::JSON qw(decode_json encode_json);
use Mojo::Util qw/md5_sum xml_escape html_unescape term_escape quote unquote secure_compare url_escape url_unescape network_contains punycode_decode punycode_encode b64_decode b64_encode/;
use POSIX ();   # mktime: a local-time epoch that still predates 1970
use Text::Unidecode;
use Time::Duration;
use Time::HiRes qw(gettimeofday time);
use Time::Local;
use Time::Piece;
use Unicode::Normalize qw(NFC);

# The folder a location lands in under the archive root. A location's key is a
# setting name (video, rec); a person looking at the drive expects the words the
# folders use here (Videos, Recordings). An archive made before these names
# still reads: archive_location_folder keeps the old lower-case folder when it
# is the one that exists.
our %archive_folder_names;
# A path whose fetch from the house failed, and when. Per worker: the point is
# to stop one gallery from paying the same connect timeout on every redraw.
our %media_fetch_down;
our $config;
our $database;
our $device;
our $gb;
our %m;

# Remove a file after it has been sealed or converted. `shred -u` is the wear
# path on a desktop, but the Android runtime carries no shred, and the old
# backtick left BOTH the plaintext and the sealed copy on the phone. Fall back
# to unlink, which is all a flash filesystem can honour anyway. The probe is
# cached: a walk over a whole library must not fork `command -v` per file.
our $shred_tool_known;
sub secure_unlink {
	my ($path) = @_;
	return 0 unless defined $path && length $path;
	return 0 unless -e $path || -l $path;
	return 0 if -d $path;
	unless (defined $shred_tool_known) {
		my $found = `command -v shred 2>/dev/null`;
		$shred_tool_known = (defined $found && $found =~ /\S/) ? 1 : 0;
	}
	system('shred', '-u', $path) if $shred_tool_known;
	unlink $path if -e $path || -l $path;
	return (-e $path || -l $path) ? 0 : 1;
}

# A synced media file whose bytes stayed on another machine is not a file: the
# old merge wrote /file_open's plain-text refusals ("no", "none") as if they
# were the base64 payload, so decode_base64 turned them into one and three
# bytes. Those stubs then circulated to every machine that pulled the row, and
# a main_image drawn from one is blank. Recognize the bytes themselves - an
# empty file too - so a later merge can replace the stub instead of trusting
# it, and refuse the sentinel as payload (synced_file_payload below).
our %file_sentinel_stub = (
	"\x9e"         => 1,    # decode_base64('no==')
	"\x9e\x89\xde" => 1,    # decode_base64('none')
);

sub file_sentinel_stub_bytes {
	my ($bytes) = @_;
	return 1 unless defined $bytes && length $bytes;
	return 0 if length($bytes) > 3;
	return $file_sentinel_stub{$bytes} ? 1 : 0;
}

sub file_sentinel_stub {
	my ($path) = @_;
	return 0 unless defined $path && length $path && -f $path;
	my $size = -s $path || 0;
	return 1 if $size == 0;
	# A sealed file is an OpenSSL container: "Salted__", a salt, then the
	# ciphertext. A fragment shorter than that header, or one that does not
	# begin with it, is a truncated answer however many bytes it holds - the
	# old merge also left 22-byte fragments the word checks below missed.
	if ($path =~ /\.enc\z/i) {
		return 1 if $size <= 16;
		my $head = '';
		if (open my $fh, '<:raw', $path) {
			read($fh, $head, 8);
			close $fh;
		}
		return ($head eq 'Salted__') ? 0 : 1;
	}
	return 0 if $size > 3;
	my $bytes = eval { &read_file($path) };
	return 0 unless defined $bytes;
	return &file_sentinel_stub_bytes($bytes);
}

# The bytes a /file_open as_is answer really carries, or undef when the peer
# answered with words instead of a file. encode_base64 inserts newlines, so
# only the base64 alphabet (and whitespace) is accepted; an HTML error or lock
# page is not a file. A sealed path must open with the house container's own
# "Salted__" head and hold more than its 16-byte header, which also refuses a
# stub that has already reached a peer and is served back as "ng==".
sub synced_file_payload {
	my ($body, $path) = @_;
	return undef unless defined $body && length $body;
	return undef if $body =~ /\A\s*(?:no|none|not found)\s*\z/i;
	return undef unless $body =~ /\A[A-Za-z0-9+\/=\r\n\s]+\z/;
	my $bytes = eval { decode_base64($body) };
	return undef unless defined $bytes && length $bytes;
	return undef if &file_sentinel_stub_bytes($bytes);
	if (defined $path && $path =~ /\.enc\z/i) {
		return undef unless length($bytes) > 16 && substr($bytes, 0, 8) eq 'Salted__';
	}
	return $bytes;
}

# Which key in a file entry carries a sealed file's byte size. An original is
# `size`; its thumbnail is `thumb_size`, so a row names both without a nested
# object older readers cannot see.
sub media_entry_size_key {
	my ($type) = @_;
	return $type eq 'thumb' ? 'thumb_size' : 'size';
}

# A size drop an edit explains. The manifest records what happened to a file; a
# crop, resize, rotate or transcode is a real reason to be smaller. The stored
# dimensions are a second witness for rows written before manifests.
sub media_entry_shrink_explained {
	my ($local, $incoming) = @_;
	return 0 unless ref $incoming eq 'HASH';
	my @shrink = qw(crop resize rotate transcode trim compress thumbnail);
	my $last = 0;
	foreach my $e ( @{ (ref $local->{'manifest'} eq 'ARRAY' ? $local->{'manifest'} : []) } ) {
		next unless ref $e eq 'HASH';
		$last = $e->{'timestamp'} if ($e->{'timestamp'} || 0) > $last;
	}
	foreach my $e ( @{ (ref $incoming->{'manifest'} eq 'ARRAY' ? $incoming->{'manifest'} : []) } ) {
		next unless ref $e eq 'HASH';
		next unless grep { $_ eq ($e->{'action'} || '') } @shrink;
		return 1 if ($e->{'timestamp'} || 0) > $last;
	}
	my $li = ref $local->{'info'} eq 'HASH' ? $local->{'info'} : {};
	my $ii = ref $incoming->{'info'} eq 'HASH' ? $incoming->{'info'} : {};
	foreach my $k (qw(width height duration)) {
		next unless defined $li->{$k} && defined $ii->{$k} && length $li->{$k} && length $ii->{$k};
		return 1 if "$li->{$k}" ne "$ii->{$k}";
	}
	return 0;
}

# Would an incoming entry's size replace the local one? A peer that lost its
# file can serve a stub or an empty answer; the row still names the file, and
# its size says what it should be. A smaller size with nothing in the manifest
# (and no changed dimensions) to explain it is bad data: keep the local entry.
# A row with no size or no manifest is older than this check and is not
# second-guessed.
sub file_entry_merge_verdict {
	my ($local, $incoming, $type) = @_;
	return 'take' unless ref $local eq 'HASH' && ref $incoming eq 'HASH';
	my $key = &media_entry_size_key($type);
	my $local_size = $local->{$key};
	$local_size = -s $local->{$type}
		if (!defined $local_size || !length $local_size) && defined $local->{$type} && -e $local->{$type};
	my $incoming_size = $incoming->{$key};
	return 'take' unless defined $local_size && length $local_size
		&& defined $incoming_size && length $incoming_size;
	return 'take' if $incoming_size >= $local_size;
	return 'take' if &media_entry_shrink_explained($local, $incoming);
	return 'keep';
}

# An appointment update that carries no file must not erase the files the row
# already holds. A later Start/Stop - or a peer that never received the media -
# carries `file` as an empty string or `[]`; without this, newest-wins replaced
# the row that held the photo and the picture vanished from every machine that
# merged it. Media rows may legitimately carry an empty file, so only the
# non-media types are protected. A file tombstone still removes the named
# entries, so deleting a photo is not undone here.
sub appointment_file_survives {
	my ($held_file, $incoming_file, $incoming_type, $tombstone, $deletions, $uuid) = @_;
	$incoming_file = '' unless defined $incoming_file;
	return $incoming_file unless defined $held_file && length $held_file
		&& ($incoming_file eq '' || $incoming_file eq '[]')
		&& ($incoming_type // '') !~ /^(?:image|video|audio|upload|scan|software|document|file)$/;
	my $held = eval { return decode_json($held_file) } || [];
	$held = [ $held ] if ref $held eq 'HASH' && $held->{'f'};
	$held = [] unless ref $held eq 'ARRAY';
	my %tomb = %{ ref $tombstone eq 'HASH' ? $tombstone : {} };
	if (ref $deletions eq 'ARRAY') {
		foreach my $del ( @{$deletions} ) {
			next unless ref $del eq 'HASH'
				&& ($del->{'table'} || '') eq 'appointments'
				&& ($del->{'scope'} || '') eq 'file'
				&& ($del->{'uuid'} || '') eq ($uuid || '');
			my $extra = eval { return decode_json($del->{'additional'}) } || {};
			$tomb{ $extra->{'file_uuid'} } = 1 if $extra->{'file_uuid'};
		}
	}
	my @keep = grep { ref $_ eq 'HASH' && !$tomb{ $_->{'uuid'} // '' } } @{$held};
	return @keep ? encode_json(\@keep) : $incoming_file;
}

# Record a stored file's size on its entry, and the event that changed it. The
# manifest is the history a receiving machine reads before it believes a
# smaller file, so every writer that changes a file records here.
sub media_entry_measure {
	my ($entry, $path, $action, $type) = @_;
	return $entry unless ref $entry eq 'HASH';
	$type = 'f' unless defined $type && length $type;
	my $key = &media_entry_size_key($type);
	$path = $entry->{$type} unless defined $path && length $path;
	return $entry unless defined $path && length $path && -e $path;
	my $size = -s $path;
	return $entry unless defined $size;
	return $entry if defined $entry->{$key} && $entry->{$key} eq $size;
	$entry->{$key} = $size;
	$entry->{'manifest'} = [] unless ref $entry->{'manifest'} eq 'ARRAY';
	push @{ $entry->{'manifest'} }, {
		action => ($action || 'measure'), file => $type, size => $size,
		timestamp => &subs::rightNow()
	};
	return $entry;
}

# --- files on demand ---------------------------------------------------------
#
# An appointment's `file` column is JSON of references (a path, a size, a
# manifest), never the bytes. The bytes live on disk and, until this switch, a
# sync merge copied every referenced file the moment its row arrived
# (merge_table_rows). On a board whose root filesystem is 6.4 GB that is the
# wrong trade: a house with 32 GB of photos and recordings would fill it on the
# first pull.
#
# With the switch on, the row is kept and the file is not fetched. The entry
# keeps the copy's path on the machine that has it (`remote_f`) and that
# machine's signatorial (`remote_peer`), so the first time the person opens the
# file it is fetched once, kept (a photo read twice should cost one fetch), and
# remembered in the cache table. The sweep below gives the space back when the
# disk passes the mark, and the entry still names where the bytes live.
#
# The switch is this machine's own (Configure -> Misc, per device). Unset reads
# as on for a controller and off for everything else: it is a statement about
# this disk, not about the house.
sub files_on_demand {
	my $set = &subs::misc_setting('files_on_demand');
	return 1 if defined $set && length $set && $set eq 'on';
	return 0 if defined $set && length $set && $set eq 'off';
	return (&subs::device_setter() // '') eq 'controller' ? 1 : 0;
}

# The percentage past which the copies this machine fetched are removed again.
# Held between 50 and 95: below 50 a disk would be swept while it is still
# half empty, and above 95 the sweep would start after the disk is full.
sub files_pressure_percent {
	my $set = &subs::misc_setting('files_cache_full_percent');
	return 80 unless defined $set && $set =~ /^\s*(\d{1,3})\s*$/;
	my $pct = $1 + 0;
	return 50 if $pct < 50;
	return 95 if $pct > 95;
	return $pct;
}

# The path is the cache row's uuid: one row per file, so the sweep never has to
# read every appointment to find what it may take back, and the row also names
# the machine that has the bytes. That second half matters because a request for
# a picture often names only its path (`/file_open?file=...`, which is how the
# Gallery and the music shelf ask), so the appointment entry is not in hand: the
# row is what tells the read where the copy lives. The cache table is
# machine-local, so neither half rides the sync.
#
# A fetch updates server_time (the sweep reads it as last use). A merge that
# keeps the reference and not the bytes writes the row too, so the first open
# need not find the appointment first.
sub files_cache_note {
	my ($path, $remote_f, $remote_peer) = @_;
	return 0 unless defined $path && length $path;
	my $now = &subs::rightNow();
	my $data;
	if (defined $remote_f && length $remote_f) {
		$data = &encode_json({
			remote_f => $remote_f,
			remote_peer => ($remote_peer // ''),
		});
	}
	else {
		# A fetch only moves the last-use time; the source it was fetched from
		# is still what a later open needs, so it is kept, not blanked.
		my $existing = &subs::db_select('cache', ['data'], { context => 'files_on_demand', uuid => $path })->hash;
		$data = $existing->{'data'}
			if ref $existing eq 'HASH' && defined $existing->{'data'} && length $existing->{'data'};
	}
	&subs::db_query('delete from cache where context = ? and uuid = ?', 'files_on_demand', $path);
	&subs::db_insert('cache', {
		uuid => $path,
		context => 'files_on_demand',
		app => '__president',
		timestamp => $now,
		server_time => $now,
		data => $data,
	});
	return 1;
}

# Where a file this machine does not have can be fetched from, for a request
# that names only the path. '' when this machine never had it on demand.
sub files_cache_source {
	my ($path) = @_;
	return undef unless defined $path && length $path;
	my $row = &subs::db_select('cache', undef, { context => 'files_on_demand', uuid => $path })->hash;
	return undef unless ref $row eq 'HASH' && defined $row->{'data'} && length $row->{'data'};
	my $parsed = eval { &decode_json($row->{'data'}) };
	return undef unless ref $parsed eq 'HASH';
	return undef unless defined $parsed->{'remote_f'} && length $parsed->{'remote_f'};
	return $parsed;
}

sub files_cache_forget {
	my ($path) = @_;
	return 0 unless defined $path && length $path;
	&subs::db_query('delete from cache where context = ? and uuid = ?', 'files_on_demand', $path);
	return 1;
}

# Give the disk back when it passes the mark: the copies this machine fetched
# go oldest first, until it is ten points under. Only files this machine pulled
# on demand are touched - a file written here is the person's own - and the
# appointment keeps its reference, so a later open fetches it again.
sub files_pressure_sweep {
	my ($opts) = @_;
	$opts ||= {};
	return { skipped => 'off' } unless $opts->{'force'} || &files_on_demand();
	my $percent = defined $opts->{'percent'} ? $opts->{'percent'} + 0 : &files_pressure_percent();
	my $space = eval { &subs::cloud_sync_free_space($opts->{'root'} // &subs::home('~')) } || {};
	return { skipped => 'no disk', error => ($space->{'error'} // '') } unless ($space->{'status'} // '') eq 'ok';
	my $total = $space->{'total_bytes'} || 0;
	return { skipped => 'no disk' } unless $total > 0;
	my $used = (($space->{'used_bytes'} || 0) / $total) * 100;
	return { skipped => 'under the mark', percent => $used, mark => $percent } if $used < $percent;
	my $target = $percent > 60 ? $percent - 10 : 50;
	my $used_bytes = $space->{'used_bytes'} || 0;
	my $used_pct = ($used_bytes / $total) * 100;
	my $freed = 0;
	my @gone;
	my $rows = &subs::db_query("select uuid from cache where context = ? order by cast(server_time as integer) asc", 'files_on_demand')->hashes || [];
	foreach my $row ( @{$rows} ) {
		my $path = $row->{'uuid'} // '';
		next unless length $path;
		# The row stays after its copy is gone: it is also where the read is
		# told which machine has the bytes, and a file with no copy here costs
		# nothing to skip.
		next unless -f $path;
		last if $used_pct < $target;
		my $size = -s $path || 0;
		unlink $path;
		next if -e $path;
		$freed += $size;
		$used_bytes -= $size;
		$used_pct = $used_bytes > 0 ? ($used_bytes / $total) * 100 : 0;
		push @gone, $path;
	}
	return { freed => $freed, removed => scalar @gone, paths => \@gone, mark => $percent, target => $target };
}

# Ask the machines that may hold a file for it, in the order the house trusts:
# the server, then the machine the row was merged from, then every other peer
# that is up. The first real answer is written where the appointment expects it.
# A refusal ("no", "none", "not found"), a stub or an error is not an answer:
# the next peer is asked, and when none has it the caller reports it absent.
# The request carries `remoted=yes`, so the peer answers this read instead of
# handing it on again. A file named by its appointment and file uuid can be
# asked for without a path: each machine resolves its own media root (a phone
# keeps /sdcard/DCIM, a laptop ~/Pictures), so a row synced from elsewhere
# finds the bytes even when the stored path does not exist on this host.
# The promise form: a request worker keeps serving while the house is asked.
# The caller renders later and runs its serve path when this resolves (1 when
# the bytes were written, 0 when no peer has them or the path is throttled).

# The largest file the whole-body on-demand fetch carries. The peer answers
# with the bytes base64-encoded in one body, so a film-sized file is a huge
# buffer on both machines and a transfer the browser gives up on while the
# worker keeps holding it. Photos and recordings fit; video is relayed by
# range, not pulled whole this way. A request naming a bigger file is treated
# as absent instead of starting that download.
sub media_fetch_size_limit {
	return 64 * 1024 * 1024;
}

sub media_fetch_size_ok {
	my ($entry, $path) = @_;
	$entry = {} unless ref $entry eq 'HASH';
	my $size = $entry->{'size'};
	if (!defined $size || $size !~ /^\d+$/) {
		$size = (defined $path && length $path && -f $path) ? (-s $path) : 0;
	}
	return $size > &media_fetch_size_limit() ? 0 : 1;
}

sub media_fetch_on_demand_p {
	my ($path, $entry) = @_;
	my $promise = Mojo::Promise->new;
	return $promise->resolve(0) unless defined $path && length $path;
	# This machine's own switch. Off by default outside a controller, and the
	# route used to ignore it: a phone with the switch off still tried to pull
	# files for every missing appointment picture and video.
	return $promise->resolve(0) unless &files_on_demand();
	$entry = {} unless ref $entry eq 'HASH';
	return $promise->resolve(0) unless &media_fetch_size_ok($entry, $path);
	# A path outside this machine's own roots can never be written or served
	# here (a laptop recording path arriving on a phone), so do not fetch it.
	return $promise->resolve(0) unless &subs::media_path_allowed($path, 1);
	my $want = $entry->{'remote_f'};
	my $has_want = (defined $want && length $want) ? 1 : 0;
	my $has_identity = (defined $entry->{'appt_uuid'} && length $entry->{'appt_uuid'}
		&& defined $entry->{'file_uuid'} && length $entry->{'file_uuid'}
		&& defined $entry->{'app'} && length $entry->{'app'}) ? 1 : 0;
	return $promise->resolve(0) unless $has_want || $has_identity;
	my $remembered = $entry->{'remote_peer'} // '';
	my $now = &subs::rightNow();
	# A gallery asks the same missing picture on every redraw. Remember a failed
	# attempt for a minute per worker so it does not pay the connect timeout
	# again and again.
	return $promise->resolve(0) if $media_fetch_down{$path} && $now - $media_fetch_down{$path} < 60000;
	# Server first, then the machine the row came from, then the rest: one order
	# for the whole house, shared with the games library (peer_candidates).
	my @candidates = @{ &subs::peer_candidates($remembered) };
	return $promise->resolve(0) unless @candidates;
	my $dir = $path;
	$dir =~ s{/[^/]+$}{};
	if (length $dir && !-d $dir) { eval { File::Path::make_path($dir); 1 } }
	# A directory this machine cannot create or write (a read-only Android root,
	# another machine's home path) would fail only after the whole download.
	return $promise->resolve(0) unless length $dir && -d $dir && -w $dir;
	my $done = 0;
	my $finish = sub {
		my ($ok) = @_;
		return if $done;
		$done = 1;
		if ($ok) {
			delete $media_fetch_down{$path};
			$promise->resolve(1);
		}
		else {
			$media_fetch_down{$path} = $now;
			$promise->resolve(0);
		}
	};
	my $index = 0;
	my $next;
	$next = sub {
		return if $done;
		while ($index < @candidates) {
			my $row = $candidates[$index++];
			# The roster is a cached ping: 'active' is believable only while its
			# heartbeat is fresh. A machine that slept without a clean goodbye
			# leaves an active row behind; do not spend a connect timeout on it.
			my $seen = 0 + ($row->{'server_time'} // $row->{'timestamp'} // 0);
			next if $seen && $now - $seen > 120000;
			my $agent = eval { &subs::remote_agent_for($row->{'uuid'}) } || {};
			next if $agent->{'error'} || !$agent->{'manager'};
			my $url = $agent->{'manager'} . '/file_open?as_is=yes&remoted=yes&subprocess=yes';
			$url .= '&file=' . &subs::url_escape($want) if $has_want;
			if ($has_identity) {
				$url .= '&appt_uuid=' . &subs::url_escape($entry->{'appt_uuid'})
					. '&file_uuid=' . &subs::url_escape($entry->{'file_uuid'})
					. '&app=' . &subs::url_escape($entry->{'app'});
			}
			# The agent has to outlive the promise: dropped when the loop moves to
			# the next peer, the connection closes before the answer is read.
			my $ua = $agent->{'ua'};
			my $chain = eval {
				$ua->inactivity_timeout(6)->request_timeout(20)->connect_timeout(4)
					->get_p($url)
			};
			next unless $chain;
			$chain->then(sub {
				my ($tx) = @_;
				my $keep_ua = $ua;
				my $res = $tx ? $tx->res : undef;
				unless ($res && $res->is_success) { $next->(); return; }
				my $bytes = &synced_file_payload($res->body, $path);
				unless (defined $bytes && length $bytes) { $next->(); return; }
				my $temp = $path . '.part.' . $$ . '.' . int(rand(1_000_000));
				my $wrote = eval { &write_file($temp, $bytes); 1 };
				unless ($wrote && rename($temp, $path)) { unlink $temp; $next->(); return; }
				if ($has_want) {
					&files_cache_note($path, $want, $row->{'signatorial'} || $remembered);
				}
				else {
					&files_cache_note($path);
				}
				$finish->(1);
			})->catch(sub {
				my $keep_ua = $ua;
				$next->();
			});
			return;
		}
		$finish->(0);
	};
	$next->();
	return $promise;
}

# The blocking form stays for scripts and tests. A request worker must use the
# promise form: wait() returns at once inside a running loop, so the answer
# would never be served.
sub media_fetch_on_demand {
	my ($path, $entry) = @_;
	return 0 if Mojo::IOLoop->is_running;
	my $promise = &media_fetch_on_demand_p($path, $entry);
	my $result = 0;
	$promise->then(sub { $result = shift || 0 });
	$promise->wait;
	return $result;
}

	sub file_encrypter {
	my $data = shift;

	my $app = $data->{'app'};
	my $timestamp = $data->{'timestamp'} || &subs::rightNow();
	my $suds = $data->{'suds'} || &subs::suds_grabber();
	my $pre_server_time = &subs::ago_calc('1h', &subs::rightNow());
	my $file_db = &subs::db_query('select * from appointments where app=? and file != ? and (encryption_standard is null or server_time >= ?)', $app,'',$pre_server_time);
	my $filings = $file_db->hashes;
	my $server_time = &subs::rightNow();
	return unless &subs::setting_grabber({ app => $app, setting => 'enc' } ) eq 'on';
	my $success = 0;
	my $file_join;
	my $encryption_standard = &subs::setting_grabber({ app => 'misc', setting => 'encryption_standard' } ) || "aes-256-ctr";

	foreach my $filing ( @{$filings} ) {
		my $files = eval { return decode_json $filing->{'file'} } || [];
		if (eval { $files->{'f'} }) {
			$files = [ $files ];
		}
		foreach my $fi ( @{$files} ) {
			# a shared row names the file another record owns (a receipt's page
			# that a purchase, its vendor and its items all point at): sealing it
			# here would move the bytes out from under every other record.
			next if ref $fi eq 'HASH' && $fi->{'shared'};
			foreach my $file_type ( qw/f thumb preview/ ) {
				my $f = $fi->{$file_type};

				if (defined $f && length $f && -e $f && $f !~ /\.enc/gi) {

					my $path = $f;
					my $enc_path = $path;
					my @enc_path = split '/', $enc_path;
					my @ext = split /\./, $enc_path[-1];
					my $ext = $ext[-1];
					my $original_filename = pop @enc_path;
					$enc_path = ( join '/', @enc_path ) . '/' . &subs::random_string_creator(20) . '.' . $ext . '.enc';
					my $secret = $suds;
					# first, store the encryption standard.

					my $sealed = &seal_file($path, $enc_path, $secret, $encryption_standard);
					if (!$sealed) {
						# A failed seal must never destroy the only copy: the old code
						# repointed the row at an .enc that was never written and then
						# shredded the plaintext, which blanked the picture for good.
						# Leave it for the next pass.
						&subs::log_writer('encrypter: could not seal ' . $path . '; leaving it in place');
						next;
					}
					&secure_unlink($path);
					$f = $enc_path;
					$fi->{$file_type} = $f;
					&media_entry_measure($fi, $f, 'seal', $file_type);
					$fi->{'server_time'} = &subs::rightNow();
					$fi->{'uuid'} = &subs::random_string_creator(17) unless $fi->{'uuid'};
					if ($file_type eq 'f') {
						$fi->{'of'} = $original_filename;

						if ($fi->{'att'}) {
							my $att_file = &subs::db_select($fi->{'att'}, undef, { uuid => $fi->{'att_uuid'}, app => $app })->hashes->[0];

							my $atf = eval { return decode_json $att_file->{'file'} } || [];
							foreach my $af ( @{$atf} ) {
								if ($af->{'uuid'} eq $fi->{'uuid'}) {
									$af->{'f'} = $f;
									$af->{'server_time'} = &subs::rightNow();
									$af->{'of'} = $original_filename;
								}
							}
							my $jaf = encode_json $atf;
							&subs::db_update($fi->{'att'}, { file => $jaf, server_time => &subs::rightNow() }, { uuid => $att_file->{'uuid'}, app => $att_file->{'app'} });
						}
					}
					$success = 1;
				}
			}
		}
		$file_join = encode_json $files;
		if ($success == 1) {
			#&subs::db_query('update appointments set server_time = ?, file = ?, encryption_standard = ? where app= ? and uuid = ?',
			#	&subs::rightNow(), $file_join, $encryption_standard, $app, $filing->{'uuid'});
			&subs::db_update('appointments', { server_time => &subs::rightNow(), file => $file_join, encryption_standard => $encryption_standard }, { app => $app, uuid => $filing->{'uuid'} });
			&Websocket::send('tab', { console => &Websocket::console_command('appointmentDetailGrabber', $app, $filing->{'uuid'})});
		}

	}
}

sub file_decrypter {
	my $data = shift;
	my $app = $data->{'app'};
	my $timestamp = $data->{'timestamp'};
	my $suds = $data->{'suds'};
	my $file_db = &subs::db_query('select * from appointments where app=? and file is not null', $app);
	my $filings = $file_db->hashes;
	my $success = 0;
	my $file_join;
	my $server_time = &subs::rightNow();
	# One credential list and one sniffer for the whole job, not a DB query and a
	# fresh File::Type per file.
	my @secrets;
	push @secrets, $suds if defined $suds && length $suds;
	my $passwords = &subs::db_query('select * from security where level != ? and level != ? order by server_time DESC','padlock','door');
	foreach my $p ( @{ $passwords->hashes } ) {
		my $secret = &subs::decrypter($suds, $p->{'credential'});
		push @secrets, $secret if defined $secret && length $secret;
	}
	my $inspect = sub {
		return &plaintext_verdict($_[0]);
	};
	foreach my $filing ( @{$filings} ) {
		my $files = eval { return decode_json $filing->{'file'} } || [];
		foreach my $fi ( @{$files} ) {
			# a shared row names the file another record owns (a receipt's page
			# that a purchase, its vendor and its items all point at): sealing it
			# here would move the bytes out from under every other record.
			next if ref $fi eq 'HASH' && $fi->{'shared'};
			foreach my $file_type ( qw/f thumb preview/ ) {
				my $f = $fi->{$file_type};
				if (defined $f && length $f && -e $f && $f =~ /\.enc/gi) {
					my $encryption_standard = $filing->{'encryption_standard'} || &setting_grabber({ app => 'misc', setting => 'encryption_standard' }) || 'aes-256-ctr';
					my $enc_path = $f;


					my $path = $enc_path;
					if ($fi->{'of'}) {
						my @f = split '/', $path;
						pop @f;
						push @f, $fi->{'of'};
						$path = join '/', @f;
					}
					$path =~ s/\.enc$//gi;
					my $opened = &sealed_file_open($enc_path, \@secrets, [ $encryption_standard ], 0, $inspect);
					if ($opened) {
						&write_file($path, $opened->{'data'});
						$f = $path;
						&secure_unlink($enc_path);
						$success = 1;
					}



					$fi->{$file_type} = $f;
					&media_entry_measure($fi, $f, 'unseal', $file_type);
					$fi->{'server_time'} = &subs::rightNow();
					$fi->{'uuid'} = &subs::random_string_creator(7) unless $fi->{'uuid'};

					if ($fi->{'att'} && $file_type eq 'f') {
						my $att_file = &subs::db_select($fi->{'att'}, undef, { uuid => $fi->{'att_uuid'}, app => $app })->hashes->[0];
						my $atf = eval { return decode_json $att_file->{'file'} } || [];
						foreach my $af ( @{$atf} ) {
							if ($af->{'uuid'} eq $fi->{'uuid'}) {
								$af->{'f'} = $f;
								$af->{'server_time'} = &subs::rightNow();
							}
						}
						my $jaf = encode_json $atf;
						&subs::db_update($fi->{'att'}, { file => $jaf, server_time => &subs::rightNow() }, { uuid => $att_file->{'uuid'}, app => $att_file->{'app'} });
					}

				}
			}

		}
		$file_join = encode_json $files;
		if ($success == 1) {
			&subs::db_update('appointments', { server_time => &subs::rightNow(), file => $file_join, encryption_standard => undef }, { app => $app, uuid => $filing->{'uuid'} });
		}
#		&subs::db_query('update appointments set server_time = ?, file = ?, encryption_standard = ? where app= ? and uuid = ?',
#			&subs::rightNow(), $file_join, undef, $app, $filing->{'uuid'}) if $success == 1;
		&Websocket::send('tab', { console => &Websocket::console_command('appointmentDetailGrabber', $app, $filing->{'uuid'})});
	}
}

sub window_closer {
	my $app = shift;
	my $browser_tab_id = shift;
	my $timestamp = &subs::rightNow();

	&Websocket::send('server', { browser_tab_id => $browser_tab_id, not_me => 1, console => &Websocket::console_command('closeButton', &subs::html_name($app)), timestamp => $timestamp });
	undef $gb::ws->{$app}->{$browser_tab_id};
}

sub config_reader {
	my $path = eval { JawnOS::Platform::Paths::config_path(root => $subs::install_dir) } // '';
	my $thumb = '';
	if (length $path) {
		my @st = stat($path);
		$thumb = $st[9] . ':' . $st[7] if @st;
	}
	my $cache = &subs::cache_get({ app => '__president', context => 'config' });
	# The cache holds a snapshot and cache_get does not check its warranty, so a
	# copy written before config.json changed used to shadow the file for the
	# life of the house. A controller then never saw the archive_dir it had just
	# been given and held its automatic sync ("no archive card"), and restarting
	# did not help because the row is in the database, not the process. Key the
	# cached copy to the file it was built from and rebuild when that key no
	# longer matches; a cache written before this key existed carries none, so it
	# is rebuilt once on the next read.
	if (ref $cache eq 'HASH' && length $thumb) {
		return $cache if ($cache->{'_config_thumb'} // '') eq $thumb;
		my $fresh = eval { decode_json(read_file($path)) };
		$config = $fresh if ref $fresh eq 'HASH';
	}
	elsif ($cache) {
		return $cache;
	}

	my $signatorial = &subs::signatorial_designer();
	my $device = &subs::device_setter();
	foreach my $dt ( ( @gb::device_types, $signatorial )  ) {
		foreach my $k ( @gb::misc_settings ) {
			my $s = $k . "_background_colour";
			my $req = &db_query('select value from settings where setting = ? and app = ? and device = ?',$s,'misc',$dt);
			my $qu = $req->hashes;

			foreach my $q ( @{$qu } ) {
				$config->{$dt}->{$k}->{'background_colour'} = $q->{'value'} || $config->{$k}->{'background_colour'};
			}
			if ($dt eq $signatorial && !$config->{$dt}->{$k}->{'background_colour'}) {
				$config->{$dt}->{$k}->{'background_colour'} = $config->{$device}->{$k}->{'background_colour'};
			}
		}
	}
	$config->{'device'} = &device_setter();
	# the selected icon set for the current device; stored in the shared config
	# cache (invalidated on configure changes) so every prefork worker agrees
	my $is = &db_query('select value from settings where setting = ? and app = ? and device = ?', 'icon_set', 'misc', $device)->hashes;
	$config->{'icon_set'} = $is->[0]->{'value'} if scalar @{$is};
	my $environment = $config->{'environment'};
	if ($environment =~ /^dev/) {
		$config->{'environment'} = 'development';
	}
	elsif ($environment =~ /^pro/) {
		$config->{'environment'} = 'production';
	}

	$config->{'_config_thumb'} = $thumb if length $thumb;
	&subs::cache_set({ app => '__president', context => 'config', warranty => '-10m' }, $config);
	return $config;
}

# A media element asks /play for the whole file (`bytes=0-`), reads a couple of
# megabytes, aborts that response and asks for the next range. Keeping the whole
# file open on the first response leaves the browser's per-host connections held
# and the next range queued, and the picture stalls when the buffer drains. Plan
# a bounded slice instead: [start, length] in the plaintext, or undef when the
# start is past the end. The caller turns the slice into a 206.
sub media_range_plan {
	my ($header, $total, $cap) = @_;
	$total = 0 unless defined $total && $total > 0;
	$cap = 2 * 1024 * 1024 unless defined $cap && $cap > 0;
	my ($start, $end) = (0, $total - 1);
	if (defined $header && $header =~ /^bytes=(\d*)-(\d*)/) {
		my ($s, $e) = ($1, $2);
		return undef if $s eq '' && $e eq '';
		if ($s eq '') {
			my $n = int($e);
			$n = $cap if $n > $cap;
			$start = $total - $n;
			$start = 0 if $start < 0;
		}
		else {
			$start = int($s);
			$end = ($e ne '') ? int($e) : $total - 1;
		}
	}
	return undef if $start < 0 || $start >= $total;
	$end = $total - 1 if $end > $total - 1;
	$end = $start if $end < $start;
	my $len = $end - $start + 1;
	$len = $cap if $len > $cap;
	return [ $start, $len ];
}

# A PMTiles reader asks for exact byte ranges - the header, then a directory,
# then one tile - and any rounding or cap hands it the wrong bytes, so this
# planner answers exactly what was asked: (start, length), or nothing at all
# when the request cannot be met (416). No Range header is the whole archive,
# which is the same URL. A multi-range request keeps its first range; PMTiles
# never sends one.
sub basemap_range_plan {
	my ($header, $size) = @_;
	return unless defined $size && $size > 0;
	return ( 0, $size ) unless defined $header && length $header;
	return unless $header =~ m/^bytes=(\d*)-(\d*)/;
	my ( $s, $e ) = ( $1, $2 );
	return if $s eq '' && $e eq '';
	my ( $start, $end );
	if ( $s eq '' ) {
		my $want = int $e;
		return if $want <= 0;
		$want = $size if $want > $size;
		$start = $size - $want;
		$end = $size - 1;
	}
	else {
		$start = int $s;
		$end = ( $e ne '' ) ? int $e : $size - 1;
		$end = $size - 1 if $end > $size - 1;
	}
	return if $start < 0 || $start >= $size || $end < $start;
	return ( $start, $end - $start + 1 );
}

# The newest staged archive answers the route with no name: the map should not
# have to know which county the house built last. Returns the file name alone
# (no directory, no extension), or '' when nothing is staged.
sub basemap_newest {
	my ($dir) = @_;
	return '' unless defined $dir && length $dir && -d $dir;
	opendir my $dh, $dir or return '';
	my @names = grep { /\.pmtiles$/ && -f "$dir/$_" } readdir $dh;
	closedir $dh;
	return '' unless @names;
	my ($newest) = sort { ( stat "$dir/$b" )[9] <=> ( stat "$dir/$a" )[9] } @names;
	$newest =~ s/\.pmtiles$//;
	return $newest;
}

# The intro, intro_job and subtitle_job cache rows are shared across devices:
# the Minion/detached runner, the HTTP player and a phone all read the same
# progress row, so a reload, a tree restart or another window still sees a run.
# window_share is shared for the same reason: the host announces a share from
# one device and the guest's input POST may arrive from another, so neither may
# filter the row by its own device.
sub cache_context_shared {
	my $context = shift;
	return (($context // '') =~ /^(?:intro(?:_job)?|subtitle_job|window_share|clothesline_predictor|guide_page_result)$/) ? 1 : 0;
}


sub cache_set {
	my ($params,$data) = @_;
	my $app = &subs::unformat_name($params->{'app'});
	my $context = $params->{'context'};
	my $subcontext = $params->{'subcontext'} || undef;
	my $timestamp = $params->{'timestamp'} || &subs::rightNow();
	my $server_time = &subs::rightNow();
	&subs::cache_expire_stale($server_time);
	my $json_data = encode_sereal $data;
	my $warranty;
	if ($params->{'warranty'}) {
		$warranty = &subs::ago_calc($params->{'warranty'}, &subs::rightNow());
	}
	else {
		# An unset app warranty must fall through to the house default, not
		# resolve to "now" and expire the row on the next alarm haircut.
		my $warranty_setting = &subs::setting_grabber({ app => $app, setting => 'warranty' });
		if (!defined $warranty_setting || ref $warranty_setting || !length "$warranty_setting") {
			$warranty_setting = &subs::setting_grabber({ app => 'me', setting => 'warranty' });
		}
		$warranty_setting = '-10d'
			unless defined $warranty_setting && !ref $warranty_setting && length "$warranty_setting";
		$warranty = &subs::ago_calc($warranty_setting, &subs::rightNow());
	}
	my $shared = &cache_context_shared($context);
	my $key = { app => $app, context => $context, subcontext => $subcontext };
	$key->{'device'} = $device unless $shared;
	my $value = {
		data => $json_data,
		timestamp => $timestamp,
		server_time => $server_time,
		warranty => $warranty,
	};
	# Update the row in place and insert only when there is none. The old
	# delete-then-insert left a window in which the value did not exist at all,
	# so a restart (or a refused insert on a busy database) between the two
	# statements lost the whole cached value - including the balance chart's
	# rolling year, which lives in one row. An update is one atomic statement:
	# a crash leaves either the old value or the new one, never neither.
	my $found = eval { &subs::db_select_simple('cache', ['uuid'], $key) };
	# If the row cannot even be read, leave whatever is stored alone rather than
	# inserting a second copy beside it.
	return unless $found;
	my $existing = $found->hashes->[0];
	if ($existing && $existing->{'uuid'}) {
		&subs::db_update('cache', $value, { uuid => $existing->{'uuid'} });
	}
	else {
		&db_insert('cache', {
			%{$key},
			%{$value},
			uuid => &random_string_creator(25)
		});
	}
}

sub cache_delete {
	my ($params) = @_;
	$params = { %{$params} } if ref $params eq 'HASH';
	$params->{'device'} = $device unless &cache_context_shared($params->{'context'});
	my ($db,$database,$sql) = &subs::database_grabber();
	my $result = &db_delete('cache', $params);
}

sub cache_get {
	my ($params) = @_;
	$params = { %{$params} } if ref $params eq 'HASH';
	my $shared = &cache_context_shared($params->{'context'});
	$params->{'device'} = $device unless $shared;
	my $returner;
	my $query = &subs::db_select_simple('cache', ['data','uuid','warranty','server_time','timestamp'], $params);
	my $results = $query ? $query->hashes : [];
	# The key is not unique, so a write race - or a row a rename left behind - can
	# leave more than one row for the same app and context. The newest write is the
	# one the app is wearing; a cache read must never return the older copy just
	# because the database handed it back first. This was shared-only before and a
	# merge could keep serving a stale wrapper or an empty header.
	if (scalar @{$results} > 1) {
		@{$results} = sort { ($b->{'server_time'} || $b->{'timestamp'} || 0) <=> ($a->{'server_time'} || $a->{'timestamp'} || 0) } @{$results};
	}
	my $result = $results->[0];
	my $json_data = $result ? $result->{'data'} : undef;
	if ($json_data) {
		$returner = eval { return decode_sereal $json_data };
		if ($returner) {
			&_music_cache_repair($params, $result, $returner);
			return $returner;
		}
	}
}

# ---- poll snapshots ---------------------------------------------------------
#
# A reading a page polls, shared by every prefork worker for a few seconds.
#
# The taskbar and the dashboard ask the same handful of readings every minute
# (network status, power status, sound status) and each answer was rebuilt from
# scratch in whichever worker took the request. Two of them fork helper
# processes and take most of a second, so a page left open on an idle machine
# cost a core a fraction at a time, forever. One small file per reading under
# ~/.president/poll, written atomically and served while its mtime is younger
# than the caller's ttl, turns every tab and every window into one build per
# ttl.
#
# The file is the sharing point, not the process: prefork workers are separate
# interpreters, so a hash in one worker is invisible to the one that answers the
# next poll. A reading that cannot round-trip through JSON (a blessed value, a
# cycle) is answered but not stored, so a poll can never fail because of the
# cache. A reading that answers `ok => 0` is not stored either: an error is the
# one thing that should be retried on the next poll, not held for the ttl.
#
# Anything that changes what a reading shows calls poll_snapshot_drop, so the
# refresh a page asks for right after its write is fresh (hooks.pl drops it on a
# POST under the reading's own app).
sub poll_snapshot {
	my ($params) = @_;
	$params = {} unless ref $params eq 'HASH';
	my $name = $params->{'name'} // '';
	my $build = $params->{'build'};
	return undef unless ref $build eq 'CODE';
	my $ttl = $params->{'ttl'};
	$ttl = 3 unless defined $ttl && $ttl =~ /\A\d+(?:\.\d+)?\z/ && $ttl > 0;
	my $file = &poll_snapshot_path($name);
	# No writable home is not a reason for a poll to break: build it directly.
	return $build->() unless length $file;
	my $now = time;
	if (open(my $fh, '<:raw', $file)) {
		my $mtime = (stat $fh)[9];
		if (defined $mtime && $now - $mtime <= $ttl) {
			local $/;
			my $text = <$fh>;
			close $fh;
			my $data = eval { JSON::PP->new->utf8->decode($text // '') };
			return $data if ref $data eq 'HASH';
		}
		else { close $fh }
	}
	my $built = $build->();
	return $built unless ref $built eq 'HASH';
	return $built if defined $built->{'ok'} && !$built->{'ok'};
	my $text = eval { JSON::PP->new->utf8->allow_nonref->encode($built) };
	return $built unless defined $text && length $text;
	my $tmp = $file . '.' . $$;
	if (open(my $out, '>:raw', $tmp)) {
		print $out $text;
		close $out;
		# The readings are house state (the network one names this machine's own
		# addressing), so the file is private however the tree was started: a
		# ./jawn from a terminal carries no systemd UMask.
		chmod 0600, $tmp;
		rename $tmp, $file or unlink $tmp;
	}
	return $built;
}

# Where one reading is kept. The name is the route's own word (network_status),
# so the folder stays readable and nothing a request supplies can become a path.
sub poll_snapshot_path {
	my ($name) = @_;
	return '' unless defined $name && $name =~ /\A[A-Za-z0-9_]+\z/;
	my $dir = &home('~/.president/poll');
	return '' unless defined $dir && length $dir;
	unless (-d $dir) {
		my $made = eval { File::Path::make_path($dir, { mode => 0700 }); 1 };
		return '' unless $made && -d $dir;
	}
	return "$dir/$name.json";
}

# Forget a reading now instead of letting its ttl run out.
sub poll_snapshot_drop {
	my ($name) = @_;
	my $file = &poll_snapshot_path($name);
	return 0 unless length $file && -e $file;
	return unlink($file) ? 1 : 0;
}

# One detached runner for a folder, found by its script and the folder argument.
# The cache row is the fast path, but a runner started outside the app (or one a
# worker's read view cannot see) is still found here, so the status and Cancel
# work for it too.
sub job_runner_pid($script, $folder) {
	return 0 unless defined $script && length $script && defined $folder && length $folder;
	my $ok = eval { require JawnOS::Platform::Process; 1 };
	return 0 unless $ok;
	my $rows = eval { JawnOS::Platform::Process::table() } || [];
	for my $row ( @{$rows} ) {
		my $pid = $row->{'pid'};
		next unless defined $pid && $pid =~ /^\d+$/ && $pid != $$;
		my $cmd = $row->{'cmdline'} || '';
		next unless length $cmd;
		next unless index($cmd, $script) >= 0;
		next unless index($cmd, $folder) >= 0;
		return $pid + 0;
	}
	return 0;
}

# Stop a runner and everything it started. The generator/detector and whisper
# are its children, so the ppid tree is the right closure; TERM first, then KILL
# only when the runner is still there after a short grace.
sub job_runner_stop($pid) {
	return 0 unless defined $pid && $pid =~ /^\d+$/ && $pid > 1;
	my $ok = eval { require JawnOS::Platform::Process; 1 };
	return 0 unless $ok;
	JawnOS::Platform::Process::kill_tree($pid, 'TERM');
	for (1 .. 20) {
		last unless JawnOS::Platform::Process::running($pid);
		Time::HiRes::sleep(0.1);
	}
	JawnOS::Platform::Process::kill_tree($pid, 'KILL')
		if JawnOS::Platform::Process::running($pid);
	return 1;
}

# A track that has moved to the archive drive keeps its old home path in the
# Music cache, so the restored player and the replayed queue used to name a
# file that is no longer there. Only the two Music contexts that carry paths
# are repaired, and only when this house actually has an archive copy; a path
# that is still present is never touched. Every lookup after the first is free
# for a path on the same drive location, and the row keeps its warranty. A
# repaired queue bumps `saved`, because Music.pl keys the rendered shell to it
# - otherwise a stale shell (old paths) would be replayed instead of rebuilt.
sub _music_cache_repair {
	my ($params, $row, $data) = @_;
	return unless (ref $data eq 'HASH' && ($params->{'app'} // '') eq 'music');
	my $context = $params->{'context'} // '';
	my %cache;
	my $changed = 0;
	if ($context eq 'player') {
		my $file = $data->{'file'};
		return unless (defined $file && length $file);
		my $resolved = &subs::archive_file_path($file, \%cache);
		if (defined $resolved && $resolved ne $file) {
			$data->{'file'} = $resolved;
			$changed = 1;
		}
	}
	elsif ($context eq 'queue') {
		my $files = $data->{'files'};
		return unless (ref $files eq 'ARRAY');
		my @repaired;
		foreach my $file ( @{$files} ) {
			my $resolved = &subs::archive_file_path($file, \%cache);
			$changed = 1 if (defined $resolved && defined $file && $resolved ne $file);
			push @repaired, $resolved;
		}
		return unless $changed;
		$data->{'files'} = \@repaired;
		$data->{'saved'} = &subs::rightNow();
	}
	return unless ($changed && ref $row eq 'HASH' && defined $row->{'uuid'} && length $row->{'uuid'});
	my $value = { data => encode_sereal($data) };
	$value->{'warranty'} = $row->{'warranty'} if defined $row->{'warranty'};
	eval { &subs::db_update('cache', $value, { uuid => $row->{'uuid'} }) };
	return 1;
}

# A command that reached another machine twice (the direct relay and the queue,
# or two machines draining the queue) must run once. The id comes from the
# watch/deck press; the machine that runs it remembers the id locally for ten
# minutes. The cache is local and unsynced, so one machine remembering does not
# tell another to skip its own legitimate copy.
sub command_already_applied {
	my ($id) = @_;
	return 0 unless defined $id && length $id;
	my $seen = &cache_get({ app => '__president', context => 'command_applied', subcontext => $id });
	my $at = ref $seen eq 'HASH' ? ($seen->{'at'} || 0) : 0;
	return ($at && $at > &rightNow() - 600000) ? 1 : 0;
}

sub command_mark_applied {
	my ($id) = @_;
	return 0 unless defined $id && length $id;
	&cache_set({ app => '__president', context => 'command_applied', subcontext => $id, warranty => '-10m' }, { at => &rightNow() });
	return 1;
}

# Some cache rows are claims that only hold for minutes. A peer nonce is written
# on every verified contact and deleted when the matching request returns, so a
# peer that never answers leaves its row behind; hundreds of thousands had piled
# up, and the unique index on those rows was most of the table. Prune on a cache
# write, at most once per worker per ten minutes: the common path is one integer
# compare, never a query. The verifier already refuses a nonce older than ten
# minutes, so a quarter of an hour is safely past the point where the row can
# still be spent.
our $cache_pruned_at;
sub cache_expire_stale {
	my $now = shift // &subs::rightNow();
	return 0 if defined $cache_pruned_at && ($now - $cache_pruned_at) < 600000;
	$cache_pruned_at = $now;
	my $cutoff = $now - 15 * 60 * 1000;
	foreach my $context ( qw(peer_nonce app_challenge padlock_challenge command_applied button_press app_action_pending) ) {
		&subs::db_query('delete from cache where context = ? and server_time < ?', $context, $cutoff);
	}
	return 1;
}

# Gossip dedupe for relayed requests. A relay carries a relay_id, minted once by
# the machine that first sent it, and every machine that handles it claims the
# id here. INSERT OR IGNORE makes claim-and-check atomic, so of two copies that
# race in exactly one is "fresh" and the rest are dropped. cache is local (never
# synced), and the rows are pruned by age, so a machine forgets a relay only
# long after it has stopped circulating.
sub stale_action_ms {
	# How old a user action may be before it is treated as a replay rather than a
	# press: a machine that comes back after being away flushes the actions it
	# queued, and applying those minutes or hours later re-closes sessions the
	# person already stopped. Fifteen minutes is longer than any live press takes
	# to arrive over the mesh and far shorter than an offline spell.
	return 15 * 60 * 1000;
}

sub relay_fresh {
	my ($id) = @_;
	return 1 unless $id;
	my $now = &subs::rightNow();
	my $q = &subs::db_query('insert or ignore into cache (uuid, context, app, device, server_time, timestamp) values (?,?,?,?,?,?)',
		$id, 'relay', '__president', &subs::device_setter(), $now, $now);
	my $fresh = ($q && $q->rows) ? 1 : 0;
	&subs::db_query('delete from cache where context=? and server_time < ?', 'relay', $now - 600000) if $fresh;
	return $fresh;
}

# One physical movement can reach this machine more than once: the board's BLE
# report, the queued HTTPS twin of the same flick, a retry after the link came
# back, two bridge radios. The copies share the board's own event stamp, which
# is exactly what tells them apart from a second, real press. Claim the stamp
# here with one atomic INSERT OR IGNORE, so of copies that race in different
# workers exactly one is fresh and the rest are dropped.
sub switch_event_fresh {
	my ($chip_id, $button, $state, $stamp) = @_;
	return 1 unless defined $stamp && $stamp =~ /^\s*\d+(?:\.\d+)?\s*$/ && $stamp > 0;
	my $id = join('-', 'switch', $chip_id // '', $button // '', $state // '', $stamp);
	my $now = &subs::rightNow();
	my $q = &subs::db_query('insert or ignore into cache (uuid, context, app, device, server_time, timestamp) values (?,?,?,?,?,?)',
		$id, 'switch_event', '__president', &subs::device_setter(), $now, $now);
	my $fresh = ($q && $q->rows) ? 1 : 0;
	&subs::db_query('delete from cache where context=? and server_time < ?', 'switch_event', $now - 600000) if $fresh;
	return $fresh;
}

# The media family of a name offered by an adopt scan. The extension match is
# anchored at the end on purpose: a sealed `x.jpg.enc` and a dotfile end in
# neither, so a file the house already holds is not adopted a second time. The
# sets mirror the extensions file_device_renamer routes, so a scan never offers
# a file the renamer would send somewhere else.
sub adopt_media_type {
	my $name = shift;
	return undef unless defined $name && length $name;
	my @parts = split '/', $name;
	my $base = $parts[-1];
	return undef if $base =~ /^\./;
	return undef if $base =~ /\.enc\z/i;
	return 'image'    if $base =~ /\.(?:jpe?g|png|gif|webp|bmp|tiff?|heic|heif|xcf)\z/i;
	return 'video'    if $base =~ /\.(?:mp4|webm|mov|m4v|mkv|avi|mpe?g)\z/i;
	return 'audio'    if $base =~ /\.(?:mp3|m4a|flac|aiff?|aif|weba|wav|ogg|oga|opus)\z/i;
	return 'document' if $base =~ /\.pdf\z/i;
	return 'software';
}

# --- Upload inspection --------------------------------------------------------
# What an uploaded file really is, and whether it is risky, read from its first
# bytes (subs::plaintext_verdict) before the browser's Content-Type and the file
# name get a word. A phone that sends a PNG as application/octet-stream, or a
# webm with a generic name, still lands in the house's Photos or Videos
# folder; a file that claims to be a picture while its bytes are a program is
# flagged instead of being quietly filed as an image.

# The first bytes of a file on disk, or '' when it cannot be read. 64 KiB is
# what the house's other sniffers read: enough for the ZIP local headers an
# OOXML/ODF verdict reads.
sub upload_head_bytes {
	my ($path) = @_;
	return '' unless defined $path && length $path && -f $path && -r $path;
	open(my $fh, '<', $path) or return '';
	binmode $fh;
	my $head = '';
	read($fh, $head, 65536);
	close $fh;
	return defined $head ? $head : '';
}

# Which upload family a MIME type belongs to: image/video/audio/scan (a PDF),
# software (another application container) or '' for plain text and anything
# the house files in Downloads without a type of its own.
my %UPLOAD_FAMILY_FOLDER = (
	audio    => 'rec_location',
	video    => 'video_location',
	image    => 'photo_location',
	scan     => 'document_location',
	software => 'download_location',
	''       => 'download_location',
);

sub upload_mime_family {
	my ($mime) = @_;
	$mime = lc($mime // '');
	$mime =~ s/;.*//;
	$mime =~ s/^\s+|\s+$//g;
	return '' if !length $mime || $mime eq 'application/octet-stream' || $mime eq 'binary/octet-stream';
	return 'image' if $mime =~ m{^image/};
	return 'video' if $mime =~ m{^video/};
	return 'audio' if $mime =~ m{^audio/} || $mime eq 'application/ogg';
	return 'scan'  if $mime eq 'application/pdf';
	return 'software' if $mime =~ m{^application/};
	return '';
}

# The media family a file name suggests (by extension), used only when neither
# the bytes nor the browser named a type. Mirrors the extensions the upload
# route and file_device_renamer already route.
sub upload_name_family {
	my ($name) = @_;
	return '' unless defined $name && length $name;
	(my $base = $name) =~ s{.*/}{};
	$base =~ s/\.enc\z//i;
	my ($ext) = $base =~ /\.([A-Za-z0-9]+)\z/;
	return '' unless defined $ext;
	$ext = lc $ext;
	return 'video' if $ext =~ /^(?:mp4|webm|mov|m4v|mkv|avi|mpe?g|ts|m2ts|3gp|3g2|ogv|flv|wmv)$/;
	return 'image' if $ext =~ /^(?:jpg|jpeg|jpe|png|webp|heic|heif|bmp|tif|tiff|xcf|gif|svg)$/;
	return 'audio' if $ext =~ /^(?:mp3|m4a|flac|aiff?|aif|weba|wav|ogg|oga|opus|wma|amr)$/;
	return 'scan'  if $ext eq 'pdf';
	return '';
}

# What an upload is and where it belongs. Returns a hashref with type (the
# appointment's upload word, '' when the house files it without one), folder
# (the misc machine setting naming the place), thumb (image or video), mime
# (the type the bytes themselves show, '' when unrecognised) and mismatch (the
# browser's word named a different family than the bytes).
sub upload_family {
	my ($head, $client_type, $name) = @_;
	my $sniffed = &plaintext_verdict(defined $head ? $head : '');
	$sniffed = defined $sniffed ? lc $sniffed : '';
	my $client  = lc($client_type // '');
	my $sniff_family  = &upload_mime_family($sniffed);
	my $client_family = &upload_mime_family($client);
	my $name_family   = &upload_name_family($name);
	my $family = length($sniff_family) ? $sniff_family
		: length($client_family) ? $client_family
		: $name_family;
	my $mismatch = (length($sniff_family) && length($client_family) && $sniff_family ne $client_family) ? 1 : 0;
	my $type = $family;
	$type = '' if $family eq '' || $sniffed eq 'text/plain' || $sniffed eq 'text/html' || $sniffed eq 'application/xml';
	return {
		type     => $type,
		family   => $family,
		folder   => $UPLOAD_FAMILY_FOLDER{$family} // 'download_location',
		thumb    => ($family eq 'image' || $family eq 'video') ? 1 : 0,
		mime     => $sniffed,
		client   => $client,
		mismatch => $mismatch,
	};
}

# Byte signatures that are programs or macro-capable containers. dangerous
# means the file can run or carry macros; suspicious means a legacy binary
# that can hide macros and is never opened in the editor.
my %UPLOAD_RISKY_MIME = (
	'application/x-dosexec'                       => 'a Windows executable',
	'application/x-elf'                           => 'a Linux executable',
	'application/x-mach-binary'                   => 'a Mac executable',
	'application/x-dex'                           => 'an Android DEX program',
	'application/vnd.android.package-archive'     => 'an Android APK',
	'application/java-archive'                    => 'a Java archive',
	'application/x-rpm'                           => 'an RPM package',
	'application/wasm'                            => 'a WebAssembly module',
	'application/vnd.ms-word.document.macroEnabled.12'    => 'a Word file with macros',
	'application/vnd.ms-excel.sheet.macroEnabled.12'      => 'an Excel file with macros',
	'application/vnd.ms-powerpoint.presentation.macroEnabled.12' => 'a PowerPoint file with macros',
	'application/x-ole-storage'                   => 'a legacy Office container that can carry macros',
);
my %UPLOAD_SUSPICIOUS_MIME = (
	'application/msword'          => 'a legacy Word binary that can carry macros',
	'application/vnd.ms-excel'    => 'a legacy Excel binary that can carry macros',
	'application/vnd.ms-powerpoint' => 'a legacy PowerPoint binary that can carry macros',
);
my %UPLOAD_RISKY_EXT = map { $_ => 1 } qw(
	exe com bat cmd scr pif cpl msi dll sys hta lnk reg
	vbs vbe jse wsf wsh ps1 psd1 ps1xml msc
	sh bash zsh fish ksh csh app command
	deb rpm apk jar war dex class docm xlsm pptm
);

my %UPLOAD_RISK_RANK = ( clean => 0, suspicious => 1, dangerous => 2, infected => 3 );

# Scan one file with ClamAV when it is installed. List form with `timeout`,
# never a shell. Returns { scanner, verdict, detail }: verdict is 'clean' when
# clamav answered OK, 'infected' with the signature in detail when it named a
# detection, and 'unchecked' when no scanner exists, the scan errored or it
# timed out (an absent answer is never read as clean).
sub upload_scan_clam {
	my ($path) = @_;
	return { scanner => '', verdict => 'unchecked', detail => 'no file' }
		unless defined $path && length $path && -f $path && -r $path;
	my $bin = '';
	foreach my $name (qw(clamdscan clamscan)) {
		foreach my $dir (split /:/, ($ENV{'PATH'} // '')) {
			next unless length $dir;
			my $cand = File::Spec->catfile($dir, $name);
			if (-x $cand) { $bin = $cand; last; }
		}
		last if length $bin;
	}
	return { scanner => '', verdict => 'unchecked', detail => 'no scanner installed' }
		unless length $bin;
	my $out = '';
	my $opened = eval {
		open(my $fh, '-|', 'timeout', '25', $bin, '--no-summary', '--stdout', $path) or die "$!";
		local $/;
		$out = <$fh> // '';
		close $fh;
		1;
	};
	my $code = $? >> 8;
	my $scanner = (split m{/}, $bin)[-1];
	return { scanner => $scanner, verdict => 'unchecked', detail => "scanner did not answer" }
		unless $opened;
	if ($out =~ /:\s*([^\s:]+)\s+FOUND\b/) {
		return { scanner => $scanner, verdict => 'infected', detail => $1 };
	}
	return { scanner => $scanner, verdict => 'clean', detail => 'OK' } if $code == 0;
	return { scanner => $scanner, verdict => 'unchecked', detail => "scanner exit $code" };
}

# How risky an upload is: what its bytes and its name say (executables,
# macro-capable Office containers, scripts, a file whose bytes contradict the
# type the browser claimed) plus an optional ClamAV scan when one is installed.
# Always returns a hashref: level is clean/suspicious/dangerous/infected,
# reasons is the list of plain sentences, scan carries the scanner's verdict
# and detail. Nothing here refuses an upload; it tells the caller what to flag
# (and lets it quarantine an infected file).
sub upload_risk {
	my ($path, $head, $name, $client_type) = @_;
	$head = '' unless defined $head;
	my $sniffed = &plaintext_verdict($head);
	$sniffed = defined $sniffed ? lc $sniffed : '';
	my $client = lc($client_type // '');
	$client =~ s/;.*//;
	$client =~ s/^\s+|\s+$//g;
	$client = '' if $client eq 'application/octet-stream' || $client eq 'binary/octet-stream';
	my $ext = '';
	if (defined $name && length $name) {
		(my $base = $name) =~ s{.*/}{};
		$base =~ s/\.enc\z//i;
		$ext = lc $1 if $base =~ /\.([A-Za-z0-9]+)\z/;
	}
	my $level = 'clean';
	my @reasons;
	my $raise = sub {
		my ($to, $why) = @_;
		return unless defined $why && length $why;
		push @reasons, $why unless grep { $_ eq $why } @reasons;
		$level = $to if ($UPLOAD_RISK_RANK{$to} // 0) > ($UPLOAD_RISK_RANK{$level} // 0);
	};
	if (length $sniffed && $UPLOAD_RISKY_MIME{$sniffed}) {
		$raise->('dangerous', "its bytes are $UPLOAD_RISKY_MIME{$sniffed}");
	}
	elsif (length $sniffed && $UPLOAD_SUSPICIOUS_MIME{$sniffed}) {
		$raise->('suspicious', "its bytes are $UPLOAD_SUSPICIOUS_MIME{$sniffed}");
	}
	if (length $ext && $UPLOAD_RISKY_EXT{$ext}) {
		$raise->('dangerous', "the name ends in .$ext, an executable or script type");
	}
	my $sniff_family = &upload_mime_family($sniffed);
	my $client_family = &upload_mime_family($client);
	if (length($sniff_family) && length($client_family) && $sniff_family ne $client_family) {
		$raise->('suspicious', "it claimed to be $client but its bytes are $sniffed");
	}
	my $scan = &upload_scan_clam($path);
	if (($scan->{'verdict'} // '') eq 'infected') {
		$raise->('infected', 'the virus scanner found ' . ($scan->{'detail'} || 'malware'));
	}
	return {
		level      => $level,
		reasons    => \@reasons,
		sniffed    => $sniffed,
		scan       => $scan->{'verdict'},
		scan_detail => $scan->{'detail'},
		scanner    => $scan->{'scanner'},
	};
}

# What an adopt scan would offer from the folders a person picked. Folders are
# deduped by full path, not by basename: the App tab can point two apps at one
# folder (Scan and Document both default to the same place), and that is one
# folder of files. Two different folders holding same-named files are two real
# files, so the basename is never the identity here.
sub adopt_scan_candidates {
	my ($folders, $known_paths, $known_names) = @_;
	$known_paths ||= {};
	$known_names ||= {};
	my %seen_path;
	my @sections;
	foreach my $folder (@{ $folders || [] }) {
		my $path = $folder->{'path'};
		next unless defined $path && length $path;
		next if $seen_path{$path}++;
		opendir(my $dh, $path) or next;
		my @names = sort grep { $_ ne '.' && $_ ne '..' } readdir $dh;
		closedir $dh;
		my @files;
		foreach my $name (@names) {
			next unless -f "$path/$name";
			next if $name =~ /^\./;
			next if $name =~ /\.enc\z/i;
			my $type = adopt_media_type($name) or next;
			my $file = "$path/$name";
			# A path already in the library, or a name the library already knows
			# whatever folder it sits in, is not offered again.
			next if $known_paths->{$file};
			next if $known_names->{$name};
			push @files, { file => $file, name => $name, type => $type };
		}
		next unless @files;
		push @sections, {
			key   => $folder->{'key'},
			name  => $folder->{'name'},
			path  => $path,
			files => \@files,
		};
	}
	return \@sections;
}

sub file_device_renamer {
	my $data = shift;
	my $file = $data->{'file'};
	my $app = $data->{'app'};
	my $app_path = &subs::path_name($app);
	my $is_thumb = $data->{'is_thumb'} || 0;
	undef $data->{'is_thumb'};
	my $misc_settings = $data->{'misc_settings'};
	my $type = $data->{'type'};

	my @f = split '/', $file;
	my $destination;
	my $asset = $f[-1];

	if ($f[-2] eq '.thumbs' || $f[-2] eq 'thumbs') {
		$is_thumb = 1;
	}
	if (!$app) {
		if ($f[-2] eq '.thumbs' || $f[-2] eq 'thumbs') {
			$app = $f[-3];
		}
		else {
			$app = $f[-2];
		}
	}
	my @asset = split /\./, $asset;
	my $assetual = $asset;
	$assetual =~ s/\.enc$//gi;
	my $ext = $asset[-1];
	if ($asset[-1] eq 'enc') {
		$ext = $asset[-2];
	}

	if ($type) {
		if ($type eq 'recording') {
			$type = 'rec';
		}
		elsif ($type eq 'image') {
			$type = 'photo';
		}
		elsif ($type eq 'audio') {
			$type = 'music';
		}
		# A destination needs a configured location. Concatenating an unset
		# setting through undef used to build '/<app>/' at the filesystem root,
		# which broke video thumbnails and non-thumb uploads alike.
		my $location = &subs::setting_grabber({ app => 'misc', setting => $type . '_location', device => $device });
		$destination = &subs::home($location . '/' . $app_path . '/') if defined $location && length $location;
	}


	unless ($destination) {
		$misc_settings = &subs::misc_setting_list() unless $misc_settings;
		my $location;
		if ($assetual =~ /\.mp3$|\.m4a$|\.flac$|\.aiff$|\.aif$|\.weba$|\.wav$|\.ogg$|\.oga$|\.opus$/i) {
			$location = &subs::folder_location('music_location', $misc_settings->{$device}->{'music_location'});
			$type = 'audio';
		}
		elsif ($assetual =~ /\.jpe?g$|\.xcf$|\.png$|\.webp$|\.heic$|\.heif$|\.bmp$|\.tiff?$|\.gif$/i) {
			$location = &subs::folder_location('photo_location', $misc_settings->{$device}->{'photo_location'});
			$type = 'image';
		}
		elsif ($assetual =~ /\.mov$|\.avi$|\.webm$|\.mp4$|\.mkv$|\.m4v$/i) {
			$location = &subs::folder_location('video_location', $misc_settings->{$device}->{'video_location'});
			$type = 'video';
		}
		elsif ($assetual =~ /\.pdf$/i) {
			$location = &subs::folder_location('document_location', $misc_settings->{$device}->{'document_location'});
			$type = 'document';
		}
		else {
			$location = &subs::folder_location('download_location', $misc_settings->{$device}->{'download_location'});
			$type = 'software';
		}
		$destination = &subs::home($location . '/' . $app_path . '/') if defined $location && length $location;
	}

	# No location anywhere: a thumbnail stays beside the file it describes, and
	# anything else lands in the person's Downloads folder. Neither can ever be
	# '/<app>' at the filesystem root.
	if (!$destination) {
		my @dir = split '/', $file;
		pop @dir;
		my $source_dir = join '/', @dir;
		$destination = $is_thumb && length $source_dir ? $source_dir : &subs::home('~/Downloads/' . $app_path . '/');
	}
	# The thumbnail step below adds '/.thumbs/', so a source folder that arrives
	# without a trailing slash must not produce a doubled one.
	if ($is_thumb == 1) {
		$destination =~ s{/+$}{};
		$destination = $destination . '/.thumbs/';
	}
	return ($destination,$asset,$type,$app);
}

# Put an arbitrary filesystem path into a shell command literally. Single
# quotes carry spaces, brackets, parentheses, ampersands and quotes, and the
# one character that cannot appear inside them is escaped the usual way.
sub shell_quote {
	my $s = shift // '';
	$s =~ s/'/'\\''/g;
	return "'" . $s . "'";
}

# A probe is a subprocess on a file a person chose; a wedged decoder or a
# network mount must not hold a request worker for ever. Eight seconds is far
# longer than a healthy ffprobe (tens of milliseconds) and short enough that a
# stuck one cannot outlast the worker's heartbeat.
my $probe_backtick = sub {
	my ($command, $timeout) = @_;
	$timeout = 8 unless defined $timeout && $timeout =~ /^\d+$/ && $timeout > 0;
	my $out = '';
	eval {
		local $SIG{ALRM} = sub { die "media probe timed out\n" };
		alarm $timeout;
		$out = `$command`;
		alarm 0;
	};
	alarm 0;
	return $out;
};

sub file_media_information {
	my $file_data = shift;
	my $file = shift || $file_data->{'f'};



	if ($file_data->{'type'} eq 'image') {
		my $command = 'ffprobe -v error -select_streams v:0 -show_entries stream=width,height -of csv=p=0 ' . &shell_quote($file);
		my $res = $probe_backtick->($command);
		chomp $res;
		my @res = split ',', $res;
		$file_data->{'info'} = { width => $res[0], height => $res[1] };
	}
	elsif ($file_data->{'type'} eq 'audio') {

		my $command = 'ffprobe -print_format json -show_entries stream=codec_name:format -select_streams a:0 -v quiet ' . &shell_quote($file);

		my $jres = $probe_backtick->($command);
		my $res = eval { return decode_json $jres } || {};
		my $format = $res->{'format'};
		if ($format->{'duration'}) {
			$file_data->{'info'} = $format;
		}
		else {
			my $command = 'ffprobe -v error -select_streams a:0 -show_entries stream=duration -of csv=p=0 ' . &shell_quote($file);
			my $res = $probe_backtick->($command);
			chomp $res;
			my @res = split ',', $res;
			my $duration = $res[0];
			$file_data->{'info'} = { duration => $duration };
		}
	}
	elsif ($file_data->{'type'} eq 'video') {
		my $command = 'ffprobe -print_format json -show_chapters -show_entries stream=height,width,duration,codec_name:format -select_streams v:0 -v quiet ' . &shell_quote($file);
		my $jres = $probe_backtick->($command);
		my $res = eval { return decode_json $jres } || {};
		my $format = $res->{'format'};
		my $streams = $res->{'streams'} || [];
		# A probe that answered nothing is a failed probe, not an empty file. The
		# old code assigned the undef format and then wrote chapters into it, which
		# autovivified { chapters => undef } and cached that as a real answer - the
		# Music card asks a video for a duration and a height, found neither, and hid
		# its thumbnail for the life of the cache. Leave info unset so the caller can
		# tell "not probed" from "probed and empty" and retry.
		if ((ref $format eq 'HASH' && scalar keys %{$format}) || scalar @{$streams}) {
			$file_data->{'info'} = ref $format eq 'HASH' ? $format : {};
			$file_data->{'info'}->{'chapters'} = $res->{'chapters'} if ref $res->{'chapters'} eq 'ARRAY';
			foreach my $d ( @{$streams} ) {
				foreach my $dr ( keys %{$d} ) {
					$file_data->{'info'}->{$dr} = $d->{$dr};
				}
			}
		}
	}
	return $file_data;
}

# Formats a phone WebView cannot show in an <img>. A TIFF or an XCF has to be
# flattened to a PNG for the details view; HEIC/HEIF are still unreliable across
# Android WebView versions, so they get the same treatment.
sub image_preview_needed {
	my ($file) = @_;
	return 0 unless defined $file && length $file;
	my $name = $file;
	$name =~ s/\.enc$//i;
	return $name =~ /\.(?:tiff?|xcf|heic|heif)$/i ? 1 : 0;
}

# Record a WebView-viewable preview for a picture the browser cannot render.
# The original stays the file that is downloaded; `preview` is what the details
# view draws. magick reads the first page/layer, applies the EXIF orientation and
# writes a PNG. No magick on the machine means no preview and no error.
sub file_preview_maker {
	my $data = shift;
	return $data unless ref $data eq 'HASH';
	my $file = $data->{'f'} || '';
	return $data unless &image_preview_needed($file);
	return $data if $data->{'preview'} && -e $data->{'preview'} && (-s $data->{'preview'}) > 0;
	return $data unless -e $file;
	(my $preview = $file) =~ s/\.[^.]+$//;
	$preview .= '.preview.png';
	my $size = $data->{'preview_size'} || '1920x1080>';
	my $made = 0;
	foreach my $bin (qw/magick convert/) {
		my $command = &shell_quote($bin)
			. ' ' . &shell_quote($file . '[0]')
			. ' -auto-orient -strip -resize ' . &shell_quote($size)
			. ' ' . &shell_quote($preview) . ' 2>/dev/null';
		system($command);
		if (-e $preview && (-s $preview) > 0) { $made = 1; last; }
	}
	if ($made) {
		$data->{'preview'} = $preview;
	}
	else {
		unlink $preview if -e $preview;
	}
	return $data;
}

# Where a video's poster frame is taken from. Ten milliseconds in is a fade or a
# black frame on most encodes, which is why so many posters came back blank; the
# frame people recognise is a little way in. The plain-file thumb path used this
# rule inline; the sealed path now shares it instead of always taking 00:00:00.010.
sub thumbnail_seek_position {
	my $duration = shift;
	$duration = 0 unless defined $duration && $duration =~ /^\d+(?:\.\d+)?$/;
	return '00:00:01.000' if $duration < 10;
	return '00:00:12.000' if $duration < 60;
	return '00:01:01.000' if $duration < 120;
	return '00:02:00.020';
}

# A cached Music file_information entry is only worth reusing when it carries the
# facts the cards draw. A failed ffprobe used to be cached as
# { chapters => undef, tags => {} }: truthy, so it was reused for ever, and every
# video card asked for a duration and a height it did not have and fell back to
# the generic icon. The callers treat an unusable entry as a miss and re-probe.
sub music_info_usable {
	my $info = shift;
	return 0 unless ref $info eq 'HASH';
	return 1 if defined $info->{'duration'} && length $info->{'duration'};
	return 1 if defined $info->{'height'} && length $info->{'height'};
	return 1 if defined $info->{'width'} && length $info->{'width'};
	return 1 if ref $info->{'tags'} eq 'HASH' && scalar keys %{$info->{'tags'}};
	return 0;
}

# The old whole-file transmitter is retired: it downloaded the track on the
# remote and started `play` at a guessed offset. Remote audio is now a live PCM
# stream driven by public/js/music.js over /manager/music/stream. An older page
# that still sends method=transmitter reaches this no-op instead of starting a
# download.
sub music_transmitter {
	return;
}

# A remembered music queue (see music_queue_remember in Music.pl) is replayed
# into a reopened window only when it still describes the same library: a peer's
# paths mean nothing on this machine. What a window may *list* is a different
# question - sealed and private tracks are filtered out of the queue by the
# window it is being replayed into (music_queue_file_visible), the same rule the
# folder walk applies, so a list assembled while unlocked still comes back in a
# locked window instead of being thrown away. Pure, so the rule is testable
# without a database.
sub music_queue_applies {
	my ($queue, $library) = @_;
	return 0 unless $queue && ref $queue eq 'HASH' && ref $queue->{'files'} eq 'ARRAY';
	return 0 unless scalar @{ $queue->{'files'} };
	$library = 'local' unless defined $library && length $library;
	return 0 unless ($queue->{'library'} || 'local') eq $library;
	return 1;
}

sub vacuum_tables {
	# The data an app leaves behind when its last appointment goes, and the bulk
	# Vacuum's clean-up. One list, so the automatic sweep and Configure's bulk
	# vacuum cannot drift apart. `appointments` is included: the automatic vacuum
	# runs after the last one was deleted.
	return qw/appointments tickets settings continent websites cache subcategory option model option_category mailbox websockets/;
}

# Delete everything an app left behind. The caller decides whether the app is
# safe to retire (the automatic vacuum refuses house apps and a `permanent`
# app; the bulk vacuum refuses the protected and built-in apps).
#
# Settings are named by (app, setting, subsetting, device) and the other synced
# rows by uuid; the records are written once at the end so a peer cannot hand
# any of them back on the next merge. The local tables (cache, tickets,
# websockets and the rest of $gb::forbidden) are not on the sync rail, so they
# need no tombstone.
sub vacuum_orphan_data {
	my $app = shift;
	my $options = shift || {};
	return 0 unless defined $app && length $app;
	# A name from the database or a checkbox is decoded to characters before it
	# is bound, so the bytes the row was stored with are the bytes we ask for.
	$app = &subs::text_chars($app);
	return 0 unless defined $app && length $app;
	my $timestamp = rightNow();
	my %local = map { $_ => 1 } @{ $gb::forbidden->{'tables'} || [] };
	# A bulk caller passes one arrayref for every app it cleans, so the peers are
	# updated once at the end instead of once per app.
	my $collector = ref $options->{'register_in'} eq 'ARRAY' ? $options->{'register_in'} : undef;
	&Websocket::send('server', {
		console => &Websocket::console_command('closeButton', &subs::html_name($app)),
		timestamp => $timestamp,
	});
	# Settings first, while their rows are still there to name. Only the key
	# columns are read: a setting's value can be megabytes (a cards draw, a logo)
	# and the vacuum never needs it. The rows are named from the same read that
	# proves they existed, then removed with one statement per app.
	my @records;
	my $settings = eval {
		&db_select('settings', ['app','setting','subsetting','device','server_time'], { app => $app })->hashes
	} || [];
	foreach my $s ( @{$settings} ) {
		next unless defined $s->{'setting'} && length $s->{'setting'};
		my %key = (
			app => $app,
			setting => &subs::text_chars($s->{'setting'}),
			device => &subs::text_chars($s->{'device'}),
		);
		$key{'subsetting'} = &subs::text_chars($s->{'subsetting'})
			if defined $s->{'subsetting'} && length $s->{'subsetting'};
		push @records, { table => 'settings', %key, server_time => $timestamp };
	}
	&db_query('delete from settings where app = ?', $app);
	foreach my $t ( &vacuum_tables() ) {
		next if $t eq 'settings';
		# A local table has no peer to tell; the delete is the whole job.
		if ($local{$t}) {
			&db_query('delete from ' . $t . ' where app = ?', $app);
			next;
		}
		my $rows = eval { &db_select($t, ['uuid','server_time'], { app => $app })->hashes } || [];
		foreach my $r ( @{$rows} ) {
			next unless defined $r->{'uuid'} && length $r->{'uuid'};
			push @records, {
				table => $t, app => $app, uuid => $r->{'uuid'},
				scope => 'single', server_time => $r->{'server_time'} || $timestamp,
			};
		}
		&db_query('delete from ' . $t . ' where app = ?', $app);
	}
	if ($collector) {
		push @{$collector}, @records;
	}
	else {
		&deletion_registration_many(\@records) if scalar @records;
	}
	return 1;
}

# The apps the house is made of. Their rows are the house rather than one use
# case that can end, and none is rebuilt by opening the app again: me carries
# name, warranty and budget_alarm, __president carries ws_pa and cache_folders,
# music and misc their own house settings. Shared by the automatic vacuum, the
# Vacuum button and Delete app, so all three refuse the same names.
my %house_apps = map { $_ => 1 } qw/me misc config camera warehouse mail app sale purchase store terminal security ime people notes handbook studio music clock alarm padlock folders market budget crypto customs __president/;

# Why this app may not be emptied or deleted, or '' when it may: 'house' for one
# of the house's own apps, 'permanent' for a card a person ticked Permanent,
# which asks for the app's settings to survive its last appointment. One answer
# for the automatic vacuum, the Vacuum button and Delete app.
sub app_removal_refusal {
	my $app = shift;
	return '' unless defined $app && length $app;
	return 'house' if $house_apps{$app};
	return 'permanent' if (&setting_grabber({ app => $app, setting => 'permanent' }) || '') eq 'checked';
	return '';
}

# The sentence a panel shows for that refusal. $action is the button the person
# pressed - 'vacuum' or 'delete' - so each panel refuses in its own words and
# every sentence stays whole for translation.
sub app_removal_refusal_text {
	my ($reason, $action) = @_;
	return '' unless defined $reason && length $reason;
	my $delete = (($action || '') eq 'delete');
	if ($reason eq 'house') {
		return $delete ? &ui('This is one of the house\'s own apps, so it cannot be deleted.')
			: &ui('This is one of the house\'s own apps, so it cannot be vacuumed.');
	}
	return $delete ? &ui('This app is marked Permanent. Turn Permanent off on its card first, then delete it.')
		: &ui('This app is marked Permanent, so its settings are kept. Turn Permanent off on its card first, then vacuum it.');
}

sub vacuum {
	my $app = shift;
	# A house app is never swept, and saying so costs no query.
	return if defined $app && $house_apps{$app};
	my $appts = eval { &db_query('select * from appointments where app=?',$app)->hashes } || [];
	# Only an app with nothing left is swept, and never one a person ticked
	# Permanent: those settings are not rebuilt by reopening it.
	return unless scalar @{$appts} == 0;
	return if &app_removal_refusal($app);
	&vacuum_orphan_data($app);
}

# The location types a device can point at a folder and archive to: one per
# <location>_location / <location>_archive setting pair, and one folder each
# under the archive root.
sub location_types {
	return qw/music download photo document video scan rec/;
}

# A folder setting names a place on ONE machine, so a reader may not use a path
# this platform cannot have. The class row is shared by machines that are not
# alike - a laptop and an Android tablet are both 'computer' - and a snapshot
# restored onto a desktop used to carry the tablet's /sdcard path, which then
# became "where photo saves here" and every capture failed. These helpers answer
# the question once: is this value a folder this machine can actually use, and
# if not, which conventional folder should the caller fall back to. A valid
# configured folder is returned untouched, so today's behaviour is kept.
our %folder_location_defaults = (
	photo    => '~/Pictures',
	video    => '~/Videos',
	rec      => '~/Recordings',
	music    => '~/Music',
	document => '~/Documents',
	scan     => '~/Documents',
	download => '~/Downloads',
);
our $folder_host_android;

# The location type a folder setting names ('photo_location' -> 'photo'), or ''
# when the setting is not one of the folder settings.
sub folder_location_setting {
	my ($setting) = @_;
	return '' unless defined $setting && length $setting;
	return $1 if $setting =~ /^(photo|video|rec|music|document|scan|download)_location$/;
	return '';
}

# The conventional folder a location falls back to when the configured one is
# not usable on this machine. Undef for a setting that names no folder.
sub folder_location_default {
	my ($setting) = @_;
	my $type = &folder_location_setting($setting);
	return undef unless length $type;
	return $folder_location_defaults{$type};
}

# An Android shared-store path. It means something on a phone or tablet and
# nothing on a desktop, so a desktop refuses it; the phone itself accepts it.
sub folder_location_foreign {
	my ($value) = @_;
	return 0 unless defined $value && length $value;
	return $value =~ m{^/(?:sdcard|storage/emulated|storage/self|mnt/sdcard|mnt/media_rw)(?:/|$)} ? 1 : 0;
}

# Whether this host is Android. The device class is not enough: a phone may be
# configured as 'computer', so ask the runtime itself, once per worker.
sub folder_host_is_android {
	return $folder_host_android if defined $folder_host_android;
	if ((-e '/system/bin/init') || $ENV{'ANDROID_ROOT'} || $ENV{'TERMUX_VERSION'}) {
		return $folder_host_android = 1;
	}
	my $uname = `uname -a 2>/dev/null`;
	$folder_host_android = (defined $uname && $uname =~ /Android/i) ? 1 : 0;
	return $folder_host_android;
}

# A folder is creatable when it already is a directory, or when the nearest
# existing ancestor is a writable directory - the parent can then be made. A
# path whose ancestor is a file, or an unwritable root, is not a folder this
# machine can write a capture into. Nothing is created here: a read may not
# leave a directory behind, and an unmounted drive is left to the reader's
# fallback rather than being mistaken for a local folder.
sub folder_location_creatable {
	my ($value) = @_;
	return 0 unless defined $value && length $value;
	my $probe = &subs::home($value);
	$probe =~ s{/+$}{};
	return 1 if $probe eq '' || $probe eq '.';
	my $guard = 0;
	while ($guard++ < 64) {
		return (-d $probe) ? 1 : 0 if -e $probe;
		my $parent = $probe;
		if ($parent =~ m{^(.*)/[^/]*$}s) {
			$parent = $1;
			$parent = '/' if $parent eq '' && $probe =~ m{^/};
		}
		else {
			$parent = '.';
		}
		if (-e $parent) {
			return (-d $parent && -w $parent) ? 1 : 0;
		}
		return 0 if $parent eq $probe;
		$probe = $parent;
	}
	return 0;
}

# Whether a folder setting's configured value is usable on this machine. An
# Android path on a desktop and a folder whose parent cannot be made are both
# unusable; a real configured folder (a mounted drive, a read-only archive) is
# kept exactly as it was.
sub folder_location_usable {
	my ($setting, $value) = @_;
	return 0 unless defined $value && length $value;
	# An Android shared-store path is right on a phone or tablet and wrong on a
	# desktop. Trust the platform, not a writability probe: the shared store can
	# be permission-gated in ways a desktop test would misread.
	return &folder_host_is_android() ? 1 : 0 if &folder_location_foreign($value);
	return &folder_location_creatable($value) ? 1 : 0;
}

# The folder a reader should use: the configured value when this machine can use
# it, otherwise the conventional local folder. A blank value stays blank, so a
# caller that names its own fallback keeps doing so.
sub folder_location {
	my ($setting, $value) = @_;
	return $value unless defined $value && length $value;
	return $value unless length &folder_location_setting($setting);
	return $value if &folder_location_usable($setting, $value);
	return &folder_location_default($setting);
}

sub archive_folder_name {
	my $location = shift;
	my $name = $archive_folder_names{$location};
	return (defined $name && length $name) ? $name : $location;
}

# The folder an archive keeps a location's files in. A drive filled before the
# readable names keeps its lower-case folder rather than growing a second one
# beside it; an empty or new drive gets the readable name.
sub archive_location_folder {
	my ($root, $location) = @_;
	$root =~ s{/+$}{};
	my $name = &archive_folder_name($location);
	my $folder = $root . '/' . $name;
	my $legacy = $root . '/' . $location;
	return $legacy if ($name ne $location && -d $legacy && !-d $folder);
	return $folder;
}

# This machine as an archive row, when it owns a drive. remote_machines holds
# the other machines only, and every archive lookup asks peers, so the one
# machine that cannot name its own drive is the machine holding it. The row
# carries the fields a peer advertises, so callers resolve the drive with the
# same path they already use and only fetch locally when `self` is set.
sub archive_self_machine {
	my $root = &archive_root();
	return undef unless $root;
	return {
		self => 1,
		uuid => 'self',
		signatorial => &subs::signatorial_designer(),
		hostname => scalar eval { &subs::machine_name() },
		connection => 'active',
		archive_dir => $root,
		archive => { dir => $root }
	};
}

# The machines an archive question may ask: every peer, plus this machine when
# it owns a drive. A caller that would relay must check `self` first; this list
# only makes the drive resolvable.
sub archive_machines {
	my $machines = eval { &subs::remote_machine_lister({ self => 'no' }) } || [];
	my @all = @{$machines};
	my $self = &archive_self_machine();
	push @all, $self if ($self && !grep { $_->{'self'} } @all);
	return \@all;
}

# The machines that advertise an archive drive, once each however many rows or
# mirrors name them.
sub archive_machine_candidates {
	my $machines = shift || [];
	my %seen;
	return grep {
		my $rm = $_;
		(ref $rm eq 'HASH')
			&& defined $rm->{'archive_dir'} && length $rm->{'archive_dir'} && lc($rm->{'archive_dir'}) ne 'null'
			&& defined $rm->{'uuid'} && length $rm->{'uuid'}
			&& !$seen{$rm->{'uuid'}}++
	} @{$machines};
}

# The machine a location archives to. A configured <location>_archive wins by
# its signatorial (or uuid). When nothing is chosen and the house has exactly
# one machine with an archive drive, that machine is used - a single drive is
# not a guess. More than one candidate is a real choice, so it stays refused
# until a person picks one rather than let listing order decide.
# In list context it also says why there is no machine, for the refusal text.
sub archive_machine_for {
	my ($location, $settings, $machines) = @_;
	$settings ||= {};
	$machines ||= [];
	my %by_id;
	foreach my $rm ( @{$machines} ) {
		next unless ref $rm eq 'HASH';
		foreach my $id ( $rm->{'signatorial'}, $rm->{'uuid'} ) {
			next unless defined $id && length $id && $id ne 'null';
			$by_id{$id} = $rm;
		}
	}
	my $chosen = $settings->{$location . '_archive'};
	if (defined $chosen && length $chosen && $chosen ne 'null') {
		my $rm = $by_id{$chosen};
		return wantarray ? ($rm, $rm ? undef : 'its archive machine is not known on this machine') : $rm;
	}
	my @candidates = &archive_machine_candidates($machines);
	if (scalar @candidates == 1) {
		return wantarray ? ($candidates[0], undef) : $candidates[0];
	}
	my $why = scalar @candidates
		? 'several machines have an archive drive; choose one in Configure'
		: 'its location has no archive machine';
	return wantarray ? (undef, $why) : undef;
}

# The house's archive machine when the choice is not tied to one location:
# the only candidate, or the first location's explicit choice when several
# drives exist. Undef when the house has no archive at all.
sub archive_house_machine {
	my ($machines, $settings) = @_;
	$machines ||= &archive_machines();
	$settings ||= {};
	my @candidates = &archive_machine_candidates($machines);
	return $candidates[0] if scalar @candidates == 1;
	foreach my $location ( &location_types() ) {
		my $chosen = $settings->{$location . '_archive'};
		next unless (defined $chosen && length $chosen);
		foreach my $rm ( @{$machines} ) {
			next unless ref $rm eq 'HASH';
			foreach my $id ( $rm->{'signatorial'}, $rm->{'uuid'} ) {
				return $rm if (defined $id && length $id && $id eq $chosen);
			}
		}
	}
	return $candidates[0] if scalar @candidates;
	return undef;
}

# Which location folder a path sits in, longest match wins. A directory of a
# location and anything under it match; the base returned is the tidied
# folder, so a caller can cut a relative path out of it.
sub archive_location_for {
	my ($path, $settings) = @_;
	$settings ||= {};
	return unless (defined $path && length $path);
	my ($match, $base);
	foreach my $location ( &location_types() ) {
		my $b = $settings->{$location . '_location'};
		next unless (defined $b && length $b);
		$b = &home($b);
		$b =~ s{/+$}{};
		next unless ($path eq $b || $path =~ m{^\Q$b\E/});
		if (!defined $base || length($b) > length($base)) {
			$match = $location;
			$base = $b;
		}
	}
	return wantarray ? ($match, $base) : $match;
}

# Whether an archive root is really the card this controller adopted. A
# controller's archive is its SD card; when the card is out, the automount
# mountpoint is an empty directory on the eMMC, and a plain -d would let a
# read, a write or a merge land there. The device number tells the card from
# the directory that stands in for it. A computer or server has no such rule:
# its archive may be a folder on its own disk.
#
# archive_dev/root_dev are test seams: a caller that already has the numbers
# (the sync hold does, to keep its rules testable without a card) passes them
# instead of making stat() probe a real mount.
sub archive_card_mounted {
	my ($root, $data) = @_;
	$data ||= {};
	my $device = defined $data->{'device'} ? $data->{'device'} : &device_setter();
	return 1 unless defined $device && $device eq 'controller';
	return 0 unless defined $root && length $root && -d $root;
	my @dir = defined $data->{'archive_dev'} ? ($data->{'archive_dev'}) : stat($root);
	my @base = defined $data->{'root_dev'} ? ($data->{'root_dev'}) : stat('/');
	return (@dir && @base && $dir[0] != $base[0]) ? 1 : 0;
}

# The archive root of this machine. A controller's card is its own config.json
# value - the card the first boot adopted - and the root only counts while that
# card is mounted. The configure panel's pick is a misc setting and may name
# another machine's drive, so a controller does not use it. Every other device
# keeps the panel's pick first, then config.json. Tidied: ~ resolved, no
# trailing slash. Undef when this machine is not an archive, or when a
# controller's card is not mounted.
sub archive_root {
	my $device = &device_setter();
	my $dir;
	if (defined $device && $device eq 'controller') {
		my $cfg = eval { &config_reader() } || {};
		$dir = $cfg->{'archive_dir'} // '';
	}
	else {
		# the panel's pick wants the settings table, which the very first boot may
		# not have open yet; config.json is the fallback either way
		$dir = eval { return &setting_grabber({ app => 'misc', setting => 'archive_dir' }) };
		$dir = $config->{'archive_dir'} unless (defined $dir && length $dir && lc($dir) ne 'null');
	}
	return undef unless (defined $dir && length $dir);
	my $root = &home($dir);
	$root =~ s{/+$}{};
	return undef if (defined $device && $device eq 'controller') && !&archive_card_mounted($root, { device => $device });
	return $root;
}

# Where an item lands inside an archive: <root>/<location folder>/<path inside
# the location folder>. The location has to be one we know, and the relative path
# cannot climb out of it, since the sending machine chooses both. `folder` is
# the location's folder, `parent` the folder the item's own file goes in.
sub archive_destination {
	my $data = shift;
	my $location = $data->{'location'};
	return { error => 'unknown location' } unless grep { $_ eq $location } &location_types();
	my $root = $data->{'root'} || &archive_root();
	return { error => 'no archive_dir on this machine' } unless $root;
	# the root is usually a mounted drive, so a drive that has not come up has
	# to fail the transfer rather than have its folders invented on the disk
	# below it
	return { error => 'archive root is not there' } unless -d $root;
	return { error => 'the archive card is not mounted' }
		unless &archive_card_mounted($root);
	my $relative = defined $data->{'path'} ? $data->{'path'} : '';
	$relative =~ s{\\}{/}g;
	my @parts;
	foreach my $part (split m{/+}, $relative) {
		next if $part eq '' || $part eq '.';
		# .. resolves against what came before it, and cannot climb above the
		# location folder because there is nothing above it to pop
		if ($part eq '..') { pop @parts; next; }
		push @parts, $part;
	}
	my $inside = join '/', @parts;
	my $folder = &archive_location_folder($root, $location);
	my @upper = @parts;
	pop @upper if scalar @upper;
	return {
		root => $root,
		location => $location,
		folder => $folder,
		parent => $folder . (scalar @upper ? '/' . join('/', @upper) : ''),
		relative => $inside,
		path => $folder . (length $inside ? '/' . $inside : '')
	};
}

# A selected path's archive plan. The location whose folder holds the path,
# the machine that location archives to, and where the item lands inside the
# archive. The longest matching location folder wins, so a scans folder inside
# documents resolves to scans; a tie, which is two names for one folder, goes
# to the earlier location type, so document beats scan. A path under no
# location is refused by name rather than guessed at; a location with no chosen
# machine uses the house's only archive drive, or is refused when the choice is
# genuinely ambiguous. Every path appears once however many selections repeat
# it.
sub archive_plan {
	my $data = shift;
	my $items = $data->{'items'} || [];
	my $settings = $data->{'settings'} || {};
	my $machines = $data->{'machines'} || [];
	# per-job choice, never the default: the original is removed only after the
	# archive machine has verified the copy
	my $delete_after = $data->{'delete_after'} ? 1 : 0;
	# the folders to match against, longest first; within one length the
	# location type order decides, so a tie is not hash order
	my @roots;
	my $order = 0;
	foreach my $location ( &location_types() ) {
		$order++;
		my $base = $settings->{$location . '_location'};
		next unless (defined $base && length $base);
		$base = &home($base);
		$base =~ s{/+$}{};
		push @roots, { location => $location, base => $base, order => $order };
	}
	@roots = sort { length($b->{'base'}) <=> length($a->{'base'}) || $a->{'order'} <=> $b->{'order'} } @roots;

	my (@jobs, @refused, %seen);
	foreach my $item ( @{$items} ) {
		my $path = $item->{'path'};
		next unless (defined $path && length $path);
		$path = &home($path);
		$path =~ s{/+$}{};
		next if $seen{$path}++;
		my $match;
		foreach my $root ( @roots ) {
			next unless ($path eq $root->{'base'} || $path =~ m{^\Q$root->{'base'}\E/});
			$match = $root;
			last;
		}
		unless ($match) {
			push @refused, { path => $path, reason => 'no location folder holds it' };
			next;
		}
		my ($rm, $why) = &archive_machine_for($match->{'location'}, $settings, $machines);
		unless ($rm) {
			push @refused, { path => $path, location => $match->{'location'}, reason => $why || 'its location has no archive machine' };
			next;
		}
		# the item may be the location folder itself, which lands at its top
		my $relative = ($path eq $match->{'base'}) ? '' : substr($path, length($match->{'base'}) + 1);
		push @jobs, {
			path => $path,
			location => $match->{'location'},
			relative => $relative,
			folder => (($item->{'type'} || '') eq 'folder' || -d $path) ? 1 : 0,
			delete_after => $delete_after,
			remote_uuid => ($rm->{'self'} ? '' : $rm->{'uuid'}),
			remote_hostname => $rm->{'hostname'},
			local => ($rm->{'self'} ? 1 : 0)
		};
	}
	return { jobs => \@jobs, refused => \@refused };
}

# ---- the IDE's VFS seam (job 00001195) -------------------------------------
#
# Off by default. Set $subs::VFS_MIGRATION_ENABLED (or the misc setting
# vfs_migration_enabled) and install a phase-3 VfsClient backend hash in
# $subs::VFS_MIGRATION_BACKEND with read_file/write_file coderefs and the
# IDE's text read/save ride the VFS seam; while off, or when the backend
# misses or fails, the IDE falls back to its confined local Perl read/write.

sub ide_vfs_client {
	my $vfs_on = $subs::VFS_MIGRATION_ENABLED;
	$vfs_on = eval { &subs::setting_grabber({ app => 'misc', setting => 'vfs_migration_enabled' }) } || 0 unless defined $vfs_on;
	my $vfs_client = ref($subs::VFS_MIGRATION_BACKEND) eq 'HASH' ? $subs::VFS_MIGRATION_BACKEND : undef;
	return ($vfs_on && $vfs_client ? 1 : 0, $vfs_client);
}

# The IDE's text read through the seam: returns the file text, or undef when
# the seam is off, has no read_file backend, or the backend refuses/fails, so
# the caller keeps its confined local read fallback.
sub ide_file_vfs_read($file) {
	return undef unless defined $file && length $file;
	my ($vfs_on, $vfs_client) = &ide_vfs_client();
	return undef unless $vfs_on && $vfs_client && ref($vfs_client->{'read_file'}) eq 'CODE';
	my $content = eval { $vfs_client->{'read_file'}->({ path => $file, app => 'ide', kind => 'text' }) };
	return undef if $@ || !defined $content || ref $content;
	return $content;
}

# The IDE's text save through the seam: returns 1 when the backend stored the
# file; 0 when the seam is off/failed so the caller keeps its O_NOFOLLOW
# local Perl write fallback.
sub ide_file_vfs_write($file, $content) {
	return 0 unless defined $file && length $file;
	my ($vfs_on, $vfs_client) = &ide_vfs_client();
	return 0 unless $vfs_on && $vfs_client && ref($vfs_client->{'write_file'}) eq 'CODE';
	$content = '' unless defined $content;
	my $wrote = eval { $vfs_client->{'write_file'}->({ path => $file, app => 'ide', kind => 'text', content => $content }) };
	return (!$@ && $wrote) ? 1 : 0;
}

1;
