#!/usr/bin/perl
package subs;

# Render: extracted from subroutines.pl (package subs). Loaded on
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
use Fcntl qw(:flock O_CREAT O_EXCL O_WRONLY);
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

our $config;
our $database;
our $device;
our $gb;
our $log;

# The legacy bootstrap read these with `cat`, which contributed nothing when a
# path was a directory or unreadable. Keep that tolerance: the identity
# migration runs at boot, and File::Slurp::read_file can die where the shell
# returned ''.
sub _slurp_or_empty {
	my ($path) = @_;
	return '' unless defined $path && length $path;
	my $text = eval { read_file($path) };
	return defined $text ? $text : '';
}

# The cache policy for a static asset. A window draws about fifty icons,
# template pictures and cursors, and a blanket no-cache made every open
# revalidate every one: a phone paid a round trip per icon before the window felt
# painted. These files change only with a release or a replaced file, so a short
# max-age serves a session's opens from cache while a replacement still reaches
# the screen on the next page. Scripts and styles keep the deliberate
# revalidation - the bundle rebuilds from their mtimes, so they must be checked.
sub static_cache_control {
	my ($path) = @_;
	return 'private, max-age=300, must-revalidate'
		if defined $path && $path =~ m{^/(?:icons|images|cursors)/};
	return 'no-cache, max-age=0, must-revalidate';
}

sub render_signature {
	my $device = &device_setter();
	my $config = &config_reader();
	# The active theme's own dressing belongs in the signature: two themes can
	# share an icon set and still paint their surfaces from different ramps, and
	# a window rendered under the old ramp must not come back from the cache.
	# theme_state() is memoised on the same short TTL as icon_set(), so this adds
	# no query to a warm render.
	my ( $theme_dark, undef, $theme_bg, $theme_bundle ) = &theme_state();
	my @theme_parts = ( $theme_dark, $theme_bg );
	if (ref $theme_bundle eq 'HASH') {
		push @theme_parts, map { $theme_bundle->{$_} } qw/scheme texture font corner accent background panel window/;
	}
	# the version is part of the signature so every release (each push bumps it)
	# discards cached appointment renders - without it a template change to an
	# appointment window would sit behind a cache row that matched forever
	my @parts = ( &icon_set() || '', &jawn_version(), join '|', map { defined $_ ? $_ : '' } @theme_parts );
	foreach my $k ( @gb::misc_settings ) {
		push @parts, $k . '=' . ($config->{$device}->{$k}->{'background_colour'} || '');
	}
	return join '|', @parts;
}

sub typesetter {
	my $app = shift;
	my $save = shift;
	my $type = 'idea';
	my $movement = '';
	my $last_word = (split '_', $app)[-1];
	my $first_word = (split '_', $app)[0];
	my $type_saved = 0;
	$last_word =~ s/[0-9]$//gi;
	$first_word =~ s/[0-9]$//gi;
	if ($last_word !~ /^!/ && grep { lc $last_word eq $_ } keys %{$gb::pos}) {
		my @app = split '_', $app;
		pop @app unless scalar @app == 1;
		$app = join '_', @app;
		$type = $last_word;
		$type_saved = 1;
	}
	elsif ($last_word =~ /^!/) {
		my @app = split '_', $app;
		$last_word = pop @app;
		$last_word =~ s/^!//gi;
		push @app, $last_word;
		$app = join '_', @app;
	}
	elsif ( my $default_pos = &subs::setting_grabber({ app => 'me', setting => 'pos' }) ) {
		$type = $default_pos;
	}
	if ($first_word !~ /^!/ && grep { lc $first_word eq $_ } @gb::movements) {
		my @app = split '_', $app;
		shift @app unless scalar @app == 1;
		$app = join '_', @app;
		$movement = $first_word;
	}
	elsif ($first_word =~ /^!/) {
		my @app = split '_', $app;
		$first_word = shift @app;
		$first_word =~ s/^!//gi;
		unshift @app, $first_word;
		$app = join '_', @app;
	}
	if ($type_saved == 1 && $save ne 'no') {
		&subs::setting_setter({ app => $app, setting => 'pos', value => $type });
	}
	return ($app,$type,$movement);
}

sub setting_initializer {
	my ($app,$timestamp) = @_;
	my $returner;
	$app = &unformat_name($app);
	my ($db,$database) = &database_grabber();
	my $server_time = &rightNow();
	my $type;
	($app,$type) = &typesetter($app);
	my $counter = &subs::db_query('select count(*) from appointments where app=?', $app);
	my $count = $counter->hash->{'count(*)'};
	# Every device class's rows for the app, not only this machine's. A new
	# device that opens an app the house already knows must adopt the value the
	# house holds instead of writing its born default: a seeded default carries
	# a fresh server_time and would otherwise overwrite the real value on the
	# next sync (navigation 'none' reset walk's and driving's interval this way).
	# Only the born bundle is read: some app settings hold multi-megabyte blobs,
	# and none of them is a default.
	my @seed_settings = qw/colour dark_colour worth visible permanent pos duration currency unit cost enc public warranty notification_text schedule uuid navigation/;
	my $seed_in = join ',', ('?') x scalar @seed_settings;
	my $res = &db_query('select * from settings where app=? and setting in (' . $seed_in . ') order by cast(server_time as integer) desc',$app,@seed_settings);
	my $re = $res->hashes;

	my $aka = &db_query('select * from settings where setting = ? and value like ?', 'aka', '%' . $app . '%')->hashes;

	if ( $count == 0 && scalar @{$aka} > 0 ) {
		foreach my $ak ( @{$aka} ) {
			if (exists $ak->{'value'}) {
				my @a = split ',', $ak->{'value'};
				foreach my $o ( @a ) {
					$o = &subs::unformat_name($o);
					if ($o eq $app) {
						$app = &subs::unformat_name($ak->{'app'});
						$res = &db_query('select * from settings where app=? and setting in (' . $seed_in . ') order by cast(server_time as integer) desc',$app,@seed_settings);
						$re = $res->hashes;
						last;
					}
				}
			}
		}
	}
	my $me_settings = &subs::settings_grabber({ app => 'me' });

	my $colour = '#' . &random_colour_grabber();

	$returner->{'app'} = $app;
	my $settings = {
		'colour' => $colour,
		'dark_colour' => &dark_colour_for($colour),
		'worth' => $me_settings->{'worth'},
		'visible' => 'public',
		'permanent' => 'checked',
		'pos' => $type,
		'duration' => $me_settings->{'duration'},
		'currency' => $me_settings->{'currency'},
		'unit' => $me_settings->{'unit'},
		'cost' => 0,
		'enc' => 'on',
		'public' => 'off',
		'warranty' => $me_settings->{'warranty'},
		'notification_text' => &subs::format_name($app),
		'schedule' => 'once',
		'uuid' => &random_string_creator(25),
		'navigation' => 'none'
	};

	foreach my $s (keys %{$settings}) {
		# A warranty is one value for the house, so what matters is whether the
		# house row exists. When it does not, an older build's per-device row is
		# adopted as the value instead of seeding the 'me' default over it.
		my $house_warranty = ($s eq 'warranty');
		my @seen;
		my $adopted = 0;
		if ($house_warranty) {
			@seen = @{ &db_query('select * from settings where app = ? and setting = ? and device = ?', $app, 'warranty', &warranty_device())->hashes || [] };
		}
		else {
			my @all_seen = grep { $_->{'setting'} eq $s } @{$re};
			@seen = grep { (($_->{'device'} // '') eq $device) } @all_seen;
			# This class holds none, but another class does: adopt that value
			# instead of giving birth to a default here.
			if (!scalar @seen && scalar @all_seen) {
				@seen = ( $all_seen[0] );
				$adopted = 1;
			}
		}

		unless ( scalar @seen > 0 ) {
			my $value = $settings->{$s};
			my $seed = 'yes';
			if ($house_warranty) {
				my $legacy = &db_query('select * from settings where app = ? and setting = ? order by cast(server_time as integer) desc limit 1', $app, 'warranty')->hashes || [];
				if (scalar @{$legacy} && defined $legacy->[0]->{'value'} && length $legacy->[0]->{'value'}) {
					$value = $legacy->[0]->{'value'};
					$seed = $legacy->[0]->{'seed'};
				}
			}
			my $pen = {
				app => $app,
				timestamp => &subs::rightNow(),
				setting => $s,
				value => $value,
				server_time => &subs::rightNow(),
				device => ($house_warranty ? &warranty_device() : $device),
				uuid => &random_string_creator(20)
			};
			$pen->{'seed'} = $seed if defined $seed;
			&db_insert('settings', $pen);
			$returner->{$s} = $value;
		}
		else {
			my $set = $seen[0];
			$returner->{$s} = $set->{'value'};
			if ($adopted) {
				# Copy the house value onto this machine's class, so the app
				# uses it now rather than waiting for the first settings sync.
				# Carry the mark too: adopting another machine's born default
				# must not turn it into a choice that can overwrite a real value.
				my $adopt = {
					app => $app,
					timestamp => &subs::rightNow(),
					setting => $s,
					value => $set->{'value'},
					server_time => &subs::rightNow(),
					device => $device,
					uuid => &random_string_creator(20)
				};
				$adopt->{'seed'} = $set->{'seed'} if defined $set->{'seed'};
				&db_insert('settings', $adopt);
			}
			elsif (scalar @seen > 1) {
				#unshift @seen;
				foreach my $s ( @seen ) {
					&subs::db_delete('settings', { app => $app, uuid => $s->{'uuid'} });
					&subs::deletion_registration({ table => 'settings', app => $app, uuid => $s->{'uuid'}, scope => 'single', server_time => $s->{'server_time'} });
				}
			}
		}
	}
	return $returner;
};

sub signatorial_establisher {
	my $context = shift // '';
	my $designer = ($context eq 'designer');

	# One session key for the whole tree, chosen once and kept. A Mojolicious
	# session cookie is signed with this key, so a key that differs between
	# workers - or between boots - makes every existing cookie invalid and sends
	# the person back to the sign-in screen.
	#
	# ~/.president/session_secret is the choice the first boot made. It is
	# consulted before anything is derived, so a later boot never reads the image
	# or the config at all: the key cannot drift when the signatorial image comes
	# and goes (it lives on external storage on Android, which is not readable at
	# every worker boot, and deriving per boot flipped the key between the image's
	# md5 and the deterministic fallback - the daily sign-in).
	my $pinned = &session_secret_read();
	if (defined $pinned && !$designer) {
		# A key written by an older build is the public derivation; rotate it
		# once, now, so a known signatorial cannot sign a session.
		$pinned = &session_secret_rotate_legacy($pinned);
		$gb::secret_maker = [ $pinned ];
		return $pinned;
	}

	# The derivation is unchanged: the signatorial image's bytes when the image is
	# readable, else the deterministic fallback (the configured path). This runs
	# once in the tree's life; every boot after the first reads the file above.
	my ($derived, $from_image);
	if ($config->{'signatorial'} && -e $config->{'signatorial'}) {
		my $j = &subs::home($config->{'signatorial'});
		my $checksum = encode_base64(&_slurp_or_empty($j));
		$derived = md5_sum $checksum;
		$from_image = 1;
	}
	else {
		$derived = md5_sum('signatorial:' . ($config->{'signatorial'} || 'jawnos'));
	}

	# The designer asks for the ingredient a legacy identity migration hashed,
	# not for the session key; that caller keeps exactly what it counted on
	# (the image's md5, or nothing when the image is unreadable).
	my $ingredient = $from_image ? $derived : undef;

	my $secret = &session_secret_pin($derived);
	if (defined $secret && length $secret) {
		$gb::secret_maker = [ $secret ];
		return $designer ? $ingredient : $secret;
	}

	# A home that cannot hold the file (read-only, permissions) must never make
	# the tree unbootable. It must not fall back to a key derived from public
	# data either: anyone who knows the signatorial could then forge a session.
	# Use a private key in this boot's temp dir - shared by its workers, 0600,
	# and gone on a reboot, which only asks people to sign in again.
	my $boot_key = &session_secret_boot_key();
	$gb::secret_maker = [ $boot_key ];
	return $designer ? $ingredient : $boot_key;
}

# The fallback key when ~/.president/session_secret cannot be written: a random
# key in the boot's temp dir, created 0600 and read back by the other workers of
# this boot. It is never derived from anything public, and it does not outlive
# the boot (a restart rotates it, and people sign in again).
sub session_secret_boot_key {
	require File::Spec;
	require Fcntl;
	$gb::tmp_dir = File::Spec->tmpdir unless defined $gb::tmp_dir && length $gb::tmp_dir;
	my $file = File::Spec->catfile($gb::tmp_dir, 'jawnos_session_secret.' . ($< // 0));
	if (-e $file) {
		my $key = &_slurp_or_empty($file);
		$key =~ s/\s+\z//;
		return $key if $key =~ /^[0-9a-f]{32}$/;
	}
	require Crypt::PRNG;
	my $key = unpack 'H*', Crypt::PRNG::random_bytes(16);
	if (sysopen(my $fh, $file, Fcntl::O_WRONLY() | Fcntl::O_CREAT() | Fcntl::O_EXCL(), 0600)) {
		print $fh $key;
		close $fh;
		return $key;
	}
	# A racing worker won the create: read what it wrote.
	my $again = &_slurp_or_empty($file);
	$again =~ s/\s+\z//;
	return $again if $again =~ /^[0-9a-f]{32}$/;
	return $key;
}

sub session_secret_file {
	return &home('~/.president/session_secret');
}

# A key an older build wrote is md5 of the signatorial image (or of the public
# signatorial string). Anyone who knows that value can sign a session cookie.
# Replace such a key with a random one, once, guarded by an exclusive lock so
# the boot's workers agree on the winner.
sub session_secret_rotate_legacy {
	my ($pinned) = @_;
	my $file = &session_secret_file();
	return $pinned unless defined $pinned && defined $file && length $file;
	my @legacy;
	if ($config->{'signatorial'} && -e $config->{'signatorial'}) {
		my $j = &subs::home($config->{'signatorial'});
		push @legacy, md5_sum(encode_base64(&_slurp_or_empty($j)));
	}
	push @legacy, md5_sum('signatorial:' . ($config->{'signatorial'} || 'jawnos'));
	return $pinned unless grep { $_ eq $pinned } @legacy;

	require Fcntl;
	my $lock = $file . '.rotate';
	# A rotation killed mid-write leaves its lock; after a minute it is stale.
	unlink $lock if -e $lock && (time() - ((stat $lock)[9] // 0)) > 60;
	my $lh;
	unless (sysopen($lh, $lock, Fcntl::O_WRONLY() | Fcntl::O_CREAT() | Fcntl::O_EXCL(), 0600)) {
		# Another worker is rotating: wait for the new key it writes.
		for my $attempt (1 .. 50) {
			my $now = &session_secret_read();
			return $now if defined $now && !grep { $_ eq $now } @legacy;
			Time::HiRes::usleep(10_000);
		}
		return $pinned;
	}
	close $lh;
	# Re-read under the lock: a worker that read the old key just before another
	# rotated must not rotate again and invalidate the new one.
	my $current = &session_secret_read();
	if (defined $current && !grep { $_ eq $current } @legacy) {
		unlink $lock;
		return $current;
	}
	require Crypt::PRNG;
	my $fresh = unpack 'H*', Crypt::PRNG::random_bytes(16);
	my $tmp = $file . '.new.' . $$;
	if (open(my $th, '>', $tmp)) {
		chmod 0600, $tmp;
		print $th $fresh, "\n";
		close $th;
		rename($tmp, $file) or unlink $tmp;
	}
	unlink $lock;
	my $now = &session_secret_read();
	return defined $now ? $now : $fresh;
}

# The key the first boot wrote, or undef when it is not there yet. A writer
# creates the file before it writes into it, so a reader can catch an empty or
# half-written key: wait briefly for a complete one rather than adopt an
# incomplete value for the life of the process. A file that never yields a key
# (wrong mode, a home that cannot hold it) reads as undef, and the caller falls
# back to what it did before the key was persisted.
sub session_secret_read {
	my $file = &session_secret_file();
	return undef unless defined $file && length $file && -e $file;
	for my $attempt (1 .. 20) {
		my $key = &_slurp_or_empty($file);
		$key =~ s/\s+\z//;
		return $key if $key =~ /^[0-9a-f]{32}$/;
		Time::HiRes::usleep(10_000) if $attempt < 20;
	}
	return undef;
}

# Choose the session key once for this tree and keep it. The first process to
# boot writes a random key; every later process - and every worker that loses
# the create race - reads that file and signs with its bytes. O_CREAT|O_EXCL
# makes the choice atomic, and an existing file is never rewritten here, so the
# key cannot drift when the signatorial image comes and goes.
sub session_secret_pin {
	my ($derived) = @_;
	return undef unless defined $derived && length $derived;
	my $file = &session_secret_file();
	return undef unless defined $file && length $file;

	my $existing = &session_secret_read();
	return $existing if defined $existing;

	# ~/.president normally exists; a fresh home may not. A failure here is not
	# fatal - the sysopen below decides, and the caller falls back to memory.
	my $dir = $file;
	if ($dir =~ s{/+[^/]+\z}{} && length $dir && !-d $dir) {
		eval { File::Path::make_path($dir) };
	}

	if (sysopen my $fh, $file, O_CREAT | O_EXCL | O_WRONLY, 0600) {
		chmod 0600, $file;
		# A fresh key is random, never the derivation: the derivation is public
		# to anyone who knows the signatorial.
		require Crypt::PRNG;
		my $fresh = unpack 'H*', Crypt::PRNG::random_bytes(16);
		print $fh $fresh, "\n";
		close $fh;
		return $fresh;
	}

	# Lost the race, or the file appeared between the read and the create: the
	# winner's key is the tree's key.
	return &session_secret_read();
}

sub signatorial_identity_file {
	return &home('~/.jawnos_signatorial_id');
}

# A second copy beside the database. The home copy is the traditional one, but
# it depends on HOME, which a container, a `run-as` shell or a hand-run script
# can have wrong - and a database restored from another machine must never be
# able to change this machine's identity. The database directory is local, is
# not replaced by a restore (only jawnos.db is), and is excluded from the code
# sync, so this copy survives both.
sub signatorial_identity_mirror {
	return './database/.jawnos_signatorial_id';
}

sub signatorial_identity_write {
	my $id = shift;
	$id = '' unless defined $id;
	$id =~ s/\A\s+|\s+\z//g;
	return $id unless length $id;
	for my $file ( &signatorial_identity_file(), &signatorial_identity_mirror() ) {
		next unless defined $file && length $file;
		if (open my $fh, '>', $file) {
			chmod 0600, $file;
			print $fh $id, "\n";
			close $fh;
		}
	}
	return $id;
}

sub signatorial_designer {
	my $designation = shift;
	if (!$designation && $gb::signatorial) {
		return $gb::signatorial;
	}

	# A persisted identity is the point: it must not change when a picture is
	# added or removed, and every container or clone must have its own. The
	# file is written once - by setup for a new install, or by the legacy
	# migration below for a machine that predates it - and is never recomputed.
	my @identity_files = ( &signatorial_identity_file(), &signatorial_identity_mirror() );
	for my $file ( @identity_files ) {
		next unless defined $file && length $file && -e $file;
		my $id = &_slurp_or_empty($file);
		$id =~ s/\A\s+|\s+\z//g;
		if ($id =~ /^[0-9a-f]{16,64}\z/i) {
			$gb::signatorial = lc $id;
			# heal the other copy if it is missing (a wrong HOME, a new mirror)
			&signatorial_identity_write($gb::signatorial);
			return $gb::signatorial;
		}
	}

	# A restored database arrives with the donor's settings, and the donor's
	# remote_machines roster lists THIS machine as a peer. The most-used device
	# id in those settings is then the donor's own identity, not ours (ours is
	# excluded below because the roster names it as a peer). The configured
	# domain is local - it lives in config.json, not the database - so it
	# survives a restore and names exactly one roster row. Trust that first.
	my $domain = $config->{'domain'} || '';
	if ($domain) {
		my $row = eval {
			&db_query(
				"select signatorial from remote_machines"
				. " where fqdn = ? and signatorial is not null and signatorial != ''"
				. " order by server_time desc limit 1", $domain
			)->hash;
		};
		my $mine = ($row && $row->{'signatorial'}) ? lc $row->{'signatorial'} : '';
		$mine =~ s/\A\s+|\s+\z//g;
		if ($mine =~ /^[0-9a-f]{16,64}\z/) {
			&signatorial_identity_write($mine);
			$gb::signatorial = $mine;
			return $gb::signatorial;
		}
	}

	# A machine that predates the identity file: its current signatorial is
	# already the key on its settings, continent and sync rows. Take the most
	# used long device value that is not a peer's signatorial, and pin that -
	# never recompute it, since the picture folder may have drifted since.
	#
	# A database restored from another machine also has a most-used id - the
	# donor's - and its vault row is sealed with the donor's house key, which
	# this machine's key cannot open. So a candidate whose vault will not open
	# is a foreign database's identity, not ours; skip it rather than adopt it.
	my $candidates = eval {
		&db_query(
			"select device from settings"
			. " where device is not null and length(device) >= 16"
			. " and device not in (select signatorial from remote_machines where signatorial is not null)"
			. " group by device order by count(*) desc limit 5"
		)->hashes;
	} || [];
	my $stored;
	for my $candidate ( @{$candidates} ) {
		my $id = $candidate->{'device'} || '';
		$id =~ s/\A\s+|\s+\z//g;
		next unless $id =~ /^[0-9a-f]{16,64}\z/i;
		$id = lc $id;
		my $vault = eval {
			&db_query(
				"select value from settings where app = ? and setting = ? and device = ?"
				. " order by server_time desc limit 1", '__president', 'vault', $id
			)->hash;
		};
		if ($vault && $vault->{'value'}) {
			my $plain = eval { &note_decrypter(&house_key(), $vault->{'value'}) };
			next unless defined $plain && length $plain;
		}
		$stored = $id;
		last;
	}
	if ($stored) {
		&signatorial_identity_write($stored);
		$gb::signatorial = $stored;
		return $gb::signatorial;
	}

	# Legacy migration: compute exactly what this machine announced before the
	# identity was persisted, then pin it. Every remote_machines.signatorial,
	# settings.device and JSON reference keeps pointing at the same value.
	my $folder = './public/images/jonathans';
	my @jonathans;
	if (opendir my $dh, $folder) {
		@jonathans = sort grep { !/^\./ } readdir $dh;
		closedir $dh;
	}
	my $checksum = $database;
	foreach my $j ( @jonathans ) {
		$checksum .= encode_base64(&_slurp_or_empty($folder . '/' . $j));
	}
	my $md5 = md5_sum &signatorial_establisher('designer') . $checksum;
	&signatorial_identity_write($md5);
	$gb::signatorial = $md5;

	return $gb::signatorial;
}

sub runner_label {
	# the machine a command ran on, for the appointment details
	return &subs::machine_hostname();
}

sub destination_relay {
	# Run an app's command on other machines: a POST to the machine's
	# /manager/reset, which runs that machine's own command for the app and
	# records its own appointment (exactly what a press there does). The
	# destination is a signatorial from the remote machine list, 'all', or a
	# device type; `target` is the same idea in its structured form. A named
	# machine that cannot be reached directly is handed to the headless relay
	# queue, which keeps trying through the mesh.
	# Returns { ok, all, sent, expected, queued, label, uuid, skipped } so the
	# caller can tell the device whether the movement landed.
	my $data = shift;
	my $destination = $data->{'destination'};
	my $app = $data->{'app'};
	my $movement = $data->{'movement'} || 'command';
	my $timestamp = $data->{'timestamp'} || &subs::rightNow();
	my $me = &subs::signatorial_designer();
	# `target` is the newer, structured name; `destination` still accepts a
	# signatorial, a type word or 'all'. A missing destination is every machine.
	my $spec;
	if (defined $data->{'target'}) { $spec = $data->{'target'} }
	elsif (defined $destination && (ref $destination || length $destination)) { $spec = $destination }
	else { $spec = 'all' }
	my %target_opts = ref $data->{'target_opts'} eq 'HASH' ? %{ $data->{'target_opts'} } : ();
	my $applies = ref $data->{'applies'} eq 'ARRAY' ? $data->{'applies'} : undef;
	my $resolved = (ref $applies eq 'ARRAY' && @{$applies})
		? &subs::target_filter_applies($spec, $applies, %target_opts)
		: &subs::target_resolve($spec, %target_opts);
	$resolved = { ok => 0, scope => 'all', type => '', name => '', targets => [], skipped => [], error => 'unknown_target' }
		unless ref $resolved eq 'HASH';
	my $scope = $resolved->{'scope'} || 'all';
	my $named = ($scope eq 'machine') ? 1 : 0;
	my $resolved_ok = $resolved->{'ok'} ? 1 : 0;
	# A named destination is an instruction, not a hint. Its row's `connection`
	# is only this machine's last guess at reachability - a phone hears no LAN
	# beacons, and the reconnector may not have run since the peer rebooted - so
	# target_resolve keeps an explicit target even while the roster calls it
	# inactive, and prefers an active copy when the roster holds duplicates.
	my $rms = [ grep { ref $_ eq 'HASH' && !$_->{'local'} } @{ $resolved->{'targets'} || [] } ];
	$destination = $rms->[0]{'signatorial'}
		if !defined $destination && $scope eq 'machine' && @{$rms};
	# The movement every machine gets. Built once: the direct POST and the relay
	# queue's later copy must carry exactly the same request.
	my $form = {
		app => $app,
		type => $movement,
		timestamp => $timestamp,
		notes => 'sent from ' . $me
	};
	# A relay carries the calling machine's durable name, not only the
	# address this hop happened to arrive from. A receiving machine places a
	# caller it has enrolled by that name even when the address its roster pins
	# is stale (a phone that moved onto the tailnet), so the house is not asked
	# "who is at the door" for one of its own machines.
	my $from = eval { &subs::manager_file_maker() } || '';
	$form->{'manager_file'} = $from if length $from;
	# Only a media relay has a capture machine to name; a command relay is
	# unchanged (it runs the command on the peer, not on a chosen recorder).
	$form->{'remote_signatorial'} = $destination
		if $named && ($data->{'recorder'} || $data->{'machine'});
	$form->{'command_id'} = $data->{'command_id'} if defined $data->{'command_id'} && $data->{'command_id'} ne '';
	foreach my $field ( qw/uuid recorder camera machine/ ) {
		next unless defined $data->{$field} && ($data->{$field} ne '' || $field eq 'camera');
		$form->{$field} = $data->{$field};
	}
	my $sent = 0;
	my $label;
	my $considered = 0;
	my $target_uuid;
	my @skipped = @{ $resolved->{'skipped'} || [] };
	foreach my $rm ( @{$rms} ) {
		next unless ref $rm eq 'HASH';
		my $sig = $rm->{'signatorial'};
		next unless $sig && $sig ne $me;   # this machine's own copy is run by the caller
		$considered++;
		$target_uuid ||= $rm->{'uuid'} if $rm->{'uuid'};
		unless ($rm->{'ip'}) {
			push @skipped, { name => $sig, reason => 'no_address' };
			$log->error('destination relay to ' . $sig . ' skipped: no address on its row') if $log;
			next;
		}
		my $hop = &subs::remote_useragent_maker({ rm => $rm, signatorial => $sig });
		unless ($hop && $hop->{'ua'} && $hop->{'manager'}) {
			push @skipped, { name => $sig, reason => 'no_agent' };
			$log->error('destination relay to ' . $sig . ' skipped: no signed agent for ' . ($rm->{'manager'} || '?')) if $log;
			next;
		}
		# A button press is waiting on this, and an unreachable machine must be
		# handed over promptly: the peer agent carries the long snapshot
		# inactivity timeout (3000 s), which is far too long to hold a tap.
		$hop->{'ua'}->connect_timeout(4)->inactivity_timeout(12);
		my $res = eval {
			$hop->{'ua'}->post($hop->{'manager'} . '/manager/reset' => form => $form)->result;
		};
		if ($res && eval { $res->is_success }) {
			$sent++;
			$label = $rm->{'hostname'} . ' (' . $rm->{'ip'} . ')' unless $label;
		}
		else {
			my $why = $@ || ($res ? ('HTTP ' . $res->code) : 'no answer');
			$why =~ s/\s+/ /g;
			push @skipped, { name => $sig, reason => 'unreachable' };
			$log->error('destination relay to ' . $sig . ' failed: ' . $why) if $log;
		}
	}
	unless ($considered) {
		$log->error('destination relay: no ' . ($named ? 'machine' : 'machine for ' . ($resolved->{'type'} || $scope)) . ' matches ' . ($destination || 'all')) if $log;
	}
	# A named machine that did not take the movement directly is left with the
	# headless relay: the utility drains the queue through the mesh (often via
	# the hub) and keeps trying while the peer is away. Running the command on
	# the machine holding the watch would be the wrong machine.
	my $queued = 0;
	if ($named && $resolved_ok && !$sent && $target_uuid) {
		$queued = &subs::remote_relay_queue_push({
			path => '/manager/reset',
			method => 'post',
			remote_uuid => $target_uuid,
			params => $form,
			expect_json => 1,
			expires => &subs::rightNow() + 30 * 60 * 1000,
			attempts => 0,
		});
	}
	# A queued named movement is not a failure: the relay will deliver it. A
	# fan-out (every machine, or a device type) needs every target to take it.
	my $ok = $named
		? (($sent > 0 || $queued) ? 1 : 0)
		: (($resolved_ok && $considered > 0 && $sent >= $considered) ? 1 : 0);
	return {
		ok => $ok,
		all => ($scope eq 'all') ? 1 : 0,
		sent => $sent,
		expected => $considered,
		queued => $queued,
		label => $label,
		uuid => $target_uuid,
		skipped => \@skipped,
	};
}

# A setting's `command` (and a learned verb, or a weather/clock automation)
# reaches every open manager tab, so a value stored there is script unless it
# is one of the shapes the house really uses. Only a click on a named element
# and a seek on the house music player are accepted; the rest is refused and
# stays a shell command in the worker.
my $BROWSER_COMMAND_CLICK = qr/^\$\((['"])([#.])([A-Za-z0-9_-]+)\1\)\.trigger\((['"])click\4\);?$/;
my $BROWSER_COMMAND_CURRENT = qr/^tree\.sound\.currentTime = tree\.sound\.currentTime [+-] (?:\d+(?:\.\d+)?|\.\d+);?$/;
my $BROWSER_COMMAND_UNSAFE = qr/(?:document|window|eval|Function|fetch|alert|[<>`])/;

sub browser_command_valid {
	my ($command) = @_;
	return 0 unless defined $command && !ref $command;
	my $s = $command;
	$s =~ s/^\s+|\s+$//g;
	return 0 unless length $s;
	return 0 if $s =~ /[\x00-\x1f\x7f]/;
	return 0 if $s =~ $BROWSER_COMMAND_UNSAFE;
	return 1 if $s =~ $BROWSER_COMMAND_CLICK;
	return 1 if $s =~ $BROWSER_COMMAND_CURRENT;
	return 0;
}

sub run_command {
	my $app = shift;
	my $command = shift;
	my $timestamp = shift;
	my $opts = shift || {};
	# capture runs the command in this process and hands back its text, for a
	# caller that needs the answer before it can reply (the Coding agent's
	# terminal step). The default stays the terminal's fire-and-report path.
	my $capture = $opts->{'capture'} ? 1 : 0;
	my $exec = 'none';
	my $whoami = `whoami`;
	chomp $whoami;
	my $hostname = &subs::machine_hostname();
	my $body = sub {
		# A capture runs inside the caller's process, whose loop is not this
		# body's to reset.
		Mojo::IOLoop->reset unless $capture;
		# A leading & used to be Perl eval. Nothing calls it that way, and the
		# strings reachable here come from requests, settings and automations, so
		# the branch turned data into code inside this worker. Refuse it instead.
		if ($command =~ /^&/) {
			my $json = { type => 'command', whoami => $whoami, hostname => $hostname, uuid => &subs::random_string_creator(), command => $command, 'return' => 'refused: a leading & is not a command', timestamp => $timestamp };
			&Websocket::send('server', $json);
			return $capture ? 'refused: a leading & is not a command' : 'refused';
		}
		# A command is a grandchild of this wrapper. The tracked helper gives it
		# its own warranty, so a hung command is killed instead of extending this
		# wrapper's deadline forever.
		my %cparams = (name => 'run command', stderr => 'inherit');
		$cparams{'warranty'} = $opts->{'warranty'} if defined $opts->{'warranty'} && length $opts->{'warranty'};
		$cparams{'cwd'} = $opts->{'cwd'} if defined $opts->{'cwd'} && length $opts->{'cwd'};
		$cparams{'tick'} = $opts->{'tick'} if ref $opts eq 'HASH' && ref $opts->{'tick'} eq 'CODE';
		my $run = eval { &subs::subprocessor_command($command, \%cparams) };
		$exec = ref $run eq 'HASH' ? ($run->{'error'} // $run->{'output'} // '') : '';
		my $json = { type => 'command', whoami => $whoami, hostname => $hostname, uuid => &subs::random_string_creator(), command => $command, 'return' => $exec, timestamp => $timestamp };

		&Websocket::send('server', $json);
		sleep(.3);
		# The terminal is a JS console the person is using deliberately, and only
		# that path sends its line; every other caller may send one of the named
		# browser commands, or nothing at all (a shell command runs here).
		my $console;
		if ($opts->{'terminal'}) {
			$console = &Websocket::console_command('terminalJs', $command, 'terminal');
		}
		elsif (&browser_command_valid($command)) {
			$console = &Websocket::console_command('browserCommand', $command);
		}
		if ($console) {
			my $msg = { app => $app, whoami => $whoami, hostname => $hostname, uuid => &subs::random_string_creator(25), console => $console };
			&Websocket::send('server', $msg);
		}
		return 'done' unless $capture;
		my $text = '';
		if (ref $run eq 'HASH') {
			$text .= ($run->{'error'} // '') . "\n" if defined $run->{'error'} && length $run->{'error'};
			$text .= ($run->{'output'} // '');
			$text .= "\n[exit " . ($run->{'exit'} // 0) . ']'
				if ($run->{'exit'} // 0) && !$run->{'timed_out'};
		}
		return $text;
	};
	if ($capture) {
		return &subs::subprocessor($body, { name => 'run command', sync => 1 });
	}
	&subs::subprocessor($body, { name => 'run command' });
	return 'done';
}

sub rightNow {
	my $precision = shift;
	my $time = time() * 1000;

	unless ($precision) {
		$time = sprintf("%.0f",$time);
	}

	return $time;
}

# Whether this machine has a real GPS. termux-location names the provider that
# answered; only a `gps` answer proves the hardware. The flag is cache, which is
# this machine's own and never syncs, so one phone cannot lend its GPS to a
# laptop. A network fix can be a cell-tower guess blocks from where the person
# stands, so it never turns the flag on by itself.
sub navigation_gps_present {
	my $c = &cache_get({ app => '__president', context => 'navigation', subcontext => 'gps' });
	return (ref $c eq 'HASH' && $c->{'present'}) ? 1 : 0;
}

# Remember that a real GPS answered here. Returns 1 once the flag is set.
sub navigation_gps_confirm {
	my $provider = lc(shift // '');
	return 0 unless $provider eq 'gps';
	return 1 if &navigation_gps_present();
	&cache_set({ app => '__president', context => 'navigation', subcontext => 'gps', warranty => '-10y' }, { present => 1, at => &rightNow() });
	return 1;
}

# The app's GPS service writes each fix to ~/.president/location.json. Only a
# record that names provider=gps may become a place: a network fix looks like a
# fix in every other field, which is how the phone was reported in places it had
# never been. Returns the fix hash (aged by the fix's own timestamp) or undef.
sub native_location {
	my ($opts) = @_;
	$opts ||= {};
	my $file = &subs::home('~/.president/location.json');
	return undef unless -e $file;
	my $raw = eval { read_file($file) };
	return undef unless defined $raw && $raw =~ /\S/;
	my $loc = eval { decode_json($raw) };
	return undef unless ref $loc eq 'HASH';
	return undef unless (($loc->{'provider'} || '') eq 'gps');
	return undef unless (($loc->{'status'} || '') eq 'fix');
	return undef unless defined $loc->{'latitude'} && defined $loc->{'longitude'};
	return undef unless $loc->{'latitude'} =~ /^-?\d+(?:\.\d+)?$/ && abs($loc->{'latitude'}) <= 90;
	return undef unless $loc->{'longitude'} =~ /^-?\d+(?:\.\d+)?$/ && abs($loc->{'longitude'}) <= 180;
	my $now = &subs::rightNow();
	my $still = $loc->{'still'} ? 1 : 0;
	my $age;
	my $fix_age;
	if (($loc->{'time'} || '') =~ /^\d+$/) {
		$age = $now - $loc->{'time'};
		$fix_age = $age;
	}
	elsif (($loc->{'elapsedMs'} || '') =~ /^\d+$/) {
		$age = $loc->{'elapsedMs'};
		$age += ($now - $loc->{'sampled'}) if (($loc->{'sampled'} || '') =~ /^\d+$/);
		$fix_age = $age;
	}
	else {
		return undef;
	}
	$age = 0 if $age < 0;
	$fix_age = 0 if $fix_age < 0;
	$loc->{'age_ms'} = $age;
	my $max = defined $opts->{'max_age_ms'} ? $opts->{'max_age_ms'} : (10 * 60 * 1000);
	# A stationary phone writes a still heartbeat with the real (possibly old)
	# GPS fix time and fix age instead of powering GPS again. Keep the place
	# while the service's heartbeat is current; the age is still reported, and
	# the original fix time is never replaced with the heartbeat time.
	if ($still) {
		if (($loc->{'fix_time'} || '') =~ /^\d+$/) {
			$fix_age = $now - $loc->{'fix_time'};
			$fix_age = 0 if $fix_age < 0;
		}
		$loc->{'fix_age_ms'} = $fix_age;
		$loc->{'still'} = 1;
		return $loc;
	}
	return undef if $age > $max;
	return $loc;
}

# The navigation utility's own pace, in seconds. President adopts this machine's
# Batch pools. A pool is a group of utilities that wake together on one pace;
# the pace lives on the pool, not on each job, so moving a job between pools
# (or out of all of them) changes only where it is written down. Stored in the
# machine's utility row as a list, so the order is the person's:
#   __batch_groups => [ { id, label, seconds }, ... ]
# An older row stored a plain { id => seconds } map and reads the same; a row
# that has never been edited has no pools of its own and takes gb.pl's defaults.
sub batch_pools {
	my $row = shift;
	my $stored = (ref $row eq 'HASH') ? $row->{'__batch_groups'} : undef;
	my @pools;
	if (ref $stored eq 'ARRAY') {
		my %seen;
		foreach my $pool ( @{$stored} ) {
			next unless ref $pool eq 'HASH';
			my $id = $pool->{'id'} // '';
			$id =~ s/[^a-z0-9_]//g;
			next unless $id ne '' && !$seen{$id}++;
			my $seconds = int($pool->{'seconds'} || 0);
			$seconds = $gb::batch_groups->{$id}->{'seconds'} || 900 unless $seconds > 0;
			my $label = $pool->{'label'} // '';
			$label =~ s/^\s+|\s+$//g;
			$label = $id if $label eq '';
			push @pools, { id => $id, label => $label, seconds => $seconds };
		}
	}
	elsif (ref $stored eq 'HASH') {
		foreach my $id ( sort keys %{$stored} ) {
			my $seconds = int($stored->{$id} || 0);
			$seconds = $gb::batch_groups->{$id}->{'seconds'} || 900 unless $seconds > 0;
			push @pools, { id => $id, label => ($gb::batch_groups->{$id}->{'label'} || $id), seconds => $seconds };
		}
	}
	if (!defined $stored) {
		foreach my $id ( @gb::batch_order, sort keys %{$gb::batch_groups} ) {
			next if !$gb::batch_groups->{$id} || grep { $_ eq $id } map { $_->{'id'} } @pools;
			push @pools, { id => $id, label => ($gb::batch_groups->{$id}->{'label'} || $id), seconds => $gb::batch_groups->{$id}->{'seconds'} || 900 };
		}
	}
	return \@pools;
}

# The pool a job belongs to, or undef when it runs on its own interval.
sub batch_pool_of {
	my $row = shift;
	my $job = shift;
	return undef unless ref $row eq 'HASH' && ref $row->{$job} eq 'HASH';
	my $group = $row->{$job}->{'group'} // '';
	return undef if $group eq '';
	foreach my $pool ( @{ &batch_pools($row) } ) {
		return $pool if $pool->{'id'} eq $group;
	}
	return undef;
}

# The pace a job actually keeps: its pool's seconds, or undef when it is not in
# a pool (the caller then uses the job's own interval).
sub batch_interval {
	my $row = shift;
	my $job = shift;
	my $pool = &batch_pool_of($row, $job);
	return $pool ? $pool->{'seconds'} : undef;
}

# The headless relay and the sync pass were introduced inside the Fast pool, so
# their own minute and two minutes were swallowed by the pool's fifteen: a
# relayed change waited a quarter of an hour for a drain, and a machine with no
# LAN presence wake synced only every fifteen minutes. A stored row still
# carrying that untouched default returns to the regular bin; a job a person
# later moved to another pool, or gave a different interval, is left alone.
# Idempotent: the controller calls it on every tick, and it only writes when it
# actually changes the row.
sub utility_relay_ungroup {
	my ($row) = @_;
	return 0 unless ref $row eq 'HASH';
	my $changed = 0;
	foreach my $spec ( [ 'remote_relay', 60 ], [ 'remote_machine_sync', 120 ] ) {
		my ($job, $interval) = @{$spec};
		next unless ref $row->{$job} eq 'HASH';
		my $u = $row->{$job};
		next unless (($u->{'group'} // '') eq 'fast');
		next unless (($u->{'interval'} || 0) == $interval);
		$u->{'group'} = '';
		$changed = 1;
	}
	return $changed;
}

# Store one machine's batch pools and the jobs placed in them. The panel's editor
# and the peer door both come here, so a pool set on another machine is written
# exactly as that machine's own page would write it. The blob keys a machine's
# jobs by its signatorial, and `change_time` is the sender's stamp: it travels
# with a relayed change so every copy carries the same one and a later edit still
# wins the per-key merge (a receiver that stamped its own clock could crown a
# stale copy on a machine whose clock runs fast). $arg:
#   device      => the signatorial the blob keys on (required)
#   pools       => [ { id, label, seconds }, ... ] in the person's order
#   members     => { job => pool id, ... }; an empty id is the regular list
#   change_time => the stamp to write (optional; this machine's clock otherwise)
sub utility_pools_apply {
	my (%arg) = @_ == 1 && ref $_[0] eq 'HASH' ? %{ $_[0] } : @_;
	my $device = $arg{'device'} // '';
	$device =~ s/^\s+|\s+$//g; return { ok => 0, error => 'bad device' } unless $device =~ /^[0-9a-f]{32}\z/i;
	my $pools = ref $arg{'pools'} eq 'ARRAY' ? $arg{'pools'} : [];
	my $members = ref $arg{'members'} eq 'HASH' ? $arg{'members'} : {};

	my (@clean, %seen);
	foreach my $pool ( @{$pools} ) {
		next unless ref $pool eq 'HASH';
		my $id = $pool->{'id'} // '';
		$id =~ s/[^a-z0-9_]//g;
		$id = substr($id, 0, 40);
		next if $id eq '' || $seen{$id}++;
		my $raw = $pool->{'seconds'};
		my $seconds = (defined $raw && $raw =~ /^\s*-?\d+(\.\d+)?\s*$/)
			? int($raw)
			: int(&time_abbrev_translator($raw, &rightNow()) / 1000);
		$seconds = $gb::batch_groups->{$id}->{'seconds'} || 900 unless $seconds > 0;
		my $label = $pool->{'label'} // '';
		$label =~ s/^\s+|\s+$//g;
		$label = substr($label, 0, 40);
		$label = $id if $label eq '';
		push @clean, { id => $id, label => $label, seconds => $seconds };
	}

	my $now = ($arg{'change_time'} // '') =~ /^\s*\d+\s*$/ ? ($arg{'change_time'} + 0) : &rightNow();
	my $controls = eval { decode_json &setting_grabber({ app => '__president', setting => 'utility_controller' }) } || {};
	$controls->{$device} = clone $gb::timeouts unless defined $controls->{$device};
	$controls->{$device}->{'__batch_groups'} = \@clean;
	$controls->{$device}->{'__settings'}->{'last_change'} = $now;
	my $moved = 0;
	foreach my $t ( keys %{$gb::timeouts} ) {
		next if $t =~ /^__/;
		next unless ref $gb::timeouts->{$t} eq 'HASH';
		$controls->{$device}->{$t} = clone $gb::timeouts->{$t} unless $controls->{$device}->{$t};
		my $group = $members->{$t};
		$group = '' unless defined $group && $seen{$group};
		$controls->{$device}->{$t}->{'group'} = $group;
		$moved++;
	}
	&setting_setter({ app => '__president', setting => 'utility_controller', value => encode_json($controls) });
	return { ok => 1, device => $device, pools => \@clean, moved => $moved, change_time => $now };
}

# Apply one switch or one interval to a machine's utility row. The panel route and
# the peer door both come here, so a job switched on another machine's card is
# stored exactly as that machine's own page stores it, and a relayed change keeps
# the sender's `change_time` for the same reason a pool change does. $arg:
#   device      => the signatorial the blob keys on (required)
#   control     => the job's name in gb.pl's table
#   setting     => 'toggle' or 'interval'
#   value       => 'on'/'off', or a duration such as 2m (a bare number is seconds)
#   change_time => the stamp to write (optional; this machine's clock otherwise)
sub utility_control_apply {
	my (%arg) = @_ == 1 && ref $_[0] eq 'HASH' ? %{ $_[0] } : @_;
	my $device = $arg{'device'} // '';
	$device =~ s/^\s+|\s+$//g; return { ok => 0, error => 'bad device' } unless $device =~ /^[0-9a-f]{32}\z/i;
	my $control = $arg{'control'} // '';
	return { ok => 0, error => 'bad control' }
		unless $control =~ /^[A-Za-z0-9_]+$/ && $control !~ /^__/ && ref $gb::timeouts->{$control} eq 'HASH';
	my $setting = $arg{'setting'} // '';
	return { ok => 0, error => 'bad setting' } unless $setting eq 'toggle' || $setting eq 'interval';
	my $now = ($arg{'change_time'} // '') =~ /^\s*\d+\s*$/ ? ($arg{'change_time'} + 0) : &rightNow();
	my $value = $arg{'value'};
	if ($setting eq 'interval') {
		# The field shows a duration such as "2m"; a bare number is seconds, so
		# typing 120 cannot silently become 120 minutes. A pace that does not parse
		# is refused rather than stored as zero, which would run the job every tick.
		$value = (defined $value && $value =~ /^\s*-?\d+(\.\d+)?\s*$/)
			? ($value + 0)
			: do { my $parsed = &time_abbrev_translator($value, $now); defined $parsed ? $parsed / 1000 : undef };
		return { ok => 0, error => 'a pace is a duration' } unless defined $value && $value > 0;
	}
	else {
		$value = (($value // '') eq 'on') ? 'on' : 'off';
	}
	my $controls = eval { decode_json &setting_grabber({ app => '__president', setting => 'utility_controller' }) } || {};
	$controls->{$device} = clone $gb::timeouts unless defined $controls->{$device};
	$controls->{$device}->{$control}->{$setting} = $value;
	$controls->{$device}->{'__settings'}->{'last_change'} = $now;
	$controls->{$device}->{'__settings'}->{$setting}->{'last_change'} = $now;
	&setting_setter({ app => '__president', setting => 'utility_controller', value => encode_json($controls) });
	return { ok => 1, device => $device, control => $control, setting => $setting, value => $value, change_time => $now };
}

# A job table adopted from the stored utility blob becomes this process's runtime.
# `lasted_run` is process state - when this runtime last executed the job - so a
# marker written by a *previous* process (anything before this one started) is
# meaningless here: the stored value sat 103 hours old on one machine, and the
# tunnels watchdog read it as "stuck for twelve intervals" on the first tick after
# every boot, resetting every tunnel as the mesh came up. A marker this process
# wrote is kept, or the controller's periodic re-adoption would reset the clock
# every few seconds and no job's own gate would ever elapse. Everything else on
# the row (schedule, switches, network map) is carried over untouched.
sub utility_adopt_runtime {
	my ($jobs, $now, $process_start) = @_;
	return $jobs unless ref $jobs eq 'HASH';
	$now = &rightNow() unless defined $now;
	$process_start = int($^T) * 1000 unless defined $process_start;
	foreach my $t ( keys %{$jobs} ) {
		next if $t =~ /^__/;
		next unless ref $jobs->{$t} eq 'HASH';
		my $lasted = $jobs->{$t}->{'lasted_run'};
		next if defined $lasted && $lasted =~ /^\d+$/ && $lasted >= $process_start;
		$jobs->{$t}->{'lasted_run'} = $now;
	}
	return $jobs;
}

# The rolling runtime window: keep the last $limit attempts' lengths and return
# the window with its average. A timeout or a throw is an attempt and counts;
# the number is what the job costs, not only what it costs when it succeeds.
sub utility_runtime_window {
	my ($samples, $new, $limit) = @_;
	$limit = 10 unless defined $limit && $limit =~ /^\d+$/ && $limit > 0;
	my @window = ref $samples eq 'ARRAY'
		? grep { defined $_ && $_ =~ /^\d+(?:\.\d+)?$/ } @{$samples}
		: ();
	push @window, 0 + $new if defined $new && $new =~ /^\d+(?:\.\d+)?$/;
	shift @window while @window > $limit;
	my $sum = 0;
	$sum += $_ for @window;
	my $average = @window ? int($sum / scalar(@window) + 0.5) : undef;
	return (\@window, $average);
}

# The utility_controller blob is written whenever its JSON changes, but the
# runtime stamps change every time a job runs - even a watcher that returned
# without doing anything. A phone running the 4s claim watcher rewrote the 9 KB
# synced settings row every five seconds for that alone. This fingerprint keeps
# the fields a person or a peer acts on (toggles, schedules, status, effect,
# pools, intervals) and drops the per-run stamps, so the same blob can wait for
# the slower runtime refresh. __settings is only a sync stamp and is dropped too.
our @UTILITY_CONTROLLER_VOLATILE = qw(
	last_run last_attempt last_runtime last_runtimes runtime_avg
	last_cpu last_cpus cpu_avg lasted_run
);
sub utility_controller_fingerprint {
	my ($controls) = @_;
	return '' unless ref $controls eq 'HASH';
	my %stable;
	for my $machine (sort keys %{$controls}) {
		my $row = $controls->{$machine};
		next unless ref $row eq 'HASH';
		my %out;
		for my $key (sort keys %{$row}) {
			next if $key eq '__settings' || $key eq 'subroutine';
			my $v = $row->{$key};
			next if ref $v eq 'CODE';
			if (ref $v eq 'HASH') {
				my %job = %{$v};
				delete @job{@UTILITY_CONTROLLER_VOLATILE, 'subroutine'};
				for my $k (keys %job) { delete $job{$k} if ref $job{$k} eq 'CODE'; }
				$out{$key} = \%job;
			}
			else {
				$out{$key} = $v;
			}
		}
		$stable{$machine} = \%out;
	}
	return JSON::PP->new->utf8->canonical->encode(\%stable);
}

# A JSON-safe copy of the utility controls tree for the stored blob. Adoption
# aliases the live %gb::timeouts row into this tree, and utility_definer puts
# job 'subroutine' CODE refs on that row; the cached tree keeps them, so a plain
# encode_json would die on every tick and stop git_sync. The stored blob never
# carries a subroutine or any other CODE ref.
sub utility_controller_json_safe {
	my ($controls) = @_;
	return {} unless ref $controls eq 'HASH';
	my %safe;
	for my $machine (sort keys %{$controls}) {
		my $row = $controls->{$machine};
		next unless ref $row eq 'HASH';
		my %out;
		for my $key (sort keys %{$row}) {
			next if $key eq 'subroutine';
			my $v = $row->{$key};
			next if ref $v eq 'CODE';
			if (ref $v eq 'HASH') {
				my %job;
				for my $k (sort keys %{$v}) {
					next if $k eq 'subroutine' || ref $v->{$k} eq 'CODE';
					$job{$k} = $v->{$k};
				}
				$out{$key} = \%job;
			}
			else {
				$out{$key} = $v;
			}
		}
		$safe{$machine} = \%out;
	}
	return \%safe;
}

# One tick's job costs, as the log names them: `name wall/cpums` for every job
# that ran, sorted by name, separated by semicolons. Empty when nothing ran, so
# a quiet tick adds no parentheses to the line.
sub utility_cost_note {
	my ($runs) = @_;
	return '' unless ref $runs eq 'HASH' && scalar keys %{$runs};
	return join '; ', map { $_ . ' ' . ($runs->{$_} // '0/0') . 'ms' } sort keys %{$runs};
}

# Does the runtime need to adopt the stored utility row? At boot, yes; after
# that only when someone else stamped it (the Configure editor, a peer merge).
# The controller writes its own row back with the same stamp it just stored
# (utility_runtime_stamped), so its periodic persist no longer looks like an
# edit and re-adoption cannot overwrite the live runtime with stale copies of
# last_run/lasted_run.
sub utility_row_needs_adoption {
	my ($adopted, $row_lc, $runtime_lc) = @_;
	return 1 unless $adopted;
	return (($row_lc || 0) > ($runtime_lc || 0)) ? 1 : 0;
}

# How many due jobs one tick may start.
#
# The variable is declared after the utility child is forked, so the child
# inherits it *undefined*. `$started >= undef` is true in Perl (undef numifies
# to 0), and the cap check then skips every due job, every tick, in silence -
# the tree looked alive while nothing synced and no job ever started. The value
# is never meaningfully zero, so an absent, zero or non-numeric cap means the
# default.
sub utility_pass_cap_value {
	my $value = shift;
	return ($value + 0) if defined $value && $value =~ /^\d+$/ && $value > 0;
	return 2;
}

# Jobs in a runtime table that have no callable attached.
#
# The definer that attaches them runs from the controller, once, on the first
# call that reaches it. A boot whose first controller call was skipped (the
# database busy under a land or a backup) leaves the whole table bare, and
# utility_runner then skips every job in silence: the tree looks alive, no job
# runs, and no line says why. The runner asks this, attaches what is missing,
# and names it once - so the state is either healed or visible.
sub utility_bare_jobs {
	my $row = shift;
	return [] unless ref $row eq 'HASH';
	return [ grep { !/^__/ && ref $row->{$_} eq 'HASH' && !$row->{$_}->{'subroutine'} } sort keys %{$row} ];
}

# Record on the runtime the last_change it just persisted, so the next tick's
# comparison sees the row it wrote rather than a newer stranger's.
sub utility_runtime_stamped {
	my ($runtime, $stamp) = @_;
	return $stamp unless ref $runtime eq 'HASH';
	$runtime->{'__settings'} ||= {};
	$runtime->{'__settings'}->{'last_change'} = $stamp;
	return $stamp;
}

# Whether the tunnels worker has been stalled long enough to justify restarting
# the tunnels on this run. No marker means this process has not run the worker
# yet (a fresh install, or the tick right after adoption), which is not a stall.
sub tunnels_stall_duty {
	my ($lasted_run, $now, $interval) = @_;
	return undef unless defined $lasted_run && $lasted_run =~ /^\d+$/;
	$interval = 120 unless defined $interval && $interval =~ /^\d+$/ && $interval > 0;
	$now = &rightNow() unless defined $now;
	return (($now - $lasted_run) > ($interval * 1000 * 12)) ? 'restart' : undef;
}

# The machine's navigation interval, in seconds. The runtime adopts the stored
# row from the utility controller at runtime, but Manager and the scripts do not
# share that process, so read the same persisted row here. A navigation job in a
# batch pool keeps the pool's pace. A caller may name another machine (a fix
# relayed from it); with no name the local one answers.
sub navigation_interval {
	my $signatorial = shift || &subs::signatorial_designer();
	my $controls = eval { return decode_json &subs::setting_grabber({ app => '__president', setting => 'utility_controller' }) } || {};
	my $interval = &batch_interval($controls->{$signatorial}, 'navigation');
	$interval = $controls->{$signatorial}->{'navigation'}->{'interval'} unless $interval && $interval > 0;
	$interval = $gb::timeouts->{'navigation'}->{'interval'} unless $interval && $interval > 0;
	return $interval || 600;
}

# The pace navigation must keep right now, in seconds. The machine's utility
# interval is the base, but a running appointment whose app asks for fixes more
# often than that (its navigation setting, say 1m) is a request to update faster
# than the slower utility slot - so the pace follows the app down to a
# battery-wise floor. Base only asks for the utility's own pace.
sub navigation_pace {
	my $data = shift || {};
	my $base = &navigation_interval();
	return $base if $data->{'base'};
	my $fastest = $base;
	my $running = &subs::db_query('select app from appointments where (type = ? or type = ?) and timestamp < ?', 'start', 'record', &subs::rightNow())->hashes;
	foreach my $appt ( @{$running} ) {
		my $navigation = eval { return &subs::setting_grabber({ app => $appt->{'app'}, setting => 'navigation' }) };
		next unless defined $navigation && $navigation =~ /\S/;
		next if $navigation =~ /^(?:none|once)$/i;
		my $ms = ($navigation =~ /^\d+$/ && $navigation > 1000) ? $navigation : &subs::time_abbrev_translator($navigation);
		next unless $ms && $ms > 0;
		my $seconds = $ms / 1000;
		$fastest = $seconds if $seconds < $fastest;
	}
	$fastest = 10 if $fastest < 10;
	return $fastest;
}

# What a navigation probe's samples say about each machine keeping the pace its
# utility row was given. The probe (scripts/navigation_probe.pl) only collects;
# the judgement lives here so it can be fed fixtures in a test.
#
# A sample is { at => ms, devices => [ { sig, toggle, pace, last_run, temp_ts,
# effect, status }, ... ] }: last_run is the controller's stamp for that machine,
# temp_ts the timestamp on the one `temporary` place row the navigator rewrites
# on every capture. Two stamps are two beats; a gap longer than 1.75 paces is a
# missed slot. A window shorter than two paces cannot say anything either way.
sub navigation_probe_summary {
	my ($samples, $opts) = @_;
	$opts ||= {};
	my @list = ref $samples eq 'ARRAY' ? @{$samples} : ();
	my (%dev, $first, $last);
	foreach my $sample ( @list ) {
		next unless ref $sample eq 'HASH';
		my $at = 0 + ( $sample->{'at'} || 0 );
		next unless $at > 0;
		$first = $at if !defined $first || $at < $first;
		$last  = $at if !defined $last  || $at > $last;
		foreach my $d ( @{ ref $sample->{'devices'} eq 'ARRAY' ? $sample->{'devices'} : [] } ) {
			next unless ref $d eq 'HASH' && defined $d->{'sig'} && length $d->{'sig'};
			my $sig = $d->{'sig'};
			my $rec = $dev{$sig} ||= {
				sig => $sig, runs => {}, fixes => {}, pace => 0,
				toggle => '', effect => '', status => '',
			};
			$rec->{'toggle'} = $d->{'toggle'} if defined $d->{'toggle'};
			$rec->{'effect'} = $d->{'effect'} if defined $d->{'effect'} && length $d->{'effect'};
			$rec->{'status'} = $d->{'status'} if defined $d->{'status'} && length $d->{'status'};
			$rec->{'pace'} = 0 + $d->{'pace'} if defined $d->{'pace'} && $d->{'pace'} =~ /^\d+$/ && $d->{'pace'} > 0;
			$rec->{'runs'}->{ 0 + $d->{'last_run'} } = 1 if defined $d->{'last_run'} && $d->{'last_run'} =~ /^\d+$/ && $d->{'last_run'} > 0;
			$rec->{'fixes'}->{ 0 + $d->{'temp_ts'} } = 1 if defined $d->{'temp_ts'} && $d->{'temp_ts'} =~ /^\d+$/ && $d->{'temp_ts'} > 0;
		}
	}

	my $span = ( defined $first && defined $last ) ? $last - $first : 0;
	my $out = { samples => scalar @list, span_ms => $span, devices => {}, lines => [] };
	foreach my $sig ( sort keys %dev ) {
		my $rec = $dev{$sig};
		my $pace = $rec->{'pace'} || 0 + ( $opts->{'pace'} || 240 );
		my $expected = $pace * 1000;
		my @runs  = sort { $a <=> $b } keys %{ $rec->{'runs'} };
		my @fixes = sort { $a <=> $b } keys %{ $rec->{'fixes'} };
		# Judge the beat a machine actually left. last_run is the controller's own
		# stamp for a run; the place row is the capture that came out of it, and it
		# is what survives a machine whose controller row never synced here.
		my ( @beats, $kind );
		if ( @runs >= @fixes ) { @beats = @runs; $kind = 'run'; }
		else { @beats = @fixes; $kind = 'capture'; }
		my @gaps      = map { $runs[$_] - $runs[ $_ - 1 ] } 1 .. $#runs;
		my @fix_gaps  = map { $fixes[$_] - $fixes[ $_ - 1 ] } 1 .. $#fixes;
		my @beat_gaps = map { $beats[$_] - $beats[ $_ - 1 ] } 1 .. $#beats;
		my $late = grep { $_ > $expected * 1.75 } @beat_gaps;
		my ($longest) = sort { $b <=> $a } @gaps;
		my ($longest_fix) = sort { $b <=> $a } @fix_gaps;
		my ($longest_beat) = sort { $b <=> $a } @beat_gaps;
		my $row = {
			sig => $sig,
			toggle => $rec->{'toggle'},
			pace => $pace,
			expected_ms => $expected,
			runs => scalar @runs,
			fixes => scalar @fixes,
			beats_kind => $kind,
			late => $late,
			longest_gap_ms => ( $longest || 0 ),
			longest_fix_gap_ms => ( $longest_fix || 0 ),
			longest_beat_gap_ms => ( $longest_beat || 0 ),
			last_effect => $rec->{'effect'},
			status => $rec->{'status'},
		};
		$out->{'devices'}->{$sig} = $row;

		my $name = substr( $sig, 0, 8 );
		if ( ( $rec->{'toggle'} || '' ) ne 'on' ) {
			push @{ $out->{'lines'} }, $name . ': navigation is off';
		}
		elsif ( $span < $expected * 2 ) {
			push @{ $out->{'lines'} }, $name . ': not watched long enough to judge (' . int( $span / 1000 ) . ' s)';
		}
		elsif ( !@beats ) {
			push @{ $out->{'lines'} }, $name . ': no run or capture seen in ' . int( $span / 60000 ) . ' minute(s)';
		}
		elsif ( @beats < 2 ) {
			push @{ $out->{'lines'} }, $name . ': one ' . $kind . ' seen, not enough beats to judge yet';
		}
		elsif ($late) {
			push @{ $out->{'lines'} }, sprintf( '%s: %d %s gap(s) longer than the %ds pace (longest %ds)',
				$name, $late, $kind, $pace, int( ( $longest_beat || 0 ) / 1000 ) );
		}
		else {
			push @{ $out->{'lines'} }, sprintf( '%s: kept the %ds pace across %d %s(s)',
				$name, $pace, scalar @beats, $kind );
		}
	}
	return $out;
}

# How long a fix the browser writes stays the machine's current place. It has
# to outlive the next automatic navigation run or the place falls back to public
# between fixes - the old flat five minutes did exactly that whenever the
# navigation utility was slower than five minutes. A scheduled watcher says when
# its own next run is due; otherwise the utility's pace (or the app's, when that
# is longer) is the gap to cover. One more interval lets the place survive a run
# that could not get a fix, and two minutes of grace absorbs a late slot.
sub navigation_hold_warranty {
	my $data = shift || {};
	my $now = $data->{'server_time'} || &subs::rightNow();
	my $grace = 2 * 60 * 1000;
	my $hold = 5 * 60 * 1000;
	my $navigation = $data->{'navigation'};
	my $next = $data->{'next_navigation'};
	my $timestamp = $data->{'timestamp'};
	if ($next && $timestamp && $next > $timestamp) {
		# both came from the browser's clock, so their difference is the wait
		$hold = ($next - $timestamp) if ($next - $timestamp) > $hold;
	}
	elsif (defined $navigation && $navigation =~ /^\d+$/ && $navigation > 0) {
		$hold = $navigation if $navigation > $hold;
	}
	my $pace = &navigation_pace({ base => 1 }) * 1000;
	$hold = $pace if $pace > $hold;
	$hold += $pace;
	return $now + $hold + $grace;
}

1;
