# tests-for: public/js/manager/handlers.js lib/JawnOS/Manager/Core1_tables_hooks.pm templates/ public/js/ lib/ perl/ public/js/store.js public/js/manager/windows.js public/js/manager/keyboard/03_editor_switcher.js public/js/manager/office/03_docx.js public/js/manager/thejawn_companion.js public/js/manager/page_agent.js public/js/manager/help/05_labels.js lib/JawnOS/Domain/Say.pm lib/JawnOS/Domain/Clock.pm lib/JawnOS/Manager/Part22.pm
# covers:    no template, JS string or Perl helper carries an inline on*= handler; the one core module binds them

use strict;
use warnings;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib";
use Test::More;
use File::Find;
use File::Slurp qw(read_file);
use RepoSource;

# Phase 1 of the CSP hardening: the markup no longer names an event handler in
# an attribute. Each template carries the server's values in data-jw-* and one
# core script (public/js/manager/handlers.js) calls the same function the old
# handler called. The scan is case-insensitive because HTML treats onClick and
# onclick as the same attribute. It matches only the real events, so an
# unrelated data-once="yes" is not mistaken for a handler.

my $root = repo_root();

my $handler = qr/\bon(?:click|change|input|submit|load|error|keyup|keydown|mouseover|mouseout|focus|blur|dblclick|contextmenu)\s*=/i;

my @templates;
find(
	{ no_chdir => 1, wanted => sub { push @templates, $File::Find::name if -f $_ && /\.ep\z/ } },
	"$root/templates",
);
ok(scalar(@templates) > 100, 'the templates tree was read (' . scalar(@templates) . ' files)');

my @left;
for my $file (sort @templates) {
	my $line = 0;
	my $in_script = 0;
	for my $row (split /\n/, read_file($file), -1) {
		$line++;
		# A property assigned from inside a <script> block (b.onclick = ...)
		# is not an inline attribute and the CSP does not block it; only the
		# markup's own on*= attributes are the target here.
		if ($row =~ /<script\b/i) { $in_script = 1; }
		(my $rel = $file) =~ s{^\Q$root/\E}{};
		push @left, "$rel:$line: $row" if !$in_script && $row =~ $handler;
		if ($row =~ m{</script>}i) { $in_script = 0; }
	}
}
is_deeply(\@left, [], 'no inline on*= event handler remains in templates/')
	or diag(join("\n", @left));

# Phase 2: the same rule reaches the two places that build markup outside the
# templates tree - the Perl helpers that render a window icon, and the JS that
# fills a window after an ajax response. What the CSP refuses is an inline
# attribute written into a string, or one set through .attr/.setAttribute; a
# property assignment (el.onclick = fn) is allowed and is left alone.
my $event = qr/(?:click|change|input|submit|load|error|keyup|keydown|mouseover|mouseout|focus|blur|dblclick|contextmenu)/i;
my $blocked = qr{
	(?:\.attr|\.setAttribute)\(\s*['"]on$event\b
	|
	['"]on$event\s*=\s*\\?['"]
}x;

my @sources;
find(
	{ no_chdir => 1, wanted => sub {
		push @sources, $File::Find::name
			if -f $_ && m{/(?:public/js|lib|perl)/} && /\.(?:js|pm|pl)\z/;
	} },
	"$root/public/js", "$root/lib", "$root/perl",
);
ok(scalar(@sources) > 200, 'the runtime source tree was read (' . scalar(@sources) . ' files)');

my @blocked_hits;
for my $file (sort @sources) {
	(my $rel = $file) =~ s{^\Q$root/\E}{};
	my $line = 0;
	for my $row (split /\n/, read_file($file), -1) {
		$line++;
		push @blocked_hits, "$rel:$line: $row" if $row =~ $blocked;
	}
}
is_deeply(\@blocked_hits, [], 'no inline on*= handler is built by JS or Perl')
	or diag(join("\n", @blocked_hits));

# The selectors that used to find "[onclick]" now name the delegated action.
my @stale;
for my $file (sort @sources) {
	next unless $file =~ /\.js\z/;
	(my $rel = $file) =~ s{^\Q$root/\E}{};
	my $line = 0;
	for my $row (split /\n/, read_file($file), -1) {
		$line++;
		push @stale, "$rel:$line: $row" if $row =~ /\[onclick\]/;
	}
}
is_deeply(\@stale, [], 'no selector still looks for the removed onclick attribute')
	or diag(join("\n", @stale));

# One module, loaded by the core bundle, so every manager page binds the same
# delegated handlers. The gate and store layouts load it directly because they
# do not load the manager bundle.
my $boot = read_file("$root/lib/JawnOS/Manager/Core1_tables_hooks.pm");
like($boot, qr{^\s*/js/manager/handlers\.js\s*$}m, 'handlers.js is in the manager bundle list');

my $module = "$root/public/js/manager/handlers.js";
ok(-f $module, 'public/js/manager/handlers.js exists');
my $js = -f $module ? read_file($module) : '';

like($js, qr/document\.addEventListener\(\s*'click'/, 'clicks are delegated from document');
like($js, qr/\.closest\(/, 'delegation resolves the data-jw-* element that carries the action');
like($js, qr/addEventListener\(\s*'error'[\s\S]*?true\s*\)/, 'the non-bubbling error is caught in the capture phase');
unlike($js, qr/onclick\s*=/, 'the module sets no inline onclick attribute');
unlike($js, qr/\beval\s*\(/, 'the module needs no eval to run a migrated action');
like($js, qr/window-restorer/, 'the start-menu/taskbar icon action opens the app window');
like($js, qr/window-menu/, 'the title-bar icon action opens the window menu');

# A clone of the title-bar icon must not carry the action with it: the tile's
# own button already answers the press. Rendered .docx markup is untrusted, so
# it loses every data-jw-* attribute rather than only the on* ones.
my $windows_js = read_file("$root/public/js/manager/windows.js");
like($windows_js, qr/removeAttr\([^)]*data-jw-action/,
	'a taskbar tile clone drops the icon action');
my $switcher_js = read_file("$root/public/js/manager/keyboard/03_editor_switcher.js");
like($switcher_js, qr/removeAttr\([^)]*data-jw-action/,
	'an app-switcher icon clone drops it too');
my $docx_js = read_file("$root/public/js/manager/office/03_docx.js");
like($docx_js, qr/\^data-jw-/, 'rendered .docx markup drops every data-jw-* attribute');

# Every action a template names must have a branch in the module; a typo would
# otherwise leave a control silently dead.
my %actions;
for my $file (@templates) {
	my $text = read_file($file);
	while ($text =~ /data-jw-(action|change|input|keydown)="([a-z0-9-]+)"/g) {
		$actions{$2} = 1;
	}
}
ok(scalar(keys %actions) >= 20, 'the templates name the migrated actions');
for my $action (sort keys %actions) {
	like($js, qr/['"]\Q$action\E['"]/, "handlers.js knows the action '$action'");
}

done_testing();
