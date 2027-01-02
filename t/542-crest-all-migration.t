# tests-for: lib/JawnOS/Domain/Accounting.pm lib/JawnOS/Domain/Crypt.pm
# covers:    A settings restore can leave the house crest on a named device row
#            while every reader looks at 'all'. The crest_rows_all backfill moves
#            the same verified record, re-seals its key for 'all' with the current
#            suds, and copies the 512px image. It never overwrites an 'all' row,
#            never mints a key, leaves the source rows, and reports an unreadable
#            key instead of guessing at one.
#
# Everything here writes to a throwaway SQLite file this test creates; the live
# database is never touched and no crest key is printed.

use strict;
use warnings;
no warnings 'once';
no warnings 'redefine';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JawnOSTest;
use File::Temp qw(tempfile);
use Mojo::SQLite;
use Mojo::JSON qw(decode_json encode_json);
use MIME::Base64 qw(encode_base64 decode_base64);

my $machine = 'aaaabbbbccccddddeeeeffff00001111';
local *subs::signatorial_designer = sub { $machine };
local *subs::device_setter = sub { 'computer' };

# The current suds the backfill re-seals under. Never written to a log here.
my $suds = 'test-suds-current';

# Stub the pieces that need a live vault and a log; preload first so loading the
# real module cannot replace the local stubs.
&subs::preload('vault_read');
&subs::preload('say_it');
local *subs::vault_read = sub { ($suds) };
my @said;
local *subs::say_it = sub { push @said, join('', map { defined $_ ? $_ : '' } @_) };

# --------------------------------------------------------------- a scratch DB
my ($fh, $dbfile) = tempfile('jawnos-crest-all-XXXXXX', TMPDIR => 1, UNLINK => 1);
close $fh;
my $sql = Mojo::SQLite->new('sqlite:' . $dbfile);
my $db  = $sql->db;
$db->query('create table settings (setting text, value text, timestamp text, '
	. 'id integer primary key autoincrement, app text, server_time text, device text, '
	. 'browser_tab_id text, uuid text, ost text, subsetting text, seed text)');
$db->query('create table cache (app text, context text, subcontext text, data text, '
	. 'device text, timestamp text, server_time text, uuid text, ost text)');
$db->query('create table remote_machines (uuid text, signatorial text, deletions text, server_time text, ost text)');
$db->query('create table sync_log (id integer primary key autoincrement, '
	. 'server_time text, signatorial text, tbl text, app text, uuid text, '
	. 'scope text, additional text, ost text)');
$db->query('create table notes (uuid text, app text, text text, timestamp text, '
	. 'server_time text, ost text)');
$db->query('create table appointments (uuid text, app text, timestamp text, '
	. 'server_time text, ost text)');
$db->query('create table continent (uuid text, app text, timestamp text, '
	. 'server_time text, ost text)');
# note_decrypter walks the retained credential history on a miss.
$db->query('create table security (uuid text, credential text, level text, ost text)');
my @st = stat($dbfile);
$gb::database_holder = {
	server_time => &subs::rightNow(),
	database    => $dbfile,
	db          => $db,
	dbh         => $db->dbh,
	sql         => $sql,
	pid         => $$,
	dev         => $st[0],
	ino         => $st[1],
};
$subs::say_quiet = 1;
$subs::sync_table_cache = undef;

sub get_setting {
	my ($app, $setting, $device) = @_;
	my $rows = $db->query('select value, server_time from settings where app = ? and setting = ? and device = ? order by id',
		$app, $setting, $device)->hashes;
	return $rows->[-1];
}

# the fixture: a house crest signed by its own key, the key sealed with suds,
# and the 512px image payload the settings sync carries
my ($pub, $priv) = &subs::crest_key_generate();
ok(&subs::crest_key_ok($priv), 'fixture minted a Crest key (hybrid Ed25519 + ML-DSA-65)');
my $record = {
	uuid        => 'crest-uuid-test',
	name        => 'Home',
	pubkey      => encode_base64($pub, ''),
	fingerprint => &subs::crest_fingerprint($pub),
	dhash       => '0123456789abcdef',
	version     => 1,
	issued      => '1750000000000',
	origin      => 'https://127.0.0.1:45545',
};
my $signed = &subs::crest_sign_record($record, $priv);
ok($signed && &subs::crest_verify_record($signed), 'fixture record verifies before the migration');
my $sealed = &subs::note_encrypter($suds, encode_base64($priv, ''));
ok(defined $sealed && length $sealed, 'fixture sealed the key with the current suds');
my $image = encode_json({
	uuid  => 'crest-uuid-test',
	dhash => '0123456789abcdef',
	image => 'data:image/jpeg;base64,AAAA',
	at    => 1750000000000,
});

# Seed the restored laptop: everything on 'computer', nothing on 'all'.
&subs::setting_setter({ app => '__president', setting => 'crest', device => 'computer',
	value => encode_json($signed), server_time => '1000' });
&subs::setting_setter({ app => '__president', setting => 'crest_key', device => 'computer',
	value => $sealed, server_time => '1000' });
&subs::setting_setter({ app => '__president', setting => 'crest_image', device => 'computer',
	value => $image, server_time => '1000' });
is(&subs::crest_record_read()->{'uuid'}, undef, 'before the migration nothing is readable from all');

# ----------------------------------------------------------------- the backfill
my $backfill = &subs::backfills()->{'crest_rows_all'};
ok($backfill, 'the crest_rows_all migration is registered');
my $status = $backfill->();
is($status, 1, 'the migration records itself as done');

# The same record - uuid, house key and signature - now reads from 'all'.
my $all = &subs::crest_record_read();
is($all->{'uuid'}, $signed->{'uuid'}, 'the record uuid moved to all');
is($all->{'pubkey'}, $signed->{'pubkey'}, 'the house public key is the same');
is($all->{'sig'}, $signed->{'sig'}, 'the signature is the same');
is($all->{'dhash'}, $signed->{'dhash'}, 'so is the drawing hash');
ok(&subs::crest_verify_record($all), 'the copied record still verifies');

# The key opens with the current suds and is the fixture private key.
my $unsealed = &subs::crest_key_read($suds);
is($unsealed // '', $priv, 'the re-sealed key matches under the current suds');
is(encode_base64($unsealed // '', ''), encode_base64($priv, ''), 'and it is the same house key');

# The image payload moved verbatim.
is(&subs::setting_grabber({ app => '__president', setting => 'crest_image', device => 'all' }),
	$image, 'the 512px image payload moved to all');

# The source rows are left in place as the backup.
is(get_setting('__president', 'crest', 'computer')->{'value'}, encode_json($signed),
	'the computer crest row is untouched');
is(get_setting('__president', 'crest_key', 'computer')->{'value'}, $sealed,
	'the computer sealed key is untouched');
is(get_setting('__president', 'crest_image', 'computer')->{'value'}, $image,
	'the computer image row is untouched');

# A second run writes nothing at all.
my $before = $db->query('select app, setting, device, value, server_time from settings order by app, setting, device, value')->hashes;
$backfill->();
my $after = $db->query('select app, setting, device, value, server_time from settings order by app, setting, device, value')->hashes;
is_deeply($after, $before, 'a second run is a no-op');

# ------------------------------------------------------- an unreadable key skip
# Restore the same shape, but the key was sealed under a suds this machine does
# not hold. The record and image may still move; the key must not be guessed at.
$db->query('delete from settings');
my $other_sealed = &subs::note_encrypter('a-suds-from-another-house', encode_base64($priv, ''));
&subs::setting_setter({ app => '__president', setting => 'crest', device => 'computer',
	value => encode_json($signed), server_time => '2000' });
&subs::setting_setter({ app => '__president', setting => 'crest_key', device => 'computer',
	value => $other_sealed, server_time => '2000' });
&subs::setting_setter({ app => '__president', setting => 'crest_image', device => 'computer',
	value => $image, server_time => '2000' });
@said = ();
$status = $backfill->();
is($status, 1, 'an unreadable key does not fail or hold the migration open');
ok(&subs::crest_verify_record(&subs::crest_record_read()), 'the verified record still moved to all');
my $all_key_after = &subs::setting_grabber({ app => '__president', setting => 'crest_key', device => 'all' });
ok(!(defined $all_key_after && length $all_key_after),
	'no unreadable key was copied to all');
is(get_setting('__president', 'crest_key', 'computer')->{'value'}, $other_sealed,
	'and the source key is left alone');
is(&subs::setting_grabber({ app => '__president', setting => 'crest_image', device => 'all' }),
	$image, 'the image still moves when only the key is unreadable');
ok(scalar(grep { /cannot be unsealed with the current suds/ } @said),
	'the skip is reported in words');

done_testing();
