# tests-for: lib/JawnOS/Domain/Ai2.pm lib/JawnOS/Controller/manager_configure4.pm templates/configure/plat_setting_list.html.ep public/js/manager/configure/03_platform_misc.js perl/help/topics_functions.pl
# covers:    The Ollama Cloud list is house-wide and can be filled from the
#            models the house already holds. The phone's list was saved on its
#            own `mobile` row while the reader looked only at `all`, so its
#            picker offered no direct cloud model at all. The reader now asks
#            the house row first and falls back to the device row only when the
#            house row is absent; an empty house row is a deliberate none. A
#            cloud model's upstream catalogue id comes from `remote_model` (or
#            the local alias stripped), and "Add all installed" merges every
#            cloud model on this machine and its peers into the shared list.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Slurp qw(read_file);
use JawnOSTest;

my $ai2  = read_file(root() . '/lib/JawnOS/Domain/Ai2.pm');
my $ctl  = read_file(root() . '/lib/JawnOS/Controller/manager_configure4.pm');
my $tpl  = read_file(root() . '/templates/configure/plat_setting_list.html.ep');
my $js   = read_file(root() . '/public/js/manager/configure/03_platform_misc.js');
my $help = read_file(root() . '/perl/help/topics_functions.pl');

# --- local alias to the upstream catalogue id -------------------------------
is(subs::ai_ollama_cloud_upstream({ model => 'deepseek-v4.1-flash:cloud', remote_model => 'deepseek-v4.1-flash:1017' }),
	'deepseek-v4.1-flash:1017', 'remote_model is the id the direct transport calls');
is(subs::ai_ollama_cloud_upstream({ model => 'gemma4:cloud' }), 'gemma4',
	'a :cloud alias strips back to the catalogue name');
is(subs::ai_ollama_cloud_upstream({ model => 'gpt-oss:20b-cloud' }), 'gpt-oss:20b',
	'a tagged -cloud alias keeps its tag');
is(subs::ai_ollama_cloud_upstream({ name => 'qwen3:8b-cloud' }), 'qwen3:8b',
	'name is read when model is absent');
is(subs::ai_ollama_cloud_upstream({ model => 'moondream:latest' }), '',
	'a local model is not a cloud model');
is(subs::ai_ollama_cloud_upstream({ model => 'qwen3:8b' }), '',
	'an ordinary local tag is not a cloud model');
is(subs::ai_ollama_cloud_upstream({}), '', 'an empty row is not a cloud model');

# --- the house row answers first, a device row only when it is absent ------
{
	no warnings 'redefine';
	local *subs::setting_grabber = sub {
		my ($arg) = @_;
		return '["house:one"]' if defined $arg->{'device'} && $arg->{'device'} eq 'all';
		return '["device:two"]';
	};
	is_deeply(subs::ai_ollama_cloud_models(), ['house:one'],
		'the shared house row wins');
}
{
	no warnings 'redefine';
	local *subs::setting_grabber = sub {
		my ($arg) = @_;
		return undef if defined $arg->{'device'} && $arg->{'device'} eq 'all';
		return '["device:two"]';
	};
	is_deeply(subs::ai_ollama_cloud_models(), ['device:two'],
		'a list saved on one device still answers when the house row is absent');
}
{
	no warnings 'redefine';
	local *subs::setting_grabber = sub {
		my ($arg) = @_;
		return '[]' if defined $arg->{'device'} && $arg->{'device'} eq 'all';
		return '["device:two"]';
	};
	is_deeply(subs::ai_ollama_cloud_models(), [],
		'an empty house row is a deliberate none, not an old device list');
}

# --- Add all installed merges and dedupes into the shared list -------------
{
	no warnings 'redefine';
	local *subs::ai_ollama_cloud_models = sub { [ 'gpt-oss:20b' ] };
	local *subs::ai_ollama_cloud_installed = sub {
		[ 'gpt-oss:20b', 'gemma4:31b', 'deepseek-v4.1-flash:1017' ];
	};
	my $saved;
	local *subs::ai_ollama_cloud_set = sub { $saved = [ @{ $_[0] } ]; return $saved };
	my $got = subs::ai_ollama_cloud_share_installed();
	is_deeply($got, [ 'gpt-oss:20b', 'gemma4:31b', 'deepseek-v4.1-flash:1017' ],
		'the installed cloud models join the list, with no duplicate');
	is_deeply($saved, $got, 'and the shared list is written');
}

# --- the panel, route and guide expose the operation ------------------------
like($ctl, qr/ai_ollama_cloud_share_installed/, 'the route adds every installed model');
like($ctl, qr/\$c->param\('share'\)/, 'from a share request');
like($tpl, qr/id="ollama_cloud_share"/, 'the panel has an Add all installed button');
like($js, qr/#ollama_cloud_share/, 'the button has a handler');
like($js, qr/share:\s*1/, 'and posts the share request');
like($help, qr/Add all installed/, 'the help topic names the button');
like($ai2, qr/sub ai_ollama_cloud_upstream/, 'Ai2 reads the upstream id from a daemon row');

done_testing();
