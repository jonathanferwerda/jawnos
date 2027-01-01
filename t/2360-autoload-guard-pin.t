#!/usr/bin/perl
# tests-for: lib/ lib/JawnOS/Domain/Loader.pm lib/JawnOS/Controller/*.pm lib/JawnOS/Routes/*.pm perl/*.pl lib/JawnOS/Domain/*.pm lib/JawnOS/Domain/*/*.pm lib/JawnOS/Manager/*.pm lib/JawnOS/PDF/*.pm lib/JawnOS/Video/*.pm lib/JawnOS/Sco/*.pm .agents/skills/team-leader/SKILL.md .agents/skills/subagent-brief/SKILL.md
# covers:    Team feedback 00000005: a `defined &subs::name` guard on a lazy
#            Domain Loader name never triggers AUTOLOAD, so the guarded branch
#            is dead until something else loads the module (a controller guard
#            left the design kernel and geometry routes answering a dead-route
#            error, job 00001153). Controllers, routes, entry scripts and lib
#            modules (job 00001233 wave 3) call a Loader-mapped sub directly, or
#            require its module first; and the team briefs reserve the test file
#            number in the assignment.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use File::Find ();
use Test::More;

my $root = "$FindBin::Bin/..";

# ---- the pitfall, in a process that loaded only the Domain Loader ------------
require JawnOS::Domain::Loader;

ok(subs::provides('design_kernel_handle'), 'the Domain Loader maps design_kernel_handle');
ok(!defined &subs::design_kernel_handle, 'a mapped sub is lazy before the first direct call: defined & reads false');
my $called = eval { &subs::design_kernel_handle({ op => 'registry' }) };
is($@, '', 'the first direct call goes through AUTOLOAD and loads the module');
ok(ref $called eq 'HASH', 'the direct call answers the module result');
ok(defined &subs::design_kernel_handle, 'only after that call does defined & become true');

# ---- no dead guard in the controller, route or entry-script layer -----------
# ---- no dead guard in the controller, route, entry or lib layer ----------------
my @lib_pm;
File::Find::find({ wanted => sub { push @lib_pm, $File::Find::name if -f && /\.pm\z/ }, no_chdir => 1 }, "$root/lib");
my @targets = (
	glob("$root/lib/JawnOS/Controller/*.pm"),
	glob("$root/lib/JawnOS/Routes/*.pm"),
	glob("$root/perl/*.pl"),
	sort @lib_pm,
);
ok(scalar(@targets) > 10, 'the scan sees the controller, route, entry-script and lib files');
is($subs::DOMAIN_MODULE{'design_kernel_handle'}, 'JawnOS::Domain::Design::Analysis',
	'the Loader map is readable for a scan');

my @dead;
# A guard that checks whether the app boot loaded a module is deliberate in a
# pure CLI/index process: loading the module there would defeat the point.
my %INTENTIONAL = (
	'lib/JawnOS/Domain/PrivacyFilter.pm' => {
		setting_grabber => 'a pure process reads the house privacy row directly rather than loading Name.pm',
		db_select       => 'a pure process reads names straight from SQLite rather than loading the DB layer',
	},
);
my $guarded = 0;
for my $file (@targets) {
	open my $fh, '<', $file or next;
	my @lines = <$fh>;
	close $fh;
	for my $i (0 .. $#lines) {
		my $line = $lines[$i];
		next if $line =~ /^\s*#/;
		while ($line =~ /defined\s*\(?\s*&subs::([A-Za-z_][A-Za-z0-9_]*)/g) {
			my $name = $1;
			next unless subs::provides($name);
			$guarded++;
			# a require/use/preload in the window loads the module before the guard,
			# and a require-first idiom may require it right after the guard too
			my $from = $i > 6 ? $i - 6 : 0;
			my $to = $i + 4 <= $#lines ? $i + 4 : $#lines;
			my $window = join('', @lines[$from .. $to]);
			next if $window =~ /\brequire\b/ || $window =~ /\buse\s+JawnOS\b/ || $window =~ /subs::preload\b/;
			(my $rel = $file) =~ s{^\Q$root\E/+}{};
			next if $INTENTIONAL{$rel} && $INTENTIONAL{$rel}{$name};
			push @dead, "$rel:" . ($i + 1) . " guards &subs::$name (lazy Loader name -> "
				. $subs::DOMAIN_MODULE{$name} . ')';
		}
	}
}
is(scalar(@dead), 0, 'no controller, route, entry script or lib module guards a lazy Loader name with defined &subs::')
	or diag("dead defined-&subs:: guards (call &subs::x directly, or require the module first):\n"
		. join("\n", map { "  $_" } @dead));

# ---- the team briefs carry the two feedback rules ----------------------------
my $leader_skill = _read("$root/.agents/skills/team-leader/SKILL.md");
my $brief_skill  = _read("$root/.agents/skills/subagent-brief/SKILL.md");
like($leader_skill, qr/reserve the test file number/i, 'the leader brief reserves a test file number in the assignment');
like($leader_skill, qr/defined &subs::/, 'the leader brief names the defined-&subs:: AUTOLOAD pitfall');
like($leader_skill, qr/leaders work their own slices/i, 'the leader brief says leaders work their own slices');
like($brief_skill, qr/t\/NNNN/, 'the subagent brief reserves a t/NNNN file number');

sub _read {
	my ($path) = @_;
	open my $fh, '<', $path or return '';
	my $text = do { local $/; <$fh> };
	close $fh;
	return defined $text ? $text : '';
}

done_testing();
