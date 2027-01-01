#!/usr/bin/perl
#
# JawnOS first-run setup wizard.
#
#   perl scripts/jawnos_setup.pl [--port 3210] [--no-browser]
#   perl scripts/jawnos_setup.pl --seed [--name NAME] [--email EMAIL]
#         [--domain DOMAIN] [--archive-dir PATH] [--device computer|server|mobile]
#         [--language en|zh|fr|...] [--code NNNN] [--theme nord]
#
# --seed does the same work with no browser and no prompts: it writes config.json
# and builds the database from the factory seed, printing the unlock code. That is
# what a container or an appliance calls on first boot. Answers come from the
# options above or from JAWNOS_NAME, JAWNOS_EMAIL, JAWNOS_DOMAIN,
# JAWNOS_ARCHIVE_DIR, JAWNOS_DEVICE, JAWNOS_LANGUAGE, JAWNOS_UNLOCK_CODE and
# JAWNOS_THEME; anything left out takes the same default the wizard would.
#
# --theme names one of the curated themes in subroutines.pl::%theme_presets
# (nord, jawnfish, deepjawn, sage, neon, ...). It is validated here and written
# as the house-wide appearance_theme row, which is the same value Configure ->
# Appearance stores. A slug from before the four renamed presets (windows,
# macos, cutefish, deepin) is still accepted and lands on the renamed bundle.
# An unknown name is an error rather than a silent fallback.
#
# A small web app that walks a new user through:
#   1. dependency status
#   2. writing config.json
#   3. creating a brand-new, encrypted database (mirrors /manager/configure/new_database)
#
# It exits 0 once setup is finished, at which point the `jawn` launcher carries on
# and boots the normal server.

use strict;
use warnings;
use FindBin qw($Bin $RealBin);
use lib "$RealBin/../lib";
use Mojolicious::Lite;
use Mojo::IOLoop;
use Mojo::JSON qw(decode_json encode_json);
use JSON::PP ();
use JawnOS::DB;
use File::Slurp qw(read_file write_file);
use File::Path qw(make_path);
use File::Copy qw(copy);
use Crypt::Simple;
use Digest::MD5 qw(md5_hex);
use Getopt::Long qw(GetOptions);
use Cwd ();
use JawnOS::Database::Bootstrap qw(seed_from_factory build_from_schema backup_database);
use JawnOS::Platform::Paths ();

# run from the repo root (the parent of scripts/)
my $root = Cwd::abs_path("$Bin/..");
chdir $root or die "cannot chdir to $root: $!";
# The writable store (JAWNOS_STORE_DIR) and the read-only seeds in the tree. A
# checkout leaves the store in the tree, so both are $root; a packaged install
# writes config and the database under /var/lib/jawnos and reads schema.sql and
# initial.enc from /usr/share/jawnos.
my $store  = JawnOS::Platform::Paths::store_dir(root => $root);
my $CONFIG = JawnOS::Platform::Paths::config_path(root => $root);
make_path($store) unless -d $store;
require "./perl/language.pl";

my $port       = 3210;
my $no_browser = 0;
no warnings 'once';
my $splitter   = $gb::universal_splitter || "--simple--split--and--whatnot--";
use warnings 'once';

my $seed = 0;
my %seed_opt;
GetOptions(
	'port=i'        => \$port,
	'no-browser'    => \$no_browser,
	'seed'          => \$seed,
	'name=s'        => \$seed_opt{'name'},
	'email=s'       => \$seed_opt{'email'},
	'domain=s'      => \$seed_opt{'domain'},
	'archive-dir=s' => \$seed_opt{'archive_dir'},
	'device=s'      => \$seed_opt{'device'},
	'language=s'    => \$seed_opt{'language'},
	'code=s'        => \$seed_opt{'code'},
	'theme=s'       => \$seed_opt{'theme'},
) or die "bad options\n";

# ---------------------------------------------------------------------------
# helpers
# ---------------------------------------------------------------------------
sub jawn_home {
	my $p = shift;
	# the platform module knows USERPROFILE on Windows, where there is no HOME
	# and getpwuid is unimplemented. HOME is still the first answer on Unix.
	my $loaded = eval {
		require JawnOS::Platform;
		1;
	};
	my $h = $loaded ? JawnOS::Platform::home() : undef;
	$h = $ENV{'HOME'} || '' unless defined $h;
	$p =~ s{^~}{$h};
	return $p;
}

sub randstr {
	my $len = shift || 20;
	my @c = ( 'A' .. 'Z', 'a' .. 'z', 0 .. 9 );
	my $s = '';
	$s .= $c[ int( rand(@c) ) ] for 1 .. $len;
	return $s;
}

sub encrypter {
	my ( $secret, $content ) = @_;
	local *encrypt;
	local *decrypt;
	Crypt::Simple->import( passphrase => $secret );
	return encrypt($content);
}

# The factory seed database/initial.enc is sealed under this code (must match
# scripts/factory_seed.pl). It is not a secret - it guards an empty factory
# template - so it ships in the clear: provisioning opens the seed with it and
# re-seals the result under the user's own unlock code.
our $FACTORY_CODE = 'JAWNOS-FACTORY-SEED-v1';

sub config_exists { return -e $CONFIG; }

sub read_config {
	return unless config_exists();
	my $json = read_file($CONFIG);
	my $c = eval { decode_json $json };
	return ref $c eq 'HASH' ? $c : undef;
}

sub write_config {
	my $data = shift;
	write_file( $CONFIG, JSON::PP->new->canonical->pretty->utf8->encode($data) );
}

# a stable file the cookie-signing md5 is derived from
sub ensure_signatorial {
	my $given = shift || '';
	my $file = $given ne '' ? jawn_home($given) : jawn_home('~/.jawnos_signatorial');
	return $file if -e $file;
	my $dir = $file;
	$dir =~ s{/[^/]+$}{};
	eval { make_path($dir) } if $dir ne '' && !-d $dir;
	write_file( $file, randstr(64) . "\n" );
	return $file;
}

# a fresh machine's identity: generated once and persisted, never derived from
# the picture folder (so it is stable, and every container gets its own).
sub ensure_signatorial_id {
	my $file = jawn_home('~/.jawnos_signatorial_id');
	return $file if -e $file && -s $file;
	my $id = md5_hex( randstr(64) . time() . $$ );
	if (open my $fh, '>', $file) {
		chmod 0600, $file;
		print $fh $id, "\n";
		close $fh;
	}
	return $file;
}

sub default_search_engines {
	return [
		{ name => 'Google',     url => 'https://www.google.com/search?q=' },
		{ name => 'DuckDuckGo', url => 'https://duckduckgo.com/?q=' },
		{ name => 'Wikipedia',  url => 'https://en.wikipedia.org/wiki/' },
	];
}

# The curated themes a first boot may preselect. Kept in step with
# subroutines.pl::@theme_preset_order; setup runs before that module can load
# (it reads config.json and the database at compile time), so the slugs are
# repeated here rather than imported. A preset name is also a bare colour scheme
# name for two of them (Nord, Sage), but only the theme slugs are accepted here.
my @THEME_PRESETS = qw(
	deepjawn jawnfish adwaita cuperjawno jawndows mint nord sage mocha neon mono
	rose geek phosphor cyberpunk
);

# Slugs written before Jawndows, Cuperjawno, Jawnfish and Deepjawn were renamed.
# An older jawnos-theme.txt on an ESP partition, or a script carrying the old
# name, must still select the same room; it is written as the new slug so a
# fresh database never stores a borrowed name.
my %THEME_ALIASES = (
	windows  => 'jawndows',
	macos    => 'cuperjawno',
	cutefish => 'jawnfish',
	deepin   => 'deepjawn',
);

sub valid_theme {
	my ($name) = @_;
	return undef unless defined $name;
	$name = lc $name;
	$name =~ s/^\s+|\s+$//g;
	$name = $THEME_ALIASES{$name} if $THEME_ALIASES{$name};
	foreach my $preset (@THEME_PRESETS) {
		return $preset if $name eq $preset;
	}
	return undef;
}

# ---------------------------------------------------------------------------
# database creation (mirrors Manager.pl's /manager/configure/new_database)
# ---------------------------------------------------------------------------
sub make_database {
	my ( $cfg, $params ) = @_;
	my $code     = $params->{'code'};
	my $standard = $params->{'encryption_standard'} || 'aes-256-cbc';

	unless ( $code && $code =~ /^[0-9]{4,12}$/ ) {
		return { error => 'The unlock code must be 4-12 digits.' };
	}

	my $tmp = jawn_home('~/.president');
	make_path($tmp) unless -d $tmp;

	# one machine, one database: it lives in the store's database/ dir, its
	# sealed copy beside it in database/backups/. There is no start directory to
	# pick and no database to name.
	my $live_db  = "$store/database/jawnos.db";
	my $enc_file = "$store/database/backups/jawnos.enc";
	make_path("$store/database/backups") unless -d "$store/database/backups";
	my $working  = $tmp . '/setup_' . randstr(10) . '.db';
	unlink $working if -e $working;

	# the template: the factory seed when it is there and opens, else a fresh
	# database from the shipped schema. The seed carries the factory settings
	# (appearance and configuration defaults); the schema build carries the same
	# few defaults inserted below. Both paths live in
	# lib/JawnOS/Database/Bootstrap.pm, which the app's own first request
	# (subs::database_bootstrap) calls too - there is one implementation, not two.
	my $seeded = 0;
	my $seed_path   = JawnOS::Platform::Paths::database_seed_path(root => $root);
	my $schema_path = JawnOS::Platform::Paths::database_schema_path(root => $root);
	if ( -e $seed_path ) {
		my ($ok) = seed_from_factory(
			$seed_path, $working,
			splitter     => $splitter,
			factory_code => $FACTORY_CODE,
			standard     => $standard,
		);
		$seeded = 1 if $ok;
	}
	unless ($seeded) {
		unless ( -e $schema_path ) {
			return { error => 'database/schema.sql is missing.' };
		}
		my ($ok, $error) = build_from_schema($schema_path, $working);
		unless ($ok) {
			$error = '' unless defined $error;
			$error =~ s/\s+$//;
			return { error => "Could not build the database: $error" };
		}
	}

	my $adapter = JawnOS::DB->new(dbfile => $working);
	my $sql = $adapter->sqlite;
	my $db  = $adapter;
	$db->query('PRAGMA journal_mode=WAL');
	$db->query('PRAGMA synchronous=NORMAL');

	# the unlock code is this machine's key canary: replace whatever the seed or
	# the schema carried
	my $now = time() * 1000;
	my $level_one = $db->query('select uuid from security where level = 1')->hash;
	if ($level_one) {
		$db->update( 'security', {
			credential  => encrypter( $code, $code ),
			database    => $live_db,
			server_time => $now,
		}, { uuid => $level_one->{'uuid'} } );
	}
	else {
		$db->insert( 'security', {
			level       => 1,
			database    => $live_db,
			timestamp   => $now,
			server_time => $now,
			credential  => encrypter( $code, $code ),
			uuid        => randstr(30),
		} );
	}

	# a schema build starts with no settings; the seed already carries them
	unless ($seeded) {
		foreach my $s (
			[ 'misc', 'encryption_standard', $standard ],
			[ 'me',   'name',                $cfg->{'name'} || 'Me' ],
			[ 'me',   'warranty',            '-10d' ],
			[ 'me',   'currency',            'CAD' ],
			[ 'me',   'worth',               '0' ],
		) {
			$db->insert( 'settings', {
				app         => $s->[0],
				setting     => $s->[1],
				value       => $s->[2],
				timestamp   => $now,
				server_time => $now,
				device      => $cfg->{'device'} || 'computer',
				uuid        => randstr(20),
			} );
		}
	}

	# keep only this machine's kind: the seed carries the palette and settings for
	# every kind of machine, and setting_grabber reads the row for this device
	# only - the others are dead weight a configure panel would otherwise show
	my $this_device = $cfg->{'device'} || 'computer';
	$db->query( 'delete from settings where device is not null and device <> ?', $this_device );

	# the interface language chosen at install. It is a house-wide setting, so the
	# row carries device 'all' and every machine and device tab reads it.
	my $language = &language::valid( $cfg->{'language'} );
	$db->query( 'delete from settings where app = ? and setting = ?', 'misc', 'language' );
	$db->insert( 'settings', {
		app         => 'misc',
		setting     => 'language',
		value       => $language,
		timestamp   => $now,
		server_time => $now,
		device      => 'all',
		uuid        => randstr(20),
	} );

	# the theme chosen on the download page (or with --theme). appearance_theme is
	# a per-device setting, and the image is a computer; the row replaces the
	# factory intro theme instead of adding a second conflicting one.
	my $theme = valid_theme( $params->{'theme'} );
	if ( defined $theme ) {
		$db->query( 'delete from settings where app = ? and setting = ? and device = ?', 'misc', 'appearance_theme', $this_device );
		$db->insert( 'settings', {
			app         => 'misc',
			setting     => 'appearance_theme',
			value       => $theme,
			timestamp   => $now,
			server_time => $now,
			device      => $this_device,
			uuid        => randstr(20),
		} );
	}

	$db->query('PRAGMA wal_checkpoint(TRUNCATE)');
	undef $db;
	undef $sql;
	undef $adapter;

	# the live database is written straight out - no gate pick-a-database step -
	# and a copy is sealed beside it exactly the way the app expects. The copy is
	# checked before this returns ok: firstboot writes the unlock code and its
	# .seeded marker on the strength of this answer, and a partial live database
	# then takes the whole tree down in a crash loop.
	unlink "$live_db-wal", "$live_db-shm";
	copy($working, $live_db) or return { error => "could not write the live database at $live_db." };
	if ( !-e $live_db || !-s $live_db ) {
		return { error => "could not write the live database at $live_db." };
	}
	# the schema probe is the same one firstboot uses: an empty file or a copy
	# that stopped halfway must not be reported as a finished house. Ask
	# DBD::SQLite directly - a clean Windows box has no sqlite3 command. The
	# message keeps the shape callers and the firstboot test expect.
	my $probe = '';
	my $probe_ok = 0;
	{
		require JawnOS::DB;
		my $dbh = eval {
			my $h = JawnOS::DB->new(dbfile => $live_db)->dbh;
			$h->do('PRAGMA query_only = 1');
			$h;
		};
		if ($dbh) {
			my $count = eval { $dbh->selectrow_array('select count(*) from sync_jobs') };
			if ( defined $count && $count =~ /^\s*\d+\s*$/ ) {
				$probe = $count;
				$probe_ok = 1;
			}
			else {
				$probe = $@ || '';
			}
			eval { $dbh->disconnect };
		}
		else {
			$probe = $@ || '';
		}
	}
	if ( !$probe_ok ) {
		$probe = '' unless defined $probe;
		$probe =~ s/\s+/ /g;
		return { error => "the live database at $live_db has no schema: $probe" };
	}
	my $temp_backup = $working . '.1.db';
	backup_database($working, $temp_backup);
	# The unlock code is a passphrase, not an argv word: `-k` left it in `ps` for
	# as long as openssl ran. Hand openssl a private file and remove it after.
	require File::Temp;
	my ($pass_fh, $pass_path) = File::Temp::tempfile('jawnos-pass-XXXXXX', TMPDIR => 1, UNLINK => 0);
	chmod 0600, $pass_path;
	print $pass_fh $code;
	close $pass_fh;
	system('openssl', 'enc', '-e', '-pass', 'file:' . $pass_path, '-' . $standard, '-pbkdf2', '-in', $temp_backup, '-out', $enc_file);
	unlink $pass_path;
	unless ( -e $enc_file && -s $enc_file > 100 ) {
		return { error => 'openssl failed to encrypt the database.' };
	}
	my $appendage = $splitter . encrypter( $code, $standard );
	if ( open my $fh, '>>', $enc_file ) {
		binmode $fh;
		print $fh $appendage;
		close $fh;
	}

	if ($^O eq 'MSWin32') {
		# Windows has no shred; removing the working copies is the whole job.
		unlink $working, $temp_backup, "$working-wal", "$working-shm";
	}
	else {
		# list form: these are the house's paths, but a shell still expands a
		# `$()` that got into one of them
		for my $doomed ( $working, $temp_backup, "$working-wal", "$working-shm" ) {
			system('shred', '-u', $doomed) if -e $doomed;
		}
		system('rm', '-f', "$working-wal", "$working-shm", $temp_backup);
	}

	return { ok => 1, enc_file => $enc_file, database => $live_db, code => $code, seeded => $seeded };
}

# ---------------------------------------------------------------------------
# the one config + database step, shared by the wizard and --seed
# ---------------------------------------------------------------------------
sub build_config {
	my ( $in, $existing ) = @_;
	$in       ||= {};
	$existing ||= {};

	my $sig = ensure_signatorial( $in->{'signatorial'} );

	my $cfg = {
		%$existing,
		name           => $in->{'name'} || 'Laptop',
		language       => &language::valid( $in->{'language'} || $existing->{'language'} ),
		birthday       => $in->{'birthday'} || 'Jan. 1 2000 12pm',
		device         => $in->{'device'} || 'computer',
		domain         => $in->{'domain'} || '127.0.0.1',
		email          => $in->{'email'} || 'me@email.com',
		environment    => $in->{'environment'} || 'production',
		logfile        => $existing->{'logfile'} || '~/manager.log',
		port           => $in->{'port'} || '3000',
		working_port   => $existing->{'working_port'} || '45545',
		ws_port        => $existing->{'ws_port'} || '3001',
		ssh_port       => $existing->{'ssh_port'} || '8022',
		tunnel_port_min => $existing->{'tunnel_port_min'} || '50000',
		tunnel_port_max => $existing->{'tunnel_port_max'} || '50127',
		open_browser   => $existing->{'open_browser'} || 'yes',
		signatorial    => $sig,
		folders        => $in->{'folders'} || [ '~/Music', '~/Downloads', '~/Videos', '~/Pictures', '~/Documents' ],
		scanners       => $existing->{'scanners'} || [],
		search_engines => $existing->{'search_engines'} || default_search_engines(),
	};

	# start_dir is gone from the database's life: the one database lives in the
	# install's database/ dir, so the key is never written and a stale one from an
	# older config.json is dropped.
	delete $cfg->{'start_dir'};

	# archive_dir is a misc setting the panel owns, but a fresh seed wants it too:
	# on an appliance the second drive is mounted and named here once.
	$cfg->{'archive_dir'} = '' unless defined $cfg->{'archive_dir'};
	$cfg->{'archive_dir'} = $in->{'archive_dir'} if defined $in->{'archive_dir'};

	return ( $cfg, $sig );
}

sub run_setup {
	my $in = shift || {};
	my $existing = read_config() || {};
	&ensure_signatorial_id();
	my ( $cfg, $sig ) = build_config( $in, $existing );

	write_config($cfg);

	# zero touch: build the machine's one database now, from the factory seed, so
	# the first boot only asks for the code below. An install that already has its
	# database is left alone (re-running --setup only re-writes config.json).
	my $code;
	my $created = 0;
	unless ( -e "$store/database/jawnos.db" ) {
		$code = ( defined $in->{'code'} && $in->{'code'} =~ /^[0-9]{4,12}$/ )
			? $in->{'code'}
			: do {
				# The code becomes the house key. Perl's rand() is a seeded LCG, so
				# draw the digits from the OS instead (12 digits, not 8).
				require Crypt::PRNG;
				my $fresh = '';
				while ( length($fresh) < 12 ) {
					for my $b ( unpack 'C*', Crypt::PRNG::random_bytes(20) ) {
						next if $b >= 250;   # reject the biased top of the byte range
						$fresh .= $b % 10;
						last if length($fresh) >= 12;
					}
				}
				$fresh;
			};
		my $made = make_database( $cfg, { code => $code, theme => $in->{'theme'} } );
		unless ( $made->{'ok'} ) {
			return { ok => 0, error => $made->{'error'} || 'could not build the database' };
		}
		$created = 1;

		# A theme chosen explicitly here (--theme / JAWNOS_THEME, or the wizard)
		# is authoritative: leave the marker jawnos-theme-apply.service looks for,
		# so a jawnos-theme.txt still sitting on the ESP cannot overwrite it on the
		# next boot. Only in the image layout ($HOME/jawnos), where that marker
		# lives beside the house.
		my $theme = valid_theme( $in->{'theme'} );
		my $home = $ENV{'HOME'} || '';
		if ( defined $theme && length $home && $root eq "$home/jawnos" ) {
			my @t = gmtime(time());
			my $stamp = sprintf( '%04d-%02d-%02dT%02d:%02d:%02dZ',
				$t[5] + 1900, $t[4] + 1, $t[3], $t[2], $t[1], $t[0] );
			eval {
				write_file( "$home/.theme-applied", "$theme $stamp\n" );
				chmod 0600, "$home/.theme-applied";
			};
		}
	}

	return { ok => 1, config => $cfg, signatorial => $sig, code => $code, created => $created };
}

# ---------------------------------------------------------------------------
# wizard HTML
# ---------------------------------------------------------------------------
sub WIZARD_HTML {
	no warnings 'once';
	my $current_language = &language::valid( ( read_config() || {} )->{'language'} );
	my $language_options = join '', map {
		'<option value="' . $_->{'code'} . '"' . ( $_->{'code'} eq $current_language ? ' selected' : '' ) . '>' . $_->{'native'} . ' &mdash; ' . $_->{'name'} . '</option>'
	} @language::languages;
	my $html = <<'HTML';
<!DOCTYPE html>
<html>
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>JawnOS setup</title>
<style>
	body { font-family: system-ui, sans-serif; margin: 0; background: #101418; color: #e8eaed; }
	.wrap { max-width: 780px; margin: 0 auto; padding: 28px 20px 80px; }
	h1 small { color: #8ab4f8; font-weight: 400; }
	.step { border: 1px solid #2a3038; border-radius: 12px; padding: 18px; margin: 16px 0; background: #171c22; }
	.step.locked { opacity: .45; pointer-events: none; }
	.step h2 { margin: 0 0 12px; font-size: 18px; }
	label { display: block; margin: 10px 0 4px; font-size: 14px; color: #b8c0cc; }
	input, select, textarea { width: 100%; box-sizing: border-box; padding: 9px; border-radius: 8px; border: 1px solid #39414c; background: #0e1317; color: #e8eaed; font-size: 15px; }
	textarea { height: 90px; }
	.row { display: flex; gap: 12px; flex-wrap: wrap; }
	.row > div { flex: 1 1 200px; }
	button { padding: 10px 18px; border-radius: 8px; border: 0; background: #8ab4f8; color: #101418; font-size: 15px; font-weight: 600; cursor: pointer; }
	button.ghost { background: transparent; border: 1px solid #39414c; color: #e8eaed; }
	table { width: 100%; border-collapse: collapse; font-size: 14px; }
	td { padding: 4px 6px; border-bottom: 1px solid #232a31; }
	.ok { color: #6ee7a8; }
	.bad { color: #ff8a80; }
	.code { font-size: 32px; letter-spacing: 8px; font-weight: 700; color: #8ab4f8; }
	.note { color: #b8c0cc; font-size: 14px; }
	.msg { margin-top: 10px; font-size: 14px; }
	pre.install { background: #0e1317; border: 1px solid #39414c; border-radius: 8px; padding: 12px; overflow: auto; max-height: 220px; font-size: 13px; white-space: pre; }
</style>
</head>
<body>
<div class="wrap">
	<h1>JawnOS <small>setup</small></h1>
	<p class="note">This wizard checks your dependencies, writes <code>config.json</code> and builds you a brand-new encrypted database.</p>

	<div class="step" id="step-deps">
		<h2>1. Dependencies</h2>
		<div id="deps-body">checking&hellip;</div>
		<button class="ghost" onclick="loadDeps()">Re-check</button>
	</div>

	<div class="step locked" id="step-config">
		<h2>2. Configuration &mdash; <code>config.json</code></h2>
		<div class="row">
			<div><label>Computer name</label><input id="cfg_name" value="Laptop"></div>
			<div><label>Device</label>
				<select id="cfg_device">
					<option value="computer">computer</option>
					<option value="mobile">mobile</option>
					<option value="server">server</option>
				</select>
			</div>
		</div>
		<div class="row">
			<div><label>Email</label><input id="cfg_email" value="me@email.com"></div>
			<div><label>Domain / host</label><input id="cfg_domain" value="127.0.0.1"></div>
		</div>
		<div class="row">
			<div><label>Language (you can change it later in Configure &rarr; Misc)</label>
				<select id="cfg_language">__LANGUAGE_OPTIONS__</select>
			</div>
		</div>
		<div class="row">
			<div><label>HTTP port</label><input id="cfg_port" value="3000"></div>
		</div>
		<label>Signatorial file (any file that won't change; encrypts cookies &mdash; leave blank to generate one)</label>
		<input id="cfg_signatorial" value="">
		<label>Media folders (one per line)</label>
		<textarea id="cfg_folders">~/Music
~/Downloads
~/Videos
~/Pictures
~/Documents</textarea>
		<div class="msg" id="config-msg"></div>
		<br><button onclick="saveConfig()">Save configuration</button>
	</div>

	<div class="step locked" id="step-finish">
		<h2>3. Finish</h2>
		<p class="note">Your install is built and ready &mdash; there is nothing else to configure, and no database to pick or move. This is your unlock code:</p>
		<div class="code" id="db-code-out"></div>
		<p class="note">Write it down &mdash; you'll enter it at the gate login screen to unlock JawnOS.</p>
		<button onclick="finish()">Start JawnOS</button>
	</div>
</div>
<script>
function unlock(id) { document.getElementById(id).classList.remove('locked'); }
function val(id) { return document.getElementById(id).value; }

function installScript() {
	var pre = document.getElementById('install-script');
	return pre ? pre.textContent : '';
}

function installMsg(text) {
	var m = document.getElementById('install-msg');
	if (!m) { return; }
	m.textContent = text;
	setTimeout(function () { m.textContent = ''; }, 2000);
}

function copyInstall() {
	var text = installScript();
	if (navigator.clipboard && navigator.clipboard.writeText) {
		navigator.clipboard.writeText(text).then(function () { installMsg('Copied'); }, function () { installMsg('Copy failed'); });
	} else {
		installMsg('Copy not supported');
	}
}

function downloadInstall() {
	var blob = new Blob([installScript()], { type: 'text/x-shellscript' });
	var a = document.createElement('a');
	a.href = URL.createObjectURL(blob);
	a.download = 'jawnos-deps.sh';
	document.body.appendChild(a);
	a.click();
	document.body.removeChild(a);
	URL.revokeObjectURL(a.href);
}

async function loadDeps() {
	var body = document.getElementById('deps-body');
	body.innerHTML = 'checking&hellip;';
	try {
		var d = await (await fetch('api/deps')).json();
		if (d.error) { body.innerHTML = '<span class="bad">' + d.error + '</span>'; return; }
		var html = '<table>';
		(d.missing_tools || []).forEach(function (t) {
			html += '<tr><td class="bad">&#10007;</td><td>' + t.label + '</td><td>' + (t.package || '') + '</td></tr>';
		});
		(d.missing_modules || []).forEach(function (m) {
			html += '<tr><td class="bad">&#10007;</td><td colspan="2">' + m + '</td></tr>';
		});
		if (d.ok) { html += '<tr><td class="ok">&#10003;</td><td colspan="2">All dependencies present</td></tr>'; }
		html += '</table>';
		if (!d.ok) {
			html += '<p class="note">Run this to install what is missing, then hit Re-check:</p>';
			html += '<pre id="install-script" class="install"></pre>';
			html += '<div class="row" style="margin-top:8px;">';
			html += '<div><button onclick="copyInstall()">Copy</button> <button class="ghost" onclick="downloadInstall()">Download .sh</button> <span id="install-msg" class="note"></span></div>';
			html += '</div>';
			html += '<p class="note">Or stop this wizard (Ctrl+C in the terminal) and run <code>perl scripts/jawnos_deps.pl</code>.</p>';
		} else { unlock('step-config'); }
		body.innerHTML = html;
		if (!d.ok) {
			var pre = document.getElementById('install-script');
			if (pre) { pre.textContent = d.install_script || '(no commands generated -- install by hand, see the README)'; }
		}
	} catch (e) { body.innerHTML = '<span class="bad">' + e + '</span>'; }
}

async function post(url, data) {
	var r = await fetch(url, { method: 'POST', headers: {'Content-Type':'application/x-www-form-urlencoded'}, body: 'data=' + encodeURIComponent(JSON.stringify(data)) });
	return await r.json();
}

async function saveConfig() {
	var data = {
		name: val('cfg_name'), device: val('cfg_device'), email: val('cfg_email'),
		language: val('cfg_language'),
		domain: val('cfg_domain'), port: val('cfg_port'),
		signatorial: val('cfg_signatorial'),
		folders: val('cfg_folders').split('\n').map(function(s){return s.trim();}).filter(Boolean)
	};
	var m = document.getElementById('config-msg');
	m.innerHTML = 'building your install&hellip;';
	var res = await post('api/config', data);
	if (res.ok) {
		m.innerHTML = '<span class="ok">Saved.</span>';
		document.getElementById('db-code-out').textContent = res.code || '(existing install) ';
		unlock('step-finish');
	} else { m.innerHTML = '<span class="bad">' + (res.error || 'failed') + '</span>'; }
}

async function finish() {
	await post('api/finish', {});
	document.body.innerHTML = '<div class="wrap"><h1>All set.</h1><p>JawnOS is starting&hellip;</p></div>';
}

loadDeps();
</script>
</body>
</html>
HTML
	$html =~ s/__LANGUAGE_OPTIONS__/$language_options/;
	return $html;
}

# ---------------------------------------------------------------------------
# routes
# ---------------------------------------------------------------------------
get '/'       => sub { shift->render( data => WIZARD_HTML(), format => 'html' ) };
get '/wizard' => sub { shift->render( data => WIZARD_HTML(), format => 'html' ) };

get '/api/state' => sub {
	my $c = shift;
	$c->render( json => { config_exists => config_exists() ? 1 : 0, config => read_config() || {} } );
};

get '/api/deps' => sub {
	my $c = shift;
	my $out = `perl scripts/jawnos_deps.pl --json 2>/dev/null`;
	my $data = eval { decode_json $out };
	if ( ref $data ne 'HASH' ) {
		$data = { ok => 0, error => 'could not run the dependency check' };
	}
	elsif ( !$data->{'ok'} ) {
		$data->{'install_script'} = `perl scripts/jawnos_deps.pl --sh 2>/dev/null`;
	}
	$c->render( json => $data );
};

post '/api/config' => sub {
	my $c = shift;
	my $in = eval { decode_json $c->param('data') } || {};
	my $res = run_setup($in);
	unless ( $res->{'ok'} ) {
		return $c->render( json => { ok => 0, error => $res->{'error'} || 'could not build the database' } );
	}
	$c->render( json => { ok => 1, config => $res->{'config'}, signatorial => $res->{'signatorial'}, code => $res->{'code'} } );
};

post '/api/database' => sub {
	my $c = shift;
	my $cfg = read_config();
	return $c->render( json => { error => 'config.json does not exist yet.' } ) unless $cfg;
	my $in  = eval { decode_json $c->param('data') } || {};
	my $res = make_database( $cfg, $in );
	$c->render( json => $res );
};

post '/api/finish' => sub {
	my $c = shift;
	$c->render( json => { ok => 1 } );
	Mojo::IOLoop->timer( 0.5 => sub { exit 0 } );
};

# ---------------------------------------------------------------------------
# non-interactive seed (containers, appliances, unattended installs)
# ---------------------------------------------------------------------------
if ($seed) {
	my $in = {
		name        => $seed_opt{'name'}        || $ENV{'JAWNOS_NAME'},
		email       => $seed_opt{'email'}       || $ENV{'JAWNOS_EMAIL'},
		domain      => $seed_opt{'domain'}      || $ENV{'JAWNOS_DOMAIN'},
		language    => $seed_opt{'language'}    || $ENV{'JAWNOS_LANGUAGE'},
		archive_dir => $seed_opt{'archive_dir'} || $ENV{'JAWNOS_ARCHIVE_DIR'},
		device      => $seed_opt{'device'}      || $ENV{'JAWNOS_DEVICE'},
		code        => $seed_opt{'code'}        || $ENV{'JAWNOS_UNLOCK_CODE'},
		theme       => $seed_opt{'theme'}       || $ENV{'JAWNOS_THEME'},
	};

	# An unknown theme is a typo, not a reason to quietly ship the factory theme.
	if ( defined $in->{'theme'} && length $in->{'theme'} ) {
		my $theme = valid_theme( $in->{'theme'} );
		if ( !defined $theme ) {
			print STDERR "jawnos_setup: unknown theme '$in->{'theme'}'; choose one of: "
				. join( ', ', @THEME_PRESETS ) . "\n";
			exit 1;
		}
		$in->{'theme'} = $theme;
	}

	my $res = run_setup($in);
	if ( !$res->{'ok'} ) {
		print STDERR "jawnos_setup: $res->{'error'}\n";
		exit 1;
	}

	print "\n";
	print "JawnOS seeded non-interactively.\n\n";
	print "  config        $CONFIG\n";
	print "  database      $store/database/jawnos.db\n";
	print "  signatorial   " . ( $res->{'config'}->{'signatorial'} || '' ) . "\n";
	print "  theme         " . ( $in->{'theme'} || 'factory (Nord)' ) . "\n";
	if ( $res->{'created'} ) {
		print "  unlock code   $res->{'code'}\n";
		print "\n  The unlock code is the only key to the database. It is not\n";
		print "  stored anywhere else - save it now.\n";
	}
	else {
		print "  database      already present, left untouched\n";
	}
	print "\n";
	print "JAWNOS_CONFIG=$CONFIG\n";
	print "JAWNOS_DATABASE=$store/database/jawnos.db\n";
	print "JAWNOS_UNLOCK_CODE=$res->{'code'}\n" if $res->{'created'};
	exit 0;
}

# ---------------------------------------------------------------------------
# start
# ---------------------------------------------------------------------------
my $url = "http://127.0.0.1:$port/wizard";
print "\n";
print "========================================\n";
print " JawnOS setup wizard\n";
print " $url\n";
print "========================================\n\n";

# Open the wizard in the host app (open.url over the M1 bridge) or, on a
# desktop, through the platform shell seam (xdg-open). The wizard runs before
# the tree is serving, so the bridge below is written out by hand rather than
# through subs::device_call, which needs the runtime:
# $HOME/.jawn/device.token, 127.0.0.1:46000, one JSON request, one JSON reply.
sub open_in_host {
	my ($url) = @_;

	my $token_file = $ENV{'JAWNOS_DEVICE_TOKEN'} || (($ENV{'HOME'} // '') . '/.jawn/device.token');
	my $token = '';
	if (open(my $tf, '<', $token_file)) {
		$token = <$tf> // '';
		close $tf;
		$token =~ s/\s+//g;
	}
	return 0 unless length $token;

	my $port = $ENV{'JAWNOS_DEVICE_BRIDGE_PORT'};
	$port = (defined $port && $port =~ /^\d+$/) ? $port + 0 : 46000;

	require IO::Socket::INET;
	require IO::Select;
	my $sock = IO::Socket::INET->new(
		PeerAddr => '127.0.0.1',
		PeerPort => $port,
		Proto    => 'tcp',
		Timeout  => 1,
	);
	return 0 unless $sock;
	$sock->autoflush(1);

	my $request = eval {
		encode_json({ id => 1, token => $token, method => 'open.url', args => { url => $url } });
	};
	unless (defined $request) { close $sock; return 0; }
	my $wrote = eval {
		local $SIG{'PIPE'} = 'IGNORE';
		print {$sock} $request . "\n";
		1;
	};
	unless ($wrote) { close $sock; return 0; }

	my $answer;
	if (IO::Select->new($sock)->can_read(2)) { $answer = <$sock>; }
	close $sock;
	return 0 unless defined $answer;
	my $reply = eval { decode_json($answer) };
	return (ref $reply eq 'HASH' && $reply->{'ok'}) ? 1 : 0;
}

unless ($no_browser) {
	unless (open_in_host($url)) {
		# The seed path above never gets here, so a pristine image tree without
		# lib/ still seeds; the wizard always ships the full tree.
		require JawnOS::Platform::Shell;
		JawnOS::Platform::Shell::open_url($url);
	}
}

@ARGV = ( 'daemon', '-l', "http://127.0.0.1:$port" );
app->start;
