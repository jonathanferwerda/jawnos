# tests-for: public/js/manager/handlers.js lib/JawnOS/Manager/Core1_tables_hooks.pm templates/
# covers:    no template carries an inline on*= handler; the one core module binds them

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
