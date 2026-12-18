# tests-for: lib/JawnOS/Domain/Run.pm lib/JawnOS/Domain/GuideAudit.pm lib/JawnOS/Domain/PersonaAudit.pm lib/JawnOS/Domain/RefreshRate.pm lib/JawnOS/Domain/CodingToolsAudit.pm lib/JawnOS/Domain/Accounting.pm lib/JawnOS/Domain/Name.pm
# covers:    The audit cadences are one answer for the whole house. Every
#            enabled/cadence read asks the `all` device row, a local write lands
#            on that row, and the boot backfills copy the old per-class value
#            there and collapse duplicate ai_house rows.

use strict;
use warnings;
use utf8;
no warnings 'once';

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

my $root = root();
my %reads = (
	'Run.pm'              => [ qw(where_audit_enabled where_audit_cadence) ],
	'GuideAudit.pm'       => [ qw(guide_audit_enabled guide_audit_cadence) ],
	'PersonaAudit.pm'     => [ qw(persona_audit_enabled persona_audit_cadence) ],
	'RefreshRate.pm'      => [ qw(refresh_rate_enabled refresh_rate_cadence) ],
	'CodingToolsAudit.pm' => [ qw(coding_tools_audit_enabled coding_tools_audit_cadence) ],
);
foreach my $file ( sort keys %reads ) {
	my $src = read_file("$root/lib/JawnOS/Domain/$file");
	foreach my $setting ( @{ $reads{$file} } ) {
		like(
			$src,
			qr/setting_grabber\(\{[^\n]*setting\s*=>\s*'$setting'[^\n]*device\s*=>\s*'all'/,
			"$file: $setting asks the house row"
		);
	}
}

my $name = read_file("$root/lib/JawnOS/Domain/Name.pm");
like($name, qr/%AUDIT_HOUSE_SETTING\s*=\s*map/, 'Name.pm lists the audit house settings');
like(
	$name,
	qr/\$dev\s*=\s*&warranty_device\(\)\s*if\s*!\$sync\s*&&\s*\(\$app\s*\/\/\s*''\)\s*eq\s*'__president'\s*&&\s*\$AUDIT_HOUSE_SETTING\{/,
	'a local audit write lands on the house row'
);

my $acct = read_file("$root/lib/JawnOS/Domain/Accounting.pm");
like($acct, qr/'audit_cadence_house_wide'\s*=>\s*sub/, 'the cadence backfill is registered');
like($acct, qr/'ai_house_dedupe_v1'\s*=>\s*sub/, 'the ai_house dedupe backfill is registered');
like($acct, qr/device\s*=>\s*&warranty_device\(\)/, 'the cadence backfill writes the all row');
like($acct, qr/delete from ai_house where rowid not in/, 'the dedupe removes duplicate machines');
like($acct, qr/create unique index if not exists idx_ai_house_machine on ai_house \(machine\)/i, 'the dedupe adds the unique machine index');

my $run = read_file("$root/lib/JawnOS/Domain/Run.pm");
like($run, qr/create unique index if not exists idx_ai_house_machine on ai_house \(machine\)/i, 'the heartbeat adds the unique machine index');

done_testing();
