# tests-for: lib/JawnOS/Domain/Render.pm templates/layouts/manager.html.ep
# covers:    a signatorial identity file with trailing blank lines is trimmed
#            and healed on read/write, and the Manager boot script JSON-escapes
#            the signatorial so a stray newline cannot break every inline var

use strict;
use warnings;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use Mojo::JSON qw(encode_json);
use JawnOSTest;

require JawnOS::Domain::Render;

my $dir = tempdir(CLEANUP => 1);
my $home_id = "$dir/home_id";
my $mirror_id = "$dir/mirror_id";
my $clean = '0123456789abcdef0123456789abcdef';

local $gb::signatorial = undef;
local *subs::signatorial_identity_file = sub { $home_id };
local *subs::signatorial_identity_mirror = sub { $mirror_id };

# The real laptop state: the identity file ends with two newlines. The old
# reader chomped one, then `$` accepted the remaining newline and kept it.
write_file($home_id, "$clean\n\n");
write_file($mirror_id, "$clean\n\n");
my $id = &subs::signatorial_designer();
is($id, $clean, 'a legacy double-newline identity is returned without whitespace');
is(read_file($home_id), "$clean\n", 'the home identity file is healed to one newline');
is(read_file($mirror_id), "$clean\n", 'the mirror identity file is healed to one newline');

# Writing an already-newlined value must not add another newline every boot.
local $gb::signatorial = undef;
is(&subs::signatorial_identity_write("$clean\n\n"), $clean,
	'the writer trims surrounding whitespace');
is(read_file($home_id), "$clean\n", 'the writer leaves exactly one trailing newline');

# The boot script must carry a JS string literal, not a raw quoted value that
# a newline can split across lines.
my $layout = read_file('templates/layouts/manager.html.ep');
like($layout, qr/var signatorial = <%== encode_json\(\$signatorial \/\/ ''\) %>;/,
	'the Manager boot script JSON-escapes the signatorial');
unlike($layout, qr/var signatorial = "<%= \$signatorial %>";/,
	'the signatorial is not interpolated raw into a double-quoted string');
my $boot = 'var signatorial = ' . encode_json("$clean\n") . ';';
unlike($boot, qr/\n/, 'an encoded signatorial stays on one JS line');

done_testing();
