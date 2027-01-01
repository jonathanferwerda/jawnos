# tests-for: lib/JawnOS/Domain/
# covers:    A domain helper exists for nobody until lib/JawnOS/Domain/Loader.pm maps it: the loader's %DOMAIN_MODULE is which module owns which sub, so every sub any lib/JawnOS/Domain module defines must be in the map (and every map row must be defined by its module). The tests-for line claims the whole Domain tree so a new sub landing without its Loader row runs this test at landing (the 3D viewport cache helpers landed unmapped and reddened the trunk until the next design landing).

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use File::Find qw(find);
use RepoSource;

# A domain helper exists for nobody until lib/JawnOS/Domain/Loader.pm maps it:
# the loader's %DOMAIN_MODULE is what subs::provides() answers from and what
# AUTOLOAD uses to find the module that defines a name. v0.1.1799 defined the
# QA schedule helpers in Domain::Remote (qa_retime_local, qa_oncalendar_time,
# qa_command, ...) and left every one of them out of the map. No test noticed,
# because the new tests load Remote.pm directly, so subs::provides() was the
# only caller that would have failed - at runtime, on a person's machine.
#
# This pins the map for the QA helpers. It is deliberately scoped to qa_* : other
# sections of the map have older gaps and pinning them all at once would turn a
# regression test into an inventory.

my $root = repo_root();
my $remote = read_file("$root/lib/JawnOS/Domain/Remote.pm");
my @qa     = ($remote =~ /^sub\s+(qa_\w+)/mg);

ok( scalar @qa > 0, "Domain::Remote defines QA helpers (" . scalar(@qa) . ")" );

require JawnOS::Domain::Loader;

my @missing = grep { !subs::provides($_) } @qa;
is_deeply( \@missing, [], 'every qa_* helper is registered in the domain loader' )
	or diag( "unregistered: " . join( ', ', @missing ) );

# And the loader must name the module that really defines them, or AUTOLOAD
# would load the wrong file.
my $loader = read_file("$root/lib/JawnOS/Domain/Loader.pm");
like( $loader, qr/JawnOS::Domain::Remote' for qw\([^)]*\bqa_retime_local\b/,
	'the QA helpers are mapped to Domain::Remote' );

# The map is what AUTOLOAD reads, so a domain sub missing from it is unreachable
# by name from any other module: the call dies "Undefined subroutine" at runtime,
# on a person's machine. The qa_* check above was scoped on purpose while older
# sections of the map had gaps; they are closed now, so the whole map is pinned,
# in both directions. When the first check fails, add the name to the `qw(...)`
# for the module that defines it; scripts/where.pl <name> prints that module.
#
# The allowlist is the package plumbing, not domain helpers: the loader's own API
# (provides/preload/AUTOLOAD), the app accessor the renderer uses (Calendar.pm),
# and the OO methods of two local classes (a sync job's new/done/DESTROY, a
# lease's new/release/DESTROY). None of these is called by name through the map.
my %not_a_domain_sub = map { $_ => 1 } qw(app AUTOLOAD DESTROY done new preload provides release);

my %mapped;
while ($loader =~ /qw\(([^)]*)\)/g) {
	$mapped{$_} = 1 for split ' ', $1;
}

my (%defined, %defined_in);
my @domain_pm;
find({ wanted => sub { push @domain_pm, $File::Find::name if -f && /\.pm\z/ }, no_chdir => 1 }, "$root/lib/JawnOS/Domain");
for my $file (sort @domain_pm) {
	my ($rel) = $file =~ m{lib/(JawnOS/Domain/.+\.pm)$};
	next unless $rel;
	my $src = read_file($file);
	while ($src =~ /^\s*sub\s+([A-Za-z_]\w*)\s*(?:\(|\{)/mg) {
		$defined{$1} = 1;
		$defined_in{$1} //= $rel;
	}
}
cmp_ok(scalar(keys %defined), '>', 1000, 'the domain modules define their helpers');

my @unmapped = grep { !$mapped{$_} } sort grep { !$not_a_domain_sub{$_} } keys %defined;
is(scalar @unmapped, 0, 'every domain sub is in %DOMAIN_MODULE')
	or diag('add to Loader.pm: ' . join(', ', map { "$_ ($defined_in{$_})" } @unmapped));

my @ghosts = grep { !$defined{$_} } sort keys %mapped;
is(scalar @ghosts, 0, 'every %DOMAIN_MODULE name is defined by a module')
	or diag('mapped but not defined: ' . join(', ', @ghosts));

# The map's two checks above answer "is the name in the map" and "is the name
# defined somewhere". Neither can see a name mapped to the wrong module, and
# AUTOLOAD requires that one file and then insists on the sub: a misrouted name
# dies "&subs::<name> is mapped to <module>, which does not define <name>" on a
# person's machine. v0.1.3363 added motion_tail, movement_start_gap and
# navigation_place_archive to the Appointment2 row while writing their bodies in
# Device2.pm, so every own-GPS place capture died inside an eval: the phone kept
# no current place and fell back to a public place. The map is the wiring, so it
# is checked here, once, for every row.
my %mod_of;
while ($loader =~ /'([A-Za-z0-9_:]+)'\s+for\s+qw\(([^)]*)\)/g) {
	my ($module, $names) = ($1, $2);
	$mod_of{$_} = $module for split ' ', $names;
}
ok( scalar(keys %mod_of) > 1000, 'the map names a module for every helper' );

my (%defines, %read);
for my $name ( keys %mod_of ) {
	my $module = $mod_of{$name};
	next if $read{$module}++;
	my $file = "$root/lib/" . join( '/', split /::/, $module ) . '.pm';
	my $src  = eval { read_file($file) } // '';
	$defines{$module} = {};
	$defines{$module}->{$1} = 1 while $src =~ /^\s*sub\s+([A-Za-z_]\w*)\s*(?:\(|\{)/mg;
}
my %owner;
for my $module ( sort keys %defines ) {
	$owner{$_} //= $module for keys %{ $defines{$module} };
}
my @misrouted = grep { !$defines{ $mod_of{$_} }->{$_} } sort keys %mod_of;
ok( !@misrouted, 'every mapped name is defined by the module its row names' )
	or diag( 'mapped to the wrong module: '
		. join( ', ', map { "$_ -> $mod_of{$_} (defined in " . ( $owner{$_} // 'nowhere' ) . ')' } @misrouted ) );

done_testing();
