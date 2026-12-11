# tests-for: templates/padlock.html.ep templates/denial.html.ep
# covers:    The padlock frame wears one fixed surface - black with white text -
#            so the locked screen and an app's window look the same, and a
#            private app's denial window is black rather than a random colour.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);

my $root = "$FindBin::Bin/..";

sub slurp {
	my ($file) = @_;
	return read_file("$root/$file");
}

my $padlock = slurp('templates/padlock.html.ep');
like($padlock, qr/my \$frame_colour = '#000000'/, 'the padlock frame is black');
like($padlock, qr/my \$frame_ink = '#ffffff'/, 'with white text');
unlike($padlock, qr/random_colour_grabber|contrast_ink/,
	'and picks no random theme colour or contrast ink');
like($padlock, qr/background-color:<%=\s*\$frame_colour %>;color:<%=\s*\$frame_ink %>;/,
	'both are inline on the frame every context shares');

my $denial = slurp('templates/denial.html.ep');
like($denial, qr/#denial_window\s*\{[^}]*random_background_colour/s,
	'an ordinary denial keeps its random page colour');
like($denial, qr/#denial_window\.denial_private\s*\{[^}]*background-color:\s*#000000/s,
	'a private app denial window is black');
like($denial, qr/#denial_window\.denial_private\s*\{[^}]*color:\s*#ffffff/s,
	'with white text');

done_testing();
