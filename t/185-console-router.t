# tests-for: lib/ perl/ public/js/chunks/console_router.js public/js/manager/websocket/01_message_handler.js public/js/manager/websocket.js perl/Websocket.pl lib/JawnOS/Manager/Part31.pm lib/JawnOS/Domain/Render.pm t/lib/console_router_matrix.js public/js/manager/windows/01_storage.js scripts/open_app.pl
# covers:    The console channel routes named commands and never evals a frame.

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use Cwd qw(abs_path);
use File::Find qw(find);

my $root = abs_path("$FindBin::Bin/..");

sub source {
	my ($rel) = @_;
	open(my $fh, '<', "$root/$rel") or die "open $rel: $!";
	local $/;
	my $text = <$fh>;
	close $fh;
	return $text;
}

my $router = source('public/js/chunks/console_router.js');
like($router, qr/function jawnosConsoleRun\(payload\)/, 'the router exposes one entry point');
like($router, qr/var jawnosConsoleCommands\s*=\s*\{/, 'commands are a name table');
like($router, qr/Object\.prototype\.hasOwnProperty\.call\(jawnosConsoleCommands/, 'inherited names are not commands');
like($router, qr/var jawnosConsoleExact\s*=\s*\{/, 'static instructions are an exact lookup');
like($router, qr/function jawnosConsoleLegacyRun/, 'legacy strings are parsed, not evaluated');
my $evals = () = $router =~ /\beval\s*\(/g;
is($evals, 2, 'the router has exactly two evals (the marked terminal and the validated browser command)');
like($router, qr/terminalJs:\s*function/, 'one eval is the explicit terminal command');
like($router, qr/browserCommand:\s*function/, 'the other eval is the validator-gated browser command');
like($router, qr/jawnosChunkRegister\('console',/, 'the router registers a swappable console chunk factory');

# The console is a developer tool: its router is a chunk, outside the core
# websocket split, so an edit there is a chunk revision, not a page refresh.
my $ws_index = source('public/js/manager/websocket.js');
like($ws_index, qr/\[\[js-split\]\]/, 'the websocket index keeps its split manifest');
unlike($ws_index, qr/00_console_router\.js/, 'the console router is out of the core websocket split');
ok(!-e "$root/public/js/manager/websocket/00_console_router.js", 'the router no longer lives in websocket/');

my $handler = source('public/js/manager/websocket/01_message_handler.js');
like($handler, qr/wsConsoleRun\(data\['console'\]\)/, 'the message handler routes the console frame through the lazy wrapper');
unlike($handler, qr/jawnosConsoleRun\(data\['console'\]\)/, 'the message handler no longer calls the router directly');
like($handler, qr/jawnosChunkMount\('console',\s*'\/js\/chunks\/console_router\.js'/,
	'the lazy wrapper mounts the console router chunk by URL');
like($handler, qr/window\.jawnos_page_parts && window\.jawnos_page_parts\.chunks/,
	'the chunk version comes from jawnos_page_parts.chunks');
like($handler, qr/wsConsoleQueue = \[\];/, 'a failed load drops the queued commands');
unlike($handler, qr/eval\(data\[/, 'the frame is never evaluated');

# The gallery_images frame and its sender were removed in v0.1.1114; the
# handler outlived the frame and would walk a gallery nothing can trigger.
unlike($handler, qr/gallery_images/, 'no dead gallery_images frame is handled');
like($handler, qr/data\['type'\] == 'html'/, 'the neighbouring html frame is still routed');
like($handler, qr/else if \( data\['alert'\] \)/, 'and the alert frame still follows it');

my $websocket = source('perl/Websocket.pl');
like($websocket, qr/sub console_command\s*\{/, 'the server builds command objects');

my $part31 = source('lib/JawnOS/Manager/Part31.pm');
like($part31, qr/cmd => 'smsSend'/, 'sms send is a command object');
like($part31, qr/cmd => 'smsMms'/, 'sms mms is a command object');

my $storage = source('public/js/manager/windows/01_storage.js');
like($storage, qr/function jawnosOpenApp\(/, 'the app opener is a named function');
like($storage, qr/existing\.remove\(\);.*appWindowOpener\(i, jawnosWindowTimestamp\(\)/s,
	'the opener drops the appointment shell before rendering the app window');
like($router, qr/openApp:\s*function/, 'the app opener is a console command');
like(source('scripts/open_app.pl'), qr/cmd => 'openApp'/, 'the helper sends the openApp command');

my $render = source('lib/JawnOS/Domain/Render.pm');
like($render, qr/console_command\('terminalJs', \$command, 'terminal'\)/, 'the terminal is the named JS command, with its marker');

# Every console send is a command object now. A string literal in `console =>`
# is the legacy shape the router only just tolerates, so it must not come back.
my (@console_strings, %used_commands);
find({ no_chdir => 1, wanted => sub {
	return unless /\.(?:pm|pl)$/;
	open(my $fh, '<', $_) or return;
	while (my $line = <$fh>) {
		next if $line =~ /^\s*#/;
		push @console_strings, "$File::Find::name: $line"
			if $line =~ /console\s*=>\s*(\S)/ && index('&${(', $1) < 0;
		while ($line =~ /console_command\(\s*'([A-Za-z][A-Za-z0-9_]*)'/g) {
			$used_commands{$1} = 1;
		}
	}
	close $fh;
}}, "$root/lib", "$root/perl");

is(scalar @console_strings, 0, 'no console send carries a JS string any more')
	or diag(@console_strings[0 .. ($#console_strings > 4 ? 4 : $#console_strings)]);

my %table = map { /^\t([A-Za-z_][A-Za-z0-9_]*):\s*function/ ? ($1 => 1) : () } split /\n/, $router;
my @missing = sort grep { !$table{$_} } keys %used_commands;
is(scalar @missing, 0, 'every console command sent by the server is in the router table')
	or diag("missing from the table: @missing");

# The matrix runs only where node is available; the suite stays runnable without it.
my $node = $ENV{'JAWNOS_NODE'} || '';
if (!$node) {
	for my $c ( '/home/jawn/.local/opt/node/bin/node', '/usr/bin/node', '/usr/local/bin/node' ) {
		if (-x $c) { $node = $c; last; }
	}
}
SKIP: {
	skip 'node is not installed', 1 unless $node;
	my $matrix = "$root/t/lib/console_router_matrix.js";
	my $file = "$root/public/js/chunks/console_router.js";
	my $out = `$node $matrix $file 2>&1`;
	is($? >> 8, 0, 'the command matrix passes') or diag($out);
}

# The server's smsMms command carries the parts as a JSON string (json_chars);
# the router must decode it before jawnSmsMms, which stringifies the array.
SKIP: {
	skip 'node is not installed', 1 unless $node;
	my $file = "$root/public/js/chunks/console_router.js";
	my $js = <<'JS';
const fs=require('fs'), vm=require('vm'), assert=require('assert');
const code=fs.readFileSync(process.argv[1],'utf8');
const ctx={console:{warn(){},error(){},log(){}},JSON,window:{},document:{hidden:false},
  location:{reload(){}},$:()=>({}),Math};
vm.createContext(ctx); vm.runInContext(code,ctx);
let seen=null;
ctx.jawnSmsMms=(d,t,p,u)=>{ seen=p; return 'ok'; };
ctx.window.__jawnSmsResult=()=>{};
let seenApp=null;
ctx.jawnosOpenApp=(app)=>{ seenApp=app; return true; };
ctx.jawnosConsoleRun({cmd:'openApp',args:['chat']});
assert(seenApp === 'chat', 'openApp dispatched');
ctx.jawnosConsoleRun({cmd:'smsMms',args:['555','hi','[{"path":"/x","mime":"image/png"}]','u1']});
assert(Array.isArray(seen) && seen[0].path === '/x', 'string parts parsed');
seen=null;
ctx.jawnosConsoleRun({cmd:'smsMms',args:['555','hi',[{path:'/y',mime:'image/png'}],'u1']});
assert(Array.isArray(seen) && seen[0].path === '/y', 'array parts passed');
let seenOpen=null;
ctx.appWindowOpener=(...a)=>{ seenOpen=a; };
ctx.jawnosConsoleRun({cmd:'appWindowOpener',args:['music']});
assert(seenOpen && seenOpen[2] && seenOpen[2].visible === 'yes', 'a bare open asks for a visible window');
ctx.jawnosConsoleRun({cmd:'appWindowOpener',args:['music', 123, {}]});
assert(seenOpen && seenOpen[2] && Object.keys(seenOpen[2]).length === 0, 'an explicit state is kept');
console.log('smsMms-ok');
JS
	my $out = '';
	if (open(my $fh, '-|', $node, '-e', $js, $file)) { local $/; $out = <$fh> // ''; close $fh; }
	is($? >> 8, 0, 'the smsMms command decodes its parts and a bare open is visible') or diag($out);
}

done_testing();
