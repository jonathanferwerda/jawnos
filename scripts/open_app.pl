#!/usr/bin/perl
# Open an app's own window (not the appointment record of the same name) on a
# live manager tab. Run from the house: perl scripts/open_app.pl chat
use strict;
use warnings;

use FindBin qw($RealBin);
chdir "$RealBin/.." or die "no jawnos dir at $RealBin/..\n";
$ENV{PURPOSE} = '';
eval { require './perl/Websocket.pl'; 1 } or die "open_app: no house here (config.json?)\n";

my $app = shift @ARGV // '';
$app =~ s/[^A-Za-z0-9_.-]//g;
die "usage: open_app.pl <app>\n" unless length $app;
my $sent = &Websocket::send('tab', { console => { cmd => 'openApp', args => [ $app ] } });
print $sent ? "opened $app\n" : "no live manager tab\n";
