# tests-for: lib/JawnOS/Domain/GuideCharacters.pm lib/JawnOS/Domain/Peasantry.pm lib/JawnOS/Domain/Ai2.pm perl/crew.pl templates/configure/plat_setting_list.html.ep
# covers:    Peasantry S3 (board job 00000279, epic 00000276): the character
#            work profile (reasoning, speed, tools, context, vision, cost) from
#            role/temperament with no model ids in the character JSON, the
#            resolver that scores reachable catalogue models (caps, thinking,
#            qualification, price, peer viability), the mail/character_models
#            override with a named unreachable fallback reason, persistence on
#            the peasant record, and the House Coding/Guide role binding.

use strict;
use warnings;
no warnings 'once';
use utf8;

use FindBin;
use lib "$FindBin::Bin/../lib";
use lib "$FindBin::Bin/lib", "t/lib";
use RepoSource;

sub module_source {
	my ($rel) = @_;
	$rel =~ s{^/+}{};
	my $root = RepoSource::repo_root();
	my $stem = $rel;
	$stem =~ s{\.pm$}{};
	my $text = q{};
	for my $file ("$root/$rel", sort glob("$root/${stem}[0-9]*.pm")) {
		next unless -f $file;
		open(my $fh, "<", $file) or next;
		local $/;
		$text .= <$fh> . "\n";
		close $fh;
	}
	return $text;
}
use File::Path qw(make_path);
use File::Temp qw(tempdir);
use Test::More;

my $root = "$FindBin::Bin/..";
chdir $root or die "cannot chdir to $root: $!";

require JawnOS::Domain::Loader;
require JawnOS::Domain::GuideCharacters;
require JawnOS::Domain::Peasantry;
require JawnOS::Domain::Ai2;
require "$root/perl/crew.pl";

my %settings;
local *subs::setting_grabber = sub {
	my ($opt) = @_;
	return $settings{ $opt->{'setting'} };
};

# ---- the tracked work profile ------------------------------------------------
my $list = subs::guide_characters_list();
my @ids = grep { ($_->{'id'} // '') ne 'shuffle' } @$list;
ok(scalar @ids >= 10, 'the Guide cast is enumerated');
my $ok_profiles = 0;
my %seen_shape;
for my $row (@ids) {
	my $id = $row->{'id'};
	my $p = subs::guide_character_work_profile($id);
	next unless ref $p eq 'HASH';
	my $good = 1;
	for my $k (qw(reasoning speed tools context vision cost)) {
		$good = 0 unless defined $p->{$k} && $p->{$k} >= 1 && $p->{$k} <= 5;
	}
	$good = 0 unless ($p->{'character'} // '') eq $id;
	$good = 0 if defined $p->{'model'} || defined $p->{'model_id'};
	$ok_profiles++ if $good;
	$seen_shape{ join(',', map { $p->{$_} // 0 } qw(reasoning speed tools context vision cost)) } = 1;
}
ok($ok_profiles >= 15 && $ok_profiles <= scalar @ids, "most characters have a 1..5 work profile and no model id ($ok_profiles/" . scalar(@ids) . ')');
ok(scalar keys %seen_shape > 1, 'the profiles differ by character');

# ---- model resolver stubs ----------------------------------------------------
my $catalogue = [
	{ id => 'local', models => [
		{ value => 'local:fast', name => 'Fast Mini', caps => [ 'chat' ], paid => 0, trial => 0, bucket => 'free' },
		{ value => 'local:deep', name => 'Deep Reason Pro', caps => [ 'chat' ], paid => 1, trial => 0, bucket => 'premium' },
		{ value => 'local:see', name => 'See Vision', caps => [ 'chat', 'vision' ], paid => 0, trial => 0, bucket => 'free' },
	] },
];
local *subs::ai_model_catalogue = sub { return $catalogue };
local *subs::ai_model_thinks = sub { return $_[0] =~ /deep/ ? 1 : 0 };
local *subs::ai_qualify_cached = sub { my ($role, $m) = @_; return $m =~ /deep/ ? { score => 5 } : $m =~ /see/ ? { score => 4 } : { score => 2 } };
local *crew::resolve_model = sub { my ($m) = @_; return ('', 'no key here') if $m =~ /override:bad/; return ($m, 'installed here'); };
local *crew::choose_model = sub { return ('role:fallback', 'role fallback') };
local *crew::choice_context = sub { return {} };
local *crew::model_viable = sub { return (1, 'ok') };

# ---- the scored profile placement -------------------------------------------
my $deep_profile = { reasoning => 5, speed => 2, tools => 4, context => 4, vision => 2, cost => 2 };
my $r = subs::agent_peasant_resolve_model('squirrelly', profile => $deep_profile);
is($r->{'source'}, 'profile', 'a profile placement is used with no override');
is($r->{'model'}, 'local:deep', 'the thinking/qualified model wins for a deep profile');
is($r->{'profile'}{'reasoning'}, 5, 'the profile is carried in the answer');

my $see_profile = { reasoning => 2, speed => 4, tools => 3, context => 2, vision => 5, cost => 3 };
my $rv = subs::agent_peasant_resolve_model('squirrelly', profile => $see_profile);
is($rv->{'model'}, 'local:see', 'vision and speed pick the vision/fast model for that profile');

# ---- override: reachable, and unreachable with a named fallback reason ------
$settings{'character_models'} = 'squirrelly=override:good';
my $ro = subs::agent_peasant_resolve_model('squirrelly', profile => $deep_profile);
is($ro->{'source'}, 'override', 'a reachable character_models override wins');
is($ro->{'model'}, 'override:good', 'the override model is placed');

$settings{'character_models'} = 'squirrelly=override:bad';
my $rb = subs::agent_peasant_resolve_model('squirrelly', profile => $deep_profile);
is($rb->{'source'}, 'profile', 'an unreachable override falls back to a scored model');
like($rb->{'reason'} // '', qr/character override override:bad is unreachable/, 'the fallback reason names the unreachable override');
like($rb->{'reason'} // '', qr/fell back to/, 'and names the fallback placement');

# ---- role fallback when nothing in the catalogue is reachable ---------------
{
	local *crew::resolve_model = sub { return ('', 'no peer here') };
	my $rf = subs::agent_peasant_resolve_model('squirrelly', profile => $deep_profile);
	is($rf->{'source'}, 'role', 'when no candidate is reachable the role placement is used');
	is($rf->{'model'}, 'role:fallback', 'choose_model supplies the fallback model');
	like($rf->{'reason'} // '', qr/override:bad is unreachable.*role placement/s, 'the role reason still names the override');
}

# ---- the binding is stored on the peasant record -----------------------------
{
	my $common = tempdir(CLEANUP => 1);
	make_path("$common/agent-claims");
	$settings{'character_models'} = 'squirrelly=local:fast';
	my ($rec, $err) = subs::agent_peasant_register($common, agent => 'p-1', character => 'squirrelly', thread => 'th-1', host => 'box');
	is($err, '', 'register with a character succeeds');
	is($rec->{'character'}, 'squirrelly', 'the peasant carries the character');
	is($rec->{'model'}, 'local:fast', 'the peasant carries the resolved/override model');
	is($rec->{'model_source'}, 'override', 'the model source is recorded');
	ok(ref $rec->{'work_profile'} eq 'HASH' && $rec->{'work_profile'}{'reasoning'}, 'the peasant carries its work profile');
}

# ---- the House role binding (Coding/Guide) ----------------------------------
{
	$settings{'help_assistant'} = 'house:default';
	$settings{'help_assistant_character'} = 'squirrelly';
	local *subs::agent_peasant_resolve_model = sub {
		my ($char, %a) = @_;
		return { model => 'bound:model', reason => 'character binding', role => $a{'role'} };
	};
	my ($primary, $fallback) = subs::ai_role_models('help_assistant');
	is($primary, 'bound:model', 'a role with a character uses the character-resolved model');
	my $coding = module_source('lib/JawnOS/Domain/Coding.pm');
	like($coding, qr/coding_assistant_character/, 'the House Coding config reads the character binding');
	like($coding, qr/agent_peasant_resolve_model\(\$house_char/, 'and resolves it through the character resolver');
	my $ui = do { local $/; open my $fh, '<', "$root/templates/configure/plat_setting_list.html.ep"; <$fh> };
	like($ui, qr/setting="character_models"/, 'Configure exposes the mail/character_models override');
	like($ui, qr/setting="coding_assistant_character"/, 'Configure exposes the Coding character binding');
	like($ui, qr/setting="help_assistant_character"/, 'Configure exposes the Guide character binding');
}

done_testing();
