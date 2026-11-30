# tests-for: lib/JawnOS.pm lib/JawnOS/Manager.pm lib/JawnOS/Domain/Git.pm templates/layouts/manager.html.ep public/js/manager/lazy.js
# covers:    The `?string=` token a layout appends to an asset URL is the content
#            digest scripts/compress_assets.pl writes after a pull, with the
#            version as the fallback; the bundle and the app/layout chunks carry
#            no token and revalidate on their content ETag.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/../lib";
use Test::More;
use File::Temp qw(tempdir);
use File::Slurp qw(read_file write_file);

require JawnOS;   # the app class only: Manager.pm is loaded by startup

my $dir = tempdir(CLEANUP => 1);
my $manifest = "$dir/asset_version";

is(JawnOS::asset_version_token($manifest, 'v1'), 'v1',
	'a missing manifest falls back to the version');
write_file($manifest, "0123456789abcdef0123456789abcdef\n");
is(JawnOS::asset_version_token($manifest, 'v1'), '0123456789abcdef0123456789abcdef',
	'a valid digest is the token');
write_file($manifest, "  ABCDEF0123456789ABCDEF0123456789  \n");
is(JawnOS::asset_version_token($manifest, 'v1'), 'abcdef0123456789abcdef0123456789',
	'surrounding space and case are normalized');
write_file($manifest, "not a digest\n");
is(JawnOS::asset_version_token($manifest, 'v1'), 'v1',
	'a malformed manifest falls back');
write_file($manifest, "\n");
is(JawnOS::asset_version_token($manifest, 'v1'), 'v1',
	'an empty manifest falls back');

# The layouts ask the stash first, so a manager page gets the content token, and
# keep the version for an app that renders them without the manager's
# before_dispatch hook. The bundle is tokenless: its content ETag is the
# validator, so an mtime-only checkout still answers 304.
my $root = "$FindBin::Bin/..";
my $manager = read_file("$root/templates/layouts/manager.html.ep");
ok(index($manager, q{?string=<%= $c->stash('asset_version') || $string %>}) >= 0,
	'manager stylesheets and scripts carry the asset token');
unlike($manager, qr{/js/manager/bundle\.js\?string=},
	'the bundle URL carries no version token');
like($manager, qr{var jawnos_version = '<%= \$string %>';},
	'the page version still drives the reload check');
ok(index($manager, q{<link rel="preload" as="script" href="/js/manager/bundle.js" />}) >= 0,
	'the preload points at the tokenless bundle');

my $lazy = read_file("$root/public/js/manager/lazy.js");
unlike($lazy, qr{/js/manager/app\.js\?files=[^']*&string=},
	'app chunks are tokenless');
unlike($lazy, qr{/js/manager/layout\.js\?string=},
	'the layout chunk is tokenless');
like($lazy, qr{/js/manager/app\.js\?files=' \+ encodeURIComponent\(key\)},
	'the app chunk still names its files');

my $manager_pm = read_file("$root/lib/JawnOS/Manager.pm");
like($manager_pm, qr{our \$asset_version = JawnOS::asset_version_token},
	'the manager reads the manifest token');

my $git = read_file("$root/lib/JawnOS/Domain/Git.pm");
like($git, qr{compress_assets\.pl},
	'the post-pull hook warms the asset sidecars');
like($git, qr{prebuild_bundle\.pl},
	'the post-pull hook prebuilds the bundle');

done_testing();
