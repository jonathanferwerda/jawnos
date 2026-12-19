# tests-for: lib/JawnOS/Domain/CastTools.pm lib/JawnOS/Domain/Loader.pm lib/JawnOS/Domain/Ai.pm lib/JawnOS/Controller/manager_help.pm lib/JawnOS/Routes/manager_help.pm public/js/manager/help.js perl/gb/03_engines_and_tools.pl perl/gb/guide_tools.jawncode perl/gb/guide_tools_generated.pl perl/help/topics_apps.pl docs/guide-characters.md
# covers:    The Guide cast's own reads: seventeen read-only tools, one per character (the next errand,
#            the stores, rest, the record, the day, the kitchen, and the rest) declared in the
#            guide-tool registry and executed by one domain function. The test
#            pins the registry rows and the generated source/module, the
#            composition over the house readers (including the Market list), the
#            Health padlock on rest, the associate endpoint and its JS branch,
#            the voice branch and verb group, and the help/doc words.

use strict;
use warnings;
use utf8;

use FindBin;
use lib "$FindBin::Bin/lib", "t/lib", "$FindBin::Bin/../lib";
use Test::More;
use File::Slurp qw(read_file);
use JSON::PP ();
use JawnOSTest;

require JawnOS::Domain::Loader;
require JawnOS::Domain::CastTools;
require './perl/gb/03_engines_and_tools.pl';

my $root = JawnOSTest::root();
my @cast_tools = qw(
	jawn_house
	froggoli_quick shrobbes_stores pillow_rest president_record sun_day strawbeery_kitchen
	leonard_wander appetite_wants alien_outside canary_alerts squirrelly_lost
	madam_quiet doctor_check scarapy_route lilys_boyfriend_company disoriented_cat_gentle
);

# --- the registry -----------------------------------------------------------
is_deeply(subs::cast_tool_names(), \@cast_tools, 'the cast tools are the six named reads');
my @live = map { $_->{name} } @gb::guide_tools;
for my $name (@cast_tools) {
	ok(scalar(grep { $_ eq $name } @live), "$name is a live guide tool");
}
is(scalar @gb::guide_tools, 101, 'the registry grew from 48 to 101 guide tools');
is(scalar @gb::guide_tools_fallback, 101, 'the hand-written fallback keeps pace');

# --- one domain function, every tool ---------------------------------------
for my $name (@cast_tools) {
	my $r = subs::cast_tool($name, { query => 'milk' }, {});
	is(ref $r, 'HASH', "$name returns a result");
	ok(exists $r->{ok}, "$name says whether it read");
	ok(defined $r->{speech} || defined $r->{error}, "$name answers or explains");
}
my $unknown = subs::cast_tool('not_a_tool', {}, {});
is($unknown->{ok}, 0, 'an unknown tool is refused');

# --- the Market composition -------------------------------------------------
subs::setting_setter({
	app => 'market', setting => 'shopping_list',
	value => JSON::PP::encode_json([
		{ text => 'milk', kind => 'need' },
		{ text => 'cookies', kind => 'want' },
	]),
});
my $market = subs::_cast_market_speech();
like($market, qr/Needed at the store: milk/, 'the store read names a need');
like($market, qr/On the wish list: cookies/, 'and a want');
my $stores = subs::cast_tool('shrobbes_stores', {}, {});
like($stores->{speech}, qr/milk/, 'Shrobbes reads the Market list');
my $kitchen = subs::cast_tool('strawbeery_kitchen', {}, {});
like($kitchen->{speech}, qr/milk/, 'Strawbeery reads the Market list too');

# --- rest stays behind Health's padlock -------------------------------------
for my $name (qw(pillow_rest doctor_check disoriented_cat_gentle)) {
	my $rest = subs::cast_tool($name, {}, {});
	is(ref $rest, 'HASH', "$name answers");
	if (!$rest->{ok}) {
		like($rest->{error} || '', qr/Health is locked/, "a locked Health refuses $name");
	}
	else {
		ok(length($rest->{speech} || ''), "an unlocked Health gives $name a sentence");
	}
}

# --- the voice and associate paths -----------------------------------------
for my $name (@cast_tools) {
	is(subs::voice_verb_group($name), 'records', "$name is a records verb");
	ok(subs::voice_verb_allowed({ level => 'answers', types => {} }, $name),
		"$name is allowed at the answers level");
}
ok(!subs::voice_verb_allowed({ level => 'answers', types => { records => 0 } }, 'sun_day'),
	'a device that turned records off refuses the cast read');

my $routes = read_file("$root/lib/JawnOS/Routes/manager_help.pm");
like($routes, qr/\[37726, 'get', '\/manager\/help\/cast', 'action_37726'\]/,
	'the cast read has its own GET route');
my $controller = read_file("$root/lib/JawnOS/Controller/manager_help.pm");
like($controller, qr/^sub action_37726\b/m, 'the route action is defined');
like($controller, qr/subs::cast_tool\(/, 'the action calls the one domain function');

my $help_js = read_file("$root/public/js/manager/help.js");
like($help_js, qr{/manager/help/cast}, 'the associate fetches the cast endpoint');
for my $name (@cast_tools) {
	like($help_js, qr/\b\Q$name\E\b/, "the associate has a branch for $name");
}

my $ai = read_file("$root/lib/JawnOS/Domain/Ai.pm");
like($ai, qr/voice: brain cast/, 'the voice brain has the cast branch');
for my $name (@cast_tools) {
	like($ai, qr/\Q$name\E/, "the voice names $name");
}

# --- the source, the module and the fallback agree -------------------------
my $source = read_file("$root/perl/gb/guide_tools.jawncode");
my $generated = read_file("$root/perl/gb/guide_tools_generated.pl");
my $fallback = read_file("$root/perl/gb/03_engines_and_tools.pl");
for my $name (@cast_tools) {
	like($source, qr/\(define-capability \(\Q$name\E\)/, "$name is in the jawncode source");
	like($generated, qr/\Q$name\E/, "$name is in the generated module");
	like($fallback, qr/name => '\Q$name\E'/, "$name has a fallback row");
}

# --- the words the person reads --------------------------------------------
my $help = read_file("$root/perl/help/topics_apps.pl");
like($help, qr/Froggoli the next errand/, 'the Health topic names the cast reads');
my $guide_doc = read_file("$root/docs/guide-characters.md");
like($guide_doc, qr/## Their tools/, 'the authoring guide documents the cast tools');

# --- the script parses ------------------------------------------------------
my $node = `command -v node 2>/dev/null`;
chomp $node if defined $node;
SKIP: {
	skip 'node is not installed', 1 unless $node && -x $node;
	my $out = `$node --check "$root/public/js/manager/help.js" 2>&1`;
	is($? >> 8, 0, 'the associate script parses') or diag($out);
}

done_testing();
