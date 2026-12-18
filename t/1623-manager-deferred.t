# tests-for: lib/JawnOS/Manager/Deferred.pm lib/JawnOS/Manager.pm perl/help.pl perl/crew.pl perl/AddressDirectory.pl perl/tls.pl perl/webauthn.pl perl/tunnel.pl perl/junderground.pl
# tests-for: lib/JawnOS/Domain/Ai.pm lib/JawnOS/Domain/Ai2.pm lib/JawnOS/Domain/Say.pm lib/JawnOS/Domain/House.pm lib/JawnOS/Domain/Guide.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Controller/manager_phone.pm
# covers:    PURPOSE-gated deferred loading of the pure-package perl files:
#            the eager sets per pool, AUTOLOAD-on-first-call dispatch in a
#            gated worker, the defined-& probe semantics callers rely on, and
#            the drift pins between Manager.pm's load list, Deferred.pm's
#            registry and the subs the deferred files actually define.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file write_file);
use File::Temp qw(tempdir);
use RepoSource;

my $root = repo_root();
require "$root/lib/JawnOS/Manager/Deferred.pm";

# ---- the eager decision ------------------------------------------------------
for my $file (keys %JawnOS::Manager::Deferred::FILE_PACKAGE, './perl/junderground.pl') {
	ok(JawnOS::Manager::Deferred::eager_for($file, undef), "$file is eager with no PURPOSE (tests/scripts load whole)");
	ok(JawnOS::Manager::Deferred::eager_for($file, ''), "$file is eager for an empty PURPOSE");
	ok(JawnOS::Manager::Deferred::eager_for($file, 'main'), "$file is eager on the main pool");
}
ok(JawnOS::Manager::Deferred::eager_for('./perl/AddressDirectory.pl', 'websocket'),
	'AddressDirectory is eager on websocket (the defined-& relay probe lives there)');
ok(JawnOS::Manager::Deferred::eager_for('./perl/AddressDirectory.pl', 'peer'),
	'AddressDirectory is eager on the peer server too');
ok(!JawnOS::Manager::Deferred::eager_for('./perl/help.pl', 'websocket'), 'help is deferred on websocket');
ok(!JawnOS::Manager::Deferred::eager_for('./perl/crew.pl', 'alarm'), 'crew is deferred on alarm');
ok(JawnOS::Manager::Deferred::eager_for('./perl/webauthn.pl', 'locker'), 'webauthn is eager on locker');
ok(!JawnOS::Manager::Deferred::eager_for('./perl/webauthn.pl', 'watch'), 'webauthn is deferred on watch');
ok(!JawnOS::Manager::Deferred::eager_for('./perl/junderground.pl', 'teletype'), 'junderground is deferred on teletype');
ok(JawnOS::Manager::Deferred::eager_for('./perl/subroutines.pl', 'websocket'),
	'a file with no eager set is never deferred (safe default)');

# ---- AUTOLOAD dispatch on a fixture package ----------------------------------
my $dir = tempdir(CLEANUP => 1);
my $fixture = "$dir/FixtureDeferred.pl";
write_file($fixture, <<'PERL');
package FixtureDeferred;
use strict;
sub hello { return 'ran:' . ($_[0] // '') }
sub other { return 'other' }
1;
PERL

ok(!JawnOS::Manager::Deferred::loaded($fixture), 'fixture is not loaded before install');
ok(JawnOS::Manager::Deferred::install_autoload('FixtureDeferred', $fixture), 'AUTOLOAD installed for the fixture package');
ok(!JawnOS::Manager::Deferred::loaded($fixture), 'installing AUTOLOAD does not load the file');
ok(!defined &FixtureDeferred::hello,
	'defined-& probe is false before load (the semantics Domain feature probes rely on)');
is(&FixtureDeferred::hello('x'), 'ran:x', 'first call loads the file and dispatches');
ok(JawnOS::Manager::Deferred::loaded($fixture), 'fixture is loaded after the first call');
is(&FixtureDeferred::other(), 'other', 'second call dispatches to the now-defined sub');
ok(!JawnOS::Manager::Deferred::install_autoload('FixtureDeferred', $fixture),
	'installing again is a no-op once the file is loaded');
eval { &FixtureDeferred::nope() };
like($@, qr{does not define it}, 'a sub the file does not define dies naming the file, not with a bare undefined');

# ---- drift pins: registry vs Manager.pm vs the files ---------------------------
my $manager = read_file("$root/lib/JawnOS/Manager.pm");
my @manager_loads = sort ($manager =~ m{load_for_purpose\('(\./perl/[^']+)'\)}g);
my @registered = sort (keys %JawnOS::Manager::Deferred::FILE_PACKAGE, './perl/junderground.pl');
is_deeply(\@manager_loads, \@registered,
	'Manager.pm gates exactly the files Deferred.pm registers, in neither direction any more')
	or diag("Manager.pm: @manager_loads\nregistry:  @registered");
like($manager, qr{MANAGER_SUB_FILE}, 'Manager::AUTOLOAD consults the deferred Manager-sub map');

for my $file (@registered) {
	my $src = read_file("$root/$file");
	for my $pkg (@{ $JawnOS::Manager::Deferred::FILE_PACKAGE{$file} || [] }) {
		like($src, qr{^\s*package \Q$pkg\E\b}m, "$file still declares package $pkg");
	}
}
like(read_file("$root/perl/junderground.pl"), qr/^\s*package Manager\b/m,
	'junderground.pl declares package Manager so a deferred require cannot land it in Deferred');

my %jg_defined = map { $_ => 1 } (read_file("$root/perl/junderground.pl") =~ /^sub\s+(\w+)\s*\{/mg);
is_deeply([ sort keys %JawnOS::Manager::Deferred::MANAGER_SUB_FILE ], [ sort keys %jg_defined],
	'the deferred Manager-sub map names exactly the subs junderground.pl defines')
	or diag('map only: ' . join(', ', grep { !$jg_defined{$_} } sort keys %JawnOS::Manager::Deferred::MANAGER_SUB_FILE)
		. '; file only: ' . join(', ', grep { !$JawnOS::Manager::Deferred::MANAGER_SUB_FILE{$_} } sort keys %jg_defined));

# ---- a real deferred file loads on first call ----------------------------------
ok(!JawnOS::Manager::Deferred::loaded('./perl/tls.pl'), 'tls.pl is not loaded yet in this process');
JawnOS::Manager::Deferred::install_autoload('tls', './perl/tls.pl');
my $providers = &tls::dns_providers();
ok(JawnOS::Manager::Deferred::loaded('./perl/tls.pl'), 'calling tls::dns_providers loaded tls.pl');
ok((grep { $_->{'id'} eq 'manual' } @{$providers}), 'the dispatched call returned the real data');

# junderground.pl is deferred without a package AUTOLOAD (Manager::AUTOLOAD
# dispatches its subs), so prove Deferred::require_file still defines them in
# Manager, never in Deferred itself.
JawnOS::Manager::Deferred::require_file('./perl/junderground.pl');
ok(defined &Manager::jg_grade, 'requiring junderground through Deferred defines Manager::jg_grade');
ok(!defined &JawnOS::Manager::Deferred::jg_grade, 'and does not leak it into Deferred');

# Feature probes do not trigger AUTOLOAD: the call sites that need crew, help
# or AddressDirectory load the file before probing (the old eager behaviour).
for my $spec (
	[ 'lib/JawnOS/Domain/Ai.pm', qr/require '\.\/perl\/crew\.pl'/ ],
	[ 'lib/JawnOS/Domain/Say.pm', qr/require '\.\/perl\/crew\.pl'/ ],
	[ 'lib/JawnOS/Domain/Ai2.pm', qr/require '\.\/perl\/crew\.pl'/ ],
	[ 'lib/JawnOS/Domain/House.pm', qr/require '\.\/perl\/AddressDirectory\.pl'/ ],
	[ 'lib/JawnOS/Domain/Guide.pm', qr/require '\.\/perl\/help\.pl'/ ],
	[ 'lib/JawnOS/Controller/manager_help.pm', qr/require '\.\/perl\/help\.pl'/ ],
	[ 'lib/JawnOS/Controller/manager_phone.pm', qr/require '\.\/perl\/crew\.pl'/ ],
	[ 'perl/help.pl', qr/require '\.\/perl\/crew\.pl'/ ],
) {
	my ($rel, $re) = @$spec;
	like(read_file("$root/$rel"), $re, "$rel loads its probe target before probing");
}

done_testing();
