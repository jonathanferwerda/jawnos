#!/usr/bin/perl
# Emit the typed route catalogue for the jawn-web route bridge.
#
# The rows come from the generated app-action registry
# (perl/gb/app_actions_generated.pl), one row per app/do route:
#   name app.do, method, path, kind, declared params, required params, confirm.
#
#   perl scripts/engine_route_catalog.pl [--out FILE] [--check]
#
# --check compares the file that would be written with the checked-in one and
# exits 1 on drift; the emitted file is engine/crates/jawn-web-net/src/routes_generated.rs.
use strict;
use warnings;
no warnings 'once';

use Cwd qw(abs_path);
use FindBin;
use Getopt::Long qw(GetOptions);

my $root = abs_path("$FindBin::Bin/..");
my $default_out = "$root/engine/crates/jawn-web-net/src/routes_generated.rs";
my %opt = (out => $default_out);
GetOptions(\%opt, 'out=s', 'check') or usage(2);

chdir $root or die "engine_route_catalog: cannot enter $root: $!\n";
require './perl/gb/app_actions_generated.pl';
my @rows = sort { ($a->{app} // '') cmp ($b->{app} // '') || ($a->{do} // '') cmp ($b->{do} // '') }
	grep {
		ref $_ eq 'HASH'
			&& length($_->{app} // '')
			&& length($_->{do} // '')
			&& length($_->{route} // '')
	} @gb::app_actions_generated;

sub usage {
	my ($exit) = @_;
	print STDERR "usage: perl scripts/engine_route_catalog.pl [--out FILE] [--check]\n";
	exit $exit;
}

sub rust_str {
	my ($value) = @_;
	$value = '' unless defined $value;
	$value =~ s/\\/\\\\/g;
	$value =~ s/"/\\"/g;
	$value =~ s/\n/\\n/g;
	$value =~ s/\r/\\r/g;
	$value =~ s/\t/\\t/g;
	return '"' . $value . '"';
}

sub rust_list {
	my (@items) = @_;
	return '&[]' unless @items;
	return '&[' . join(', ', map { rust_str($_) } @items) . ']';
}

my @lines;
push @lines, '// GENERATED FILE - do not edit by hand.';
push @lines, '// Written by scripts/engine_route_catalog.pl from perl/gb/app_actions_generated.pl.';
push @lines, '// Regenerate and verify with:';
push @lines, '//   perl scripts/engine_route_catalog.pl';
push @lines, '//   perl scripts/engine_route_catalog.pl --check';
push @lines, '';
push @lines, 'pub static ROUTES: &[RouteSpec] = &[';
for my $row (@rows) {
	my $app = $row->{app} // '';
	my $do = $row->{do} // '';
	my $name = $app . '.' . $do;
	my $kind = ($row->{kind} // 'read') eq 'read' ? 'RouteKind::Read' : 'RouteKind::Write';
	my @params = sort keys %{ ref $row->{params} eq 'HASH' ? $row->{params} : {} };
	my @required = sort keys %{ ref $row->{required} eq 'HASH' ? $row->{required} : {} };
	my $confirm = defined $row->{confirm} ? 'Some(' . rust_str($row->{confirm}) . ')' : 'None';
	push @lines, "\tRouteSpec {";
	push @lines, "\t\tname: " . rust_str($name) . ",";
	push @lines, "\t\tapp: " . rust_str($app) . ",";
	push @lines, "\t\taction: " . rust_str($do) . ",";
	push @lines, "\t\tmethod: " . rust_str($row->{method} // 'get') . ",";
	push @lines, "\t\tpath: " . rust_str($row->{route} // '') . ",";
	push @lines, "\t\tkind: $kind,";
	push @lines, "\t\tparams: " . rust_list(@params) . ",";
	push @lines, "\t\trequired: " . rust_list(@required) . ",";
	push @lines, "\t\tconfirm: $confirm,";
	push @lines, "\t},";
}
push @lines, '];';
push @lines, '';
my $content = join("\n", @lines);

if ($opt{check}) {
	open(my $fh, '<', $opt{out}) or die "engine_route_catalog: cannot read $opt{out}: $!\n";
	my $current = do { local $/; <$fh> };
	close $fh;
	if (!defined $current || $current ne $content) {
		print STDERR "engine_route_catalog: $opt{out} is stale; run perl scripts/engine_route_catalog.pl\n";
		exit 1;
	}
	print "engine_route_catalog: $opt{out} is current (" . scalar(@rows) . " routes)\n";
	exit 0;
}

open(my $out, '>', $opt{out}) or die "engine_route_catalog: cannot write $opt{out}: $!\n";
print $out $content;
close $out or die "engine_route_catalog: cannot close $opt{out}: $!\n";
print "engine_route_catalog: wrote " . scalar(@rows) . " routes to $opt{out}\n";
exit 0;
