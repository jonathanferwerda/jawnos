# tests-for: lib/JawnOS/Manager/Part29.pm docs/privacy-filter.md
# covers:    The Coding sql tool filters column header aliases as well as values.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Temp qw(tempdir);
use File::Path qw(make_path);
use DBI;
use JawnOSTest;

my $root = root();
local $ENV{HOME} = sandbox();

my $tmp = tempdir(CLEANUP => 1);
make_path("$tmp/jawnos/database");
my $dbfile = "$tmp/jawnos/database/jawnos.db";
my $db = DBI->connect("dbi:SQLite:dbname=$dbfile", '', '',
	{ RaiseError => 1, PrintError => 0 });
$db->do('create table notes (note text)');
$db->do('insert into notes (note) values (?)', undef, 'safe');
$db->disconnect;

require "$root/lib/JawnOS/Manager/Part29.pm";
no warnings 'redefine';
local *subs::home = sub { my ($p) = @_; $p =~ s{^~}{$tmp}; return $p };
local *subs::setting_grabber = sub { return '' };

my $out = Manager::coding_execute(undef, {
	action => 'sql',
	sql => 'select note as "jane@example.com" from notes',
}, {}, { access => 'guard' });
like($out, qr/safe/, 'the cell value is present');
unlike($out, qr/jane\@example\.com/, 'the column header alias is filtered');
like($out, qr/\[\[EMAIL_\d+\]\]|\[redacted email\]/, 'with an email label');

done_testing();
