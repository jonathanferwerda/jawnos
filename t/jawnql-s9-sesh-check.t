# tests-for: lib/JawnOS/Controller/sesh_check.pm
# covers:    jawnql S9 (job 00000954 remainder): sesh_check.pm opens and probes
#            the backup/restored database through the JawnOS::DB adapter
#            instead of direct Mojo::SQLite connections.
use strict;
use warnings;
use utf8;

use FindBin;
use Test::More;

my $path = "$FindBin::Bin/../lib/JawnOS/Controller/sesh_check.pm";
open my $fh, '<:encoding(UTF-8)', $path or die "cannot read $path: $!";
local $/;
my $src = <$fh>;
close $fh;

unlike($src, qr/Mojo::SQLite->new/, 'sesh_check opens no Mojo::SQLite connection directly');
unlike($src, qr/^use Mojo::SQLite;/m, 'sesh_check does not import Mojo::SQLite');
like($src, qr/JawnOS::DB->new\(dbfile => \$database\)/, 'sesh_check probes the database through the JawnOS::DB adapter');
my $open = () = $src =~ /JawnOS::DB->new\(dbfile => \$database\)/g;
is($open, 2, 'both the sealed-backup and plain .db branches use the adapter');

done_testing();
