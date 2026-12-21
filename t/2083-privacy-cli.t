# tests-for: scripts/privacy_filter.pl lib/JawnOS/Domain/PrivacyFilter.pm docs/privacy-filter.md
# covers:    The outside/Zed privacy_filter.pl CLI reads the house privacy
#            setting and known names, and filters SQL column headers too.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use JSON::PP qw(decode_json encode_json);
use File::Temp qw(tempdir);
use DBI;
use JawnOSTest;

my $root = root();
local $ENV{HOME} = sandbox();
delete $ENV{'JAWNOS_PRIVACY_NAMES'};

sub run_script {
	my (@args) = @_;
	my $pid = open(my $fh, '-|', $^X, "$root/scripts/privacy_filter.pl", @args);
	die "cannot run privacy_filter.pl: $!" unless $pid;
	local $/;
	my $out = <$fh> // '';
	close $fh;
	return ($? >> 8, $out);
}

my $tmp = tempdir(CLEANUP => 1);
my $db_file = "$tmp/house.db";
my $db = DBI->connect("dbi:SQLite:dbname=$db_file", '', '', { RaiseError => 1, PrintError => 0 });
$db->do('create table settings (id integer primary key, app text, setting text, value text, device text, timestamp text)');
$db->do('create table people (name text)');
$db->do('create table mailbox (contact text, person text)');
$db->do('create table notes (note text)');
$db->do('insert into settings (app, setting, value, device, timestamp) values (?,?,?,?,?)',
	undef, '__president', 'privacy_filter',
	encode_json({ extra_terms => ['Secret Project'], known_places => ['Secret Hill'], sensitive_terms => ['secret ailment'] }),
	'all', '2026-01-01');
$db->do('insert into people (name) values (?)', undef, 'Jordan');
$db->do('insert into mailbox (contact, person) values (?,?)', undef, 'Morgan', 'Casey');
$db->do('insert into notes (note) values (?)', undef, 'safe');
$db->disconnect;

my $file = "$tmp/note.txt";
open(my $fh, '>', $file) or die $!;
print {$fh} "Meet Secret Project with Jordan and Morgan at Secret Hill, secret ailment, mail jane\@example.com\n";
close $fh;

my ($code, $out) = run_script('--db', $db_file, '--file', $file, '--json');
is($code, 0, 'the CLI exits 0 with a house database');
my $json = eval { decode_json($out) };
ok(ref $json eq 'HASH' && $json->{'ok'}, 'the CLI emits JSON');
like($json->{'text'}, qr/\[redacted term\]/, 'house extra terms, places and known names become a custom label');
like($json->{'text'}, qr/\[redacted sensitive\]/, 'configured sensitive terms become a sensitive label');
unlike($json->{'text'}, qr/Secret Project|Secret Hill|Jordan|Morgan|Casey|secret ailment|jane\@example\.com/,
	'none of the house terms, places, names, sensitive terms or email leak');

my ($scode, $sout) = run_script('--db', $db_file, '--sql',
	'select note as "jane@example.com" from notes', '--json');
is($scode, 0, 'SQL mode exits 0');
my $sjson = eval { decode_json($sout) };
ok(ref $sjson eq 'HASH' && $sjson->{'ok'}, 'SQL mode emits JSON');
is($sjson->{'rows'}[0][0], 'safe', 'the cell value is still present');
unlike($sjson->{'columns'}[0], qr/jane\@example\.com/, 'the column header is filtered too');
like($sjson->{'columns'}[0], qr/\[redacted email\]/, 'with the readable email label');

done_testing();
