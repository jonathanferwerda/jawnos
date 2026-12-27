#!/usr/bin/perl
# tests-for: AGENTS.md .gitignore docs/ lib/JawnOS/Domain/Records.pm lib/JawnOS/Controller/manager_configure5.pm scripts/records_audit.pl scripts/records_recover.pl
# covers:    the per-request map stays a map - a hard size budget, every
#           reference doc it points at exists, and the two safety rules keep
#           their command and pointer. The concurrency on-ramp (worktree, test
#           setup, primary lander) is pinned too, so an agent cannot be handed a
#           doc that no longer says how to work here. The records rationale also
#           sits at the point of use, so an agent editing the repair path meets
#           it without the map.

use strict;
use warnings;

use FindBin;
use File::Slurp qw(read_file);
use Test::More;

my $root = "$FindBin::Bin/..";
my $map  = "$root/AGENTS.md";

ok(-f $map, 'AGENTS.md exists');

my $size = -s $map;
# 25,000, deliberately loose. The map is read whole on every task, so it stays a map - but the
# rules an agent meets before its first edit earn space that rationale does not. Anything not
# read on the way to an edit belongs in docs/AGENTS-*.md.
cmp_ok($size, '<=', 25_000,
	"the map stays within its budget ($size bytes; move rationale to docs/AGENTS-*.md)");

open my $fh, '<', $map or die "AGENTS.md: $!";
my $text = do { local $/; <$fh> };
close $fh;

my @docs = sort keys %{ { map { $_ => 1 } $text =~ m{(docs/[A-Za-z0-9_./-]+\.md)}g } };
ok(scalar @docs, 'the map points at reference docs');

# The map names its own deep notes deliberately, and .gitignore keeps that file
# out of the repo (it carries fixtures and a login token): a fresh clone has no
# copy, so its absence is correct. t/89 skips on the same condition.
my @missing = grep { $_ ne 'docs/AGENTS-notes.md' && !-f "$root/$_" } @docs;
is_deeply(\@missing, [], 'every referenced doc exists')
	or diag("missing: @missing");
like($text, qr{The notes are \*\*gitignored[^*]*\*\*}, 'the map says the deep notes are not tracked');

for my $doc (qw(AGENTS-translation AGENTS-agent-work AGENTS-web AGENTS-records AGENTS-facts AGENTS-concurrency)) {
	like($text, qr{\Qdocs/$doc.md\E}, "$doc is referenced from the map");
}

# --- the two rules whose rationale moved keep their command and pointer -----
like($text, qr/Restore only\s+onto the same machine/, 'the per-device rule keeps its instruction');
like($text, qr/records_audit\.pl/, 'the appointments rule keeps its command');
like($text, qr{The incident and the exact\s+repair: `docs/AGENTS-records\.md`},
	'and names the doc that carries the rationale');

# --- the pointers sit where the work happens, not only in the map -----------
for my $file (qw(
	lib/JawnOS/Domain/Records.pm
	lib/JawnOS/Controller/manager_configure5.pm
	scripts/records_audit.pl
	scripts/records_recover.pl
)) {
	open my $src, '<', "$root/$file" or die "$file: $!";
	my $code = do { local $/; <$src> };
	close $src;
	like($code, qr{docs/AGENTS-records\.md}, "$file carries the records pointer");
}

# --- the concurrency on-ramp an agent has to find --------------------------
like($text, qr/Worktree per task/, 'the map names the worktree-per-task rule');
like($text, qr/every source write .* happens in a worktree/i,
	'the map says any write at all belongs in a worktree, not just the commit');
# The rule used to live only in "Rules", and "Many agents at once" read as if a solo agent were
# exempt. Both are on-ramps an agent passes before its first edit, so both are pinned: the rule on
# the first screen, the exemption closed where it used to live.
(my $first_screen = $text) =~ s{\A(.*?)## Look it up}{$1}s;
like($first_screen, qr/Worktree per task/,
	'the map states the rule above the lookup section, not only in Rules');
like($first_screen, qr/every source write .* happens in a worktree/i, 'with what a write is');
like($first_screen, qr/even a lone one/, 'and no exemption for a solo agent');
like($first_screen, qr{worktree add \.worktrees/<task> -b agent/<task> origin/working},
	'and the command that creates it');
like($first_screen, qr/before the first edit/, 'before the first edit, not at commit time');
like($text, qr/Sole agent\? The worktree rule still holds/,
	'and the landing section does not read as an exemption');
like($text, qr/primary checkout is\s+read-only for agents/s,
	'and that the primary checkout is read-only, not merely the place to land from');
like($text, qr{perl ~/jawnos/scripts/land_enqueue\.pl},
	'the map names the primary checkout queue lander, not the worktree copy');
like($text, qr{`agent_land\.pl` is the direct `main` pusher, not the queue lander},
	'and says agent_land.pl is the direct main pusher, not the queue lander');

my $concurrency = read_file("$root/docs/AGENTS-concurrency.md");
like($concurrency, qr/before your first edit/,
	'the worktree doc says create it before the first edit');
like($concurrency, qr/config\.json` is \*\*not tracked\*\*/,
	'the worktree doc says config.json is not tracked');
like($concurrency, qr/worktree_seed\.pl/,
	'and names the seeder that writes it and the test database');
like($concurrency, qr/database\/schema\.sql/,
	'the test database comes from the shipped schema');
like($concurrency, qr{perl ~/jawnos/scripts/agent_land\.pl},
	'the worktree doc lands through the primary checkout\'s lander');
like(read_file("$root/.gitignore"), qr{^/\.worktrees/$}m,
	'.worktrees is ignored, so a worktree cannot dirty the primary checkout');

# --- the lookup rule and the skills index -----------------------------------
like($text, qr/Start here — look it up/, 'the map opens with the lookup rule');
like($text, qr/Coding agent: `semantic`/, 'naming the semantic tool for a plain-words change');
like($text, qr/code_index\.pl --query/, 'and the local code index command');
like($text, qr/^## Skills \(task-specific procedures\)$/m, 'the map indexes its task-specific skills');
like($text, qr/\.agents\/skills\/<name>\/SKILL\.md/, 'and says where a skill lives');
like($text, qr/small verified steps/, 'the map states the small-step working rule');
like($text, qr/A subagent cannot see this thread/, 'and that a subagent brief must be self-contained');

my ($skills_sec) = $text =~ /^## Skills \(task-specific procedures\)\n(.*?)(?=^## )/ms;
my @skills;
while (($skills_sec // '') =~ /^- `([a-z0-9-]+)`/mg) {
    push @skills, $1 unless grep { $_ eq $1 } @skills;
}
ok(scalar @skills >= 4, 'the skills section lists the extracted procedures') or diag("skills: @skills");
for my $name (@skills) {
    my $path = "$root/.agents/skills/$name/SKILL.md";
    ok(-f $path, "skill $name exists");
    my $body = eval { read_file($path) } // '';
    my ($front) = $body =~ /\A---\n(.*?)\n---\n/s;
    ok(defined $front, "skill $name has a frontmatter block");
    my %fm;
    for my $line (split /\n/, $front // '') {
        next if $line =~ /^\s*(?:#.*)?$/;
        my ($key, $val) = $line =~ /^([A-Za-z0-9_-]+):\s*(.*?)\s*$/;
        ok(defined $key, "skill $name frontmatter line is a key: value pair")
            or diag("bad line: $line");
        next unless defined $key;
        $fm{$key} = $val;
        # Zed parses this as YAML: a plain scalar may not contain ': ' (parse it as an
        # em dash or quote it) and may not start with a YAML indicator.
        if ($val !~ /\A["']/ && $val =~ /:\s|\s#|\A[-?\[\]{}#&*!|>'"%@`]/) {
            fail("skill $name frontmatter $key has an invalid unquoted YAML scalar: $val");
        }
    }
    is($fm{'name'}, $name, "skill $name frontmatter name matches its folder");
    ok(length($fm{'description'} // ''), "skill $name has a description");
}
my $agent_work = read_file("$root/docs/AGENTS-agent-work.md");
like($agent_work, qr/A subagent starts with none of this thread's/, 'the delegation doc says a subagent has no thread context');
like($agent_work, qr/skill `small-steps`/, 'and points at the small-steps skill');

# --- the landing conditions and the handheld build note ---------------------
like($text, qr/human owner/, 'the map makes hand-landing the human owner\'s path');
like($text, qr/Branch from\s+`origin\/working`.*land_enqueue\.pl --trunk working --wait/s,
	'and makes the working queue the agent default');
like($concurrency, qr/sole agent.*primary checkout/s,
	'the worktree doc names it in full');
like($concurrency, qr/default for agents/, 'and makes the queue the agent default');
like($concurrency, qr/land_enqueue\.pl.*do not delete the worktree/s,
	'the queued path says what happens to the worktree');
like($concurrency, qr/refused\s+and\s+reported/,
	'a refusal has a defined "done"');
like($concurrency, qr/--keep.*continues/s,
	'and --keep has a rule');
my $releases = read_file("$root/docs/AGENTS-app-releases.md");
like($releases, qr/-j2.*memory watchdog/s,
	'the handheld build note names -j2 and the watchdog');
like($releases, qr/(?:-j4.*1\.8 GB|1\.8 GB.*-j4)/s,
	'and why');

done_testing();
