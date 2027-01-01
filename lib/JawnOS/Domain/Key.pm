#!/usr/bin/perl
package subs;

# Key: extracted from subroutines.pl (package subs). Loaded on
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
use IPC::Open2;
use JSON::PP ();
use List::Util qw(shuffle);
use MIME::Base64;
use Math::Trig qw(cartesian_to_spherical spherical_to_cartesian great_circle_distance rad2deg deg2rad great_circle_bearing great_circle_direction great_circle_destination);
use Mojo::IOLoop;
use Mojo::JSON qw(decode_json encode_json);
use Mojo::Util qw/md5_sum xml_escape html_unescape term_escape quote unquote secure_compare url_escape url_unescape network_contains punycode_decode punycode_encode b64_decode b64_encode/;
use POSIX ();   # mktime: a local-time epoch that still predates 1970
use Text::Unidecode;
use Time::Duration;
use Time::HiRes qw(gettimeofday time);
use Time::Local;
use Time::Piece;
use Unicode::Normalize qw(NFC);

use JawnOS::Platform::Paths ();

our %M;
our $config;
# One stable id per construct, independent of the name and of the device. The
# per-device `uuid` settings rows are the membership references and stay as
# they are; this is the id a name resolves to, and what an appointment carries
# (app_uuid) so a rename is not an identity change. Created lazily and memoised
# for the life of this worker.
our %construct_uuid_memo;
our $database;
our $database_holder;
our $device;
our $find_program;
our $gb;
# Resolve ~ once; this used to shell out to `echo $HOME` on every call. That
# helper is hit constantly (every settings/cache/db path), so caching it avoids
# a fork+exec per call.
our $home_dir;
our $ide_files;
our $install_dir;
our $log;
our %m;
our %setting_memo;

sub key_push_one {
	my ($rm, $proved) = @_;
	return unless $rm && $rm->{'signatorial'} && defined $proved && length $proved;
	# A shunned identity cannot receive the house key (loss/stolen device shun).
	if (&subs::device_identity_shunned(
		signatorial => $rm->{'signatorial'}, uuid => $rm->{'uuid'},
		peer_uuid => $rm->{'uuid'}, machine_uuid => $rm->{'uuid'}, mac => $rm->{'mac'})) {
		return { ok => 0, already => 0, error => 'shunned' };
	}
	my $manager = $rm->{'manager'};
	$manager = 'https://' . $rm->{'ip'} . ':' . ($rm->{'port'} || '45545') unless $manager;
	return unless $manager;
	my $ua = Mojo::UserAgent->new();
	$ua->max_response_size(0);
	# key_push hands the peer its new house key, so a peer with no house-CA leaf
	# yet keeps the stored manager and the signed fallback: peer_secure_url then
	# answers unverified and the push still enrols it. Once the listener can prove
	# the peer it is the same signed app route, so the key rides it verified.
	my ($secure_manager, $manager_verified) = &subs::peer_secure_url($rm, $manager);
	if ($manager_verified && &subs::peer_tls_verify($ua)) { $manager = $secure_manager; }
	else { $ua->insecure(1); }
	$ua->on(start => sub { my ($ua, $tx) = @_; &peer_sign_request($tx->req); });
	my $url = $manager . '/manager/key_push';
	my $res = eval { $ua->inactivity_timeout(20)->post($url => form => { signatorial => &signatorial_designer(), proved => $proved })->result };
	return unless $res && $res->is_success;
	my $json = eval { decode_json $res->body };
	return unless $json;
	return { ok => $json->{'ok'} ? 1 : 0, already => $json->{'already'} ? 1 : 0, error => $json->{'error'} };
}

# The queue's half: push the envelope to every machine with a pinned key. The
# result names what happened; machines that do not answer ride the pull path
# instead, the next time their database syncs the new canary in.
sub key_push_job {
	my ($job, $data) = @_;
	my $rotation = $data->{'rotation'} ? 1 : 0;
	my $env = &key_push_envelope();
	unless ($env) { $job->fail('nothing to push: no wrapped old key on this machine'); return }
	# The push is the last stage a screen names, never the completion: the tagged
	# file walk writes the last record and clears the marker after its last slice.
	# Publish the phase only while that marker still exists, so a push that starts
	# after the files finished leaves no stray progress row behind.
	&rotation_progress_write({ phase => 'pushing' }) if $rotation && &rotation_marker_read();
	my $me = &signatorial_designer();
	# the route pushes to everyone; a driver may name the peers it wants (so a
	# probe never hands a probe key to the real machines)
	my %only = map { $_ => 1 } @{ (ref $data->{'only'} eq 'ARRAY') ? $data->{'only'} : [] };
	my $rms = &db_select('remote_machines')->hashes || [];
	my $summary = { asked => 0, ok => 0, refused => 0, unreachable => 0 };
	foreach my $rm ( @{$rms} ) {
		my $rsig = $rm->{'signatorial'};
		next unless $rsig && $rsig ne $me;
		next if (scalar keys %only) && !$only{$rsig};
		next unless $rm->{'pubkey'};
		next unless $rm->{'manager'} || $rm->{'ip'};
		$summary->{asked}++;
		my $got = eval { &key_push_one($rm, $env->{'proved'}) };
		if ($got && ($got->{'ok'} || $got->{'already'})) { $summary->{ok}++; }
		elsif ($got) { $summary->{refused}++; }
		else { $summary->{unreachable}++; }
	}
	$job->note(progress => 'key pushed: ' . $summary->{ok} . ' took it, ' . $summary->{refused} . ' on another key, ' . $summary->{unreachable} . ' not answering');
	$job->finish($summary);
	# The file walk may have finished (and cleared the marker) while the push was
	# still going; its last record already retired the progress row. Do not leave
	# a stray pushing row behind for the next rotation to overwrite.
	if ($rotation) {
		my $rows = &db_select('settings', ['rowid'], { app => '__president', setting => 'rotation_pending', device => 'all' });
		my $r = ($rows && $rows->hashes) || [];
		&db_delete('settings', { app => '__president', setting => 'rotation_progress', device => 'all' }) unless $r->[0];
	}
}

# Every job the queue can run, in one place. The worker and the code that
# enqueues register the same list, so a name can never drift between them.
sub minion_task_list {
	return {
		archive_transfer => \&archive_transfer_job,
		archive_manifest_rescan => \&archive_manifest_rescan_job,
		archive_manifest_refresh => \&archive_manifest_refresh_job,
		archive_fetch_home => \&archive_fetch_home_job,
		folders_copy => \&folders_copy_job,
		folders_encrypt => \&folders_encrypt_job,
		folders_decrypt => \&folders_decrypt_job,
		folders_reseal => \&folders_reseal_job,
		cloud_sync => \&cloud_sync_job,
		key_push => \&key_push_job,
		key_reseal => \&rotation_sweep_job,
		appointment_evaluation => \&appointment_evaluation_job,
		music_intro_detect => sub { &music_intro_detect_job(@_) },
		music_subtitle_generate => sub { &music_subtitle_job(@_) },
		whisper_model_install => sub { &whisper_model_install_job(@_) }
	};
}

sub home {
	my ($inhabitant) = @_;
	unless (defined $home_dir) {
		require JawnOS::Platform::Paths;
		$home_dir = JawnOS::Platform::Paths::home();
	}
	$inhabitant =~ s/~/$home_dir/;
	return $inhabitant;
}

sub newest_folder_checker {
	my $newest = 0;
	my %skip = map { $_ => 1 } qw(.git .pio build node_modules .shots icons);
	find({
		preprocess => sub { return grep { !$skip{$_} } @_ },
		wanted     => sub {
			return unless -f $_;
			my $m = (stat($_))[9] || 0;
			$newest = $m if $m > $newest;
		},
	}, './');
	return $newest * 1000;
}

sub dir_listing {
	my ($dirs, $files_only) = @_;
	my @dirs = grep { defined $_ && length $_ } @{ $dirs || [] };
	return () unless @dirs;
	my @out;
	my $listed = 0;
	my $find = &find_program();
	if ($find) {
		# find(1)'s -type f skips symlinks, so ask for links too and let the -f
		# test below follow them, the way File::Find's wanted did
		my @sel = $files_only ? ('(', '-type', 'f', '-o', '-type', 'l', ')') : ();
		if (open(my $fh, '-|', $find, @dirs, @sel, '-print0')) {
			$listed = 1;
			local $/ = "\0";
			while (defined(my $path = <$fh>)) {
				chop $path;
				push @out, $path if length $path;
			}
			close $fh;
		}
	}
	unless ($listed) {
		find({ no_chdir => 1, wanted => sub { push @out, $File::Find::name } }, @dirs);
	}
	return $files_only ? (grep { -f $_ } @out) : @out;
}

sub find_program {
	return $find_program if defined $find_program;
	for my $dir (split /:/, ($ENV{'PATH'} // '/usr/bin:/bin')) {
		my $candidate = "$dir/find";
		if (-x $candidate) { $find_program = $candidate; last }
	}
	$find_program = '' unless defined $find_program;
	return $find_program || undef;
}

sub ide_folder_listing {
	my ($folder) = @_;
	$folder = './' unless defined $folder && length $folder;
	my $dir = $folder;
	$dir =~ s{/+$}{};
	$dir = '.' if $dir eq '' || $dir eq '.';
	my $prefix = ($dir eq '.') ? '' : $dir . '/';
	opendir(my $dh, $dir) or return [];
	my @entries = grep { $_ ne '.' && $_ ne '..' } readdir $dh;
	closedir $dh;
	my $tree = [];
	foreach my $name ( sort { lc $a cmp lc $b } @entries ) {
		my $path = $prefix . $name;
		my $temp = { file => $path, type => 'file' };
		my @stat = stat($path);
		my @temp_split = split '/', $path;
		$temp->{'short_name'} = $temp_split[-1];
		pop @temp_split;
		$temp->{'root_count'} = @temp_split;
		$temp->{'location'} = join '/', @temp_split;
		$temp->{'size'} = $stat[7];
		$temp->{'modified'} = $stat[9];
		$temp->{'created'} = $stat[10];
		$temp->{'accessed'} = $stat[8];
		$temp->{'type'} = 'folder' if -d $path;
		push @{$tree}, $temp;
	}
	return $tree;
}

sub ide_files {
	my $folder = shift;
	$ide_files = [];
	foreach my $name ( &dir_listing([$folder]) ) { $name =~ s/^\.\///g; push @{$ide_files}, $name }
	my $tree = [];
	foreach my $f (@{$ide_files}) {
		my $temp = { file => $f, type => 'file' };
		my @stat = stat($f);
		my @folder_split = split '/', $f;
		my @temp_split = @folder_split;
		$temp->{'short_name'} = $temp_split[-1];
		pop @temp_split;
		$temp->{'root_count'} = @temp_split;
		$temp->{'location'} = join '/', @temp_split;
		$temp->{'size'} = $stat[7];
		$temp->{'modified'} = $stat[9];
		$temp->{'created'} = $stat[10];
		$temp->{'accessed'} = $stat[8];
		if ( -d $f) {
			$temp->{'type'} = 'folder';
		}
		push @{$tree}, $temp;
	}
	return $tree;
}

sub install_dir { return $install_dir }

# The house's writable store. A checkout keeps it in the tree, unchanged; a
# packaged install sets JAWNOS_STORE_DIR so the code under /usr/share stays
# read-only. `root` is the tree resolved from this file's own path, not the
# process cwd, so a test sandbox and a symlinked copy answer as they always did.
sub store_dir { return JawnOS::Platform::Paths::store_dir(root => $install_dir) }
# config.json is read at boot from the tree the process runs in (cwd), or from
# JAWNOS_STORE_DIR when a package sets one. It deliberately does not follow
# $install_dir: a test's isolated install dir carries a private database, not
# a config, and every boot path has already chdir'd to the tree.
sub config_path { return JawnOS::Platform::Paths::config_path() }
sub server_dir { return JawnOS::Platform::Paths::server_dir(root => $install_dir) }
sub voices_dir { return JawnOS::Platform::Paths::voices_dir(root => $install_dir) }
sub releases_dir { return JawnOS::Platform::Paths::releases_dir(root => $install_dir) }
sub basemaps_dir { return JawnOS::Platform::Paths::basemaps_dir(root => $install_dir) }

# The read-only seeds stay with the code, never in the store: a packaged tree
# ships schema.sql and initial.enc and the store only ever gains the database
# they built.
sub database_seed_path { return JawnOS::Platform::Paths::database_seed_path(root => $install_dir) }
sub database_schema_path { return JawnOS::Platform::Paths::database_schema_path(root => $install_dir) }

sub database_dir {
	my $dir = &subs::store_dir() . '/database';
	unless (-d $dir) { require File::Path; eval { File::Path::make_path($dir) }; }
	return $dir;
}

sub database_path { return &subs::database_dir() . '/jawnos.db' }

sub backups_dir {
	my $dir = &subs::database_dir() . '/backups';
	unless (-d $dir) { require File::Path; eval { File::Path::make_path($dir) }; }
	return $dir;
}

# The tree's runtime surfaces - the sockets and watch files the workers hand
# each other - live in the store's run/ directory, not under ~/.president (the
# machine's private config) and not in /tmp (where names collide across
# installs). The path is worked out per call because a test points install_dir
# at its sandbox after the harness boots; JAWNOS_RUN_DIR overrides it whole.
sub runtime_dir {
	my $dir = JawnOS::Platform::Paths::run_dir(root => $install_dir);
	unless (-d $dir) {
		require File::Path;
		eval { File::Path::make_path($dir) };
	}
	return $dir;
}

sub ws_dir {
	my $dir = &subs::runtime_dir() . '/ws';
	unless (-d $dir) {
		require File::Path;
		eval { File::Path::make_path($dir) };
	}
	return $dir;
}

# One relay socket for every app is the default: a path per app names every open
# window on disk (run/ws/lunch, run/ws/measures), while the frame already names
# its app for the receiver. This is the one place that decides; a config that
# says ws_single_socket false keeps the per-app shape, and JAWNOS_WS_PER_APP=1
# forces it for an A/B run without editing the config.
	our $ws_single_memo;
sub ws_single_socket {
	return 0 if ($ENV{'JAWNOS_WS_PER_APP'} || '') eq '1';
	return $ws_single_memo if defined $ws_single_memo;
	# Read the file rather than config_reader(): a config read can log a missing
	# key, the log writes a row, and that row's notice comes back through
	# Websocket::send -> ws_socket_path -> here. A settings test with no house
	# config hit that loop and never finished.
	my $config = {};
	my $file = eval { &subs::config_path() };
	if (defined $file && length $file && -r $file) {
		my $raw = eval {
			local $/;
			open(my $fh, '<', $file) or die "$file: $!";
			my $text = <$fh>;
			close $fh;
			$text;
		};
		if (defined $raw && length $raw) {
			my $parsed = eval { require Mojo::JSON; Mojo::JSON::decode_json($raw) };
			$config = $parsed if $parsed && ref $parsed eq 'HASH';
		}
	}
	return $ws_single_memo
		= (exists $config->{'ws_single_socket'} && !$config->{'ws_single_socket'}) ? 0 : 1;
}

# The one path both halves use: the worker binds it, every sender connects to
# it, the rebind probe tests it and the retire path removes it. Asking here
# instead of concatenating the raw app name keeps all four in agreement (the
# client used to build run/ws/<app> beside a server that bound run/ws/path_name).
sub ws_socket_path {
	my ($app) = @_;
	$app = 'general' unless defined $app && length $app;
	my $name = &subs::ws_single_socket() ? 'ws' : &subs::path_name($app);
	return &subs::ws_dir() . '/' . $name;
}

sub ws_watcher_path { return &subs::runtime_dir() . '/ws_watcher' }

# The pre-run/ code kept the per-app sockets and the watcher under $gb::tmp_dir
# (~/.president on the phone, /tmp elsewhere). They are stale now, but a Unix
# socket file outlives its process, so the old names sit on disk forever. At
# websocket boot, remove only the legacy sockets that no longer answer and the
# old watcher, and never touch the active run/ path. A live socket is left for
# the process that still owns it.
sub ws_legacy_tidy {
	my $tmp = $gb::tmp_dir;
	return 0 unless defined $tmp && length $tmp;
	my $legacy = $tmp . '/ws';
	my $active = &subs::ws_dir();
	my $did = 0;
	if ($legacy ne $active && -d $legacy) {
		opendir(my $dh, $legacy) or return 0;
		require JawnOS::Transport;
		for my $entry ( sort readdir $dh ) {
			next if $entry eq '.' || $entry eq '..';
			my $path = "$legacy/$entry";
			next unless -S $path;
			my $probe = eval { JawnOS::Transport::client_unix_socket($path) };
			if ($probe) { close $probe; next; }
			$did = 1 if unlink $path;
		}
		closedir $dh;
		eval { rmdir $legacy };
	}
	my $old_watch = $tmp . '/ws_watcher';
	my $new_watch = &subs::ws_watcher_path();
	if ($old_watch ne $new_watch && -e $old_watch) { $did = 1 if unlink $old_watch; }
	return $did;
}

# The debrief is the browser's whole localStorage snapshot, saved by the tab
# and read back when a fresh window opens. It travels over HTTP, not the
# heartbeat: a store can be large, and the websocket frame is a liveness beat,
# not a backup. The ticket is the save slot, so a new window for the same
# ticket gets the last snapshot the page wrote.
sub debrief_read {
	my ($ticket_uuid) = @_;
	return {} unless defined $ticket_uuid && length $ticket_uuid;
	my $row = &subs::db_query('select debriefer from tickets where uuid = ?', $ticket_uuid)->hashes->[0];
	return {} unless $row && defined $row->{'debriefer'} && length $row->{'debriefer'};
	my $d = eval { decode_json $row->{'debriefer'} };
	return ref $d eq 'HASH' ? $d : {};
}

sub debrief_store {
	my ($ticket_uuid, $json) = @_;
	return 0 unless defined $ticket_uuid && length $ticket_uuid;
	return 0 unless defined $json && length $json;
	# A store snapshot is a hash of named keys. An old client once captured a
	# string as numeric keys, one character each; those cannot seed a browser and
	# made the Sys panel draw a row per key (198k of them). Drop them here too,
	# and keep a snapshot that is absurdly wide from being stored at all.
	my $d = eval { decode_json $json };
	if (ref $d eq 'HASH') {
		my @drop = grep { /^\d+$/ } keys %{$d};
		delete @{$d}{@drop} if @drop;
		my @keys = sort keys %{$d};
		if (@keys > 5000) {
			delete @{$d}{@keys[5000 .. $#keys]};
		}
		$json = encode_json $d;
	}
	else {
		# never a snapshot the gate can seed; keep the ticket clean and small
		$json = '{}';
	}
	return 0 if length($json) > 8 * 1024 * 1024;
	my $updated = &subs::db_update('tickets', { debriefer => $json }, { uuid => $ticket_uuid });
	return ($updated && $updated->rows) ? 1 : 0;
}

# The gate's snapshot lives in `settings`, one row per machine kind. A row
# written under an old hostname survives a rename, and db_select's first row was
# whichever one the index happened to return: a gate login could restore a
# session older than the one that just left. The newest row for this hostname
# wins, and the device's newest row is the fallback when the hostname is new.
sub debrief_gate_read {
	my ($device, $hostname) = @_;
	return undef unless defined $device && length $device;
	my $row;
	if (defined $hostname && length $hostname) {
		$row = &subs::db_query(
			'select value from settings where app = ? and device = ? and setting = ? order by server_time desc limit 1',
			'__DEBRIEFING__', $device, $hostname
		)->hash;
		$row = undef unless $row && defined $row->{'value'} && length $row->{'value'};
	}
	$row ||= &subs::db_query(
		'select value from settings where app = ? and device = ? order by server_time desc limit 1',
		'__DEBRIEFING__', $device
	)->hash;
	return (ref $row eq 'HASH' && defined $row->{'value'} && length $row->{'value'}) ? $row->{'value'} : undef;
}

# A house with a way back in starts gated. The paper recovery code is the
# emergency door, so a house that has one gets the padlock row, General as its
# context, and Enforce as the mode the first time this runs, then the marker
# makes it a default rather than a policy: Turn the gate off stays off across
# restarts. A fresh house with no way in is left alone, because turning its
# gate on before there is a way in would lock it out - a paper recovery code or
# an already-paired phone is that way in.
sub padlock_seed_default {
	# No database: a house that was just closed still has to reach its gate,
	# and this is the first boot call to read a row. Without the guard the
	# restart after Exit died here and the launcher restarted it forever.
	return unless &subs::database_grabber();
	# An app padlock never survives a restart. The token lives in one window;
	# a tree that has just come up has no such window, and a grant left behind
	# would let a reopened gallery, music or folders window list the sealed
	# things without a fresh print. The old house-wide secret is cleared too.
	&subs::db_query('delete from cache where context = ?', 'media_unlock');
	&subs::db_query('delete from settings where setting = ? and app in (?,?,?)', 'combo_unlock', 'gallery', 'music', 'folders');
	# A controller's panel is the only way in. It has no paired phone, passkey
	# or browser at boot, so seeding the house gate would lock the person out of
	# the panel; a computer, phone or server still starts gated.
	return if &subs::device_setter() eq 'controller';
	return if (&subs::setting_grabber({ app => '__president', setting => 'padlock_gate_initialized' }) || '') eq 'yes';
	my $recovery = &subs::db_query('select server_time from settings where app = ? and setting = ? order by server_time desc limit 1', '__president', 'recovery')->hashes->[0];
	my $paired = &subs::db_select('paired_devices', undef, { status => 'active' })->hashes->[0];
	return unless $recovery || $paired;
	my $now = &subs::rightNow();
	my $padlock = &subs::db_select('security', undef, { level => 'padlock' })->hashes->[0];
	unless ($padlock) {
		&subs::db_insert('security', { level => 'padlock', credential => '', timestamp => $now, server_time => $now, uuid => &subs::random_string_creator(30) });
	}
	# A fresh gate gets a full inactivity window: the timer needs a baseline, and
	# without one a request would read as an expired lock and shut the house.
	my $pl = &subs::db_query('select server_time from settings where app = ? and setting = ? limit 1', '__president', 'pl_time')->hashes->[0];
	unless ($pl) {
		my $window = &subs::setting_grabber({ app => 'me', setting => 'activity_timeout' }) || '-2h';
		$window = abs &subs::time_abbrev_translator($window);
		&subs::setting_setter({ app => '__president', setting => 'pl_time', value => $now + $window });
	}
	my $contexts = eval { return decode_json &subs::setting_grabber({ app => '__president', setting => 'padlock_contexts' }) } || [];
	# A row written by an older shape (or a damaged one) must not take the
	# tree down on boot; an unreadable context list simply seeds the default.
	$contexts = [] unless ref $contexts eq 'ARRAY';
	unless (scalar @{$contexts}) {
		&subs::setting_setter({ app => '__president', setting => 'padlock_contexts', value => '["general"]' });
	}
	my $mode = &subs::setting_grabber({ app => '__president', setting => 'padlock_gate' });
	unless (defined $mode && length $mode) {
		&subs::setting_setter({ app => '__president', setting => 'padlock_gate', value => 'enforce' });
	}
	&subs::setting_setter({ app => '__president', setting => 'padlock_gate_initialized', value => 'yes' });
}

# The doctor and the notifications retention pass leave a large safety copy
# beside the database (and the doctor a scratch directory). They stay part of
# the working set for a one-day warranty, then they are leftovers like any
# other. Pass the directory explicitly so the doctor can run the same expiry
# before making another copy without waiting for a restart.
our $safety_copy_warranty = 24 * 60 * 60;
sub database_safety_expire {
	my ($dir) = @_;
	$dir = &subs::database_dir() unless defined $dir && length $dir;
	my $now = time;
	my $removed = 0;
	foreach my $f ( glob("$dir/*") ) {
		next unless $f =~ m{/(?:jawnos-before-doctor-\d+\.db|jawnos\.db\.retention-\d+\.db)(?:-journal|-shm|-wal)?$};
		next if -d $f;
		my $mtime = (stat($f))[9];
		next if defined $mtime && ($now - $mtime) < $safety_copy_warranty;
		`shred -u "$f" 2>/dev/null`;
		unlink $f;
		$removed++ if !-e $f;
	}
	require File::Find;
	require File::Path;
	foreach my $d ( glob("$dir/jawnos-doctor-*") ) {
		next unless -d $d && $d =~ m{/jawnos-doctor-[A-Za-z0-9]+$};
		my $mtime = (stat($d))[9];
		next unless defined $mtime && ($now - $mtime) >= $safety_copy_warranty;
		my @files;
		File::Find::find({ no_chdir => 1, wanted => sub {
			push @files, $File::Find::name if -f $File::Find::name && !-l $File::Find::name;
		} }, $d);
		foreach my $f ( @files ) {
			`shred -u "$f" 2>/dev/null`;
			unlink $f;
		}
		File::Path::remove_tree($d);
		$removed++ if !-e $d;
	}
	return $removed;
}

# One machine, one database: anything else under database/ is an older
# database's leftover (server.enc, laptop_*.enc, a stray .db) and is discarded.
# The working set is the jawnos database and its sidecars, the factory seed, the
# schema, the jawnos backups, and a safety copy still inside its one-day
# warranty - everything else is shredded. Directories are never touched except
# an abandoned doctor scratch directory past its warranty.
sub database_tidy {
	my $dir = &subs::database_dir();
	my $backups = &subs::backups_dir();
	my $now = time;
	my $removed = &database_safety_expire($dir);
	my @gone;
	foreach my $f ( glob("$dir/*") ) {
		next if $f =~ m{/(?:jawnos\.db(?:-shm|-wal)?|schema\.sql|initial\.enc|backups)$};
		if ($f =~ m{/(?:jawnos-before-doctor-\d+\.db|jawnos\.db\.retention-\d+\.db)(?:-journal|-shm|-wal)?$}) {
			my $mtime = (stat($f))[9];
			next if defined $mtime && ($now - $mtime) < $safety_copy_warranty;
			push @gone, $f;
			next;
		}
		next if $f =~ m{/jawnos-doctor-[A-Za-z0-9]+$} && -d $f;
		push @gone, $f;
	}
	foreach my $f ( glob("$backups/*") ) {
		next if $f =~ m{/jawnos(?:_\d+)?\.enc$};
		push @gone, $f;
	}
	@gone = grep { !-d $_ } @gone;
	foreach my $f ( @gone ) {
		`shred -u "$f" 2>/dev/null`;
		unlink $f;
		$removed++ if !-e $f;
	}
	&subs::log_writer('database tidy: discarded ' . $removed . ' leftover file(s)') if $removed;
	return $removed;
}

# Adopt a pre-fixed-path install: move the database the old scan would have
# chosen, and the .enc backups beside it, into database/. Runs once, and only
# when the fixed database is missing, so pulling this build onto an existing
# machine needs no hand - the first database_grabber migrates it in place.
sub database_adopt_legacy {
	# A name change needs its own step first: a machine that already migrated into
	# the install still has database/initial.db (and initial*.enc backups) from
	# before the house took its own name, so rename those to jawnos.db /
	# jawnos*.enc. Without this the fixed path simply does not exist and the
	# machine is left with no database at all.
	my $dir_db = &subs::database_dir();
	if (-e "$dir_db/initial.db" && !-e "$dir_db/jawnos.db") {
		for my $ext ('', '-shm', '-wal') {
			rename "$dir_db/initial.db$ext", "$dir_db/jawnos.db$ext" if -e "$dir_db/initial.db$ext";
		}
	}
	my $bdir = &subs::backups_dir();
	foreach my $enc ( glob("$bdir/initial*.enc") ) {
		my $leaf = $enc;
		$leaf =~ s{.*/}{};
		$leaf =~ s/^initial/jawnos/;
		rename $enc, "$bdir/$leaf" if !-e "$bdir/$leaf";
	}

	my $dir = &subs::home($config->{'start_dir'} || '~/');
	$dir =~ s{/+$}{};
	my @dbs = grep { -s $_ > 5000 && $_ !~ /-(?:shm|wal)$/ } glob("$dir/*.db");
	return unless scalar @dbs;
	my ($legacy) = sort { (-M $b) <=> (-M $a) } @dbs;
	my $target = &subs::database_path();
	my $base = $legacy;
	$base =~ s{.*/}{};
	$base =~ s/\.db$//i;
	`mv -f "$legacy" "$target" 2>/dev/null`;
	`mv -f "$legacy-shm" "$target-shm" 2>/dev/null`;
	`mv -f "$legacy-wal" "$target-wal" 2>/dev/null`;
	my $backups = &subs::backups_dir();
	# the working database is jawnos.db now, so the legacy backups are renamed as
	# they move in (initial_<ts>.enc -> jawnos_<ts>.enc)
	foreach my $enc ( glob("$dir/$base*.enc") ) {
		my $leaf = $enc;
		$leaf =~ s{.*/}{};
		$leaf =~ s/^\Q$base\E/jawnos/;
		`mv -f "$enc" "$backups/$leaf" 2>/dev/null`;
	}
	&subs::log_writer('database adopted into the install: ' . $target);
	return $target;
}

# A fresh install ships schema.sql and the factory seed (initial.enc) but no
# database: provisioning used to be a setup script that needed the sqlite3
# command, which a Windows box does not have. Build it here instead - the seed
# first (it carries the factory defaults), the shipped schema as the fallback.
# The lock keeps a worker that races the first request from building twice.
sub database_bootstrap {
	my (%opt) = @_;
	my $dir_given = defined $opt{'dir'} && length $opt{'dir'};
	my $dir    = $dir_given       ? $opt{'dir'}      : &subs::database_dir();
	my $db     = $opt{'database'} || "$dir/jawnos.db";
	# An explicit dir keeps its old contract: the seed and schema sit in it. The
	# app's own first boot omits dir, so the database goes to the store while the
	# read-only seed and schema stay in the tree.
	my $schema = $opt{'schema'}   || ($dir_given ? "$dir/schema.sql"   : &subs::database_schema_path());
	my $seed   = $opt{'seed'}     || ($dir_given ? "$dir/initial.enc" : &subs::database_seed_path());
	return $db if -e $db && -s $db > 5000;

	require File::Path;
	File::Path::make_path($dir) unless -d $dir;
	my $lock = "$dir/.bootstrap.lock";
	open(my $lfh, '>', $lock) or return undef;
	require Fcntl;
	flock($lfh, Fcntl::LOCK_EX());
	if (-e $db && -s $db > 5000) { close $lfh; return $db }

	my $ok = 0;
	if (-e $seed && -s $seed > 100) {
		$ok = &_database_seed_from_factory($seed, $db);
	}
	unless ($ok) {
		unlink $db if -e $db;
		$ok = &_database_build_from_schema($schema, $db);
	}
	close $lfh;
	unlink $lock;
	return ($ok && -e $db && -s $db > 5000) ? $db : undef;
}

sub _database_seed_from_factory {
	my ($seed, $db) = @_;
	require JawnOS::Database::Bootstrap;
	my $splitter = $gb::universal_splitter || '--simple--split--and--whatnot--';
	my ($ok) = JawnOS::Database::Bootstrap::seed_from_factory(
		$seed, $db, splitter => $splitter);
	return $ok ? 1 : 0;
}

sub _database_build_from_schema {
	my ($schema, $db) = @_;
	require JawnOS::Database::Bootstrap;
	my ($ok) = JawnOS::Database::Bootstrap::build_from_schema($schema, $db);
	return $ok ? 1 : 0;
}

sub _database_openssl {
	require JawnOS::Database::Bootstrap;
	return JawnOS::Database::Bootstrap::openssl_path();
}

sub database_grabber {
	my $connection = shift || '';
	# A forked child inherits the parent's handle. Detach it so our exit cannot
	# close a connection the parent is still using, then dial our own below.
	if (defined $gb::database_holder->{'pid'} && $gb::database_holder->{'pid'} != $$) {
		$gb::database_holder->{'sql'}->db->dbh->{InactiveDestroy} = 1
			if defined $gb::database_holder->{'sql'};
		$gb::database_holder = {};
	}
	# One connection per process, not per call: opening the file costs about two
	# milliseconds, which every database touch of every request used to pay, while
	# a kept handle costs microseconds. Three rules keep it safe. It is only reused
	# by the process that opened it (pid). It is only reused while the same file is
	# still in place (dev+ino) - the database is shredded and replaced on leave, and
	# a handle on the old inode would quietly serve a dead file. And before it is
	# handed on, whatever the previous caller left unfinished is finished: a results
	# object that was never fetched from pins the connection's read snapshot, and
	# that is what stopped the WAL checkpointing and grew it to the size of the
	# database once. The callers here fetch their rows before making the next
	# database call, so nothing live is cut short.
	my $holder = $gb::database_holder;
	if ($holder->{'pid'} && $holder->{'pid'} == $$ && $holder->{'db'} && ($holder->{'engine'} // 'sqlite') eq 'jawnql') {
		# A jawnql connection has no SQLite handle to revalidate; the adapter and
		# its backend stay reusable for the process.
		return ($holder->{'db'}, $holder->{'database'}, $holder->{'sql'});
	}
	if ($holder->{'pid'} && $holder->{'pid'} == $$ && $holder->{'db'} && $holder->{'dbh'} && $holder->{'dev'}) {
		my @stat = stat($holder->{'database'});
		if (@stat && $stat[0] == $holder->{'dev'} && $stat[1] == $holder->{'ino'}) {
			# Only when a statement is actually abandoned: ActiveKids is a cheap
			# DBI counter, zero once every result has been fetched, while
			# visit_child_handles walks every child handle ever made on the
			# connection. The callers fetch their rows before the next call, so
			# on the common path there is nothing here to finish.
			eval { $holder->{'dbh'}->visit_child_handles(sub { my $sth = shift; $sth->finish }) }
				if $holder->{'dbh'}->{ActiveKids};
			return ($holder->{'db'}, $holder->{'database'}, $holder->{'sql'});
		}
	}
	# One machine, one database, at its fixed install path - no scan for the
	# newest .db, so a stray file can never become the database. An older build
	# kept it under start_dir, so the first run after this one adopts that.
	my $database = &subs::database_path();
	unless (-e $database && -s $database > 5000) {
		&subs::database_adopt_legacy();
		&subs::database_bootstrap() unless (-e $database && -s $database > 5000);
	}

	if ($database && -e $database && -s $database > 5000) {

		# database_grabber hands callers a JawnOS::DB adapter over the same
		# connection so every db_query/db_insert/db_update/db_delete and direct
		# CRUD path goes through the one adapter seam. The adapter opens the
		# SQLite handle from the database path itself. Slice 10 default flip:
		# with JAWNOS_JAWNQL_SOCKET configured and the daemon reachable the adapter
		# prefers jawnql; JAWNOS_DATABASE_ENGINE=sqlite is the explicit opt-out,
		# and an absent or unreachable daemon keeps the SQLite fallback.
		require JawnOS::DB;
		my $adapter = eval {
			JawnOS::DB->house_connection(
				dbfile => $database,
				engine => $ENV{'JAWNOS_DATABASE_ENGINE'},
				jawnql_socket => $ENV{'JAWNOS_JAWNQL_SOCKET'},
			)
		} || JawnOS::DB->new(dbfile => $database, engine => 'sqlite');
		my $engine = $adapter->engine;
		my $sql = $engine eq 'sqlite' ? $adapter->sqlite : undef;
		my $dbh = $engine eq 'sqlite' ? $adapter->dbh : undef;
		my $db = $adapter;
		my @stat = $engine eq 'sqlite' ? stat($database) : ();
		# The handle and its dbh are kept on the holder: the pid so a forked child
		# knows to detach rather than share it, the dbh so the reuse guard above can
		# finish its abandoned statements, and dev+ino so a replaced file is noticed.
		# A jawnql adapter keeps its engine and opens the SQLite handle lazily, so
		# no sql/dbh is touched here (slice 10 remainder, job 00001111).
		# hooks.pl also looks here to tell that a database is up.
		$gb::database_holder = {
			server_time => &subs::rightNow(),
			database => $database,
			db => $adapter,
			sql => $sql,
			dbh => $dbh,
			engine => $engine,
			pid => $$,
			dev => $stat[0],
			ino => $stat[1]
		};
		if ($engine eq 'sqlite') {
		# Wait for other writers before anything else. SQLite's default is not to
		# wait at all, so any contention surfaced as an immediate "database is locked",
		# and even reading the journal mode below can meet a writer. Each is eval'd
		# because a transient lock must not take the request down with it.
		eval { $db->query('PRAGMA busy_timeout=15000;'); };
		eval { $db->query('PRAGMA synchronous=NORMAL;'); };
		# WAL is a property of the file rather than of the connection, so it only has
		# to be set once - it is already on for an existing database, and re-issuing
		# it every dial just took a write lock for nothing.
		eval {
			my $row = $db->query('PRAGMA journal_mode;')->hashes->[0] || {};
			$db->query('PRAGMA journal_mode=WAL;') if (($row->{'journal_mode'} || '') ne 'wal');
		};
		# The rest of the tuning only makes sense on a handle that lives past one
		# call: a page cache, sorts in memory, a read-only mapping of the file, and
		# a cap on the WAL. A handheld runs a score of these handles at once, so it
		# gets a smaller cache and mapping than a server: the 8MB/128MB pair cost a
		# tablet ~150MB of page cache across its workers that it never warms.
		my $mobile = &device_setter() eq 'mobile';
		eval { $db->query('PRAGMA cache_size=' . ($mobile ? -2000 : -8000) . ';'); };
		eval { $db->query('PRAGMA temp_store=MEMORY;'); };
		eval { $db->query('PRAGMA mmap_size=' . ($mobile ? 33554432 : 134217728) . ';'); };
		# Keep the write-ahead log small. A checkpoint that resets the WAL truncates
		# the file to this many bytes, so the cap IS the steady-state size - at 32MB
		# every machine carried a 32MB -wal beside its database (the health read
		# reports it now). 4MB matches the ~1000-page autocheckpoint, so the file is
		# reclaimed often without being truncated to nothing on every write.
		eval { $db->query('PRAGMA journal_size_limit=4194304;'); };
		return ($db,$database,$sql);
		}
	}
	$gb::database_holder = {};
	return (undef,undef,undef);
}

sub dbs_insert {
  # Legacy name kept for the device scripts: inserts used to be posted through
  # the memory mirror's socket, and now they go straight to the database.
  my $success = &db_insert(@_);
  return $success ? $success->last_insert_id : undef;
}

sub construct_uuid {
	my ($app) = @_;
	return '' unless defined $app && length $app;
	return $construct_uuid_memo{$app} if $construct_uuid_memo{$app};
	my $uuid = &setting_grabber({ app => $app, setting => 'construct_uuid', device => 'all' });
	return $construct_uuid_memo{$app} = $uuid if defined $uuid && length $uuid;
	my $person = eval { &db_query('select uuid from people where app = ? limit 1', $app)->hashes->[0] };
	$uuid = $person->{'uuid'} if $person && $person->{'uuid'};
	unless (defined $uuid && length $uuid) {
		my $row = eval { &db_query("select value from settings where app=? and setting='uuid' order by server_time asc limit 1", $app)->hashes->[0] };
		$uuid = $row->{'value'} if $row && $row->{'value'};
	}
	$uuid = substr(&sha256_hex('jawnos-construct' . "\x1f" . $app), 0, 25) unless defined $uuid && length $uuid;
	&setting_setter({ app => $app, setting => 'construct_uuid', device => 'all', value => $uuid });
	return $construct_uuid_memo{$app} = $uuid;
}

sub db_insert {
	my $table = shift;
	my $data = shift;
	%setting_memo = () if ($table // '') eq 'settings';
	# An appointment names its construct by both the label and the stable id, so
	# a later rename (or two same-named constructs) never confuses the row.
	if ($table eq 'appointments' && !defined $data->{'app_uuid'} && defined $data->{'app'} && length $data->{'app'}) {
		$data->{'app_uuid'} = &construct_uuid($data->{'app'});
	}
	# What started this appointment, so the clothesline can tell the person's own
	# step from a task's checkbox or a default option. Stamped only when the row
	# does not carry its own answer: a synced row keeps the origin it was written
	# with.
	if ($table eq 'appointments' && defined $subs::appointment_source && length $subs::appointment_source
		&& (!defined $data->{'source'} || !length $data->{'source'})) {
		$data->{'source'} = $subs::appointment_source;
	}
	$data->{'ost'} = $data->{'ost'} || &rightNow();
	$data->{'server_time'} = $data->{'server_time'} ? $data->{'server_time'} : $data->{'ost'};
	$data->{'uuid'} = &random_string_creator(15) unless $data->{'uuid'};
	my ($db,$database,$sql) = &database_grabber();
	return unless $db;
	my $success;
	my $count = 0;
	# Whether the insert landed is the insert's own row count, not
	# last_insert_id: a refused write answers zero rows while last_insert_id
	# is either zero on a fresh connection or, worse, the *previous* insert's
	# id - which is how a refused write came back looking like a success and
	# was retried until the driver had complained twenty-five times. A retry
	# is for a statement that would not run at all, and it stays bounded.
	until ($success || $count >= 25) {
		my $results = eval { return $db->insert($table, $data); };
		if ($@) {
			# A refused insert used to vanish here: the caller's eval caught the
			# die, the row simply did not arrive, and a merge reported a table as
			# complete. Name the table and the reason instead.
			#
			# Except for `settings`: log_writer persists the log as a settings
			# row, so logging a refused settings insert calls straight back into
			# setting_setter -> db_insert with no base case. A fixture whose
			# settings table refused the row grew without bound and wedged the
			# landing queue (2026-12). A refused settings write cannot be
			# reported through settings; return it to the caller's own handling.
			&log_writer('db_insert ' . $table . ' failed: ' . ($@ =~ s/\s+/ /gr))
				unless $table eq 'settings';
		}
		if ($results && $results->rows) {
			$success = $results;
		}
		elsif ($results) {
			# the statement ran and was refused; asking again will not help
			last;
		}
		$count++;
	}
	if ($success) {
		my $fts_free = $ENV{JAWNOS_FTS_TRIGGER_FREE};
		$fts_free = eval { &subs::setting_grabber({ app => '__president', setting => 'legacy_fts_trigger_free' }) } unless $fts_free;
		if ($fts_free && ($table // '') =~ /^(notes|appointments)$/) {
			my $rowid = eval { $success->last_insert_id };
			$rowid = eval { $db->dbh->last_insert_rowid } unless defined $rowid;
			if (defined $rowid) {
				eval { &subs::legacy_fts_maintain('insert', $table, { row => { %$data }, rowid => $rowid }) };
			}
		}
	}
	&db_cache_updater($table, $data);
	return $success;
}

sub db_query {
	my $query = shift;
	my @params = @_;
	my ($db,$database,$sql) = &database_grabber();

	return eval { return $db->query($query, @params)  } if $db;
}

# The Sys panel's database totals: one row per table, ordered by name. A table
# whose pages SQLite cannot read answers no count at all, and the old inline
# dereference turned that into a 500 for the whole panel - one damaged table hid
# every other total and the repair that would fix it. Such a table still gets a
# row, marked unreadable, and the rest of the panel loads. Doctor, in Enc, is the
# repair; this only keeps its diagnosis visible.
sub database_table_stats {
	my $tables = &db_query("select name from sqlite_master where type = 'table' order by name");
	my @stats;
	foreach my $row ( @{ ($tables ? $tables->hashes : []) || [] } ) {
		my $name = $row->{'name'};
		next unless defined $name && length $name;
		my $ident = $name;
		$ident =~ s/"/""/g;
		my $results = eval { &db_query('select count(*) from "' . $ident . '"') };
		my $hash = $results ? eval { $results->hash } : undef;
		my $count = (ref $hash eq 'HASH' && defined $hash->{'count(*)'}) ? $hash->{'count(*)'} : undef;
		my %stat = (
			formatted_table => &format_name($name),
			table => $name,
		);
		if (defined $count) { $stat{'count'} = $count }
		else { $stat{'unreadable'} = 1 }
		push @stats, \%stat;
	}
	return \@stats;
}

# The rows from a query as a plain arrayref of hashes - what db_query's
# ->hashes gives back, but over the shared handle with a statement cache and
# without the Mojo::SQLite::Results object and its per-call finalize. The hot
# readers (log_reader's per-poll selects) only ever ask for ->hashes, and that
# wrapper was a measurable slice of the poll. Anything needing more of the
# Results API still goes through db_query.
sub db_raw {
	my $query = shift;
	my @params = @_;
	my ($db) = &database_grabber();
	return [] unless $db;
	# On the jawnql engine there is no DBI handle to prepare on: the same
	# read goes through the adapter's IR query path instead.
	if ($db->can('engine') && $db->engine ne 'sqlite') {
		my $res = eval { $db->query($query, @params) };
		return [] unless $res;
		return [ map { +{ %$_ } } @{ $res->hashes } ];
	}
	my $sth = eval { $db->dbh->prepare_cached($query) };
	return [] unless $sth;
	# Mojo::SQLite tolerated a bind count that did not match the placeholders
	# (some call sites interpolate a value into the SQL and then pass it as a bind
	# too, and one builds one clause too many); a direct execute fails on either
	# mismatch. Trim extras and NULL-fill any shortfall so the result matches what
	# the same SQL returned through db_query.
	my $n = $sth->{NUM_OF_PARAMS};
	if (defined $n) {
		splice(@params, $n) if @params > $n;
		push @params, undef while @params < $n;
	}
	return [] unless eval { $sth->execute(@params); 1 };
	my $rows = eval { $sth->fetchall_arrayref({}) };
	# finish it: a statement left active pins the connection's read snapshot in
	# SQLite, so later reads would see the world as it was here, not as it is
	eval { $sth->finish };
	return $rows || [];
}

# db_raw's fresh twin: the same read, but on a freshly prepared statement, so it
# cannot inherit a cached handle that a dead request left executed-but-unfetched
# - such a handle answers 0 rows to every later read of the same SQL, and the
# mailbox threads hit exactly that. A fresh prepare costs microseconds, which
# the once-per-render readers can spare; the per-poll hot paths stay on db_raw.
sub db_fresh {
	my $query = shift;
	my @params = @_;
	my ($db) = &database_grabber();
	return [] unless $db;
	# The jawnql engine has no fresh DBI statement to prepare either; its
	# adapter query is the fresh twin there.
	if ($db->can('engine') && $db->engine ne 'sqlite') {
		my $res = eval { $db->query($query, @params) };
		return [] unless $res;
		return [ map { +{ %$_ } } @{ $res->hashes } ];
	}
	my $sth = eval { $db->dbh->prepare($query) };
	return [] unless $sth;
	my $n = $sth->{NUM_OF_PARAMS};
	if (defined $n) {
		splice(@params, $n) if @params > $n;
		push @params, undef while @params < $n;
	}
	return [] unless eval { $sth->execute(@params); 1 };
	my $rows = eval { $sth->fetchall_arrayref({}) };
	eval { $sth->finish };
	return $rows || [];
}

# A write or delete with no usable key is not a row write: SQL::Abstract
# matches every row when the only condition is undef. A settings backfill once
# updated by `id` (null on every row) and wrote one value over 43k rows; this
# is the general gate that refused that shape before it could run.
sub db_write_key_ok {
	my ($params) = @_;
	return 1 unless ref $params eq 'HASH';
	my @keys = keys %{$params};
	return 0 unless @keys;
	return scalar grep { defined $params->{$_} } @keys;
}

sub db_update {
	my $table = shift;
	my $data = shift;
	my $params = shift;
	unless (&db_write_key_ok($params)) {
		my $where = ref $params eq 'HASH' ? join(',', sort keys %{$params}) : '';
		&log_writer('db_update refused ' . ($table // '?') . ': no defined key'
			. ($where ne '' ? ' (' . $where . ')' : ''));
		return 0;
	}
	%setting_memo = () if ($table // '') eq 'settings';
	# A stop or a cancel passes the request's own source, which on a plain press
	# is empty. An empty value is not an answer: keep the origin the row was
	# written with rather than erasing it.
	delete $data->{'source'} if ($table // '') eq 'appointments' && !defined $data->{'source'};
	my ($db,$database,$sql) = &database_grabber();
	$data->{'server_time'} = &subs::rightNow() unless $data->{'server_time'};
	my $fts_old;
	my $fts_free = $ENV{JAWNOS_FTS_TRIGGER_FREE};
	$fts_free = eval { &subs::setting_grabber({ app => '__president', setting => 'legacy_fts_trigger_free' }) } unless $fts_free;
	if ($fts_free && ref $params eq 'HASH' && ($table // '') =~ /^(notes|appointments)$/) {
		$fts_old = eval { &subs::legacy_fts_old_rows($table, $params) };
	}
	&db_cache_updater($table, $params);
	if ($db) {
		my $res = $db->update($table, $data, $params);
		if (ref $fts_old eq 'ARRAY' && @$fts_old && $res && $res->can('rows') && $res->rows) {
			eval { &subs::legacy_fts_maintain('update', $table, { old_rows => $fts_old, data => $data }) };
		}
		return $res;
	}
	return;
}

sub dbs_update {
  # Straight to the database now; the memory mirror is retired.
  return &db_update(@_);
}

sub dbs_delete {
  # Straight to the database now; the memory mirror is retired.
  return &db_delete(@_);
}

sub db_delete {
	my $table = shift;
	my $params = shift;
	unless (&db_write_key_ok($params)) {
		my $where = ref $params eq 'HASH' ? join(',', sort keys %{$params}) : '';
		&log_writer('db_delete refused ' . ($table // '?') . ': no defined key'
			. ($where ne '' ? ' (' . $where . ')' : ''));
		return 0;
	}
	%setting_memo = () if ($table // '') eq 'settings';

	my ($db,$database,$sql) = &database_grabber();
	my ($lid,$success);
	my $fts_old;
	my $fts_free = $ENV{JAWNOS_FTS_TRIGGER_FREE};
	$fts_free = eval { &subs::setting_grabber({ app => '__president', setting => 'legacy_fts_trigger_free' }) } unless $fts_free;
	if ($db) {
		if ($table && ref $params eq ref {}) {
			if ($fts_free && ($table // '') =~ /^(notes|appointments)$/) {
				$fts_old = eval { &subs::legacy_fts_old_rows($table, $params) };
			}
			$success = $db->delete($table, $params);
			if (ref $fts_old eq 'ARRAY' && @$fts_old && $success) {
				eval { &subs::legacy_fts_maintain('delete', $table, { old_rows => $fts_old }) };
			}
		}
		else {
		}
	}
	&db_cache_updater($table, $params);
	return $success;
}

sub db_select {
	my $table = shift;
	my $columns = shift;
	my $params = shift;
	my $filters = shift;
	my ($db,$database,$sql) = &database_grabber();
	return unless $db;

	# SQL::Abstract re-derives the same statement on every call (hundreds of
	# microseconds), while almost every caller asks for one table, a flat hash of
	# scalar conditions, and no ORDER BY. Build that statement directly. Anything
	# this cannot express exactly - a $filters/ORDER BY, a ref condition value
	# (IN, operators), a non-identifier name, or a non-hash $params - falls
	# through to SQL::Abstract unchanged.
	if (!$filters && defined $table && $table =~ /^[A-Za-z_][A-Za-z0-9_]*$/) {
		my $ok = 1;
		my @bind;
		my $where = '';
		if (defined $params && !(!ref($params) && $params eq '')) {
			if (ref($params) eq 'HASH') {
				my @w;
				foreach my $k (sort keys %{$params}) {
					my $v = $params->{$k};
					if (ref $v || $k !~ /^[A-Za-z_][A-Za-z0-9_]*$/) { $ok = 0; last; }
					if (defined $v) { push @w, qq{"$k" = ?}; push @bind, $v; }
					else { push @w, qq{"$k" is null}; }
				}
				$where = ' where ( ' . join(' and ', @w) . ' )' if $ok && @w;
			}
			else { $ok = 0; }
		}
		my $cols = '*';
		if ($ok && defined $columns) {
			if (ref($columns) eq 'ARRAY') {
				my @c;
				foreach my $col ( @{$columns} ) {
					if (ref $col || $col !~ /^[A-Za-z_][A-Za-z0-9_]*$/) { $ok = 0; last; }
					push @c, qq{"$col"};
				}
				$cols = join(', ', @c) if $ok;
			}
			# a scalar $columns is handed through unquoted, exactly as
			# SQL::Abstract does (it is how callers pass an expression); an empty
			# one means every column there too
			elsif (!ref($columns)) { $cols = length($columns) ? $columns : '*'; }
			else { $ok = 0; }
		}
		return $db->query('select ' . $cols . ' from "' . $table . '"' . $where, @bind) if $ok;
	}

	return $db->select($table,$columns,$params,$filters);
}

# A raw-SQL fast path for the common db_select shape: one table, equality
# filters, and IS NULL for an undef value. SQL::Abstract was a measurable slice
# of a settings read (it re-derives the same WHERE every call). Anything richer
# - a ref filter value, or a $filters argument - falls back to db_select, so
# behaviour is unchanged.
sub db_select_simple {
	my ($table, $columns, $params, $filters) = @_;
	return &db_select($table, $columns, $params, $filters)
		if $filters || !$params || ref($params) ne 'HASH' || grep { ref $params->{$_} } keys %{$params};
	my (@w, @v);
	foreach my $k (sort keys %{$params}) {
		if (defined $params->{$k}) { push @w, "$k = ?"; push @v, $params->{$k}; }
		else { push @w, "$k is null"; }
	}
	my $cols = ref($columns) eq 'ARRAY' ? join(', ', @{$columns}) : (defined $columns ? $columns : '*');
	my $sql = 'select ' . $cols . ' from ' . $table;
	$sql .= ' where ' . join(' and ', @w) if @w;
	return &db_query($sql, @v);
}

sub db_close {

}

sub db_cache_updater {
	return;
	my ($table,$data) = @_;
	if ($table eq 'appointments') {
		if ($data->{'app'} && $data->{'uuid'}) {
			&subs::subprocessor(sub {
				Mojo::IOLoop->reset;
				&subs::db_delete('cache', { app => $data->{'app'} });
				&Manager::centre_view_grabber({ c => &subs::controller_builder(), app => $data->{'app'}, timestamp => &subs::rightNow(), resetting => 'yes' });
			}, { name => 'db cache updater' });
		}
	}
}

# ---- theme surfaces -----------------------------------------------------------
# Windows and panels should read as a step away from the page background, in a
# grey that still carries a hint of the theme's hue. These helpers turn a theme
# background colour into the --panel/--panel-2/--ink values the CSS uses.
sub _rgb_to_hsl {
	my ($r, $g, $b) = map { $_ / 255 } @_;
	my $max = $r > $g ? ( $r > $b ? $r : $b ) : ( $g > $b ? $g : $b );
	my $min = $r < $g ? ( $r < $b ? $r : $b ) : ( $g < $b ? $g : $b );
	my $l = ($max + $min) / 2;
	my ($h, $s) = (0, 0);
	if ($max != $min) {
		my $d = $max - $min;
		$s = $l > 0.5 ? $d / (2 - $max - $min) : $d / ($max + $min);
		if ($max == $r) { $h = ($g - $b) / $d + ($g < $b ? 6 : 0); }
		elsif ($max == $g) { $h = ($b - $r) / $d + 2; }
		else { $h = ($r - $g) / $d + 4; }
		$h *= 60;
	}
	return ($h, $s, $l);
}

sub _hsl_to_hex {
	my ($h, $s, $l) = @_;
	# Perl's % truncates its operands to integers: (($h/60) % 2) would throw the
	# hue's fraction away, collapse the interpolation and turn a blue into a cyan
	# (the JS mirror jawnosHslToHex uses a float %, so server and client panels
	# disagreed). Do the fractional wrap by hand.
	$h -= 360 * int($h / 360);
	$h += 360 if $h < 0;
	my $c = (1 - abs(2 * $l - 1)) * $s;
	my $seg = $h / 60;
	$seg -= 2 * int($seg / 2);
	my $x = $c * (1 - abs($seg - 1));
	my $m = $l - $c / 2;
	my ($r, $g, $b);
	if ($h < 60) { ($r, $g, $b) = ($c, $x, 0); }
	elsif ($h < 120) { ($r, $g, $b) = ($x, $c, 0); }
	elsif ($h < 180) { ($r, $g, $b) = (0, $c, $x); }
	elsif ($h < 240) { ($r, $g, $b) = (0, $x, $c); }
	elsif ($h < 300) { ($r, $g, $b) = ($x, 0, $c); }
	else { ($r, $g, $b) = ($c, 0, $x); }
	return sprintf('#%02X%02X%02X', map { int(($_ + $m) * 255 + 0.5) } ($r, $g, $b));
}

# jawnql slice 0b: optional sealed-SQLite stopgap (owner go-ahead 2026-12-29,
# docs/jawnql.md decision 12). Scheduled recovery snapshots already seal to
# backups/jawnos_<ms>.enc under the house key (records_backup_now). This is the
# opt-in companion for a plaintext database COPY the low-level/setup/maintenance
# path leaves behind (backup_database output, an export, a safety copy): seal it
# to a house-key .enc and remove the plaintext. Default off; the live WAL file is
# never sealed in place - outer encryption of an open multi-process SQLite file
# is unsafe and is the native jawnql engine's job (slice 1/6/9). SQLite fallback.
sub database_stopgap_enabled {
	my $v = eval { &subs::setting_grabber({ app => 'misc', setting => 'database_seal_stopgap' }) };
	# Owner go-ahead 2026-12-29: the copy-sealing stopgap ships enabled; an explicit
	# '0'/'off'/'no' opts out. Unset/unreadable stays on; the seal wrapper itself falls
	# back to leaving the plaintext copy when there is no house key or openssl.
	return 0 if defined $v && length $v
		&& ( $v eq '0' || $v eq 'off' || $v eq 'no' );
	return 1;
}

# Seal one existing plaintext DB copy with the house key and shred the original.
# Returns the sealed path, or undef when the stopgap is off, there is no house
# key, the file is missing, or sealing fails. Never dies on the request path.
sub database_seal_copy_stopgap {
	my ($plain_path, $enc_path) = @_;
	return undef unless &database_stopgap_enabled();
	return undef unless defined $plain_path && length $plain_path && -e $plain_path;

	my $secret = eval { &suds_grabber() };
	unless (defined $secret && length $secret) {
		&log_writer('database stopgap: no house key, copy left unsealed: ' . $plain_path);
		return undef;
	}

	my $standard = eval { &subs::setting_grabber({ app => 'misc', setting => 'encryption_standard' }) }
		|| 'aes-256-ctr';
	$enc_path = $plain_path . '.enc' unless defined $enc_path && length $enc_path;

	my ($ok, $reason) = eval {
		require JawnOS::Database::Bootstrap;
		JawnOS::Database::Bootstrap::seal_backup_file(
			$plain_path, $enc_path, $secret, $standard, 1);
	};
	if ($ok) {
		&log_writer('database stopgap: sealed plaintext copy to ' . $enc_path);
		return $enc_path;
	}
	&log_writer('database stopgap: seal failed for ' . $plain_path . ': '
		. ($reason || $@ || 'unknown error'));
	return undef;
}

1;
