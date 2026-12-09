package Manager;

# manager_folders2: route actions moved out of Manager.pl, one sub per route so a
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

our ($APP, $ws_live_window, $encoder, $decoder, $tuuid, $thread_uuid, $universal_splitter, $database, $sql, $remote_input_clipboard, $config_file, $config, $logfile, $log, $environment, $random_caching_string, $duty_file, $main_process, $device, $user_agent, %time_machine_guide_cache, @media_unlock_apps, %help_search_tables, %media_type_for_ext, %file_relay_down, @appointments, @results, %market_payment_family, @manager_bundle_files, $manager_bundle_cache, $js_minifier, %app_release_sha, %folders_desk_not_app, $jg_body, $remote_input_geometry_at, $remote_input_geometry_cache, %remote_input_ua, %remote_input_ws, %remote_input_rm, %remote_input_ws_failed, $public_ip_memo, $coding_protocols, $coding_protocols_mtime, $app_schema_done, $fingerprint_checked_at, $fingerprint_ok, %padlock_time_memo, %credential_browser_app, %app_gate_shadow_seen, $ws_server, %mailws_untrusted_rate);

# Bring something that lives in an archive back to this machine. The path as it
# is on the other machine is enough: that machine says which location it is and
# where it sits inside it, and this one puts it back where it came from. One
# item per request, folder or file, so a series or an album comes home whole.
# POST /manager/folders/archive/fetch
sub action_30356 {
	my $c = shift;
	my $remote_uuid = $c->param('remote_uuid');
	my $path = $c->param('path');
	unless ($remote_uuid && defined $path && length $path) {
		$c->render(json => { status => 'error', error => 'a path and the machine holding it are needed' });
		return;
	}
	my $located = &subs::archive_remote_locate({ remote_uuid => $remote_uuid, path => $path });
	if ($located->{'error'}) {
		$c->render(json => { status => 'error', error => $located->{'error' } });
		return;
	}
	my $into = &subs::archive_local_destination({ location => $located->{'location'}, relative => $located->{'relative'} });
	if ($into->{'error'}) {
		$c->render(json => { status => 'error', error => $into->{'error'} });
		return;
	}
	my $id = &subs::minion_grabber()->enqueue(archive_fetch_home => [ {
		remote_uuid => $remote_uuid,
		location => $located->{'location'},
		relative => $located->{'relative'},
		folder => $located->{'folder_path'},
		archive_path => $path
	} ] => { retries => 2 });
	$c->render(json => {
		status => 'ok',
		id => $id,
		location => $located->{'location'},
		relative => $located->{'relative'},
		to => $into->{'path'}
	});
}

# The queue as the folders app shows it: every archive job this machine holds,
# newest first, with the note the worker last wrote on it, and the locations
# this device archives so the panel can offer a rescan for one.
# GET /manager/folders/archive
sub action_30392 {
	my $c = shift;
	my $list = &subs::minion_grabber()->backend->list_jobs(0, 200, { tasks => ['archive_transfer', 'archive_manifest_rescan', 'archive_fetch_home', 'cloud_sync'] })->{'jobs'} || [];
	my @jobs;
	foreach my $job ( @{$list} ) {
		my $item = ($job->{'args'} || [])->[0] || {};
		my $result = $job->{'result'} || {};
		my $notes = $job->{'notes'} || {};
		my $archive = $notes->{'archive'};
		my $fallback = $job->{'state'} eq 'inactive' ? 'queued'
			: $job->{'state'} eq 'active' ? 'copying'
			: $job->{'state'};
		$archive ||= { state => $fallback };
		push @jobs, {
			id => $job->{'id'},
			task => $job->{'task'},
			state => $job->{'state'},
			attempts => $job->{'attempts'},
			retries => $job->{'retries'},
			created => $job->{'created'},
			finished => $job->{'finished'},
			item => $item,
			progress => $notes->{'progress'},
			archive => $archive,
			resumable => ($result->{'cancelled'} ? 0 : ($archive->{'resumable'} ? 1 : 0)),
			cancelled => ($result->{'cancelled'} ? 1 : 0),
			sent => $result->{'sent'},
			skipped => $result->{'skipped'},
			bytes => $result->{'bytes'},
			files => $result->{'files'},
			resumed => $result->{'resumed'},
			deleted => $result->{'deleted'},
			rows => $result->{'rows'},
			errors => $result->{'errors'}
		};
	}
	my $misc = &Manager::misc_setting_list();
	my $device = &subs::device_setter();
	my $machines = &subs::archive_machines();
	my @locations;
	foreach my $location ( &subs::location_types() ) {
		my $where = $misc->{$device}->{$location . '_location'};
		my $rm = &subs::archive_machine_for($location, $misc->{$device} || {}, $machines);
		next unless ($where && $rm);
		push @locations, {
			location => $location,
			where => $where,
			remote_uuid => ($rm->{'self'} ? '' : ($rm->{'uuid'} || '')),
			remote_hostname => $rm->{'hostname'} || ''
		};
	}
	$c->render(json => { status => 'ok', jobs => \@jobs, locations => \@locations });
}

# Where a finished transfer puts what it delivered: one line for the whole job,
# because the listing underneath is only rewritten when the journal piles up.
# POST /manager/folders/archive/manifest/append
sub action_30436 {
	my $c = shift;
	unless (&archive_peer_allowed($c)) {
		$c->render(json => { status => 'error', error => 'not allowed' });
		return;
	}
	my $location = $c->param('location');
	my $rows = eval { return decode_json $c->param('rows') } || [];
	my $appended = &subs::archive_manifest_append({ location => $location, rows => $rows });
	if ($appended->{'error'}) {
		$c->render(json => { status => 'error', error => $appended->{'error'} });
		return;
	}
	# the batch has a moment more of work (the listing line just landed), and
	# the watch must not mistake the files it wrote for an external change
	&subs::archive_receive_note({ location => $location });
	$log->info('archive: manifest for ' . ($location || '(nothing)') . ' +' . ($appended->{'rows'} || 0) . ' row(s)' . ($appended->{'compacted'} ? ', compacted' : ''));
	$c->render(json => { status => 'ok', rows => $appended->{'rows'} || 0, compacted => $appended->{'compacted'} ? 1 : 0 });
}

# What an archive holds for a location: relative paths, sizes, times and the
# media facts, so a library can be built from one small request instead of a
# walk over the tunnel.
# POST /manager/folders/archive/manifest
sub action_30474 {
	my $c = shift;
	unless (&archive_peer_allowed($c)) {
		$c->render(json => { status => 'error', error => 'not allowed' });
		return;
	}
	if ($c->param('remote_uuid') && $c->param('remoted') ne 'yes') {
		my $result = &Manager::remote_relay_request($c);
		if (length $result) {
			$c->res->headers->content_type('application/json');
			$c->render(text => $result);
			return;
		}
	}
	my $location = $c->param('location');
	my $dest = &subs::archive_destination({ location => $location, path => '' });
	if ($dest->{'error'}) {
		$c->render(json => { status => 'error', error => $dest->{'error'} });
		return;
	}
	# A caller that already holds a copy sends its digest and the manifest part;
	# the poll answers with nothing, with the rows, or with a queued rescan when
	# the drive no longer matches its listing.
	my $known = $c->param('digest');
	my $known_manifest = $c->param('manifest_digest');
	$c->render(json => &subs::archive_manifest_poll({
		location => $location,
		folder => $dest->{'folder'},
		digest => $known,
		manifest_digest => $known_manifest
	}));
}

# Read an archive location again from the drive, as a job, because it opens
# every file it finds.
# POST /manager/folders/archive/manifest/rescan
sub action_30505 {
	my $c = shift;
	unless (&archive_peer_allowed($c)) {
		$c->render(json => { status => 'error', error => 'not allowed' });
		return;
	}
	if ($c->param('remote_uuid') && $c->param('remoted') ne 'yes') {
		my $result = &Manager::remote_relay_request($c);
		if (length $result) {
			$c->res->headers->content_type('application/json');
			$c->render(text => $result);
			return;
		}
	}
	my $location = $c->param('location');
	my $dest = &subs::archive_destination({ location => $location, path => '' });
	if ($dest->{'error'}) {
		$c->render(json => { status => 'error', error => $dest->{'error'} });
		return;
	}
	my $id = &subs::minion_grabber()->enqueue(archive_manifest_rescan => [ { location => $location } ] => { retries => 1 });
	$c->render(json => { status => 'ok', id => $id, location => $location });
}

# The archive root's per-location folders, made and checked on demand, so the
# folders app can show what an archive holds.
# GET /manager/folders/archive/dirs
sub action_30530 {
	my $c = shift;
	$c->render(json => &subs::archive_scaffolder());
}

# An archive machine answering for its own root. A sending machine asks first
# whether the item is already there, so a second pass over a folder costs one
# small request per file instead of the file itself.
# POST /manager/folders/archive/probe
sub action_30537 {
	my $c = shift;
	unless (&archive_peer_allowed($c)) {
		$c->render(json => { status => 'error', error => 'not allowed' });
		return;
	}
	my $dest = &subs::archive_destination({ location => $c->param('location'), path => $c->param('path') });
	if ($dest->{'error'}) {
		$c->render(json => { status => 'error', error => $dest->{'error'} });
		return;
	}
	my $exists = -e $dest->{'path'} ? 1 : 0;
	my @stat = $exists ? stat($dest->{'path'}) : ();
	my $partial = &subs::archive_partial_state({ path => $dest->{'path'} });
	$c->render(json => {
		status => 'ok',
		path => $dest->{'path'},
		exists => $exists,
		# so the sender can skip a file it has already delivered unchanged
		size => $exists ? -s $dest->{'path'} : undef,
		mtime => $exists ? $stat[9] : undef,
		# a partial is not a finished file; it is offered so the sender can
		# resume from it, never mistaken for the destination
		partial => $partial,
		# removing an original needs more than size and time, so the sender
		# asks for this only when the job carries delete_after
		sha256 => ($c->param('checksum') && $exists) ? &subs::archive_file_digest($dest->{'path'}) : undef
	});
}

# The upload half of archiving: the item is posted here and lands in
# <archive root>/<location>/<path>, so transfers ride the same tunnel and
# session as every other manager to manager request instead of rsync.
# POST /manager/folders/archive/receive
sub action_30562 {
	my $c = shift;
	unless (&archive_peer_allowed($c)) {
		$c->render(json => { status => 'error', error => 'not allowed' });
		return;
	}
	my @uploads = @{$c->req->uploads};
	my $upload = $uploads[0];
	unless ($upload) {
		$c->render(json => { status => 'error', error => 'no file in the request' });
		return;
	}
	my $dest = &subs::archive_destination({ location => $c->param('location'), path => $c->param('path') });
	if ($dest->{'error'}) {
		$c->render(json => { status => 'error', error => $dest->{'error'} });
		return;
	}
	# a push is writing this location; the filesystem watch waits for the batch
	# to finish and the listing line to land before it checks the drive
	&subs::archive_receive_note({ location => $c->param('location') });
	Mojo::File->new($dest->{'parent'})->make_path;
	my $mtime = $c->param('mtime');
	my $offset = $c->param('offset');
	my $total = $c->param('total');
	my $source = $c->param('source');
	# The bytes land in <destination>.part with a sidecar naming the source, and
	# only the final piece renames it onto the destination. A half-written file
	# therefore never looks finished to the probe or to a delete-original check,
	# and the next attempt can continue from it instead of starting over.
	my $part = &subs::archive_partial_path($dest->{'path'});
	my $meta_path = &subs::archive_partial_meta_path($dest->{'path'});
	my $chunked = (defined $offset && $offset =~ /^\d+$/ && defined $total && $total =~ /^\d+$/) ? 1 : 0;
	my $written = 0;
	if ($chunked) {
		# A part is a file asset when Mojo spooled it to disk, and a memory
		# asset when it stayed small (or when the peer signature read the body
		# first). Its path is undef for memory, so ask the asset for bytes.
		my $asset = eval { $upload->asset };
		my $asset_size = ($asset && defined $asset->size) ? $asset->size : undef;
		unless ($asset && defined $asset_size) {
			$c->render(json => { status => 'error', error => 'the upload has no file' });
			return;
		}
		my $resumed = 0;
		if ($offset > 0) {
			# resuming is only allowed onto a partial that recorded the same
			# source and the same total; the sender verified the prefix hash
			unless (-e $part) {
				$c->render(json => { status => 'error', error => 'there is no partial copy to resume', path => $dest->{'path'} });
				return;
			}
			my $have = -s $part;
			$have = 0 unless defined $have;
			if ($have < $offset) {
				$c->render(json => { status => 'error', error => 'the partial is shorter than the resume offset', path => $dest->{'path'}, size => $have });
				return;
			}
			my $meta = {};
			$meta = eval { return decode_json scalar read_file($meta_path) } || {} if ($meta_path && -e $meta_path);
			$meta = {} unless ref $meta eq 'HASH';
			if (defined $meta->{'total'} && $meta->{'total'} != $total) {
				$c->render(json => { status => 'error', error => 'the partial belongs to a different source', path => $dest->{'path'} });
				return;
			}
			if (defined $meta->{'source'} && length $meta->{'source'}
				&& defined $source && length $source && $meta->{'source'} ne $source) {
				$c->render(json => { status => 'error', error => 'the partial belongs to another source', path => $dest->{'path'} });
				return;
			}
			$resumed = 1;
		}
		my $mode = ($offset > 0) ? '+<' : '>';
		my $out;
		unless (open($out, $mode, $part)) {
			$c->render(json => { status => 'error', error => "cannot open $part: $!", path => $dest->{'path'} });
			return;
		}
		binmode $out;
		seek($out, $offset, 0) if $offset > 0;
		my $pos = 0;
		while (my $buf = $asset->get_chunk($pos, 1024 * 1024)) {
			print $out $buf;
			$written += length $buf;
			$pos += length $buf;
		}
		close $out;
		if (defined $asset_size && $written != $asset_size) {
			$c->render(json => { status => 'error', error => "chunk wrote $written of $asset_size bytes", path => $dest->{'path'} });
			return;
		}
		if ($offset == 0) {
			&subs::archive_partial_meta_write($dest->{'path'}, {
				source => (defined $source && length $source ? $source : undef),
				total => 0 + $total,
				mtime => (defined $mtime && $mtime =~ /^\d+$/ ? 0 + $mtime : undef),
				started => &subs::rightNow()
			});
		}
		if ($c->param('final') && ($offset + $written) != $total) {
			$c->render(json => { status => 'error', error => 'the file is incomplete', path => $dest->{'path'}, size => -s $part });
			return;
		}
		my $size = -s $part;
		$size = 0 unless defined $size;
		my $sha;
		if ($c->param('final')) {
			if ($size != $total) {
				$c->render(json => { status => 'error', error => 'the file is incomplete', path => $dest->{'path'}, size => $size });
				return;
			}
			$sha = &subs::archive_file_digest($part);
			unless (defined $sha && rename($part, $dest->{'path'})) {
				$c->render(json => { status => 'error', error => 'the verified copy could not be moved into place', path => $dest->{'path'} });
				return;
			}
			unlink $meta_path if ($meta_path && -e $meta_path);
			utime $mtime, $mtime, $dest->{'path'} if ($mtime && $mtime =~ /^\d+$/);
			$log->info('archive: received ' . $dest->{'path'} . ' (' . $size . ' bytes)') if $log;
		}
		$c->render(json => {
			status => 'ok',
			path => $dest->{'path'},
			size => $size,
			offset => 0 + $offset,
			received => $written,
			resumed => $resumed,
			sha256 => $sha,
			final => $c->param('final') ? 1 : 0
		});
		return;
	}
	eval { $upload->move_to($part) };
	if ($@) {
		$c->render(json => { status => 'error', error => "$@", path => $dest->{'path'} });
		return;
	}
	$written = -s $part;
	$written = 0 unless defined $written;
	my $sha = &subs::archive_file_digest($part);
	unless (defined $sha && rename($part, $dest->{'path'})) {
		$c->render(json => { status => 'error', error => 'the verified copy could not be moved into place', path => $dest->{'path'} });
		return;
	}
	unlink $meta_path if ($meta_path && -e $meta_path);
	# keep the source's time, so the next pass over the same folder can tell an
	# unchanged file from a changed one by size and time instead of by the file
	utime $mtime, $mtime, $dest->{'path'} if ($mtime && $mtime =~ /^\d+$/);
	$log->info('archive: received ' . $dest->{'path'} . ' (' . $written . ' bytes)') if $log;
	$c->render(json => { status => 'ok', path => $dest->{'path'}, size => $written, sha256 => $sha });
}

# A peer whose archive listing changed tells us to refresh our copy. The peer is
# already verified by the time this runs; its row names the uuid the local copy
# was stored under. A peer with no copy here has nothing to spoil.
# POST /manager/folders/archive/changed
sub action_30580 {
	my $c = shift;
	unless (&archive_peer_allowed($c)) {
		$c->render(json => { status => 'error', error => 'not allowed' });
		return;
	}
	my $location = $c->param('location');
	my $rm = &peer_row_for_request($c);
	my $remote_uuid = $rm ? ($rm->{'uuid'} || '') : '';
	if (!defined $location || !length $location || !length $remote_uuid) {
		$c->render(json => { status => 'ok', changed => 0 });
		return;
	}
	my $local = &subs::archive_manifest_local_read({ remote_uuid => $remote_uuid, location => $location });
	unless ($local) {
		$c->render(json => { status => 'ok', changed => 0 });
		return;
	}
	# a second note before the refresh has run does not queue a second job
	my $already_stale = (($local->{'checked'} || 0) <= 1);
	&subs::archive_manifest_local_stale({ remote_uuid => $remote_uuid, location => $location });
	my $queued = 0;
	unless ($already_stale) {
		$queued = &subs::archive_manifest_refresh_force({ remote_uuid => $remote_uuid, location => $location }, $local);
	}
	$c->render(json => { status => 'ok', changed => 1, queued => $queued });
}

# Throw away a partial copy, at the sender's request after a cancel. The
# original never leaves its machine; only <destination>.part and its sidecar go.
# A partial that records another source is refused rather than deleted, so a
# cancel for one job cannot remove another job's work.
# POST /manager/folders/archive/discard
sub action_30660 {
	my $c = shift;
	unless (&archive_peer_allowed($c)) {
		$c->render(json => { status => 'error', error => 'not allowed' });
		return;
	}
	my $dest = &subs::archive_destination({ location => $c->param('location'), path => $c->param('path') });
	if ($dest->{'error'}) {
		$c->render(json => { status => 'error', error => $dest->{'error'} });
		return;
	}
	my $state = &subs::archive_partial_state({ path => $dest->{'path'} });
	my $source = $c->param('source');
	if ($state->{'exists'} && defined $source && length $source
		&& defined $state->{'source'} && length $state->{'source'} && $state->{'source'} ne $source) {
		$c->render(json => { status => 'error', error => 'the partial belongs to another source', path => $dest->{'path'} });
		return;
	}
	my $removed = &subs::archive_partial_discard($dest->{'path'});
	$log->info('archive: discarded the partial copy of ' . $dest->{'path'}) if $log;
	$c->render(json => { status => 'ok', path => $dest->{'path'}, removed => $removed->{'removed'} });
}

# POST /manager/folders/file/open
sub action_30651 {
	my $c = shift;

	my $folders = eval { return decode_json $c->param('folders') } || {};
	my $type = $folders->{'type'};
	my $path = $folders->{'path'};
	my ($raw_files,$files) = [];
	my $app;
	# the same padlock this window holds for its own listing
	my $unlocked = media_unlock_open($c, 'folders') ? 1 : 0;

	if ($type eq 'image') {
		$app = 'gallery';
	} elsif ($type eq 'audio') {
		$app = 'music';
	} elsif ($type eq 'video') {
		$app = 'music';
	} elsif ($type eq 'office' || $type eq 'pdf') {
		$app = 'office';
	} elsif ($type eq 'document' || $type eq 'subtitles') {
		$app = 'ide';
	}
	# What the app is handed: the clicked file first, then its siblings of the
	# same kind from the same folder. A gallery and a player are a set, not one
	# file - opening a photo should offer the rest of the photos beside it, the
	# way a desktop viewer does; opening a track should queue the album. IDE is
	# deliberately left alone: each raw file opens its own editor tab, so handing
	# it a folder's worth would open a folder's worth of editors. Office is one
	# document too; its notice names the file the person picked.
	my @chosen = grep { ($_->{'type'} || '') eq $type } @{ $folders->{'selected'} || [] };
	my $first = $folders->{'path'};
	$first = $chosen[0]->{'path'} if (!defined $first || !length $first) && scalar @chosen;
	if (defined $first && length $first) {
		my @front = grep { $_->{'path'} eq $first } @chosen;
		@chosen = ( @front, grep { $_->{'path'} ne $first } @chosen );
		@chosen = ( { path => $first, type => $type }, @chosen ) unless scalar @front;
	}
	# A listing made before Office existed can still hand us type `document`
	# for a .docx. Reclassify the first file, so a stale window cannot send a
	# binary document to the text editor.
	my $recognized = (defined $first && length $first) ? &file_type_recognizer($first) : {};
	if (($recognized->{'type'} || '') eq 'office' || ($recognized->{'type'} || '') eq 'pdf') {
		$app = 'office';
	}
	# The folder these files came from is the album the gallery shows behind the
	# photo, so name it the way Folders names that folder.
	my $album = '';
	if (defined $first && length $first) {
		my $dir = $first;
		$dir =~ s{/[^/]*$}{};
		$dir = '/' unless length $dir;
		$album = &folders_display_name($dir);
		$album = '/' unless length $album;
	}
	if (!$folders->{'remote_uuid'} && $app && ($app eq 'gallery' || $app eq 'music') && scalar @chosen) {
		my $dir = $chosen[0]->{'path'};
		$dir =~ s{/[^/]*$}{};
		$dir = '/' unless length $dir;
		# the listing applies the same padlock and hidden-app rules the window
		# saw, so a sibling cannot be opened that the listing kept out of sight
		my $listing = &folders_listing($dir, $unlocked, $c, $folders->{'show_hidden'} ? 1 : 0);
		my %seen = map { $_->{'path'} => 1 } @chosen;
		foreach my $sibling ( @{ $listing->{'files'} || [] } ) {
			next if $seen{ $sibling->{'path'} }++;
			next unless (($sibling->{'type'} || '') eq $type);
			push @chosen, { path => $sibling->{'path'}, type => $sibling->{'type'} };
		}
	}
	foreach my $fs ( @chosen ) {
		my @stat = stat($fs->{'path'});
		my $temp = {};
		$temp->{'size'} = $stat[7];
		$temp->{'modified'} = $stat[9];
		$temp->{'created'} = $stat[10];
		$temp->{'accessed'} = $stat[8];
		push @{$raw_files}, $fs->{'path'};
		push @{$files},	{
			app => '__president',
			source => 'folders',
			f => $fs->{'path'},
			file => $fs->{'path'},
			uuid => &subs::random_string_creator(10),
			server_time => $temp->{'created'} * 1000,
			type => $fs->{'type'},
			label => $album
		};
	}
	# `target` is the file the person picked: the gallery opens it in the viewer
	# with this folder's photos behind it, so closing it lands on the album.
	my $returner = {
		raw_files => $raw_files, files => $files, app => $app,
		target => ($first // ''), album => $album,
		office_surface => $recognized->{'surface'} || '',
		office_type => $recognized->{'type'} || ''
	};


	$c->render(json => $returner);

}

# ---- cloud sync -----------------------------------------------------------
# A folder in the house that keeps a copy on other devices. The dialog asks
# every peer how much room it has before it offers a box, so a device that
# cannot hold the folder is disabled rather than chosen and failed.
# POST /manager/folders/cloud
sub action_30700 {
	my $c = shift;
	my $folders = eval { return decode_json $c->param('folders') } || {};
	my $folder = $c->param('folder') || $folders->{'path'} || $folders->{'folder'} || '';
	if (defined $folder && length $folder) {
		$folder = &subs::home($folder);
		$folder =~ s{/+$}{} unless $folder eq '/';
	}
	my $box;
	if (!defined $folder || !length $folder || !-d $folder) {
		$box = { name => &subs::ui('CloudSync'), text => &subs::ui('That folder is not there.'), cancel => 'no', height => '220px' };
	}
	else {
		my $base = &subs::cloud_sync_base_for($folder);
		if (!defined $base || !length $base) {
			$box = { name => &subs::ui('CloudSync'), text => &subs::ui('Only a folder inside your home can sync.'), cancel => 'no', height => '220px' };
		}
		else {
			my $totals = &subs::cloud_sync_totals($folder);
			my $devices = &subs::cloud_sync_space_rows($base, $totals->{'bytes'});
			my $registered = &subs::cloud_sync_registration_for($folder);
			my %chosen = map { ($_->{'uuid'} || '') => 1 } @{ ($registered || {})->{'devices'} || [] };
			$devices = [ map {
				my $d = $_;
				my $selected = $d->{'ok'} ? ($registered ? ($chosen{ $d->{'uuid'} } ? 1 : 0) : 1) : 0;
				+{ %{$d}, selected => $selected }
			} @{$devices} ];
			my $content = $c->render_to_string(
				template => 'folders/cloud_sync',
				folder => $folder,
				base => $base,
				totals => $totals,
				devices => $devices,
				registered => $registered
			);
			$box = {
				name => &subs::ui('CloudSync'),
				command => 'cloud_sync',
				content => $content,
				ok_label => &subs::ui('Start syncing'),
				height => '70%',
				width => 'min(620px, 94vw)'
			};
		}
	}
	my $dialog = $c->render_to_string(
		template => 'folders/dialog_box',
		folders => { folder => $folder },
		box => $box,
		uuid => &subs::random_string_creator(10)
	);
	$c->render(json => { status => 'ok', dialog => $dialog });
}

# The dialog's OK: register the folder for the chosen devices and queue the
# first pass. Room is checked again here, because the dialog may have been open
# for a while and another copy could have filled the disk since.
# POST /manager/folders/cloud/start
sub action_30701 {
	my $c = shift;
	my $folder = $c->param('folder') || '';
	my $devices = eval { return decode_json $c->param('devices') } || [];
	my $returner = {};
	my $answer = sub {
		my $box = shift;
		$returner->{'dialog'} = $c->render_to_string(
			template => 'folders/dialog_box',
			folders => { folder => $folder },
			box => $box,
			uuid => &subs::random_string_creator(10)
		);
	};
	if (defined $folder && length $folder) {
		$folder = &subs::home($folder);
		$folder =~ s{/+$}{} unless $folder eq '/';
	}
	if (!defined $folder || !length $folder || !-d $folder) {
		$answer->({ name => &subs::ui('CloudSync'), text => &subs::ui('That folder is not there.'), cancel => 'no', height => '220px' });
		$c->render(json => $returner);
		return;
	}
	my $base = &subs::cloud_sync_base_for($folder);
	if (!defined $base || !length $base) {
		$answer->({ name => &subs::ui('CloudSync'), text => &subs::ui('Only a folder inside your home can sync.'), cancel => 'no', height => '220px' });
		$c->render(json => $returner);
		return;
	}
	my $totals = &subs::cloud_sync_totals($folder);
	my $rows = &subs::cloud_sync_space_rows($base, $totals->{'bytes'});
	my %by_id = map { ($_->{'uuid'} || '') => $_ } @{$rows};
	my (@chosen, @refused);
	foreach my $uuid ( @{$devices} ) {
		next unless defined $uuid && length $uuid;
		my $row = $by_id{$uuid};
		if (!$row) { push @refused, $uuid . ': ' . &subs::ui('that device is not known in the house'); next; }
		if (!$row->{'ok'}) {
			push @refused, $row->{'hostname'} . ': ' . ($row->{'error'} || &subs::ui('there is not enough room'));
			next;
		}
		push @chosen, {
			uuid => $uuid,
			signatorial => $row->{'signatorial'},
			hostname => $row->{'hostname'}
		};
	}
	if (!scalar @chosen) {
		$answer->({ name => &subs::ui('CloudSync'), text => &subs::ui('No device was chosen, or none of them has room.'), cancel => 'no', height => '220px' });
		$c->render(json => $returner);
		return;
	}
	my $previous;
	&subs::cloud_sync_registrations_modify(sub {
		my $list = shift;
		foreach my $reg ( @{$list} ) {
			$previous = { %{$reg} } if (($reg->{'path'} || '') eq $folder);
		}
		my @keep = grep { ($_->{'path'} || '') ne $folder } @{$list};
		push @keep, {
			path => $folder,
			base => $base,
			devices => \@chosen,
			added => &subs::rightNow(),
			starting => &subs::rightNow()
		};
		@{$list} = @keep;
		return 1;
	});

	# A device dropped from the list is told to stop as well; the ones that stay
	# are re-taught the smaller member list below.
	my %current = map { ($_->{'uuid'} || '') => 1 } @chosen;
	if ($previous) {
		foreach my $old ( @{ $previous->{'devices'} || [] } ) {
			next if $current{ $old->{'uuid'} || '' };
			&subs::cloud_sync_unregister_peer($old, $base);
		}
	}

	# Tell every chosen device about the folder before the first push: a peer
	# refuses a CloudSync upload for a folder it was never asked to hold.
	my @members = ( &subs::cloud_sync_self_row(), map {
		{ uuid => $_->{'uuid'}, signatorial => $_->{'signatorial'}, hostname => $_->{'hostname'} }
	} @chosen );
	my @register_errors;
	foreach my $device ( @chosen ) {
		my $registered = &subs::cloud_sync_register_peer($device, $base, \@members);
		push @register_errors, $device->{'hostname'} . ': ' . ($registered->{'error'} || &subs::ui('the device did not register the folder'))
			if $registered->{'error'};
	}

	my $job_id = &subs::minion_grabber()->enqueue(cloud_sync => [ {
		path => $folder,
		base => $base,
		devices => \@chosen,
		collect => 1
	} ] => { retries => 1 });
	&subs::cloud_sync_registrations_modify(sub {
		my $list = shift;
		foreach my $row ( @{$list} ) {
			next unless (($row->{'path'} || '') eq $folder);
			$row->{'job'} = $job_id;
			delete $row->{'starting'};
		}
		return 1;
	});
	# A device added to a folder that was already syncing has missed the
	# unchanged files. Give it the whole folder once, in its own job.
	if ($previous) {
		my %old_device = map { ($_->{'uuid'} || '') => 1 } @{ $previous->{'devices'} || [] };
		foreach my $device ( grep { !$old_device{$_->{'uuid'} || ''} } @chosen ) {
			&subs::minion_grabber()->enqueue(cloud_sync => [ {
				path => $folder,
				base => $base,
				devices => [ $device ],
				seed => 1
			} ] => { retries => 1 });
		}
	}
	my $text = &subs::ui('Syncing to') . ' ' . join(', ', map { $_->{'hostname'} } @chosen) . '.';
	$text .= ' ' . &subs::ui('Not used:') . ' ' . join('; ', @refused) if scalar @refused;
	$text .= ' ' . &subs::ui('Not registered:') . ' ' . join('; ', @register_errors) if scalar @register_errors;
	my $box = { name => &subs::ui('CloudSync'), text => $text, ok => 'no', cancel => 'no', height => '240px' };
	if (defined $job_id) {
		$box->{'job'} = $job_id;
		$box->{'progress'} = &subs::ui('starting');
	}
	$answer->($box);
	$c->render(json => $returner);

}
# The list the Places column's CloudSync row opens: every folder registered on
# this machine, the devices it goes to, and its own Sync now and Stop controls.
# It is drawn as a place in the listing pane, not a dialog, so the toolbar, the
# Places column and the breadcrumb all keep working while it is open.
# GET /manager/folders/cloud
sub action_30702 {
	my $c = shift;
	my @rows;
	foreach my $reg ( @{ &subs::cloud_sync_registrations() } ) {
		my @parts = split '/', ($reg->{'path'} || '');
		my $name = pop @parts;
		push @rows, {
			%{$reg},
			display => &subs::format_name($name || $reg->{'path'}),
			totals => &subs::cloud_sync_totals($reg->{'path'})
		};
	}
	# The way back: Home, and the folder the person was reading when the Places
	# row was pressed. A remote folder is left out because CloudSync itself is
	# this machine's own list.
	my $home = &subs::home('~');
	$home =~ s{/+$}{} unless $home eq '/';
	my $folder = $c->param('folder') || '';
	my $folder_name = '';
	if (length $folder && !length($c->param('remote_uuid') || '')) {
		$folder = &subs::home($folder);
		$folder =~ s{/+$}{} unless $folder eq '/';
		if ($folder ne $home && ($home eq '/' || index($folder, $home . '/') == 0)) {
			my @parts = split '/', $folder;
			$folder_name = &subs::format_name($parts[-1] || '');
		}
		else { $folder = ''; }
	}
	else { $folder = ''; }
	my $place = {
		name => &subs::ui('CloudSync'),
		home => $home,
		folder => $folder,
		folder_name => $folder_name
	};
	# Keep the window and tab the person is working in: the listing is redrawn
	# inside it rather than opened beside it.
	my $window_id = $c->param('window_id') // '';
	$window_id =~ s/[^A-Za-z0-9_\-]//g;
	$window_id = substr($window_id, 0, 64);
	$window_id = 'f' . &subs::random_string_creator(12) if length($window_id) < 4;
	my $tab_id = $c->param('tab_id') // '';
	$tab_id =~ s/[^A-Za-z0-9_\-]//g;
	$tab_id = substr($tab_id, 0, 64);
	$tab_id = 't' . &subs::random_string_creator(12) if length($tab_id) < 4;
	my $machines = &subs::remote_machine_lister({ self => 'no' });
	my $contents = $c->render_to_string(
		template => 'folders/folders',
		fo => {
			folder => '',
			display_folder => '',
			display_name => $place->{'name'},
			files => [],
			disk => {}
		},
		folder => '',
		folders_id => $window_id,
		tab_id => $tab_id,
		unlocked => (media_unlock_open($c, 'folders') ? 1 : 0),
		unlock => '',
		machines => $machines,
		remote_uuid => '',
		place => $place,
		cloud_rows => \@rows
	);
	my $window_name = &subs::ui('Folders') . ' - ' . $place->{'name'};
	my $html = &Manager::window_maker({
		user_agent => $c->param('user_agent'),
		app => 'folders',
		window_id => $window_id,
		window_name => $window_name,
		contents => $contents
	}, $c->param('timestamp'));
	$c->render(json => {
		status => 'ok',
		html => $html,
		place => $place,
		window_id => $window_id,
		tab_id => $tab_id,
		folders => \@rows
	});
}

# Stop watching a folder. Copies already on the other devices are left alone;
# this only removes the registration on this machine.
# POST /manager/folders/cloud/remove
sub action_30703 {
	my $c = shift;
	my $folder = $c->param('folder') || '';
	my $reg = &subs::cloud_sync_registration_for($folder);
	if ($reg && $reg->{'job'}) {
		my $job = &subs::minion_grabber()->job($reg->{'job'});
		$job->note(cancel => 1) if ($job && ($job->info->{'state'} || '') eq 'active');
	}
	# Tell every member to stop too. A peer that is asleep keeps its copy, but
	# its next push is refused because this machine no longer has the folder
	# registered.
	my @errors;
	if ($reg) {
		foreach my $device ( @{ $reg->{'devices'} || [] } ) {
			my $res = &subs::cloud_sync_unregister_peer($device, $reg->{'base'});
			push @errors, ($device->{'hostname'} || $device->{'uuid'}) . ': ' . $res->{'error'} if $res->{'error'};
		}
	}
	my $remaining = 0;
	&subs::cloud_sync_registrations_modify(sub {
		my $list = shift;
		@{$list} = grep { ($_->{'path'} || '') ne $folder } @{$list};
		$remaining = scalar @{$list};
		return 1;
	});
	$c->render(json => { status => 'ok', remaining => $remaining, errors => \@errors });
}

# Queue a registered folder again, for the person who does not want to wait for
# the sweep, is retrying after a device was unreachable, or needs to re-teach a
# device that was asleep when the folder was started.
# POST /manager/folders/cloud/now
sub action_30704 {
	my $c = shift;
	my $folder = $c->param('folder') || '';
	my $returner = {};
	my $answer = sub {
		my $box = shift;
		$returner->{'dialog'} = $c->render_to_string(
			template => 'folders/dialog_box',
			folders => { folder => $folder },
			box => $box,
			uuid => &subs::random_string_creator(10)
		);
	};
	my $reg = &subs::cloud_sync_registration_for($folder);
	if (!$reg) {
		$answer->({ name => &subs::ui('CloudSync'), text => &subs::ui('That folder is not set to CloudSync.'), cancel => 'no', height => '220px' });
		$c->render(json => $returner);
		return;
	}
	if ($reg->{'job'}) {
		my $running = &subs::minion_grabber()->job($reg->{'job'});
		my $state = ($running && $running->info) ? ($running->info->{'state'} || '') : '';
		if ($state eq 'active' || $state eq 'inactive') {
			$answer->({ name => &subs::ui('CloudSync'), text => &subs::ui('That folder is already syncing.'), ok => 'no', cancel => 'no', height => '220px' });
			$c->render(json => $returner);
			return;
		}
	}
	my @members = ( &subs::cloud_sync_self_row(), map {
		{ uuid => $_->{'uuid'}, signatorial => $_->{'signatorial'}, hostname => $_->{'hostname'} }
	} @{ $reg->{'devices'} || [] } );
	my @register_errors;
	foreach my $device ( @{ $reg->{'devices'} || [] } ) {
		my $registered = &subs::cloud_sync_register_peer($device, $reg->{'base'}, \@members);
		push @register_errors, ($device->{'hostname'} || $device->{'uuid'}) . ': ' . ($registered->{'error'} || &subs::ui('the device did not register the folder'))
			if $registered->{'error'};
	}
	my $id = &subs::minion_grabber()->enqueue(cloud_sync => [ {
		path => $reg->{'path'},
		base => $reg->{'base'},
		devices => $reg->{'devices'},
		collect => 1
	} ] => { retries => 1 });
	&subs::cloud_sync_registrations_modify(sub {
		my $list = shift;
		foreach my $row ( @{$list} ) {
			$row->{'job'} = $id if (($row->{'path'} || '') eq $folder);
		}
		return 1;
	});
	my $text = &subs::ui('Syncing now.');
	$text .= ' ' . &subs::ui('Not registered:') . ' ' . join('; ', @register_errors) if scalar @register_errors;
	$answer->({ name => &subs::ui('CloudSync'), text => $text, job => $id, progress => &subs::ui('starting'), ok => 'no', cancel => 'no', height => '220px' });
	$c->render(json => $returner);
}

# A peer answering how much room its copy would have. It measures the nearest
# ancestor that exists, so a sync folder is not created just to ask.
# POST /manager/folders/cloud/space
sub action_30710 {
	my $c = shift;
	unless (&archive_peer_allowed($c)) {
		$c->render(json => { status => 'error', error => 'not allowed' });
		return;
	}
	my $dest = &subs::cloud_sync_destination({ base => $c->param('base'), path => '' });
	if ($dest->{'error'}) {
		$c->render(json => { status => 'error', error => $dest->{'error'} });
		return;
	}
	my $space = &subs::cloud_sync_free_space($dest->{'root'});
	$space->{'hostname'} = &subs::machine_name();
	$space->{'path'} = $dest->{'root'};
	$c->render(json => $space);
}

# Whether the destination already has a file at the same size and time, and
# whether a partial copy is waiting to be resumed.
# POST /manager/folders/cloud/probe
sub action_30711 {
	my $c = shift;
	unless (&archive_peer_allowed($c)) {
		$c->render(json => { status => 'error', error => 'not allowed' });
		return;
	}
	my $dest = &subs::cloud_sync_destination({ base => $c->param('base'), path => $c->param('path') });
	if ($dest->{'error'}) {
		$c->render(json => { status => 'error', error => $dest->{'error'} });
		return;
	}
	unless (&subs::cloud_sync_registration_for($dest->{'root'})) {
		$c->render(json => { status => 'error', error => 'this folder is not registered for CloudSync' });
		return;
	}
	my $state = &subs::cloud_sync_state_read($c->param('base'));
	my $exists = -e $dest->{'path'} ? 1 : 0;
	my @stat = $exists ? stat($dest->{'path'}) : ();
	$c->render(json => {
		status => 'ok',
		path => $dest->{'path'},
		exists => $exists,
		size => $exists ? -s $dest->{'path'} : undef,
		mtime => $exists ? $stat[9] : undef,
		deleted_at => ($exists ? 0 : ($state->{'deleted'}->{$dest->{'relative'}} || 0)),
		partial => &subs::archive_partial_state({ path => $dest->{'path'} })
	});
}
# The upload half of CloudSync. The same partial/resume rule as an archive
# transfer, but the destination is the folder named by the shared base, not an
# archive location.
# POST /manager/folders/cloud/receive
sub action_30712 {
	my $c = shift;
	unless (&archive_peer_allowed($c)) {
		$c->render(json => { status => 'error', error => 'not allowed' });
		return;
	}
	my @uploads = @{$c->req->uploads};
	my $upload = $uploads[0];
	unless ($upload) {
		$c->render(json => { status => 'error', error => 'no file in the request' });
		return;
	}
	my $dest = &subs::cloud_sync_destination({ base => $c->param('base'), path => $c->param('path') });
	if ($dest->{'error'}) {
		$c->render(json => { status => 'error', error => $dest->{'error'} });
		return;
	}
	unless (&subs::cloud_sync_registration_for($dest->{'root'})) {
		$c->render(json => { status => 'error', error => 'this folder is not registered for CloudSync' });
		return;
	}
	Mojo::File->new($dest->{'parent'})->make_path;
	my $lock_path = &subs::cloud_sync_lock_path($dest->{'path'});
	my $lock;
	if (open($lock, '>', $lock_path)) { flock($lock, LOCK_EX); }
	my $mtime = $c->param('mtime');
	my $offset = $c->param('offset');
	my $total = $c->param('total');
	my $source = $c->param('source');
	my $sender = $c->param('sender');
	my $part = &subs::archive_partial_path($dest->{'path'});
	my $meta_path = &subs::archive_partial_meta_path($dest->{'path'});
	my $meta = {};
	$meta = eval { return decode_json scalar read_file($meta_path) } || {} if ($meta_path && -e $meta_path);
	$meta = {} unless ref $meta eq 'HASH';
	my $stale_partial = 0;
	if (-e $part && defined $meta->{'sender'} && length $meta->{'sender'}
		&& defined $sender && length $sender && $meta->{'sender'} ne $sender) {
		my $stale = (defined $meta->{'started'} && $meta->{'started'} =~ /^\d+$/
			&& (&subs::rightNow() - $meta->{'started'}) > 600000) ? 1 : 0;
		unless ($stale) {
			$c->render(json => { status => 'error', error => 'another device is sending this file', busy => 1, path => $dest->{'path'} });
			return;
		}
		&subs::archive_partial_discard($dest->{'path'});
		$meta = {};
		$stale_partial = 1;
	}
	my $chunked = (defined $offset && $offset =~ /^\d+$/ && defined $total && $total =~ /^\d+$/) ? 1 : 0;
	if ($stale_partial && $chunked && $offset > 0) {
		$c->render(json => { status => 'error', error => 'the partial was stale; start again', restart => 1, path => $dest->{'path'} });
		return;
	}
	if ($chunked) {
		# A part is a file asset when Mojo spooled it to disk, and a memory
		# asset when it stayed small (or when the peer signature read the body
		# first). Its path is undef for memory, so ask the asset for bytes.
		my $asset = eval { $upload->asset };
		my $asset_size = ($asset && defined $asset->size) ? $asset->size : undef;
		unless ($asset && defined $asset_size) {
			$c->render(json => { status => 'error', error => 'the upload has no file' });
			return;
		}
		if ($offset > 0) {
			unless (-e $part) {
				$c->render(json => { status => 'error', error => 'there is no partial copy to resume', path => $dest->{'path'} });
				return;
			}
			my $have = -s $part;
			$have = 0 unless defined $have;
			if ($have < $offset) {
				$c->render(json => { status => 'error', error => 'the partial is shorter than the resume offset', path => $dest->{'path'}, size => $have });
				return;
			}
			my $meta = {};
			$meta = eval { return decode_json scalar read_file($meta_path) } || {} if ($meta_path && -e $meta_path);
			$meta = {} unless ref $meta eq 'HASH';
			if (defined $meta->{'total'} && $meta->{'total'} != $total) {
				$c->render(json => { status => 'error', error => 'the partial belongs to a different source', path => $dest->{'path'} });
				return;
			}
			if (defined $meta->{'source'} && length $meta->{'source'}
				&& defined $source && length $source && $meta->{'source'} ne $source) {
				$c->render(json => { status => 'error', error => 'the partial belongs to another source', path => $dest->{'path'} });
				return;
			}
		}
		my $mode = ($offset > 0) ? '+<' : '>';
		my $out;
		unless (open($out, $mode, $part)) {
			$c->render(json => { status => 'error', error => "cannot open $part: $!", path => $dest->{'path'} });
			return;
		}
		binmode $out;
		seek($out, $offset, 0) if $offset > 0;
		my $written = 0;
		my $pos = 0;
		while (my $buf = $asset->get_chunk($pos, 1024 * 1024)) {
			print $out $buf;
			$written += length $buf;
			$pos += length $buf;
		}
		close $out;
		if ($offset == 0) {
			&subs::archive_partial_meta_write($dest->{'path'}, {
				source => (defined $source && length $source ? $source : undef),
				sender => (defined $sender && length $sender ? $sender : undef),
				total => 0 + $total,
				mtime => (defined $mtime && $mtime =~ /^\d+$/ ? 0 + $mtime : undef),
				started => &subs::rightNow()
			});
		}
		if ($c->param('final') && ($offset + $written) != $total) {
			$c->render(json => { status => 'error', error => 'the file is incomplete', path => $dest->{'path'}, size => -s $part });
			return;
		}
		my $size = -s $part;
		$size = 0 unless defined $size;
		my $sha;
		my $answer = {};
		if ($c->param('final')) {
			if ($size != $total) {
				$c->render(json => { status => 'error', error => 'the file is incomplete', path => $dest->{'path'}, size => $size });
				return;
			}
			$sha = &subs::archive_file_digest($part);
			$answer = &subs::cloud_sync_finalize_upload({
				base => $c->param('base'),
				dest => $dest,
				part => $part,
				mtime => $mtime,
				meta_path => $meta_path,
				hash => $sha
			});
			if ($answer->{'error'}) {
				$c->render(json => { status => 'error', error => $answer->{'error'}, path => $dest->{'path'} });
				return;
			}
			$log->info('cloud sync: received ' . $dest->{'path'} . ' (' . $size . ' bytes)') if $log;
		}
		$c->render(json => {
			status => 'ok',
			path => $dest->{'path'},
			size => $size,
			offset => 0 + $offset,
			received => $written,
			sha256 => $sha,
			final => $c->param('final') ? 1 : 0,
			%{$answer}
		});
		return;
	}
	eval { $upload->move_to($part) };
	if ($@) {
		$c->render(json => { status => 'error', error => "$@", path => $dest->{'path'} });
		return;
	}
	my $written = -s $part;
	$written = 0 unless defined $written;
	my $sha = &subs::archive_file_digest($part);
	my $answer = &subs::cloud_sync_finalize_upload({
		base => $c->param('base'),
		dest => $dest,
		part => $part,
		mtime => $mtime,
		meta_path => $meta_path,
		hash => $sha
	});
	if ($answer->{'error'}) {
		$c->render(json => { status => 'error', error => $answer->{'error'}, path => $dest->{'path'} });
		return;
	}
	$log->info('cloud sync: received ' . $dest->{'path'} . ' (' . $written . ' bytes)') if $log;
	$c->render(json => { status => 'ok', path => $dest->{'path'}, size => $written, sha256 => $sha, %{$answer} });
}
# Throw away a partial copy at the sender's request after a cancel. Only the
# .part and its sidecar go; a finished copy and the source are untouched.
# POST /manager/folders/cloud/discard
sub action_30713 {
	my $c = shift;
	unless (&archive_peer_allowed($c)) {
		$c->render(json => { status => 'error', error => 'not allowed' });
		return;
	}
	my $dest = &subs::cloud_sync_destination({ base => $c->param('base'), path => $c->param('path') });
	if ($dest->{'error'}) {
		$c->render(json => { status => 'error', error => $dest->{'error'} });
		return;
	}
	unless (&subs::cloud_sync_registration_for($dest->{'root'})) {
		$c->render(json => { status => 'error', error => 'this folder is not registered for CloudSync' });
		return;
	}
	my $state = &subs::archive_partial_state({ path => $dest->{'path'} });
	my $source = $c->param('source');
	my $sender = $c->param('sender');
	if ($state->{'exists'} && defined $source && length $source
		&& defined $state->{'source'} && length $state->{'source'} && $state->{'source'} ne $source) {
		$c->render(json => { status => 'error', error => 'the partial belongs to another source', path => $dest->{'path'} });
		return;
	}
	if ($state->{'exists'} && defined $sender && length $sender
		&& defined $state->{'sender'} && length $state->{'sender'} && $state->{'sender'} ne $sender) {
		$c->render(json => { status => 'error', error => 'the partial belongs to another sender', path => $dest->{'path'} });
		return;
	}
	my $removed = &subs::archive_partial_discard($dest->{'path'});
	$c->render(json => { status => 'ok', path => $dest->{'path'}, removed => $removed->{'removed'} });
}

# A member telling this device about a CloudSync folder. The member list is
# resolved against this device's own roster, so the uuid this machine uses for
# a peer is the one its pushes need; this device is dropped from the list.
# POST /manager/folders/cloud/register
sub action_30715 {
	my $c = shift;
	unless (&archive_peer_allowed($c)) {
		$c->render(json => { status => 'error', error => 'not allowed' });
		return;
	}
	# A pinned key proves which machine is asking; a shared cloud base is a
	# folder this machine will write into, so the peer needs the trusted grant.
	my $peer_key = $c->stash('peer_verified_key');
	if ($peer_key) {
		my $pm = &subs::db_select('remote_machines', undef, { uuid => $peer_key })->hashes->[0]
			|| &subs::db_select('remote_machines', undef, { signatorial => $peer_key })->hashes->[0];
		unless ($pm && &subs::peer_allows($c, $pm, 'trusted')) {
			$c->render(json => { status => 'error', error => 'that peer is not trusted for cloud sync' });
			return;
		}
	}
	my $base = $c->param('base');
	my $members = eval { return decode_json $c->param('members') } || [];
	my $dest = &subs::cloud_sync_destination({ base => $base, path => '' });
	if ($dest->{'error'}) {
		$c->render(json => { status => 'error', error => $dest->{'error'} });
		return;
	}
	my $self = &subs::signatorial_designer();
	my (@devices, %seen);
	foreach my $member ( @{$members} ) {
		next unless ref $member eq 'HASH';
		next if (defined $member->{'signatorial'} && length $member->{'signatorial'}
			&& $member->{'signatorial'} eq $self);
		my $rm;
		if (defined $member->{'signatorial'} && length $member->{'signatorial'}) {
			$rm = &subs::remote_machine_lister({ signatorial => $member->{'signatorial'}, limit => 1 });
		}
		if (!$rm && defined $member->{'uuid'} && length $member->{'uuid'} && $member->{'uuid'} ne 'self') {
			$rm = &subs::remote_machine_lister({ uuid => $member->{'uuid'}, limit => 1 });
		}
		my $uuid = $rm ? $rm->{'uuid'} : $member->{'uuid'};
		next unless (defined $uuid && length $uuid && $uuid ne 'self');
		next if $seen{$uuid}++;
		my $host = $rm ? ($rm->{'hostname'} || $rm->{'fqdn'} || $rm->{'ip'}) : $member->{'hostname'};
		my $sig = $rm ? $rm->{'signatorial'} : $member->{'signatorial'};
		push @devices, {
			uuid => $uuid,
			hostname => ($host || $uuid),
			($sig ? (signatorial => $sig) : ())
		};
	}
	# A peer may add a device but never remove one: the person's own list is the
	# authority. A register that replaced the list cut the laptop's five devices
	# down to the two a peer sent, and every upload to the phone then failed
	# "this folder is not registered for CloudSync" for a minute of sweeps
	# (2026-11-11). Only the person's Start syncing may replace the list.
	my $previous = &subs::cloud_sync_registration_for($dest->{'root'});
	my @old_devices = (ref $previous && ref $previous->{'devices'} eq 'ARRAY')
		? @{ $previous->{'devices'} } : ();
	my %old_device;
	foreach my $old ( @old_devices ) {
		next unless ref $old eq 'HASH';
		my $uuid = $old->{'uuid'};
		next unless (defined $uuid && length $uuid && $uuid ne 'self');
		next if (($old->{'signatorial'} || '') eq $self);
		$old_device{$uuid} = $old;
	}
	my %incoming = map { ($_->{'uuid'} || '') => 1 } @devices;
	my $kept = 0;
	foreach my $uuid ( keys %old_device ) {
		next if $incoming{$uuid};
		push @devices, {
			uuid => $uuid,
			hostname => ($old_device{$uuid}->{'hostname'} || $uuid),
			($old_device{$uuid}->{'signatorial'}
				? (signatorial => $old_device{$uuid}->{'signatorial'}) : ())
		};
		$kept++;
	}
	# A device the peer did name keeps the hostname and signatorial this machine
	# already knew when the peer sent only a uuid.
	foreach my $device ( @devices ) {
		my $old = $old_device{ $device->{'uuid'} || '' };
		next unless $old;
		$device->{'hostname'} = $old->{'hostname'}
			if ((!defined $device->{'hostname'} || $device->{'hostname'} eq $device->{'uuid'})
				&& defined $old->{'hostname'} && length $old->{'hostname'});
		$device->{'signatorial'} = $old->{'signatorial'}
			if ((!defined $device->{'signatorial'} || !length $device->{'signatorial'})
				&& defined $old->{'signatorial'} && length $old->{'signatorial'});
	}
	my $added = 0;
	$added++ foreach grep { !$old_device{ $_->{'uuid'} || '' } } @devices;
	my $row = {
		path => $dest->{'root'},
		base => $base,
		devices => \@devices,
		added => (ref $previous && defined $previous->{'added'} && length $previous->{'added'})
			? $previous->{'added'} : &subs::rightNow()
	};
	# Keep whatever else the local registration carried (the job that sweeps it);
	# this route never invents a `starting` marker.
	if (ref $previous) {
		foreach my $key ( keys %{$previous} ) {
			next if exists $row->{$key};
			$row->{$key} = $previous->{$key};
		}
	}
	&subs::cloud_sync_registrations_modify(sub {
		my $list = shift;
		my @keep = grep { ($_->{'path'} || '') ne $dest->{'root'} } @{$list};
		push @keep, $row;
		@{$list} = @keep;
		return 1;
	});
	if ($previous) {
		foreach my $device ( grep { !$old_device{$_->{'uuid'} || ''} } @devices ) {
			&subs::minion_grabber()->enqueue(cloud_sync => [ {
				path => $dest->{'root'},
				base => $base,
				devices => [ $device ],
				seed => 1
			} ] => { retries => 1 });
		}
	}
	$c->render(json => {
		status => 'ok',
		path => $dest->{'root'},
		devices => scalar @devices,
		kept => $kept,
		added => $added
	});
}

# A member telling this device to stop watching a folder. The files stay;
# only the registration goes.
# POST /manager/folders/cloud/unregister
sub action_30716 {
	my $c = shift;
	unless (&archive_peer_allowed($c)) {
		$c->render(json => { status => 'error', error => 'not allowed' });
		return;
	}
	my $dest = &subs::cloud_sync_destination({ base => $c->param('base'), path => '' });
	if ($dest->{'error'}) {
		$c->render(json => { status => 'error', error => $dest->{'error'} });
		return;
	}
	my $remaining = 0;
	&subs::cloud_sync_registrations_modify(sub {
		my $list = shift;
		@{$list} = grep { ($_->{'path'} || '') ne $dest->{'root'} } @{$list};
		$remaining = scalar @{$list};
		return 1;
	});
	$c->render(json => { status => 'ok', path => $dest->{'root'}, remaining => $remaining });
}

# A member saying a path is gone. The local copy survives if it was edited
# after the deletion; that edit is marked changed and travels back.
# POST /manager/folders/cloud/delete
sub action_30717 {
	my $c = shift;
	unless (&archive_peer_allowed($c)) {
		$c->render(json => { status => 'error', error => 'not allowed' });
		return;
	}
	my $dest = &subs::cloud_sync_destination({ base => $c->param('base'), path => $c->param('path') });
	if ($dest->{'error'}) {
		$c->render(json => { status => 'error', error => $dest->{'error'} });
		return;
	}
	unless (&subs::cloud_sync_registration_for($dest->{'root'})) {
		$c->render(json => { status => 'error', error => 'this folder is not registered for CloudSync' });
		return;
	}
	my $answer = &subs::cloud_sync_apply_delete($c->param('base'), $dest, $c->param('deleted_at'));
	$c->render(json => {
		status => ($answer->{'error'} ? 'error' : 'ok'),
		path => $dest->{'path'},
		%{$answer}
	});
}


# GET /manager/folders/cloud/peer_space
# How much room one named machine has for a sync. The Folders CloudSync dialog
# already reads every peer this way; voice names one machine instead. A name
# that matches no row, or more than one, is refused rather than guessed.
sub action_99754 {
	my $c = shift;
	my $want = lc(&subs::unformat_name($c->param('host') // ''));
	$want =~ s/^\s+|\s+$//g;
	unless (length $want) {
		$c->render(json => { ok => 0, error => 'name a machine to measure' });
		return;
	}
	my $key = sub {
		my $s = lc(defined $_[0] ? $_[0] : '');
		$s =~ s/[^\p{L}\p{N}]+//g;
		return $s;
	};
	my $wkey = $key->($want);
	my $base = &subs::cloud_sync_base_for(&subs::home('~'));
	$base = &subs::home('~') unless defined $base && length $base;
	# This machine answers for itself without a peer hop.
	my @self_names = grep { defined && length } (&subs::machine_name(), &subs::machine_hostname());
	if (grep { $key->($_) eq $wkey } @self_names) {
		my $space = &subs::cloud_sync_free_space($base);
		if (($space->{'status'} // '') ne 'ok') {
			$c->render(json => { ok => 0, error => ($space->{'error'} || 'the free space could not be read') });
			return;
		}
		$c->render(json => {
			ok => 1, host => (&subs::machine_name() || 'this machine'),
			free_bytes => $space->{'free_bytes'}, free_human => &subs::data_size($space->{'free_bytes'}),
			total_bytes => $space->{'total_bytes'}, enough => 1,
		});
		return;
	}
	my $rows = &subs::cloud_sync_space_rows($base, 0) || [];
	my @match = grep {
		ref $_ eq 'HASH' && (
			$key->($_->{'hostname'}) eq $wkey
			|| index($key->($_->{'hostname'}), $wkey) >= 0
			|| index($wkey, $key->($_->{'hostname'})) >= 0
		)
	} @{$rows};
	@match = grep { defined $_->{'hostname'} && length $_->{'hostname'} } @match;
	unless (scalar @match) {
		$c->render(json => { ok => 0, error => 'I do not know a machine called ' . $want });
		return;
	}
	if (scalar @match > 1) {
		$c->render(json => { ok => 0, error => 'that name matches more than one machine' });
		return;
	}
	my $row = $match[0];
	unless (defined $row->{'free_bytes'}) {
		$c->render(json => { ok => 0, error => ($row->{'error'} || ($row->{'hostname'} . ' did not answer')) });
		return;
	}
	$c->render(json => {
		ok => 1, host => $row->{'hostname'},
		free_bytes => $row->{'free_bytes'}, free_human => $row->{'free_human'},
		needed => $row->{'needed'}, enough => $row->{'enough'},
	});
}

1;
