# tests-for: templates/budget/settings.html.ep templates/configure/agent_tools.html.ep templates/configure/app_measures.html.ep templates/configure/app_notification.html.ep templates/configure/appointment_list.html.ep templates/configure/crypto_setting_list.html.ep templates/configure/device_lister/body.html.ep templates/configure/dns_clients.html.ep templates/configure/home_plate.html.ep templates/configure/map_setting_list.html.ep templates/configure/me_setting_list.html.ep templates/configure/misc_setting_list.html.ep templates/configure/oauth_clients.html.ep templates/configure/packaging.html.ep templates/configure/pay_setting_list.html.ep templates/configure/plat_setting_list.html.ep templates/configure/pseudonym_list.html.ep templates/configure/store_setting_list.html.ep templates/configure/system_setting_list.html.ep templates/configure/tunnels.html.ep templates/configure/utility_pools.html.ep templates/configure/weather_setting_list.html.ep
# covers:    the data-reading markers on Configure's settings controls and the
#            status cells beside them, so a learned Guide reading can find a
#            stored setting or a displayed value by a stable name rather than a
#            translated label.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use RepoSource;

my $ROOT = repo_root();

my @templates = qw(
	templates/budget/settings.html.ep
	templates/configure/agent_tools.html.ep
	templates/configure/app_measures.html.ep
	templates/configure/app_notification.html.ep
	templates/configure/appointment_list.html.ep
	templates/configure/crypto_setting_list.html.ep
	templates/configure/device_lister/body.html.ep
	templates/configure/dns_clients.html.ep
	templates/configure/home_plate.html.ep
	templates/configure/map_setting_list.html.ep
	templates/configure/me_setting_list.html.ep
	templates/configure/misc_setting_list.html.ep
	templates/configure/oauth_clients.html.ep
	templates/configure/packaging.html.ep
	templates/configure/pay_setting_list.html.ep
	templates/configure/plat_setting_list.html.ep
	templates/configure/pseudonym_list.html.ep
	templates/configure/store_setting_list.html.ep
	templates/configure/system_setting_list.html.ep
	templates/configure/tunnels.html.ep
	templates/configure/utility_pools.html.ep
	templates/configure/weather_setting_list.html.ep
);

my %source;
foreach my $path (@templates) {
	$source{$path} = read_file("$ROOT/$path");
	like($source{$path}, qr/data-reading=/, "$path marks at least one reading");
}

# --- a stored setting's current value --------------------------------------
like($source{'templates/configure/misc_setting_list.html.ep'},
	qr/data-reading="configure\.misc\.<%= &subs::html_name\(\$dev\) %>\.<%= \$corner_setting %>"/,
	'Misc keys a per-device appearance control by its device and setting name');
like($source{'templates/configure/misc_setting_list.html.ep'},
	qr/data-reading="configure\.misc\.<%= &subs::html_name\(\$dev\) %>\.<%= \$active_theme \? 'texture_override' : 'texture' %>"/,
	'and a theme-dependent control by its device and the setting it writes');
like($source{'templates/configure/misc_setting_list.html.ep'},
	qr/data-reading="configure\.misc\.<%= &subs::html_name\(\$dt\) %>\.<%= \$key %>"/,
	'Misc keys a general per-device setting by its device and key');
like($source{'templates/configure/me_setting_list.html.ep'},
	qr/data-reading="configure\.me\.<%= &subs::html_name\(\$d\) %>\.time_zone"/,
	'Me marks the device time zone under its device');
like($source{'templates/configure/me_setting_list.html.ep'},
	qr/data-reading="configure\.me\.<%= &subs::html_name\(\$d\) %>\.<%= \$m %>"/,
	'and a per-device setting by its device and name');
like($source{'templates/configure/plat_setting_list.html.ep'},
	qr/data-reading="configure\.plat\.<%= \$setting %>"/,
	'Plat keys an AI role model by the role setting');
like($source{'templates/configure/plat_setting_list.html.ep'},
	qr/data-reading="configure\.plat\.<%= \$agent->\[0\] %>\.thinking_off"/,
	'and a Thinking switch by its agent');
like($source{'templates/configure/weather_setting_list.html.ep'},
	qr/data-reading="configure\.weather\.radar_hours"/,
	'Weather marks the radar history setting');
like($source{'templates/configure/crypto_setting_list.html.ep'},
	qr/data-reading="configure\.crypto\.valuation"/,
	'Crypto marks its valuation choice');
like($source{'templates/configure/pay_setting_list.html.ep'},
	qr/data-reading="configure\.pay\.interac_currency"/,
	'Pay marks a non-secret setting');
like($source{'templates/configure/store_setting_list.html.ep'},
	qr/data-reading="configure\.store\.<%= &subs::html_name\(\$d\) %>\.<%= \$m %>"/,
	'Store keys a per-device setting by its device and name');
like($source{'templates/budget/settings.html.ep'},
	qr/data-reading="configure\.budget\.increments"/,
	'Budget marks its graph increment setting');

# --- a status or a row, keyed by a stable name -----------------------------
like($source{'templates/configure/system_setting_list.html.ep'},
	qr/data-reading="configure\.system\.<%= lc\(\$s->\{'table'\}\) %>\.count"/,
	'Sys keys a database total by its table');
like($source{'templates/configure/system_setting_list.html.ep'},
	qr/data-reading="configure\.system\.<%= &subs::html_name\(\$device\) %>\.<%= \$w->\{'key'\} %>\.min"/,
	'and a worker count by its device and pool');
like($source{'templates/configure/system_setting_list.html.ep'},
	qr/data-reading="configure\.system\.<%= &subs::html_name\(\$dt\) %>\.cache_folders"/,
	'and cache folders by their device');
like($source{'templates/configure/plat_setting_list.html.ep'},
	qr/data-reading="configure\.plat\.records_waiting"/,
	'Plat marks its findings-waiting count');

like($source{'templates/configure/device_lister/body.html.ep'},
	qr/data-reading="configure\.device\.update_method"/,
	'Dev marks the update method by a stable name');
like($source{'templates/configure/dns_clients.html.ep'},
	qr/data-reading="configure\.dns\.client\.<%= lc\(\$dc->\{'uuid'\}\) %>\.name"/,
	'DNS keys a client field by its uuid');
like($source{'templates/configure/oauth_clients.html.ep'},
	qr/data-reading="configure\.oauth\.<%= lc\(\$oc->\{'uuid'\}\) %>\.provider"/,
	'OAuth keys a client field by its uuid');
like($source{'templates/configure/home_plate.html.ep'},
	qr/data-reading="configure\.home_plate\.<%= lc\(\$hpd->\{'uuid'\}\) %>\.action"/,
	'the home plate keys a flag action by its uuid');
like($source{'templates/configure/tunnels.html.ep'},
	qr/data-reading="configure\.tunnel\.<%= lc\(\$tun->\{'uuid'\}\) %>\.ip"/,
	'a tunnel keys its address by its uuid');
like($source{'templates/configure/packaging.html.ep'},
	qr/data-reading="configure\.packaging\.<%= \$p %>\.<%= \$pc %>"/,
	'packaging keys a field by its package and field name');
like($source{'templates/configure/utility_pools.html.ep'},
	qr/data-reading="configure\.utility\.pool\.<%= \$one->\{'id'\} %>\.seconds"/,
	'a pool keys its pace by the pool id');

# --- every literal name follows the scheme --------------------------------
my @named;
for my $file ( sort keys %source ) {
	while ( $source{$file} =~ /data-reading="([^"]*)"/g ) {
		my $name = $1;
		next if $name =~ /<%/;    # a name composed from the template's own key
		next if $name =~ /'/;     # a name built by concatenation in a Perl string
		push @named, [ $file, $name ];
	}
}
ok( scalar @named >= 12, 'the Configure surfaces carry a dozen or more static reading names' );
for my $pair ( @named ) {
	my ( $file, $name ) = @$pair;
	like( $name, qr/\A[a-z0-9][a-z0-9_.-]*\z/,
		"$file names a reading '$name' in the lowercase scheme" );
}

done_testing();
