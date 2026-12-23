#!/usr/bin/perl
# Emit the Manager's clock state JSON for the native engine Clock screen.
#
# It calls the same subs::clock_state() that GET /manager/clock/state renders, so
# the native screen reads the existing Manager state without a second schema.
#
#   perl scripts/engine_clock_state.pl
#
# JAWNOS_ROOT names the tree when this script is copied outside its checkout.
use strict;
use warnings;

use Cwd qw(abs_path);
use FindBin;
use JSON::PP ();

my $root = $ENV{'JAWNOS_ROOT'} || abs_path("$FindBin::Bin/..");
chdir $root or die "engine_clock_state: no jawnos tree at $root: $!\n";

# A bare script is not a Manager worker; Manager.pl returns the app object.
$ENV{PURPOSE} = '';
require './perl/Manager.pl';

my $state = &subs::clock_state();
print JSON::PP->new->canonical->encode($state), "\n";
exit 0;
